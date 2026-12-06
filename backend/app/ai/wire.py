from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator
from dataclasses import dataclass, field
from typing import Any, Literal, Protocol

import httpx

StopReason = Literal["end_turn", "max_tokens", "tool_use", "refusal"]


@dataclass
class Text:
    text: str
    type: Literal["text"] = "text"


@dataclass
class ToolUse:
    id: str
    name: str
    input: dict[str, Any]
    # The call as the provider sent it, sent back unchanged when the turn is
    # echoed with its results (Gemini's thought signature rides on it).
    raw: dict[str, Any] | None = None
    type: Literal["tool_use"] = "tool_use"


@dataclass
class Usage:
    input_tokens: int = 0
    output_tokens: int = 0
    cache_read_input_tokens: int = 0
    cache_creation_input_tokens: int = 0
    cost: float | None = None


@dataclass
class Message:
    content: list[Text | ToolUse]
    stop_reason: StopReason
    usage: Usage = field(default_factory=Usage)
    model: str = ""


class Stream(Protocol):
    @property
    def text_stream(self) -> AsyncIterator[str]: ...

    async def get_final_message(self) -> Message: ...


class ProviderError(Exception):
    def __init__(
        self,
        provider: str,
        status_code: int | None,
        message: str = "",
        retry_after: float | None = None,
    ) -> None:
        super().__init__(f"{provider} answered {status_code or 'nothing'}: {message[:300]}")
        self.provider = provider
        self.status_code = status_code
        self.message = message
        self.retry_after = retry_after


_client: tuple[asyncio.AbstractEventLoop, httpx.AsyncClient] | None = None


def http() -> httpx.AsyncClient:
    global _client
    loop = asyncio.get_running_loop()
    if _client is None or _client[0] is not loop:
        _client = (loop, httpx.AsyncClient(http2=True, timeout=httpx.Timeout(300, connect=10)))
    return _client[1]


def refused(provider: str, response: httpx.Response) -> ProviderError:
    try:
        wait: float | None = float(response.headers.get("retry-after", ""))
    except ValueError:
        wait = None
    try:
        text = response.text
    except httpx.ResponseNotRead:
        text = ""
    return ProviderError(provider, response.status_code, text, wait)


def failure(provider: str, exc: httpx.HTTPError) -> ProviderError:
    if isinstance(exc, httpx.HTTPStatusError):
        return refused(provider, exc.response)
    return ProviderError(provider, None, repr(exc))
