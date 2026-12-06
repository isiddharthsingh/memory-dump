from __future__ import annotations

import json
import uuid
from typing import Any

import structlog
from arq import create_pool
from arq.connections import ArqRedis, RedisSettings
from arq.jobs import Job

from app.config import get_settings

_pool: ArqRedis | None = None


def job_serializer(data: Any) -> bytes:
    """Jobs and their results go to Redis as JSON, not arq's default pickle,
    which runs whatever a job's bytes say when it's read: anyone who could
    write to Redis could run code in the worker. Every job's arguments are
    strings and numbers; a result that isn't (an exception) is kept as its
    repr.

    Jobs queued as pickle by a build from before this can't be read: arq
    fails each one, so before upgrading from such a build, stop the api and
    let the worker empty the queue (`arq:queue` in Redis)."""
    return json.dumps(data, default=_json_default, separators=(",", ":")).encode()


def _json_default(value: Any) -> str:
    # A failed job's result is its exception, kept as its repr. Anything else
    # that isn't JSON is an argument a job would get back as a repr string in
    # place of the value (a UUID, a datetime), so enqueueing it fails instead.
    if isinstance(value, BaseException):
        return repr(value)
    raise TypeError(f"{type(value).__name__} can't go in a job; pass strings and numbers")


def job_deserializer(data: bytes) -> Any:
    return json.loads(data)


async def get_arq_pool() -> ArqRedis:
    global _pool
    if _pool is None:
        settings = get_settings()
        _pool = await create_pool(
            RedisSettings.from_dsn(settings.redis_url),
            job_serializer=job_serializer,
            job_deserializer=job_deserializer,
        )
    return _pool


async def close_arq_pool() -> None:
    global _pool
    if _pool is not None:
        await _pool.aclose()
        _pool = None


async def enqueue(
    function: str,
    *args: Any,
    _job_id: str | None = None,
    pool: ArqRedis | None = None,
    **kwargs: Any,
) -> Job | None:
    """Queues a job carrying the current request id, so its logs join the
    request's. With `_job_id`, arq refuses a second job under the same id
    while the first is queued, running, or its result is kept: that's what
    makes requeueing (app/workers/reconcile.py) safe. Returns None when
    refused."""
    pool = pool or await get_arq_pool()
    request_id = structlog.contextvars.get_contextvars().get("request_id")
    return await pool.enqueue_job(function, *args, _job_id=_job_id, request_id=request_id, **kwargs)


def ingest_job_id(item_id: uuid.UUID | str, generation: int) -> str:
    return f"ingest:{item_id}:{generation}"


def synthesize_job_id(item_id: uuid.UUID | str, generation: int) -> str:
    return f"synthesize:{item_id}:{generation}"


def forget_job_id(item_id: uuid.UUID | str) -> str:
    return f"forget:{item_id}"


def correct_job_id(correction_id: uuid.UUID | str) -> str:
    return f"correct:{correction_id}"


async def enqueue_ingest(
    item_id: uuid.UUID, generation: int, *, upload: bool = False, pool: ArqRedis | None = None
) -> Job | None:
    """Queues the item's ingest for `generation` (Item.ingest_generation)."""
    return await enqueue(
        "ingest_file" if upload else "ingest_item",
        str(item_id),
        generation=generation,
        _job_id=ingest_job_id(item_id, generation),
        pool=pool,
    )
