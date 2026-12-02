"""A brief's body, the weekly page app/workers/brief.py writes and
`GET /briefs/latest` serves: {"themes": [{"name", "count", "text", "items"}],
"repeats": [item id], "try": [item id]}, ids as strings, theme text citing
items as `[item:<id>]`. Here: which items a body names, and taking items out
of it, which deleting an item does (`forget_item`) so no brief keeps a trace
of it."""

from __future__ import annotations

import re
import uuid
from typing import Any

from sqlalchemy import Text, select
from sqlalchemy.ext.asyncio import AsyncSession

from app.db.models import Brief

# An `[item:…]` marker and the space before it, which goes with it.
ITEM_MARKER_RE = re.compile(r"(\s*)\[item:([^\]]*)\]")
# A sentence: up to an end mark followed by a space or the end of the text
# (so "Node.js" or "v1.2" doesn't end one), with any markers that follow the
# mark, which cite it.
SENTENCE_RE = re.compile(r".+?(?:[.!?]+(?:\s*\[item:[^\]]*\])*(?=\s|$)|$)", re.S)


def sentences(text: str) -> list[str]:
    return [s.strip() for s in SENTENCE_RE.findall(text) if s.strip()]


def cited_only(text: str) -> str:
    """Only the sentences that cite a save: one that cites none can't be
    taken out when the save it describes is deleted."""
    return " ".join(s for s in sentences(text) if ITEM_MARKER_RE.search(s))


def referenced(body: dict[str, Any]) -> list[uuid.UUID]:
    """Every item the body names, in its themes, their text, the repeats or
    what to try; each once, in the order first named."""
    raw: list[str] = []
    for theme in body.get("themes") or []:
        raw += theme.get("items") or []
        raw += [m.group(2).strip() for m in ITEM_MARKER_RE.finditer(theme.get("text") or "")]
    raw += body.get("repeats") or []
    raw += body.get("try") or []
    ids: dict[uuid.UUID, None] = {}
    for value in raw:
        try:
            ids[uuid.UUID(str(value))] = None
        except ValueError:
            continue
    return list(ids)


def without(body: dict[str, Any], gone: set[str]) -> dict[str, Any]:
    """The body with the items `gone` (lowercase ids) taken out: off every
    list, every sentence that cites one out of the text (what it says about
    the item goes with it, not just the marker), a theme left with no items
    or no text dropped, and a theme's count down by one for each of its
    items that went."""

    def keep(ids: list[str]) -> list[str]:
        return [i for i in ids if i.lower() not in gone]

    def cites_gone(sentence: str) -> bool:
        return any(m.group(2).strip().lower() in gone for m in ITEM_MARKER_RE.finditer(sentence))

    themes = []
    for theme in body.get("themes") or []:
        listed = theme.get("items") or []
        items = keep(listed)
        text = " ".join(s for s in sentences(theme.get("text") or "") if not cites_gone(s))
        if not items or not text:
            continue
        count = max(int(theme.get("count") or 0) - (len(listed) - len(items)), len(items))
        themes.append({**theme, "items": items, "count": count, "text": text})
    return {
        **body,
        "themes": themes,
        "repeats": keep(body.get("repeats") or []),
        "try": keep(body.get("try") or []),
    }


async def forget_in_briefs(session: AsyncSession, user_id: uuid.UUID, item_id: uuid.UUID) -> None:
    """Takes a deleted item out of every brief of its owner's that names it,
    in the caller's transaction."""
    ref = str(item_id)
    briefs = (
        await session.execute(
            select(Brief)
            .where(Brief.user_id == user_id)
            .where(Brief.body.cast(Text).contains(ref, autoescape=True))
            .with_for_update()
        )
    ).scalars()
    for brief in briefs:
        brief.body = without(brief.body, {ref})
