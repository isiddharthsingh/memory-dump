from __future__ import annotations

import unicodedata


def plain(text: str) -> str:
    folded = unicodedata.normalize("NFKC", text).casefold()
    seen = (ch for ch in folded if unicodedata.category(ch) != "Cf")
    kept = "".join(ch if unicodedata.category(ch)[0] in "LMN" else " " for ch in seen)
    return " ".join(kept.split())


def quoted_line_by_line(parts: list[str], raw_text: str) -> bool:
    lines = [f" {plain(row)} " for row in raw_text.splitlines()]
    row, end = 0, -1
    for part in parts:
        words = f" {plain(part)} "
        if end >= 0 and lines[row].startswith(words, end):
            end += len(words) - 1
            continue
        for next_row in range(row + 1 if end >= 0 else 0, len(lines)):
            if (at := lines[next_row].find(words)) >= 0:
                row, end = next_row, at + len(words) - 1
                break
        else:
            return False
    return True
