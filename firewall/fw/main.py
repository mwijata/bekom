"""WAF in front of the bekom application tier."""
import asyncio
import contextlib
import dataclasses
import json
import os
import time
import uuid
from contextlib import asynccontextmanager

import httpx
from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import JSONResponse, Response
from starlette.routing import Route

from .bruteforce import BruteForceDetector, Thresholds
from .eventlog import EventLog
from .rules import inspect_get_for_xss, inspect_post_for_sqli, max_severity


def _env_bool(name: str, default: bool) -> bool:
    return os.getenv(name, str(default)).strip().lower() in ("1", "true", "yes", "on")


UPSTREAM = os.getenv("FW_UPSTREAM", "http://app:8000").rstrip("/")
LOGIN_PATH = os.getenv("FW_LOGIN_PATH", "/api/auth/login").rstrip("/").lower()
SQLI_ACTION = os.getenv("FW_SQLI_ACTION", "log").lower()      # log | block
XSS_ACTION = os.getenv("FW_XSS_ACTION", "block").lower()      # log | block
TRUST_X_REAL_IP = _env_bool("FW_TRUST_X_REAL_IP", True)       # true when behind the client-tier nginx
LOG_AUTH_FAILURES = _env_bool("FW_LOG_AUTH_FAILURES", True)
ACCESS_LOG = _env_bool("FW_ACCESS_LOG", False)
MAX_BODY = int(os.getenv("FW_MAX_BODY_BYTES", str(1024 * 1024)))

THRESHOLDS = Thresholds(
    window_s=float(os.getenv("FW_BF_WINDOW_SECONDS", "300")),
    per_ip=int(os.getenv("FW_BF_IP_THRESHOLD", "10")),
    per_account=int(os.getenv("FW_BF_ACCOUNT_THRESHOLD", "5")),
    spray_accounts=int(os.getenv("FW_BF_SPRAY_THRESHOLD", "5")),
    cooldown_s=float(os.getenv("FW_BF_ALERT_COOLDOWN_SECONDS", "60")),
)

REQUEST_DROP_HEADERS = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailer",
    "trailers", "transfer-encoding", "upgrade", "host", "content-length", "accept-encoding",
    "x-real-ip", "x-request-id",
}
RESPONSE_DROP_HEADERS = {
    "connection", "keep-alive", "transfer-encoding", "content-length", "content-encoding", "trailer", "upgrade",
}
ALL_METHODS = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]

events = EventLog(os.getenv("FW_LOG_FILE", "/var/log/bekom-fw/events.jsonl"))
detector = BruteForceDetector(THRESHOLDS)


class BodyTooLarge(Exception):
    pass


async def read_body(request: Request) -> bytes:
    declared = request.headers.get("content-length")
    if declared and declared.isdigit() and int(declared) > MAX_BODY:
        raise BodyTooLarge
    chunks, size = [], 0
    async for chunk in request.stream():
        size += len(chunk)
        if size > MAX_BODY:
            raise BodyTooLarge
        chunks.append(chunk)
    return b"".join(chunks)


def client_ip(request: Request) -> str:
    if TRUST_X_REAL_IP:
        forwarded = request.headers.get("x-real-ip")
        if forwarded:
            return forwarded.strip()
    return request.client.host if request.client else "unknown"


def login_username(body: bytes) -> str:
    try:
        data = json.loads(body)
        if isinstance(data, dict) and isinstance(data.get("username"), str):
            return data["username"].strip().lower()[:64]
    except (ValueError, RecursionError):
        pass
    return "<unparseable>"


def blocked(rid: str) -> JSONResponse:
    return JSONResponse({"detail": "Request blocked by bekom firewall", "request_id": rid},
                        status_code=403, headers={"x-request-id": rid})


def track_login(ip: str, username: str, status: int, ctx: dict) -> None:
    now = time.monotonic()
    if status in (401, 429):
        if LOG_AUTH_FAILURES:
            events.emit("auth_failed", category="auth", action="logged", severity="low",
                        target_username=username, status=status, **ctx)
        alerts = detector.record_failure(ip, username, now)
    elif 200 <= status < 300:
        alerts = detector.record_success(ip, username, now)
    else:
        return
    for alert in alerts:
        kind = alert.pop("kind")
        events.emit("brute_force_suspected", category="auth", action="logged", detection=kind, **alert, **ctx)


async def health(_: Request) -> JSONResponse:
    return JSONResponse({"status": "ok"})


async def proxy(request: Request) -> Response:
    started = time.perf_counter()
    rid = uuid.uuid4().hex[:16]
    ip = client_ip(request)
    method = request.method.upper()
    raw_path = request.scope.get("raw_path", request.url.path.encode()).decode("latin-1")
    raw_query = request.scope.get("query_string", b"").decode("latin-1")
    ctx = {"request_id": rid, "src_ip": ip, "method": method, "path": request.url.path,
           "user_agent": request.headers.get("user-agent", "")[:200]}

    try:
        body = await read_body(request)
    except BodyTooLarge:
        events.emit("request_too_large", category="policy", action="blocked", severity="medium",
                    limit_bytes=MAX_BODY, **ctx)
        return JSONResponse({"detail": "Request body too large"}, status_code=413)

    # 1: blocks XSS in GET requests
    if method == "GET":
        findings = inspect_get_for_xss(raw_path, raw_query)
        if findings:
            block = XSS_ACTION == "block"
            events.emit("xss_detected", category="xss", action="blocked" if block else "logged",
                        severity=max_severity(findings), matches=[f.as_dict() for f in findings], **ctx)
            if block:
                return blocked(rid)

    # 2: SQL injection in POST requests is logged
    if method == "POST":
        findings = inspect_post_for_sqli(raw_query, body, request.headers.get("content-type", ""))
        if findings:
            block = SQLI_ACTION == "block"
            events.emit("sqli_detected", category="sqli", action="blocked" if block else "logged",
                        severity=max_severity(findings), matches=[f.as_dict() for f in findings], **ctx)
            if block:
                return blocked(rid)

    # Forward to the app tier
    target = raw_path + (f"?{raw_query}" if raw_query else "")
    headers = [(k, v) for k, v in request.headers.items() if k.lower() not in REQUEST_DROP_HEADERS]
    headers += [("x-real-ip", ip), ("x-request-id", rid), ("accept-encoding", "identity")]
    client: httpx.AsyncClient = request.app.state.client
    try:
        upstream = await client.request(method, target, content=body or None, headers=headers)
    except httpx.HTTPError as exc:
        events.emit("upstream_error", category="availability", action="failed", severity="medium",
                    error=type(exc).__name__, **ctx)
        return JSONResponse({"detail": "Application tier unavailable", "request_id": rid}, status_code=502)

    #3: brute force on authentication is logged
    if method == "POST" and request.url.path.rstrip("/").lower() == LOGIN_PATH:
        track_login(ip, login_username(body), upstream.status_code, ctx)

    if ACCESS_LOG:
        events.emit("access", status=upstream.status_code,
                    duration_ms=round((time.perf_counter() - started) * 1000, 1), **ctx)

    response = Response(content=upstream.content, status_code=upstream.status_code)
    for k, v in upstream.headers.multi_items():
        if k.lower() not in RESPONSE_DROP_HEADERS:
            response.headers.append(k, v)
    response.headers["x-request-id"] = rid
    return response


async def _sweeper() -> None:
    while True:
        await asyncio.sleep(60)
        detector.sweep(time.monotonic())


@asynccontextmanager
async def lifespan(app: Starlette):
    app.state.client = httpx.AsyncClient(base_url=UPSTREAM, timeout=httpx.Timeout(30.0, connect=5.0))
    task = asyncio.create_task(_sweeper())
    events.emit("firewall_started", upstream=UPSTREAM, sqli_action=SQLI_ACTION, xss_action=XSS_ACTION,
                thresholds=dataclasses.asdict(THRESHOLDS))
    try:
        yield
    finally:
        task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await task
        await app.state.client.aclose()


app = Starlette(
    routes=[
        Route("/fw/health", health, methods=["GET"]),
        Route("/{path:path}", proxy, methods=ALL_METHODS),
    ],
    lifespan=lifespan,
)