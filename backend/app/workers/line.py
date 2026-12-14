from __future__ import annotations

import argparse
import asyncio
import logging
import re
import sys
import unicodedata
import uuid
from dataclasses import asdict, dataclass
from typing import Any

import structlog
from sqlalchemy import ColumnElement, func, select, update
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.ext.asyncio import AsyncSession

from app import kv
from app.ai.clients import claude_json
from app.db.models import Item, ItemLine, User
from app.db.session import get_engine, get_sessionmaker
from app.errors import AccountRefusal, Refused, is_transient
from app.lines import lock_lines_first, showable
from app.logging_setup import configure_logging
from app.workers.jobs import job, last_try, later

log = logging.getLogger(__name__)

MAX_PARTS = 4
MAX_PART_CHARS = 200
MAX_MEANING_CHARS = 400
SOURCE_CHARS = 12_000
AT_ONCE = 4
NOT_LINES = ("place", "recipe", "product")
WORTH_A_LINE = re.compile(
    r"motivat|inspir|spiritual|\bgita\b|krishna|hindu|devotion|bhakti|faith|poem|poetry|kavita"
    r"|shayari|ghazal|philosoph|stoic|quote|wisdom|mindset|self.improvement|personal.growth"
    r"|personal.development|resilience|life.lesson|discipline|perseverance"
)

LINE_SYSTEM = """You read one post someone saved to their personal library \
and pick the one line worth reading again on its own, like a quote of the \
day: a saying, a verse, a couplet, a line of a poem, or one or two sentences \
of advice that stand by themselves. Take the quote itself, not a sentence \
explaining it, and never a hook or teaser that only makes sense with the \
rest of the video.

Copy it exactly from the post's text, in the language and script it is \
written in there. Don't fix, translate or shorten it, and don't join words \
that aren't next to each other in the text. Leave out hashtags, emoji, \
@handles and calls to follow or like.

Fill in:
- parts: the line as it appears in the text, in order. A verse written as \
separate lines is one part per line, at most 4. A sentence or two of prose \
is one part. Each part at most 200 characters. An empty list when the post \
has no such line: ads, promotions, news, tips and how-to steps, lists, \
jokes, or text too broken to read.
- meaning: what the line means, in plain English, when it isn't in English; \
"" when it is.
- said_by: the person the post says said or wrote the line (a poet, a \
speaker, a teacher, a god), only when the text names them; "" otherwise.
- posted_by: the @handle of the account that posted it, without the @, when \
the text shows it; "" otherwise.
- language: the line's language as a two-letter code ("en", "hi", "ur").

The text joins the post's caption, the words shown on screen and a speech \
transcript. Transcripts of Hindi speech are often in rough Urdu letters and \
garbled: never take a line from a garbled transcript."""

LINE_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "parts": {"type": "array", "items": {"type": "string"}},
        "meaning": {"type": "string"},
        "said_by": {"type": "string"},
        "posted_by": {"type": "string"},
        "language": {"type": "string"},
    },
    "required": ["parts", "meaning", "said_by", "posted_by", "language"],
    "additionalProperties": False,
}


@dataclass(frozen=True)
class Line:
    text: str
    meaning: str | None
    said_by: str | None
    posted_by: str | None
    language: str | None


def worth_a_line(kind: str | None, topics: list[str] | None, tags: list[str] | None) -> bool:
    if kind in NOT_LINES:
        return False
    return bool(WORTH_A_LINE.search(" ".join([*(topics or []), *(tags or [])]).lower()))


def plain(text: str) -> str:
    folded = unicodedata.normalize("NFKC", text).casefold()
    kept = "".join(ch if unicodedata.category(ch)[0] in "LMN" else " " for ch in folded)
    return " ".join(kept.split())


def _quoted_line_by_line(parts: list[str], raw_text: str) -> bool:
    lines = [f" {plain(row)} " for row in raw_text.splitlines()]
    row, end = 0, -1
    for part in parts:
        words = f" {plain(part)} "
        if end >= 0 and lines[row].startswith(words, end):
            end += len(words) - 1
            continue
        for next_row in range(row + 1 if end >= 0 else 0, len(lines)):
            if (at := lines[next_row].find(words)) >= 0:
                row, end = next_row, at + len(words) - 1
                break
        else:
            return False
    return True


def _named(value: Any, source: str) -> str | None:
    name = " ".join(str(value or "").split()).lstrip("@")
    return name if name and plain(name) and f" {plain(name)} " in f" {source} " else None


def read_line(data: dict[str, Any], raw_text: str | None) -> Line | None:
    source = plain(raw_text or "")
    parts = [" ".join(str(p).split()) for p in data.get("parts") or []]
    parts = [p for p in parts if plain(p)]
    if not parts or not source:
        return None
    if len(parts) > MAX_PARTS or any(len(p) > MAX_PART_CHARS for p in parts):
        return None
    if not _quoted_line_by_line(parts, raw_text or ""):
        return None
    language = str(data.get("language") or "").strip().lower()[:16] or None
    meaning = " ".join(str(data.get("meaning") or "").split())[:MAX_MEANING_CHARS] or None
    return Line(
        text="\n".join(parts),
        meaning=None if language == "en" else meaning,
        said_by=_named(data.get("said_by"), source),
        posted_by=_named(data.get("posted_by"), source),
        language=language,
    )


async def _said_elsewhere(
    session: AsyncSession, user_id: uuid.UUID, item_id: uuid.UUID, text: str
) -> bool:
    others = await session.execute(
        select(ItemLine.text).where(
            ItemLine.user_id == user_id,
            ItemLine.item_id != item_id,
            ItemLine.text.is_not(None),
        )
    )
    said = plain(text)
    return any(plain(other) == said for other in others.scalars() if other)


NO_LINE = {"text": None, "meaning": None, "said_by": None, "posted_by": None, "language": None}


async def pick_line(item_id: uuid.UUID, generation: int | None = None) -> str:
    Session = get_sessionmaker()
    async with Session() as session:
        row = (
            await session.execute(
                select(Item, User.ai_consent_at)
                .join(User, User.id == Item.user_id)
                .where(Item.id == item_id)
            )
        ).one_or_none()
        if row is None or row.Item.status != "ready":
            return "gone"
        item = row.Item
        if generation is not None and item.ingest_generation != generation:
            return "superseded"
        user_id, at = item.user_id, item.ingest_generation
        worth = worth_a_line(item.kind, item.topics, item.tags)
        raw_text = item.raw_text
        consented = row.ai_consent_at is not None
    structlog.contextvars.bind_contextvars(user_id=str(user_id), item_id=str(item_id))

    if not consented:
        return "no consent"
    line = None
    if worth:
        try:
            data = await claude_json(
                purpose="line",
                job="analysis",
                schema=LINE_SCHEMA,
                effort="medium",
                max_tokens=4000,
                system=LINE_SYSTEM,
                messages=[{"role": "user", "content": (raw_text or "")[:SOURCE_CHARS]}],
            )
        except Refused:
            data = {}
        line = read_line(data, raw_text)

    async with Session() as session:
        await lock_lines_first(session, user_id)
        item = (
            await session.execute(select(Item).where(Item.id == item_id).with_for_update())
        ).scalar_one_or_none()
        if item is None or item.status != "ready" or item.ingest_generation != at:
            return "superseded"
        if not worth:
            await session.execute(
                update(ItemLine).where(ItemLine.item_id == item_id).values(generation=at, **NO_LINE)
            )
            await session.commit()
            return "not a line"
        if line is not None and await _said_elsewhere(session, user_id, item_id, line.text):
            line = None
        round_now = (
            await session.scalar(
                select(func.min(ItemLine.times_shown))
                .join(Item, Item.id == ItemLine.item_id)
                .where(*showable(user_id), ItemLine.item_id != item_id)
            )
            or 0
        )
        found = {"generation": at, **(asdict(line) if line else NO_LINE)}
        await session.execute(
            pg_insert(ItemLine)
            .values(item_id=item_id, user_id=user_id, times_shown=round_now, **found)
            .on_conflict_do_update(
                index_elements=[ItemLine.item_id],
                set_={
                    **found,
                    "times_shown": func.greatest(ItemLine.times_shown, round_now),
                    "checked_at": func.now(),
                },
            )
        )
        await session.commit()
    return "line" if line else "none"


@job
async def line_item(ctx: dict[str, Any], item_id: str, generation: int | None = None) -> str:
    try:
        return await pick_line(uuid.UUID(item_id), generation)
    except AccountRefusal as exc:
        log.warning("line: not picked: %s", type(exc).__name__)
        return "refused"
    except Exception as exc:
        if is_transient(exc) and not last_try(ctx, exc):
            log.warning("line: retrying later: %r", exc)
            raise later(ctx, 60, exc) from exc
        log.error("line: giving up: %r", exc, exc_info=exc)
        return "failed"


def read_for_its_save() -> ColumnElement[bool]:
    return (
        select(ItemLine.item_id)
        .where(ItemLine.item_id == Item.id, ItemLine.generation == Item.ingest_generation)
        .exists()
    )


async def pick_all(user_id: uuid.UUID | None = None, limit: int | None = None) -> int:
    stmt = (
        select(Item.id, Item.kind, Item.topics, Item.tags)
        .where(
            Item.status == "ready",
            ~read_for_its_save(),
            Item.user_id.in_(select(User.id).where(User.ai_consent_at.is_not(None))),
        )
        .order_by(Item.created_at.desc())
    )
    if user_id is not None:
        stmt = stmt.where(Item.user_id == user_id)
    async with get_sessionmaker()() as session:
        rows = (await session.execute(stmt)).all()
    item_ids = [row.id for row in rows if worth_a_line(row.kind, row.topics, row.tags)]
    if limit is not None:
        item_ids = item_ids[:limit]

    outcomes: dict[str, int] = {}
    gate = asyncio.Semaphore(AT_ONCE)

    async def one(item_id: uuid.UUID) -> None:
        async with gate:
            structlog.contextvars.bind_contextvars(job="line")
            try:
                outcome = await pick_line(item_id)
            except Exception:
                outcome = "failed"
                log.exception("line: item %s failed", item_id)
            outcomes[outcome] = outcomes.get(outcome, 0) + 1

    await asyncio.gather(*(one(item_id) for item_id in item_ids))
    log.info("line: %d saves read: %s", len(item_ids), outcomes)
    return outcomes.get("failed", 0)


async def _main(user_id: uuid.UUID | None, limit: int | None) -> int:
    try:
        return await pick_all(user_id, limit)
    finally:
        await kv.close()
        await get_engine().dispose()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="python -m app.workers.line",
        description="Pick the line worth reading again from saves that haven't been read for one.",
    )
    parser.add_argument("--user", type=uuid.UUID, help="only this user's saves")
    parser.add_argument("--limit", type=int, help="at most this many saves, newest first")
    args = parser.parse_args(argv)
    configure_logging()
    return 1 if asyncio.run(_main(args.user, args.limit)) else 0


if __name__ == "__main__":
    sys.exit(main())
