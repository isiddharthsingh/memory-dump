from __future__ import annotations

import asyncio
import base64
import contextlib
import logging
import uuid
from collections.abc import AsyncIterator, Awaitable, Coroutine
from dataclasses import dataclass
from typing import Any

import structlog
from sqlalchemy import delete, func, select, update

from app import kv, storage, thumbnails
from app.ai import routing
from app.ai.analyze import Analysis, analyze
from app.ai.embed import chunk_text, embed_chunks
from app.ai.providers import get_vision_provider
from app.ai.wire import ProviderError
from app.config import get_settings
from app.db.models import BUSY_STATUSES, Item, ItemChunk
from app.db.session import get_sessionmaker
from app.errors import AccountRefusal, is_transient, user_message
from app.extractors import webpage
from app.extractors.base import ExtractedContent, Spliced, get_extractor, sections
from app.links import without_dead_links
from app.notifications import send_to_user
from app.queue import enqueue, line_job_id, synthesize_job_id
from app.workers.jobs import job, last_try, later

log = logging.getLogger(__name__)


@dataclass(frozen=True)
class _Claim:
    item_id: uuid.UUID
    user_id: uuid.UUID
    generation: int
    url: str
    source: str
    share_text: str | None
    title: str | None
    upload_key: str | None
    upload_mime: str | None
    file_key: str | None


async def _claim(item_id: uuid.UUID, generation: int | None) -> _Claim | None:
    stmt = (
        update(Item)
        .where(Item.id == item_id, Item.status.in_(BUSY_STATUSES))
        .values(status="processing", updated_at=func.now())
        .returning(
            Item.user_id,
            Item.ingest_generation,
            Item.url,
            Item.source,
            Item.share_text,
            Item.title,
            Item.upload_key,
            Item.upload_mime,
            Item.file_key,
        )
    )
    if generation is not None:
        stmt = stmt.where(Item.ingest_generation == generation)
    async with get_sessionmaker()() as session:
        row = (await session.execute(stmt)).one_or_none()
        await session.commit()
    if row is None:
        return None
    structlog.contextvars.bind_contextvars(item_id=str(item_id), user_id=str(row.user_id))
    return _Claim(
        item_id=item_id,
        user_id=row.user_id,
        generation=row.ingest_generation,
        url=row.url,
        source=row.source,
        share_text=row.share_text,
        title=row.title,
        upload_key=row.upload_key,
        upload_mime=row.upload_mime,
        file_key=row.file_key,
    )


def _text_for_embed(analysis: Analysis, raw_text: str | None) -> str:
    return "\n\n".join(
        part
        for part in [
            f"Title: {analysis.title}" if analysis.title else None,
            f"Summary: {analysis.summary}" if analysis.summary else None,
            "Tags: " + ", ".join(analysis.tags) if analysis.tags else None,
            "People: " + ", ".join(analysis.people) if analysis.people else None,
            "Handles: " + ", ".join(analysis.handles) if analysis.handles else None,
            "Brands: " + ", ".join(analysis.brands_products) if analysis.brands_products else None,
            raw_text,
        ]
        if part
    )


def _embed_context(title: str | None, summary: str | None) -> str | None:
    lines = [f"Title: {title}" if title else None, f"Summary: {summary}" if summary else None]
    return "\n".join(line for line in lines if line) or None


def _with_on_screen(raw_text: str | None, on_screen: str | None) -> str | None:
    if not on_screen:
        return raw_text
    return sections(Spliced(raw_text), ("On screen:\n", on_screen))


def _with_pdf_text(pdf_text: str | None, raw_text: str | None) -> str | None:
    return sections(("Body:\n", pdf_text), Spliced(raw_text))


async def _save(
    claim: _Claim,
    *,
    title: str,
    analysis: Analysis,
    raw_text: str | None,
    thumbnail_url: str | None,
    chunks: list[str],
    embeddings: list[list[float]],
    file_key: str | None = None,
) -> bool:
    async with get_sessionmaker()() as session:
        item = (
            await session.execute(select(Item).where(Item.id == claim.item_id).with_for_update())
        ).scalar_one_or_none()
        if item is None or item.ingest_generation != claim.generation:
            return False
        item.title = title
        item.summary = analysis.summary
        item.raw_text = raw_text
        stored = thumbnails.path(item.id)
        if item.thumbnail_url == stored and (
            thumbnail_url is None or thumbnails.expires(thumbnail_url)
        ):
            thumbnail_url = stored
        item.thumbnail_url = thumbnail_url
        item.tags = analysis.tags or None
        item.people = analysis.people or None
        item.handles = analysis.handles or None
        item.brands_products = analysis.brands_products or None
        item.topics = analysis.topics or None
        item.kind = analysis.kind
        item.details = analysis.details
        item.keeps = analysis.keeps
        item.status = "ready"
        item.error = None
        item.upload_key = None
        item.file_key = file_key or item.file_key
        item.wiki_status = "pending"

        await session.execute(delete(ItemChunk).where(ItemChunk.item_id == claim.item_id))
        session.add_all(
            ItemChunk(item_id=claim.item_id, user_id=claim.user_id, ord=i, text=text, embedding=vec)
            for i, (text, vec) in enumerate(zip(chunks, embeddings, strict=True))
        )
        await session.commit()
    await kv.drop(kv.tags_key(claim.user_id))
    return True


async def _set_status(claim: _Claim, status: str, error: str) -> bool:
    async with get_sessionmaker()() as session:
        updated = await session.scalar(
            update(Item)
            .where(Item.id == claim.item_id, Item.ingest_generation == claim.generation)
            .values(status=status, error=error[:1000])
            .returning(Item.id)
        )
        await session.commit()
    return updated is not None


def _reason(exc: Exception) -> str:
    said = user_message(exc) if isinstance(exc, ProviderError) else str(exc)
    return f"{type(exc).__name__}: {said}"


async def _failed(ctx: dict[str, Any], claim: _Claim, exc: Exception) -> str:
    if is_transient(exc) and not last_try(ctx, exc):
        log.warning("ingest: transient error on try %s: %r", ctx.get("job_try", 1), exc)
        if not await _set_status(claim, "pending", f"retrying: {type(exc).__name__}"):
            return "superseded"
        raise later(ctx, 60, exc) from exc
    if is_transient(exc):
        log.error("ingest: gave up after %s tries: %r", ctx.get("job_try", 1), exc)
    elif isinstance(exc, AccountRefusal):
        log.warning("ingest: not done: %s", type(exc).__name__)
    else:
        log.exception("ingest failed")
    if not await _set_status(claim, "failed", _reason(exc)):
        return "superseded"
    async with get_sessionmaker()() as session:
        await send_to_user(
            session,
            claim.user_id,
            title="Save failed",
            body=(claim.title or claim.url)[:120],
            data={"item_id": str(claim.item_id)},
        )
    return "failed"


async def _queue_after_save(ctx: dict[str, Any], claim: _Claim) -> None:
    redis = ctx.get("redis")
    if redis is not None:
        await enqueue(
            "synthesize_topics",
            str(claim.item_id),
            _job_id=synthesize_job_id(claim.item_id, claim.generation),
            pool=redis,
        )
        await enqueue(
            "line_item",
            str(claim.item_id),
            claim.generation,
            _job_id=line_job_id(claim.item_id, claim.generation),
            pool=redis,
        )


@job
async def ingest_item(ctx: dict[str, Any], item_id: str, generation: int | None = None) -> str:
    claim = await _claim(uuid.UUID(item_id), generation)
    if claim is None:
        log.info("ingest: item %s is gone, settled or superseded", item_id)
        return "skipped"

    try:
        await routing.voyage()
        extractor = get_extractor(claim.source)
        async with asyncio.timeout(get_settings().extract_timeout_s):
            content = await extractor.extract(claim.url, share_text=claim.share_text)
        picture = await _shared_picture(claim, content)
        if picture is not None:
            content.extra["image_b64"] = base64.b64encode(picture).decode("ascii")
            content.extra["image_mime"] = "image/jpeg"
        async with _beside(_drawn(claim, content)) as drawing:
            if content.pdf is not None:
                result = await get_vision_provider().analyze_pdf(
                    content.pdf, filename=content.title or "document.pdf"
                )
                analysis = result.analysis
                raw_text = _with_pdf_text(result.raw_text, content.raw_text)
            else:
                analysis = await analyze(content, url=claim.url, source=claim.source)
                raw_text = _with_on_screen(content.raw_text, analysis.on_screen)
                if analysis.keeps and not claim.share_text:
                    analysis.keeps = await without_dead_links(analysis.keeps)
            title = analysis.title or content.title or claim.url
            chunks = chunk_text(_text_for_embed(analysis, raw_text))
            embeddings = await embed_chunks(chunks, _embed_context(title, analysis.summary))
            thumbnail_url = content.thumbnail_url
            if content.pdf is not None:
                thumbnail_url = await save_thumbnail(claim.item_id, drawing)
            elif picture is not None:
                thumbnail_url = await _store_thumbnail(claim.item_id, picture)
            elif thumbnail_url and thumbnails.expires(thumbnail_url):
                thumbnail_url = await keep_picture(claim.item_id, drawing) or thumbnail_url
    except Exception as exc:
        return await _failed(ctx, claim, exc)

    saved = await _save(
        claim,
        title=title,
        analysis=analysis,
        raw_text=raw_text,
        thumbnail_url=thumbnail_url,
        chunks=chunks,
        embeddings=embeddings,
    )
    if not saved:
        return "superseded"
    await _queue_after_save(ctx, claim)
    return "ready"


@job
async def ingest_file(
    ctx: dict[str, Any],
    item_id: str,
    generation: int | None = None,
) -> str:
    claim = await _claim(uuid.UUID(item_id), generation)
    if claim is None:
        log.info("ingest_file: item %s is gone, settled or superseded", item_id)
        return "skipped"
    original_name = claim.title or "upload"
    mime = claim.upload_mime or ""

    try:
        await routing.voyage()
        if not claim.upload_key:
            raise FileNotFoundError(f"upload missing for {item_id}")
        data = await storage.get_storage().read(claim.upload_key)

        provider = get_vision_provider()
        async with _beside(thumbnails.draw(data, mime)) as drawing:
            if mime == "application/pdf":
                result = await provider.analyze_pdf(data, filename=original_name)
            else:
                result = await provider.analyze_image(data, mime_type=mime)
            analysis = result.analysis
            raw_text = result.raw_text or ""
            title = analysis.title or original_name
            chunks = chunk_text(_text_for_embed(analysis, raw_text))
            embeddings = await embed_chunks(chunks, _embed_context(title, analysis.summary))
            thumbnail_url = await save_thumbnail(claim.item_id, drawing)
    except Exception as exc:
        outcome = await _failed(ctx, claim, exc)
        if outcome == "failed":
            await _discard_upload(claim)
        return outcome

    saved = await _save(
        claim,
        title=title,
        analysis=analysis,
        raw_text=raw_text or None,
        thumbnail_url=thumbnail_url,
        chunks=chunks,
        embeddings=embeddings,
        file_key=claim.upload_key,
    )
    if not saved:
        return "superseded"
    await _queue_after_save(ctx, claim)
    return "ready"


# The picture is only fetched and drawn beside the reading, and stored after it:
# a reading that fails then leaves no file, nor replaces an earlier picture.
@contextlib.asynccontextmanager
async def _beside(
    drawing: Coroutine[Any, Any, bytes | None],
) -> AsyncIterator[asyncio.Task[bytes | None]]:
    task = asyncio.create_task(drawing)
    try:
        yield task
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)


async def _drawn(claim: _Claim, content: ExtractedContent) -> bytes | None:
    if content.pdf is not None:
        return await thumbnails.draw(content.pdf, "application/pdf")
    if content.thumbnail_url and thumbnails.expires(content.thumbnail_url):
        data = _decoded(content.extra.get("image_b64"))
        return await draw_link(claim.item_id, content.thumbnail_url, data)
    return None


async def save_thumbnail(item_id: uuid.UUID, drawing: Awaitable[bytes | None]) -> str | None:
    jpeg = await drawing
    return None if jpeg is None else await _store_thumbnail(item_id, jpeg)


async def _store_thumbnail(item_id: uuid.UUID, jpeg: bytes) -> str:
    async def one() -> AsyncIterator[bytes]:
        yield jpeg

    await storage.get_storage().save(thumbnails.key(item_id), one())
    return thumbnails.path(item_id)


async def _shared_picture(claim: _Claim, content: ExtractedContent) -> bytes | None:
    found = content.thumbnail_url or content.extra.get("image_b64") or content.frames
    if claim.file_key is None or found or content.pdf is not None:
        return None
    try:
        data = await storage.get_storage().read(claim.file_key)
    except FileNotFoundError:
        log.warning("item %s's shared picture is gone", claim.item_id)
        return None
    return await thumbnails.draw(data, "image/jpeg")


def _decoded(picture: str | None) -> bytes | None:
    try:
        return base64.b64decode(picture) if picture else None
    except ValueError:
        return None


async def draw_link(item_id: uuid.UUID, url: str, data: bytes | None = None) -> bytes | None:
    if data is None:
        async with webpage.public_client(
            headers={"User-Agent": webpage.USER_AGENT},
            timeout=webpage.TIMEOUT,
            follow_redirects=True,
        ) as client:
            resp = await client.get(url)
        if resp.status_code != 200:
            log.info("no copy of item %s's picture: it answered %d", item_id, resp.status_code)
            return None
        data = resp.content
    return await thumbnails.draw(data, "image/jpeg")


async def keep_picture(item_id: uuid.UUID, drawing: Awaitable[bytes | None]) -> str | None:
    try:
        return await save_thumbnail(item_id, drawing)
    except Exception:
        log.warning("couldn't keep a copy of item %s's picture", item_id, exc_info=True)
        return None


async def _discard_upload(claim: _Claim) -> None:
    store = storage.get_storage()
    if claim.upload_key:
        await _discard(store.delete(claim.upload_key))
    await _discard(store.delete(thumbnails.key(claim.item_id)))


async def _discard(deletion: Awaitable[None]) -> None:
    try:
        await deletion
    except Exception:
        log.warning("couldn't delete an upload; the storage sweep will", exc_info=True)
