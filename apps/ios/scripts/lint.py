#!/usr/bin/env python3
"""Checks the iOS sources for what the compiler can't: run by CI and by
scripts/check.sh at the repo root. Prints `file:line: error: …` (Xcode's
format) and exits 1 on any. No dependencies beyond Python 3.9."""

from __future__ import annotations

import plistlib
import re
import sys
from pathlib import Path

IOS = Path(__file__).resolve().parent.parent
TARGETS = {
    # Each target's sources (project.yml) and its privacy manifest.
    "MemoryDump": (["MemoryDump", "Shared"], "Privacy/App/PrivacyInfo.xcprivacy"),
    "ShareExtension": (["ShareExtension", "Shared"], "Privacy/ShareExtension/PrivacyInfo.xcprivacy"),
}
# Required-reason APIs (developer.apple.com/documentation/bundleresources/
# describing-use-of-required-reason-api): calling one means declaring its
# category, with a reason, in the manifest of every target that compiles it.
REQUIRED_REASON = {
    # @AppStorage reads and writes UserDefaults too.
    "NSPrivacyAccessedAPICategoryUserDefaults": r"\bUserDefaults\b|@AppStorage\b",
    "NSPrivacyAccessedAPICategoryFileTimestamp": (
        r"\.creationDate(Key)?\b|\.contentModificationDate(Key)?\b|\.modificationDate\b"
        r"|\bfile(Modification|Creation)Date\b|\battributesOfItem\b|\bf?getattrlist(bulk|at)?\b"
        r"|\b[fl]?stat(at)?\("
    ),
    "NSPrivacyAccessedAPICategorySystemBootTime": r"\bsystemUptime\b|\bmach_absolute_time\b",
    "NSPrivacyAccessedAPICategoryDiskSpace": (
        r"\bvolumeAvailableCapacity\w*|\bsystemFreeSize\b|\bsystemSize\b|\bf?statv?fs\b"
        r"|\bvolumeTotalCapacity"
    ),
    "NSPrivacyAccessedAPICategoryActiveKeyboards": r"\bactiveInputModes\b",
}

errors: list[str] = []
RAW_STRING = re.compile(r'(#+)("""|")')


def error(path: Path, line: int, message: str) -> None:
    errors.append(f"{path}:{line}: error: {message}")


def string_end(text: str, i: int) -> int:
    """Index just past the string literal opening at `i` ("…" or \"\"\"…\"\"\"),
    stepping over `\\( … )` interpolations, which may hold strings of their own."""
    quote = '"""' if text.startswith('"""', i) else '"'
    j, n = i + len(quote), len(text)
    while j < n:
        if text.startswith(quote, j):
            return j + len(quote)
        if text.startswith("\\(", j):
            depth, j = 1, j + 2
            while j < n and depth:
                if text[j] == '"':
                    j = string_end(text, j)
                    continue
                depth += {"(": 1, ")": -1}.get(text[j], 0)
                j += 1
        else:
            j += 2 if text[j] == "\\" else 1
    return n


def comment_end(text: str, i: int) -> int:
    """Index just past the block comment opening at `i`; Swift nests them."""
    depth, j, n = 0, i, len(text)
    while j < n:
        if text.startswith("/*", j):
            depth, j = depth + 1, j + 2
        elif text.startswith("*/", j):
            depth, j = depth - 1, j + 2
            if depth == 0:
                return j
        else:
            j += 1
    return n


def code(text: str) -> str:
    """`text` with comments and string literals blanked (newlines kept), so
    braces and names inside them don't count."""
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
        elif text.startswith("/*", i):
            j = comment_end(text, i)
        elif text[i] == "#" and (raw := RAW_STRING.match(text, i)):
            # #"…"#: a backslash is no escape inside, so `\"` doesn't end it.
            close = raw.group(2) + raw.group(1)
            j = text.find(close, raw.end())
            j = n if j < 0 else j + len(close)
        elif text[i] == '"':
            j = string_end(text, i)
        else:
            out.append(text[i])
            i += 1
            continue
        out.append(re.sub(r"[^\n]", " ", text[i:j]))
        i = j
    return "".join(out)


def matching(src: str, start: int, open_: str, close: str) -> int:
    """Index just past the bracket that closes the one at `start`."""
    depth = 0
    for i in range(start, len(src)):
        if src[i] == open_:
            depth += 1
        elif src[i] == close:
            depth -= 1
            if depth == 0:
                return i + 1
    return len(src)


TRAILING = re.compile(r"[ \t]*\{")
LABELLED_TRAILING = re.compile(r"\s*\w+\s*:\s*\{")


def closures_end(src: str, j: int) -> int:
    """Index past the trailing closures that start at `j`: one on the same
    line, then any labelled ones (`content: { … }`)."""
    if k := TRAILING.match(src, j):
        j = matching(src, k.end() - 1, "{", "}")
        while k := LABELLED_TRAILING.match(src, j):
            j = matching(src, k.end() - 1, "{", "}")
    return j


def call_end(src: str, paren: int) -> int:
    """Index past a call whose argument list opens at `paren`, its trailing
    closures included."""
    return closures_end(src, matching(src, paren, "(", ")"))


def chain(src: str, end: int) -> list[tuple[str, str]]:
    """The modifiers chained after the expression that ends at `end`, in
    order, as (name, the modifier's whole text)."""
    out, i = [], end
    while True:
        m = re.compile(r"\s*\.(\w+)").match(src, i)
        if not m:
            return out
        j = m.end()
        j = call_end(src, j) if j < len(src) and src[j] == "(" else closures_end(src, j)
        out.append((m.group(1), src[i:j]))
        i = j


PRESENTATION = re.compile(r"\.(sheet|fullScreenCover|popover|inspector)\(")
NEGATIVE_SIDE_PADDING = re.compile(r"\.padding\(\s*\.(horizontal|leading|trailing)\s*,\s*-")


def presentations(src: str) -> list[tuple[int, int, int]]:
    """Each presentation modifier as (start, end of its content, start of its
    content), its content being its arguments and any trailing closure."""
    return [(m.start(), call_end(src, m.end() - 1), m.end()) for m in PRESENTATION.finditer(src)]


def line_of(src: str, at: int) -> int:
    return src.count("\n", 0, at) + 1


def lint_file(path: Path) -> None:
    text = path.read_text()
    src = code(text)
    lines = text.splitlines()

    # A row that scrolls sideways out to the screen's edge draws under iPhone
    # Duo's trailing bar and takes taps there, unless it takes endsAtSideBars().
    for m in re.finditer(r"\bScrollView(\()\s*(\.horizontal|\[[^\]]*\.horizontal)", src):
        line = line_of(src, m.start())
        if "// sidebars:" in lines[line - 1]:
            continue
        # Its content is a trailing closure or an argument (`content: …`).
        modifiers = chain(src, call_end(src, m.start(1)))
        names = [name for name, _ in modifiers]
        ends = names.index("endsAtSideBars") if "endsAtSideBars" in names else None
        # The scroll view's own modifier, before any negative padding pulls it outward.
        pulled = any(NEGATIVE_SIDE_PADDING.match(text.strip()) for _, text in modifiers[: ends])
        if ends is None or pulled:
            error(
                path,
                line,
                "a sideways ScrollView that reaches the screen's edge takes .endsAtSideBars() "
                "(before any negative padding); one that doesn't says why in a "
                "`// sidebars: …` comment on this line",
            )

    # A notification tap opens its save in place of whatever is on screen
    # (Router.show), which closes every sheet that takes closesOnShow(). On an
    # iPhone a popover or an inspector is a sheet too.
    spans = presentations(src)
    for start, end, content_start in spans:
        line = line_of(src, start)
        if "// stays open on show:" in lines[line - 1]:
            continue
        # Its own content: a sheet presented from inside it closes on its own.
        content = list(src[content_start:end])
        for inner_start, inner_end, _ in spans:
            if start < inner_start and inner_end <= end:
                content[inner_start - content_start : inner_end - content_start] = " " * (
                    inner_end - inner_start
                )
        if ".closesOnShow()" not in "".join(content):
            error(
                path,
                line,
                "a sheet's content takes .closesOnShow(), or a notification's save opens "
                "behind it; one that must stay says why in a `// stays open on show: …` "
                "comment on this line",
            )


def declared(manifest: str) -> set[str]:
    """The categories `manifest` declares with at least one reason."""
    with open(IOS / manifest, "rb") as f:
        entries = plistlib.load(f).get("NSPrivacyAccessedAPITypes", [])
    return {
        e["NSPrivacyAccessedAPIType"]
        for e in entries
        if e.get("NSPrivacyAccessedAPIType") and e.get("NSPrivacyAccessedAPITypeReasons")
    }


def lint_privacy() -> None:
    for target, (folders, manifest) in TARGETS.items():
        has = declared(manifest)
        for category, pattern in REQUIRED_REASON.items():
            if category in has:
                continue
            for folder in folders:
                for path in sorted((IOS / folder).rglob("*.swift")):
                    src = code(path.read_text())
                    if m := re.search(pattern, src):
                        error(
                            path,
                            line_of(src, m.start()),
                            f"{m.group(0)} is a required-reason API: declare {category} with "
                            f"its reason in {manifest} ({target} compiles this file), or "
                            "App Store Connect refuses the build",
                        )
                        break
                else:
                    continue
                break


def main() -> int:
    for folder in ("MemoryDump", "ShareExtension", "Shared"):
        if not (IOS / folder).is_dir():
            # rglob finds nothing in a folder that's gone, so nothing would be checked.
            error(IOS / folder, 1, "folder not found: update TARGETS and main() in scripts/lint.py")
            continue
        for path in sorted((IOS / folder).rglob("*.swift")):
            lint_file(path)
    lint_privacy()
    if errors:
        print("\n".join(errors), file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
