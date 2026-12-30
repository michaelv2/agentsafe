#!/usr/bin/env bash
# Item 9: separate writable host-side shared state (HF cache, Cortex, venvs).
source "$(dirname "$0")/lib.sh"

local_compose="$(cat "$REPO_ROOT/docker-compose.yml")"
example_compose="$(cat "$REPO_ROOT/docker-compose.example.yml")"

for name in docker-compose.yml docker-compose.example.yml; do
    f="$REPO_ROOT/$name"
    text="$(cat "$f")"
    assert_not_contains "$text" "~/.cache/huggingface:/home/claude/.cache/huggingface" \
        "$name still mounts the host HuggingFace cache writable"
    assert_not_contains "$text" "~/.claude-cortex:/home/claude/.claude-cortex" \
        "$name still mounts the host Cortex store writable"
    assert_not_contains "$text" "./data/venvs:/home/claude/venvs" \
        "$name still mounts the shared data/venvs directory"
done

assert_contains "$local_compose" "./data/huggingface-cache:/home/claude/.cache/huggingface" \
    "docker-compose.yml does not use a container-specific HF cache"
assert_contains "$local_compose" "./data/claude-cortex:/home/claude/.claude-cortex" \
    "docker-compose.yml does not use a container-specific Cortex store"
for p in oracle memoize fintools edgaR yt-queue LLM-caddy SS-caddy; do
    assert_contains "$local_compose" "./data/venvs/${p}:/home/claude/venvs/${p}" \
        "docker-compose.yml does not mount venv per project for ${p}"
done

# Launchers mount only the named projects' venv directories, never the shared parent.
repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
write_fake_vibe_config "$home"
mkdir -p "$home/projects/demo" "$home/projects/other"
bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
install_fake_docker "$bin" "$log"
for script in vibe.sh opencode.sh; do
    : > "$log"
    (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash "scripts/$script" demo --shell >/dev/null)
    args="$(read_fake_docker_log "$log")"
    assert_contains "$args" "$repo/data/venvs/demo:/home/claude/venvs/demo" \
        "$script did not mount the named project's venv"
    assert_not_contains "$args" "$repo/data/venvs:/home/claude/venvs" \
        "$script still mounts the shared venvs directory"
    assert_not_contains "$args" "/home/claude/venvs/other" \
        "$script mounted an unnamed project's venv"
done
