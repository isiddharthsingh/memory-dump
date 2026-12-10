"""wiki stubs: drop the empty pages once made for links, and point those links at real pages

Revision ID: 0017_drop_wiki_stubs
Revises: 0016_reminders_lists_briefs
Create Date: 2026-12-09
"""

import re
import uuid
from collections import defaultdict
from collections.abc import Collection, Sequence

import sqlalchemy as sa
from sqlalchemy.dialects import postgresql

from alembic import op
from app.ai.synthesize import WIKILINK_RE, relink

revision: str = "0017_drop_wiki_stubs"
down_revision: str | None = "0016_reminders_lists_briefs"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

_MERGED_FROM = re.compile(r"^## Merged from ([a-z0-9][a-z0-9\-]*)[ \t]*$", re.M)
_EMPTY_MERGE = re.compile(
    r"\n*^## Merged from ([a-z0-9][a-z0-9\-]*)[ \t]*\n+_pending_[ \t]*$", re.M
)
_STUB_LINE = re.compile(r"\n*^_pending_[ \t]*$", re.M)
_TRAILING_MERGE_HEADING = re.compile(r"\n*^## Merged from ([a-z0-9][a-z0-9\-]*)[ \t]*\s*\Z", re.M)


def upgrade() -> None:
    drop_stubs(op.get_bind())


def downgrade() -> None:
    pass


def drop_stubs(conn: sa.Connection, user_id: uuid.UUID | None = None) -> None:
    query = sa.text("SELECT id, user_id, slug, body_md, source_item_ids FROM topic_pages")
    if user_id is not None:
        query = sa.text(f"{query.text} WHERE user_id = :user_id").bindparams(user_id=user_id)
    pages = conn.execute(query).all()
    by_user: dict[uuid.UUID, list[sa.Row]] = defaultdict(list)
    for page in pages:
        by_user[page.user_id].append(page)
    for rows in by_user.values():
        real = {p.slug for p in rows if p.source_item_ids}
        merged_into: dict[str, str] = {}
        for p in rows:
            if p.slug in real:
                for gone in _MERGED_FROM.findall(p.body_md):
                    if gone not in real:
                        merged_into.setdefault(gone, p.slug)
        for p in rows:
            if p.slug not in real:
                conn.execute(sa.text("DELETE FROM topic_pages WHERE id = :id"), {"id": p.id})
                continue
            moved = {
                gone: None if merged_into.get(gone) == p.slug else merged_into.get(gone)
                for gone in set(WIKILINK_RE.findall(p.body_md)) - real
            }
            body = _tidy(p.body_md, moved)
            if body == p.body_md:
                continue
            conn.execute(
                sa.text(
                    "UPDATE topic_pages SET body_md = :body, backlinks = :links, "
                    "version = version + 1 WHERE id = :id"
                ).bindparams(sa.bindparam("links", type_=postgresql.ARRAY(sa.Text))),
                {
                    "id": p.id,
                    "body": body,
                    "links": sorted(set(WIKILINK_RE.findall(body)) - {p.slug}) or None,
                },
            )
            chunks = conn.execute(
                sa.text("SELECT id, text FROM topic_page_chunks WHERE topic_page_id = :id"),
                {"id": p.id},
            ).all()
            emptied = set(_EMPTY_MERGE.findall(p.body_md))
            for chunk_id, chunk in chunks:
                tidy = _tidy(chunk, moved, emptied)
                if not tidy:
                    conn.execute(
                        sa.text("DELETE FROM topic_page_chunks WHERE id = :id"), {"id": chunk_id}
                    )
                elif tidy != chunk:
                    conn.execute(
                        sa.text("UPDATE topic_page_chunks SET text = :text WHERE id = :id"),
                        {"id": chunk_id, "text": tidy},
                    )


def _tidy(text: str, moved: dict[str, str | None], emptied: Collection[str] = ()) -> str:
    text = _STUB_LINE.sub("", _EMPTY_MERGE.sub("", text))
    text = _TRAILING_MERGE_HEADING.sub(lambda m: "" if m.group(1) in emptied else m.group(0), text)
    return relink(text, moved).strip()
