from __future__ import annotations

import logging
import uuid
from datetime import UTC, datetime
from typing import Any

import structlog
from sqlalchemy import or_, select, text, update
from sqlalchemy.ext.asyncio import AsyncSession

from app.ai.clients import claude_json
from app.ai.synthesize import WIKILINK_RE, embed_page_chunks, relink
from app.db.models import TopicPage, TopicPageChunk
from app.db.session import get_sessionmaker
from app.errors import AccountRefusal, Refused
from app.queue import enqueue, forget_job_id
from app.workers.jobs import job, user_ids
from app.workers.synthesize import lock_wiki, read_pages, replace_chunks, retry_or_give_up

log = logging.getLogger(__name__)

MERGE_SYSTEM = """You inspect a list of topic slugs from a personal wiki \
and propose merges for slugs that clearly cover the same concept. Return an \
empty list of merges when none do.

Rules:
- Only merge near-duplicates (e.g. "rust-async" + "async-rust"). Be
  conservative — when in doubt, don't merge.
- "keep" is the slug to retain; "absorb" lists slugs whose content
  should be merged into "keep" and then deleted.
- Both "keep" and every "absorb" slug must exist in the input list.
"""

_MERGES_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "merges": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "keep": {"type": "string"},
                    "absorb": {"type": "array", "items": {"type": "string"}},
                },
                "required": ["keep", "absorb"],
                "additionalProperties": False,
            },
        }
    },
    "required": ["merges"],
    "additionalProperties": False,
}


@job
async def compact_topics(ctx: dict[str, Any]) -> str:
    day = datetime.now(UTC).date().isoformat()
    queued = 0
    async for user_id in user_ids():
        await enqueue(
            "compact_user", str(user_id), _job_id=f"compact:{user_id}:{day}", pool=ctx.get("redis")
        )
        queued += 1
    log.info("compact: queued %d user(s)", queued)
    return f"queued:{queued}"


@job
async def compact_user(ctx: dict[str, Any], user_id: str) -> str:
    uid = uuid.UUID(user_id)
    structlog.contextvars.bind_contextvars(user_id=user_id)
    try:
        forgets = await _requeue_forgets(ctx, uid)
        merged = await _merge_duplicates(uid)
    except Exception as exc:
        retry_or_give_up(ctx, exc, f"compact {user_id}")
        return "failed"
    return f"forgets:{forgets},merged:{merged}"


async def _requeue_forgets(ctx: dict[str, Any], user_id: uuid.UUID) -> int:
    async with get_sessionmaker()() as session:
        rows = await session.execute(
            text(
                """
                SELECT DISTINCT s.id
                FROM topic_pages tp, unnest(tp.source_item_ids) AS s(id)
                WHERE tp.user_id = :uid
                  AND NOT EXISTS (SELECT 1 FROM items i WHERE i.id = s.id)
                """
            ),
            {"uid": user_id},
        )
        gone = list(rows.scalars())
    for item_id in gone:
        await enqueue(
            "forget_item",
            str(user_id),
            str(item_id),
            _job_id=forget_job_id(item_id),
            pool=ctx.get("redis"),
        )
    if gone:
        log.info("compact: queued forget_item again for %d deleted item(s)", len(gone))
    return len(gone)


async def _merge_duplicates(user_id: uuid.UUID) -> int:
    async with get_sessionmaker()() as session:
        slugs = sorted(
            (
                await session.execute(select(TopicPage.slug).where(TopicPage.user_id == user_id))
            ).scalars()
        )
    if len(slugs) < 4:
        return 0

    try:
        plan = await claude_json(
            purpose="compact",
            schema=_MERGES_SCHEMA,
            effort="medium",
            job="analysis",
            max_tokens=8_000,
            system=MERGE_SYSTEM,
            messages=[{"role": "user", "content": "Slugs:\n" + "\n".join(slugs)}],
        )
    except (ValueError, Refused, AccountRefusal) as exc:
        log.warning("compact: no merge plan: %s", exc)
        return 0

    merged = 0
    for merge in plan.get("merges") or []:
        keep = merge.get("keep")
        absorb = merge.get("absorb") or []
        if not isinstance(keep, str) or not isinstance(absorb, list):
            continue
        merged += await _merge(
            user_id, keep, [s for s in absorb if isinstance(s, str) and s != keep]
        )
    log.info("compact: merged %d page(s)", merged)
    return merged


async def _merge(user_id: uuid.UUID, keep: str, absorb: list[str]) -> int:
    pages = await read_pages(user_id, [keep, *absorb])
    if keep not in pages:
        return 0
    dups = [pages[s] for s in absorb if s in pages]
    if not dups:
        return 0

    body = pages[keep].body_md
    for dup in dups:
        body = body.rstrip() + f"\n\n## Merged from {dup.slug}\n\n" + dup.body_md.strip()
    body = relink(body, {dup.slug: keep for dup in dups})
    chunks = await embed_page_chunks(body, pages[keep].title)
    versions = {p.slug: (p.id, p.version) for p in (pages[keep], *dups)}

    async with get_sessionmaker()() as session:
        await lock_wiki(session, user_id)
        current = {
            p.slug: p
            for p in (
                await session.execute(
                    select(TopicPage).where(
                        TopicPage.user_id == user_id, TopicPage.slug.in_(list(versions))
                    )
                )
            ).scalars()
        }
        if {slug: (p.id, p.version) for slug, p in current.items()} != versions:
            log.info("compact: %s changed meanwhile, merging it another night", keep)
            return 0
        kept = current[keep]
        kept.body_md = body
        kept.backlinks = sorted(set(WIKILINK_RE.findall(body)) - {keep}) or None
        kept.version = (kept.version or 1) + 1
        source_ids = list(kept.source_item_ids or [])
        corrections = list(kept.corrections or [])
        for dup in dups:
            for sid in current[dup.slug].source_item_ids or []:
                if sid not in source_ids:
                    source_ids.append(sid)
            corrections += current[dup.slug].corrections or []
            await session.delete(current[dup.slug])
        kept.source_item_ids = source_ids
        kept.corrections = sorted(corrections, key=lambda c: c["at"]) or None
        await replace_chunks(session, kept, chunks)
        await _point_links(session, user_id, {dup.slug: keep for dup in dups}, skip=set(versions))
        await session.commit()
    return len(dups)


async def _point_links(
    session: AsyncSession, user_id: uuid.UUID, moved: dict[str, str], skip: set[str]
) -> None:
    linking = await session.execute(
        select(TopicPage.id, TopicPage.slug, TopicPage.body_md).where(
            TopicPage.user_id == user_id,
            TopicPage.slug.not_in(skip),
            or_(*(TopicPage.body_md.contains(f"[[{slug}]]") for slug in moved)),
        )
    )
    for page_id, slug, body in linking.all():
        body = relink(body, moved)
        await session.execute(
            update(TopicPage)
            .where(TopicPage.id == page_id)
            .values(
                body_md=body,
                backlinks=sorted(set(WIKILINK_RE.findall(body)) - {slug}) or None,
                version=TopicPage.version + 1,
                updated_at=TopicPage.updated_at,
            )
        )
        chunks = await session.execute(
            select(TopicPageChunk.id, TopicPageChunk.text).where(
                TopicPageChunk.topic_page_id == page_id
            )
        )
        for chunk_id, chunk in chunks.all():
            if (moved_chunk := relink(chunk, moved)) != chunk:
                await session.execute(
                    update(TopicPageChunk)
                    .where(TopicPageChunk.id == chunk_id)
                    .values(text=moved_chunk)
                )
