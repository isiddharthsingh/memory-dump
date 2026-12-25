from __future__ import annotations

import asyncio
import contextlib
import io
import logging
import sys
import uuid
from typing import Any
from urllib.parse import urlsplit

import pypdfium2 as pdfium  # type: ignore[import-untyped]
from PIL import Image, ImageOps

from app import sandbox

log = logging.getLogger(__name__)

MAX_PX = 1200
# 8000 × 6000; Claude takes up to 8000 a side.
MAX_PIXELS = 50_000_000
MAX_JPEG_BYTES = 4 << 20
TIMEOUT_S = 30
END_S = 5
MEMORY_CAP = 1 << 30
_CHILD_ENV = ("PATH", "PYTHONPATH", "LANG", "LC_ALL")
# Instagram's and Facebook's CDNs sign each picture link to stop working days
# after the page hands it out, so a save keeps a copy of such a picture.
EXPIRING_HOSTS = ("cdninstagram.com", "fbcdn.net")


def expires(url: str) -> bool:
    try:
        host = urlsplit(url).hostname or ""
    except ValueError:
        # A page's own picture link can be anything ("https://[domain]/a.png").
        return False
    return any(host == h or host.endswith("." + h) for h in EXPIRING_HOSTS)


def key(item_id: uuid.UUID) -> str:
    return f"{item_id}.thumb.jpg"


def path(item_id: uuid.UUID) -> str:
    return f"/items/{item_id}/thumbnail"


async def draw(data: bytes, mime: str) -> bytes | None:
    try:
        async with sandbox.user() as user:
            return await _draw(data, mime, user)
    except OSError as exc:
        log.warning("no thumbnail for a %s: couldn't start drawing it: %r", mime, exc)
        return None


async def _draw(data: bytes, mime: str, user: dict[str, Any]) -> bytes | None:
    child = await asyncio.create_subprocess_exec(
        sys.executable,
        "-m",
        "app.thumbnails",
        mime,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
        env=child_env(),
        **user,
    )
    try:
        async with asyncio.timeout(TIMEOUT_S):
            jpeg, errors = await _exchange(child, data)
    except TimeoutError:
        log.warning("no thumbnail for a %s: drawing it took over %ss", mime, TIMEOUT_S)
        return None
    finally:
        if child.returncode is None:
            child.kill()
            await _ended(child)
    if child.returncode != 0 or not jpeg or not jpeg.startswith(b"\xff\xd8"):
        reason = (errors or b"").decode(errors="replace").strip()[-500:]
        log.warning("%s", reason or f"no thumbnail for a {mime}: exit {child.returncode}")
        return None
    return jpeg


# wait() ends only once the child's pipes have. One left full never does, nor one
# that a process the child started still holds: sandbox.user() kills that one after.
async def _ended(child: asyncio.subprocess.Process) -> None:
    assert child.stdout and child.stderr
    with contextlib.suppress(TimeoutError):
        async with asyncio.timeout(END_S):
            await asyncio.gather(
                sandbox.read_at_most(child.stdout, 0),
                sandbox.read_at_most(child.stderr, 0),
                child.wait(),
            )


async def _exchange(
    child: asyncio.subprocess.Process, data: bytes
) -> tuple[bytes | None, bytes | None]:
    stdin, stdout, stderr = child.stdin, child.stdout, child.stderr
    assert stdin and stdout and stderr

    async def feed() -> None:
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            stdin.write(data)
            await stdin.drain()
        stdin.close()

    _, jpeg, errors = await asyncio.gather(
        feed(),
        sandbox.read_at_most(stdout, MAX_JPEG_BYTES),
        sandbox.read_at_most(stderr, sandbox.MAX_ERRORS),
    )
    await child.wait()
    return jpeg, errors


def child_env() -> dict[str, str]:
    return sandbox.env(_CHILD_ENV)


def make(data: bytes, mime: str) -> bytes | None:
    try:
        pdf = mime == "application/pdf"
        image = _first_page(data) if pdf else _image(data)
        image.thumbnail((MAX_PX, MAX_PX))
        if not pdf:
            image = ImageOps.exif_transpose(image)
        if image.mode in ("RGBA", "LA", "P"):
            rgba = image.convert("RGBA")
            image = Image.new("RGB", rgba.size, "white")
            image.paste(rgba, mask=rgba.getchannel("A"))
        out = io.BytesIO()
        image.convert("RGB").save(out, "JPEG", quality=82, optimize=True)
        return out.getvalue()
    except Exception as exc:
        # Pillow's plugins and PDFium raise all sorts on a damaged file.
        log.warning("no thumbnail for a %s: %r", mime, exc)
        return None


def _image(data: bytes) -> Image.Image:
    image = Image.open(io.BytesIO(data))
    # Opening reads only the header: refuse a decompression bomb before decoding.
    if image.width * image.height > MAX_PIXELS:
        raise ValueError(f"{image.width}×{image.height} is over {MAX_PIXELS} pixels")
    # A JPEG decodes at a fraction of its size when that's all we need.
    image.draft("RGB", (MAX_PX, MAX_PX))
    return image


def _first_page(data: bytes) -> Image.Image:
    # PDFium isn't thread-safe; each child draws one file.
    pdf = pdfium.PdfDocument(data)
    try:
        if len(pdf) == 0:
            raise ValueError("the PDF has no pages")
        page = pdf[0]
        scale = MAX_PX / max(page.get_size())
        image = page.render(scale=scale).to_pil()
    finally:
        pdf.close()
    width, height = image.size
    return image.crop((0, 0, width, min(height, width * 3 // 4)))


def _main() -> None:
    sandbox.limit(MEMORY_CAP)
    jpeg = make(sys.stdin.buffer.read(), sys.argv[1])
    if jpeg is None:
        sys.exit(1)
    sys.stdout.buffer.write(jpeg)


if __name__ == "__main__":
    _main()
