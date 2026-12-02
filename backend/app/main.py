import logging
import socket
import time
from contextlib import asynccontextmanager

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from sqlalchemy import select, text
from sqlalchemy.exc import OperationalError

from . import models
from .config import settings
from .db import Base, SessionLocal, engine
from .routers import admin, auth, conversations, users
from .security import hash_password

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
log = logging.getLogger("bekom")

PERMISSIONS = {
    "user:search": "Search and list other users",
    "conversation:create": "Start new conversations",
    "message:send": "Send messages in own conversations",
    "audit:read": "Read audit logs and login attempts",
    "session:read_all": "List active sessions of all users",
    "session:revoke": "Revoke any user session",
}
ROLES = {
    "user": ("Regular user", ["user:search", "conversation:create", "message:send"]),
    "admin": ("Administrator", list(PERMISSIONS)),
}
INIT_LOCK_ID = 7301337  # advisory lock so multiple app replicas don't race on schema creation


def wait_for_db(attempts: int = 30, delay: float = 2.0) -> None:
    for i in range(1, attempts + 1):
        try:
            with engine.connect() as conn:
                conn.execute(text("SELECT 1"))
            return
        except OperationalError as exc:
            log.warning("Database not ready (%d/%d): %s", i, attempts, str(exc).splitlines()[0])
            time.sleep(delay)
    raise RuntimeError("Database unreachable")


def init_db() -> None:
    with SessionLocal() as db:
        db.execute(text("SELECT pg_advisory_xact_lock(:id)"), {"id": INIT_LOCK_ID})
        Base.metadata.create_all(db.connection())

        perms = {p.code: p for p in db.scalars(select(models.Permission))}
        for code, desc in PERMISSIONS.items():
            if code not in perms:
                perms[code] = models.Permission(code=code, description=desc)
                db.add(perms[code])

        roles = {r.name: r for r in db.scalars(select(models.Role))}
        for name, (desc, codes) in ROLES.items():
            role = roles.get(name) or models.Role(name=name, description=desc)
            role.permissions = [perms[c] for c in codes]
            db.add(role)
            roles[name] = role
        db.flush()

        if settings.admin_password:
            exists = db.scalar(select(models.User.id).where(models.User.username == settings.admin_username))
            if not exists:
                db.add(models.User(
                    username=settings.admin_username,
                    display_name="Administrator",
                    password_hash=hash_password(settings.admin_password),
                    roles=[roles["admin"]],
                ))
                log.info("Created admin user '%s'", settings.admin_username)
        db.commit()


@asynccontextmanager
async def lifespan(_: FastAPI):
    wait_for_db()
    init_db()
    yield


app = FastAPI(
    title="bekom",
    version="1.0.0",
    lifespan=lifespan,
    docs_url="/api/docs",
    openapi_url="/api/openapi.json",
)

if settings.cors_origins:
    app.add_middleware(CORSMiddleware, allow_origins=settings.cors_origins,
                       allow_methods=["*"], allow_headers=["*"])

app.include_router(auth.router)
app.include_router(users.router)
app.include_router(conversations.router)
app.include_router(admin.router)


@app.get("/api/health", tags=["health"])
def health():
    db_status = "ok"
    try:
        with engine.connect() as conn:
            conn.execute(text("SELECT 1"))
    except Exception:
        db_status = "unreachable"
    return {"status": "ok", "db": db_status, "app_host": socket.gethostname()}