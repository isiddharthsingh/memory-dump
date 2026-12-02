"""This Week: the weekly page app/workers/brief.py writes about the user's
saves."""

from __future__ import annotations

from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException, Request, Response, status
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.api.cached import cached_json
from app.api.schemas import BriefOut, BriefTheme, ItemSummary
from app.briefs import referenced, without
from app.db.models import Brief, Item, User
from app.db.session import get_session
from app.deps import get_current_user

router = APIRouter(prefix="/briefs", tags=["briefs"])


@router.get("/latest", response_model=BriefOut)
async def latest_brief(
    request: Request,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> Response:
    """The caller's newest brief, with every item it names that still exists;
    404 before the first is written."""
    brief = await session.scalar(
        select(Brief)
        .where(Brief.user_id == current_user.id)
        .order_by(Brief.starts_at.desc(), Brief.created_at.desc())
        .limit(1)
    )
    if brief is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="No brief yet")
    body = brief.body
    named = referenced(body)
    items = list(
        (
            await session.execute(
                select(Item)
                .where(Item.user_id == current_user.id, Item.id.in_(named))
                .order_by(Item.created_at.desc(), Item.id.desc())
            )
        ).scalars()
    )
    # A save deleted since the brief was written is taken out here too, what
    # its sentences said with it, before forget_item has got to the brief.
    alive = {item.id for item in items}
    gone = {str(item_id).lower() for item_id in named if item_id not in alive}
    if gone:
        body = without(body, gone)
    out = BriefOut.model_validate(
        {
            "id": brief.id,
            "starts_at": brief.starts_at,
            "ends_at": brief.ends_at,
            "saves": brief.saves,
            "themes": [BriefTheme.model_validate(theme) for theme in body.get("themes") or []],
            "repeats": body.get("repeats") or [],
            "try": body.get("try") or [],
            "items": [ItemSummary.model_validate(item) for item in items],
            "created_at": brief.created_at,
        }
    )
    return cached_json(request, out)
