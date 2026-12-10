from __future__ import annotations

import logging
import uuid
from typing import Any

import structlog

from app.ai import routing
from app.ai import synthesize as ai
from app.ai.synthesize import WIKILINK_RE
from app.db.models import TopicPage
from app.db.session import get_sessionmaker
from app.workers.jobs import job
from app.workers.synthesize import (
    MAX_ROUNDS,
    WikiBusy,
    correction_texts,
    lock_wiki,
    page_slugs,
    replace_chunks,
    retry_or_give_up,
)

log = logging.getLogger(__name__)


@job
async def correct_page(ctx: dict[str, Any], user_id: str, page_id: str) -> str:
    structlog.contextvars.bind_contextvars(user_id=user_id, page_id=page_id)
    try:
        for _ in range(MAX_ROUNDS):
            outcome = await _correct(uuid.UUID(user_id), uuid.UUID(page_id))
            if outcome is not None:
                return outcome
        raise WikiBusy(f"page {page_id} kept changing")
    except Exception as exc:
        retry_or_give_up(ctx, exc, f"correct {page_id}")
        return "failed"


async def _correct(user_id: uuid.UUID, page_id: uuid.UUID) -> str | None:
    Session = get_sessionmaker()
    async with Session() as session:
        page = await session.get(TopicPage, page_id)
        if page is None or page.user_id != user_id:
            return "gone"
        corrections = correction_texts(page)
        if not corrections or not page.source_item_ids:
            return "nothing"
        version, slug, title, body = page.version, page.slug, page.title, page.body_md
        alive = await page_slugs(session, user_id)

    await routing.voyage()
    rewritten = await ai.correct_page(slug=slug, title=title, body=body, corrections=corrections)
    if rewritten is None:
        log.warning("correct: no rewrite of %s; its corrections wait for the next patch", slug)
        return "kept"
    rewritten = ai.unlink_missing(rewritten, alive)
    if rewritten == body:
        return "unchanged"
    chunks = await ai.embed_page_chunks(rewritten, title)

    async with Session() as session:
        await lock_wiki(session, user_id)
        page = await session.get(TopicPage, page_id)
        if page is None:
            return "gone"
        links = set(WIKILINK_RE.findall(rewritten))
        if page.version != version or not links <= await page_slugs(session, user_id):
            return None
        page.body_md = rewritten
        page.backlinks = sorted(set(WIKILINK_RE.findall(rewritten)) - {slug}) or None
        page.version = version + 1
        await replace_chunks(session, page, chunks)
        await session.commit()
    log.info("correct: rewrote %s for %d correction(s)", slug, len(corrections))
    return "rewritten"
