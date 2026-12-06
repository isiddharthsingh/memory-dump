from alembic.autogenerate import compare_metadata
from alembic.migration import MigrationContext
from sqlalchemy import create_engine


def test_the_models_match_the_migrations() -> None:
    from app.config import get_settings
    from app.db.models import Base

    engine = create_engine(get_settings().sync_database_url)
    try:
        with engine.connect() as conn:
            diffs = compare_metadata(MigrationContext.configure(conn), Base.metadata)
    finally:
        engine.dispose()
    assert diffs == [], (
        "app/db/models.py and the database at the newest migration disagree. Write a "
        "migration for the change (`alembic revision -m ...`, numbered after the last in "
        "alembic/versions, with a downgrade) and apply it (`alembic upgrade head`): "
        f"{diffs}"
    )
