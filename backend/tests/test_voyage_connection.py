import asyncio
import json
import zlib
from collections.abc import AsyncIterator
from typing import Any

import aiohttp
import pytest
import structlog
from fastapi.testclient import TestClient
from voyageai import error as voyage_error

from app import kv
from app.ai import clients
from app.ai.breaker import Breaker
from app.ai.routing import Route
from app.ai.wire import ProviderError
from app.errors import is_transient
from app.main import app
from app.workers import reembed


class Voyage:
    """Answers each call with a number made from its key, and keeps the connection."""

    def __init__(self) -> None:
        self.connections = 0
        self.calls: list[dict[str, str]] = []
        self.open: set[asyncio.StreamWriter] = set()
        self.cuts_off: int | None = None
        self.cuts_short: int | None = None
        self.answers_from = 0
        self.answering = asyncio.Event()
        self.answering.set()

    async def serve(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self.connections += 1
        self.open.add(writer)
        try:
            while head := await reader.readuntil(b"\r\n\r\n"):
                request, *lines = head.decode().split("\r\n")
                headers = {k.lower(): v for k, v in (x.split(": ", 1) for x in lines if x)}
                await reader.readexactly(int(headers["content-length"]))
                self.calls.append(headers)
                if len(self.calls) == self.cuts_off:
                    return
                if len(self.calls) == self.answers_from:
                    self.answering.set()
                await self.answering.wait()
                answer = _answer(request, headers["authorization"])
                sent = answer[:-1] if len(self.calls) == self.cuts_short else answer
                writer.write(
                    b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                    b"Set-Cookie: seen=" + headers["authorization"][7:].encode() + b"; Path=/\r\n"
                    b"Content-Length: %d\r\n\r\n%b" % (len(answer), sent)
                )
                await writer.drain()
                if len(sent) < len(answer):
                    return
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            self.open.discard(writer)
            writer.close()


def _number(key: str) -> float:
    return float(zlib.crc32(key.encode()))


def _answer(request: str, authorization: str) -> bytes:
    if "rerank" in request:
        data: list[dict[str, Any]] = [{"index": 0, "relevance_score": 0.5}]
    else:
        embedding = [_number(authorization.removeprefix("Bearer "))]
        data = [{"object": "embedding", "index": 0, "embedding": embedding}]
    body = {"object": "list", "data": data, "model": "m", "usage": {"total_tokens": 1}}
    return json.dumps(body).encode()


@pytest.fixture(autouse=True)
def nothing_from_another_loop(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(kv, "_client", None)
    monkeypatch.setattr(clients, "_clients", {})


@pytest.fixture
async def voyage(monkeypatch: pytest.MonkeyPatch) -> AsyncIterator[Voyage]:
    structlog.contextvars.clear_contextvars()
    fake = Voyage()
    server = await asyncio.start_server(fake.serve, "127.0.0.1", 0, backlog=200)
    url = f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}/v1"
    monkeypatch.setattr("voyageai._base.get_default_base_url", lambda key: url)
    monkeypatch.setattr(clients.get_settings(), "voyage_api_key", "the-servers")
    yield fake
    await clients.close()
    await kv.close()
    for writer in list(fake.open):
        writer.close()
    server.close()


async def _embed(key: str) -> float:
    sdk = clients._voyage(Route(provider="voyage", own=True, key=key))
    result = await sdk.embed(["text"], model="m", input_type="query")
    return float(result.embeddings[0][0])


async def test_a_searchs_two_calls_share_a_connection(voyage: Voyage) -> None:
    await clients.voyage_embed(["maple"], input_type="query")
    await asyncio.create_task(clients.voyage_rerank("maple", ["maple syrup"], top_k=1))
    assert len(voyage.calls) == 2
    assert voyage.connections == 1


async def test_calls_on_one_connection_carry_only_their_own_key(voyage: Voyage) -> None:
    await clients.voyage_embed(["maple"], input_type="query")
    keys = ["one-users", "another-users", "one-users"]
    assert [await _embed(key) for key in keys] == [_number(key) for key in keys]
    assert voyage.connections == 1
    assert [c["authorization"] for c in voyage.calls] == [
        f"Bearer {key}" for key in ["the-servers", *keys]
    ]
    assert not any("cookie" in call for call in voyage.calls)


async def test_an_abandoned_calls_answer_never_reaches_the_next_one(voyage: Voyage) -> None:
    await _embed("one-users")
    voyage.answering.clear()
    with pytest.raises(TimeoutError):
        async with asyncio.timeout(0.1):
            await _embed("one-users")
    voyage.answering.set()
    assert await _embed("another-users") == _number("another-users")
    assert voyage.connections == 2


async def test_a_connection_voyage_closed_while_idle_is_replaced(voyage: Voyage) -> None:
    await _embed("one-users")
    for writer in list(voyage.open):
        writer.close()
    await asyncio.sleep(0.05)
    assert await _embed("one-users") == _number("one-users")
    assert (len(voyage.calls), voyage.connections) == (2, 2)


async def test_a_call_cut_off_before_its_answer_is_not_sent_again(voyage: Voyage) -> None:
    await _embed("one-users")
    voyage.cuts_off = 2
    with pytest.raises(voyage_error.APIConnectionError):
        await _embed("one-users")
    assert len(voyage.calls) == 2
    assert await _embed("one-users") == _number("one-users")


async def test_an_answer_cut_short_can_be_asked_for_again(
    voyage: Voyage, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setitem(clients._breakers, "voyage", Breaker("voyage"))
    voyage.cuts_short = 1
    with pytest.raises(aiohttp.ClientError) as cut:
        await clients.voyage_embed(["maple"], input_type="query")
    assert is_transient(cut.value)
    voyage.cuts_short = 2
    with pytest.raises(ProviderError) as unchecked:
        await clients.check_key("voyage", "one-users")
    assert is_transient(unchecked.value)


async def test_an_idle_connection_is_let_go(
    voyage: Voyage, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(clients, "VOYAGE_IDLE_S", 0.05)
    await _embed("one-users")
    await asyncio.sleep(0.2)
    assert not voyage.open
    await _embed("one-users")
    assert voyage.connections == 2


async def test_no_call_waits_for_another_ones_connection(voyage: Voyage) -> None:
    voyage.answering.clear()
    voyage.answers_from = 120
    keys = [f"user-{n}" for n in range(120)]
    async with asyncio.timeout(10):
        answers = await asyncio.gather(*map(_embed, keys))
    assert answers == [_number(key) for key in keys]


async def _open_session() -> Any:
    clients._voyage(Route(provider="voyage", own=True, key="one-users"))
    return clients._clients["voyage-http"][1]


def test_the_api_closes_the_session_when_it_stops() -> None:
    with TestClient(app) as client:
        assert client.portal is not None
        session = client.portal.call(_open_session)
        assert not session.closed
    assert session.closed


async def test_reembedding_closes_the_session_when_it_is_done(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    opened: list[Any] = []

    async def run(user_id: object) -> reembed.Counts:
        opened.append(await _open_session())
        return reembed.Counts()

    monkeypatch.setattr(reembed, "reembed", run)
    await reembed._main(None)
    assert opened[0].closed
