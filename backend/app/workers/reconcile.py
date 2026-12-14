from __future__ import annotations

import logging
import time
import uuid
from datetime import timedelta
from typing import Any

from arq.constants import default_queue_name
from sqlalchemy import delete, func, select, update

from app.db.models import TOMBSTONE_DAYS, Item, ItemTombstone, User
from app.db.session import get_sessionmaker
from app.metrics import QUEUE_JOBS, QUEUE_OLDEST_SECONDS
from app.queue import enqueue, enqueue_ingest, line_job_id, synthesize_job_id
from app.storage import ABANDONED_AFTER_S, get_storage
from app.workers.jobs import JOB_TIMEOUT_S, job
from app.workers.line import read_for_its_save, worth_a_line

log = logging.getLogger(__name__)

PENDING_AFTER = timedelta(minutes=10)
PROCESSING_AFTER = timedelta(seconds=JOB_TIMEOUT_S + 300)
WIKI_PENDING_AFTER = timedelta(minutes=30)
LINE_PENDING_AFTER = timedelta(minutes=10)
LINE_LOOKBACK = timedelta(days=1)
BATCH = 500


@job
async def requeue_stuck(ctx: dict[str, Any]) -> str:
    pool = ctx.get("redis")
    async with get_sessionmaker()() as session:
        pending = (
            await session.execute(
                select(Item.id, Item.ingest_generation, Item.url, Item.updated_at)
                .where(Item.status == "pending", Item.updated_at < func.now() - PENDING_AFTER)
                .order_by(Item.updated_at)
                .limit(BATCH)
            )
        ).all()
        timed_out = (
            (
                await session.execute(
                    update(Item)
                    .where(
                        Item.status == "processing", Item.updated_at < func.now() - PROCESSING_AFTER
                    )
                    .values(status="failed", error="TimeoutError: saving it took too long")
                    .returning(Item.id)
                )
            )
            .scalars()
            .all()
        )
        unsynthesized = (
            await session.execute(
                select(Item.id, Item.ingest_generation)
                .where(
                    Item.wiki_status == "pending",
                    Item.status == "ready",
                    Item.updated_at < func.now() - WIKI_PENDING_AFTER,
                )
                .limit(BATCH)
            )
        ).all()
        unread = (
            await session.execute(
                select(Item.id, Item.ingest_generation, Item.kind, Item.topics, Item.tags)
                .where(
                    Item.status == "ready",
                    Item.updated_at < func.now() - LINE_PENDING_AFTER,
                    Item.updated_at > func.now() - LINE_LOOKBACK,
                    ~read_for_its_save(),
                    Item.user_id.in_(select(User.id).where(User.ai_consent_at.is_not(None))),
                )
                .limit(BATCH)
            )
        ).all()
        tombstones = (
            (
                await session.execute(
                    delete(ItemTombstone)
                    .where(ItemTombstone.deleted_at < func.now() - timedelta(days=TOMBSTONE_DAYS))
                    .returning(ItemTombstone.item_id)
                )
            )
            .scalars()
            .all()
        )
        await session.commit()

    requeued = 0
    for item_id, generation, url, _ in pending:
        upload = url.startswith("file://")
        if await enqueue_ingest(item_id, generation, upload=upload, pool=pool) is not None:
            requeued += 1
    resynthesized = 0
    for item_id, generation in unsynthesized:
        job_id = synthesize_job_id(item_id, generation)
        if await enqueue("synthesize_topics", str(item_id), _job_id=job_id, pool=pool) is not None:
            resynthesized += 1

    reread = 0
    for item_id, generation, kind, topics, tags in unread:
        if not worth_a_line(kind, topics, tags):
            continue
        job_id = line_job_id(item_id, generation)
        if (
            await enqueue("line_item", str(item_id), generation, _job_id=job_id, pool=pool)
            is not None
        ):
            reread += 1

    summary = (
        f"requeued:{requeued},timed_out:{len(timed_out)},"
        f"resynthesized:{resynthesized},reread:{reread},tombstones:{len(tombstones)}"
    )
    if requeued or timed_out or resynthesized or reread:
        log.warning("reconcile: %s", summary)
    return summary


@job
async def sweep_files(ctx: dict[str, Any]) -> str:
    return f"swept:{await _sweep_files()}"


async def _sweep_files() -> int:
    store = get_storage()
    owners = {key: _owner(key) for key in await store.keys_older_than(ABANDONED_AFTER_S)}
    ids = list({item_id for item_id in owners.values() if item_id is not None})
    live: set[uuid.UUID] = set()
    async with get_sessionmaker()() as session:
        for start in range(0, len(ids), BATCH):
            batch = ids[start : start + BATCH]
            live.update(
                (await session.execute(select(Item.id).where(Item.id.in_(batch)))).scalars()
            )
    orphans = [key for key, item_id in owners.items() if item_id not in live]
    for key in orphans:
        await store.delete(key)
    return len(orphans)


def _owner(key: str) -> uuid.UUID | None:
    try:
        return uuid.UUID(key.partition(".")[0])
    except ValueError:
        return None


async def observe_queue(ctx: dict[str, Any]) -> None:
    redis = ctx["redis"]
    QUEUE_JOBS.set(await redis.zcard(default_queue_name))
    # Scores are when each job is due; the lowest is the one waiting longest.
    oldest = await redis.zrange(default_queue_name, 0, 0, withscores=True)
    waited = time.time() - oldest[0][1] / 1000 if oldest else 0
    QUEUE_OLDEST_SECONDS.set(max(waited, 0))
