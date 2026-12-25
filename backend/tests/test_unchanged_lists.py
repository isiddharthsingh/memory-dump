import uuid
from collections.abc import Callable, Iterator
from datetime import UTC, datetime, timedelta
from typing import Any

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, insert, update

from app.config import get_settings
from app.db.models import EMBED_DIM, Item, ItemChunk, TopicPage
from app.main import app
from tests.conftest import Jobs, signup

_START = datetime(2026, 11, 1, tzinfo=UTC)
_ITEMS = "/v1/items"
_DONE = "/v1/items?done=true"
_REMINDERS = "/v1/items?reminder=true"
_READY = "/v1/items?status=ready"
_TAGS = "/v1/items/tags"
_PLACES = "/v1/items/places"
_WIKI = "/v1/wiki"
_LISTS = "/v1/lists"
_CHATS = "/v1/chats"


@pytest.fixture
def client() -> Iterator[TestClient]:
    with TestClient(app) as c:
        yield c


@pytest.fixture
def db() -> Iterator[Any]:
    engine = create_engine(get_settings().sync_database_url)
    yield engine
    engine.dispose()


class Library:
    def __init__(self, client: TestClient, db: Any) -> None:
        self.client, self.db = client, db
        self.auth = signup(client)
        self.user_id = uuid.UUID(client.get("/v1/auth/me", headers=self.auth).json()["id"])

    def get(self, path: str, etag: str | None = None, **headers: str) -> Any:
        sent = {"If-None-Match": etag} if etag else {}
        return self.client.get(path, headers={**self.auth, **sent, **headers})

    def item(self, title: str, n: int, **values: Any) -> str:
        item_id = uuid.uuid4()
        with self.db.begin() as conn:
            conn.execute(
                insert(Item.__table__).values(
                    id=item_id,
                    user_id=self.user_id,
                    url=f"https://example.com/{item_id}",
                    title=title,
                    created_at=_START + timedelta(hours=n),
                    **{"source": "web", "status": "ready", **values},
                )
            )
            conn.execute(
                insert(ItemChunk.__table__).values(
                    item_id=item_id,
                    user_id=self.user_id,
                    ord=0,
                    text=title,
                    embedding=[1.0] + [0.0] * (EMBED_DIM - 1),
                )
            )
        return str(item_id)

    def change(self, table: Any, row_id: str, **values: Any) -> None:
        with self.db.begin() as conn:
            conn.execute(
                update(table.__table__).where(table.id == uuid.UUID(row_id)).values(values)
            )

    def sent_again(self, paths: list[str], change: Callable[[], object]) -> set[str]:
        before = {path: self.get(path) for path in paths}
        change()
        again = {path: self.get(path, before[path].headers["etag"]) for path in paths}
        for path, resp in again.items():
            now = self.get(path).content
            assert (resp.status_code == 304) == (now == before[path].content), path
            assert resp.content == (b"" if resp.status_code == 304 else now), path
        return {path for path, resp in again.items() if resp.status_code == 200}


@pytest.fixture
def library(client: TestClient, db: Any) -> Iterator[Library]:
    made = Library(client, db)
    yield made
    client.delete("/v1/auth/me", headers=made.auth)


def _chat(library: Library, chat_id: str, *questions: str) -> None:
    turns = [{"id": str(uuid.uuid4()), "question": q, "status": "done"} for q in questions]
    resp = library.client.put(f"/v1/chats/{chat_id}", json={"turns": turns}, headers=library.auth)
    assert resp.status_code == 200, resp.text


def test_a_list_is_sent_again_only_when_something_on_it_changed(
    library: Library, jobs: Jobs
) -> None:
    client, auth = library.client, library.auth
    place = {"places": [{"name": "Ichiran", "address": "Tokyo"}]}
    old = library.item("Ichiran", 1, kind="place", details=place, tags=["ramen"])
    new = library.item("Shoyu ramen", 2, kind="recipe", tags=["ramen"])
    page_id, chat_id = str(uuid.uuid4()), str(uuid.uuid4())
    with library.db.begin() as conn:
        conn.execute(
            insert(TopicPage.__table__).values(
                id=uuid.UUID(page_id),
                user_id=library.user_id,
                slug="ramen",
                title="Ramen",
                body_md="Noodles.",
                source_item_ids=[uuid.UUID(old), uuid.UUID(new)],
            )
        )
    todo = {"name": "To cook", "words": [], "sources": [], "kinds": ["recipe"], "done": False}
    list_id = client.post(_LISTS, json=todo, headers=auth).json()["id"]
    _chat(library, chat_id, "What broth?")

    listed, after = f"/v1/items?list={list_id}", f"/v1/items?before={new}"
    tagged, related = "/v1/items?tag=ramen", f"/v1/items/{old}/related"
    paths = [
        *(_ITEMS, _READY, _DONE, _REMINDERS, tagged, listed, after),
        *(_TAGS, _PLACES, related, _WIKI, _LISTS, _CHATS),
    ]

    def changed(change: Callable[[], object]) -> set[str]:
        return library.sent_again(paths, change)

    everywhere = {_ITEMS, _READY, tagged, listed, related}
    assert changed(lambda: None) == set()
    assert changed(lambda: library.change(Item, new, title="Miso ramen")) == everywhere
    assert changed(
        lambda: client.put(
            f"/v1/items/{new}/reminder", json={"at": "2027-01-01T09:00Z"}, headers=auth
        )
    ) == everywhere | {_REMINDERS}
    assert changed(
        lambda: client.put(f"/v1/items/{new}/done", json={"done": True}, headers=auth)
    ) == everywhere | {_REMINDERS, _DONE, _LISTS}
    assert changed(lambda: library.change(Item, old, status="failed", error="Gone")) == {
        *(_ITEMS, _READY, tagged, after, _PLACES)
    }
    library.change(Item, old, status="ready", error=None)
    assert changed(lambda: library.change(Item, old, created_at=_START + timedelta(hours=3))) == {
        _ITEMS,
        _READY,
        tagged,
        after,
        _PLACES,
    }
    assert changed(lambda: library.change(TopicPage, page_id, version=2)) == {_WIKI, related}
    assert changed(lambda: _chat(library, chat_id, "What broth?", "Which noodles?")) == {_CHATS}
    assert changed(
        lambda: client.put(f"/v1/lists/{list_id}", json={**todo, "name": "Soon"}, headers=auth)
    ) == {_LISTS}

    paths.remove(after)
    assert changed(lambda: client.delete(f"/v1/items/{new}", headers=auth)) == {
        *(_ITEMS, _READY, _DONE, _REMINDERS, tagged, _TAGS, related)
    }


def test_rows_that_tie_are_always_in_the_same_order(library: Library) -> None:
    tags = [f"tag-{n}" for n in range(8)]
    item = library.item("One", 1, tags=tags[::-1])
    pages = sorted(str(uuid.uuid4()) for _ in range(8))
    with library.db.begin() as conn:
        for page in reversed(pages):
            conn.execute(
                insert(TopicPage.__table__).values(
                    id=uuid.UUID(page),
                    user_id=library.user_id,
                    slug=page,
                    title="Ramen",
                    body_md="Noodles.",
                    source_item_ids=[uuid.UUID(item)],
                )
            )
    alike = sorted(library.item(f"Alike {n}", n) for n in range(2, 7))
    related = library.get(f"/v1/items/{item}/related").json()
    assert [t["tag"] for t in library.get(_TAGS).json()["tags"]] == tags
    assert [p["id"] for p in library.get(_WIKI).json()] == pages
    assert [p["id"] for p in related["in_wiki"]] == pages
    assert [i["id"] for i in related["related"]] == alike


def test_the_item_count_is_right_when_the_page_itself_did_not_change(
    library: Library, jobs: Jobs
) -> None:
    oldest = library.item("Oldest", 1)
    library.item("Newest", 2)
    first = library.get("/v1/items?limit=1")
    assert first.headers["x-item-count"] == "2"
    assert library.client.delete(f"/v1/items/{oldest}", headers=library.auth).status_code == 204
    again = library.get("/v1/items?limit=1", first.headers["etag"])
    assert again.status_code == 304
    assert again.headers["x-item-count"] == "1"


def test_another_account_gets_its_own_list(library: Library, client: TestClient, db: Any) -> None:
    library.item("Mine", 1)
    etag = library.get(_ITEMS).headers["etag"]
    other = Library(client, db)
    try:
        theirs = other.get(_ITEMS, etag)
        assert (theirs.status_code, theirs.json()) == (200, [])
        assert theirs.headers["x-item-count"] == "0"
    finally:
        client.delete("/v1/auth/me", headers=other.auth)


def test_a_compressed_list_and_a_plain_one_are_the_same_list(library: Library) -> None:
    for n in range(5):
        library.item(f"{n} " + "ramen " * 100, n)
    small = library.get(_ITEMS, **{"Accept-Encoding": "gzip"})
    plain = library.get(_ITEMS, **{"Accept-Encoding": "identity"})
    assert small.headers["content-encoding"] == "gzip"
    assert "content-encoding" not in plain.headers
    assert small.content == plain.content
    assert small.headers["etag"] == plain.headers["etag"]
    assert small.headers["etag"].startswith('W/"')
    for encoding in ("gzip", "identity"):
        again = library.get(_ITEMS, small.headers["etag"], **{"Accept-Encoding": encoding})
        assert (again.status_code, again.content) == (304, b"")
        assert "content-encoding" not in again.headers
