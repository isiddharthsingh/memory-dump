from __future__ import annotations

import uuid
from datetime import datetime
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException, status
from pydantic import BaseModel
from sqlalchemy import func, text, update
from sqlalchemy.ext.asyncio import AsyncSession
from supertokens_python.asyncio import delete_user, get_user

from app.auth.supertokens import BAD_PHONE, MAX_FIELD_LEN, phone_number
from app.db.models import User
from app.db.session import get_session
from app.deps import get_current_user

router = APIRouter(prefix="/auth", tags=["auth"])


class UserOut(BaseModel):
    id: uuid.UUID
    email: str
    display_name: str | None
    phone: str | None
    created_at: datetime
    ai_consent_at: datetime | None


class ProfileIn(BaseModel):
    name: str | None = None
    phone: str | None = None


async def _profile(user: User) -> UserOut:
    # The email lives in SuperTokens, which can change it from the dashboard.
    st_user = await get_user(str(user.id))
    return UserOut(
        id=user.id,
        email=st_user.emails[0] if st_user and st_user.emails else "",
        display_name=user.display_name,
        phone=user.phone,
        created_at=user.created_at,
        ai_consent_at=user.ai_consent_at,
    )


@router.get("/me", response_model=UserOut)
async def me(current_user: Annotated[User, Depends(get_current_user)]) -> UserOut:
    return await _profile(current_user)


@router.patch("/me", response_model=UserOut)
async def update_me(
    body: ProfileIn,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> UserOut:
    name = body.name.strip() if body.name is not None else None
    if name is not None and not 0 < len(name) <= MAX_FIELD_LEN:
        raise _refuse(f"Name must be 1 to {MAX_FIELD_LEN} characters")
    values: dict[str, str | None] = {}
    if name is not None:
        values["display_name"] = name
    if body.phone is not None and not body.phone.strip():
        values["phone"] = None
    elif body.phone is not None:
        phone = phone_number(body.phone)
        if phone is None:
            raise _refuse(BAD_PHONE)
        values["phone"] = phone
    if values:
        await session.execute(update(User).where(User.id == current_user.id).values(**values))
        await session.commit()
        for field, value in values.items():
            setattr(current_user, field, value)
    return await _profile(current_user)


@router.put("/me/ai-consent", response_model=UserOut)
async def give_ai_consent(
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> UserOut:
    consented = (
        await session.execute(
            update(User)
            .where(User.id == current_user.id)
            .values(ai_consent_at=func.coalesce(User.ai_consent_at, func.now()))
            .returning(User.ai_consent_at)
        )
    ).scalar_one()
    await session.commit()
    current_user.ai_consent_at = consented
    return await _profile(current_user)


@router.delete("/me/ai-consent", response_model=UserOut)
async def withdraw_ai_consent(
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> UserOut:
    await session.execute(update(User).where(User.id == current_user.id).values(ai_consent_at=None))
    await session.commit()
    current_user.ai_consent_at = None
    return await _profile(current_user)


def _refuse(detail: str) -> HTTPException:
    return HTTPException(status_code=status.HTTP_422_UNPROCESSABLE_CONTENT, detail=detail)


@router.delete("/me", status_code=status.HTTP_204_NO_CONTENT)
async def delete_me(
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> None:
    await session.execute(text("SET LOCAL statement_timeout = '5min'"))
    await session.delete(current_user)
    await session.flush()
    await delete_user(str(current_user.id))
    await session.commit()
