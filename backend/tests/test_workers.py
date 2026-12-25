import asyncio
import io
import uuid
from collections.abc import AsyncIterator, Iterator
from datetime import UTC, datetime, timedelta
from typing import Any

import httpx
import pytest
from arq import Retry
from fastapi.testclient import TestClient
from PIL import Image
from sqlalchemy import create_engine, delete, func, insert, select, update

from app import thumbnails
from app.ai import retrieval
from app.ai.analyze import Analysis
from app.ai.providers import VisionResult
from app.ai.synthesize import PatchedPage, ProposedSlugs
from app.config import get_settings
from app.db.models import (
    EMBED_DIM,
    Item,
    ItemChunk,
    ItemTombstone,
    TopicPage,
    TopicPageChunk,
    User,
)
from app.db.session import get_sessionmaker
from app.errors import ProviderUnavailable, Refused
from app.extractors.base import ExtractedContent
from app.main import app
from app.storage import get_storage
from app.workers import compact as compact_worker
from app.workers import ingest as ingest_worker
from app.workers import reconcile
from app.workers import synthesize as synthesize_worker
from app.workers.compact import compact_user
from app.workers.digest import digest_user, weekly_digest
from app.workers.ingest import ingest_file, ingest_item
from app.workers.jobs import only_job
from app.workers.reconcile import requeue_stuck
from app.workers.synthesize import synthesize_topics
from tests.conftest import Jobs, signup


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


def _item(db: Any, user_id: uuid.UUID, **values: Any) -> uuid.UUID:
    item_id = values.pop("id", uuid.uuid4())
    with db.begin() as conn:
        conn.execute(
            insert(Item.__table__).values(
                id=item_id,
                user_id=user_id,
                url=f"https://example.com/{item_id}",
                **{"source": "web", "status": "pending", **values},
            )
        )
    return item_id


def _row(db: Any, item_id: uuid.UUID) -> Any:
    with db.connect() as conn:
        return conn.execute(select(Item.__table__).where(Item.id == item_id)).one()


def _ago(**delta: float) -> Any:
    return func.now() - timedelta(**delta)


class _Extractor:
    def __init__(self, extract: Any) -> None:
        self.extract = extract


def test_an_ingest_overtaken_by_a_newer_request_writes_nothing(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    item_id = _item(db, user_id)

    async def extract(url: str, share_text: str | None = None) -> ExtractedContent:
        with db.begin() as conn:
            conn.execute(
                update(Item.__table__).where(Item.id == item_id).values(ingest_generation=1)
            )
        return ExtractedContent(title="Old note's page", raw_text="Body")

    async def analyze(*_: Any, **__: Any) -> Analysis:
        return Analysis("Title", "Summary", [], [], [], [], [])

    async def embed_chunks(chunks: list[str], context: str | None) -> list[list[float]]:
        return [[0.1] * EMBED_DIM for _ in chunks]

    monkeypatch.setattr(ingest_worker, "get_extractor", lambda _: _Extractor(extract))
    monkeypatch.setattr(ingest_worker, "analyze", analyze)
    monkeypatch.setattr(ingest_worker, "embed_chunks", embed_chunks)

    run = client.portal.call
    assert run(ingest_item, {"job_try": 1}, str(item_id), 0) == "superseded"
    row = _row(db, item_id)
    assert (row.status, row.title, row.ingest_generation) == ("processing", None, 1)
    with db.connect() as conn:
        assert conn.scalar(select(func.count()).where(ItemChunk.item_id == item_id)) == 0
    assert run(ingest_item, {"job_try": 1}, str(item_id), 0) == "skipped"


def test_a_site_failure_retries_then_fails_on_the_last_try(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    item_id = _item(db, user_id)

    async def extract(url: str, share_text: str | None = None) -> ExtractedContent:
        raise httpx.ConnectError("site is down")

    monkeypatch.setattr(ingest_worker, "get_extractor", lambda _: _Extractor(extract))
    run = client.portal.call
    with pytest.raises(Retry):
        run(ingest_item, {"job_try": 1}, str(item_id), 0)
    row = _row(db, item_id)
    assert (row.status, row.error) == ("pending", "retrying: ConnectError")

    assert run(ingest_item, {"job_try": 3}, str(item_id), 0) == "failed"
    row = _row(db, item_id)
    assert row.status == "failed"
    assert row.error.startswith("ConnectError")


def test_text_on_a_videos_frames_is_saved_with_it_and_found_by_search(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    item_id = _item(db, user_id, source="instagram")

    async def extract(url: str, share_text: str | None = None) -> ExtractedContent:
        return ExtractedContent(raw_text="Transcript:\nSomebody used proofs.", frames=["AAAA"])

    async def analyze(*_: Any, **__: Any) -> Analysis:
        return Analysis("Title", "Summary", [], [], [], [], [], on_screen="@hargup PR #153")

    async def embed_chunks(chunks: list[str], context: str | None) -> list[list[float]]:
        return [[0.1] * EMBED_DIM for _ in chunks]

    monkeypatch.setattr(ingest_worker, "get_extractor", lambda _: _Extractor(extract))
    monkeypatch.setattr(ingest_worker, "analyze", analyze)
    monkeypatch.setattr(ingest_worker, "embed_chunks", embed_chunks)

    run = client.portal.call
    assert run(ingest_item, {"job_try": 1}, str(item_id), 0) == "ready"
    assert _row(db, item_id).raw_text == (
        "Transcript:\nSomebody used proofs.\n\nOn screen:\n@hargup PR #153"
    )
    with db.connect() as conn:
        chunks = conn.scalars(select(ItemChunk.text).where(ItemChunk.item_id == item_id)).all()
    assert any("@hargup" in chunk for chunk in chunks)


def test_the_reconciler_puts_back_lost_jobs_and_fails_stuck_ones(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any, jobs: Jobs
) -> None:
    _, user_id = account
    lost = _item(db, user_id, ingest_generation=2, updated_at=_ago(minutes=20))
    fresh = _item(db, user_id)
    stuck = _item(db, user_id, status="processing", updated_at=_ago(minutes=30))
    unsynthesized = _item(
        db,
        user_id,
        status="ready",
        wiki_status="pending",
        ingest_generation=1,
        updated_at=_ago(hours=1),
    )
    old_tombstone = uuid.uuid4()
    with db.begin() as conn:
        conn.execute(
            insert(ItemTombstone.__table__).values(
                item_id=old_tombstone,
                user_id=user_id,
                created_at=_ago(days=60),
                deleted_at=_ago(days=40),
            )
        )

    client.portal.call(requeue_stuck, {})
    assert ("ingest_item", str(lost), {"generation": 2, "_job_id": f"ingest:{lost}:2"}) in jobs
    assert (
        "synthesize_topics",
        str(unsynthesized),
        {"_job_id": f"synthesize:{unsynthesized}:1"},
    ) in jobs
    assert not [job for job in jobs if job[1] == str(fresh)]
    row = _row(db, stuck)
    assert row.status == "failed"
    assert row.error.startswith("TimeoutError")
    with db.connect() as conn:
        assert (
            conn.scalar(select(ItemTombstone.item_id).where(ItemTombstone.item_id == old_tombstone))
            is None
        )


@pytest.fixture
def embed(monkeypatch: pytest.MonkeyPatch) -> None:
    async def embed_page_chunks(body: str, title: str) -> list[tuple[str, list[float]]]:
        return [(body, [0.1] * EMBED_DIM)]

    monkeypatch.setattr(synthesize_worker, "embed_page_chunks", embed_page_chunks)
    monkeypatch.setattr(compact_worker, "embed_page_chunks", embed_page_chunks)


def _page(
    db: Any, user_id: uuid.UUID, slug: str, body: str, sources: list[uuid.UUID] | None
) -> None:
    with db.begin() as conn:
        conn.execute(
            insert(TopicPage.__table__).values(
                user_id=user_id,
                slug=slug,
                title=slug,
                body_md=body,
                source_item_ids=sources,
                version=1,
            )
        )


def test_synthesis_drafts_a_page_again_when_another_job_changed_it(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    embed: None,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    auth, user_id = account
    item_id = _item(db, user_id, status="ready", title="Rust notes", wiki_status="pending")
    earlier = uuid.uuid4()
    _page(db, user_id, "rust", "Old.", [earlier])
    drafted_from: list[str] = []

    async def propose_slugs(**_: Any) -> ProposedSlugs:
        return ProposedSlugs(slugs=["rust"])

    async def patch_page(**kwargs: Any) -> PatchedPage:
        drafted_from.append(kwargs["existing_body"])
        if len(drafted_from) == 1:
            with db.begin() as conn:
                conn.execute(
                    update(TopicPage.__table__)
                    .where(TopicPage.user_id == user_id, TopicPage.slug == "rust")
                    .values(body_md="Changed.", version=2)
                )
        body = f"{kwargs['existing_body']} New [item:{item_id}]."
        return PatchedPage(slug="rust", title="Rust", body_md=body, backlinks=[])

    monkeypatch.setattr(synthesize_worker, "propose_slugs", propose_slugs)
    monkeypatch.setattr(synthesize_worker, "patch_page", patch_page)

    assert client.portal.call(synthesize_topics, {}, str(item_id)) == "ok:rust"
    assert drafted_from == ["Old.", "Changed."]
    page = client.get("/v1/wiki/rust", headers=auth).json()
    assert page["body_md"] == f"Changed. New [item:{item_id}]."
    assert page["version"] == 3
    assert page["source_item_ids"] == [str(earlier), str(item_id)]
    assert _row(db, item_id).wiki_status == "done"


def test_synthesis_drafts_again_when_the_page_was_replaced_by_one_of_the_same_version(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    embed: None,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    auth, user_id = account
    item_id = _item(db, user_id, status="ready", title="Rust notes", wiki_status="pending")
    earlier, other = uuid.uuid4(), uuid.uuid4()
    _page(db, user_id, "rust", "Old.", [earlier])
    drafted_from: list[str] = []

    async def propose_slugs(**_: Any) -> ProposedSlugs:
        return ProposedSlugs(slugs=["rust"])

    async def patch_page(**kwargs: Any) -> PatchedPage:
        drafted_from.append(kwargs["existing_body"])
        if len(drafted_from) == 1:
            with db.begin() as conn:
                conn.execute(
                    delete(TopicPage.__table__).where(
                        TopicPage.user_id == user_id, TopicPage.slug == "rust"
                    )
                )
            _page(db, user_id, "rust", "Replaced.", [other])
        body = f"{kwargs['existing_body']} New [item:{item_id}]."
        return PatchedPage(slug="rust", title="Rust", body_md=body, backlinks=[])

    monkeypatch.setattr(synthesize_worker, "propose_slugs", propose_slugs)
    monkeypatch.setattr(synthesize_worker, "patch_page", patch_page)

    assert client.portal.call(synthesize_topics, {}, str(item_id)) == "ok:rust"
    assert drafted_from == ["Old.", "Replaced."]
    page = client.get("/v1/wiki/rust", headers=auth).json()
    assert page["body_md"] == f"Replaced. New [item:{item_id}]."
    assert page["source_item_ids"] == [str(other), str(item_id)]


def _pages(client: TestClient, auth: dict[str, str], slugs: list[str]) -> list[tuple[str, int]]:
    pages = [client.get(f"/v1/wiki/{slug}", headers=auth).json() for slug in slugs]
    return [(p["body_md"], p["version"]) for p in pages]


def _wiki_save(db: Any, user_id: uuid.UUID, slugs: list[str]) -> uuid.UUID:
    for slug in slugs:
        _page(db, user_id, slug, "Old.", [])
    return _item(db, user_id, status="ready", title=" ".join(slugs), wiki_status="pending")


async def _slugs_in_title(**kwargs: Any) -> ProposedSlugs:
    return ProposedSlugs(slugs=kwargs["item_title"].split())


def _patched(kwargs: dict[str, Any]) -> PatchedPage:
    body = f"{kwargs['existing_body']} New [item:{kwargs['item_id']}]."
    return PatchedPage(kwargs["slug"], kwargs["slug"], body, [])


@pytest.fixture
def no_head_start(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(synthesize_worker, "HEAD_START_S", 0)
    monkeypatch.setattr(synthesize_worker, "propose_slugs", _slugs_in_title)


def test_the_only_save_has_two_pages_drafted_at_a_time(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    embed: None,
    no_head_start: None,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    auth, user_id = account
    slugs = ["rust", "async", "tokio"]
    item_id = _wiki_save(db, user_id, slugs)
    started: list[str] = []
    running = most = 0
    two = asyncio.Event()

    async def patch_page(**kwargs: Any) -> PatchedPage:
        nonlocal running, most
        started.append(kwargs["slug"])
        running += 1
        most = max(most, running)
        if running == 2:
            two.set()
        await asyncio.wait_for(two.wait(), 5)
        await asyncio.sleep(0.05)
        running -= 1
        return _patched(kwargs)

    monkeypatch.setattr(synthesize_worker, "patch_page", patch_page)

    assert client.portal.call(synthesize_topics, {}, str(item_id)) == "ok:rust,async,tokio"
    assert started == slugs
    assert most == 2
    assert _pages(client, auth, slugs) == [(f"Old. New [item:{item_id}].", 2)] * 3


def test_saves_synthesized_together_draft_one_page_each(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    embed: None,
    no_head_start: None,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    item_ids = [_wiki_save(db, user_id, [f"rust-{i}", f"async-{i}"]) for i in range(4)]
    running = most = 0

    async def patch_page(**kwargs: Any) -> PatchedPage:
        nonlocal running, most
        running += 1
        most = max(most, running)
        await asyncio.sleep(0.1)
        running -= 1
        return _patched(kwargs)

    async def together() -> list[str]:
        return await asyncio.gather(*(synthesize_topics({}, str(i)) for i in item_ids))

    monkeypatch.setattr(synthesize_worker, "patch_page", patch_page)

    results = client.portal.call(together)
    assert results == [f"ok:rust-{i},async-{i}" for i in range(4)]
    assert most == 4


def test_a_page_that_fails_ahead_of_its_turn_is_drafted_in_its_turn(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    embed: None,
    no_head_start: None,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    auth, user_id = account
    slugs = ["rust", "async"]
    item_id = _wiki_save(db, user_id, slugs)
    asked: list[str] = []
    failed = asyncio.Event()

    async def patch_page(**kwargs: Any) -> PatchedPage:
        asked.append(kwargs["slug"])
        if asked == ["rust", "async"]:
            failed.set()
            raise ProviderUnavailable("anthropic", 1)
        await asyncio.wait_for(failed.wait(), 5)
        return _patched(kwargs)

    monkeypatch.setattr(synthesize_worker, "patch_page", patch_page)

    assert client.portal.call(synthesize_topics, {}, str(item_id)) == "ok:rust,async"
    assert asked == ["rust", "async", "async"]
    assert _pages(client, auth, slugs) == [(f"Old. New [item:{item_id}].", 2)] * 2


@pytest.mark.parametrize(("job_try", "head_start_s"), [(2, 0), (1, 60)])
def test_a_save_tried_again_or_in_its_head_start_has_one_page_drafted_at_a_time(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    embed: None,
    no_head_start: None,
    monkeypatch: pytest.MonkeyPatch,
    job_try: int,
    head_start_s: int,
) -> None:
    _, user_id = account
    item_id = _wiki_save(db, user_id, ["rust", "async", "tokio"])
    running = most = 0

    async def patch_page(**kwargs: Any) -> PatchedPage:
        nonlocal running, most
        running += 1
        most = max(most, running)
        await asyncio.sleep(0.1)
        running -= 1
        return _patched(kwargs)

    monkeypatch.setattr(synthesize_worker, "HEAD_START_S", head_start_s)
    monkeypatch.setattr(synthesize_worker, "patch_page", patch_page)

    outcome = client.portal.call(synthesize_topics, {"job_try": job_try}, str(item_id))
    assert outcome == "ok:rust,async,tokio"
    assert most == 1


@pytest.mark.parametrize("slugs", [["rust"], ["rust", "async"]])
def test_keys_are_looked_up_only_for_a_second_page_and_a_failed_lookup_is_logged(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    embed: None,
    no_head_start: None,
    monkeypatch: pytest.MonkeyPatch,
    slugs: list[str],
) -> None:
    _, user_id = account
    item_id = _wiki_save(db, user_id, slugs)
    logged: list[str] = []

    async def on_any_own_key() -> bool:
        raise RuntimeError("no connection")

    async def patch_page(**kwargs: Any) -> PatchedPage:
        await asyncio.sleep(0.1)
        return _patched(kwargs)

    monkeypatch.setattr(synthesize_worker.routing, "on_any_own_key", on_any_own_key)
    monkeypatch.setattr(synthesize_worker, "patch_page", patch_page)
    monkeypatch.setattr(
        synthesize_worker.log, "warning", lambda message, *args: logged.append(message % args)
    )

    outcome = client.portal.call(synthesize_topics, {}, str(item_id))
    assert outcome == f"ok:{','.join(slugs)}"
    failed = "synthesize: no page was drafted ahead: RuntimeError('no connection')"
    assert logged == ([failed] if len(slugs) > 1 else [])


@pytest.mark.parametrize("error", [ProviderUnavailable("anthropic", 1), Refused("cyber")])
def test_a_failed_page_stops_the_one_being_drafted_ahead(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    embed: None,
    no_head_start: None,
    monkeypatch: pytest.MonkeyPatch,
    error: Exception,
) -> None:
    auth, user_id = account
    slugs = ["rust", "async", "tokio"]
    item_id = _wiki_save(db, user_id, slugs)
    events: list[str] = []
    down = True
    ahead = asyncio.Event()

    async def patch_page(**kwargs: Any) -> PatchedPage:
        slug = kwargs["slug"]
        if down and slug == "rust":
            await asyncio.wait_for(ahead.wait(), 5)
            raise error
        if down:
            events.append(slug)
            ahead.set()
            try:
                await asyncio.sleep(30)
            finally:
                events.append(f"{slug} stopped")
        return _patched(kwargs)

    monkeypatch.setattr(synthesize_worker, "patch_page", patch_page)

    transient = isinstance(error, ProviderUnavailable)
    if transient:
        with pytest.raises(Retry):
            client.portal.call(synthesize_topics, {"job_try": 1}, str(item_id))
    else:
        assert client.portal.call(synthesize_topics, {"job_try": 1}, str(item_id)) == "failed"
    assert events == ["async", "async stopped"]
    assert _pages(client, auth, slugs) == [("Old.", 1)] * 3
    assert _row(db, item_id).wiki_status == ("pending" if transient else "failed")

    down = False
    again = client.portal.call(synthesize_topics, {"job_try": 2}, str(item_id))
    assert again == "ok:rust,async,tokio"
    assert _pages(client, auth, slugs) == [(f"Old. New [item:{item_id}].", 2)] * 3


def test_a_refused_page_fails_the_save_though_another_page_was_only_busy(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    embed: None,
    no_head_start: None,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    item_id = _wiki_save(db, user_id, ["rust", "async"])
    busy = asyncio.Event()

    async def patch_page(**kwargs: Any) -> PatchedPage:
        if kwargs["slug"] == "async":
            busy.set()
            raise ProviderUnavailable("anthropic", 1)
        await asyncio.wait_for(busy.wait(), 5)
        raise Refused("cyber")

    monkeypatch.setattr(synthesize_worker, "patch_page", patch_page)

    assert client.portal.call(synthesize_topics, {"job_try": 1}, str(item_id)) == "failed"
    assert _row(db, item_id).wiki_status == "failed"


def test_a_stopped_save_stops_both_pages_and_is_no_longer_counted(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    embed: None,
    no_head_start: None,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    item_id = _wiki_save(db, user_id, ["rust", "async"])
    running: set[str] = set()
    two = asyncio.Event()

    async def patch_page(**kwargs: Any) -> PatchedPage:
        running.add(kwargs["slug"])
        if len(running) == 2:
            two.set()
        try:
            await asyncio.sleep(30)
        finally:
            running.remove(kwargs["slug"])
        return _patched(kwargs)

    async def stop() -> tuple[bool, bool]:
        save = asyncio.create_task(synthesize_topics({}, str(item_id)))
        await asyncio.wait_for(two.wait(), 5)
        counted = only_job()
        save.cancel()
        await asyncio.wait([save])
        assert save.cancelled()
        return counted, only_job()

    monkeypatch.setattr(synthesize_worker, "patch_page", patch_page)

    assert client.portal.call(stop) == (True, False)
    assert not running


@pytest.mark.parametrize("slugs", [[], ["rust", "async"]])
def test_a_save_with_no_page_to_write_needs_no_provider(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
    slugs: list[str],
) -> None:
    _, user_id = account
    item_id = _item(db, user_id, status="ready", title="Rust notes", wiki_status="pending")

    async def propose_slugs(**_: Any) -> ProposedSlugs:
        with db.begin() as conn:
            conn.execute(
                update(User.__table__).where(User.id == user_id).values(ai_consent_at=None)
            )
        return ProposedSlugs(slugs=slugs)

    monkeypatch.setattr(synthesize_worker, "propose_slugs", propose_slugs)

    outcome = client.portal.call(synthesize_topics, {"job_try": 1}, str(item_id))
    assert outcome == ("held:rust,async" if slugs else "no_slugs")
    row = _row(db, item_id)
    assert (row.wiki_status, row.held_topics) == ("done", slugs or None)


def test_compaction_merges_duplicates_and_queues_forgotten_items(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    embed: None,
    jobs: Jobs,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    auth, user_id = account
    x = _item(db, user_id, status="ready")
    y = _item(db, user_id, status="ready")
    gone = uuid.uuid4()
    _page(db, user_id, "rust-async", f"A [item:{x}]. See [[async-rust]].", [x])
    _page(db, user_id, "async-rust", f"B [item:{y}].", [y])
    _page(db, user_id, "cooking", f"C [item:{x}], with [[async-rust]].", [x])
    _page(db, user_id, "cites-a-deleted-item", f"D [item:{gone}].", [gone])
    with db.begin() as conn:
        cooking = conn.execute(
            select(TopicPage.id, TopicPage.updated_at).where(
                TopicPage.user_id == user_id, TopicPage.slug == "cooking"
            )
        ).one()
        conn.execute(
            insert(TopicPageChunk.__table__).values(
                topic_page_id=cooking.id,
                user_id=user_id,
                ord=0,
                text=f"C [item:{x}], with [[async-rust]].",
                embedding=[0.0] * EMBED_DIM,
            )
        )

    async def claude_json(**_: Any) -> dict[str, Any]:
        return {"merges": [{"keep": "rust-async", "absorb": ["async-rust"]}]}

    monkeypatch.setattr(compact_worker, "claude_json", claude_json)
    result = client.portal.call(compact_user, {}, str(user_id))
    assert result == "forgets:1,merged:1"
    assert jobs == [("forget_item", str(user_id), str(gone), {"_job_id": f"forget:{gone}"})]
    slugs = {p["slug"] for p in client.get("/v1/wiki", headers=auth).json()}
    assert slugs == {"rust-async", "cooking", "cites-a-deleted-item"}
    kept = client.get("/v1/wiki/rust-async", headers=auth).json()
    assert kept["body_md"] == (
        f"A [item:{x}]. See [[rust-async]].\n\n## Merged from async-rust\n\nB [item:{y}]."
    )
    assert kept["source_item_ids"] == [str(x), str(y)]
    assert kept["version"] == 2
    linker = client.get("/v1/wiki/cooking", headers=auth).json()
    assert linker["body_md"] == f"C [item:{x}], with [[rust-async]]."
    assert (linker["backlinks"], linker["version"]) == (["rust-async"], 2)
    with db.connect() as conn:
        assert (
            conn.execute(
                select(TopicPage.updated_at).where(TopicPage.id == cooking.id)
            ).scalar_one()
            == cooking.updated_at
        )
        assert conn.execute(
            select(TopicPageChunk.text).where(TopicPageChunk.topic_page_id == cooking.id)
        ).scalars().all() == [linker["body_md"]]


def test_the_weekly_digest_queues_one_job_per_user_per_week(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], jobs: Jobs
) -> None:
    _, user_id = account
    client.portal.call(weekly_digest, {})
    year, week, _ = datetime.now(UTC).isocalendar()
    assert (
        "digest_user",
        str(user_id),
        {"_job_id": f"digest:{user_id}:{year}-W{week:02d}"},
    ) in jobs


def test_keyword_and_vector_search_find_the_users_chunks(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    _, user_id = account
    item_id = _item(db, user_id, status="ready", title="Zanzibar cloves")
    with db.begin() as conn:
        conn.execute(
            insert(ItemChunk.__table__).values(
                id=uuid.uuid4(),
                item_id=item_id,
                user_id=user_id,
                ord=0,
                text="Notes on the spice trade",
                embedding=[0.1] * EMBED_DIM,
            )
        )

    async def search() -> tuple[list[Any], list[Any], list[Any], list[Any]]:
        async with get_sessionmaker()() as session:
            by_chunk = await retrieval._lexical_search(session, "spice", 10, user_id)
            by_item = await retrieval._lexical_search(session, "zanzibar", 10, user_id)
            nothing = await retrieval._lexical_search(session, "volcano", 10, user_id)
            dense = await retrieval._dense_search(session, [0.1] * EMBED_DIM, 10, user_id)
            return by_chunk, by_item, nothing, dense

    by_chunk, by_item, nothing, dense = client.portal.call(search)
    assert [c.parent_id for c in by_chunk] == [item_id]
    assert [c.parent_id for c in by_item] == [item_id]
    assert nothing == []
    assert [c.parent_id for c in dense] == [item_id]


def test_a_users_digest_counts_the_weeks_saves(
    client: TestClient, account: tuple[dict[str, str], uuid.UUID], db: Any
) -> None:
    _, user_id = account
    run = client.portal.call
    assert run(digest_user, {}, str(user_id)) == "nothing"
    _item(db, user_id, status="ready", title="Saved this week")
    assert run(digest_user, {}, str(user_id)) == "devices:0"


def test_a_superseded_upload_job_leaves_the_file_to_the_newer_one(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    key = f"{uuid.uuid4()}.pdf"
    item_id = _item(db, user_id, source="pdf", upload_key=key, upload_mime="application/pdf")

    async def chunks() -> AsyncIterator[bytes]:
        yield b"%PDF-1.4"

    class Vision:
        async def analyze_pdf(self, data: bytes, filename: str) -> None:
            with db.begin() as conn:
                conn.execute(
                    update(Item.__table__).where(Item.id == item_id).values(ingest_generation=1)
                )
            raise ValueError("not a PDF Claude can read")

    monkeypatch.setattr(ingest_worker, "get_vision_provider", Vision)
    run = client.portal.call
    run(get_storage().save, key, chunks())
    try:
        assert run(ingest_file, {"job_try": 1}, str(item_id), 0) == "superseded"
        assert run(get_storage().read, key) == b"%PDF-1.4"
        assert _row(db, item_id).status == "processing"
    finally:
        run(get_storage().delete, key)


def test_an_upload_is_kept_with_a_thumbnail_only_its_owner_sees_until_deleted(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
    jobs: Jobs,
) -> None:
    headers, user_id = account
    item_id = uuid.uuid4()
    key = f"{item_id}.png"
    _item(
        db,
        user_id,
        id=item_id,
        source="image",
        title="shot.png",
        upload_key=key,
        upload_mime="image/png",
    )
    png = io.BytesIO()
    Image.new("RGB", (2400, 1600), "navy").save(png, "PNG")

    async def chunks() -> AsyncIterator[bytes]:
        yield png.getvalue()

    class Vision:
        async def analyze_image(self, data: bytes, mime_type: str) -> VisionResult:
            return VisionResult(Analysis("A navy square", "Navy.", [], [], [], [], []), "")

    async def embed_chunks(chunks: list[str], context: str | None) -> list[list[float]]:
        return [[0.1] * EMBED_DIM for _ in chunks]

    monkeypatch.setattr(ingest_worker, "get_vision_provider", Vision)
    monkeypatch.setattr(ingest_worker, "embed_chunks", embed_chunks)
    run = client.portal.call
    store = get_storage()
    run(store.save, key, chunks())
    try:
        assert run(ingest_file, {"job_try": 1}, str(item_id), 0) == "ready"
        row = _row(db, item_id)
        assert (row.status, row.upload_key, row.file_key) == ("ready", None, key)
        assert row.thumbnail_url == f"/items/{item_id}/thumbnail"
        assert run(store.read, key) == png.getvalue()

        resp = client.get(f"/v1{row.thumbnail_url}", headers=headers)
        assert resp.status_code == 200, resp.text
        assert resp.headers["content-type"] == "image/jpeg"
        assert Image.open(io.BytesIO(resp.content)).size == (1200, 800)
        stranger = signup(client)
        try:
            assert client.get(f"/v1{row.thumbnail_url}", headers=stranger).status_code == 404
        finally:
            client.delete("/v1/auth/me", headers=stranger)

        assert client.delete(f"/v1/items/{item_id}", headers=headers).status_code == 204
        for gone in (key, thumbnails.key(item_id)):
            with pytest.raises(FileNotFoundError):
                run(store.read, gone)
    finally:
        run(store.delete, key)
        run(store.delete, thumbnails.key(item_id))


def test_the_sweep_deletes_only_files_whose_item_is_gone(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    kept = _item(db, user_id)
    gone = uuid.uuid4()
    deleted: list[str] = []

    class Store:
        async def keys_older_than(self, seconds: float) -> list[str]:
            return [f"{kept}.png", thumbnails.key(kept), f"{gone}.pdf", thumbnails.key(gone), "x"]

        async def delete(self, key: str) -> None:
            deleted.append(key)

    monkeypatch.setattr(reconcile, "get_storage", Store)
    assert client.portal.call(reconcile._sweep_files) == 3
    assert sorted(deleted) == sorted([f"{gone}.pdf", thumbnails.key(gone), "x"])


def test_an_upload_it_cant_draw_is_kept_and_a_failed_one_is_deleted(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    undrawable, failing = uuid.uuid4(), uuid.uuid4()
    for item_id in (undrawable, failing):
        _item(
            db,
            user_id,
            id=item_id,
            source="image",
            title="x.png",
            upload_key=f"{item_id}.png",
            upload_mime="image/png",
        )

    async def chunks() -> AsyncIterator[bytes]:
        yield b"not a PNG at all"

    class Vision:
        async def analyze_image(self, data: bytes, mime_type: str) -> VisionResult:
            if failing_now:
                raise ValueError("Claude can't read it")
            return VisionResult(Analysis("Noise", "Noise.", [], [], [], [], []), "")

    async def embed_chunks(chunks: list[str], context: str | None) -> list[list[float]]:
        return [[0.1] * EMBED_DIM for _ in chunks]

    monkeypatch.setattr(ingest_worker, "get_vision_provider", Vision)
    monkeypatch.setattr(ingest_worker, "embed_chunks", embed_chunks)
    run = client.portal.call
    store = get_storage()
    keys = [f"{undrawable}.png", f"{failing}.png", thumbnails.key(failing)]
    for key in keys:
        run(store.save, key, chunks())
    try:
        failing_now = False
        assert run(ingest_file, {"job_try": 1}, str(undrawable), 0) == "ready"
        row = _row(db, undrawable)
        assert (row.status, row.file_key, row.thumbnail_url) == ("ready", keys[0], None)
        assert run(store.read, keys[0]) == b"not a PNG at all"

        failing_now = True
        assert run(ingest_file, {"job_try": 1}, str(failing), 0) == "failed"
        assert _row(db, failing).status == "failed"
        for gone in keys[1:]:
            with pytest.raises(FileNotFoundError):
                run(store.read, gone)
    finally:
        for key in keys:
            run(store.delete, key)
