"""Signature rules and request inspection for the bekom firewall."""
import html
import json
import re
import unicodedata
from dataclasses import dataclass
from typing import Callable
from urllib.parse import parse_qsl, unquote_plus

MAX_DECODE_PASSES = 3        # catches double/triple URL encoding
MAX_INSPECT_CHARS = 65536    # per value; bounds regex cost
MAX_JSON_VALUES = 1000
MAX_JSON_DEPTH = 32

SEVERITY_ORDER = {"low": 1, "medium": 2, "high": 3, "critical": 4}


@dataclass(frozen=True)
class Rule:
    id: str
    severity: str
    description: str
    pattern: re.Pattern


@dataclass(frozen=True)
class Finding:
    rule: Rule
    location: str
    snippet: str

    def as_dict(self) -> dict:
        return {
            "rule_id": self.rule.id,
            "severity": self.rule.severity,
            "description": self.rule.description,
            "location": self.location,
            "snippet": self.snippet,
        }


def _rule(rule_id: str, severity: str, description: str, pattern: str) -> Rule:
    return Rule(rule_id, severity, description, re.compile(pattern, re.IGNORECASE))


SQLI_RULES = [
    _rule("SQLI-001", "high", "ORDER BY <n> column enumeration",
          r"['\"`)]\s*order\s+by\s+\d+|\border\s+by\s+\d+\s*(?:--|#|/\*|;)"),
    _rule("SQLI-002", "critical", "UNION-based injection",
          r"\bunion(?:\s+all|\s+distinct)?\s+select\b"),
    _rule("SQLI-003", "high", "Boolean tautology after a quote",
          r"['\"`]\s*(?:or|and|\|\||&&)\s+[^\s=<>]{1,32}\s*(?:=|<>|!=|<|>|\blike\b)"),
    _rule("SQLI-004", "medium", "Numeric tautology",
          r"\b(?:or|and)\s+(\d+)\s*=\s*\1\b"),
    _rule("SQLI-005", "high", "Quote followed by a SQL comment (query truncation)",
          r"['\"`]\s*\)?\s*(?:--|#|/\*)"),
    _rule("SQLI-006", "critical", "Stacked query",
          r";\s*(?:drop\s+(?:table|database|schema|user|role)|delete\s+from|insert\s+into"
          r"|update\s+\w+\s+set|alter\s+(?:table|user|role)|truncate\s+|create\s+(?:table|user|role|function)"
          r"|copy\s+\w+\s+(?:from|to)|grant\s+\w+)"),
    _rule("SQLI-007", "high", "Time-based blind injection",
          r"\b(?:pg_sleep|sleep|benchmark)\s*\(\s*\d|\bwaitfor\s+delay\b"),
    _rule("SQLI-008", "medium", "Database metadata probing",
          r"\b(?:information_schema|pg_catalog|pg_shadow|pg_authid|sqlite_master|sysobjects)\b|\bmysql\.user\b"),
    _rule("SQLI-009", "medium", "Function/error-based probing",
          r"\b(?:extractvalue|updatexml|load_file|current_setting)\s*\(|\binto\s+(?:out|dump)file\b"
          r"|@@version\b|\bversion\s*\(\s*\)"),
    _rule("SQLI-010", "low", "CHAR()-encoded string",
          r"\b(?:char|chr)\s*\(\s*\d+\s*(?:,\s*\d+\s*)+\)"),
]

XSS_RULES = [
    _rule("XSS-001", "critical", "<script> tag",
          r"<\s*/?\s*script\b"),
    _rule("XSS-002", "high", "Event handler inside a tag",
          r"<[^>]{0,500}?\bon[a-z]{3,}\s*="),
    _rule("XSS-003", "high", "Event handler attribute",
          r"[\"'`\s/;]on(?:error|load|click|dblclick|mouse\w*|focus\w*|blur|key\w+|submit|change|input"
          r"|toggle|begin|end|animation\w*|transition\w*|pointer\w*|wheel|scroll|copy|paste|drag\w*|drop)\s*="),
    _rule("XSS-004", "high", "Script URI scheme",
          r"\b(?:javascript|vbscript|livescript)\s*:"),
    _rule("XSS-005", "high", "Dangerous HTML element",
          r"<\s*(?:iframe|frame|frameset|object|embed|applet|svg|math|base|meta|link|style|form|template|isindex|xml)\b"),
    _rule("XSS-006", "high", "Executable data: URI",
          r"\bdata\s*:\s*(?:text/html|image/svg\+xml|application/(?:x-)?(?:javascript|ecmascript))"),
    _rule("XSS-007", "medium", "DOM sink / script execution",
          r"\bdocument\s*\.\s*(?:cookie|domain|write)|\bwindow\s*\.\s*location\b|\beval\s*\("
          r"|\bsettimeout\s*\(\s*['\"`]|\bstring\s*\.\s*fromcharcode\b|\.innerhtml\s*=|\bsrcdoc\s*="),
    _rule("XSS-008", "medium", "Dialog function call (typical PoC)",
          r"\b(?:alert|prompt|confirm)\s*(?:\(|`)"),
    _rule("XSS-009", "medium", "Image tag with src",
          r"<\s*img\b[^>]{0,500}?\bsrc\s*="),
]

# Normalization

_ESCAPES = re.compile(r"\\u([0-9a-fA-F]{4})|\\x([0-9a-fA-F]{2})")
_CTRL = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
_WS = re.compile(r"\s+")
_SQL_COMMENT = re.compile(r"/\*.*?\*/", re.DOTALL)
_TAB_NL = re.compile(r"[\t\r\n]")


def _decode(value: str) -> str:
    """Peel off URL encoding, HTML entities and \\uXXXX escapes until stable."""
    prev = None
    for _ in range(MAX_DECODE_PASSES):
        if value == prev:
            break
        prev = value
        value = unquote_plus(value)
        value = html.unescape(value)
        value = _ESCAPES.sub(lambda m: chr(int(m.group(1) or m.group(2), 16)), value)
    return unicodedata.normalize("NFKC", value)   # full-width ＜script＞ -> <script>


def _sql_variants(value: str) -> list[str]:
    d = _CTRL.sub("", _decode(value))
    base = _WS.sub(" ", d)
    stripped = _WS.sub(" ", _SQL_COMMENT.sub(" ", d))   # UNION/**/SELECT -> UNION SELECT
    return [base] if stripped == base else [base, stripped]


def _xss_variants(value: str) -> list[str]:
    d = _CTRL.sub("", _decode(value))
    compact = _TAB_NL.sub("", d)                        # java\tscript: -> javascript:
    return [d] if compact == d else [d, compact]


# ---------------------------------------------------------------- scanning

def _snippet(text: str, m: re.Match) -> str:
    return text[max(0, m.start() - 30): m.end() + 30][:160]


def _scan(rules: list[Rule], locations: list[tuple[str, str]],
          variants: Callable[[str], list[str]]) -> list[Finding]:
    found: dict[str, Finding] = {}
    for location, value in locations:
        if not value:
            continue
        for variant in variants(value[:MAX_INSPECT_CHARS]):
            for rule in rules:
                if rule.id in found:
                    continue
                m = rule.pattern.search(variant)
                if m:
                    found[rule.id] = Finding(rule, location, _snippet(variant, m))
    return list(found.values())


def _walk_json(node, path: str, out: list, depth: int = 0) -> None:
    if len(out) >= MAX_JSON_VALUES or depth > MAX_JSON_DEPTH:
        return
    if isinstance(node, dict):
        for k, v in node.items():
            out.append((f"{path}.{k}(key)", str(k)))
            _walk_json(v, f"{path}.{k}", out, depth + 1)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            _walk_json(v, f"{path}[{i}]", out, depth + 1)
    elif node is not None:
        out.append((path, str(node)))


def _body_locations(body: bytes, content_type: str) -> list[tuple[str, str]]:
    text = body.decode("utf-8", errors="replace")
    out: list[tuple[str, str]] = []
    ct = (content_type or "").lower()
    if "json" in ct or text.lstrip()[:1] in ("{", "["):
        try:
            _walk_json(json.loads(text), "$", out)
        except (ValueError, RecursionError):
            pass
    elif "application/x-www-form-urlencoded" in ct:
        out.extend((f"form:{k}", v) for k, v in parse_qsl(text, keep_blank_values=True))
    out.append(("body", text))   # raw body last: catches anything the parsers missed
    return out


def inspect_get_for_xss(raw_path: str, raw_query: str) -> list[Finding]:
    locations = [("path", raw_path)]
    locations += [(f"query:{k}", v) for k, v in parse_qsl(raw_query, keep_blank_values=True)]
    locations.append(("query", raw_query))
    return _scan(XSS_RULES, locations, _xss_variants)


def inspect_post_for_sqli(raw_query: str, body: bytes, content_type: str) -> list[Finding]:
    locations = [(f"query:{k}", v) for k, v in parse_qsl(raw_query, keep_blank_values=True)]
    locations += _body_locations(body, content_type)
    return _scan(SQLI_RULES, locations, _sql_variants)


def max_severity(findings: list[Finding]) -> str:
    return max((f.rule.severity for f in findings), key=SEVERITY_ORDER.__getitem__)