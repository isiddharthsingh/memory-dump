"""item lines: the one line from a save worth reading again, and which save's line each day showed

Revision ID: 0018_item_lines
Revises: 0017_drop_wiki_stubs
Create Date: 2026-12-14
"""

from collections.abc import Sequence

import sqlalchemy as sa
from sqlalchemy.dialects import postgresql

from alembic import op

revision: str = "0018_item_lines"
down_revision: str | None = "0017_drop_wiki_stubs"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.create_table(
        "item_lines",
        sa.Column(
            "item_id",
            postgresql.UUID(as_uuid=True),
            sa.ForeignKey("items.id", ondelete="CASCADE"),
            primary_key=True,
        ),
        sa.Column(
            "user_id",
            postgresql.UUID(as_uuid=True),
            sa.ForeignKey("users.id", ondelete="CASCADE"),
            nullable=False,
        ),
        sa.Column("generation", sa.Integer(), nullable=False),
        sa.Column("text", sa.Text()),
        sa.Column("meaning", sa.Text()),
        sa.Column("said_by", sa.Text()),
        sa.Column("posted_by", sa.Text()),
        sa.Column("language", sa.String(16)),
        sa.Column("times_shown", sa.Integer(), nullable=False, server_default="0"),
        sa.Column("hidden_at", sa.DateTime(timezone=True)),
        sa.Column(
            "checked_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
    )
    op.create_index("ix_item_lines_user", "item_lines", ["user_id"])

    op.create_table(
        "line_days",
        sa.Column(
            "user_id",
            postgresql.UUID(as_uuid=True),
            sa.ForeignKey("users.id", ondelete="CASCADE"),
            primary_key=True,
        ),
        sa.Column("day", sa.Date(), primary_key=True),
        sa.Column(
            "item_id",
            postgresql.UUID(as_uuid=True),
            sa.ForeignKey("items.id", ondelete="CASCADE"),
            nullable=False,
        ),
    )
    op.create_index("ix_line_days_item", "line_days", ["item_id"])


def downgrade() -> None:
    op.drop_index("ix_line_days_item", table_name="line_days")
    op.drop_table("line_days")
    op.drop_index("ix_item_lines_user", table_name="item_lines")
    op.drop_table("item_lines")
