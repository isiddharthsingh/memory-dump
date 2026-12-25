from __future__ import annotations

import argparse
import asyncio
import logging
import sys
import uuid
from dataclasses import dataclass

import structlog
from sqlalchemy import delete, exists, func, select

from app import kv
from app.ai import clients
from app.ai.analyze import Analysis
from app.ai.embed import chunk_text, embed_chunks
from app.ai.synthesize import embed_page_chunks
from app.db.models import Item, ItemChunk, TopicPage, TopicPageChunk, User
from app.db.session import get_engine, get_sessionmaker
from app.logging_setup import configure_logging
from app.workers.ingest import _embed_context, _text_for_embed
from app.workers.synthesize import lock_wiki, replace_chunks

log = logging.getLogger(__name__)


@dataclass
class Counts:
    items: int = 0
    items_skipped: int = 0
    items_failed: int = 0
    pages: int = 0
    pages_skipped: int = 0
    pages_failed: int = 0


def _item_input(item: Item) -> tuple[str, str | None]:
    analysis = Analysis(
        title=item.title,
        summary=item.summary,
        tags=item.tags or [],
        people=item.people or [],
        handles=item.handles or [],
        brands_products=item.brands_products or [],
        topics=item.topics or [],
    )
    return _text_for_embed(analysis, item.raw_text), _embed_context(item.title, item.summary)


async def reembed_item(item_id: uuid.UUID) -> bool:
    Session = get_sessionmaker()
    async with Session() as session:
        item = await session.get(Item, item_id)
        if item is None or item.status != "ready":
            return False
        user_id, generation = item.user_id, item.ingest_generation
        text, context = _item_input(item)
    structlog.contextvars.bind_contextvars(user_id=str(user_id), item_id=str(item_id))

    chunks = chunk_text(text)
    embeddings = await embed_chunks(chunks, context)

    async with Session() as session:
        item = (
            await session.execute(select(Item).where(Item.id == item_id).with_for_update())
        ).scalar_one_or_none()
        if item is None or item.status != "ready" or item.ingest_generation != generation:
            return False
        await session.execute(delete(ItemChunk).where(ItemChunk.item_id == item_id))
        session.add_all(
            ItemChunk(item_id=item_id, user_id=user_id, ord=i, text=chunk, embedding=vec)
            for i, (chunk, vec) in enumerate(zip(chunks, embeddings, strict=True))
        )
        await session.commit()
    return True


async def reembed_page(page_id: uuid.UUID) -> bool:
    Session = get_sessionmaker()
    async with Session() as session:
        page = await session.get(TopicPage, page_id)
        if page is None:
            return False
        user_id, version, body, title = page.user_id, page.version, page.body_md, page.title
    structlog.contextvars.bind_contextvars(user_id=str(user_id), page_id=str(page_id))

    chunks = await embed_page_chunks(body, title)

    async with Session() as session:
        await lock_wiki(session, user_id)
        page = await session.get(TopicPage, page_id)
        if page is None or page.version != version:
            return False
        await replace_chunks(session, page, chunks)
        await session.commit()
    return True


async def reembed(user_id: uuid.UUID | None = None) -> Counts:
    consented = select(User.id).where(User.ai_consent_at.is_not(None))
    items = (
        select(Item.id)
        .where(Item.status == "ready", Item.user_id.in_(consented))
        .order_by(Item.created_at)
    )
    pages = (
        select(TopicPage.id)
        .where(
            exists().where(TopicPageChunk.topic_page_id == TopicPage.id),
            TopicPage.user_id.in_(consented),
        )
        .order_by(TopicPage.updated_at)
    )
    left_out = select(func.count(func.distinct(Item.user_id))).where(
        Item.status == "ready", Item.user_id.not_in(consented)
    )
    if user_id is not None:
        items = items.where(Item.user_id == user_id)
        pages = pages.where(TopicPage.user_id == user_id)
        left_out = left_out.where(Item.user_id == user_id)
    async with get_sessionmaker()() as session:
        item_ids = list((await session.execute(items)).scalars())
        page_ids = list((await session.execute(pages)).scalars())
        waiting = (await session.execute(left_out)).scalar_one()
        await session.commit()
    if waiting:
        log.warning(
            "reembed: %d account(s) left out, not agreed to the AI services; "
            "run again with --user <id> once one agrees",
            waiting,
        )

    counts = Counts()
    structlog.contextvars.bind_contextvars(job="reembed")
    for item_id in item_ids:
        try:
            if await reembed_item(item_id):
                counts.items += 1
            else:
                counts.items_skipped += 1
        except Exception:
            counts.items_failed += 1
            log.exception("reembed: item %s failed", item_id)
        finally:
            structlog.contextvars.unbind_contextvars("user_id", "item_id")
    for page_id in page_ids:
        try:
            if await reembed_page(page_id):
                counts.pages += 1
            else:
                counts.pages_skipped += 1
        except Exception:
            counts.pages_failed += 1
            log.exception("reembed: page %s failed", page_id)
        finally:
            structlog.contextvars.unbind_contextvars("user_id", "page_id")
    structlog.contextvars.unbind_contextvars("job")

    log.info(
        "reembed: items %d embedded, %d skipped, %d failed; "
        "pages %d embedded, %d skipped, %d failed",
        counts.items,
        counts.items_skipped,
        counts.items_failed,
        counts.pages,
        counts.pages_skipped,
        counts.pages_failed,
    )
    return counts


async def _main(user_id: uuid.UUID | None) -> Counts:
    try:
        return await reembed(user_id)
    finally:
        await kv.close()
        await clients.close()
        await get_engine().dispose()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="python -m app.workers.reembed",
        description="Embed saved items' and wiki pages' chunks again.",
    )
    parser.add_argument("--user", type=uuid.UUID, help="only this user's items and pages")
    args = parser.parse_args(argv)
    configure_logging()
    counts = asyncio.run(_main(args.user))
    return 1 if counts.items_failed or counts.pages_failed else 0


if __name__ == "__main__":
    sys.exit(main())
