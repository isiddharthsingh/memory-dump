import logging
import uuid
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Annotated

from fastapi import APIRouter, Depends, File, Form, Header, HTTPException, UploadFile, status
from sqlalchemy import select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from app.api.schemas import IngestRequest, IngestResponse, ItemSummary
from app.auth.rate_limit import rate_limit
from app.db.models import Item, User
from app.db.session import get_session, get_sessionmaker
from app.deps import get_current_user
from app.extractors.base import canonical_url, detect_source
from app.queue import enqueue_ingest
from app.storage import get_storage

log = logging.getLogger(__name__)

_ingest_rate_limit = rate_limit("ingest", "rate_limit_ingest_per_hour")

router = APIRouter(prefix="/ingest", tags=["ingest"], dependencies=[Depends(_ingest_rate_limit)])

MAX_UPLOAD_BYTES = 5 * 1024 * 1024
MAX_PICTURE_BYTES = 1024 * 1024
_CHUNK = 1024 * 1024

_PDF_MIME = "application/pdf"
_IMAGE_MIMES = {
    "image/jpeg",
    "image/jpg",
    "image/png",
    "image/webp",
    "image/gif",
    "image/heic",
}
_MIME_TO_EXT = {
    _PDF_MIME: "pdf",
    "image/jpeg": "jpg",
    "image/jpg": "jpg",
    "image/png": "png",
    "image/webp": "webp",
    "image/gif": "gif",
    "image/heic": "heic",
}


@router.post("", response_model=IngestResponse, status_code=status.HTTP_202_ACCEPTED)
async def ingest(
    body: IngestRequest,
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
) -> IngestResponse:
    picture = _picture(body.picture)
    url = canonical_url(str(body.url))
    item = await _saved(session, current_user.id, url)
    if item is None:
        item = Item(
            user_id=current_user.id,
            url=url,
            source=detect_source(url),
            status="pending",
            share_text=body.share_text,
        )
        session.add(item)
        try:
            await session.commit()
        except IntegrityError:
            await session.rollback()
            item = await _saved(session, current_user.id, url)
            if item is None:
                raise
            return IngestResponse(item=ItemSummary.model_validate(item))
    elif item.status == "failed":
        reset = await session.execute(
            update(Item)
            .where(Item.id == item.id, Item.status == "failed")
            .values(status="pending", error=None, ingest_generation=Item.ingest_generation + 1)
            .returning(Item.id)
        )
        requeue = reset.scalar_one_or_none() is not None
        await session.commit()
        if not requeue:
            await session.refresh(item)
            return IngestResponse(item=ItemSummary.model_validate(item))
    elif picture is not None and item.status == "ready" and item.file_key is None:
        try:
            await store_shared_picture(item.id, picture)
        except Exception:
            log.warning(
                "item %s keeps going without the picture shared again", item.id, exc_info=True
            )
            return IngestResponse(item=ItemSummary.model_validate(item))
        picture = None
        await session.execute(
            update(Item)
            .where(Item.id == item.id, Item.status == "ready")
            .values(status="pending", error=None, ingest_generation=Item.ingest_generation + 1)
        )
        await session.commit()
    else:
        return IngestResponse(item=ItemSummary.model_validate(item))
    await session.refresh(item)

    if picture is not None:
        try:
            await store_shared_picture(item.id, picture)
        except Exception:
            log.warning("saving item %s without its picture", item.id, exc_info=True)
    await enqueue_ingest(item.id, item.ingest_generation)

    return IngestResponse(item=ItemSummary.model_validate(item))


def _picture(data: bytes | None) -> bytes | None:
    if data is None:
        return None
    if len(data) > MAX_PICTURE_BYTES:
        raise HTTPException(
            status_code=413,
            detail=f"Pictures up to {MAX_PICTURE_BYTES // (1024 * 1024)} MB can be saved with a link",
        )
    if not _is_picture(data):
        raise HTTPException(
            status_code=415, detail="The picture must be a JPEG, PNG, GIF or WebP image"
        )
    return data


def _is_picture(data: bytes) -> bool:
    jpeg = data.startswith(b"\xff\xd8\xff")
    png = data.startswith(b"\x89PNG\r\n\x1a\n")
    gif = data.startswith((b"GIF87a", b"GIF89a"))
    webp = data[:4] == b"RIFF" and data[8:12] == b"WEBP"
    return jpeg or png or gif or webp


async def store_shared_picture(item_id: uuid.UUID, picture: bytes) -> None:
    key = f"{item_id}.picture"

    async def one() -> AsyncIterator[bytes]:
        yield picture

    await get_storage().save(key, one())
    async with get_sessionmaker()() as session:
        await session.execute(update(Item).where(Item.id == item_id).values(file_key=key))
        await session.commit()


async def _saved(session: AsyncSession, user_id: uuid.UUID, url: str) -> Item | None:
    result = await session.execute(select(Item).where(Item.user_id == user_id, Item.url == url))
    return result.scalar_one_or_none()


@router.post("/file", response_model=IngestResponse, status_code=status.HTTP_202_ACCEPTED)
async def ingest_file(
    session: Annotated[AsyncSession, Depends(get_session)],
    current_user: Annotated[User, Depends(get_current_user)],
    file: Annotated[UploadFile, File(...)],
    share_text: Annotated[str | None, Form(max_length=20_000)] = None,
    idempotency_key: Annotated[str | None, Header(max_length=200)] = None,
) -> IngestResponse:
    if idempotency_key:
        existing = await _by_key(session, current_user.id, idempotency_key)
        if existing is not None:
            return IngestResponse(item=ItemSummary.model_validate(existing))

    mime = (file.content_type or "").lower()
    if mime != _PDF_MIME and mime not in _IMAGE_MIMES:
        raise HTTPException(status_code=415, detail=f"Unsupported content type: {mime!r}")
    if not file.size:
        raise HTTPException(status_code=400, detail="Empty file")
    if file.size > MAX_UPLOAD_BYTES:
        raise HTTPException(
            status_code=413,
            detail=f"Files up to {MAX_UPLOAD_BYTES // (1024 * 1024)} MB can be saved",
        )

    source = "pdf" if mime == _PDF_MIME else "image"
    ext = _MIME_TO_EXT.get(mime, "bin")
    original_name = Path(file.filename or f"upload.{ext}").name
    item_id = uuid.uuid4()
    upload_key = f"{item_id}.{ext}"

    async def chunks() -> AsyncIterator[bytes]:
        while chunk := await file.read(_CHUNK):
            yield chunk

    await get_storage().save(upload_key, chunks())
    item = Item(
        id=item_id,
        user_id=current_user.id,
        url=f"file://{item_id}/{original_name}",
        source=source,
        status="pending",
        share_text=share_text,
        title=original_name,
        idempotency_key=idempotency_key or None,
        upload_key=upload_key,
        upload_mime=mime,
    )
    session.add(item)
    try:
        await session.commit()
    except IntegrityError:
        await session.rollback()
        await get_storage().delete(upload_key)
        existing = await _by_key(session, current_user.id, idempotency_key or "")
        if existing is None:
            raise
        return IngestResponse(item=ItemSummary.model_validate(existing))
    await session.refresh(item)

    await enqueue_ingest(item.id, item.ingest_generation, upload=True)

    return IngestResponse(item=ItemSummary.model_validate(item))


async def _by_key(session: AsyncSession, user_id: uuid.UUID, key: str) -> Item | None:
    return await session.scalar(
        select(Item).where(Item.user_id == user_id, Item.idempotency_key == key)
    )
