"""reminders, smart lists and briefs: a time to be reminded of a save, saved filters, and the weekly page about the week's saves

Revision ID: 0016_reminders_lists_briefs
Revises: 0015_item_count
Create Date: 2026-12-02
"""

from collections.abc import Sequence

import sqlalchemy as sa
from sqlalchemy.dialects import postgresql

from alembic import op

revision: str = "0016_reminders_lists_briefs"
down_revision: str | None = "0015_item_count"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.add_column("items", sa.Column("remind_at", sa.DateTime(timezone=True)))

    op.create_table(
        "smart_lists",
        sa.Column("id", postgresql.UUID(as_uuid=True), primary_key=True),
        sa.Column(
            "user_id",
            postgresql.UUID(as_uuid=True),
            sa.ForeignKey("users.id", ondelete="CASCADE"),
            nullable=False,
        ),
        sa.Column("name", sa.Text(), nullable=False),
        sa.Column("words", postgresql.ARRAY(sa.Text()), nullable=False, server_default="{}"),
        sa.Column("sources", postgresql.ARRAY(sa.Text()), nullable=False, server_default="{}"),
        sa.Column("kinds", postgresql.ARRAY(sa.Text()), nullable=False, server_default="{}"),
        sa.Column("done", sa.Boolean()),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
        sa.Column(
            "updated_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
    )
    op.create_index("ix_smart_lists_user_id", "smart_lists", ["user_id"])

    op.create_table(
        "briefs",
        sa.Column("id", postgresql.UUID(as_uuid=True), primary_key=True),
        sa.Column(
            "user_id",
            postgresql.UUID(as_uuid=True),
            sa.ForeignKey("users.id", ondelete="CASCADE"),
            nullable=False,
        ),
        sa.Column("starts_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("ends_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("saves", sa.Integer(), nullable=False),
        sa.Column("body", postgresql.JSONB(), nullable=False),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
        # Also what finds a user's newest brief.
        sa.UniqueConstraint("user_id", "starts_at", name="uq_briefs_user_starts"),
    )


def downgrade() -> None:
    op.drop_table("briefs")
    op.drop_index("ix_smart_lists_user_id", table_name="smart_lists")
    op.drop_table("smart_lists")
    op.drop_column("items", "remind_at")
