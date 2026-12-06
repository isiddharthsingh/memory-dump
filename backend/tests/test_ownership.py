import uuid
from collections.abc import Iterator

import pytest
from fastapi.testclient import TestClient

from app.main import app
from tests.conftest import signup, unique_email


@pytest.fixture
def two_users(client: TestClient) -> tuple[dict, dict]:
    a = signup(client, unique_email("own"))
    b = signup(client, unique_email("own"))
    yield a, b
    client.delete("/v1/auth/me", headers=a)
    client.delete("/v1/auth/me", headers=b)


@pytest.fixture
def client() -> Iterator[TestClient]:
    with TestClient(app) as c:
        yield c


def _ingest(client: TestClient, auth: dict[str, str], url: str) -> str:
    resp = client.post("/v1/ingest", json={"url": url}, headers=auth)
    assert resp.status_code == 202, resp.text
    return resp.json()["item"]["id"]


def test_list_items_is_user_scoped(client: TestClient, two_users: tuple[dict, dict]) -> None:
    a, b = two_users
    a_item = _ingest(client, a, "https://example.com/a-only")
    b_item = _ingest(client, b, "https://example.com/b-only")

    a_list = client.get("/v1/items", headers=a).json()
    a_ids = {it["id"] for it in a_list}
    assert a_item in a_ids
    assert b_item not in a_ids

    b_list = client.get("/v1/items", headers=b).json()
    b_ids = {it["id"] for it in b_list}
    assert b_item in b_ids
    assert a_item not in b_ids


def test_get_item_404s_across_users(client: TestClient, two_users: tuple[dict, dict]) -> None:
    a, b = two_users
    a_item = _ingest(client, a, "https://example.com/a-private")
    assert client.get(f"/v1/items/{a_item}", headers=b).status_code == 404


def test_retry_404s_across_users(client: TestClient, two_users: tuple[dict, dict]) -> None:
    a, b = two_users
    a_item = _ingest(client, a, "https://example.com/retry-only")
    assert client.post(f"/v1/items/{a_item}/retry", headers=b).status_code == 404


def test_retry_rejects_file_uploads(client: TestClient, two_users: tuple[dict, dict]) -> None:
    a, _ = two_users
    png = bytes.fromhex(
        "89504e470d0a1a0a0000000d4948445200000001000000010806000000"
        "1f15c4890000000d49444154789c6360000002000154a24f5d0000000049454e44ae426082"
    )
    resp = client.post(
        "/v1/ingest/file",
        files={"file": ("note.png", png, "image/png")},
        headers=a,
    )
    assert resp.status_code == 202, resp.text
    item_id = resp.json()["item"]["id"]
    retry = client.post(f"/v1/items/{item_id}/retry", headers=a)
    assert retry.status_code == 409
    assert "share" in retry.json()["detail"].lower()


def test_delete_404s_across_users(client: TestClient, two_users: tuple[dict, dict]) -> None:
    a, b = two_users
    a_item = _ingest(client, a, "https://example.com/delete-only")
    assert client.delete(f"/v1/items/{a_item}", headers=b).status_code == 404
    assert client.get(f"/v1/items/{a_item}", headers=a).status_code == 200


def test_same_url_allowed_for_two_users(client: TestClient, two_users: tuple[dict, dict]) -> None:
    a, b = two_users
    shared_url = f"https://example.com/shared/{uuid.uuid4().hex[:8]}"
    a_item = _ingest(client, a, shared_url)
    b_item = _ingest(client, b, shared_url)
    assert a_item != b_item


def test_tags_aggregation_is_user_scoped(client: TestClient, two_users: tuple[dict, dict]) -> None:
    a, b = two_users
    a_tags = client.get("/v1/items/tags", headers=a).json()
    b_tags = client.get("/v1/items/tags", headers=b).json()
    assert a_tags == {"tags": []}
    assert b_tags == {"tags": []}


def test_wiki_list_is_user_scoped(client: TestClient, two_users: tuple[dict, dict]) -> None:
    a, b = two_users
    assert client.get("/v1/wiki", headers=a).json() == []
    assert client.get("/v1/wiki", headers=b).json() == []
