"""item count: how many items each user has, kept by a trigger

Revision ID: 0015_item_count
Revises: 0014_ai_consent
Create Date: 2026-12-01
"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op

revision: str = "0015_item_count"
down_revision: str | None = "0014_ai_consent"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.add_column(
        "users", sa.Column("item_count", sa.Integer(), nullable=False, server_default="0")
    )
    # In the insert's or delete's own transaction, so it never drifts from the
    # rows, whichever code (or cascade) writes them. One user's saves only
    # touch that user's row.
    op.execute(
        """
        CREATE FUNCTION count_items() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          IF TG_OP = 'INSERT' THEN
            UPDATE users SET item_count = item_count + 1 WHERE id = NEW.user_id;
          ELSE
            UPDATE users SET item_count = item_count - 1 WHERE id = OLD.user_id;
          END IF;
          RETURN NULL;
        END $$
        """
    )
    # The trigger first: creating it locks items against writes until this
    # commits, so none lands between it and the count below.
    op.execute(
        "CREATE TRIGGER items_count AFTER INSERT OR DELETE ON items "
        "FOR EACH ROW EXECUTE FUNCTION count_items()"
    )
    op.execute(
        "UPDATE users SET item_count = (SELECT count(*) FROM items WHERE items.user_id = users.id)"
    )


def downgrade() -> None:
    op.execute("DROP TRIGGER items_count ON items")
    op.execute("DROP FUNCTION count_items()")
    op.drop_column("users", "item_count")
