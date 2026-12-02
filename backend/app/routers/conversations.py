from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response, status
from sqlalchemy import func, select
from sqlalchemy.orm import Session

from ..db import get_db
from ..deps import audit, get_current_user, require_permission
from ..models import Conversation, ConversationMember, Message, User
from ..schemas import ConversationCreate, ConversationOut, MessageIn, MessageOut, UserOut

router = APIRouter(prefix="/api/conversations", tags=["conversations"])


def _conversation_for_member(db: Session, conversation_id: int, user_id: int) -> Conversation:
    conv = db.get(Conversation, conversation_id)
    if conv is None or not any(m.user_id == user_id for m in conv.members):
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Conversation not found")
    return conv


def _to_out(db: Session, conv: Conversation) -> ConversationOut:
    last = db.scalar(
        select(Message).where(Message.conversation_id == conv.id).order_by(Message.id.desc()).limit(1)
    )
    return ConversationOut(
        id=conv.id,
        title=conv.title,
        is_direct=conv.is_direct,
        created_at=conv.created_at,
        members=[UserOut.model_validate(m.user) for m in conv.members],
        last_message=MessageOut.model_validate(last) if last else None,
    )


def _find_direct(db: Session, a: int, b: int) -> Conversation | None:
    conv_id = db.scalar(
        select(Conversation.id)
        .join(Conversation.members)
        .where(Conversation.is_direct.is_(True), ConversationMember.user_id.in_([a, b]))
        .group_by(Conversation.id)
        .having(func.count(ConversationMember.user_id) == 2)
        .limit(1)
    )
    return db.get(Conversation, conv_id) if conv_id else None


@router.get("", response_model=list[ConversationOut])
def list_conversations(user: User = Depends(get_current_user), db: Session = Depends(get_db)):
    convs = db.scalars(
        select(Conversation).join(Conversation.members).where(ConversationMember.user_id == user.id)
    ).all()
    out = [_to_out(db, c) for c in convs]
    out.sort(key=lambda c: c.last_message.created_at if c.last_message else c.created_at, reverse=True)
    return out


@router.post("", response_model=ConversationOut, status_code=status.HTTP_201_CREATED)
def create_conversation(
    data: ConversationCreate,
    request: Request,
    response: Response,
    user: User = Depends(require_permission("conversation:create")),
    db: Session = Depends(get_db),
):
    other_ids = sorted(set(data.member_ids) - {user.id})
    if not other_ids:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "Add at least one other user")
    found = db.scalars(select(User.id).where(User.id.in_(other_ids), User.is_active.is_(True))).all()
    if len(found) != len(other_ids):
        raise HTTPException(status.HTTP_404_NOT_FOUND, "One or more users not found")

    is_direct = len(other_ids) == 1 and not data.title
    if is_direct:
        existing = _find_direct(db, user.id, other_ids[0])
        if existing:
            response.status_code = status.HTTP_200_OK
            return _to_out(db, existing)

    conv = Conversation(title=data.title, is_direct=is_direct, created_by_id=user.id)
    conv.members = [ConversationMember(user_id=uid) for uid in [user.id, *other_ids]]
    db.add(conv)
    db.flush()
    audit(db, request, "conversation.create", user.id, "conversation", conv.id,
          {"member_ids": [user.id, *other_ids], "is_direct": is_direct})
    db.commit()
    return _to_out(db, conv)


@router.get("/{conversation_id}/messages", response_model=list[MessageOut])
def list_messages(
    conversation_id: int,
    after_id: int | None = None,
    limit: int = Query(50, ge=1, le=200),
    user: User = Depends(get_current_user),
    db: Session = Depends(get_db),
):
    _conversation_for_member(db, conversation_id, user.id)
    stmt = select(Message).where(Message.conversation_id == conversation_id)
    if after_id:
        return db.scalars(stmt.where(Message.id > after_id).order_by(Message.id.asc()).limit(limit)).all()
    latest = db.scalars(stmt.order_by(Message.id.desc()).limit(limit)).all()
    return list(reversed(latest))


@router.post("/{conversation_id}/messages", response_model=MessageOut, status_code=status.HTTP_201_CREATED)
def send_message(
    conversation_id: int,
    data: MessageIn,
    request: Request,
    user: User = Depends(require_permission("message:send")),
    db: Session = Depends(get_db),
):
    _conversation_for_member(db, conversation_id, user.id)
    body = data.body.strip()
    if not body:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "Message is empty")
    msg = Message(conversation_id=conversation_id, sender_id=user.id, body=body)
    db.add(msg)
    db.flush()
    audit(db, request, "message.send", user.id, "message", msg.id,
          {"conversation_id": conversation_id, "length": len(body)})
    db.commit()
    return msg