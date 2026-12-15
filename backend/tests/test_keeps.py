import socket
import uuid
from collections.abc import Callable, Iterator
from typing import Any

import httpx
import pytest
import structlog
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, insert, select

from app.ai import analyze as analyze_module
from app.ai import keeps as keeps_module
from app.ai import routing
from app.ai.analyze import Analysis, analyze
from app.ai.keeps import address, read_keeps
from app.config import get_settings
from app.db.models import Item
from app.errors import Refused
from app.extractors.base import ExtractedContent
from app.links import without_dead_links
from app.main import app
from app.workers import ingest as ingest_worker
from app.workers import keeps as keeps_worker
from tests.conftest import Handler, signup

REEL = """Author: Eric (@sleppyeric)

Description:
Full code on my GitHub: chrisoh-zip/instance-segmentation
अटल रहो विपत्ति में,
विरोध में अडिग रहो।

Transcript:
get real good at it
rahul fhata hua

User note:
see github.com/me/private

On screen:
affaan-m / ECC
$ npx skills add
EricJujianZou/rederive
/rederive expressjs/express
Deep Dive into LLMs like ChatGPT
Andrej Karpathy 10M views 1 year ago
Learn RAG From Scratch – Python AI Tutorial from a Lan...
freeCodeCamp.org 1.7M views
ttl = 3600 + random(-300, 300)
find all of the implicit state
machines in my app
PracHub prachub.com"""


def _found(kind: str, text: str = "", *rows: tuple[str, str], label: str = "It") -> dict[str, Any]:
    return {
        "type": kind,
        "label": label,
        "text": text,
        "rows": [{"name": name, "by": by} for name, by in rows],
    }


def _kept(*found: Any) -> list[Any]:
    return [keep.get("text") or keep["rows"] for keep in read_keeps(list(found), REEL)]


def test_a_link_needs_an_address_the_post_shows() -> None:
    [link] = read_keeps(
        [_found("link", "https://github.com/affaan-m/ECC/", label=" The  repo ")], REEL
    )
    assert link == {
        "type": "link",
        "label": "The repo",
        "text": "github.com/affaan-m/ECC",
        "url": "https://github.com/affaan-m/ECC",
    }
    assert _kept(_found("link", "chrisoh-zip/instance-segmentation")) == [
        "github.com/chrisoh-zip/instance-segmentation"
    ]
    for made_up in ("github.com/eric/other", "visionclaude-glasses", "prachub.com/pricing", ""):
        assert _kept(_found("link", made_up)) == []


def test_a_short_link_is_copied_to_the_letter() -> None:
    post = "Description:\nbit.ly/3AbC and my-app.com"
    assert read_keeps([_found("link", "bit.ly/3AbC")], post) != []
    for miscopied in ("bit.ly/3abc", "my.app.com"):
        assert read_keeps([_found("link", miscopied)], post) == []


def test_a_link_keeps_the_scheme_it_was_posted_with() -> None:
    [link] = read_keeps([_found("link", "http://old.example.com")], "Body:\nhttp://old.example.com")
    assert (link["text"], link["url"]) == ("old.example.com", "http://old.example.com")


def test_an_address_is_a_whole_web_address() -> None:
    found = address("https://www.Example.com/A/")
    assert found is not None
    assert (found.url, found.shown) == ("https://www.example.com/A/", "example.com/A")
    for text in (
        "CLAUDE.md",
        "dashsplat",
        "github.com/bilawalsidhu/g...",
        "see example.com",
        "a.b",
        "ftp://a.com",
    ):
        assert address(text) is None


def test_a_link_is_the_whole_address_the_post_gives() -> None:
    post = (
        "Description:\nnot-example.org, me@mail.com, github.com/blue/cat-tools, a Blue Cat.\n"
        "Docs (https://slash.example.org/docs/) and shop.example.org?item=12."
    )
    for other in ("example.org", "mail.com", "github.com/blue/cat"):
        assert read_keeps([_found("link", other)], post) == []
    found = [_found("link", "slash.example.org/docs"), _found("link", "shop.example.org?item=12")]
    assert [keep["url"] for keep in read_keeps(found, post)] == [
        "https://slash.example.org/docs/",
        "https://shop.example.org?item=12",
    ]


def test_a_link_in_the_users_own_note_is_not_from_the_post() -> None:
    private = [_found("link", "github.com/me/private"), _found("link", "mine.example.org/abc")]
    post = "Description:\nhi\n\nUser note:\ngithub.com/me/private mine.example.org/abc"
    said = "The note links github.com/me/private and mine.example.org/abc."
    assert read_keeps(private, post, summary=said) == []
    assert len(read_keeps(private, "Description:\nhi", summary=said)) == 2


def test_a_command_is_copied_to_the_character() -> None:
    assert _kept(_found("command", "npx skills add EricJujianZou/rederive")) == [
        "npx skills add EricJujianZou/rederive"
    ]
    assert _kept(_found("code", "ttl = 3600 + random(-300, 300)")) != []
    assert _kept(_found("code", "ttl = 3600 + random(300, 300)")) == []
    assert _kept(_found("command", "npx skills add ericjujianzou/rederive")) == []
    assert _kept(_found("command", "npx skills add EricJujianZou/rederive\nnpm start")) == []
    assert _kept(_found("command", "npx skills add EricJujianZou/red")) == []


def test_part_of_a_command_is_not_the_command() -> None:
    screen = (
        "On screen:\nnpm install fast-cli\npip install requests --dry-run\necho a b\n"
        "Run `make build`, then x = a + b"
    )
    for part in ("npm install fast", "pip install requests", "echo ab", "echo a"):
        assert read_keeps([_found("command", part)], screen) == [], part
    for whole in ("npm install fast-cli", "pip install requests --dry-run", "make build"):
        assert read_keeps([_found("command", whole)], screen) != [], whole
    assert read_keeps([_found("code", "x = a")], screen) == []
    assert read_keeps([_found("code", "x = a + b")], screen) != []
    door = "Transcript:\nthe code is 7700, so open it"
    assert read_keeps([_found("code", "7700")], door) != []


def test_text_the_screen_cut_off_is_left_out() -> None:
    assert _kept(_found("prompt", "find all of the implicit state machines in my app")) != []
    assert _kept(_found("prompt", "find all of the implicit state...")) == []
    screen = "On screen:\nnpx skills add Eric...\nnpm start\ngo test ./..."
    assert read_keeps([_found("command", "npx skills add Eric...\nnpm start")], screen) == []
    [every_package] = read_keeps([_found("command", "go test ./...")], screen)
    assert every_package["text"] == "go test ./..."


def test_a_line_without_words_is_kept_when_the_post_has_it() -> None:
    post = "Description:\nYou are a tutor.\n---\nAsk me one question.\nअटल रहो\n॥\nअडिग रहो"
    for kind, text in (
        ("prompt", "You are a tutor.\n---\nAsk me one question."),
        ("poem", "अटल रहो\n॥\nअडिग रहो"),
    ):
        [keep] = read_keeps([_found(kind, text)], post)
        assert keep["text"] == text
    assert read_keeps([_found("prompt", "You are a tutor.\n***\nAsk me one question.")], post) == []
    assert read_keeps([_found("prompt", "---")], post) == []


def test_a_list_keeps_only_the_rows_the_post_shows() -> None:
    deep_dive = ("Deep Dive into LLMs like ChatGPT", "Andrej Karpathy")
    rag = ("Learn RAG From Scratch – Python AI Tutorial from a Lan...", "freeCodeCamp.org")
    assert _kept(_found("videos", "", deep_dive, rag, ("Made up", ""), rag)) == [
        [
            {"name": deep_dive[0], "by": "Andrej Karpathy"},
            {"name": rag[0], "by": "freeCodeCamp.org"},
        ]
    ]
    [rows] = _kept(_found("list", "", ("PracHub", "https://prachub.com"), ("ECC", "Nobody")))
    assert rows == [
        {"name": "PracHub", "by": "prachub.com", "url": "https://prachub.com"},
        {"name": "ECC", "by": ""},
    ]
    assert _kept(_found("list", "", deep_dive, ("Made up", ""))) == []


def test_a_row_never_gets_another_rows_detail() -> None:
    post = "Description:\nBlue blue.example.org\nRed red.example.org\nGreen #00FF00"
    swapped = [("Blue", "red.example.org"), ("Red", "blue.example.org"), ("Green", "#00FF00")]
    [colours] = read_keeps([_found("list", "", *swapped)], post)
    assert colours["rows"] == [
        {"name": "Blue", "by": ""},
        {"name": "Red", "by": ""},
        {"name": "Green", "by": "#00FF00"},
    ]
    for post in (
        "On screen:\nDeep Dive\nKarpathy 10M views\nAgents\nZhang",
        "Description:\nKarpathy: Deep Dive\nZhang: Agents",
    ):
        videos = _found("videos", "", ("Deep Dive", "Karpathy"), ("Agents", "Zhang"))
        assert [row["by"] for row in read_keeps([videos], post)[0]["rows"]] == ["Karpathy", "Zhang"]


def test_a_name_with_dots_in_it_is_shown_as_written() -> None:
    post = "Description:\nHarry Potter by J.K.Rowling\nMemory goes in CLAUDE.md"
    [books] = read_keeps(
        [_found("list", "", ("Harry Potter", "J.K.Rowling"), ("Memory", "CLAUDE.md"))], post
    )
    assert [row["by"] for row in books["rows"]] == ["J.K.Rowling", "CLAUDE.md"]
    assert "url" not in books["rows"][1]


def test_a_file_is_not_a_website() -> None:
    files = [("Rules", "claude.md"), ("Setup", "install.sh"), ("App", "app.py")]
    post = "Description:\n" + "\n".join(f"{name} - {file}" for name, file in files)
    [kept] = read_keeps([_found("list", "", *files)], post)
    assert kept["rows"] == [{"name": name, "by": file} for name, file in files]
    assert read_keeps([_found("link", "crt.sh")], "On screen:\ncrt.sh") != []


def test_a_poem_is_never_taken_from_the_transcript() -> None:
    verse = "अटल रहो विपत्ति में,\nविरोध में अडिग रहो।"
    assert _kept(_found("poem", verse)) == [verse]
    assert _kept(_found("poem", "अटल रहो विपत्ति में,")) == []
    heard = "get real good at it\nrahul fhata hua"
    assert _kept(_found("poem", heard)) == []
    assert read_keeps([_found("poem", heard)], REEL, title=heard) == []


def test_a_poems_lines_are_in_the_posts_order() -> None:
    first, second = verse = ["अटल रहो विपत्ति में,", "विरोध में अडिग रहो।"]
    assert _kept(_found("poem", "\n".join(verse[::-1]))) == []
    assert _kept(_found("poem", f"{first}\n{first}")) == []
    assert _kept(_found("poem", f"{first}\n{second}")) != []


def test_characters_the_database_refuses_are_taken_out() -> None:
    ecc = _found("link", "affaan-m/ECC", label="The\0 re\ud800po")
    assert [keep["label"] for keep in read_keeps([ecc], REEL)] == ["The repo"]
    assert read_keeps([ecc | {"label": " "}], REEL)[0]["label"] == "Link"


def test_a_joiner_the_answer_leaves_out_changes_no_word() -> None:
    post = "Description:\nदर्\u200dय है\nखूब है"
    assert read_keeps([_found("poem", "दर्य है\nखूब है")], post) != []


async def test_older_saves_are_read_without_the_note_and_with_the_screen_first(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    sent: list[str] = []

    async def claude_json(**params: Any) -> dict[str, Any]:
        sent.append(params["messages"][0]["content"])
        return {"keeps": [_found("command", "git status")]}

    monkeypatch.setattr(keeps_module, "claude_json", claude_json)
    long = f"Transcript:\n{'so ' * 9_000}\n\nUser note:\n{'mine ' * 4_000}"
    kept = await keeps_module.find_keeps(
        title="T", summary="S", raw_text=f"{long}\n\nOn screen:\ngit status"
    )
    assert [keep["text"] for keep in kept] == ["git status"]
    assert "On screen:\ngit status" in sent[0] and "mine" not in sent[0]


def test_names_only_the_summary_has_count_too() -> None:
    found = [_found("list", "", ("NeetCode", ""), ("Abdul Bari", ""))]
    assert read_keeps(found, "Description:\n14 channels") == []
    assert read_keeps(
        found, "Description:\n14 channels", summary="Such as NeetCode and Abdul Bari."
    )


def test_the_same_thing_twice_and_a_malformed_answer_are_dropped() -> None:
    ecc = _found("link", "affaan-m/ECC")
    assert len(_kept(ecc, _found("link", "https://github.com/affaan-m/ECC"))) == 1
    www = [_found("link", "www.example.com"), _found("link", "example.com")]
    assert len(read_keeps(www, "Description:\nwww.example.com")) == 1
    assert _kept("ecc", None, {"type": "link"}, {"type": "idea", "text": "affaan-m/ECC"}) == []
    assert _kept({"type": "list", "label": None, "text": "", "rows": ["ECC", {"name": 4}]}) == []
    assert read_keeps(None, REEL) == read_keeps({"keeps": []}, None) == []


async def test_only_links_that_lead_nowhere_are_dropped(
    serve: Callable[[Handler], None],
) -> None:
    def answer(request: httpx.Request) -> httpx.Response:
        match request.url.host:
            case "gone.com":
                return httpx.Response(404)
            case "huge.com":
                return httpx.Response(404, headers={"Content-Length": str(1 << 40)})
            case "get-only.com":
                return httpx.Response(200 if request.method == "GET" else 405)
            case "blocked.com":
                return httpx.Response(403)
            case "unknown.com":
                raise httpx.ConnectError("no host") from socket.gaierror(socket.EAI_NONAME, "")
            case "slow.com":
                raise httpx.ReadTimeout("slow")
        return httpx.Response(200)

    serve(answer)

    def link(host: str) -> dict[str, Any]:
        return {"type": "link", "label": "Site", "text": host, "url": f"https://{host}"}

    sites = [
        link(f"{name}.com") for name in ("gone", "huge", "get-only", "blocked", "unknown", "slow")
    ]
    rows = [
        {"name": "Gone", "by": "gone.com", "url": "https://gone.com"},
        {"name": "Fine", "by": "fine.com", "url": "https://fine.com"},
    ]
    command = {"type": "command", "label": "Run", "text": "make"}
    kept = await without_dead_links(
        [*sites, {"type": "list", "label": "Sites", "rows": rows}, command]
    )
    assert kept == [
        link("get-only.com"),
        link("blocked.com"),
        link("slow.com"),
        {"type": "list", "label": "Sites", "rows": [{"name": "Gone", "by": "gone.com"}, rows[1]]},
        command,
    ]


def test_reading_older_saves_is_never_billed_to_the_user() -> None:
    with structlog.contextvars.bound_contextvars(job="keeps"):
        assert routing.exempt()


async def test_the_analysis_of_an_instagram_save_finds_its_keeps(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    sent: dict[str, Any] = {}

    async def claude_json(**params: Any) -> dict[str, Any]:
        sent.update(params)
        return {
            "title": "T",
            "summary": "S",
            "on_screen": "affaan-m / ECC",
            "keeps": [_found("link", "affaan-m/ECC"), _found("link", "github.com/made/up")],
        }

    monkeypatch.setattr(analyze_module, "claude_json", claude_json)
    reel = ExtractedContent(raw_text="Transcript:\nhi", frames=["AAAA"])
    got = await analyze(reel, url="https://www.instagram.com/reel/abc/", source="instagram")
    assert got.keeps is not None
    assert [keep["text"] for keep in got.keeps] == ["github.com/affaan-m/ECC"]
    assert "keeps" in sent["schema"]["required"]

    photo = ExtractedContent(raw_text="Description:\ntry this", extra={"image_b64": "AAAA"})
    got = await analyze(photo, url="https://www.instagram.com/p/abc/", source="instagram")
    assert got.on_screen == "affaan-m / ECC"
    assert got.keeps is not None and len(got.keeps) == 1

    got = await analyze(reel, url="https://x.com/a/status/1", source="twitter")
    assert got.keeps is None
    assert "keeps" not in sent["schema"]["properties"]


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
    item_id = uuid.uuid4()
    with db.begin() as conn:
        conn.execute(
            insert(Item.__table__).values(
                id=item_id,
                user_id=user_id,
                url=f"https://www.instagram.com/reel/{item_id}/",
                **{"source": "instagram", "status": "ready", "raw_text": REEL, **values},
            )
        )
    return item_id


@pytest.mark.parametrize("note", [None, "my private note"])
def test_a_save_stores_its_keeps_and_asks_for_no_link_when_it_has_a_note(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
    serve: Callable[[Handler], None],
    note: str | None,
) -> None:
    auth, user_id = account
    item_id = _item(db, user_id, status="pending", raw_text=None, share_text=note)
    repo = {
        "type": "link",
        "label": "The repo",
        "text": "github.com/affaan-m/ECC",
        "url": "https://github.com/affaan-m/ECC",
    }
    gone = repo | {"text": "github.com/a/gone", "url": "https://github.com/a/gone"}
    asked: list[str] = []

    def answer(request: httpx.Request) -> httpx.Response:
        asked.append(request.url.path)
        return httpx.Response(404 if request.url.path == "/a/gone" else 200)

    serve(answer)

    class Extractor:
        async def extract(self, url: str, share_text: str | None = None) -> ExtractedContent:
            return ExtractedContent(raw_text="Description:\nECC")

    async def analysis(*_: Any, **__: Any) -> Analysis:
        return Analysis("Title", "Summary", [], [], [], [], [], keeps=[repo, gone])

    async def embed_chunks(chunks: list[str], context: str | None) -> list[list[float]]:
        return []

    monkeypatch.setattr(ingest_worker, "get_extractor", lambda _: Extractor())
    monkeypatch.setattr(ingest_worker, "analyze", analysis)
    monkeypatch.setattr(ingest_worker, "chunk_text", lambda _: [])
    monkeypatch.setattr(ingest_worker, "embed_chunks", embed_chunks)
    assert client.portal.call(ingest_worker.ingest_item, {"job_try": 1}, str(item_id), 0) == "ready"
    assert client.get(f"/v1/items/{item_id}", headers=auth).json()["keeps"] == (
        [repo, gone] if note else [repo]
    )
    assert sorted(asked) == ([] if note else ["/a/gone", "/affaan-m/ECC"])


def test_saves_from_before_keeps_are_read_once(
    client: TestClient,
    account: tuple[dict[str, str], uuid.UUID],
    db: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _, user_id = account
    old = _item(db, user_id, title="ECC")
    nothing = _item(db, user_id, title="Motivation", raw_text="Transcript:\nnever give up")
    declined = _item(db, user_id, title="Declined")
    already = _item(db, user_id, title="Read", keeps=[])
    tweet = _item(db, user_id, title="Tweet", source="twitter")
    asked: list[str] = []

    async def claude_json(**params: Any) -> dict[str, Any]:
        content = params["messages"][0]["content"]
        asked.append(content.splitlines()[0])
        if "Declined" in content:
            raise Refused("bio")
        return {"keeps": [_found("command", "/rederive expressjs/express")]}

    monkeypatch.setattr(keeps_module, "claude_json", claude_json)
    assert client.portal.call(keeps_worker.read_all, user_id) == 0
    assert sorted(asked) == ["Title: Declined", "Title: ECC", "Title: Motivation"]
    with db.connect() as conn:
        rows = conn.execute(select(Item.id, Item.keeps).where(Item.user_id == user_id)).all()
    command = {"type": "command", "label": "It", "text": "/rederive expressjs/express"}
    assert dict(map(tuple, rows)) == {
        old: [command],
        nothing: [],
        declined: [],
        already: [],
        tweet: None,
    }

    asked.clear()
    assert client.portal.call(keeps_worker.read_all, user_id) == 0
    assert asked == []
