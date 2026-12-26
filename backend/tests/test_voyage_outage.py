import asyncio
import socket
import time
import uuid
from collections.abc import AsyncIterator, Awaitable, Callable, Iterator
from contextlib import asynccontextmanager
from datetime import UTC
from types import SimpleNamespace
from typing import Any

import pytest
import structlog
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, insert
from voyageai import error as voyage_error

from app.ai import ask as ask_module
from app.ai import clients
from app.ai.ask_tools import Toolbox, lookups
from app.ai.breaker import Breaker
from app.config import get_settings
from app.db.models import EMBED_DIM, Item, ItemChunk
from app.db.session import get_engine, get_sessionmaker
from app.main import app
from tests.conftest import signup

VEC = [0.1] * EMBED_DIM
LIMIT_S = 0.2


async def silence() -> None:
    await asyncio.sleep(60)


async def busy() -> None:
    raise voyage_error.RateLimitError("slow down", None, 429)


async def answer() -> None:
    pass


class Voyage:
    def __init__(self) -> None:
        self.act: Callable[[], Awaitable[None]] = answer
        self.calls: list[str] = []

    async def embed(self, texts: list[str], **_: Any) -> SimpleNamespace:
        self.calls.append("embed")
        await self.act()
        return SimpleNamespace(embeddings=[VEC for _ in texts], total_tokens=1)

    async def rerank(self, documents: list[str], top_k: int, **_: Any) -> SimpleNamespace:
        self.calls.append("rerank")
        await self.act()
        ranked = [SimpleNamespace(index=i, relevance_score=0.9) for i in range(len(documents))]
        return SimpleNamespace(results=ranked[:top_k], total_tokens=1)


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
def breaker(monkeypatch: pytest.MonkeyPatch) -> Breaker:
    fresh = Breaker("voyage")
    monkeypatch.setitem(clients._breakers, "voyage", fresh)
    monkeypatch.setattr(get_settings(), "voyage_query_timeout_s", LIMIT_S)
    return fresh


@pytest.fixture
def voyage(monkeypatch: pytest.MonkeyPatch, breaker: Breaker) -> Voyage:
    fake = Voyage()
    monkeypatch.setattr(clients, "voyage_client", lambda: fake)
    return fake


@pytest.fixture
def ramen(account: tuple[dict[str, str], uuid.UUID]) -> uuid.UUID:
    item_id = uuid.uuid4()
    engine = create_engine(get_settings().sync_database_url)
    with engine.begin() as conn:
        conn.execute(
            insert(Item.__table__).values(
                id=item_id,
                user_id=account[1],
                url=f"https://example.com/{item_id}",
                title="Ichiran",
                source="web",
                status="ready",
            )
        )
        conn.execute(
            insert(ItemChunk.__table__).values(
                item_id=item_id, user_id=account[1], ord=0, text="ramen booths", embedding=VEC
            )
        )
    engine.dispose()
    return item_id


def _use_own_key(
    client: TestClient, auth: dict[str, str], voyage: Voyage, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(clients.voyageai, "AsyncClient", lambda **_: voyage)
    monkeypatch.setattr(get_settings(), "keys_secret", "test-secret-" + "x" * 32)
    key = {"key": "pa-test-0123456789abcdVOYG"}
    assert client.put("/v1/ai/keys/voyage", json=key, headers=auth).status_code == 200
    voyage.calls.clear()


def _search(client: TestClient, auth: dict[str, str]) -> list[str]:
    # Each query is new, so none of them is answered from the cached embeddings.
    resp = client.post("/v1/search", json={"q": f"ramen -{uuid.uuid4().hex}"}, headers=auth)
    assert resp.status_code == 200, resp.text
    return [hit["id"] for hit in resp.json()["hits"]]


def test_a_search_answers_by_keyword_when_voyage_never_does(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    breaker: Breaker,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    with socket.create_server(("127.0.0.1", 0)) as never_answers:
        url = f"http://127.0.0.1:{never_answers.getsockname()[1]}"
        sdk = clients.voyageai.AsyncClient(api_key="k", max_retries=2, timeout=5, base_url=url)
        monkeypatch.setattr(clients, "voyage_client", lambda: sdk)
        started = time.monotonic()
        assert _search(client, account[0]) == [str(ramen)]
        assert time.monotonic() - started < 3
    assert breaker.failures == 1


def test_no_connection_is_held_while_voyage_is_asked(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    all_back: list[bool] = []

    async def wait_for_connections() -> None:
        for _ in range(100):
            if not get_engine().pool.checkedout():  # type: ignore[attr-defined]
                break
            await asyncio.sleep(0.01)
        all_back.append(not get_engine().pool.checkedout())  # type: ignore[attr-defined]

    monkeypatch.setattr(get_settings(), "voyage_query_timeout_s", 2)
    voyage.act = wait_for_connections
    assert _search(client, account[0]) == [str(ramen)]
    assert voyage.calls == ["embed", "rerank"]
    assert all_back == [True, True]


def test_a_voyage_that_stays_silent_is_skipped_then_tried_again(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
    breaker: Breaker,
) -> None:
    voyage.act = silence
    for _ in range(Breaker.THRESHOLD + 1):
        assert _search(client, account[0]) == [str(ramen)]
    # The reranker is never waited for after the embedding.
    assert voyage.calls == ["embed"] * Breaker.THRESHOLD

    breaker.open_until = time.monotonic()
    voyage.act = answer
    voyage.calls.clear()
    assert _search(client, account[0]) == [str(ramen)]
    assert voyage.calls == ["embed", "rerank"] and breaker.failures == 0


def test_a_slow_voyage_still_gives_the_full_search(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    async def slow() -> None:
        await asyncio.sleep(0.6)

    monkeypatch.setattr(get_settings(), "voyage_query_timeout_s", 1)
    voyage.act = slow
    resp = client.post("/v1/search", json={"q": uuid.uuid4().hex}, headers=account[0])
    # No word matches: only the two calls together find it.
    assert [hit["id"] for hit in resp.json()["hits"]] == [str(ramen)]


def test_a_silent_voyage_on_the_users_own_key_is_cut_short_too(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _use_own_key(client, account[0], voyage, monkeypatch)
    voyage.act = silence
    assert _search(client, account[0]) == [str(ramen)]
    assert voyage.calls == ["embed"]


async def test_only_what_someone_waits_for_is_cut_short(voyage: Voyage) -> None:
    async def slow() -> None:
        await asyncio.sleep(LIMIT_S * 2)

    structlog.contextvars.clear_contextvars()
    voyage.act = slow
    assert await clients.voyage_embed(["text"], input_type="document") == [VEC]
    with pytest.raises(TimeoutError):
        await clients.voyage_embed(["text"], input_type="query")
    with pytest.raises(TimeoutError):
        await clients.voyage_rerank("q", ["text"], 1)


def test_a_search_that_found_nothing_by_keyword_says_voyage_is_out(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], voyage: Voyage
) -> None:
    for act in (silence, busy):
        voyage.act = act
        resp = client.post("/v1/search", json={"q": uuid.uuid4().hex}, headers=account[0])
        assert resp.status_code == 503, resp.text
        assert "Try again" in resp.json()["detail"]


def test_a_query_embedded_before_says_voyage_is_out_too(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
    breaker: Breaker,
) -> None:
    asked = {"json": {"q": uuid.uuid4().hex}, "headers": account[0]}
    assert client.post("/v1/search", **asked).json()["hits"]
    breaker.open_until = time.monotonic() + 5
    resp = client.post("/v1/search", **asked)
    assert resp.status_code == 503, resp.text
    assert int(resp.headers["retry-after"]) <= 5


@pytest.mark.parametrize(("act", "status"), [(silence, 503), (busy, 200)])
def test_only_a_reranker_that_never_answers_makes_no_word_matched_an_error(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
    act: Callable[[], Awaitable[None]],
    status: int,
) -> None:
    async def only_embed() -> None:
        if voyage.calls[-1] == "rerank":
            await act()

    voyage.act = only_embed
    assert _search(client, account[0]) == [str(ramen)]
    resp = client.post("/v1/search", json={"q": uuid.uuid4().hex}, headers=account[0])
    assert resp.status_code == status, resp.text


class Claude:
    def __init__(self, source: str | None = None) -> None:
        self.source = source
        self.context = ""

    async def claude_json(self, **_: Any) -> dict[str, Any]:
        query = f"ramen -{uuid.uuid4().hex}"
        return {"query": query, "source": self.source, "since": None, "until": None}

    @asynccontextmanager
    async def claude_stream(self, **params: Any) -> AsyncIterator[Any]:
        self.context = params["messages"][-1]["content"]

        async def text() -> AsyncIterator[str]:
            yield "Ichiran."

        async def final() -> Any:
            return SimpleNamespace(
                content=[SimpleNamespace(type="text", text="Ichiran.")], stop_reason="end_turn"
            )

        yield SimpleNamespace(text_stream=text(), get_final_message=final)


@pytest.mark.parametrize("act", [silence, busy])
@pytest.mark.parametrize("source", [None, "youtube"])
def test_ask_never_says_nothing_is_saved_when_it_couldnt_search(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    voyage: Voyage,
    monkeypatch: pytest.MonkeyPatch,
    act: Callable[[], Awaitable[None]],
    source: str | None,
) -> None:
    fake = Claude(source)
    monkeypatch.setattr(ask_module, "claude_json", fake.claude_json)
    voyage.act = act
    asked = {"json": {"question": "Ramen?"}, "headers": account[0]}
    stream = client.post("/v1/ask/stream", **asked)
    assert stream.text.startswith("event: error\n") and "Try again in a minute" in stream.text
    assert client.post("/v1/ask", **asked).status_code == 503

    voyage.act = answer
    monkeypatch.setattr(clients, "_breakers", {"voyage": Breaker("voyage")})
    assert "I don't have anything saved about that." in client.post("/v1/ask/stream", **asked).text


@pytest.mark.parametrize(("act", "source"), [(silence, None), (busy, "youtube")])
def test_ask_still_answers_from_what_the_keywords_found(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
    monkeypatch: pytest.MonkeyPatch,
    act: Callable[[], Awaitable[None]],
    source: str | None,
) -> None:
    fake = Claude(source)
    monkeypatch.setattr(ask_module, "claude_json", fake.claude_json)
    monkeypatch.setattr(ask_module, "claude_stream", fake.claude_stream)
    voyage.act = act
    resp = client.post("/v1/ask", json={"question": "Ramen?"}, headers=account[0])
    assert resp.status_code == 200 and resp.json()["answer"] == "Ichiran."
    assert f"[item:{ramen}]" in fake.context


def test_ask_waits_once_for_a_voyage_that_never_answers(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(ask_module, "claude_json", Claude("youtube").claude_json)
    voyage.act = silence
    resp = client.post("/v1/ask", json={"question": "Ramen?"}, headers=account[0])
    assert resp.status_code == 503 and voyage.calls == ["embed"]


def test_a_lookup_that_couldnt_search_is_an_error_not_an_empty_result(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], voyage: Voyage
) -> None:
    async def look_up() -> Any:
        call = SimpleNamespace(id="1", name="search", input={"query": uuid.uuid4().hex})
        async with get_sessionmaker()() as session:
            found = lookups(Toolbox(session, account[1], None, UTC), [call])
            return [r async for r in found if isinstance(r, dict)][0]

    assert client.portal.call(look_up)["content"] == "Nothing saved matches that."
    voyage.act = busy
    result = client.portal.call(look_up)
    assert result["is_error"] and "there may be saves it didn't find" in result["content"]
