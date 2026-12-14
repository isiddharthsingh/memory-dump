import random
import uuid
from collections.abc import Iterator
from datetime import UTC, datetime, timedelta
from typing import Any

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, delete, insert, select

from app.config import get_settings
from app.db.models import Item, ItemLine, LineDay
from app.lines import choose
from app.main import app
from app.workers import line as line_worker
from app.workers.line import pick_all, pick_line, read_line, worth_a_line
from app.workers.reconcile import requeue_stuck
from tests.conftest import Jobs, signup

KRISHNA = (
    'Title: Saikiran Sigdel on Instagram: "Krishna Says:\nYou don’t need to know how '
    "it’s going to happen. You just need to believe that it will. The universe loves "
    'a stubborn heart that refuses to give up hope."\n\nDescription: 33K likes - '
    "saikiransigdel on November 29, 2026"
)
FIGHT = "हर युग में लड़ना पड़ता है,"
CARVE = "ख़ुद को ख़ुद गढ़ना पड़ता है"
KAVITA = (
    "Author: Ankit Tripathi (@ankit_tripathi._)\n\nDescription:\nरचनाकार - अर्जुन सिसोदिया\n\n"
    f"On screen:\nArjun Sisodia\n{FIGHT[:-1]} / in every era one has to fight\n"
    f"{CARVE} / one has to carve oneself"
)


def _answer(**fields: Any) -> dict[str, Any]:
    return {"parts": [], "meaning": "", "said_by": "", "posted_by": "", "language": "en"} | fields


def test_a_line_is_kept_only_when_its_words_are_in_the_save() -> None:
    said = "You don't need to know how it's going to happen. You just need to believe that it will."
    line = read_line(
        _answer(parts=[said], said_by="Krishna", posted_by="@saikiransigdel", meaning="x"),
        KRISHNA,
    )
    assert line is not None
    assert line.text == said
    assert (line.said_by, line.posted_by, line.meaning) == ("Krishna", "saikiransigdel", None)

    assert read_line(_answer(parts=["Believe and it will happen."]), KRISHNA) is None
    joined = "You don't need to know. You just need to believe."
    assert read_line(_answer(parts=[joined]), KRISHNA) is None
    assert read_line(_answer(parts=[]), KRISHNA) is None
    assert read_line(_answer(parts=[said]), None) is None
    named = read_line(_answer(parts=[said], said_by="Seneca", posted_by="quotes"), KRISHNA)
    assert named is not None and (named.said_by, named.posted_by) == (None, None)
    inside = read_line(_answer(parts=[said], said_by="Krish", posted_by="kiransigdel"), KRISHNA)
    assert inside is not None and (inside.said_by, inside.posted_by) == (None, None)
    assert read_line(_answer(parts=["ou don't need to know"]), KRISHNA) is None
    cut = ["You don't need to know", "that it will."]
    assert read_line(_answer(parts=cut), KRISHNA) is None
    split = ["You don't need to know how it's going to happen.", "You just need to believe"]
    assert read_line(_answer(parts=split), KRISHNA) is not None
    assert read_line(_answer(parts=["a"] * 5), "a a a a a") is None
    assert read_line(_answer(parts=["word " * 50]), "word " * 60) is None


def test_a_verse_keeps_its_lines_in_their_order_and_script() -> None:
    meaning = "In every age you have to fight; you have to shape yourself on your own."
    line = read_line(
        _answer(
            parts=[FIGHT, CARVE],
            meaning=meaning,
            said_by="अर्जुन सिसोदिया",
            posted_by="ankit_tripathi._",
            language="hi",
        ),
        KAVITA,
    )
    assert line is not None
    assert line.text == f"{FIGHT}\n{CARVE}"
    assert line.meaning == meaning
    assert line.posted_by == "ankit_tripathi._"
    assert line.language == "hi"
    assert read_line(_answer(parts=[CARVE, FIGHT], language="hi"), KAVITA) is None


def test_only_saves_about_motivation_faith_poetry_or_wisdom_are_read_for_a_line() -> None:
    assert worth_a_line("other", ["Motivation"], None)
    assert worth_a_line("media", None, ["hindi-kavita"])
    assert worth_a_line(None, ["personal development"], ["mindset"])
    assert not worth_a_line("other", ["developer-tools"], ["claude-code"])
    assert not worth_a_line("place", ["spirituality"], ["ganga-aarti"])
    assert not worth_a_line("other", None, None)
    assert worth_a_line("other", ["bhagavad-gita"], None)
    assert not worth_a_line("other", ["digital-marketing"], ["digital"])


def test_each_line_shows_once_a_round_in_a_new_order_and_never_two_days_running() -> None:
    rng = random.Random(7)
    ids = [uuid.uuid4() for _ in range(5)]
    times = dict.fromkeys(ids, 0)
    order: list[uuid.UUID] = []
    for _ in range(20):
        picked = choose(list(times.items()), set(order[-1:]), rng)
        assert picked is not None
        times[picked] += 1
        order.append(picked)
    rounds = [order[i : i + 5] for i in range(0, 20, 5)]
    assert all(sorted(r) == sorted(ids) for r in rounds)
    assert all(a != b for a, b in zip(order, order[1:], strict=False))
    assert len({tuple(r) for r in rounds}) > 1

    assert choose([(ids[0], 1), (ids[1], 1)], {ids[0]}, rng) == ids[1]
    assert choose([(ids[0], 1)], {ids[0]}, rng) == ids[0]
    assert choose([(ids[0], 3), (ids[1], 0)], set(), rng) == ids[1]
    assert choose([], set()) is None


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


def _item(db: Any, user_id: uuid.UUID, **values: Any) -> uuid.UUID:
    item_id = uuid.uuid4()
    fields = {
        "source": "instagram",
        "status": "ready",
        "title": "A reel",
        "topics": ["motivation"],
        "kind": "other",
        "raw_text": KRISHNA,
        "created_at": datetime.now(UTC) - timedelta(days=3),
    }
    with db.begin() as conn:
        conn.execute(
            insert(Item.__table__).values(
                id=item_id,
                user_id=user_id,
                url=f"https://www.instagram.com/p/{item_id}/",
                **(fields | values),
            )
        )
    return item_id


def _line(
    db: Any, user_id: uuid.UUID, text: str | None = "Keep going.", **values: Any
) -> uuid.UUID:
    item_id = _item(db, user_id)
    with db.begin() as conn:
        conn.execute(
            insert(ItemLine.__table__).values(
                item_id=item_id, user_id=user_id, generation=0, text=text, **values
            )
        )
    return item_id


def _row(db: Any, item_id: uuid.UUID) -> Any:
    with db.connect() as conn:
        return conn.execute(select(ItemLine).where(ItemLine.item_id == item_id)).one_or_none()


def test_todays_line_stays_the_same_all_day_and_changes_the_next(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    headers, user_id = account
    today = datetime.now(UTC).date()
    assert client.get(f"/v1/lines/today?day={today}", headers=headers).status_code == 404

    ids = {_line(db, user_id, f"Line {n}.") for n in range(3)}
    _line(db, user_id, None)
    _line(db, user_id, "Hidden.", hidden_at=datetime.now(UTC))
    failed = _item(db, user_id, status="failed")
    with db.begin() as conn:
        conn.execute(
            insert(ItemLine.__table__).values(
                item_id=failed, user_id=user_id, generation=0, text="Failed."
            )
        )

    first = client.get(f"/v1/lines/today?day={today}", headers=headers)
    assert first.status_code == 200, first.text
    body = first.json()
    assert uuid.UUID(body["item_id"]) in ids
    assert body["text"].startswith("Line ")
    assert body["day"] == str(today)
    assert body["item"]["id"] == body["item_id"]
    again = client.get(f"/v1/lines/today?day={today}", headers=headers)
    assert again.json()["item_id"] == body["item_id"]
    cached = client.get(
        f"/v1/lines/today?day={today}", headers={**headers, "If-None-Match": first.headers["etag"]}
    )
    assert cached.status_code == 304

    tomorrow = client.get(f"/v1/lines/today?day={today + timedelta(days=1)}", headers=headers)
    assert tomorrow.json()["item_id"] != body["item_id"]
    for _ in range(3):
        back = client.get(f"/v1/lines/today?day={today}", headers=headers)
        assert back.json()["item_id"] == body["item_id"]
    with db.connect() as conn:
        days = conn.execute(select(LineDay.day).where(LineDay.user_id == user_id)).scalars()
        assert sorted(days) == [today, today + timedelta(days=1)]
        shown = conn.execute(
            select(ItemLine.times_shown).where(
                ItemLine.user_id == user_id, ItemLine.text.like("Line%")
            )
        ).scalars()
        assert sorted(shown) == [0, 1, 1]
    far = client.get(f"/v1/lines/today?day={today + timedelta(days=9)}", headers=headers)
    assert far.status_code == 422

    stranger = signup(client)
    try:
        assert client.get(f"/v1/lines/today?day={today}", headers=stranger).status_code == 404
        hide = client.post(f"/v1/lines/{body['item_id']}/hide", headers=stranger)
        assert hide.status_code == 404
    finally:
        client.delete("/v1/auth/me", headers=stranger)


def test_a_hidden_or_deleted_line_gives_way_to_another_the_same_day(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    headers, user_id = account
    today = datetime.now(UTC).date()
    ids = {_line(db, user_id, f"Line {n}.") for n in range(3)}

    first = uuid.UUID(client.get(f"/v1/lines/today?day={today}", headers=headers).json()["item_id"])
    assert client.post(f"/v1/lines/{first}/hide", headers=headers).status_code == 204
    assert _row(db, first).hidden_at is not None
    second = uuid.UUID(
        client.get(f"/v1/lines/today?day={today}", headers=headers).json()["item_id"]
    )
    assert second in ids - {first}

    with db.begin() as conn:
        conn.execute(delete(Item.__table__).where(Item.id == second))
    assert _row(db, second) is None
    third = client.get(f"/v1/lines/today?day={today}", headers=headers).json()["item_id"]
    assert uuid.UUID(third) == (ids - {first, second}).pop()

    with db.begin() as conn:
        conn.execute(Item.__table__.update().where(Item.id == third).values(ingest_generation=1))
    assert client.get(f"/v1/lines/today?day={today}", headers=headers).status_code == 404


def test_a_save_gets_its_line_once_and_a_repeat_or_a_tech_save_gets_none(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    run = client.portal.call
    said = "You don't need to know how it's going to happen."
    asked: list[dict[str, Any]] = []

    async def claude_json(**params: Any) -> dict[str, Any]:
        asked.append(params)
        return _answer(parts=[said], said_by="Krishna", posted_by="saikiransigdel")

    monkeypatch.setattr(line_worker, "claude_json", claude_json)

    first = _item(db, user_id)
    assert run(pick_line, first) == "line"
    assert asked[0]["job"] == "analysis"
    assert "Krishna Says" in asked[0]["messages"][0]["content"]
    row = _row(db, first)
    assert (row.text, row.said_by, row.posted_by, row.generation) == (
        said,
        "Krishna",
        "saikiransigdel",
        0,
    )

    with db.begin() as conn:
        conn.execute(
            ItemLine.__table__.update()
            .where(ItemLine.item_id == first)
            .values(times_shown=4, hidden_at=datetime.now(UTC))
        )
    assert run(pick_line, first) == "line"
    kept = _row(db, first)
    assert (kept.times_shown, kept.hidden_at is not None) == (4, True)

    repost = _item(db, user_id)
    assert run(pick_line, repost) == "none"
    assert _row(db, repost).text is None

    tech = _item(db, user_id, topics=["developer-tools"], tags=["claude-code"])
    assert run(pick_line, tech) == "not a line"
    assert _row(db, tech) is None
    assert len(asked) == 3

    with db.begin() as conn:
        conn.execute(
            Item.__table__.update()
            .where(Item.id == first)
            .values(ingest_generation=1, topics=["developer-tools"])
        )
    assert run(pick_line, first) == "not a line"
    cleared = _row(db, first)
    assert (cleared.text, cleared.said_by, cleared.generation) == (None, None, 1)

    assert run(pick_line, first, 5) == "superseded"
    gone = _item(db, user_id, status="failed")
    assert run(pick_line, gone) == "gone"

    unconsented = signup(client, consent=False)
    try:
        other = uuid.UUID(client.get("/v1/auth/me", headers=unconsented).json()["id"])
        assert run(pick_line, _item(db, other)) == "no consent"
    finally:
        client.delete("/v1/auth/me", headers=unconsented)
    assert len(asked) == 3


def test_a_new_line_joins_the_current_round_and_a_lost_or_stale_read_is_picked_up_again(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
    jobs: Jobs,
) -> None:
    _, user_id = account
    run = client.portal.call
    said = "You don't need to know how it's going to happen."

    async def claude_json(**params: Any) -> dict[str, Any]:
        return _answer(parts=[said])

    monkeypatch.setattr(line_worker, "claude_json", claude_json)
    _line(db, user_id, "Older.", times_shown=3)
    _line(db, user_id, "Also older.", times_shown=2)
    _line(db, user_id, "Hidden.", times_shown=0, hidden_at=datetime.now(UTC))
    fresh = _item(db, user_id)
    assert run(pick_line, fresh) == "line"
    assert _row(db, fresh).times_shown == 2

    stale = _item(db, user_id, ingest_generation=1)
    with db.begin() as conn:
        conn.execute(
            insert(ItemLine.__table__).values(
                item_id=stale, user_id=user_id, generation=0, text="Old words."
            )
        )
    now = datetime.now(UTC)
    unread = _item(db, user_id, updated_at=now - timedelta(minutes=20))
    tech = _item(db, user_id, topics=["developer-tools"], updated_at=now - timedelta(hours=1))
    old = _item(db, user_id, updated_at=now - timedelta(days=3))
    new = _item(db, user_id, updated_at=now)

    run(requeue_stuck, {})
    ours = {str(i) for i in (fresh, stale, unread, tech, old, new)}
    reread = [job for job in jobs if job[0] == "line_item" and job[1] in ours]
    assert reread == [("line_item", str(unread), 0, {"_job_id": f"line:{unread}:0"})]

    assert run(pick_all, user_id) == 0
    assert _row(db, stale).text is None
    assert _row(db, stale).generation == 1
    assert _row(db, unread).generation == 0
