from datetime import timedelta

from fastapi import APIRouter, Depends, HTTPException, Request, Response, status
from sqlalchemy import func, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from ..config import settings
from ..db import get_db, utcnow
from ..deps import audit, client_ip, get_current_session, get_current_user, user_agent
from ..models import LoginAttempt, Role, User, UserSession
from ..schemas import LoginIn, MeOut, RegisterIn, TokenOut, me_out
from ..security import DUMMY_HASH, hash_password, hash_token, new_session_token, verify_password

router = APIRouter(prefix="/api/auth", tags=["auth"])


@router.post("/register", response_model=MeOut, status_code=status.HTTP_201_CREATED)
def register(data: RegisterIn, request: Request, db: Session = Depends(get_db)):
    username = data.username.lower()
    if db.scalar(select(User.id).where(User.username == username)):
        raise HTTPException(status.HTTP_409_CONFLICT, "Username already taken")

    role = db.scalar(select(Role).where(Role.name == "user"))
    user = User(
        username=username,
        display_name=(data.display_name or "").strip() or data.username,
        password_hash=hash_password(data.password),
        roles=[role],
    )
    db.add(user)
    try:
        db.flush()
    except IntegrityError:
        db.rollback()
        raise HTTPException(status.HTTP_409_CONFLICT, "Username already taken")

    audit(db, request, "user.register", user_id=user.id, entity_type="user", entity_id=user.id)
    db.commit()
    return me_out(user)


@router.post("/login", response_model=TokenOut)
def login(data: LoginIn, request: Request, db: Session = Depends(get_db)):
    username = data.username.strip().lower()
    ip, ua = client_ip(request), user_agent(request)

    def fail(reason: str, user_id: int | None = None, code: int = 401, msg: str = "Invalid username or password"):
        db.add(LoginAttempt(username_attempted=username, user_id=user_id, success=False,
                            failure_reason=reason, ip_address=ip, user_agent=ua))
        audit(db, request, "auth.login_failed", user_id=user_id, details={"username": username, "reason": reason})
        db.commit()
        raise HTTPException(code, msg)

    since = utcnow() - timedelta(minutes=settings.lockout_minutes)
    recent_failures = db.scalar(
        select(func.count()).select_from(LoginAttempt).where(
            LoginAttempt.username_attempted == username,
            LoginAttempt.success.is_(False),
            LoginAttempt.failure_reason != "locked_out",
            LoginAttempt.created_at >= since,
        )
    )
    if recent_failures >= settings.max_failed_logins:
        fail("locked_out", code=429, msg="Too many failed attempts, try again later")

    user = db.scalar(select(User).where(User.username == username))
    if user is None:
        verify_password(DUMMY_HASH, data.password)
        fail("unknown_user")
    if not verify_password(user.password_hash, data.password):
        fail("bad_password", user.id)
    if not user.is_active:
        fail("inactive", user.id)

    token = new_session_token()
    now = utcnow()
    session = UserSession(
        user_id=user.id,
        token_hash=hash_token(token),
        created_at=now,
        last_seen_at=now,
        expires_at=now + timedelta(minutes=settings.session_ttl_minutes),
        ip_address=ip,
        user_agent=ua,
    )
    user.last_login_at = now
    db.add(session)
    db.add(LoginAttempt(username_attempted=username, user_id=user.id, success=True, ip_address=ip, user_agent=ua))
    db.flush()
    audit(db, request, "auth.login", user_id=user.id, entity_type="session", entity_id=session.id)
    db.commit()
    return TokenOut(access_token=token, expires_at=session.expires_at, user=me_out(user))


@router.post("/logout", status_code=status.HTTP_204_NO_CONTENT)
def logout(request: Request, session: UserSession = Depends(get_current_session), db: Session = Depends(get_db)):
    session.revoked_at = utcnow()
    audit(db, request, "auth.logout", user_id=session.user_id, entity_type="session", entity_id=session.id)
    db.commit()
    return Response(status_code=status.HTTP_204_NO_CONTENT)


@router.get("/me", response_model=MeOut)
def me(user: User = Depends(get_current_user)):
    return me_out(user)