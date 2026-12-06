"""The models (app/db/models.py) and the migrations describe one schema."""

from typing import Any

from alembic.autogenerate import compare_metadata
from alembic.migration import MigrationContext
from sqlalchemy import create_engine

# What the migrations make and the models leave out, on purpose: the stored
# tsvector columns and the HNSW, GIN and partial indexes written by hand in
# 0001_initial and later (their expressions must stay immutable, see commit
# 7d70d17). Autogenerate proposes dropping all of these: never apply that part
# of its output.
HAND_WRITTEN = {
    ("remove_column", "item_chunks", "fts"),
    ("remove_column", "items", "fts_doc"),
    ("remove_column", "topic_page_chunks", "fts"),
    ("remove_column", "topic_pages", "fts_doc"),
    *(
        ("remove_index", name)
        for name in (
            "ix_item_chunks_embedding",
            "ix_item_chunks_fts",
            "ix_item_chunks_item_id",
            "ix_items_brands_products",
            "ix_items_created_at",
            "ix_items_fts",
            "ix_items_handles",
            "ix_items_people",
            "ix_items_status",
            "ix_items_tags",
            "ix_items_unsettled",
            "ix_items_wiki_pending",
            "ix_topic_page_chunks_embedding",
            "ix_topic_page_chunks_fts",
            "ix_topic_page_chunks_topic_page_id",
            "ix_topic_pages_fts",
        )
    ),
}


def _key(diff: tuple[Any, ...]) -> tuple[str, ...]:
    kind = diff[0]
    if kind in ("add_index", "remove_index"):
        return (kind, diff[1].name)
    if kind in ("add_column", "remove_column"):
        return (kind, diff[2], diff[3].name)
    if kind in ("add_table", "remove_table"):
        return (kind, diff[1].name)
    if kind.startswith("modify_"):
        return (kind, diff[2], diff[3])
    return (kind, repr(diff[1:]))


def test_the_models_match_the_migrations() -> None:
    from app.config import get_settings
    from app.db.models import Base

    engine = create_engine(get_settings().sync_database_url)
    try:
        with engine.connect() as conn:
            diffs = compare_metadata(MigrationContext.configure(conn), Base.metadata)
    finally:
        engine.dispose()
    # A column's changes come as a list of tuples, everything else as a tuple.
    flat = [d for diff in diffs for d in (diff if isinstance(diff, list) else [diff])]
    found = {_key(d) for d in flat}
    # Each hand-written column and index shows up as one autogenerate would drop;
    # one that doesn't is gone from the database.
    gone = sorted(k for k in HAND_WRITTEN if k[0].startswith("remove_") and k not in found)
    assert not gone, (
        "The database at the newest migration lacks columns or indexes the migrations wrote "
        "by hand (full-text search, vector search): did a migration drop them, perhaps from "
        f"autogenerate's output? Write one that puts them back: {gone}"
    )
    unexplained = sorted(found - HAND_WRITTEN)
    assert not unexplained, (
        "app/db/models.py and the database at the newest migration disagree. Write a "
        "migration for the change (`alembic revision -m ...`, numbered after the last in "
        "alembic/versions, with a downgrade) and apply it (`alembic upgrade head`), or, "
        f"for something written by hand on purpose, add it to HAND_WRITTEN: {unexplained}"
    )
