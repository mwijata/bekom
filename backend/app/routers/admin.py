from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response, status
from sqlalchemy import select
from sqlalchemy.orm import Session

from ..db import get_db, utcnow
from ..deps import audit, get_current_session, require_permission
from ..models import AuditLog, LoginAttempt, User, UserSession
from ..schemas import AuditLogOut, LoginAttemptOut, SessionOut

router = APIRouter(prefix="/api/admin", tags=["admin"])


@router.get("/audit-logs", response_model=list[AuditLogOut])
def audit_logs(
    action: str | None = None,
    user_id: int | None = None,
    limit: int = Query(100, ge=1, le=1000),
    _: User = Depends(require_permission("audit:read")),
    db: Session = Depends(get_db),
):
    stmt = select(AuditLog).order_by(AuditLog.id.desc()).limit(limit)
    if action:
        stmt = stmt.where(AuditLog.action == action)
    if user_id is not None:
        stmt = stmt.where(AuditLog.user_id == user_id)
    return db.scalars(stmt).all()


@router.get("/login-attempts", response_model=list[LoginAttemptOut])
def login_attempts(
    limit: int = Query(100, ge=1, le=1000),
    _: User = Depends(require_permission("audit:read")),
    db: Session = Depends(get_db),
):
    return db.scalars(select(LoginAttempt).order_by(LoginAttempt.id.desc()).limit(limit)).all()


@router.get("/sessions", response_model=list[SessionOut])
def active_sessions(
    _: User = Depends(require_permission("session:read_all")),
    current: UserSession = Depends(get_current_session),
    db: Session = Depends(get_db),
):
    rows = db.scalars(
        select(UserSession)
        .where(UserSession.revoked_at.is_(None), UserSession.expires_at > utcnow())
        .order_by(UserSession.last_seen_at.desc())
        .limit(500)
    ).all()
    return [
        SessionOut(
            id=s.id, user_id=s.user_id, username=s.user.username, created_at=s.created_at,
            last_seen_at=s.last_seen_at, expires_at=s.expires_at, ip_address=s.ip_address,
            user_agent=s.user_agent, is_current=(s.id == current.id),
        )
        for s in rows
    ]


@router.delete("/sessions/{session_id}", status_code=status.HTTP_204_NO_CONTENT)
def revoke_session(
    session_id: int,
    request: Request,
    admin: User = Depends(require_permission("session:revoke")),
    db: Session = Depends(get_db),
):
    s = db.get(UserSession, session_id)
    if s is None:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Session not found")
    if s.revoked_at is None:
        s.revoked_at = utcnow()
    audit(db, request, "session.revoke", admin.id, "session", s.id, {"target_user_id": s.user_id})
    db.commit()
    return Response(status_code=status.HTTP_204_NO_CONTENT)