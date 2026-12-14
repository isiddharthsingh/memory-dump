from __future__ import annotations

import uuid
from datetime import UTC, date, datetime
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response, status
from sqlalchemy import func, update
from sqlalchemy.ext.asyncio import AsyncSession

from app.api.cached import cached_json
from app.api.schemas import ItemSummary, LineOut
from app.db.models import ItemLine, User
from app.db.session import get_session
from app.deps import get_current_user
from app.lines import lock_lines_first, todays_line

router = APIRouter(prefix="/lines", tags=["lines"])

DAYS_FROM_SERVER = 2


@router.get("/today", response_model=LineOut)
async def today(
    request: Request,
    day: Annotated[date, Query(description="the caller's day, which turns at 5 am local")],
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> Response:
    if abs((day - datetime.now(UTC).date()).days) > DAYS_FROM_SERVER:
        raise HTTPException(status_code=422, detail="That day is too far from today")
    row = await todays_line(session, current_user.id, day)
    await session.commit()
    if row is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="No line yet")
    line, item = row
    assert line.text is not None
    out = LineOut(
        item_id=line.item_id,
        day=day,
        text=line.text,
        meaning=line.meaning,
        said_by=line.said_by,
        posted_by=line.posted_by,
        language=line.language,
        item=ItemSummary.model_validate(item),
    )
    return cached_json(request, out)


@router.post("/{item_id}/hide", status_code=status.HTTP_204_NO_CONTENT)
async def hide(
    item_id: uuid.UUID,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> None:
    await lock_lines_first(session, current_user.id)
    hidden = await session.scalar(
        update(ItemLine)
        .where(ItemLine.item_id == item_id, ItemLine.user_id == current_user.id)
        .values(hidden_at=func.now())
        .returning(ItemLine.item_id)
    )
    if hidden is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="No such line")
    await session.commit()
