import uuid
from collections.abc import Iterator
from datetime import UTC, datetime, timedelta
from typing import Any

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, insert, select, update

from app.config import get_settings
from app.db.models import Item
from app.main import app
from tests.conftest import signup


@pytest.fixture
def client() -> Iterator[TestClient]:
    with TestClient(app) as c:
        yield c


@pytest.fixture
def account(client: TestClient) -> Iterator[tuple[dict[str, str], uuid.UUID]]:
    headers = signup(client)
    yield headers, uuid.UUID(client.get("/v1/auth/me", headers=headers).json()["id"])
    client.delete("/v1/auth/me", headers=headers)


@pytest.fixture
def db() -> Iterator[Any]:
    engine = create_engine(get_settings().sync_database_url)
    yield engine
    engine.dispose()


def _item(db: Any, user_id: uuid.UUID, title: str, **values: Any) -> str:
    item_id = uuid.uuid4()
    with db.begin() as conn:
        conn.execute(
            insert(Item.__table__).values(
                id=item_id,
                user_id=user_id,
                url=f"https://example.com/{item_id}",
                title=title,
                **{"source": "web", "status": "ready", **values},
            )
        )
    return str(item_id)


def _updated_at(db: Any, item_id: str) -> datetime:
    with db.connect() as conn:
        return conn.execute(
            select(Item.updated_at).where(Item.id == uuid.UUID(item_id))
        ).scalar_one()


def test_a_reminder_is_set_and_cleared_without_running_anything_again(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    auth, user_id = account
    held = _item(db, user_id, "Try this pasta")
    other = _item(db, user_id, "Not held")
    with db.begin() as conn:
        conn.execute(
            update(Item.__table__)
            .where(Item.user_id == user_id)
            .values(updated_at=datetime(2026, 1, 1, tzinfo=UTC))
        )
    before = _updated_at(db, held)

    at = "2026-12-25T09:00:00+05:30"
    resp = client.put(f"/v1/items/{held}/reminder", json={"at": at}, headers=auth)
    assert resp.status_code == 200, resp.text
    body = resp.json()
    assert datetime.fromisoformat(body["remind_at"]) == datetime.fromisoformat(at)
    assert body["status"] == "ready" and body["title"] == "Try this pasta"
    assert _updated_at(db, held) > before
    changes = client.get(
        "/v1/items/changes",
        params={"since": (datetime.now(UTC) - timedelta(minutes=5)).isoformat()},
        headers=auth,
    ).json()
    assert held in changes["changed"] and other not in changes["changed"]
    assert client.get(f"/v1/items/{held}", headers=auth).json()["remind_at"] == body["remind_at"]

    def listed(**params: Any) -> list[str]:
        resp = client.get("/v1/items", params=params, headers=auth)
        assert resp.status_code == 200, resp.text
        assert "X-Item-Count" not in resp.headers
        return [i["id"] for i in resp.json()]

    assert listed(reminder="true") == [held]
    assert listed(reminder="false") == [other]
    assert next(i for i in client.get("/v1/items", headers=auth).json() if i["id"] == held)[
        "remind_at"
    ]

    assert (
        client.put(f"/v1/items/{held}/reminder", json={"at": None}, headers=auth).json()[
            "remind_at"
        ]
        is None
    )
    client.put(f"/v1/items/{held}/reminder", json={"at": at}, headers=auth)
    assert (
        client.put(f"/v1/items/{held}/reminder", json={}, headers=auth).json()["remind_at"] is None
    )
    assert listed(reminder="true") == []


def test_someone_elses_item_gets_no_reminder(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    auth, _ = account
    stranger = signup(client)
    try:
        stranger_id = uuid.UUID(client.get("/v1/auth/me", headers=stranger).json()["id"])
        theirs = _item(db, stranger_id, "Theirs")
        resp = client.put(
            f"/v1/items/{theirs}/reminder", json={"at": "2026-12-25T09:00:00Z"}, headers=auth
        )
        assert resp.status_code == 404
        assert client.get(f"/v1/items/{theirs}", headers=stranger).json()["remind_at"] is None
    finally:
        client.delete("/v1/auth/me", headers=stranger)


def test_progress_counts_the_ready_items_of_a_kind_and_how_many_are_done(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    auth, user_id = account
    _item(db, user_id, "Sourdough", kind="howto", done_at=datetime.now(UTC))
    _item(db, user_id, "Knife skills", kind="howto")
    _item(db, user_id, "Fix a zip", kind="howto")
    _item(db, user_id, "Still saving", kind="howto", status="pending")
    _item(db, user_id, "Ramen", kind="recipe", done_at=datetime.now(UTC))
    stranger = signup(client)
    try:
        stranger_id = uuid.UUID(client.get("/v1/auth/me", headers=stranger).json()["id"])
        _item(db, stranger_id, "Theirs", kind="howto", done_at=datetime.now(UTC))

        resp = client.get("/v1/items/progress", params={"kind": "howto"}, headers=auth)
        assert resp.status_code == 200, resp.text
        assert resp.json() == {"total": 3, "done": 1}
        assert client.get("/v1/items/progress", params={"kind": "media"}, headers=auth).json() == {
            "total": 0,
            "done": 0,
        }
    finally:
        client.delete("/v1/auth/me", headers=stranger)
    assert (
        client.get("/v1/items/progress", params={"kind": "idea"}, headers=auth).status_code == 422
    )
    assert client.get("/v1/items/progress", headers=auth).status_code == 422
    assert client.get("/v1/items/progress", params={"kind": "howto"}).status_code == 401


def test_busy_counts_the_callers_pending_and_processing_items(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    auth, user_id = account
    for status in ("pending", "processing", "ready", "failed"):
        _item(db, user_id, status, status=status)
    stranger = signup(client)
    try:
        stranger_id = uuid.UUID(client.get("/v1/auth/me", headers=stranger).json()["id"])
        _item(db, stranger_id, "Theirs", status="pending")

        resp = client.get("/v1/items/busy", headers=auth)
        assert resp.status_code == 200, resp.text
        assert resp.json() == {"count": 2}
    finally:
        client.delete("/v1/auth/me", headers=stranger)
    assert client.get("/v1/items/busy").status_code == 401
