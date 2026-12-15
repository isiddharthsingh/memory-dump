from __future__ import annotations

import re
import unicodedata
from bisect import bisect
from collections.abc import Iterator
from dataclasses import dataclass, replace
from itertools import accumulate
from typing import Any

from app.ai.clients import claude_json
from app.text import plain, quoted_line_by_line

KEPT_SOURCES = ("instagram",)
BLOCKS = ("command", "prompt", "code")
LISTS = ("list", "videos")
TYPES = ("link", *BLOCKS, *LISTS, "poem")
MAX_KEEPS = 4
MAX_ROWS = 25
MAX_LABEL_CHARS = 60
MAX_ROW_CHARS = 300
MAX_TEXT_CHARS = 8_000
SOURCE_CHARS = 24_000

KEEPS_RULES = """\
Keep only something to open, to paste, or to look up by its exact name. Most \
posts have none: then return an empty list.

Each one has a type:
- "link": a website, repository or app to open. text is its address \
(github.com/owner/name for a repository shown as owner/name).
- "command": shell commands to run. Commands that go together are one, one \
per line, without the $ or > in front. A slash command typed into an AI tool \
is a separate one.
- "prompt": a prompt to give an AI, whole. The name of a style or a look is \
not a prompt.
- "code": code, a config file or a formula to reuse, whole, with its line \
breaks.
- "videos": videos or channels it recommends watching.
- "list": other named things it recommends using, reading or buying: books, \
articles, tools, sites, repositories, problems to solve, products, colours \
with their codes.
- "poem": a poem, a verse or a prayer that is there whole, when the post is \
about its words. One line per line, in its own script, from the caption or \
the screen, never from the transcript. label is its poet or source when \
named ("Ramdhari Singh Dinkar"), else "The poem".

For "videos" and "list", text is "" and rows has an entry for every one the \
post shows, at least two, in its order. name is the title as shown (a long \
title the screen cuts off with ... stays as shown). by is who made it or the \
one detail that goes with it: the channel, the author, the site's address, \
github.com/owner/name, the colour code; for problems grouped by topic, name \
is the topic and by is its problem numbers; "" when there is none. For every \
other type, rows is empty.

label says what it is in 2 to 5 plain words ("The repo", "Install the \
skill", "Videos to watch").

Copy names and text exactly as the post has them. Join a piece that was \
broken across lines, but never complete, correct, translate or make up \
anything, and add no words of your own. Leave out a command, a prompt or \
code when part of it is missing.

Never include: subtitles or sentences being said, one-line quotes, hooks and \
titles, the points, tips or steps the post explains (a summary already \
covers those), companies or tools only mentioned as examples, labels of a \
diagram, words from an app's screen or a demo, example output, statistics, \
view counts, the site, jobs page or handle of a sponsor or of whoever posted \
it, "comment X to get the link", hashtags, or the same thing twice. At most \
4, the most useful first."""

KEEPS_SYSTEM = f"""Someone saved an Instagram post to their personal library. \
You get the text the server kept from it: the caption, the words on screen \
(read from a few frames of the video, so mixed with subtitle fragments, \
logos, app buttons, counters and watermarks) and a speech transcript (often \
garbled when the speech is Hindi or Urdu).

Fill in "keeps": the things they would otherwise have to open the post \
again, and pause it, to get. {KEEPS_RULES}"""

KEEPS_SCHEMA: dict[str, Any] = {
    "type": "array",
    "items": {
        "type": "object",
        "properties": {
            "type": {"type": "string", "enum": list(TYPES)},
            "label": {"type": "string"},
            "text": {"type": "string"},
            "rows": {
                "type": "array",
                "items": {
                    "type": "object",
                    "properties": {"name": {"type": "string"}, "by": {"type": "string"}},
                    "required": ["name", "by"],
                    "additionalProperties": False,
                },
            },
        },
        "required": ["type", "label", "text", "rows"],
        "additionalProperties": False,
    },
}

FIND_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {"keeps": KEEPS_SCHEMA},
    "required": ["keeps"],
    "additionalProperties": False,
}

_ADDRESS = re.compile(
    r"(https?://)?((?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,24})([/?#]\S*)?", re.I
)
_ADDRESS_IN_TEXT = re.compile(rf"(?<![\w@.-]){_ADDRESS.pattern}", re.I)
_REPOSITORY = re.compile(r"([\w-]+)/([\w.-]+)")
_REPOSITORY_IN_TEXT = re.compile(r"(?<![\w.-])([\w-]+)\s*/\s*(?=([\w.-]+))")
_BEFORE_HOST = re.compile(r"(?:https?://)?(?:www\.)?", re.I)
_FILE = re.compile(r"[\w-]+\.(?:md|py|jsx?|tsx?|json|ya?ml|toml|html|css|sql|txt|zip)", re.I)
_SCRIPT = re.compile(r"[\w-]+\.(?:sh|rs)", re.I)
_AFTER_AN_ADDRESS = ".,;:!?)]}'\"”’"
_STRAIGHT = str.maketrans("“”‘’", "\"\"''")
_STARTS = r"(?<![^\s`\"'(\[:>$])"
_ENDS = r"(?=[`\"'),.;:\]]*(?:\s|$))"
_PROMPT = " \t$>%"
_MORE_OF_IT = ("-", "|", "&&", "\\")


@dataclass(frozen=True)
class Address:
    scheme: str
    host: str
    rest: str

    @property
    def url(self) -> str:
        return f"{self.scheme}://{self.host}{self.rest}"

    @property
    def shown(self) -> str:
        return (self.host.removeprefix("www.") + self.rest).rstrip("/")

    @property
    def repository(self) -> tuple[str, str] | None:
        parts = self.shown.casefold().split("/")
        return (parts[1], parts[2]) if parts[0] == "github.com" and len(parts) == 3 else None


def _address(found: re.Match[str]) -> Address:
    scheme = "http" if (found[1] or "").lower() == "http://" else "https"
    return Address(scheme, found[2].lower(), found[3] or "")


def address(text: str) -> Address | None:
    text = text.strip()
    found = _ADDRESS.fullmatch(text)
    if found is None or _FILE.fullmatch(text) or "..." in text or "…" in text:
        return None
    return _address(found)


def _addresses(text: str) -> dict[str, Address]:
    found: dict[str, Address] = {}
    for match in _ADDRESS_IN_TEXT.finditer(text):
        at = _ADDRESS.fullmatch(match[0].rstrip(_AFTER_AN_ADDRESS))
        if at is not None:
            found.setdefault(_address(at).shown, _address(at))
    return found


def _repositories(text: str) -> set[tuple[str, str]]:
    return {
        (m[1].casefold(), m[2].casefold().rstrip(".").removesuffix(".git"))
        for m in _REPOSITORY_IN_TEXT.finditer(text)
    }


def _clean(text: str) -> str:
    return text.replace("\0", "").encode(errors="ignore").decode()


def _straight(text: str) -> str:
    return unicodedata.normalize("NFKC", text).translate(_STRAIGHT)


def _cut_off(text: str) -> bool:
    text = text.rstrip()
    return text.endswith(("...", "…")) and not text.endswith("./...")


def _sections(raw_text: str | None) -> tuple[list[str], list[str], list[str]]:
    written: list[str] = []
    spoken: list[str] = []
    noted: list[str] = []
    for section in (raw_text or "").split("\n\n"):
        kind = {"User note": noted, "Transcript": spoken}.get(section.split(":", 1)[0], written)
        kind.append(section)
    return written, spoken, noted


class _Post:
    def __init__(
        self, raw_text: str | None, on_screen: str | None, title: str | None, summary: str | None
    ) -> None:
        written, spoken, noted = _sections(raw_text)
        self._written = "\n".join([*written, on_screen or ""])
        shown = "\n".join([self._written, *spoken])
        told, note = f"{title or ''}\n{summary or ''}", "\n".join(noted)
        lines = [words for line in f"{shown}\n{told}".splitlines() if (words := plain(line))]
        self._words = f" {' '.join(lines)} "
        self._breaks = list(accumulate(len(words) + 1 for words in lines))
        self._exact = _straight(f"{shown}\n{told}")
        of_note = _addresses(note)
        self._addresses = _addresses(shown) | {
            at: found for at, found in _addresses(told).items() if at not in of_note
        }
        self._repositories = _repositories(shown) | (_repositories(told) - _repositories(note))

    def names(self, text: str) -> bool:
        return bool(plain(text)) and f" {plain(text)} " in self._words

    def link(self, text: str) -> Address | None:
        to = address(text)
        if to is None:
            return None
        if to.repository is not None:
            known = to.repository in self._repositories
            return replace(to, rest=to.rest.rstrip("/")) if known else None
        return self._addresses.get(to.shown)

    def has_command(self, line: str) -> bool:
        return any(
            not after or after.startswith("#")
            if not before.strip(_PROMPT)
            else not after.startswith(_MORE_OF_IT)
            for before, after in self._around(line)
        )

    def has_code(self, line: str) -> bool:
        one_word = len(line.split()) == 1
        return any(one_word or not after for _, after in self._around(line))

    def _around(self, line: str) -> Iterator[tuple[str, str]]:
        words = r"\s+".join(re.escape(word) for word in _straight(line).split())
        for found in re.finditer(f"{_STARTS}{words}{_ENDS}", self._exact):
            before = self._exact[: found.start()].rpartition("\n")[2]
            after = self._exact[found.end() :].partition("\n")[0]
            yield before, after.strip()

    def has_prompt(self, line: str) -> bool:
        return self.names(line) if plain(line) else _straight(line).strip() in self._exact

    def writes_in_order(self, lines: list[str]) -> bool:
        worded = [line for line in lines if plain(line)]
        return quoted_line_by_line(worded, self._written) and all(
            line in self._written for line in lines if not plain(line)
        )

    def pairs(self, name: str, by: str, names: list[str]) -> bool:
        name, by = plain(name), plain(by)
        starts = {each: self._starts(each) for each in map(plain, names)}

        def apart(each: str, at: int) -> tuple[int, int, bool]:
            return min(self._apart(start, len(each), at, len(by)) for start in starts[each])

        return bool(by) and any(
            min(starts, key=lambda each: apart(each, at)) == name for at in self._starts(by)
        )

    def _starts(self, words: str) -> list[int]:
        return [m.start() + 1 for m in re.finditer(f"(?= {re.escape(words)} )", self._words)]

    def _apart(self, name: int, name_length: int, by: int, by_length: int) -> tuple[int, int, bool]:
        name_first = name <= by
        start, end = (name + name_length, by) if name_first else (by + by_length, name)
        if start > end:
            return 0, 0, False
        return (
            bisect(self._breaks, end) - bisect(self._breaks, start - 1),
            end - start,
            not name_first,
        )


def _line(value: Any) -> str:
    return " ".join(_clean(value).split()) if isinstance(value, str) else ""


def _link(text: str, post: _Post) -> dict[str, Any] | None:
    text = _line(text)
    if _REPOSITORY.fullmatch(text) and address(text) is None:
        text = f"github.com/{text}"
    to = post.link(text)
    return {"text": to.shown, "url": to.url} if to else None


def _block(kind: str, text: str, post: _Post) -> dict[str, Any] | None:
    lines = [line.rstrip() for line in text.strip("\n").splitlines()]
    said = [line for line in lines if line.strip()]
    if not any(plain(line) for line in said):
        return None
    if any(_cut_off(line) for line in (said if kind == "command" else said[-1:])):
        return None
    has = {"command": post.has_command, "code": post.has_code, "prompt": post.has_prompt}[kind]
    return {"text": "\n".join(lines)} if all(has(line) for line in said) else None


def _rows(kind: str, rows: Any, post: _Post) -> dict[str, Any] | None:
    named = [
        (name, _line(row.get("by")))
        for row in (rows if isinstance(rows, list) else [])
        if isinstance(row, dict)
        and len(name := _line(row.get("name"))) <= MAX_ROW_CHARS
        and post.names(name)
    ]
    names = [name for name, _ in named]
    kept: list[dict[str, str]] = []
    for name, by in named:
        linked = kind == "list" and not _SCRIPT.fullmatch(by)
        to = post.link(by) if linked else None
        shown = _BEFORE_HOST.sub("", by, count=1).rstrip("/") if to else by
        made_up = linked and address(by) is not None and to is None
        if (
            made_up
            or len(by) > MAX_ROW_CHARS
            or not post.pairs(name, shown.removeprefix("github.com/"), names)
        ):
            to, shown = None, ""
        found = {"name": name, "by": shown} | ({"url": to.url} if to else {})
        if found not in kept:
            kept.append(found)
    return {"rows": kept[:MAX_ROWS]} if len(kept) > 1 else None


def _poem(text: str, post: _Post) -> dict[str, Any] | None:
    lines = [_line(line) for line in text.splitlines() if line.strip()]
    if sum(bool(plain(line)) for line in lines) < 2 or _cut_off(text):
        return None
    return {"text": "\n".join(lines)} if post.writes_in_order(lines) else None


def _read(found: dict[str, Any], post: _Post) -> dict[str, Any] | None:
    kind, text = found.get("type"), found.get("text")
    if not isinstance(text, str) or len(text) > MAX_TEXT_CHARS:
        return None
    text = _clean(text)
    if kind == "link":
        return _link(text, post)
    if kind in BLOCKS:
        return _block(kind, text, post)
    if kind in LISTS:
        return _rows(kind, found.get("rows"), post)
    return _poem(text, post) if kind == "poem" else None


def read_keeps(
    found: Any,
    raw_text: str | None,
    *,
    on_screen: str | None = None,
    title: str | None = None,
    summary: str | None = None,
) -> list[dict[str, Any]]:
    post = _Post(raw_text, on_screen, title, summary)
    kept: list[dict[str, Any]] = []
    seen: list[Any] = []
    for each in found if isinstance(found, list) else []:
        content = _read(each, post) if isinstance(each, dict) else None
        if content is None:
            continue
        same = content["text"].casefold() if each["type"] == "link" else content
        if same in seen:
            continue
        seen.append(same)
        label = _line(each.get("label"))[:MAX_LABEL_CHARS] or each["type"].capitalize()
        kept.append({"type": each["type"], "label": label} | content)
    return kept[:MAX_KEEPS]


def _to_read(raw_text: str | None) -> str:
    written, spoken, _ = _sections(raw_text)
    return "\n\n".join([*written, *spoken])[:SOURCE_CHARS]


async def find_keeps(
    *, title: str | None, summary: str | None, raw_text: str | None
) -> list[dict[str, Any]]:
    data = await claude_json(
        purpose="keeps",
        schema=FIND_SCHEMA,
        effort="high",
        job="analysis",
        max_tokens=8000,
        system=KEEPS_SYSTEM,
        messages=[
            {
                "role": "user",
                "content": f"Title: {title or ''}\nSummary: {summary or ''}\n\n"
                f"{_to_read(raw_text)}",
            }
        ],
    )
    return read_keeps(data.get("keeps"), raw_text, title=title, summary=summary)
