"""This Week: a page about what the user saved in the last seven days.

    docker compose exec worker python -m app.workers.brief --user <id>

`weekly_digest` queues `brief_user` for every user on Sundays, beside the push
digest; the command above writes one now. The week runs from the top of the
hour seven days back until the job runs, so a second run in the same hour
replaces the first (one row per user and `starts_at`).

Claude (`job="synthesis"`) groups the week's saves into at most four themes,
each a sentence or two citing saves as `[item:<id>]`, and picks up to three
saves not yet done to try, how-tos first. It sees the saves by number, never
by id, and anything it names that isn't one of the week's saves is dropped.
Which saves repeat something saved before the week is decided without it,
from the embeddings (`REPEAT_MAX_DISTANCE`). Nothing is written for a user who
hasn't agreed to AI processing, for a week with fewer than three ready saves,
or when the user's spend limit stops the call.
"""

from __future__ import annotations

import argparse
import asyncio
import logging
import re
import sys
import uuid
from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Any

import structlog
from sqlalchemy import DateTime, func, literal, select, text
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.ext.asyncio import AsyncSession

from app import kv
from app.ai.clients import claude_json
from app.briefs import ITEM_MARKER_RE, cited_only, referenced, without
from app.db.models import Brief, Item, User
from app.db.session import get_engine, get_sessionmaker
from app.errors import AccountRefusal, is_transient
from app.logging_setup import configure_logging
from app.workers.jobs import job, last_try, later

log = logging.getLogger(__name__)

# Fewer ready saves than this in the week and there's nothing to write about.
MIN_SAVES = 3
MAX_THEMES = 4
MAX_TRY = 3
# The newest saves of the week Claude reads; `saves` still counts every one.
PROMPT_SAVES = 100
SUMMARY_CHARS = 500
# Saves not done yet that Claude may pick from to try, how-tos first.
TRY_CANDIDATES = 15
# A save repeats an older one when a chunk of it lies this close (cosine
# distance, voyage-3-large) to one of the older save's. /items/{id}/related
# calls 0.45 related and ~0.35 strongly related: two saves about one subject
# sit there. Saving the same thing again (a repost, the same article on
# another site, a video and a post of its transcript) lands far closer, so the
# floor is half of related.
REPEAT_MAX_DISTANCE = 0.2
# Of each save, the first chunks compared, so a long PDF costs no more than
# a post: at most PROMPT_SAVES * REPEAT_CHUNKS nearest-neighbour lookups.
REPEAT_CHUNKS = 3

BRIEF_SYSTEM = """You write a short page about what someone saved to their \
personal library this week: links, posts, videos, photos and PDFs. You get \
the week's saves, each with a number, its title, kind, source, day, tags and \
summary.

Group the saves into at most 4 themes, the subjects the person kept coming \
back to, biggest first. Leave out a save that fits no theme rather than \
forcing it. For each theme:
- name: the subject in 1-3 words ("Claude Code", "Tokyo ramen"), no emoji.
- items: the numbers of the saves that belong to it.
- count: how many of the week's saves belong to it.
- text: one or two plain sentences on what those saves say, written to the \
person ("You saved..."), citing each save right after what it says as \
[item:N] with the save's number. Every sentence cites at least one save; a \
sentence that cites none is dropped. No markdown, no lists, no headings.

Then try: up to 3 numbers from "Candidates to try" worth doing this week, \
how-tos first, things the person can actually go and do; an empty list when \
none are.

Write only from what the saves say. Don't invent details, and use only the \
numbers you were given."""


def _schema() -> dict[str, Any]:
    numbers = {"type": "array", "items": {"type": "integer"}}
    theme = {
        "type": "object",
        "properties": {
            "name": {"type": "string"},
            "count": {"type": "integer"},
            "text": {"type": "string"},
            "items": numbers,
        },
        "required": ["name", "count", "text", "items"],
        "additionalProperties": False,
    }
    return {
        "type": "object",
        "properties": {"themes": {"type": "array", "items": theme}, "try": numbers},
        "required": ["themes", "try"],
        "additionalProperties": False,
    }


@dataclass(frozen=True)
class _Save:
    id: uuid.UUID
    title: str
    kind: str
    source: str
    tags: list[str]
    summary: str
    created_at: datetime
    done: bool


def _at(moment: datetime) -> Any:
    # items.created_at is timestamptz, mapped as a naive timestamp: bind as one.
    return literal(moment, DateTime(timezone=True))


async def _repeats(
    session: AsyncSession, user_id: uuid.UUID, starts: datetime, week: list[uuid.UUID]
) -> list[uuid.UUID]:
    """The week's saves with a chunk within REPEAT_MAX_DISTANCE of a chunk of
    one of the user's saves from before the week, closest first. Each lookup
    is one nearest neighbour through the HNSW index; the index holds everyone's
    chunks, so the scan goes on until it finds one of this user's (pgvector's
    iterative scan, in strict order so the first is the nearest it found)."""
    await session.execute(
        text(
            "SELECT set_config('hnsw.iterative_scan', 'strict_order', true),"
            " set_config('hnsw.ef_search', '100', true)"
        )
    )
    rows = await session.execute(
        text(
            """
            SELECT wc.item_id, min(nn.distance) AS distance
            FROM item_chunks wc
            CROSS JOIN LATERAL (
                SELECT oc.embedding <=> wc.embedding AS distance
                FROM item_chunks oc
                WHERE oc.user_id = :uid AND oc.embedding IS NOT NULL
                  AND oc.item_id NOT IN (
                      SELECT id FROM items WHERE user_id = :uid AND created_at >= :starts
                  )
                ORDER BY oc.embedding <=> wc.embedding
                LIMIT 1
            ) nn
            WHERE wc.item_id = ANY(CAST(:week AS uuid[]))
              AND wc.ord < :chunks AND wc.embedding IS NOT NULL
            GROUP BY wc.item_id
            HAVING min(nn.distance) < :max_distance
            ORDER BY distance, wc.item_id
            """
        ),
        {
            "uid": user_id,
            "starts": starts,
            "week": week,
            "chunks": REPEAT_CHUNKS,
            "max_distance": REPEAT_MAX_DISTANCE,
        },
    )
    return [row.item_id for row in rows]


def _prompt(saves: list[_Save], total: int, candidates: list[int]) -> str:
    listed = f" (the newest {len(saves)} are listed)" if total > len(saves) else ""
    blocks = [f"This week's saves: {total}{listed}."]
    for n, save in enumerate(saves, 1):
        lines = [
            f"[{n}] {save.title}",
            f"{save.kind} · {save.source} · saved {save.created_at:%a %b} {save.created_at.day}",
        ]
        if save.tags:
            lines.append(f"Tags: {', '.join(save.tags[:8])}")
        if save.summary:
            lines.append(f"Summary: {save.summary}")
        blocks.append("\n".join(lines))
    tried = ", ".join(str(n) for n in candidates) or "none"
    blocks.append(f"Candidates to try: {tried}")
    return "\n\n".join(blocks)


def read_answer(
    data: dict[str, Any], numbered: dict[int, uuid.UUID], candidates: list[int], total: int
) -> dict[str, Any]:
    """The body from Claude's answer: numbers turned into the saves' ids, and
    whatever doesn't name one of the week's saves dropped."""

    def ref(value: Any) -> str | None:
        n = value if isinstance(value, int) else int(value) if str(value).strip().isdigit() else 0
        return str(numbered[n]) if n in numbered else None

    themes: list[dict[str, Any]] = []
    for theme in data.get("themes") or []:
        cited: list[str] = []

        def mark(m: re.Match[str], cited: list[str] = cited) -> str:
            item = ref(m.group(2).strip())
            if item is None:
                return ""
            cited.append(item)
            return f"{m.group(1)}[item:{item}]"

        name = " ".join(str(theme.get("name") or "").split())
        # A sentence citing no save (or only numbers that name none) goes:
        # deleting a save takes out the sentences that cite it, so one that
        # cites nothing could keep what a deleted save said.
        body = cited_only(ITEM_MARKER_RE.sub(mark, str(theme.get("text") or "")))
        listed = [i for i in (ref(n) for n in theme.get("items") or []) if i is not None]
        items = list(dict.fromkeys(listed + cited))
        if not (name and body and items):
            continue
        count = min(max(int(theme.get("count") or 0), len(items)), total)
        themes.append({"name": name, "count": count, "text": body, "items": items})
        if len(themes) == MAX_THEMES:
            break

    allowed = set(candidates)
    tried = [ref(n) for n in data.get("try") or [] if n in allowed]
    return {
        "themes": themes,
        "repeats": [],
        "try": list(dict.fromkeys(i for i in tried if i is not None))[:MAX_TRY],
    }


async def write_brief(user_id: uuid.UUID) -> str:
    """Writes the user's brief for the week ending now, or says why not:
    "no consent", "too few". Raises what the Claude call raises."""
    Session = get_sessionmaker()
    async with Session() as session:
        user = await session.get(User, user_id)
        if user is None or user.ai_consent_at is None:
            return "no consent"
        now = await session.scalar(select(func.now()))
        assert now is not None
        starts = now.replace(minute=0, second=0, microsecond=0) - timedelta(days=7)
        window = (
            Item.user_id == user_id,
            Item.status == "ready",
            Item.created_at >= _at(starts),
            Item.created_at < _at(now),
        )
        total = await session.scalar(select(func.count()).where(*window)) or 0
        if total < MIN_SAVES:
            return "too few"
        rows = (
            await session.execute(
                select(Item)
                .where(*window)
                .order_by(Item.created_at.desc(), Item.id.desc())
                .limit(PROMPT_SAVES)
            )
        ).scalars()
        saves = [
            _Save(
                id=item.id,
                title=" ".join((item.title or item.url).split()),
                kind=item.kind or "other",
                source=item.source,
                tags=item.tags or [],
                summary=" ".join((item.summary or "").split())[:SUMMARY_CHARS],
                created_at=item.created_at,
                done=item.done_at is not None,
            )
            for item in rows
        ]
        repeats = await _repeats(session, user_id, starts, [s.id for s in saves])
        await session.commit()

    numbered = {n: save.id for n, save in enumerate(saves, 1)}
    undone = [n for n, save in enumerate(saves, 1) if not save.done]
    candidates = sorted(undone, key=lambda n: saves[n - 1].kind != "howto")[:TRY_CANDIDATES]
    data = await claude_json(
        purpose="brief",
        job="synthesis",
        schema=_schema(),
        effort="medium",
        # Thinking counts toward it; the answer itself is short.
        max_tokens=16_000,
        system=BRIEF_SYSTEM,
        messages=[{"role": "user", "content": _prompt(saves, total, candidates)}],
    )
    body = read_answer(data, numbered, candidates, total)
    body["repeats"] = [str(item_id) for item_id in repeats]

    async with Session() as session:
        # A save deleted while Claude wrote is left out. The rest are held
        # until this commits, so a delete waits for it and its forget_item
        # finds the brief.
        named = referenced(body)
        alive = set(
            (
                await session.execute(
                    select(Item.id)
                    .where(Item.id.in_(named))
                    .with_for_update(read=True, key_share=True)
                )
            ).scalars()
        )
        body = without(body, {str(i) for i in named if i not in alive})
        await session.execute(
            pg_insert(Brief)
            .values(
                id=uuid.uuid4(),
                user_id=user_id,
                starts_at=starts,
                ends_at=now,
                saves=total,
                body=body,
            )
            .on_conflict_do_update(
                constraint="uq_briefs_user_starts",
                set_={"ends_at": now, "saves": total, "body": body, "created_at": func.now()},
            )
        )
        await session.commit()
    log.info(
        "brief: %d saves, %d themes, %d repeats, %d to try",
        total,
        len(body["themes"]),
        len(body["repeats"]),
        len(body["try"]),
    )
    return "written"


@job
async def brief_user(ctx: dict[str, Any], user_id: str) -> str:
    """Writes the user's This Week page. A busy or failing provider is tried
    again later; the user's spend limit or consent stops it for the week."""
    structlog.contextvars.bind_contextvars(user_id=user_id)
    try:
        return await write_brief(uuid.UUID(user_id))
    except AccountRefusal as exc:
        log.warning("brief: not written: %s", type(exc).__name__)
        return "refused"
    except Exception as exc:
        if is_transient(exc) and not last_try(ctx, exc):
            log.warning("brief: retrying later: %r", exc)
            raise later(ctx, 60, exc) from exc
        log.error("brief: giving up: %r", exc, exc_info=exc)
        return "failed"


async def _main(user_id: uuid.UUID) -> int:
    # Background work: it takes the jobs' share of Claude's slots.
    structlog.contextvars.bind_contextvars(job="brief_user", user_id=str(user_id))
    try:
        outcome = await write_brief(user_id)
    except AccountRefusal as exc:
        log.warning("brief: not written: %s", exc)
        return 1
    finally:
        await kv.close()
        await get_engine().dispose()
    log.info("brief: %s", outcome)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="python -m app.workers.brief",
        description="Write a user's This Week page now, from their last 7 days of saves.",
    )
    parser.add_argument("--user", type=uuid.UUID, required=True, help="the user's id")
    args = parser.parse_args(argv)
    configure_logging()
    return asyncio.run(_main(args.user))


if __name__ == "__main__":
    sys.exit(main())
