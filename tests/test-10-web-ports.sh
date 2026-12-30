#!/usr/bin/env bash
# Item 10: remove the published web app port range; keep SSH only.
source "$(dirname "$0")/lib.sh"

for f in "$REPO_ROOT/docker-compose.yml" "$REPO_ROOT/docker-compose.example.yml"; do
    text="$(cat "$f")"
    assert_not_contains "$text" "8025" "$(basename "$f") still mentions the web port range"
    assert_not_contains "$text" "8025-8050" "$(basename "$f") still publishes the web port range"
done

dockerfile="$(cat "$REPO_ROOT/Dockerfile")"
assert_not_contains "$dockerfile" "EXPOSE 8025" "Dockerfile still exposes the web port range"

start="$(cat "$REPO_ROOT/scripts/start.sh")"
assert_not_contains "$start" "WEB_PORTS" "start.sh still inspects web app ports"
assert_not_contains "$start" "Web app ports" "start.sh still prints web app port status"
assert_not_contains "$start" "8025" "start.sh still references web app ports"

# Compose config must expose only SSH for the main service.
if command -v docker >/dev/null 2>&1; then
    out="$(cd "$REPO_ROOT" && CLAUDE_UID="$(id -u)" CLAUDE_GID="$(id -g)" \
        docker compose -f docker-compose.example.yml config 2>/dev/null || true)"
    if [[ -n "$out" ]]; then
        assert_contains "$out" "published: \"2222\"" "compose example does not publish SSH 2222"
        assert_not_contains "$out" "8025" "compose example still renders web ports"
    fi
fi
