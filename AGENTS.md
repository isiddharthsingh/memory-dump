# AGENTS.md

Guidance for coding agents; `CLAUDE.md` imports this file.

## Layout and commands

- `backend/`: FastAPI, Postgres with pgvector, Redis with arq workers; Python 3.12. It runs in Docker Compose from `backend/`, where the override file adds the dev tools, published ports and hot reload. Settings come from the repo-root `.env`.
- `apps/ios/`: the SwiftUI app (iOS 26) and its Share Extension. `project.yml` (XcodeGen) defines the project; the `.xcodeproj` is generated.

```bash
scripts/check.sh                                    # everything CI runs: docs, iOS lint, the lock, ruff, mypy, pytest
cd backend
docker compose exec api pytest tests/test_items_api.py -x   # tests run in the api container, against the stack's Postgres, Redis and SuperTokens
docker compose exec api alembic upgrade head        # after adding a migration to alembic/versions
cd ../apps/ios && xcodegen                          # after editing project.yml
xcodebuild test -project MemoryDump.xcodeproj -scheme MemoryDump \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -parallel-testing-enabled NO   # parallel testing clones simulators and stalls
```

After changing `backend/pyproject.toml`, regenerate the lock: `uv pip compile pyproject.toml --universal --python-version 3.12 --generate-hashes --no-header -o requirements.lock` (CI compares them).
