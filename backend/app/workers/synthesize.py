from __future__ import annotations

import asyncio
import logging
import re
import uuid
from dataclasses import dataclass
from typing import Any

import structlog
from sqlalchemy import Text, delete, func, or_, select, text, update
from sqlalchemy.exc import DBAPIError
from sqlalchemy.ext.asyncio import AsyncSession

from app.ai import routing
from app.ai.synthesize import (
    WIKILINK_RE,
    PatchedPage,
    embed_page_chunks,
    forget_in_body,
    patch_page,
    propose_slugs,
    remove_from_page,
    unlink_missing,
)
from app.briefs import forget_in_briefs
from app.config import get_settings
from app.db.models import Chat, Item, TopicPage, TopicPageChunk
from app.db.session import get_sessionmaker
from app.errors import AccountRefusal, is_transient
from app.workers.jobs import job, last_try, later, only_job

log = logging.getLogger(__name__)

_ANSWER_MARKER_RE = re.compile(r"\s*\[(item|wiki):([^\]]+)\]")

MAX_ROUNDS = 3
# By then Claude has begun the first page, and the second can read what it cached of the prompt.
HEAD_START_S = 4
# Jobs get three quarters of the limit: with fewer, four jobs and a page ahead would not all fit.
AHEAD_MIN_CALLS = 7


class WikiBusy(Exception):
    pass


class _NotDeletedYet(Exception):
    pass


class _PageChanged(Exception):
    pass


async def lock_wiki(session: AsyncSession, user_id: uuid.UUID) -> None:
    await session.execute(text("SET LOCAL lock_timeout = '30s'"))
    try:
        await session.execute(select(func.pg_advisory_xact_lock(func.hashtext(f"wiki:{user_id}"))))
    except DBAPIError as exc:
        if getattr(exc.orig, "sqlstate", None) != "55P03":  # lock_not_available
            raise
        raise WikiBusy(f"wiki of {user_id} is locked") from exc
    await session.execute(text("SET LOCAL lock_timeout TO DEFAULT"))


async def page_slugs(session: AsyncSession, user_id: uuid.UUID) -> set[str]:
    return set(
        (await session.execute(select(TopicPage.slug).where(TopicPage.user_id == user_id)))
        .scalars()
        .all()
    )


async def read_pages(user_id: uuid.UUID, slugs: list[str]) -> dict[str, TopicPage]:
    async with get_sessionmaker()() as session:
        pages = (
            await session.execute(
                select(TopicPage).where(TopicPage.user_id == user_id, TopicPage.slug.in_(slugs))
            )
        ).scalars()
        return {p.slug: p for p in pages}


def correction_texts(page: TopicPage) -> list[str]:
    return [c["text"] for c in page.corrections or []]


async def replace_chunks(
    session: AsyncSession, page: TopicPage, chunks_with_emb: list[tuple[str, list[float]]]
) -> None:
    await session.execute(delete(TopicPageChunk).where(TopicPageChunk.topic_page_id == page.id))
    for i, (chunk, vec) in enumerate(chunks_with_emb):
        session.add(
            TopicPageChunk(
                topic_page_id=page.id, user_id=page.user_id, ord=i, text=chunk, embedding=vec
            )
        )


def retry_or_give_up(ctx: dict[str, Any], exc: Exception, what: str) -> None:
    busy = isinstance(exc, WikiBusy | _NotDeletedYet)
    if (busy or is_transient(exc)) and not last_try(ctx):
        log.warning("%s: retrying later: %r", what, exc)
        raise later(ctx, 15 if busy else 60, exc) from exc
    if isinstance(exc, AccountRefusal):
        log.warning("%s: not done: %s", what, type(exc).__name__)
        return
    log.error("%s: giving up: %r", what, exc, exc_info=exc)


@dataclass(frozen=True)
class _Source:
    item_id: uuid.UUID
    title: str
    summary: str | None
    raw_text: str | None


@dataclass(frozen=True)
class _Snapshot(_Source):
    user_id: uuid.UUID
    topics: list[str]
    tags: list[str]
    existing_slugs: list[str]
    held_slugs: list[str]


_Basis = tuple[tuple[uuid.UUID, int] | None, uuid.UUID | None]
_ToDraft = tuple[str, TopicPage | None, _Source | None, _Basis]


@dataclass(frozen=True)
class _Draft:
    basis: _Basis
    page: PatchedPage | None
    chunks: list[tuple[str, list[float]]]


@job
async def synthesize_topics(ctx: dict[str, Any], item_id: str) -> str:
    item_uuid = uuid.UUID(item_id)
    try:
        return await _synthesize(item_uuid, first_try=ctx.get("job_try", 1) == 1)
    except Exception as exc:
        retry_or_give_up(ctx, exc, f"synthesize {item_id}")
        await _set_wiki_status(item_uuid, "failed")
        return "failed"


async def _synthesize(item_id: uuid.UUID, *, first_try: bool) -> str:
    snap = await _snapshot(item_id)
    if snap is None:
        log.info("synthesize: item %s not ready", item_id)
        return "skipped"
    structlog.contextvars.bind_contextvars(item_id=str(item_id), user_id=str(snap.user_id))

    proposed = await propose_slugs(
        item_title=snap.title,
        item_summary=snap.summary,
        item_topics=snap.topics,
        item_tags=snap.tags,
        existing_slugs=snap.existing_slugs,
        held_slugs=snap.held_slugs,
    )
    if not proposed.slugs:
        log.info("synthesize: no slugs proposed for %s", item_id)

    drafts: dict[str, _Draft] = {}
    for _ in range(MAX_ROUNDS):
        pages = await read_pages(snap.user_id, proposed.slugs)
        holders = await _read_holders(snap, proposed.slugs)
        async with get_sessionmaker()() as session:
            alive = await page_slugs(session, snap.user_id)
        related = _linkable_slugs(snap, alive, proposed.slugs, pages, holders)
        todo: list[_ToDraft] = []
        for slug in proposed.slugs:
            page, holder = pages.get(slug), holders.get(slug)
            basis = ((page.id, page.version) if page else None, holder.item_id if holder else None)
            if slug in drafts and drafts[slug].basis == basis:
                continue
            todo.append((slug, page, holder, basis))
        drafts |= await _draft_pages(snap, todo, related, first_try)
        outcome = await _write_drafts(snap, proposed.slugs, drafts)
        if outcome is not None:
            return outcome
    raise WikiBusy(f"pages for {item_id} kept changing")


def _linkable_slugs(
    snap: _Snapshot,
    alive: set[str],
    proposed: list[str],
    pages: dict[str, TopicPage],
    holders: dict[str, _Source],
) -> list[str]:
    return list(
        dict.fromkeys(
            [
                *(s for s in snap.existing_slugs if s in alive),
                *sorted(alive - set(snap.existing_slugs)),
                *(s for s in proposed if s in pages or s in holders),
            ]
        )
    )


async def _draft_pages(
    snap: _Snapshot, todo: list[_ToDraft], related: list[str], first_try: bool
) -> dict[str, _Draft]:
    slugs = {slug for slug, *_ in todo}
    drafts: dict[str, _Draft] = {}

    async def draft(each: _ToDraft) -> None:
        drafts[each[0]] = await _draft(snap, *each, related)

    async def ahead() -> None:
        await asyncio.sleep(HEAD_START_S)
        if not todo or not first_try:
            return
        if 0 < get_settings().anthropic_max_concurrency < AHEAD_MIN_CALLS:
            return
        if await routing.on_any_own_key():
            return
        while todo and only_job():
            each = todo.pop(0)
            try:
                await draft(each)
            except Exception as exc:
                # The page is asked for again in its turn, and that answer counts.
                log.warning("synthesize: page %s failed ahead of its turn: %r", each[0], exc)
                todo.insert(0, each)
                return

    second = asyncio.create_task(ahead())
    try:
        while drafts.keys() != slugs:
            if todo:
                await draft(todo.pop(0))
            else:
                await second
    finally:
        second.cancel()
        (ended,) = await asyncio.gather(second, return_exceptions=True)
        if isinstance(ended, Exception):
            log.warning("synthesize: no page was drafted ahead: %r", ended)
    return drafts


async def _draft(
    snap: _Snapshot,
    slug: str,
    page: TopicPage | None,
    holder: _Source | None,
    basis: _Basis,
    related: list[str],
) -> _Draft:
    if page is None and holder is None:
        return _Draft(basis, None, [])
    body, title = (page.body_md, page.title) if page else ("", None)
    corrections = correction_texts(page) if page else []
    await routing.voyage()
    for source in (holder, snap):
        if source is None:
            continue
        patched = await patch_page(
            slug=slug,
            existing_body=body,
            existing_title=title,
            item_id=source.item_id,
            item_title=source.title,
            item_summary=source.summary,
            item_text=source.raw_text,
            related_slugs=related,
            corrections=corrections,
        )
        body, title = patched.body_md, patched.title
    body = unlink_missing(body, {*related, slug})
    patched = PatchedPage(
        slug, patched.title, body, sorted(set(WIKILINK_RE.findall(body)) - {slug})
    )
    return _Draft(basis, patched, await embed_page_chunks(body, patched.title))


async def _snapshot(item_id: uuid.UUID) -> _Snapshot | None:
    async with get_sessionmaker()() as session:
        item = await session.get(Item, item_id)
        if item is None or item.status != "ready":
            return None
        slugs = list(
            (
                await session.execute(
                    select(TopicPage.slug).where(TopicPage.user_id == item.user_id)
                )
            ).scalars()
        )
        held = _holders(await _held(session, item.user_id, item.id))
        return _Snapshot(
            item_id=item.id,
            user_id=item.user_id,
            title=item.title or item.url,
            summary=item.summary,
            raw_text=item.raw_text,
            topics=item.topics or [],
            tags=item.tags or [],
            existing_slugs=slugs,
            held_slugs=sorted(set(held) - set(slugs)),
        )


async def _held(
    session: AsyncSession, user_id: uuid.UUID, item_id: uuid.UUID
) -> dict[uuid.UUID, list[str]]:
    rows = await session.execute(
        select(Item.id, Item.held_topics)
        .where(
            Item.user_id == user_id,
            Item.id != item_id,
            Item.status == "ready",
            Item.held_topics.is_not(None),
        )
        .order_by(Item.created_at, Item.id)
    )
    return {id_: slugs or [] for id_, slugs in rows}


def _holders(held: dict[uuid.UUID, list[str]]) -> dict[str, uuid.UUID]:
    holders: dict[str, uuid.UUID] = {}
    for item_id, slugs in held.items():
        for slug in slugs:
            holders.setdefault(slug, item_id)
    return holders


async def _read_holders(snap: _Snapshot, slugs: list[str]) -> dict[str, _Source]:
    async with get_sessionmaker()() as session:
        holders = {
            slug: id_
            for slug, id_ in _holders(await _held(session, snap.user_id, snap.item_id)).items()
            if slug in slugs
        }
        if not holders:
            return {}
        items = (
            await session.execute(select(Item).where(Item.id.in_(set(holders.values()))))
        ).scalars()
        sources = {i.id: _Source(i.id, i.title or i.url, i.summary, i.raw_text) for i in items}
    return {slug: sources[id_] for slug, id_ in holders.items()}


async def _write_drafts(snap: _Snapshot, slugs: list[str], drafts: dict[str, _Draft]) -> str | None:
    async with get_sessionmaker()() as session:
        await lock_wiki(session, snap.user_id)
        if await session.scalar(select(Item.id).where(Item.id == snap.item_id)) is None:
            log.info("synthesize: item %s was deleted", snap.item_id)
            return "deleted"
        pages = {
            p.slug: p
            for p in (
                await session.execute(
                    select(TopicPage).where(
                        TopicPage.user_id == snap.user_id, TopicPage.slug.in_(slugs)
                    )
                )
            ).scalars()
        }
        held = await _held(session, snap.user_id, snap.item_id)
        holders = _holders(held)
        changed = [
            s
            for s in slugs
            if ((pages[s].id, pages[s].version) if s in pages else None, holders.get(s))
            != drafts[s].basis
        ]
        written = {s: p for s in slugs if (p := drafts[s].page) is not None}
        alive = await page_slugs(session, snap.user_id) | set(written)
        unlinked = [s for s, p in written.items() if not set(p.backlinks) <= alive]
        for slug in unlinked:
            del drafts[slug]
        if changed or unlinked:
            log.info("synthesize: %s changed meanwhile, drafting again", changed + unlinked)
            return None

        kept = [s for s in slugs if s not in written]
        joined: dict[uuid.UUID, set[str]] = {}
        for slug, patched in written.items():
            sources = [snap.item_id]
            if slug in holders:
                sources.insert(0, holders[slug])
                joined.setdefault(holders[slug], set()).add(slug)
            page = pages.get(slug)
            if page is None:
                page = TopicPage(
                    user_id=snap.user_id,
                    slug=patched.slug,
                    title=patched.title,
                    body_md=patched.body_md,
                    backlinks=patched.backlinks or None,
                    source_item_ids=sources,
                    version=1,
                )
                session.add(page)
                await session.flush()
            else:
                page.title = patched.title
                page.body_md = patched.body_md
                page.backlinks = patched.backlinks or None
                page.version = (page.version or 1) + 1
                existing_ids = list(page.source_item_ids or [])
                existing_ids += [s for s in sources if s not in existing_ids]
                page.source_item_ids = existing_ids

            await replace_chunks(session, page, drafts[slug].chunks)

        for holder, taken in joined.items():
            await session.execute(
                update(Item)
                .where(Item.id == holder)
                .values(
                    held_topics=[s for s in held[holder] if s not in taken] or None,
                    updated_at=Item.updated_at,
                )
            )
        await session.execute(
            _wiki_status_stmt(snap.item_id, "done").values(held_topics=kept or None)
        )
        await session.commit()
    log.info("synthesize: patched %s and held %s for %s", list(written), kept, snap.item_id)
    parts = [f"ok:{','.join(written)}"] if written else []
    parts += [f"held:{','.join(kept)}"] if kept else []
    return ";".join(parts) or "no_slugs"


def _wiki_status_stmt(item_id: uuid.UUID, status: str) -> Any:
    return (
        update(Item)
        .where(Item.id == item_id)
        .values(wiki_status=status, updated_at=Item.updated_at)
    )


async def _set_wiki_status(item_id: uuid.UUID, status: str) -> None:
    async with get_sessionmaker()() as session:
        await session.execute(_wiki_status_stmt(item_id, status))
        await session.commit()


@job
async def forget_item(ctx: dict[str, Any], user_id: str, item_id: str) -> str:
    try:
        return await _forget(uuid.UUID(user_id), uuid.UUID(item_id))
    except Exception as exc:
        retry_or_give_up(ctx, exc, f"forget {item_id}")
        return "failed"


async def _forget(user_id: uuid.UUID, item_id: uuid.UUID) -> str:
    Session = get_sessionmaker()
    cite = f"[item:{item_id}]"
    structlog.contextvars.bind_contextvars(item_id=str(item_id), user_id=str(user_id))

    async with Session() as session:
        if await session.get(Item, item_id) is not None:
            raise _NotDeletedYet(str(item_id))
        await lock_wiki(session, user_id)
        removed = await _drop_pages_of(session, user_id, item_id)
        await _scrub_chats(session, user_id, items={str(item_id)}, slugs=set(removed))
        await forget_in_briefs(session, user_id, item_id)
        rows = (
            await session.execute(
                select(TopicPage.id, TopicPage.slug, TopicPage.body_md).where(
                    TopicPage.user_id == user_id
                )
            )
        ).all()
        alive = {slug for _, slug, _ in rows}
        todo = [id_ for id_, _, body in rows if _needs_forgetting(body, cite, alive) is not None]
        await session.commit()

    rewritten: list[str] = []
    for page_id in todo:
        for _ in range(MAX_ROUNDS):
            try:
                slug = await _forget_in_page(user_id, item_id, page_id)
                break
            except _PageChanged:
                continue
        else:
            raise WikiBusy(f"page {page_id} kept changing")
        if slug is not None:
            rewritten.append(slug)

    log.info("forget: item %s removed %s, rewrote %s", item_id, removed, rewritten)
    return f"removed:{len(removed)},rewrote:{len(rewritten)}"


async def _forget_in_page(user_id: uuid.UUID, item_id: uuid.UUID, page_id: uuid.UUID) -> str | None:
    Session = get_sessionmaker()
    async with Session() as session:
        page = await session.get(TopicPage, page_id)
        if page is None:
            return None
        alive = set(
            (await session.execute(select(TopicPage.slug).where(TopicPage.user_id == user_id)))
            .scalars()
            .all()
        )
        gone = _needs_forgetting(page.body_md, f"[item:{item_id}]", alive)
        if gone is None:
            return None
        version, body, title = page.version, page.body_md, page.title

    rewrite = await remove_from_page(body=body, item_id=item_id, gone_slugs=sorted(gone))
    body = forget_in_body(rewrite or body, item_id, gone)
    chunks_with_emb = await embed_page_chunks(body, title)

    async with Session() as session:
        await lock_wiki(session, user_id)
        page = await session.get(TopicPage, page_id)
        if page is None:
            return None
        if page.version != version:
            raise _PageChanged(str(page_id))
        page.body_md = body
        page.backlinks = sorted(set(WIKILINK_RE.findall(body)) - {page.slug}) or None
        page.version = (page.version or 1) + 1
        await replace_chunks(session, page, chunks_with_emb)
        await session.commit()
        return page.slug


def _needs_forgetting(body: str, cite: str, alive: set[str]) -> set[str] | None:
    gone = set(WIKILINK_RE.findall(body)) - alive
    return gone if gone or cite in body.lower() else None


async def _drop_pages_of(
    session: AsyncSession, user_id: uuid.UUID, item_id: uuid.UUID
) -> list[str]:
    query = (
        select(TopicPage)
        .where(TopicPage.user_id == user_id)
        .where(TopicPage.source_item_ids.any_() == item_id)
    )
    pages = (await session.execute(query)).scalars().all()
    only = [p for p in pages if set(p.source_item_ids or []) == {item_id}]
    for page in pages:
        if page not in only:
            page.source_item_ids = [s for s in page.source_item_ids or [] if s != item_id]
    if only:
        await session.execute(delete(TopicPage).where(TopicPage.id.in_([p.id for p in only])))
    return [p.slug for p in only]


async def _scrub_chats(
    session: AsyncSession, user_id: uuid.UUID, items: set[str], slugs: set[str]
) -> None:
    turns_text = Chat.turns.cast(Text)
    mentions = [turns_text.contains(ref, autoescape=True) for ref in items | slugs]
    query = select(Chat).where(Chat.user_id == user_id).where(or_(*mentions)).with_for_update()
    chats = (await session.execute(query)).scalars().all()

    def marker(m: re.Match[str]) -> str:
        kind, ref = m.group(1), m.group(2).strip()
        gone = ref.lower() in items if kind == "item" else ref in slugs
        return "" if gone else m.group(0)

    def kept(citation: dict[str, Any]) -> bool:
        if citation.get("kind") == "item":
            return str(citation.get("id")).lower() not in items
        return citation.get("slug") not in slugs

    for chat in chats:
        turns = [
            {
                **turn,
                "answer": _ANSWER_MARKER_RE.sub(marker, turn.get("answer") or ""),
                "citations": [c for c in turn.get("citations") or [] if kept(c)],
            }
            for turn in chat.turns
        ]
        if turns != chat.turns:
            chat.turns = turns
