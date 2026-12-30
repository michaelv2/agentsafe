#!/usr/bin/env bash
# claude-cortex is no longer used; remove all runtime integration.
source "$(dirname "$0")/lib.sh"

for f in docker-compose.yml docker-compose.example.yml entrypoint.sh config/settings.json CLAUDE.md; do
    text="$(cat "$REPO_ROOT/$f")"
    if grep -qi 'cortex' <<<"$text"; then
        fail "$f still references claude-cortex"
    fi
done

python3 - "$REPO_ROOT/config/settings.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    cfg = json.load(f)
assert "hooks" not in cfg, cfg
PY

if grep -q 'claude mcp add' "$REPO_ROOT/entrypoint.sh"; then
    fail "entrypoint still registers an MCP server"
fi
