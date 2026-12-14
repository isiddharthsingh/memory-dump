from __future__ import annotations

import random
import uuid
from collections.abc import Sequence
from datetime import date, timedelta

from sqlalchemy import ColumnElement, Row, func, select, update
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.ext.asyncio import AsyncSession

from app.db.models import Item, ItemLine, LineDay

TRIES = 3


async def lock_lines_first(session: AsyncSession, user_id: uuid.UUID) -> None:
    await session.execute(select(func.pg_advisory_xact_lock(func.hashtext(f"lines:{user_id}"))))


def showable(user_id: uuid.UUID) -> tuple[ColumnElement[bool], ...]:
    return (
        ItemLine.user_id == user_id,
        ItemLine.text.is_not(None),
        ItemLine.hidden_at.is_(None),
        Item.status == "ready",
        ItemLine.generation == Item.ingest_generation,
    )


def choose(
    lines: Sequence[tuple[uuid.UUID, int]],
    adjacent_days: set[uuid.UUID],
    rng: random.Random | None = None,
) -> uuid.UUID | None:
    if not lines:
        return None
    pool = [line for line in lines if line[0] not in adjacent_days] or list(lines)
    fewest = min(times for _, times in pool)
    return (rng or random.Random()).choice(sorted(i for i, times in pool if times == fewest))


async def _of_day(
    session: AsyncSession, user_id: uuid.UUID, day: date
) -> Row[ItemLine, Item] | None:
    return (
        await session.execute(
            select(ItemLine, Item)
            .join(Item, Item.id == ItemLine.item_id)
            .join(LineDay, LineDay.item_id == ItemLine.item_id)
            .where(*showable(user_id), LineDay.user_id == user_id, LineDay.day == day)
        )
    ).first()


async def todays_line(
    session: AsyncSession, user_id: uuid.UUID, day: date
) -> Row[ItemLine, Item] | None:
    if (today := await _of_day(session, user_id, day)) is not None:
        return today
    await lock_lines_first(session, user_id)
    if (today := await _of_day(session, user_id, day)) is not None:
        return today
    rows = await session.execute(
        select(ItemLine.item_id, ItemLine.times_shown)
        .join(Item, Item.id == ItemLine.item_id)
        .where(*showable(user_id))
    )
    lines = {row.item_id: row.times_shown for row in rows}
    adjacent_days = set(
        (
            await session.execute(
                select(LineDay.item_id).where(
                    LineDay.user_id == user_id,
                    LineDay.day.in_([day - timedelta(days=1), day + timedelta(days=1)]),
                )
            )
        ).scalars()
    )
    for _ in range(TRIES):
        picked = choose(list(lines.items()), adjacent_days)
        if picked is None:
            return None
        still = await session.scalar(
            select(Item.id)
            .join(ItemLine, ItemLine.item_id == Item.id)
            .where(Item.id == picked, *showable(user_id))
            .with_for_update(read=True, of=Item)
        )
        if still is None:
            del lines[picked]
            continue
        await session.execute(
            update(ItemLine)
            .where(ItemLine.item_id == picked)
            .values(times_shown=ItemLine.times_shown + 1)
        )
        await session.execute(
            pg_insert(LineDay)
            .values(user_id=user_id, day=day, item_id=picked)
            .on_conflict_do_update(
                index_elements=[LineDay.user_id, LineDay.day], set_={"item_id": picked}
            )
        )
        return await _of_day(session, user_id, day)
    return None
