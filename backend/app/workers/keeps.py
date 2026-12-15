from __future__ import annotations

import argparse
import asyncio
import logging
import sys
import uuid

import structlog
from sqlalchemy import select

from app import kv
from app.ai.keeps import KEPT_SOURCES, find_keeps
from app.db.models import Item, User
from app.db.session import get_engine, get_sessionmaker
from app.errors import Refused
from app.links import without_dead_links
from app.logging_setup import configure_logging

log = logging.getLogger(__name__)

AT_ONCE = 4


async def read_item(item_id: uuid.UUID) -> str:
    Session = get_sessionmaker()
    async with Session() as session:
        item = await session.scalar(
            select(Item)
            .join(User, User.id == Item.user_id)
            .where(
                Item.id == item_id,
                Item.status == "ready",
                Item.keeps.is_(None),
                User.ai_consent_at.is_not(None),
            )
        )
        if item is None:
            return "skipped"
        generation = item.ingest_generation
        title, summary, raw_text = item.title, item.summary, item.raw_text
        noted = item.share_text is not None
        structlog.contextvars.bind_contextvars(user_id=str(item.user_id), item_id=str(item_id))

    try:
        keeps = await find_keeps(title=title, summary=summary, raw_text=raw_text)
    except Refused:
        keeps = []
    if not noted:
        keeps = await without_dead_links(keeps)

    async with Session() as session:
        item = (
            await session.execute(select(Item).where(Item.id == item_id).with_for_update())
        ).scalar_one_or_none()
        if item is None or item.status != "ready" or item.ingest_generation != generation:
            return "superseded"
        item.keeps = keeps
        await session.commit()
    return "found" if keeps else "none"


async def read_all(user_id: uuid.UUID | None = None, limit: int | None = None) -> int:
    stmt = (
        select(Item.id)
        .where(
            Item.status == "ready",
            Item.source.in_(KEPT_SOURCES),
            Item.keeps.is_(None),
            Item.user_id.in_(select(User.id).where(User.ai_consent_at.is_not(None))),
        )
        .order_by(Item.created_at.desc())
    )
    if user_id is not None:
        stmt = stmt.where(Item.user_id == user_id)
    if limit is not None:
        stmt = stmt.limit(limit)
    async with get_sessionmaker()() as session:
        item_ids = list((await session.execute(stmt)).scalars())

    outcomes: dict[str, int] = {}
    gate = asyncio.Semaphore(AT_ONCE)

    async def one(item_id: uuid.UUID) -> None:
        async with gate:
            structlog.contextvars.bind_contextvars(job="keeps")
            try:
                outcome = await read_item(item_id)
            except Exception:
                outcome = "failed"
                log.exception("keeps: item %s failed", item_id)
            outcomes[outcome] = outcomes.get(outcome, 0) + 1

    await asyncio.gather(*(one(item_id) for item_id in item_ids))
    log.info("keeps: %d saves read: %s", len(item_ids), outcomes)
    return outcomes.get("failed", 0)


async def _main(user_id: uuid.UUID | None, limit: int | None) -> int:
    try:
        return await read_all(user_id, limit)
    finally:
        await kv.close()
        await get_engine().dispose()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="python -m app.workers.keeps",
        description="Find what's worth keeping in Instagram saves from before keeps.",
    )
    parser.add_argument("--user", type=uuid.UUID, help="only this user's saves")
    parser.add_argument("--limit", type=int, help="at most this many saves, newest first")
    args = parser.parse_args(argv)
    configure_logging()
    return 1 if asyncio.run(_main(args.user, args.limit)) else 0


if __name__ == "__main__":
    sys.exit(main())
