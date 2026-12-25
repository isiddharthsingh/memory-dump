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
from app.ai.ask_tools import Toolbox
from app.ai.breaker import Breaker
from app.config import get_settings
from app.db.models import EMBED_DIM, Item, ItemChunk
from app.db.session import get_engine, get_sessionmaker
from app.errors import ProviderUnavailable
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
    monkeypatch.setattr(clients, "_waited", {})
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
    # The reranker wasn't waited for after the embedding.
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


@pytest.mark.parametrize("own", [False, True])
def test_a_voyage_that_stays_silent_is_skipped_then_tried_again(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
    breaker: Breaker,
    monkeypatch: pytest.MonkeyPatch,
    own: bool,
) -> None:
    auth, user_id = account
    if own:
        _use_own_key(client, auth, voyage, monkeypatch)

    voyage.act = silence
    for _ in range(Breaker.THRESHOLD):
        assert _search(client, auth) == [str(ramen)]
    assert voyage.calls == ["embed"] * Breaker.THRESHOLD
    assert _search(client, auth) == [str(ramen)]
    assert len(voyage.calls) == Breaker.THRESHOLD

    opened = (
        [clients._waited["embed", user_id]] if own else [clients._waited["embed", None], breaker]
    )
    assert all(b.open_until for b in opened) and (breaker.failures == 0) == own
    for b in opened:
        b.open_until = time.monotonic()
    voyage.act = answer
    assert _search(client, auth) == [str(ramen)]
    assert voyage.calls[Breaker.THRESHOLD :] == ["embed", "rerank"]
    assert [b.failures for b in opened] == [0] * len(opened)


@pytest.mark.parametrize("own", [False, True])
def test_a_reranker_that_stays_silent_is_skipped_while_embedding_goes_on(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
    monkeypatch: pytest.MonkeyPatch,
    own: bool,
) -> None:
    async def only_embed() -> None:
        if voyage.calls[-1] == "rerank":
            await silence()

    auth, _ = account
    if own:
        _use_own_key(client, auth, voyage, monkeypatch)
    voyage.act = only_embed
    for _ in range(Breaker.THRESHOLD):
        assert _search(client, auth) == [str(ramen)]
    assert voyage.calls == ["embed", "rerank"] * Breaker.THRESHOLD
    voyage.calls.clear()
    assert _search(client, auth) == [str(ramen)]
    assert voyage.calls == ["embed"]


async def test_only_what_someone_waits_for_is_cut_short(voyage: Voyage) -> None:
    async def slow() -> None:
        await asyncio.sleep(LIMIT_S * 2)

    structlog.contextvars.clear_contextvars()
    voyage.act = slow
    assert await clients.voyage_embed(["text"], input_type="document") == [VEC]
    with pytest.raises(voyage_error.Timeout):
        await clients.voyage_embed(["text"], input_type="query")
    with pytest.raises(voyage_error.Timeout):
        await clients.voyage_rerank("q", ["text"], 1)


async def test_a_search_waits_no_longer_for_a_slot_than_for_the_call(
    voyage: Voyage, monkeypatch: pytest.MonkeyPatch
) -> None:
    route = clients.Route(provider="voyage", own=True, key="k", user_id=uuid.uuid4())

    async def own() -> clients.Route:
        return route

    monkeypatch.setattr(clients.routing, "voyage", own)
    monkeypatch.setattr(clients.voyageai, "AsyncClient", lambda **_: voyage)
    monkeypatch.setattr(clients, "OWN_CONCURRENCY", 1)
    structlog.contextvars.clear_contextvars()
    async with clients._slot(f"own:{route.user_id}", 1), asyncio.timeout(5):
        with pytest.raises(ProviderUnavailable):
            await clients.voyage_embed(["text"], input_type="query")
    assert voyage.calls == []


def test_a_search_that_found_nothing_by_keyword_says_voyage_is_out(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], voyage: Voyage
) -> None:
    for act in (silence, busy):
        voyage.act = act
        resp = client.post("/v1/search", json={"q": uuid.uuid4().hex}, headers=account[0])
        assert resp.status_code == 503, resp.text
        assert "Try again" in resp.json()["detail"]


def test_a_match_the_reranker_never_judged_is_a_failed_search_not_an_empty_one(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
) -> None:
    async def only_embed() -> None:
        if voyage.calls[-1] == "rerank":
            await silence()

    voyage.act = only_embed
    resp = client.post("/v1/search", json={"q": uuid.uuid4().hex}, headers=account[0])
    assert voyage.calls == ["embed", "rerank"]
    assert resp.status_code == 503, resp.text


def test_a_search_on_a_rejected_key_says_so_instead_of_finding_nothing(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    voyage: Voyage,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    async def rejected() -> None:
        raise voyage_error.AuthenticationError("Provided API key is invalid.", None, 401)

    _use_own_key(client, account[0], voyage, monkeypatch)
    voyage.act = rejected
    resp = client.post("/v1/search", json={"q": uuid.uuid4().hex}, headers=account[0])
    assert resp.status_code == 424, resp.text
    assert resp.json()["detail"] == "Voyage didn't accept your API key. Check it in Settings."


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


def test_ask_still_answers_from_what_the_keywords_found(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    ramen: uuid.UUID,
    voyage: Voyage,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = Claude(source="youtube")
    monkeypatch.setattr(ask_module, "claude_json", fake.claude_json)
    monkeypatch.setattr(ask_module, "claude_stream", fake.claude_stream)
    voyage.act = silence
    resp = client.post("/v1/ask", json={"question": "Ramen?"}, headers=account[0])
    assert resp.status_code == 200 and resp.json()["answer"] == "Ichiran."
    # Not waited for again to search without the source.
    assert voyage.calls == ["embed"]
    assert f"[item:{ramen}]" in fake.context


def test_a_lookup_that_couldnt_search_is_an_error_not_an_empty_result(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], voyage: Voyage
) -> None:
    async def look_up() -> str:
        async with get_sessionmaker()() as session:
            args = {"query": uuid.uuid4().hex}
            return await Toolbox(session, account[1], None, UTC).run("search", args)

    assert client.portal.call(look_up) == "Nothing saved matches that."
    voyage.act = busy
    with pytest.raises(LookupError, match="isn't working right now"):
        client.portal.call(look_up)
