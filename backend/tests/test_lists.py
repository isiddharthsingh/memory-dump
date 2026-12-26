import uuid
from collections.abc import Iterator
from datetime import UTC, datetime, timedelta
from typing import Any

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, func, insert, select

from app.api.lists import matching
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


_START = datetime(2026, 11, 1, tzinfo=UTC)


def _item(db: Any, user_id: uuid.UUID, title: str, n: int, **values: Any) -> str:
    item_id = uuid.uuid4()
    with db.begin() as conn:
        conn.execute(
            insert(Item.__table__).values(
                id=item_id,
                user_id=user_id,
                url=f"https://example.com/{item_id}",
                title=title,
                created_at=_START + timedelta(hours=n),
                **{"source": "web", "status": "ready", **values},
            )
        )
    return str(item_id)


def _filter(**values: Any) -> dict[str, Any]:
    return {"words": [], "sources": [], "kinds": [], "done": None, **values}


def test_a_word_matches_the_text_or_a_tag(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    auth, user_id = account
    titled = _item(db, user_id, "Claude Code tips for big repos", 1)
    summary = _item(db, user_id, "A video", 2, summary="How a Claude Code hook runs")
    tagged = _item(db, user_id, "Untitled", 3, tags=["system-design", "claude-code"])
    _item(db, user_id, "Code that Claude wrote", 4)
    _item(db, user_id, "Claude Code, still saving", 5, status="pending")
    by_person = _item(db, user_id, "An interview", 6, people=["Boris Cherny"])

    def preview(**values: Any) -> tuple[int, list[str]]:
        resp = client.post("/v1/lists/preview", json=_filter(**values), headers=auth)
        assert resp.status_code == 200, resp.text
        body = resp.json()
        return body["count"], [i["id"] for i in body["items"]]

    assert preview(words=["claude code"]) == (3, [tagged, summary, titled])
    assert preview(words=["Hooks"]) == (1, [summary])
    assert preview(words=["System Design"]) == (1, [tagged])
    assert preview(words=["design"]) == (1, [tagged])
    assert preview(words=["sign"]) == (0, [])
    assert preview(words=["cherny"]) == (1, [by_person])
    assert preview(words=["cherny", "hooks"]) == (2, [by_person, summary])
    assert preview(words=["volcano"]) == (0, [])
    assert preview(words=["the"]) == (0, [])
    assert preview()[0] == 5


def test_sources_kinds_and_done_narrow_a_list(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    auth, user_id = account
    reel = _item(db, user_id, "Ramen spot", 1, source="instagram", kind="place")
    been = _item(
        db, user_id, "Ramen bar", 2, source="instagram", kind="place", done_at=datetime.now(UTC)
    )
    video = _item(db, user_id, "Ramen recipe", 3, source="youtube", kind="recipe")
    pasta = _item(db, user_id, "Pasta place", 4, source="instagram", kind="place")

    def count(**values: Any) -> int:
        resp = client.post("/v1/lists/preview", json=_filter(**values), headers=auth)
        assert resp.status_code == 200, resp.text
        return int(resp.json()["count"])

    assert count(words=["ramen"]) == 3
    assert count(words=["ramen"], sources=["instagram"]) == 2
    assert count(words=["ramen"], sources=["instagram", "youtube"]) == 3
    assert count(words=["ramen"], kinds=["recipe"]) == 1
    assert count(words=["ramen"], done=False) == 2
    assert count(words=["ramen"], kinds=["place"], done=True) == 1
    assert count(kinds=["place"], done=False) == 2

    created = client.post(
        "/v1/lists",
        json={"name": "  Ramen to try  ", **_filter(words=["ramen"], done=False)},
        headers=auth,
    )
    assert created.status_code == 201, created.text
    ramen = created.json()
    assert ramen["name"] == "Ramen to try" and ramen["count"] == 2
    assert ramen["words"] == ["ramen"] and ramen["done"] is False
    assert set(ramen) == {
        "id",
        "name",
        "words",
        "sources",
        "kinds",
        "done",
        "count",
        "created_at",
        "updated_at",
    }

    def listed(**params: Any) -> list[str]:
        resp = client.get("/v1/items", params=params, headers=auth)
        assert resp.status_code == 200, resp.text
        assert "X-Item-Count" not in resp.headers
        return [i["id"] for i in resp.json()]

    assert listed(list=ramen["id"]) == [video, reel]
    assert listed(list=ramen["id"], limit=1) == [video]
    assert listed(list=ramen["id"], before=video) == [reel]
    assert listed(list=ramen["id"], source="youtube") == [video]
    assert been not in listed(list=ramen["id"])

    newer = _item(db, user_id, "Ramen near work", 9, source="twitter")
    assert listed(list=ramen["id"])[0] == newer
    [mine] = client.get("/v1/lists", headers=auth).json()
    assert mine["count"] == 3

    changed = client.put(
        f"/v1/lists/{ramen['id']}",
        json={"name": "Places", **_filter(sources=["instagram"], kinds=["place"])},
        headers=auth,
    )
    assert changed.status_code == 200, changed.text
    assert changed.json()["count"] == 3 and changed.json()["name"] == "Places"
    assert changed.json()["updated_at"] >= ramen["updated_at"]
    assert listed(list=ramen["id"]) == [pasta, been, reel]

    assert client.delete(f"/v1/lists/{ramen['id']}", headers=auth).status_code == 204
    assert client.get("/v1/lists", headers=auth).json() == []
    assert client.get("/v1/items", params={"list": ramen["id"]}, headers=auth).status_code == 404


def test_lists_are_listed_oldest_first_with_their_counts(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    auth, user_id = account
    _item(db, user_id, "Ramen", 1, kind="place")
    _item(db, user_id, "Sourdough", 2, kind="howto")
    names = ["Places", "How-tos", "Everything", "Nothing"]
    filters = [
        _filter(kinds=["place"]),
        _filter(kinds=["howto"]),
        _filter(),
        _filter(words=["volcano"]),
    ]
    for name, values in zip(names, filters, strict=True):
        assert (
            client.post("/v1/lists", json={"name": name, **values}, headers=auth).status_code == 201
        )
    lists = client.get("/v1/lists", headers=auth).json()
    assert [(sl["name"], sl["count"]) for sl in lists] == [
        ("Places", 1),
        ("How-tos", 1),
        ("Everything", 2),
        ("Nothing", 0),
    ]


def test_a_list_counts_the_saves_its_page_filter_matches(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    auth, user_id = account
    done = datetime.now(UTC)
    saves: list[dict[str, Any]] = [
        {"title": "The Café guide", "tags": ["Éclair Shops", "100%"], "source": "instagram"},
        {"title": "Claude Code tips & tricks", "tags": ["System Design", "AI"], "kind": "howto"},
        {"title": "Code that Claude wrote", "tags": ["claude code"], "done_at": done},
        {"title": "It's a C/C++ primer", "tags": ["c/c++", "a_b"], "kind": "howto"},
        {"title": "Lookalikes", "tags": ["axb", "100x", "ai-agents", ""], "source": "instagram"},
        {"title": "No tags", "tags": None, "kind": "place", "done_at": done},
        {"title": "Empty tags", "tags": [], "kind": "place", "source": "instagram"},
        {"title": "Odd tags", "tags": [None, "back\\slash"]},
        {"title": "Spaced tags", "tags": ["two  spaces", "left", "right", "line\nbreak", "-"]},
        {"title": "Claude Code, still saving", "tags": ["AI"], "status": "pending"},
    ]
    for n, values in enumerate(saves):
        _item(db, user_id, n=n, **values)

    by_words = {
        ("the",): 0,
        ("the", "claude"): 2,
        ("claude code",): 2,
        ("code claude",): 0,
        ("System Design",): 1,
        ("DESIGN",): 1,
        ("sign",): 0,
        ("ai",): 2,
        ("agents", "primer"): 2,
        ("100%",): 1,
        ("%",): 0,
        ("_",): 0,
        ("a_b",): 1,
        ("/",): 0,
        ("c/c++",): 1,
        ("\\",): 0,
        ("back\\slash",): 1,
        ("it's",): 0,
        ("it's a primer",): 1,
        ("tips & tricks",): 1,
        ('"tips"',): 1,
        ("café",): 1,
        ("cafe",): 0,
        ("éclair",): 1,
        ("ÉCLAIR  shops",): 1,
        ("-",): 1,
        ("\x1f",): 3,
        ("two spaces",): 0,
        ("left right",): 0,
        ("line break",): 0,
        ("volcano",): 0,
    }
    cases = [(_filter(words=list(words)), n) for words, n in by_words.items()] + [
        (_filter(), 9),
        (_filter(sources=["instagram"]), 3),
        (_filter(sources=["instagram", "web"], kinds=["howto", "place"]), 4),
        (_filter(kinds=["place"]), 2),
        (_filter(done=True), 2),
        (_filter(done=False), 7),
        (_filter(words=["claude code"], done=True), 1),
        (_filter(words=["claude code", "ai"], done=False), 2),
        (_filter(words=["ai"], sources=["instagram"], kinds=["howto"]), 0),
    ]
    for values, n in cases:
        with db.connect() as conn:
            matched = conn.scalar(
                select(func.count()).where(Item.user_id == user_id, matching(**values))
            )
        assert (values, matched) == (values, n)
        made = client.post("/v1/lists", json={"name": "A list", **values}, headers=auth)
        assert (values, made.json()["count"]) == (values, n)
    lists = client.get("/v1/lists", headers=auth).json()
    assert [sl["count"] for sl in lists] == [n for _, n in cases]


def test_someone_elses_list_is_not_found(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    auth, user_id = account
    mine = _item(db, user_id, "Ramen", 1)
    stranger = signup(client)
    try:
        stranger_id = uuid.UUID(client.get("/v1/auth/me", headers=stranger).json()["id"])
        _item(db, stranger_id, "Their ramen", 2)
        theirs = client.post(
            "/v1/lists", json={"name": "Ramen", "words": ["ramen"]}, headers=stranger
        ).json()
        assert theirs["count"] == 1
        lid = theirs["id"]
        assert client.get("/v1/lists", headers=auth).json() == []
        body = {"name": "Mine now", "words": []}
        assert client.put(f"/v1/lists/{lid}", json=body, headers=auth).status_code == 404
        assert client.delete(f"/v1/lists/{lid}", headers=auth).status_code == 404
        resp = client.get("/v1/items", params={"list": lid}, headers=auth)
        assert resp.status_code == 404 and resp.json()["detail"] == "List not found"
        preview = client.post("/v1/lists/preview", json=_filter(words=["ramen"]), headers=auth)
        assert [i["id"] for i in preview.json()["items"]] == [mine]
        assert client.get("/v1/lists", headers=stranger).json()[0]["count"] == 1
    finally:
        client.delete("/v1/auth/me", headers=stranger)
    assert client.get("/v1/lists").status_code == 401
