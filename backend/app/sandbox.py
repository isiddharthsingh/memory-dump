from __future__ import annotations

import asyncio
import contextlib
import fcntl
import logging
import os
import pwd
import resource
import signal
from collections.abc import AsyncIterator, Iterable, Iterator
from pathlib import Path
from typing import Any

log = logging.getLogger(__name__)

USERS = tuple(f"sandbox{i}" for i in range(8))
MAX_PROCESSES = 512
MAX_ERRORS = 64 << 10
KILL_TRIES = 50
KILL_WAIT_S = 0.02

_LOCKS = Path("/run/memory-dump-sandbox")
_quarantined: dict[int, int] = {}


@contextlib.asynccontextmanager
async def user() -> AsyncIterator[dict[str, Any]]:
    if os.geteuid() != 0:
        yield {}
        return
    entry, lock = await _take()
    try:
        yield {"user": entry.pw_uid, "group": entry.pw_gid, "extra_groups": []}
    finally:
        await _let_go(entry.pw_uid, lock)


async def _take() -> tuple[pwd.struct_passwd, int]:
    try:
        entries = [pwd.getpwnam(name) for name in USERS]
    except KeyError as exc:
        raise PermissionError(f"there is no {exc.args[0]!r} user to start a child as") from None
    for entry in entries:
        lock = _lock(entry.pw_uid)
        if lock is None:
            continue
        if await _kill_all(entry.pw_uid):
            return entry, lock
        _quarantine(entry.pw_uid, lock)
    raise BlockingIOError("every sandbox user is running a child")


async def _let_go(uid: int, lock: int) -> None:
    if await _kill_all(uid):
        os.close(lock)
    else:
        _quarantine(uid, lock)


def _lock(uid: int) -> int | None:
    _LOCKS.mkdir(mode=0o700, exist_ok=True)
    fd = os.open(_LOCKS / str(uid), os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        return None
    return fd


def _quarantine(uid: int, lock: int) -> None:
    log.error("processes still run as sandbox user %s: it isn't handed out again", uid)
    _quarantined[uid] = lock


def give(path: Path, owner: dict[str, Any]) -> None:
    if owner:
        os.chown(path, owner["user"], owner["group"])


def env(names: Iterable[str]) -> dict[str, str]:
    return {name: os.environ[name] for name in names if name in os.environ}


def limit(memory: int) -> None:
    _, hard = resource.getrlimit(resource.RLIMIT_AS)
    memory = memory if hard == resource.RLIM_INFINITY else min(memory, hard)
    resource.setrlimit(resource.RLIMIT_AS, (memory, memory))
    resource.setrlimit(resource.RLIMIT_NPROC, (MAX_PROCESSES, MAX_PROCESSES))


async def read_at_most(stream: asyncio.StreamReader, most: int) -> bytes | None:
    kept = bytearray()
    over = False
    while chunk := await stream.read(1 << 16):
        if not over and len(kept) + len(chunk) <= most:
            kept += chunk
        else:
            over = True
            kept.clear()
    return None if over else bytes(kept)


async def _kill_all(uid: int) -> bool:
    for _ in range(KILL_TRIES):
        pids = list(_running_as(uid))
        if not pids:
            return True
        for pid in pids:
            _kill(pid, uid)
        await asyncio.sleep(KILL_WAIT_S)
    return not any(_running_as(uid))


def _kill(pid: int, uid: int) -> None:
    try:
        fd = os.pidfd_open(pid)
    except OSError:
        return
    try:
        if uid in _uids(pid):
            signal.pidfd_send_signal(fd, signal.SIGKILL)
    except OSError:
        pass
    finally:
        os.close(fd)


def _running_as(uid: int) -> Iterator[int]:
    for proc in Path("/proc").glob("[0-9]*"):
        if uid in _uids(int(proc.name)):
            yield int(proc.name)


def _uids(pid: int) -> set[int]:
    try:
        status = Path(f"/proc/{pid}/status").read_text()
    except OSError:
        return set()
    fields = dict(line.split(":", 1) for line in status.splitlines() if ":" in line)
    if fields.get("State", "").strip().startswith(("Z", "X")):
        return set()
    return {int(u) for u in fields.get("Uid", "").split()}
