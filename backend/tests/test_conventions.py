"""Rules the code has to keep that no type checker sees, checked here instead
of written down: each failure says what to do."""

import ast
import re
from pathlib import Path
from typing import Any

import pytest

APP = Path(__file__).resolve().parent.parent / "app"


def _modules() -> list[tuple[str, ast.Module]]:
    return [(str(p.relative_to(APP.parent)), ast.parse(p.read_text())) for p in APP.rglob("*.py")]


def _name(node: ast.expr) -> str:
    return ast.unparse(node)


def _functions(tree: ast.Module) -> dict[ast.AST, str]:
    """Each node of `tree` mapped to the top-level function or class it is in."""
    owner: dict[ast.AST, str] = {}
    for top in tree.body:
        name = getattr(top, "name", "")
        for node in ast.walk(top):
            owner[node] = name
    return owner


def test_raw_text_is_built_with_sections() -> None:
    joined = []
    for path, tree in _modules():
        if not (path.startswith("app/extractors/") or path == "app/workers/ingest.py"):
            continue
        owner = _functions(tree)
        for node in ast.walk(tree):
            if (
                isinstance(node, ast.Call)
                and isinstance(node.func, ast.Attribute)
                and node.func.attr == "join"
                and isinstance(node.func.value, ast.Constant)
                and node.func.value.value == "\n\n"
                and owner.get(node) not in ("sections", "_text_for_embed")
            ):
                joined.append(f"{path}:{node.lineno}")
            # An extractor's raw_text= is sections(...), never a bare value
            # (the shared text, a URL) the reader can't find a section in.
            if path.startswith("app/extractors/") and isinstance(node, ast.Call):
                joined += [
                    f"{path}:{k.value.lineno}"
                    for k in node.keywords
                    if k.arg == "raw_text"
                    and not (isinstance(k.value, ast.Call) and _name(k.value.func) == "sections")
                    and not (isinstance(k.value, ast.Constant) and k.value.value is None)
                ]
    assert not joined, (
        "Build raw_text with app.extractors.base.sections(): the app's reader splits "
        f"sections at blank lines, and sections() flattens each value. Hand-joined: {joined}"
    )


def test_sections_keep_every_value_one_section() -> None:
    from app.extractors.base import Spliced, sections

    text = sections(
        ("Title: ", "  A title "),
        ("Summary: ", None),
        ("Body:\n", "first\n\n\nsecond  \n\nthird"),
        Spliced("Link: x\n\nPlace: y"),
        ("User note:\n", "\n\n"),
    )
    assert text == "Title: A title\n\nBody:\nfirst\nsecond\nthird\n\nLink: x\n\nPlace: y"
    assert sections(("Title: ", ""), Spliced(None)) is None


PARAGRAPHS = "first line\n\n\nsecond line  \n\nthird line"


def _well_formed(raw_text: str | None) -> None:
    assert raw_text
    for section in raw_text.split("\n\n"):
        # The label the app's reader takes (ReaderContent in apps/ios/MemoryDump/Format.swift).
        assert re.match(r"[A-Za-z][A-Za-z ]+?:", section.strip()), (raw_text, section)


async def test_youtube_keeps_a_description_and_note_in_paragraphs_one_section_each(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from app.extractors import youtube

    extractor = youtube.YouTubeExtractor()
    meta = {"title": "T", "uploader": "C", "description": PARAGRAPHS}
    monkeypatch.setattr(extractor, "_fetch_metadata", lambda url: meta)
    monkeypatch.setattr(extractor, "_fetch_transcript", lambda video_id: None)
    content = await extractor.extract("https://youtu.be/dQw4w9WgXcQ", share_text=PARAGRAPHS)
    _well_formed(content.raw_text)
    assert "Description:\nfirst line\nsecond line\nthird line" in (content.raw_text or "")


def test_reddit_keeps_a_post_and_note_in_paragraphs_one_section_each() -> None:
    from app.extractors import reddit

    post = {"kind": "t3", "data": {"title": "T", "subreddit": "s", "selftext": PARAGRAPHS}}
    comment = {"kind": "t1", "data": {"author": "a", "body": PARAGRAPHS}}
    listing = [{"data": {"children": [post]}}, {"data": {"children": [comment]}}]
    _well_formed(reddit._parse(listing, PARAGRAPHS).raw_text)
    feed = {"data": {"children": [post]}}
    _well_formed(reddit._parse(feed, PARAGRAPHS).raw_text)


def test_a_post_on_x_keeps_its_note_in_paragraphs_one_section() -> None:
    from app.extractors.twitter import compose

    tweet = {"author": {"name": "N"}, "text": PARAGRAPHS}
    _well_formed(compose(tweet, PARAGRAPHS).raw_text)


def test_pages_are_fetched_through_public_client() -> None:
    # The only clients that never fetch a link a user picked: public_client
    # itself, APNs, and the model providers' adapters.
    allowed = {"app/extractors/webpage.py", "app/notifications.py", "app/ai/wire.py"}
    made = []
    for path, tree in _modules():
        if path in allowed:
            continue
        # `import httpx as h` makes h.AsyncClient the same client.
        names = {"httpx"} | {
            alias.asname
            for node in ast.walk(tree)
            if isinstance(node, ast.Import)
            for alias in node.names
            if alias.name == "httpx" and alias.asname
        }
        clients = {f"{name}.{cls}" for name in names for cls in ("AsyncClient", "Client")}
        for node in ast.walk(tree):
            if isinstance(node, ast.ImportFrom) and node.module == "httpx":
                made += [
                    f"{path}:{node.lineno}"
                    for alias in node.names
                    if alias.name in ("AsyncClient", "Client")
                ]
            bases = node.bases if isinstance(node, ast.ClassDef) else []
            calls = [node.func] if isinstance(node, ast.Call) else []
            made += [f"{path}:{node.lineno}" for ref in [*bases, *calls] if _name(ref) in clients]
    assert not made, (
        "Fetch with app.extractors.webpage.public_client(): anyone who signs up picks the "
        f"URLs the server fetches, and it refuses private addresses. Own clients: {made}"
    )


def test_jobs_are_queued_through_app_queue() -> None:
    direct = [
        f"{path}:{node.lineno}"
        for path, tree in _modules()
        if path != "app/queue.py"
        for node in ast.walk(tree)
        if isinstance(node, ast.Call)
        and isinstance(node.func, ast.Attribute)
        and node.func.attr == "enqueue_job"
    ]
    assert not direct, (
        "Queue jobs with app.queue.enqueue (JSON, the request id; pass _job_id when the same "
        f"work queued twice must run once): {direct}"
    )


def test_model_calls_name_a_job_and_an_effort_never_a_model() -> None:
    wrong = []
    for path, tree in _modules():
        for node in ast.walk(tree):
            if not isinstance(node, ast.Call):
                continue
            name = _name(node.func).rsplit(".", 1)[-1]
            if (
                name not in ("claude", "claude_json", "claude_stream")
                or path == "app/ai/clients.py"
            ):
                continue
            given = {k.arg for k in node.keywords}
            if "model" in given or not {"job", "effort"} <= given:
                wrong.append(f"{path}:{node.lineno}")
    assert not wrong, (
        "Pass job= (analysis, synthesis or ask), which picks the model on the server's key and "
        f"on a user's own, and effort=; never model=: {wrong}"
    )


def test_the_request_refuses_what_the_models_refuse() -> None:
    from app.ai import clients
    from app.ai.routing import PLATFORM as route

    with pytest.raises(ValueError, match="temperature"):
        clients._request({"temperature": 0, "messages": []}, "ask", "low", route)
    prefill = [{"role": "user", "content": "q"}, {"role": "assistant", "content": "{"}]
    with pytest.raises(ValueError, match="prefill"):
        clients._request({"messages": prefill}, "ask", "low", route)
    with pytest.raises(ValueError, match="prefill"):
        clients._request({"messages": iter(prefill)}, "ask", "low", route)
    # Messages given as an iterator still reach the provider, all of them.
    sent = clients._request({"messages": iter(prefill[:1])}, "ask", "low", route)
    assert sent["messages"] == prefill[:1]


def test_every_worker_function_is_a_job() -> None:
    from app.workers import jobs
    from app.workers.worker import WorkerSettings

    async def probe(ctx: dict[str, Any]) -> None: ...

    # Every function @job returns runs the same code: its wrapper's.
    run = jobs.job(probe).__code__
    # Sets two gauges a minute: nothing to log, count or retry.
    exempt = {"observe_queue"}
    bare = [
        getattr(fn, "__name__", repr(fn))
        for entry in [*WorkerSettings.functions, *WorkerSettings.cron_jobs]
        for fn in [getattr(entry, "coroutine", entry)]
        if getattr(fn, "__code__", None) is not run and fn.__name__ not in exempt
    ]
    assert not bare, (
        "Decorate worker functions with @job (app/workers/jobs.py): it binds the job to its "
        f"logs and counts how it ended. Not decorated: {bare}"
    )


def _schemas() -> dict[tuple[str, str], dict[str, Any]]:
    from app.ai import analyze, ask, providers, synthesize
    from app.workers import brief, compact

    return {
        ("app/ai/analyze.py", "_object(_KIND_FIELDS)"): analyze._object(analyze._KIND_FIELDS),
        ("app/ai/analyze.py", "schema(**extra)"): analyze.schema(),
        ("app/ai/ask.py", "PLAN_SCHEMA"): ask.PLAN_SCHEMA,
        ("app/ai/providers.py", "_SCHEMA"): providers._SCHEMA,
        ("app/ai/synthesize.py", "_SLUGS_SCHEMA"): synthesize._SLUGS_SCHEMA,
        ("app/workers/brief.py", "_schema()"): brief._schema(),
        ("app/workers/compact.py", "_MERGES_SCHEMA"): compact._MERGES_SCHEMA,
    }


def test_every_structured_answer_asks_for_a_strict_schema() -> None:
    from app.ai.clients import strict_schema

    used = {
        (path, _name(k.value))
        for path, tree in _modules()
        for node in ast.walk(tree)
        if isinstance(node, ast.Call) and _name(node.func).endswith("claude_json")
        for k in node.keywords
        if k.arg == "schema"
    }
    known = _schemas()
    assert used == set(known), (
        "A claude_json call's schema isn't checked here: add it to _schemas() in "
        f"tests/test_conventions.py. New: {used - set(known)}, gone: {set(known) - used}"
    )
    for (path, expr), schema in known.items():
        strict_schema(schema, f"{path}: {expr}")


def test_strict_schema_names_what_is_open() -> None:
    from app.ai.clients import strict_schema

    with pytest.raises(ValueError, match="additionalProperties"):
        strict_schema({"type": "object", "properties": {"a": {"type": "string"}}})
    with pytest.raises(ValueError, match=r"schema\.a: required leaves out b"):
        strict_schema(
            {
                "type": "object",
                "additionalProperties": False,
                "required": ["a"],
                "properties": {
                    "a": {
                        "type": "object",
                        "additionalProperties": False,
                        "required": [],
                        "properties": {"b": {"type": "string"}},
                    }
                },
            }
        )

    def holding(sub: dict[str, Any]) -> dict[str, Any]:
        return {
            "type": "object",
            "additionalProperties": False,
            "required": ["a"],
            "properties": {"a": sub},
        }

    with pytest.raises(ValueError, match=r"schema\.a\.prefixItems\[0\]"):
        strict_schema(holding({"type": "array", "prefixItems": [{"type": "object"}]}))
    strict_schema(holding({"type": "array", "items": True}))
    with pytest.raises(ValueError, match="must be an object"):
        strict_schema({"type": "array", "items": {"type": "string"}})
    with pytest.raises(ValueError, match=r"schema\.a: an empty schema"):
        strict_schema(holding({}))
    with pytest.raises(ValueError, match="required names b, not a property"):
        strict_schema(
            {
                "type": "object",
                "additionalProperties": False,
                "required": ["a", "b"],
                "properties": {"a": {"type": "string"}},
            }
        )
    with pytest.raises(ValueError, match="additionalProperties"):
        strict_schema(holding({"type": ["object", "null"]}))


def test_every_source_has_an_extractor_and_a_filter() -> None:
    from app.ai.retrieval import SOURCES
    from app.extractors import base

    # Every source detect_source can answer, read from its code.
    tree = ast.parse(Path(base.__file__).read_text())
    detect = next(
        n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "detect_source"
    )
    sources = {
        n.value.value
        for n in ast.walk(detect)
        if isinstance(n, ast.Return) and isinstance(n.value, ast.Constant)
    }
    assert sources, "detect_source returns no literal source: update this test"
    for source in sorted(sources):
        assert source in SOURCES, (
            f"Add {source!r} to SOURCES in app/ai/retrieval.py (filters, lists)"
        )
        assert base.get_extractor(source).source == source, f"Register {source!r} in get_extractor"
