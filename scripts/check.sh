#!/bin/sh
# Every check CI runs (.github/workflows/checks.yml), run here against the
# compose stack started from this checkout (cd backend && docker compose up -d).
set -eu
cd "$(dirname "$0")/.."
python3 scripts/check_docs.py
python3 apps/ios/scripts/lint.py
sh scripts/check_lock.sh
cd backend
docker compose exec -T api ruff check .
docker compose exec -T api ruff format --check .
docker compose exec -T api mypy app
docker compose exec -T api pytest -q "$@"
