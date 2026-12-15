from __future__ import annotations

import asyncio
import socket
from typing import Any

import httpx

from app.extractors import webpage

GONE = (404, 410)
NO_SUCH_HOST = (socket.EAI_NONAME, socket.EAI_NODATA)
CHECK_TIMEOUT_S = 10.0
AT_ONCE = 8


def _no_such_host(exc: BaseException | None) -> bool:
    while exc is not None:
        if isinstance(exc, socket.gaierror):
            return exc.errno in NO_SUCH_HOST
        exc = exc.__cause__ or exc.__context__
    return False


async def is_dead(client: httpx.AsyncClient, url: str) -> bool:
    try:
        async with client.stream("GET", url) as answer:
            return answer.status_code in GONE
    except webpage.NotPublic:
        return True
    except Exception as exc:
        return _no_such_host(exc)


async def without_dead_links(keeps: list[dict[str, Any]]) -> list[dict[str, Any]]:
    urls = list(
        dict.fromkeys(
            at["url"] for keep in keeps for at in (keep, *keep.get("rows", ())) if "url" in at
        )
    )
    if not urls:
        return keeps
    gate = asyncio.Semaphore(AT_ONCE)
    deadline = asyncio.get_running_loop().time() + CHECK_TIMEOUT_S

    async def dead_by_then(client: httpx.AsyncClient, url: str) -> bool:
        try:
            async with asyncio.timeout_at(deadline), gate:
                return await is_dead(client, url)
        except TimeoutError:
            return False

    async with webpage.public_client(
        headers={"User-Agent": webpage.USER_AGENT},
        timeout=webpage.TIMEOUT,
        follow_redirects=True,
    ) as client:
        answers = await asyncio.gather(*(dead_by_then(client, url) for url in urls))
    dead = {url for url, gone in zip(urls, answers, strict=True) if gone}
    kept = []
    for keep in keeps:
        if keep.get("url") in dead:
            continue
        if "rows" in keep:
            keep = keep | {
                "rows": [
                    {"name": row["name"], "by": row["by"]} if row.get("url") in dead else row
                    for row in keep["rows"]
                ]
            }
        kept.append(keep)
    return kept
