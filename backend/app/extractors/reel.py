from __future__ import annotations

import asyncio
import base64
import contextlib
import json
import logging
import os
import signal
import stat
import subprocess
import sys
import tempfile
from collections.abc import Iterator
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

from app import sandbox

log = logging.getLogger(__name__)

FRAMES = 8
FRAME_PX = 960
MAX_AUDIO_S = 300
MAX_BYTES = 50 << 20
NO_VIDEO = 2
MAX_FRAME_BYTES = 1 << 20
MAX_TEXT = {
    "author": 1_000,
    "handle": 1_000,
    "caption": 20_000,
    "thumbnail_url": 4_000,
    "transcript": 200_000,
}
MAX_FILE_BYTES = 16 << 20
MEMORY_CAP = 2 << 30
WHISPER_MODEL = "base"
WHISPER_THREADS = 1
_CHILD_ENV = ("PATH", "PYTHONPATH", "LANG", "LC_ALL", "HF_HOME", "HF_HUB_OFFLINE")
_FILE = "reel.json"


@dataclass
class Reel:
    author: str | None
    handle: str | None
    caption: str | None
    thumbnail_url: str | None
    frames: list[str]
    transcript: str | None


async def fetch(url: str, timeout_s: float) -> Reel | None:
    with tempfile.TemporaryDirectory(prefix="reel-", ignore_cleanup_errors=True) as root:
        try:
            async with sandbox.user() as user:
                return await _run(url, Path(root), user, timeout_s)
        except OSError as exc:
            log.warning("reel: couldn't start reading it: %r", exc)
            return None


async def _run(url: str, root: Path, user: dict[str, Any], timeout_s: float) -> Reel | None:
    folder = root / "out"
    os.mkdir(folder, 0o700)
    os.chmod(root, 0o711)
    sandbox.give(folder, user)
    child = await asyncio.create_subprocess_exec(
        sys.executable,
        "-m",
        "app.extractors.reel",
        url,
        str(folder),
        stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.DEVNULL,
        stderr=asyncio.subprocess.PIPE,
        env=child_env(),
        start_new_session=True,
        **user,
    )
    try:
        async with asyncio.timeout(timeout_s):
            assert child.stderr
            errors = await sandbox.read_at_most(child.stderr, sandbox.MAX_ERRORS)
            await child.wait()
        if child.returncode:
            reason = (errors or b"").decode(errors="replace").strip()[-500:]
            level = logging.INFO if child.returncode == NO_VIDEO else logging.WARNING
            log.log(level, "reel: %s", reason or f"exit {child.returncode}")
    except TimeoutError:
        log.warning("reel: reading it took over %ss", timeout_s)
    finally:
        if child.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(child.pid, signal.SIGKILL)
            await child.wait()
    return read(folder)


def child_env() -> dict[str, str]:
    return sandbox.env(_CHILD_ENV)


def read(folder: Path) -> Reel | None:
    try:
        fd = os.open(folder / _FILE, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as file:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return None
            raw = file.read(MAX_FILE_BYTES + 1)
    except OSError:
        return None
    if len(raw) > MAX_FILE_BYTES:
        return None
    try:
        found = Reel(**json.loads(raw))
    except (ValueError, TypeError, RecursionError):
        # RecursionError: nested deeper than the parser goes.
        return None
    for name, most in MAX_TEXT.items():
        text = getattr(found, name)
        if text is not None and not (isinstance(text, str) and len(text) <= most):
            return None
    if found.thumbnail_url is not None and not found.thumbnail_url.startswith("https://"):
        return None
    if not isinstance(found.frames, list):
        return None
    found.frames = found.frames[:FRAMES]
    if not all(_is_jpeg(frame) for frame in found.frames):
        return None
    return found


def _is_jpeg(frame: object) -> bool:
    if not isinstance(frame, str):
        return False
    try:
        jpeg = base64.b64decode(frame, validate=True)
    except ValueError:
        return False
    return len(jpeg) <= MAX_FRAME_BYTES and jpeg.startswith(b"\xff\xd8")


def describe(video: Path, info: dict[str, Any], folder: Path) -> None:
    reel = Reel(
        author=info.get("uploader"),
        handle=info.get("channel"),
        caption=info.get("description"),
        thumbnail_url=info.get("thumbnail"),
        frames=_frames(video),
        transcript=None,
    )
    _write(folder, reel)
    # After each piece, so a child out of time leaves what it had heard.
    for text in _speech(video):
        reel.transcript = " ".join(f"{reel.transcript or ''} {text}".split()) or None
        _write(folder, reel)


def _write(folder: Path, reel: Reel) -> None:
    part = folder / f"{_FILE}.part"
    part.write_text(json.dumps(asdict(reel)))
    part.replace(folder / _FILE)


def _download(url: str, folder: Path) -> tuple[Path, dict[str, Any]]:
    from yt_dlp import YoutubeDL  # type: ignore[import-untyped]

    opts = {
        "quiet": True,
        "no_warnings": True,
        "noprogress": True,
        "format": "wv*+ba/w",
        "merge_output_format": "mp4",
        "outtmpl": str(folder / "video.%(ext)s"),
        "max_filesize": MAX_BYTES,
        # A carousel's first item.
        "playlist_items": "1",
        # A photo comes back without formats instead of as an error.
        "ignore_no_formats_error": True,
        "socket_timeout": 15,
        "cachedir": False,
    }
    with YoutubeDL(opts) as ydl:
        info = ydl.extract_info(url, ie_key="Instagram") or {}
    if entries := list(info.get("entries") or []):
        info = {**info, **entries[0]}
    video = folder / "video.mp4"
    if not video.exists():
        raise _NoVideo("the post has no video")
    return video, dict(info)


class _NoVideo(LookupError):
    pass


def _frames(video: Path) -> list[str]:
    probe = subprocess.run(
        [
            *("ffprobe", "-v", "error", "-show_entries", "format=duration"),
            *("-of", "csv=p=0", str(video)),
        ],
        capture_output=True,
        text=True,
    )
    try:
        seconds = float(probe.stdout)
    except ValueError:
        # "N/A", or unreadable: the transcript may still be had.
        return []
    box = f"'min({FRAME_PX},iw)':'min({FRAME_PX},ih)'"
    frames: list[str] = []
    for i in range(FRAMES):
        try:
            jpeg = _ffmpeg(
                *("-ss", f"{seconds * (i + 0.5) / FRAMES:.2f}", "-i", str(video)),
                *("-frames:v", "1", "-q:v", "4", "-c:v", "mjpeg", "-f", "image2pipe"),
                *("-vf", f"scale={box}:force_original_aspect_ratio=decrease:force_divisible_by=2"),
            )
        except subprocess.CalledProcessError:
            continue
        if jpeg:
            frames.append(base64.b64encode(jpeg).decode("ascii"))
    return frames


def _speech(video: Path) -> Iterator[str]:
    import numpy as np
    from faster_whisper import WhisperModel  # type: ignore[import-untyped]

    try:
        # Whisper opens files with PyAV, whose newer releases it can't call,
        # so it is handed the samples instead.
        pcm = _ffmpeg(
            *("-i", str(video), "-t", str(MAX_AUDIO_S), "-vn"),
            *("-ac", "1", "-ar", "16000", "-f", "f32le"),
        )
    except subprocess.CalledProcessError:
        return
    if not pcm:
        return
    model = WhisperModel(
        WHISPER_MODEL, device="cpu", compute_type="int8", cpu_threads=WHISPER_THREADS
    )
    # The voice detector skips music and silence, where Whisper makes up words.
    segments, _ = model.transcribe(np.frombuffer(pcm, np.float32), vad_filter=True)
    for segment in segments:
        yield segment.text


def _ffmpeg(*args: str) -> bytes:
    return subprocess.run(
        ["ffmpeg", "-v", "error", *args, "-"], capture_output=True, check=True
    ).stdout


def _main() -> None:
    sandbox.limit(MEMORY_CAP)
    url, folder = sys.argv[1], Path(sys.argv[2])
    try:
        video, info = _download(url, folder)
        describe(video, info, folder)
    except _NoVideo as exc:
        sys.stderr.write(f"{exc}\n")
        sys.exit(NO_VIDEO)
    except Exception as exc:
        sys.exit(f"no reel: {exc}")


if __name__ == "__main__":
    _main()
