#!/usr/bin/env python3
"""Every file, folder and code name the docs put in `backticks` still exists:
prose that names something gone misleads whoever reads it next. Run by CI and
scripts/check.sh; exits 1 with what to fix. Usage: check_docs.py [doc ...]"""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = (".py", ".swift", ".yml", ".yaml", ".toml", ".ini", ".xcprivacy", ".plist", ".sh")
FILE = re.compile(r"^[\w.\-/<>]+\.(py|swift|md|yml|yaml|toml|json|lock|ini|xcprivacy|plist|sh)$")
# A name in code: snake_case, CamelCase or dotted, never a plain word.
NAME = re.compile(r"^[A-Za-z_]\w*(\.[A-Za-z_]\w*)*(\(\))?$")


def tracked() -> list[str]:
    """The repo's files as they are on disk: tracked and new ones, not deleted ones."""
    out = subprocess.run(
        ["git", "ls-files", "-z", "-co", "--exclude-standard"],
        cwd=ROOT, capture_output=True, text=True, check=True,
    )
    return [f for f in out.stdout.split("\0") if f and (ROOT / f).is_file()]


def code_like(name: str) -> bool:
    bare = name.removesuffix("()")
    return "_" in bare or "." in bare or bool(re.search(r"[a-z][A-Z]", bare))


def main(docs: list[str]) -> int:
    files = tracked()
    folders = {str(d) for f in files for d in Path(f).parents if str(d) != "."}
    words = set()
    for f in files:
        if f.endswith(SOURCE) or f in (".env.example", "backend/.dockerignore", "backend/Dockerfile"):
            words.update(re.findall(r"[A-Za-z_]\w*", (ROOT / f).read_text(errors="ignore")))
    problems = []
    for doc in docs:
        text = (ROOT / doc).read_text()
        for n, line in enumerate(text.splitlines(), 1):
            for token in re.findall(r"`([^`\s]+)`", line):
                token = token.rstrip(",.:;")
                if "<" in token or token.startswith(("-", "$", "http", "/")):
                    continue
                if FILE.match(token) or (token.endswith("/") and "/" in token[:-1]):
                    path = token.rstrip("/")
                    # Only what a fresh checkout has: a gitignored file here is missing in CI.
                    found = path in files or path in folders or any(
                        f.endswith("/" + path) or ("/" + path + "/") in ("/" + f) for f in files
                    )
                    if not found:
                        problems.append(f"{doc}:{n}: `{token}` names no file or folder")
                elif NAME.match(token) and code_like(token):
                    parts = token.removesuffix("()").split(".")
                    # Settings are read from env names: CLAUDE_ASK_MODEL is claude_ask_model.
                    missing = [p for p in parts if p not in words and p.lower() not in words]
                    if missing:
                        problems.append(f"{doc}:{n}: `{token}`: no {', '.join(missing)} in the code")
    if problems:
        print("\n".join(problems), file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    # Every tracked Markdown file, or the ones named.
    sys.exit(main(sys.argv[1:] or [f for f in tracked() if f.endswith(".md")]))
