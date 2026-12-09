import base64
import io
import uuid
from collections.abc import Callable, Iterator
from typing import Any

import httpx
import pytest
from fastapi.testclient import TestClient
from PIL import Image
from sqlalchemy import create_engine, update

from app import thumbnails
from app.ai import embed
from app.ai.analyze import Analysis
from app.api import ingest as ingest_api
from app.api.ingest import MAX_PICTURE_BYTES, store_shared_picture
from app.config import get_settings
from app.db.models import EMBED_DIM, Item
from app.extractors.base import ExtractedContent
from app.main import app
from app.storage import get_storage
from app.workers import ingest as ingest_worker
from app.workers import reconcile
from app.workers.ingest import ingest_item
from tests.conftest import Handler, Jobs, signup

POST = "https://www.reddit.com/r/pics/comments/i1/sunset"


def _reddit(request: httpx.Request) -> httpx.Response:
    if request.url.host == "www.reddit.com" and request.url.path == "/oembed":
        return httpx.Response(200, json={"title": "Sunset over the bay", "author_name": "erin"})
    return httpx.Response(403)


def _jpeg(width: int = 1600, height: int = 900, color: str = "red") -> bytes:
    out = io.BytesIO()
    Image.new("RGB", (width, height), color).save(out, "JPEG")
    return out.getvalue()


def _b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


@pytest.fixture
def client() -> Iterator[TestClient]:
    with TestClient(app) as c:
        yield c


@pytest.fixture
def auth(client: TestClient) -> Iterator[dict[str, str]]:
    headers = signup(client)
    yield headers
    client.delete("/v1/auth/me", headers=headers)


@pytest.fixture
def analyzed(monkeypatch: pytest.MonkeyPatch) -> list[ExtractedContent]:
    seen: list[ExtractedContent] = []

    async def analyze(content: ExtractedContent, **_: Any) -> Analysis:
        seen.append(content)
        return Analysis(content.title or "", "Read.", [], [], [], [], [])

    async def embed_texts(batch: list[str], input_type: str = "document") -> list[list[float]]:
        return [[0.1] * EMBED_DIM for _ in batch]

    monkeypatch.setattr(ingest_worker, "analyze", analyze)
    monkeypatch.setattr(embed, "embed_texts", embed_texts)
    return seen


def _rerun(client: TestClient, item_id: str) -> str:
    engine = create_engine(get_settings().sync_database_url)
    with engine.begin() as conn:
        generation = conn.scalar(
            update(Item)
            .where(Item.id == uuid.UUID(item_id))
            .values(status="pending", ingest_generation=Item.ingest_generation + 1)
            .returning(Item.ingest_generation)
        )
    engine.dispose()
    return str(client.portal.call(ingest_item, {"job_try": 1}, item_id, generation))


def _stored(client: TestClient, key: str) -> bool:
    try:
        client.portal.call(get_storage().read, key)
    except FileNotFoundError:
        return False
    return True


def test_a_reddit_link_shared_with_its_picture_shows_it_and_the_analysis_sees_it(
    client: TestClient,
    auth: dict[str, str],
    jobs: Jobs,
    serve: Callable[[Handler], None],
    analyzed: list[ExtractedContent],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    serve(_reddit)
    resp = client.post("/v1/ingest", json={"url": POST, "picture": _b64(_jpeg())}, headers=auth)
    assert resp.status_code == 202, resp.text
    item_id = resp.json()["item"]["id"]

    assert client.portal.call(ingest_item, {"job_try": 1}, item_id, 0) == "ready"

    item = client.get(f"/v1/items/{item_id}", headers=auth).json()
    assert item["title"] == "Sunset over the bay"
    assert item["thumbnail_url"] == f"/items/{item_id}/thumbnail"
    card = client.get(f"/v1/items/{item_id}/thumbnail", headers=auth)
    assert card.status_code == 200, card.text
    shown = Image.open(io.BytesIO(card.content))
    assert (shown.format, shown.size) == ("JPEG", (1200, 675))
    [content] = analyzed
    assert content.extra["image_mime"] == "image/jpeg"
    seen = Image.open(io.BytesIO(base64.b64decode(content.extra["image_b64"])))
    assert seen.size == (1200, 675)
    red, green, blue = seen.convert("RGB").getpixel((600, 337))
    assert red > 240 and green < 20 and blue < 20

    store = get_storage()

    class OnlyThisItem:
        async def keys_older_than(self, seconds: float) -> list[str]:
            return [k for k in await store.keys_older_than(-60) if k.startswith(item_id)]

        async def delete(self, key: str) -> None:
            await store.delete(key)

    monkeypatch.setattr(reconcile, "get_storage", OnlyThisItem)
    client.portal.call(reconcile._sweep_files)
    assert _stored(client, f"{item_id}.picture")
    assert _stored(client, thumbnails.key(uuid.UUID(item_id)))
    assert client.delete(f"/v1/items/{item_id}", headers=auth).status_code == 204
    assert not _stored(client, f"{item_id}.picture")
    assert not _stored(client, thumbnails.key(uuid.UUID(item_id)))


def test_a_picture_too_big_or_not_a_picture_is_refused(
    client: TestClient, auth: dict[str, str], jobs: Jobs
) -> None:
    too_big = b"\xff\xd8\xff" + bytes(MAX_PICTURE_BYTES)
    for picture, status, said in (
        (_b64(too_big), 413, "Pictures up to 1 MB"),
        (_b64(b"%PDF-1.7\n" + bytes(64)), 415, "JPEG, PNG, GIF or WebP"),
        ("not base64!", 422, "base64"),
    ):
        resp = client.post("/v1/ingest", json={"url": POST, "picture": picture}, headers=auth)
        assert resp.status_code == status, resp.text
        assert said in resp.text
    assert client.get("/v1/items", headers=auth).json() == []
    assert jobs == []


def test_a_share_without_a_picture_saves_as_before_and_can_be_given_one_later(
    client: TestClient,
    auth: dict[str, str],
    jobs: Jobs,
    serve: Callable[[Handler], None],
    analyzed: list[ExtractedContent],
) -> None:
    serve(_reddit)
    url = "https://www.reddit.com/r/AskHistorians/comments/t1/why_bridges"
    resp = client.post("/v1/ingest", json={"url": url}, headers=auth)
    assert resp.status_code == 202, resp.text
    item_id = resp.json()["item"]["id"]
    assert jobs == [("ingest_item", item_id, {"generation": 0, "_job_id": f"ingest:{item_id}:0"})]

    assert client.portal.call(ingest_item, {"job_try": 1}, item_id, 0) == "ready"
    assert client.get(f"/v1/items/{item_id}", headers=auth).json()["thumbnail_url"] is None
    assert "image_b64" not in analyzed[0].extra

    client.portal.call(store_shared_picture, uuid.UUID(item_id), _jpeg(800, 600, "blue"))
    assert _rerun(client, item_id) == "ready"
    item = client.get(f"/v1/items/{item_id}", headers=auth).json()
    assert item["thumbnail_url"] == f"/items/{item_id}/thumbnail"
    assert "image_b64" in analyzed[1].extra
    card = client.get(f"/v1/items/{item_id}/thumbnail", headers=auth)
    assert Image.open(io.BytesIO(card.content)).size == (800, 600)

    assert _rerun(client, item_id) == "ready"
    assert "image_b64" in analyzed[2].extra
    assert client.delete(f"/v1/items/{item_id}", headers=auth).status_code == 204
    assert not _stored(client, f"{item_id}.picture")


def test_a_page_with_a_picture_of_its_own_keeps_it(
    client: TestClient,
    auth: dict[str, str],
    jobs: Jobs,
    monkeypatch: pytest.MonkeyPatch,
    analyzed: list[ExtractedContent],
) -> None:
    cover = "https://example.com/cover.png"

    class Extractor:
        async def extract(self, url: str, share_text: str | None = None) -> ExtractedContent:
            return ExtractedContent(title="Post", thumbnail_url=cover)

    monkeypatch.setattr(ingest_worker, "get_extractor", lambda source: Extractor())
    url = "https://example.com/post"
    resp = client.post("/v1/ingest", json={"url": url, "picture": _b64(_jpeg())}, headers=auth)
    item_id = resp.json()["item"]["id"]

    assert client.portal.call(ingest_item, {"job_try": 1}, item_id, 0) == "ready"
    assert client.get(f"/v1/items/{item_id}", headers=auth).json()["thumbnail_url"] == cover
    assert "image_b64" not in analyzed[0].extra
    assert client.delete(f"/v1/items/{item_id}", headers=auth).status_code == 204
    assert not _stored(client, f"{item_id}.picture")


def test_a_link_still_saves_when_its_picture_cant_be_kept(
    client: TestClient, auth: dict[str, str], jobs: Jobs, monkeypatch: pytest.MonkeyPatch
) -> None:
    class Down:
        async def save(self, key: str, chunks: Any) -> None:
            raise ConnectionError("storage is down")

    monkeypatch.setattr(ingest_api, "get_storage", Down)
    resp = client.post("/v1/ingest", json={"url": POST, "picture": _b64(_jpeg())}, headers=auth)
    assert resp.status_code == 202, resp.text
    item_id = resp.json()["item"]["id"]
    assert jobs == [("ingest_item", item_id, {"generation": 0, "_job_id": f"ingest:{item_id}:0"})]


def test_sharing_a_saved_link_again_with_a_picture_gives_its_card_the_picture(
    client: TestClient,
    auth: dict[str, str],
    jobs: Jobs,
    serve: Callable[[Handler], None],
    analyzed: list[ExtractedContent],
) -> None:
    serve(_reddit)
    first = client.post("/v1/ingest", json={"url": POST}, headers=auth)
    item_id = first.json()["item"]["id"]
    assert client.portal.call(ingest_item, {"job_try": 1}, item_id, 0) == "ready"

    again = client.post("/v1/ingest", json={"url": POST, "picture": _b64(_jpeg())}, headers=auth)
    assert again.status_code == 202, again.text
    assert again.json()["item"]["id"] == item_id
    assert jobs[-1] == ("ingest_item", item_id, {"generation": 1, "_job_id": f"ingest:{item_id}:1"})
    assert client.portal.call(ingest_item, {"job_try": 1}, item_id, 1) == "ready"
    item = client.get(f"/v1/items/{item_id}", headers=auth).json()
    assert item["thumbnail_url"] == f"/items/{item_id}/thumbnail"
    assert "image_b64" in analyzed[-1].extra

    queued = len(jobs)
    third = client.post("/v1/ingest", json={"url": POST, "picture": _b64(_jpeg())}, headers=auth)
    assert third.status_code == 202
    assert len(jobs) == queued
    assert client.delete(f"/v1/items/{item_id}", headers=auth).status_code == 204
