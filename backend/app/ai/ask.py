from __future__ import annotations

import asyncio
import logging
import re
import uuid
from collections.abc import AsyncIterator, Sequence
from dataclasses import dataclass
from datetime import UTC, date, datetime, tzinfo
from typing import Any
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.ai.ask_tools import TOOLS, StreamStep, Toolbox, echo, format_chunks, lookups
from app.ai.clients import claude_json, claude_stream
from app.ai.retrieval import SOURCES, Candidate, Filters, Scope, SearchFailed, hybrid_search
from app.config import get_settings
from app.db.models import Item, TopicPage

log = logging.getLogger(__name__)

ASK_SYSTEM = """You answer questions about the user's personal library of \
saved things (videos, posts, articles, PDFs, images) and the wiki pages \
written from them, using ONLY what the passages below and your lookups return.

The question comes with the passages a search of the library found for it. \
When they answer it, answer from them. When they don't, or the question is \
about many items at once (a list, a count, everything of one kind or from one \
period, a comparison), look further before you answer:
- search: another search, in other words or narrowed by source, kind or save \
  date.
- list_items: saved items with their titles, kinds, dates and summaries, and \
  how many match. This is how to answer "list every…", "how many…" and "what \
  did I save…".
- read: one item or wiki page in full, when a passage is cut short.
Make as few lookups as the question needs, and write nothing until you are \
ready to answer.

Rules:
- Be concise. 1-4 sentences for simple questions; bullets for lists.
- ALWAYS cite the source item for every claim using the format \
  `[item:UUID]` for raw items or `[wiki:slug]` for synthesized pages.
  Put citations inline right after the claim they support. In a list of \
  items, cite each item on its own line.
- Each passage says what kind of item it comes from and the day the user \
  saved it (for a wiki page, the day it was last updated): use them for \
  questions about when something was saved or what kind of thing it was.
- Earlier questions and answers, when there are any, tell you what a \
  follow-up refers to.
- If nothing you found answers the question, say "I don't have \
  anything saved about that" — do not invent.
- Prefer the user's own framing/words where helpful.
"""

HISTORY_TURNS = 6
TURN_CHARS = 4_000
CONTEXT_CHUNKS = 6
PER_SOURCE = 2
ANSWER_MAX_TOKENS = 16_000
MAX_LOOKUP_ROUNDS = 5
PLAN_TIMEOUT_S = 10.0
READING = "Reading what turned up"
THINKING = "Thinking it over"

PLAN_SYSTEM = """You prepare a search of the user's library of saved \
things: web pages, posts on X (Twitter), Instagram posts and reels, YouTube \
videos, Reddit posts, PDFs and images, and wiki pages written from them.

From the latest question, and the conversation before it when there is one, \
return:
- query: the latest question as a search query that stands on its own. \
Replace references to the conversation ("the second one", "he", "that \
video") with the names and topics they refer to. Keep proper nouns, handles \
and distinctive words. Leave out words that only say when something was \
saved or what kind of item it is. If nothing is left (as in "what did I save \
yesterday?"), describe what is asked for in a few words, like "saved items".
- source: only when the question asks for one kind of item: "twitter" (a \
tweet, a post on X), "instagram" (a reel, an Instagram post), "youtube", \
"reddit", "web" (an article, a web page, a blog post), "pdf", "image" (a \
photo, a screenshot, an uploaded picture). Otherwise null.
- since and until: only when the question limits when the item was saved, \
as YYYY-MM-DD dates, both included, worked out from today's date: \
"yesterday" is since = until = yesterday, "last week" the 7 days before \
today, "this month" from the 1st to today. Otherwise null.
"""

_NULLABLE_DATE = {"anyOf": [{"type": "string", "format": "date"}, {"type": "null"}]}
PLAN_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "query": {"type": "string"},
        "source": {"anyOf": [{"type": "string", "enum": list(SOURCES)}, {"type": "null"}]},
        "since": _NULLABLE_DATE,
        "until": _NULLABLE_DATE,
    },
    "required": ["query", "source", "since", "until"],
    "additionalProperties": False,
}


@dataclass
class Citation:
    kind: str
    id: uuid.UUID
    title: str | None
    url: str | None
    slug: str | None


@dataclass
class AskResult:
    answer: str
    citations: list[Citation]


@dataclass(frozen=True)
class Turn:
    question: str
    answer: str


@dataclass(frozen=True)
class Plan:
    query: str
    filters: Filters


CITATION_RE = re.compile(r"\[(item|wiki):([A-Za-z0-9_\-]+)\]")


def zone(name: str | None) -> tzinfo:
    if name:
        try:
            return ZoneInfo(name)
        except (ZoneInfoNotFoundError, ValueError):
            log.info("unknown time zone %r, using UTC", name)
    return UTC


def _recent(history: Sequence[Turn]) -> list[Turn]:
    answered = [t for t in history if t.question.strip() and t.answer.strip()]
    return [
        Turn(question=t.question[:TURN_CHARS], answer=t.answer[:TURN_CHARS])
        for t in answered[-HISTORY_TURNS:]
    ]


async def resolve_scope(
    session: AsyncSession,
    user_id: uuid.UUID,
    *,
    item: uuid.UUID | None = None,
    topic: str | None = None,
) -> Scope | None:
    if item is None and topic is None:
        return None
    if item is not None:
        found = await session.scalar(
            select(Item.id).where(Item.id == item).where(Item.user_id == user_id)
        )
        if found is None:
            raise LookupError("Item not found")
        scope = Scope(item_ids=(item,))
    else:
        page = (
            await session.execute(
                select(TopicPage.id, TopicPage.source_item_ids)
                .where(TopicPage.slug == topic)
                .where(TopicPage.user_id == user_id)
            )
        ).first()
        if page is None:
            raise LookupError("Topic page not found")
        scope = Scope(item_ids=tuple(page.source_item_ids or ()), page_ids=(page.id,))
    await session.commit()
    return scope


def _read_plan(out: dict[str, Any], question: str, tz: tzinfo) -> Plan:
    def day(value: Any) -> date | None:
        try:
            return date.fromisoformat(value) if isinstance(value, str) else None
        except ValueError:
            return None

    query = out.get("query")
    source = out.get("source")
    since, until = day(out.get("since")), day(out.get("until"))
    if since and until and since > until:
        since, until = until, since
    return Plan(
        query=query.strip() if isinstance(query, str) and query.strip() else question,
        filters=Filters(
            source=source if source in SOURCES else None, since=since, until=until, tz=tz
        ),
    )


async def plan_query(question: str, history: Sequence[Turn], today: date, tz: tzinfo = UTC) -> Plan:
    lines = [f"Today is {today.isoformat()} ({tz})."]
    if history:
        convo = "\n\n".join(
            f"User: {t.question}\nAssistant: {CITATION_RE.sub('', t.answer)}" for t in history
        )
        lines.append(f"Conversation so far:\n\n{convo}")
    lines.append(f"Latest question: {question}")
    try:
        async with asyncio.timeout(PLAN_TIMEOUT_S):
            out = await claude_json(
                purpose="ask_plan",
                schema=PLAN_SCHEMA,
                effort="low",
                job="analysis",
                max_tokens=2048,
                system=PLAN_SYSTEM,
                messages=[{"role": "user", "content": "\n\n".join(lines)}],
            )
    except Exception:
        log.warning("query planning failed, searching with the question as asked", exc_info=True)
        return Plan(query=question, filters=Filters())
    return _read_plan(out, question, tz)


async def retrieve(
    session: AsyncSession,
    question: str,
    user_id: uuid.UUID,
    *,
    history: Sequence[Turn] = (),
    scope: Scope | None = None,
    today: date | None = None,
    tz: tzinfo = UTC,
) -> list[Candidate]:
    plan = await plan_query(question, history, today or datetime.now(tz).date(), tz)
    one_item = scope is not None and scope.one_item

    async def search(
        filters: Filters | None, not_embedded: BaseException | None = None
    ) -> list[Candidate]:
        return await hybrid_search(
            session,
            plan.query,
            user_id,
            final_limit=CONTEXT_CHUNKS,
            scope=scope,
            filters=filters,
            per_parent=None if one_item else PER_SOURCE,
            not_embedded=not_embedded,
        )

    # The query is the same without the filters: don't wait on Voyage for it twice.
    not_embedded: BaseException | None = None
    if plan.filters:
        try:
            if chunks := await search(plan.filters):
                return chunks
        except SearchFailed as exc:
            not_embedded = exc.reason
    try:
        return await search(None, not_embedded)
    except SearchFailed as exc:
        raise exc.reason from exc


def _messages(
    question: str, history: Sequence[Turn], chunks: list[Candidate], today: date, tz: tzinfo
) -> list[dict[str, Any]]:
    messages: list[dict[str, Any]] = []
    for t in history:
        messages.append({"role": "user", "content": t.question})
        messages.append({"role": "assistant", "content": t.answer})
    context = format_chunks(chunks, tz)
    messages.append(
        {
            "role": "user",
            "content": f"Today is {today.isoformat()} ({tz}).\n\nContext:\n\n{context}"
            f"\n\nQuestion: {question}\n\nAnswer with citations:",
        }
    )
    return messages


async def _collect_citations(
    session: AsyncSession,
    answer: str,
    chunks: list[Candidate],
    user_id: uuid.UUID,
) -> list[Citation]:
    cited_item_ids: set[uuid.UUID] = set()
    cited_slugs: set[str] = set()
    for m in CITATION_RE.finditer(answer):
        kind, ref = m.group(1), m.group(2)
        if kind == "item":
            try:
                cited_item_ids.add(uuid.UUID(ref))
            except ValueError:
                continue
        else:
            cited_slugs.add(ref)

    if not cited_item_ids and not cited_slugs:
        seen: set[tuple[str, uuid.UUID]] = set()
        result: list[Citation] = []
        for c in chunks[:3]:
            key = (c.kind, c.parent_id)
            if key in seen:
                continue
            seen.add(key)
            result.append(
                Citation(
                    kind=c.kind,
                    id=c.parent_id,
                    title=c.title,
                    url=c.url,
                    slug=c.slug,
                )
            )
        return result

    citations: list[Citation] = []
    if cited_item_ids:
        rows = await session.execute(
            select(Item).where(Item.id.in_(cited_item_ids)).where(Item.user_id == user_id)
        )
        for item in rows.scalars():
            citations.append(
                Citation(
                    kind="item",
                    id=item.id,
                    title=item.title,
                    url=item.url,
                    slug=None,
                )
            )
    if cited_slugs:
        pages = await session.execute(
            select(TopicPage)
            .where(TopicPage.slug.in_(cited_slugs))
            .where(TopicPage.user_id == user_id)
        )
        for tp in pages.scalars():
            citations.append(
                Citation(
                    kind="topic_page",
                    id=tp.id,
                    title=tp.title,
                    url=None,
                    slug=tp.slug,
                )
            )
    return citations


@dataclass
class StreamToken:
    text: str


@dataclass
class StreamDone:
    citations: list[Citation]


async def ask_stream(
    session: AsyncSession,
    question: str,
    user_id: uuid.UUID,
    *,
    history: Sequence[Turn] = (),
    scope: Scope | None = None,
    tz: tzinfo = UTC,
) -> AsyncIterator[StreamToken | StreamStep | StreamDone]:
    today = datetime.now(tz).date()
    history = _recent(history)
    chunks = await retrieve(
        session, question, user_id, history=history, scope=scope, today=today, tz=tz
    )
    if not chunks:
        yield StreamToken(text="I don't have anything saved about that.")
        yield StreamDone(citations=[])
        return

    settings = get_settings()
    toolbox = Toolbox(session=session, user_id=user_id, scope=scope, tz=tz)
    messages = _messages(question, history, chunks, today, tz)
    pieces: list[str] = []
    yield StreamStep(text=READING)
    for round_ in range(MAX_LOOKUP_ROUNDS + 1):
        async with claude_stream(
            purpose="ask",
            timeout_s=settings.ask_timeout_s,
            effort="medium",
            job="ask",
            max_tokens=ANSWER_MAX_TOKENS,
            system=ASK_SYSTEM,
            tools=TOOLS,
            messages=messages,
        ) as stream:
            wrote = False
            async for text in stream.text_stream:
                wrote = True
                pieces.append(text)
                yield StreamToken(text=text)
            message = await stream.get_final_message()

        # Only a turn that stopped to look something up goes on; one cut off
        # at max_tokens may hold half a call. The calls are the ones the turn
        # keeps when it is sent back: each must get its answer, and no other.
        turn = echo(message.content)
        calls = [b for b in turn if b.type == "tool_use"]
        if message.stop_reason != "tool_use" or not calls or round_ == MAX_LOOKUP_ROUNDS:
            break
        if wrote:
            pieces.append("\n\n")
            yield StreamToken(text="\n\n")
        results: list[dict[str, Any]] = []
        async for step in lookups(toolbox, calls):
            if isinstance(step, StreamStep):
                yield step
            else:
                results.append(step)
        if round_ == MAX_LOOKUP_ROUNDS - 1:
            results.append(
                {"type": "text", "text": "That was the last lookup. Answer now from what you have."}
            )
        messages.append({"role": "assistant", "content": turn})
        messages.append({"role": "user", "content": results})
        yield StreamStep(text=THINKING)

    answer = "".join(pieces).strip()
    if not answer:
        yield StreamToken(
            text="I couldn't finish looking that up. Try asking about a smaller part of it."
        )
        yield StreamDone(citations=[])
        return
    citations = await _collect_citations(session, answer, chunks, user_id)
    yield StreamDone(citations=citations)


async def ask(
    session: AsyncSession,
    question: str,
    user_id: uuid.UUID,
    *,
    history: Sequence[Turn] = (),
    scope: Scope | None = None,
    tz: tzinfo = UTC,
) -> AskResult:
    pieces: list[str] = []
    citations: list[Citation] = []
    async for event in ask_stream(session, question, user_id, history=history, scope=scope, tz=tz):
        if isinstance(event, StreamToken):
            pieces.append(event.text)
        elif isinstance(event, StreamDone):
            citations = event.citations
    return AskResult(answer="".join(pieces).strip(), citations=citations)
