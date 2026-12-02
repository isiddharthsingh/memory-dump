"""This Week: the weekly page about the week's saves, written by Claude from
them, with the saves that repeat older ones found from their embeddings."""

import math
import re
import uuid
from collections.abc import Iterator
from datetime import UTC, datetime, timedelta
from typing import Any

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import Text, create_engine, func, insert, select

from app.briefs import without
from app.config import get_settings
from app.db.models import EMBED_DIM, Brief, Item, ItemChunk
from app.main import app
from app.workers import brief as brief_worker
from app.workers.brief import brief_user
from app.workers.digest import weekly_digest
from app.workers.synthesize import forget_item
from tests.conftest import Jobs, signup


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


def _item(db: Any, user_id: uuid.UUID, title: str, days_ago: float, **values: Any) -> uuid.UUID:
    item_id = uuid.uuid4()
    with db.begin() as conn:
        conn.execute(
            insert(Item.__table__).values(
                id=item_id,
                user_id=user_id,
                url=f"https://example.com/{item_id}",
                title=title,
                summary=f"About {title}.",
                created_at=datetime.now(UTC) - timedelta(days=days_ago),
                **{"source": "web", "status": "ready", **values},
            )
        )
    return item_id


def _vec(*weights: tuple[int, float]) -> list[float]:
    vec = [0.0] * EMBED_DIM
    for i, w in weights:
        vec[i] = w
    return vec


def _at(distance: float, a: int, b: int) -> list[float]:
    """A unit vector at `distance` (cosine) from axis `a`, leaning toward `b`."""
    cos = 1 - distance
    return _vec((a, cos), (b, math.sqrt(1 - cos * cos)))


def _chunk(
    db: Any, user_id: uuid.UUID, item_id: uuid.UUID, embedding: list[float], ord: int = 0
) -> None:
    with db.begin() as conn:
        conn.execute(
            insert(ItemChunk.__table__).values(
                id=uuid.uuid4(),
                item_id=item_id,
                user_id=user_id,
                ord=ord,
                text="chunk",
                embedding=embedding,
            )
        )


def _briefs(db: Any, user_id: uuid.UUID) -> list[Any]:
    with db.connect() as conn:
        return list(conn.execute(select(Brief.__table__).where(Brief.user_id == user_id)))


def _numbers(prompt: str) -> dict[str, int]:
    """Each save's number in the prompt, by title."""
    return {title: int(n) for n, title in re.findall(r"^\[(\d+)\] (.+)$", prompt, re.M)}


def test_a_brief_groups_the_weeks_saves_finds_repeats_and_picks_what_to_try(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    auth, user_id = account
    run = client.portal.call  # type: ignore[union-attr]
    assert client.get("/v1/briefs/latest", headers=auth).status_code == 404

    ramen_before = _item(db, user_id, "Ichiran guide", 30, kind="place")
    hooks_before = _item(db, user_id, "Hooks explained", 20, kind="media")
    again = _item(db, user_id, "Ichiran, again", 1, kind="place")
    hooks = _item(db, user_id, "Claude Code hooks", 2, kind="howto")
    skills = _item(db, user_id, "Claude Code skills", 3, kind="howto", done_at=datetime.now(UTC))
    pasta = _item(db, user_id, "Pasta al limone", 4, kind="recipe")
    _item(db, user_id, "Still saving", 1, status="pending")
    # The same thing as an older save: a repeat.
    _chunk(db, user_id, ramen_before, _vec((0, 1.0)))
    _chunk(db, user_id, again, _at(0.05, 0, 1))
    # Close to an older save, but only related.
    _chunk(db, user_id, hooks_before, _vec((2, 1.0)))
    _chunk(db, user_id, hooks, _at(0.3, 2, 3))
    # Two of this week's saves alike don't make either a repeat.
    _chunk(db, user_id, hooks, _vec((5, 1.0)), ord=1)
    _chunk(db, user_id, pasta, _vec((5, 1.0)))
    stranger = signup(client)
    try:
        # Someone else saved the very same pasta earlier: not a repeat of the user's.
        stranger_id = uuid.UUID(client.get("/v1/auth/me", headers=stranger).json()["id"])
        theirs = _item(db, stranger_id, "Their pasta", 30)
        _chunk(db, stranger_id, theirs, _vec((5, 1.0)))

        asked: list[dict[str, Any]] = []

        async def claude_json(**params: Any) -> dict[str, Any]:
            asked.append(params)
            n = _numbers(params["messages"][0]["content"])
            themes = [
                {
                    "name": "Claude Code",
                    "count": 2,
                    "text": f"Hooks [item:{n['Claude Code hooks']}] and skills "
                    f"[item:{n['Claude Code skills']}]. Also [item:99].",
                    "items": [n["Claude Code hooks"], n["Claude Code skills"], 99],
                },
                # Nothing it names is one of the week's saves.
                {"name": "Made up", "count": 1, "text": "Only [item:99].", "items": [99]},
                {
                    "name": "Ramen",
                    "count": 1,
                    "text": f"Back to Ichiran [item:{n['Ichiran, again']}].",
                    "items": [],
                },
            ]
            themes += [
                {
                    "name": f"Extra {i}",
                    "count": 1,
                    "text": f"More [item:{n['Pasta al limone']}].",
                    "items": [n["Pasta al limone"]],
                }
                for i in range(4)
            ]
            tried = [n["Claude Code skills"], n["Claude Code hooks"], 99, n["Pasta al limone"]]
            return {"themes": themes, "try": [*tried, n["Ichiran, again"]]}

        monkeypatch.setattr(brief_worker, "claude_json", claude_json)
        assert run(brief_user, {}, str(user_id)) == "written"
    finally:
        client.delete("/v1/auth/me", headers=stranger)

    [params] = asked
    assert params["job"] == "synthesis" and params["effort"] == "medium"
    schema = params["schema"]
    assert schema["additionalProperties"] is False and set(schema["required"]) == {"themes", "try"}
    theme = schema["properties"]["themes"]["items"]
    assert theme["additionalProperties"] is False
    assert set(theme["required"]) == {"name", "count", "text", "items"}
    prompt = params["messages"][0]["content"]
    # The week's ready saves only.
    assert set(_numbers(prompt)) == {
        "Ichiran, again",
        "Claude Code hooks",
        "Claude Code skills",
        "Pasta al limone",
    }
    assert "Ichiran guide" not in prompt and "Still saving" not in prompt

    [row] = _briefs(db, user_id)
    assert row.saves == 4
    assert row.ends_at - row.starts_at >= timedelta(days=7)
    assert row.ends_at - row.starts_at < timedelta(days=7, hours=1)
    assert row.body["themes"][:2] == [
        {
            "name": "Claude Code",
            "count": 2,
            # "Also." cites no save, so it isn't kept.
            "text": f"Hooks [item:{hooks}] and skills [item:{skills}].",
            "items": [str(hooks), str(skills)],
        },
        # Its cited save counts as one of its items.
        {
            "name": "Ramen",
            "count": 1,
            "text": f"Back to Ichiran [item:{again}].",
            "items": [str(again)],
        },
    ]
    assert len(row.body["themes"]) == 4
    assert row.body["repeats"] == [str(again)]
    # Not done, from the week, three at most.
    assert row.body["try"] == [str(hooks), str(pasta), str(again)]

    resp = client.get("/v1/briefs/latest", headers=auth)
    assert resp.status_code == 200, resp.text
    brief = resp.json()
    assert brief["id"] == str(row.id) and brief["saves"] == 4
    assert brief["themes"] == row.body["themes"]
    assert brief["repeats"] == [str(again)]
    assert brief["try"] == row.body["try"]
    assert {i["id"] for i in brief["items"]} == {str(again), str(hooks), str(skills), str(pasta)}
    assert set(brief) == {
        "id",
        "starts_at",
        "ends_at",
        "saves",
        "themes",
        "repeats",
        "try",
        "items",
        "created_at",
    }
    etag = resp.headers["ETag"]
    assert (
        client.get("/v1/briefs/latest", headers={**auth, "If-None-Match": etag}).status_code == 304
    )

    # A second run in the same hour replaces the brief instead of adding one.
    hour = datetime.now(UTC).replace(minute=0, second=0, microsecond=0)
    assert run(brief_user, {}, str(user_id)) == "written"
    if datetime.now(UTC).replace(minute=0, second=0, microsecond=0) == hour:
        assert len(_briefs(db, user_id)) == 1


def test_a_brief_isnt_written_for_a_quiet_week_or_without_consent(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    run = client.portal.call  # type: ignore[union-attr]

    async def claude_json(**params: Any) -> dict[str, Any]:
        raise AssertionError("Claude isn't asked")

    monkeypatch.setattr(brief_worker, "claude_json", claude_json)
    _item(db, user_id, "One", 1)
    _item(db, user_id, "Two", 2)
    _item(db, user_id, "Older", 8)
    _item(db, user_id, "Failed", 1, status="failed")
    assert run(brief_user, {}, str(user_id)) == "too few"

    unconsented = signup(client, consent=False)
    try:
        other = uuid.UUID(client.get("/v1/auth/me", headers=unconsented).json()["id"])
        for i in range(3):
            _item(db, other, f"Save {i}", 1)
        assert run(brief_user, {}, str(other)) == "no consent"
        assert _briefs(db, other) == []
    finally:
        client.delete("/v1/auth/me", headers=unconsented)
    assert _briefs(db, user_id) == []


def test_deleting_an_item_takes_it_out_of_every_brief(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any, jobs: Jobs
) -> None:
    auth, user_id = account
    x = _item(db, user_id, "X", 1)
    y = _item(db, user_id, "Y", 2)
    now = datetime.now(UTC)
    body = {
        "themes": [
            {"name": "Only x", "count": 1, "text": f"Just x [item:{x}].", "items": [str(x)]},
            {
                "name": "Both",
                "count": 3,
                "text": (
                    f"X said hooks run tests [item:{x}] and y agreed [item:{y}]. "
                    f"Y showed caching [item:{y}]. X again. [item:{x}] Y once more!"
                ),
                "items": [str(x), str(y)],
            },
        ],
        "repeats": [str(x), str(y)],
        "try": [str(x)],
    }
    with db.begin() as conn:
        conn.execute(
            insert(Brief.__table__).values(
                id=uuid.uuid4(),
                user_id=user_id,
                starts_at=now - timedelta(days=7),
                ends_at=now,
                saves=2,
                body=body,
            )
        )

    assert client.delete(f"/v1/items/{x}", headers=auth).status_code == 204
    client.portal.call(forget_item, {}, str(user_id), str(x))  # type: ignore[union-attr]

    [row] = _briefs(db, user_id)
    assert row.body == {
        "themes": [
            {
                "name": "Both",
                "count": 2,
                # Every sentence citing x goes, what it said with it; a
                # marker after a sentence's end mark cites that sentence.
                "text": f"Y showed caching [item:{y}]. Y once more!",
                "items": [str(y)],
            }
        ],
        "repeats": [str(y)],
        "try": [],
    }
    with db.connect() as conn:
        text = conn.execute(
            select(func.count()).where(Brief.body.cast(Text).contains(str(x)))
        ).scalar_one()
    assert text == 0
    brief = client.get("/v1/briefs/latest", headers=auth).json()
    assert [i["id"] for i in brief["items"]] == [str(y)]


def test_a_cited_sentence_goes_whole_and_one_citing_nothing_isnt_written() -> None:
    x, y = str(uuid.uuid4()), str(uuid.uuid4())
    body = {
        "themes": [
            {
                "name": "Dev",
                "count": 2,
                "text": f"You saved Node.js deployment tips [item:{x}]. And v1.2 notes [item:{y}].",
                "items": [x, y],
            }
        ],
        "repeats": [],
        "try": [],
    }
    # A dot inside a word doesn't end the sentence, so nothing of x is left.
    assert without(body, {x})["themes"][0]["text"] == f"And v1.2 notes [item:{y}]."

    answer = {
        "themes": [
            {
                "name": "Dev",
                "count": 2,
                "items": [1, 2],
                "text": "You saved Node.js tips [item:1]. This one cites nothing. A wrong number [item:9].",
            }
        ],
        "try": [],
    }
    numbered = {1: uuid.UUID(x), 2: uuid.UUID(y)}
    written = brief_worker.read_answer(answer, numbered, [], 2)
    assert written["themes"][0]["text"] == f"You saved Node.js tips [item:{x}]."


def test_the_weekly_digest_also_queues_one_brief_per_user_per_week(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], jobs: Jobs
) -> None:
    _, user_id = account
    client.portal.call(weekly_digest, {})  # type: ignore[union-attr]
    year, week, _ = datetime.now(UTC).isocalendar()
    assert (
        "brief_user",
        str(user_id),
        {"_job_id": f"brief:{user_id}:{year}-W{week:02d}"},
    ) in jobs
