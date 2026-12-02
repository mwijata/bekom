from datetime import datetime
from typing import Any

from pydantic import BaseModel, ConfigDict, Field

from .models import User


class ORM(BaseModel):
    model_config = ConfigDict(from_attributes=True)


class RegisterIn(BaseModel):
    username: str = Field(pattern=r"^[A-Za-z0-9_.-]{3,32}$")
    display_name: str | None = Field(default=None, max_length=64)
    password: str = Field(min_length=8, max_length=128)


class LoginIn(BaseModel):
    username: str = Field(min_length=1, max_length=64)
    password: str = Field(min_length=1, max_length=128)


class UserOut(ORM):
    id: int
    username: str
    display_name: str


class MeOut(UserOut):
    roles: list[str]
    permissions: list[str]


class TokenOut(BaseModel):
    access_token: str
    token_type: str = "bearer"
    expires_at: datetime
    user: MeOut


class MessageIn(BaseModel):
    body: str = Field(min_length=1, max_length=4000)


class MessageOut(ORM):
    id: int
    conversation_id: int
    sender_id: int | None
    body: str
    created_at: datetime


class ConversationCreate(BaseModel):
    member_ids: list[int] = Field(min_length=1, max_length=50)
    title: str | None = Field(default=None, max_length=100)


class ConversationOut(BaseModel):
    id: int
    title: str | None
    is_direct: bool
    created_at: datetime
    members: list[UserOut]
    last_message: MessageOut | None


class AuditLogOut(ORM):
    id: int
    user_id: int | None
    action: str
    entity_type: str | None
    entity_id: str | None
    details: dict[str, Any] | None
    ip_address: str | None
    user_agent: str | None
    created_at: datetime


class LoginAttemptOut(ORM):
    id: int
    username_attempted: str
    user_id: int | None
    success: bool
    failure_reason: str | None
    ip_address: str | None
    user_agent: str | None
    created_at: datetime


class SessionOut(BaseModel):
    id: int
    user_id: int
    username: str
    created_at: datetime
    last_seen_at: datetime
    expires_at: datetime
    ip_address: str | None
    user_agent: str | None
    is_current: bool


def me_out(user: User) -> MeOut:
    return MeOut(
        id=user.id,
        username=user.username,
        display_name=user.display_name,
        roles=sorted(r.name for r in user.roles),
        permissions=sorted(user.permission_codes),
    )