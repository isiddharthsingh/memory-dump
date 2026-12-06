#!/bin/sh
# backend/requirements.lock pins what backend/pyproject.toml resolves to: the
# same packages at the same versions. Hashes are left out of the comparison:
# PyPI sometimes adds a wheel to a release already pinned, which changes them
# with nothing else changed. Needs uv (CI installs 0.11.7).
set -eu
cd "$(dirname "$0")/../backend"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cp requirements.lock "$dir/fresh.lock"
uv pip compile pyproject.toml --universal --python-version 3.12 \
  --generate-hashes --no-header -q -o "$dir/fresh.lock"
# Package lines start with a letter; hash lines are indented.
grep -E '^[A-Za-z0-9]' requirements.lock | sed 's/ *\\$//' > "$dir/committed.pins"
grep -E '^[A-Za-z0-9]' "$dir/fresh.lock" | sed 's/ *\\$//' > "$dir/fresh.pins"
if ! diff -u "$dir/committed.pins" "$dir/fresh.pins"; then
  echo "requirements.lock is out of date with pyproject.toml. From backend/, run:" >&2
  echo "  uv pip compile pyproject.toml --universal --python-version 3.12 --generate-hashes --no-header -o requirements.lock" >&2
  exit 1
fi
