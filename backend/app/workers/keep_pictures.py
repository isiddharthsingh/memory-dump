from __future__ import annotations

import argparse
import asyncio
import logging
import sys
import uuid
from dataclasses import dataclass

import structlog
from sqlalchemy import func, or_, select, update

from app import kv, thumbnails
from app.db.models import Item, User
from app.db.session import get_engine, get_sessionmaker
from app.extractors import instagram
from app.logging_setup import configure_logging
from app.workers.ingest import draw_link, keep_picture

log = logging.getLogger(__name__)

PAGE_PAUSE_S = 2.0


@dataclass
class Counts:
    kept: int = 0
    skipped: int = 0
    failed: int = 0


async def keep_pictures(user_id: uuid.UUID | None = None) -> Counts:
    consented = select(User.id).where(User.ai_consent_at.is_not(None))
    wanted = [
        Item.status == "ready",
        or_(*(Item.thumbnail_url.contains(host) for host in thumbnails.EXPIRING_HOSTS)),
    ]
    if user_id is not None:
        wanted.append(Item.user_id == user_id)
    stmt = (
        select(Item.id, Item.user_id, Item.url, Item.source, Item.thumbnail_url)
        .where(*wanted, Item.user_id.in_(consented))
        .order_by(Item.created_at)
    )
    async with get_sessionmaker()() as session:
        rows = [
            r for r in (await session.execute(stmt)).all() if thumbnails.expires(r.thumbnail_url)
        ]
        waiting = await session.scalar(
            select(func.count()).where(*wanted, Item.user_id.not_in(consented))
        )
    if waiting:
        log.info(
            "keep_pictures: left out %d items of accounts that haven't agreed to the AI "
            "services; run again with --user <id> once one agrees",
            waiting,
        )

    counts = Counts()
    structlog.contextvars.bind_contextvars(job="keep_pictures")
    for row in rows:
        structlog.contextvars.bind_contextvars(user_id=str(row.user_id), item_id=str(row.id))
        try:
            path = await keep_picture(row.id, draw_link(row.id, row.thumbnail_url))
            if path is None and row.source == "instagram":
                if fresh := await instagram.page_picture(row.url):
                    path = await keep_picture(row.id, draw_link(row.id, *fresh))
                await asyncio.sleep(PAGE_PAUSE_S)
            if path is None:
                counts.failed += 1
                log.warning("keep_pictures: no picture for item %s", row.id)
            elif await _point_at(row.id, row.thumbnail_url, path):
                counts.kept += 1
            else:
                counts.skipped += 1
        except Exception:
            counts.failed += 1
            log.exception("keep_pictures: item %s failed", row.id)
        finally:
            structlog.contextvars.unbind_contextvars("user_id", "item_id")
    structlog.contextvars.unbind_contextvars("job")
    log.info(
        "keep_pictures: %d kept, %d skipped, %d failed", counts.kept, counts.skipped, counts.failed
    )
    return counts


async def _point_at(item_id: uuid.UUID, link: str, path: str) -> bool:
    async with get_sessionmaker()() as session:
        moved = await session.scalar(
            update(Item)
            .where(Item.id == item_id, Item.thumbnail_url == link)
            .values(thumbnail_url=path)
            .returning(Item.id)
        )
        await session.commit()
    return moved is not None


async def _main(user_id: uuid.UUID | None) -> Counts:
    try:
        return await keep_pictures(user_id)
    finally:
        await kv.close()
        await get_engine().dispose()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="python -m app.workers.keep_pictures",
        description="Keep a copy of saved items' pictures whose links expire.",
    )
    parser.add_argument("--user", type=uuid.UUID, help="only this user's items")
    args = parser.parse_args(argv)
    configure_logging()
    counts = asyncio.run(_main(args.user))
    return 1 if counts.failed else 0


if __name__ == "__main__":
    sys.exit(main())
