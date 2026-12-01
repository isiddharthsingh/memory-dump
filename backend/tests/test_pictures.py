"""A save keeps its own copy of a picture whose link expires (Instagram's CDN
signs its links to stop working days later), and keep_pictures gives one to
the items saved before saves did."""

import base64
import io
import uuid
from collections.abc import Callable, Iterator
from typing import Any

import httpx
import pytest
from fastapi.testclient import TestClient
from PIL import Image
from sqlalchemy import create_engine, insert, select, update

from app import thumbnails
from app.ai import embed
from app.ai.analyze import Analysis
from app.config import get_settings
from app.db.models import EMBED_DIM, Item
from app.extractors import instagram, webpage
from app.extractors.base import ExtractedContent
from app.main import app
from app.storage import get_storage
from app.workers import ingest as ingest_worker
from app.workers import keep_pictures
from app.workers.ingest import ingest_item
from tests.conftest import Handler, signup

CDN = "https://scontent-lga3-1.cdninstagram.com/v/t51/cover.jpg?oe=6A000000"
EXPIRED = "https://scontent-lga3-1.cdninstagram.com/v/t51/old.jpg?oe=69000000"
FRESH = "https://scontent-lga3-1.cdninstagram.com/v/t51/old.jpg?oe=6B000000"


def _jpeg() -> bytes:
    out = io.BytesIO()
    Image.new("RGB", (64, 48), "red").save(out, "JPEG")
    return out.getvalue()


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
def db() -> Iterator[Any]:
    engine = create_engine(get_settings().sync_database_url)
    yield engine
    engine.dispose()


@pytest.fixture
def embedded(monkeypatch: pytest.MonkeyPatch) -> None:
    async def embed_texts(batch: list[str], input_type: str = "document") -> list[list[float]]:
        return [[0.1] * EMBED_DIM for _ in batch]

    monkeypatch.setattr(embed, "embed_texts", embed_texts)


def _item(db: Any, user_id: uuid.UUID, url: str, **values: Any) -> uuid.UUID:
    item_id = uuid.uuid4()
    with db.begin() as conn:
        conn.execute(
            insert(Item.__table__).values(
                id=item_id,
                user_id=user_id,
                url=url,
                **{"source": "instagram", "status": "pending", **values},
            )
        )
    return item_id


def _thumbnail(db: Any, item_id: uuid.UUID) -> str | None:
    with db.connect() as conn:
        return conn.scalar(select(Item.thumbnail_url).where(Item.id == item_id))


def test_only_instagrams_and_facebooks_cdn_links_expire() -> None:
    assert thumbnails.expires(CDN)
    assert thumbnails.expires("https://scontent.xx.fbcdn.net/v/cover.jpg")
    assert not thumbnails.expires("https://pbs.twimg.com/media/cover.jpg")
    assert not thumbnails.expires("https://evilcdninstagram.com/cover.jpg")


def test_a_save_keeps_a_copy_of_a_picture_whose_link_expires(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
    serve: Callable[[Handler], None],
    embedded: None,
) -> None:
    headers, user_id = account
    picture = _jpeg()
    fetched: list[str] = []

    def answer(request: httpx.Request) -> httpx.Response:
        fetched.append(str(request.url))
        if str(request.url) == EXPIRED:
            return httpx.Response(403, text="URL signature expired")
        return httpx.Response(200, content=picture, headers={"Content-Type": "image/jpeg"})

    serve(answer)
    found = {
        # A photo's page: the extractor already read the picture.
        "https://www.instagram.com/p/photo/": ExtractedContent(
            title="Photo",
            thumbnail_url=CDN,
            extra={"image_b64": base64.b64encode(picture).decode()},
        ),
        # A reel's cover comes as a link only.
        "https://www.instagram.com/reel/video/": ExtractedContent(title="Reel", thumbnail_url=CDN),
        # One that can't be fetched keeps its link, and the save goes on.
        "https://www.instagram.com/reel/gone/": ExtractedContent(
            title="Gone", thumbnail_url=EXPIRED
        ),
        # Anywhere else, the link is kept as it is.
        "https://example.com/post": ExtractedContent(
            title="Post", thumbnail_url="https://example.com/cover.png"
        ),
    }

    class Extractor:
        async def extract(self, url: str, share_text: str | None = None) -> ExtractedContent:
            return found[url]

    async def analyze(content: ExtractedContent, **_: Any) -> Analysis:
        return Analysis(content.title or "", "Kept.", [], [], [], [], [])

    monkeypatch.setattr(ingest_worker, "get_extractor", lambda source: Extractor())
    monkeypatch.setattr(ingest_worker, "analyze", analyze)
    photo, reel, gone, post = (_item(db, user_id, url) for url in found)
    run = client.portal.call  # type: ignore[union-attr]
    try:
        for item_id in (photo, reel, gone, post):
            assert run(ingest_item, {"job_try": 1}, str(item_id), 0) == "ready"
        assert _thumbnail(db, photo) == thumbnails.path(photo)
        assert _thumbnail(db, reel) == thumbnails.path(reel)
        assert _thumbnail(db, gone) == EXPIRED
        assert _thumbnail(db, post) == "https://example.com/cover.png"
        # The photo's picture wasn't fetched again.
        assert fetched == [CDN, EXPIRED]
        resp = client.get(f"/v1/items/{photo}/thumbnail", headers=headers)
        assert resp.status_code == 200, resp.text
        assert Image.open(io.BytesIO(resp.content)).format == "JPEG"
    finally:
        for item_id in (photo, reel):
            run(get_storage().delete, thumbnails.key(item_id))


def test_a_later_read_without_a_picture_it_can_keep_leaves_the_copy(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
    serve: Callable[[Handler], None],
    embedded: None,
) -> None:
    _, user_id = account
    serve(lambda _: httpx.Response(403, text="URL signature expired"))
    found = {
        # Instagram refused the page this time: no picture at all.
        "https://www.instagram.com/p/none/": ExtractedContent(title="None"),
        # Only a link it can't fetch, and base64 that isn't: the save goes on.
        "https://www.instagram.com/p/link/": ExtractedContent(
            title="Link", thumbnail_url=EXPIRED, extra={"image_b64": "abc"}
        ),
    }

    class Extractor:
        async def extract(self, url: str, share_text: str | None = None) -> ExtractedContent:
            return found[url]

    async def analyze(content: ExtractedContent, **_: Any) -> Analysis:
        return Analysis(content.title or "", "Kept.", [], [], [], [], [])

    monkeypatch.setattr(ingest_worker, "get_extractor", lambda source: Extractor())
    monkeypatch.setattr(ingest_worker, "analyze", analyze)
    none, link = (_item(db, user_id, url) for url in found)
    fresh = _item(db, user_id, "https://www.instagram.com/p/fresh/")
    found["https://www.instagram.com/p/fresh/"] = found["https://www.instagram.com/p/link/"]
    with db.begin() as conn:
        for item_id in (none, link):
            conn.execute(
                update(Item.__table__)
                .where(Item.id == item_id)
                .values(thumbnail_url=thumbnails.path(item_id))
            )
    run = client.portal.call  # type: ignore[union-attr]
    for item_id in (none, link, fresh):
        assert run(ingest_item, {"job_try": 1}, str(item_id), 0) == "ready"
    assert _thumbnail(db, none) == thumbnails.path(none)
    assert _thumbnail(db, link) == thumbnails.path(link)
    # With no copy yet, the link is better than nothing.
    assert _thumbnail(db, fresh) == EXPIRED


def test_keep_pictures_gives_earlier_saves_a_copy(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
    serve: Callable[[Handler], None],
) -> None:
    _, user_id = account
    picture = _jpeg()
    pages: list[str] = []
    page = f'<meta property="og:image" content="{FRESH}">'

    def answer(request: httpx.Request) -> httpx.Response:
        url = str(request.url)
        if url in (CDN, FRESH):
            return httpx.Response(200, content=picture, headers={"Content-Type": "image/jpeg"})
        if request.url.host == "www.instagram.com":
            pages.append(url)
            if url.endswith("/old/"):
                return httpx.Response(200, text=page)
            return httpx.Response(404)
        return httpx.Response(403, text="URL signature expired")

    serve(answer)
    # The post's page is read through the same capped client.
    monkeypatch.setattr(instagram, "public_client", webpage.public_client)
    monkeypatch.setattr(keep_pictures, "PAGE_PAUSE_S", 0)
    ready = {"status": "ready"}
    working = _item(db, user_id, "https://www.instagram.com/p/new/", thumbnail_url=CDN, **ready)
    expired = _item(db, user_id, "https://www.instagram.com/p/old/", thumbnail_url=EXPIRED, **ready)
    gone = _item(db, user_id, "https://www.instagram.com/p/gone/", thumbnail_url=EXPIRED, **ready)
    elsewhere = _item(
        db,
        user_id,
        "https://example.com/a",
        source="web",
        thumbnail_url="https://example.com/a.png",
        **ready,
    )
    run = client.portal.call  # type: ignore[union-attr]
    try:
        counts = run(keep_pictures.keep_pictures, user_id)
        assert (counts.kept, counts.skipped, counts.failed) == (2, 0, 1)
        assert _thumbnail(db, working) == thumbnails.path(working)
        # An expired link is replaced by the picture the post's page shows now.
        assert _thumbnail(db, expired) == thumbnails.path(expired)
        assert _thumbnail(db, gone) == EXPIRED
        assert _thumbnail(db, elsewhere) == "https://example.com/a.png"
        # Only posts whose link had expired had their page read.
        assert pages == ["https://www.instagram.com/p/old/", "https://www.instagram.com/p/gone/"]
        # Again: only the one still without a copy is tried.
        assert run(keep_pictures.keep_pictures, user_id).failed == 1
    finally:
        for item_id in (working, expired):
            run(get_storage().delete, thumbnails.key(item_id))
