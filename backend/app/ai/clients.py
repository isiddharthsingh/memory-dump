from __future__ import annotations

import asyncio
import json
import logging
import random
import time
import uuid
from collections.abc import AsyncIterator, Callable, Iterator, Mapping
from contextlib import AbstractAsyncContextManager, asynccontextmanager, contextmanager
from typing import Any, Literal, cast

import anthropic
import structlog
import voyageai
from anthropic.lib.streaming import BetaAsyncMessageStream
from anthropic.types.beta import BetaMessage
from redis.exceptions import RedisError
from voyageai import error as voyage_error

from app import kv, usage
from app.ai import catalog, gemini, openai_chat, routing, wire
from app.ai.breaker import Breaker as _Breaker
from app.ai.routing import Route
from app.ai.wire import Message
from app.config import get_settings
from app.errors import ProviderUnavailable, Refused, is_transient, retry_after
from app.metrics import PROVIDER_CALLS

log = logging.getLogger(__name__)

EMBED_BATCH = 128

_clients: dict[str, tuple[asyncio.AbstractEventLoop, Any]] = {}


def _per_loop[T](name: str, make: Callable[[], T]) -> T:
    loop = asyncio.get_running_loop()
    cached = _clients.get(name)
    if cached is None or cached[0] is not loop:
        cached = (loop, make())
        _clients[name] = cached
    return cast(T, cached[1])


def anthropic_client() -> anthropic.AsyncAnthropic:
    s = get_settings()
    return _per_loop(
        "anthropic",
        lambda: anthropic.AsyncAnthropic(
            api_key=s.anthropic_api_key, timeout=s.anthropic_timeout_s, max_retries=2
        ),
    )


def voyage_client() -> voyageai.AsyncClient:
    s = get_settings()
    return _per_loop(
        "voyage",
        lambda: voyageai.AsyncClient(
            api_key=s.voyage_api_key, max_retries=2, timeout=s.voyage_timeout_s
        ),
    )


def _voyage(route: Route, timeout_s: float | None = None) -> voyageai.AsyncClient:
    if not route.own:
        return voyage_client()
    if not route.key:
        # The SDK would fall back to a key from the environment: the server's.
        raise ValueError("a call on a user's own key needs the key")
    timeout = timeout_s or get_settings().voyage_timeout_s
    return voyageai.AsyncClient(api_key=route.key, max_retries=2, timeout=timeout)


_breakers = {"anthropic": _Breaker("anthropic"), "voyage": _Breaker("voyage")}
# What someone waits for: one of Voyage's two calls still answering mustn't hide that the other
# doesn't. By call and by whose key it is.
_waited: dict[tuple[str, uuid.UUID | None], _Breaker] = {}

_ACQUIRE = """
local t = redis.call('TIME')
local now = tonumber(t[1]) * 1000 + math.floor(tonumber(t[2]) / 1000)
redis.call('ZREMRANGEBYSCORE', KEYS[1], '-inf', now)
if redis.call('ZCARD', KEYS[1]) < tonumber(ARGV[1]) then
  redis.call('ZADD', KEYS[1], now + tonumber(ARGV[2]), ARGV[3])
  redis.call('PEXPIRE', KEYS[1], ARGV[2])
  return 1
end
return 0
"""
_LEASE_MS = 15 * 60 * 1000
SLOT_WAIT_S = 30.0
JOB_SHARE = 0.75
OWN_CONCURRENCY = 4
_ADAPTERS: dict[str, Any] = {"openai": openai_chat, "openrouter": openai_chat, "gemini": gemini}
KEY_CHECK_TIMEOUT_S = 20.0


def _cap(limit: int) -> int:
    if limit <= 0 or "job" not in structlog.contextvars.get_contextvars():
        return limit
    return max(1, int(limit * JOB_SHARE))


@asynccontextmanager
async def _slot(provider: str, limit: int, wait_s: float | None = None) -> AsyncIterator[None]:
    if limit <= 0:
        yield
        return
    key = f"slots:{provider}"
    holder = uuid.uuid4().hex
    held = False
    wait_s = SLOT_WAIT_S if wait_s is None else wait_s
    deadline = time.monotonic() + wait_s
    try:
        while True:
            try:
                acquire = kv.redis().register_script(_ACQUIRE)
                held = bool(await acquire(keys=[key], args=[limit, _LEASE_MS, holder]))
            except RedisError:
                log.warning("provider slots unavailable, calling %s without one", provider)
                break
            if held:
                break
            if time.monotonic() > deadline:
                raise ProviderUnavailable(provider, retry_after=wait_s)
            await asyncio.sleep(random.uniform(0.05, 0.25))
        yield
    finally:
        if held:
            try:
                await kv.redis().zrem(key, holder)
            except RedisError:
                log.warning("couldn't free a %s slot; its lease will", provider)


@asynccontextmanager
async def _calling(provider: str, slot_wait_s: float | None = None) -> AsyncIterator[None]:
    breaker = _breakers[provider]
    breaker.check()
    s = get_settings()
    limit = s.anthropic_max_concurrency if provider == "anthropic" else s.voyage_max_concurrency
    async with _slot(provider, _cap(limit), slot_wait_s):
        try:
            yield
        except ProviderUnavailable:
            # Given up on before the call was made.
            raise
        except Exception as exc:
            breaker.failed(exc)
            PROVIDER_CALLS.labels(provider, "transient" if is_transient(exc) else "error").inc()
            raise
        breaker.succeeded()
        PROVIDER_CALLS.labels(provider, "ok").inc()


@contextmanager
def _as_provider_errors(provider: str) -> Iterator[None]:
    try:
        yield
    except anthropic.APIStatusError as exc:
        raise wire.ProviderError(provider, exc.status_code, exc.message, retry_after(exc)) from exc
    except anthropic.APIConnectionError as exc:
        raise wire.ProviderError(provider, None, repr(exc)) from exc
    except voyage_error.VoyageError as exc:
        raise wire.ProviderError(provider, exc.http_status, str(exc)) from exc


@asynccontextmanager
async def _calling_own(route: Route, slot_wait_s: float | None = None) -> AsyncIterator[None]:
    label = f"{route.provider}-own"
    async with _slot(f"own:{route.user_id}", _cap(OWN_CONCURRENCY), slot_wait_s):
        try:
            with _as_provider_errors(route.provider):
                yield
        except ProviderUnavailable:
            raise
        except Exception as exc:
            PROVIDER_CALLS.labels(label, "transient" if is_transient(exc) else "error").inc()
            raise
        PROVIDER_CALLS.labels(label, "ok").inc()


def _call(route: Route, slot_wait_s: float | None = None) -> AbstractAsyncContextManager[None]:
    if route.own:
        return _calling_own(route, slot_wait_s)
    return _calling(route.provider, slot_wait_s)


@asynccontextmanager
async def _waited_for(route: Route, call: Literal["embed", "rerank"]) -> AsyncIterator[None]:
    limit = get_settings().voyage_query_timeout_s
    breaker = _waited.setdefault((call, route.user_id), _Breaker("voyage"))
    breaker.check()
    try:
        async with _call(route, limit):
            # It may have opened during the wait for a slot.
            breaker.check()
            try:
                async with asyncio.timeout(limit):
                    yield
            except TimeoutError as exc:
                raise voyage_error.Timeout(f"no answer in {limit:g}s") from exc
    except Exception as exc:
        breaker.failed(exc)
        raise
    breaker.succeeded()


def _sdk(route: Route, timeout_s: float | None) -> Any:
    if not route.own:
        client = anthropic_client()
        return client if timeout_s is None else client.with_options(timeout=timeout_s)
    if not route.key:
        # The SDK would fall back to a key from the environment: the server's.
        raise ValueError("a call on a user's own key needs the key")
    pool = _per_loop("own-pool", anthropic.DefaultAsyncHttpxClient)
    if route.provider == "bedrock":
        return anthropic.AsyncAnthropicBedrockMantle(
            api_key=route.key,
            aws_region=route.region or catalog.DEFAULT_REGION,
            timeout=_timeout(timeout_s),
            max_retries=2,
            http_client=pool,
        )
    return anthropic.AsyncAnthropic(
        api_key=route.key, timeout=_timeout(timeout_s), max_retries=2, http_client=pool
    )


def _timeout(timeout_s: float | None) -> float:
    return get_settings().anthropic_timeout_s if timeout_s is None else timeout_s


async def check_key(provider: str, key: str, region: str | None = None) -> None:
    if provider in _ADAPTERS:
        await _ADAPTERS[provider].check_key(provider, key)
        return
    if provider == catalog.VOYAGE.id:
        # Voyage lists no models either; embedding a word costs next to nothing.
        voyage = _voyage(Route(provider=provider, own=True, key=key), KEY_CHECK_TIMEOUT_S)
        with _as_provider_errors(provider):
            await voyage.embed(["key"], model=get_settings().voyage_embed_model, input_type="query")
        return
    client = _sdk(Route(provider=provider, own=True, key=key, region=region), KEY_CHECK_TIMEOUT_S)
    with _as_provider_errors(provider):
        if provider == "bedrock":
            # Bedrock lists no models; counting a prompt's tokens costs
            # nothing and needs the key and the model both.
            await client.messages.count_tokens(
                model=catalog.PROVIDERS[provider].defaults["analysis"],
                messages=[{"role": "user", "content": "hi"}],
            )
        else:
            await client.models.list(limit=1)


Effort = Literal["low", "medium", "high", "xhigh", "max"]
Job = catalog.Role

# Models whose refusals the API retries on the model Anthropic picks for the
# refusal's category. Haiku 5.5 has no server-side fallback (a list of models
# 400s), and older models don't take the "default" form.
_FALLBACK_MODELS = frozenset(
    {"claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5", "claude-fable-5", "claude-fable-5-1"}
)
_FALLBACK_BETA = "server-side-fallback-2026-07-01"


# The 5.5 models think by default: they refuse sampling parameters, and an
# answer can't be started for them with an assistant turn.
_REFUSED_PARAMS = frozenset({"temperature", "top_p", "top_k"})


def _request(params: dict[str, Any], job: Job, effort: Effort, route: Route) -> dict[str, Any]:
    if refused := _REFUSED_PARAMS & params.keys():
        raise ValueError(f"don't send {', '.join(sorted(refused))}: the models think instead")
    messages = params.get("messages")
    if messages is not None and not isinstance(messages, list):
        messages = params["messages"] = list(messages)
    last = messages[-1] if messages else None
    role = last.get("role") if isinstance(last, Mapping) else getattr(last, "role", None)
    if role == "assistant":
        raise ValueError("don't prefill the answer: end the messages with a user turn")
    params["output_config"] = {**(params.pop("output_config", None) or {}), "effort": effort}
    if route.own and route.models:
        params["model"] = route.models[job]
    else:
        params.setdefault("model", getattr(get_settings(), f"claude_{job}_model"))
    # Anthropic's own API only: Bedrock and the adapters take neither field.
    if route.provider == "anthropic" and params["model"] in _FALLBACK_MODELS:
        params["betas"] = [*params.get("betas", ()), _FALLBACK_BETA]
        params["fallbacks"] = "default"
    return params


async def _settle(purpose: str, route: Route, asked: str, message: BetaMessage | Message) -> None:
    model = asked if route.own else message.model
    await usage.record_claude(purpose, model, message.usage, provider=route.provider, own=route.own)
    if message.stop_reason == "refusal":
        details = getattr(message, "stop_details", None)
        claude = route.provider in ("anthropic", "bedrock") or "claude" in model
        raise Refused(getattr(details, "category", None), by="Claude" if claude else "The model")


def strict_schema(schema: dict[str, Any], at: str = "schema") -> None:
    if schema.get("type") != "object":
        raise ValueError(f"{at}: the answer's schema must be an object")
    _strict(schema, at)


def _strict(schema: dict[str, Any], at: str) -> None:
    kind = schema.get("type")
    if kind == "object" or (isinstance(kind, list) and "object" in kind) or "properties" in schema:
        props = schema.get("properties") or {}
        if schema.get("additionalProperties") is not False:
            raise ValueError(f"{at}: an object needs additionalProperties: false")
        required = set(schema.get("required") or ())
        if missing := set(props) - required:
            raise ValueError(f"{at}: required leaves out {', '.join(sorted(missing))}")
        if unknown := required - set(props):
            raise ValueError(f"{at}: required names {', '.join(sorted(unknown))}, not a property")
        for name, sub in props.items():
            if sub == {}:
                raise ValueError(f"{at}.{name}: an empty schema lets the answer put anything there")
            if isinstance(sub, dict):
                _strict(sub, f"{at}.{name}")
    for key in ("items", "additionalProperties", "contains", "not", "if", "then", "else"):
        if isinstance(sub := schema.get(key), dict):
            _strict(sub, f"{at}.{key}")
    for key in ("items", "prefixItems", "anyOf", "oneOf", "allOf"):
        if isinstance(sub := schema.get(key), list):
            for i, each in enumerate(sub):
                if isinstance(each, dict):
                    _strict(each, f"{at}.{key}[{i}]")
    for key in ("$defs", "definitions", "patternProperties"):
        if isinstance(sub := schema.get(key), dict):
            for name, each in sub.items():
                if isinstance(each, dict):
                    _strict(each, f"{at}.{key}.{name}")


async def claude(
    *,
    purpose: str,
    job: Job,
    effort: Effort,
    timeout_s: float | None = None,
    **params: Any,
) -> BetaMessage | Message:
    route = await routing.resolve()
    params = _request(params, job, effort, route)
    message: BetaMessage | Message
    async with _call(route):
        if route.provider in _ADAPTERS:
            message = await _ADAPTERS[route.provider].create(
                route.provider, route.key, params, timeout_s=_timeout(timeout_s)
            )
        else:
            client = _sdk(route, timeout_s)
            message = cast(BetaMessage, await client.beta.messages.create(**params))
    await _settle(purpose, route, params["model"], message)
    return message


async def claude_json(
    *,
    purpose: str,
    job: Job,
    schema: dict[str, Any],
    effort: Effort,
    timeout_s: float | None = None,
    **params: Any,
) -> dict[str, Any]:
    strict_schema(schema)
    params["output_config"] = {
        **(params.get("output_config") or {}),
        "format": {"type": "json_schema", "schema": schema},
    }
    async with claude_stream(
        purpose=purpose, job=job, timeout_s=timeout_s, effort=effort, **params
    ) as stream:
        message = await stream.get_final_message()
    if message.stop_reason == "max_tokens":
        raise ValueError(f"{purpose}: the answer was cut off at max_tokens")
    text = "".join(b.text for b in message.content if b.type == "text")
    return cast(dict[str, Any], json.loads(text))


@asynccontextmanager
async def claude_stream(
    *,
    purpose: str,
    job: Job,
    effort: Effort,
    timeout_s: float | None = None,
    **params: Any,
) -> AsyncIterator[BetaAsyncMessageStream | wire.Stream]:
    route = await routing.resolve()
    params = _request(params, job, effort, route)
    message: BetaMessage | Message
    async with _call(route):
        if route.provider in _ADAPTERS:
            async with _ADAPTERS[route.provider].stream(
                route.provider, route.key, params, timeout_s=_timeout(timeout_s)
            ) as answer:
                yield answer
                message = await answer.get_final_message()
        else:
            async with _sdk(route, timeout_s).beta.messages.stream(**params) as stream:
                try:
                    yield stream
                    message = await stream.get_final_message()
                except BaseException:
                    _abandoned(purpose, route, params["model"], stream)
                    raise
    await _settle(purpose, route, params["model"], message)


# The records of abandoned streams still being written, held so that none is
# collected before it is.
_settling: set[asyncio.Task[None]] = set()


def _abandoned(purpose: str, route: Route, asked: str, stream: Any) -> None:
    try:
        snapshot = stream.current_message_snapshot
        spent = snapshot.usage
        written = sum(
            len(getattr(block, "text", None) or "") + len(getattr(block, "thinking", None) or "")
            for block in snapshot.content
        )
        tokens = wire.Usage(
            input_tokens=spent.input_tokens or 0,
            output_tokens=max(spent.output_tokens or 0, written // 4),
            cache_read_input_tokens=getattr(spent, "cache_read_input_tokens", None) or 0,
            cache_creation_input_tokens=getattr(spent, "cache_creation_input_tokens", None) or 0,
        )
        model = asked if route.own else snapshot.model
    except Exception:
        return
    task = asyncio.get_running_loop().create_task(
        usage.record_claude(purpose, model, tokens, provider=route.provider, own=route.own)
    )
    _settling.add(task)
    task.add_done_callback(_settling.discard)


async def voyage_embed(texts: list[str], *, input_type: str) -> list[list[float]]:
    route = await routing.voyage()
    model = get_settings().voyage_embed_model
    voyage = _voyage(route)
    out: list[list[float]] = []
    for start in range(0, len(texts), EMBED_BATCH):
        async with _waited_for(route, "embed") if input_type == "query" else _call(route):
            result = await voyage.embed(
                texts=texts[start : start + EMBED_BATCH],
                model=model,
                input_type=input_type,
                truncation=True,
            )
        out.extend(cast(list[list[float]], result.embeddings))
        await usage.record_voyage(f"embed_{input_type}", model, result.total_tokens, own=route.own)
    return out


async def voyage_rerank(query: str, documents: list[str], top_k: int) -> list[tuple[int, float]]:
    route = await routing.voyage()
    model = get_settings().voyage_rerank_model
    async with _waited_for(route, "rerank"):
        result = await _voyage(route).rerank(
            query=query, documents=documents, model=model, top_k=top_k
        )
    await usage.record_voyage("rerank", model, result.total_tokens, own=route.own)
    return [(r.index, r.relevance_score) for r in result.results]
