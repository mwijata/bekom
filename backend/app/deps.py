from typing import Any

from fastapi import Depends, HTTPException, Request, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from sqlalchemy import select
from sqlalchemy.orm import Session

from .db import get_db, utcnow
from .models import AuditLog, User, UserSession
from .security import hash_token

bearer = HTTPBearer(auto_error=False)
LAST_SEEN_RESOLUTION_S = 60


def client_ip(request: Request) -> str:
    # nginx on the client tier sets X-Real-IP to the TCP peer it saw.
    # The app tier is not published outside the overlay network, so only nginx can set it.
    return request.headers.get("x-real-ip") or (request.client.host if request.client else "unknown")


def user_agent(request: Request) -> str:
    return (request.headers.get("user-agent") or "")[:255]


def audit(
    db: Session,
    request: Request,
    action: str,
    user_id: int | None = None,
    entity_type: str | None = None,
    entity_id: Any = None,
    details: dict | None = None,
) -> None:
    """Queue an audit entry; the caller commits."""
    db.add(
        AuditLog(
            user_id=user_id,
            action=action,
            entity_type=entity_type,
            entity_id=str(entity_id) if entity_id is not None else None,
            details=details or {},
            ip_address=client_ip(request),
            user_agent=user_agent(request),
        )
    )


def get_current_session(
    creds: HTTPAuthorizationCredentials | None = Depends(bearer),
    db: Session = Depends(get_db),
) -> UserSession:
    unauthorized = HTTPException(
        status.HTTP_401_UNAUTHORIZED, "Not authenticated", headers={"WWW-Authenticate": "Bearer"}
    )
    if creds is None:
        raise unauthorized

    session = db.scalar(select(UserSession).where(UserSession.token_hash == hash_token(creds.credentials)))
    now = utcnow()
    if (
        session is None
        or session.revoked_at is not None
        or session.expires_at <= now
        or not session.user.is_active
    ):
        raise unauthorized

    if (now - session.last_seen_at).total_seconds() > LAST_SEEN_RESOLUTION_S:
        session.last_seen_at = now
        db.commit()
    return session


def get_current_user(session: UserSession = Depends(get_current_session)) -> User:
    return session.user


def require_permission(code: str):
    def dependency(user: User = Depends(get_current_user)) -> User:
        if code not in user.permission_codes:
            raise HTTPException(status.HTTP_403_FORBIDDEN, f"Missing permission: {code}")
        return user

    return dependency