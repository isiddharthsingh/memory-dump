#!/usr/bin/env python3

from __future__ import annotations

import ast
import operator
import re
import sys
from collections.abc import Callable
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

SHARED = (
    ("apps/ios/Shared/ShareQueue.swift", "ShareQueue.maxFileBytes",
     "backend/app/api/ingest.py", "MAX_UPLOAD_BYTES"),
    ("apps/ios/Shared/ShareQueue.swift", "ShareQueue.maxPictureBytes",
     "backend/app/api/ingest.py", "MAX_PICTURE_BYTES"),
    ("apps/ios/Shared/Models.swift", "AskBody.historyLimit",
     "backend/app/ai/ask.py", "HISTORY_TURNS"),
    ("apps/ios/Shared/Models.swift", "ListRules.maxWords",
     "backend/app/api/schemas.py", "LIST_WORDS"),
    ("apps/ios/Shared/Models.swift", "ListRules.maxWordScalars",
     "backend/app/api/schemas.py", "LIST_WORD_CHARS"),
)

OPERATORS: dict[type[ast.operator], Callable[[int, int], int]] = {
    ast.Add: operator.add,
    ast.Sub: operator.sub,
    ast.Mult: operator.mul,
    ast.FloorDiv: operator.floordiv,
    ast.Pow: operator.pow,
}
SWIFT_TYPE = r"\b(?:struct|enum|class|actor|extension)\s+{name}\b[^{{]*\{{"
SWIFT_LET = r"^[ \t]*(?:\w+[ \t]+)*static[ \t]+let[ \t]+{name}[ \t]*(?::[ \t]*Int[ \t]*)?=[ \t]*([^\n]*)$"
SWIFT_INT = re.compile(r"\d[\d_]*")


class Unreadable(Exception):
    pass


def constant(node: ast.expr) -> int:
    if isinstance(node, ast.Constant) and type(node.value) is int:
        return node.value
    if isinstance(node, ast.UnaryOp) and isinstance(node.op, ast.USub):
        return -constant(node.operand)
    if isinstance(node, ast.BinOp) and type(node.op) in OPERATORS:
        return OPERATORS[type(node.op)](constant(node.left), constant(node.right))
    raise Unreadable(f"is {ast.unparse(node)}, not an integer constant expression")


def python_value(path: str, name: str) -> int:
    tree = ast.parse((ROOT / path).read_text(), path)
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(
            isinstance(t, ast.Name) and t.id == name for t in node.targets
        ):
            value = node.value
        elif isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and (
            node.target.id == name and node.value is not None
        ):
            value = node.value
        else:
            continue
        try:
            return constant(value)
        except Unreadable as e:
            raise Unreadable(f"{path}: {name} {e}") from None
    raise Unreadable(f"{path}: no module-level {name} = ...")


def body(src: str, open_brace: int) -> str:
    depth = 0
    for i in range(open_brace, len(src)):
        depth += {"{": 1, "}": -1}.get(src[i], 0)
        if depth == 0:
            return src[open_brace : i + 1]
    return src[open_brace:]


def swift_value(path: str, symbol: str) -> int:
    type_name, _, name = symbol.rpartition(".")
    src = (ROOT / path).read_text()
    let = re.compile(SWIFT_LET.format(name=re.escape(name)), re.MULTILINE)
    for decl in re.finditer(SWIFT_TYPE.format(name=re.escape(type_name)), src):
        if m := let.search(body(src, decl.end() - 1)):
            factors = [f.strip() for f in m.group(1).split("*")]
            if not all(SWIFT_INT.fullmatch(f) for f in factors):
                raise Unreadable(
                    f"{path}: {symbol} is {m.group(1).strip()}, not integer literals joined by *"
                )
            value = 1
            for f in factors:
                value *= int(f.replace("_", ""))
            return value
    raise Unreadable(f"{path}: no static let {name} in {type_name}")


def main() -> int:
    problems = []
    for swift_path, swift_symbol, python_path, python_name in SHARED:
        values = []
        for read, path, symbol in (
            (swift_value, swift_path, swift_symbol),
            (python_value, python_path, python_name),
        ):
            try:
                values.append(read(path, symbol))
            except Unreadable as e:
                problems.append(f"error: {e}")
        if len(values) == 2 and values[0] != values[1]:
            problems.append(
                f"error: {swift_path} {swift_symbol} is {values[0]} but {python_path} "
                f"{python_name} is {values[1]}; the app and the server must agree"
            )
    if problems:
        print("\n".join(problems), file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
