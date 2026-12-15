"""keeps: what an Instagram save shows that's worth opening, pasting or looking up

Revision ID: 0019_keeps
Revises: 0018_item_lines
Create Date: 2026-12-15
"""

from collections.abc import Sequence

import sqlalchemy as sa
from sqlalchemy.dialects import postgresql

from alembic import op

revision: str = "0019_keeps"
down_revision: str | None = "0018_item_lines"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.add_column("items", sa.Column("keeps", postgresql.JSONB()))


def downgrade() -> None:
    op.drop_column("items", "keeps")
