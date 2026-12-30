#!/usr/bin/env bash
# Shared helpers for AgentSafe shell tests. No live secrets or containers are touched.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/agentsafe-test.XXXXXX")"
cleanup() {
    rm -rf "$TEST_TMP"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_eq() {
    local got="$1" want="$2" msg="${3:-values differ}"
    if [[ "$got" != "$want" ]]; then
        fail "$msg (got: '$got', want: '$want')"
    fi
}

assert_contains() {
    local haystack="$1" needle="$2" msg="${3:-missing expected text}"
    if [[ "$haystack" != *"$needle"* ]]; then
        fail "$msg (missing: '$needle')"
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" msg="${3:-unexpected text present}"
    if [[ "$haystack" == *"$needle"* ]]; then
        fail "$msg (found: '$needle')"
    fi
}

# Create a temporary copy of the non-secret repository files that host scripts use.
# Scripts cd to their own parent directory, so tests run them from this copy rather
# than writing data/ into the real checkout.
make_script_repo() {
    local dst="$1"
    mkdir -p "$dst"
    cp -R "$REPO_ROOT/scripts" "$dst/scripts"
    cp -R "$REPO_ROOT/vibe" "$dst/vibe"
    cp -R "$REPO_ROOT/opencode" "$dst/opencode"
    cp "$REPO_ROOT/entrypoint.sh" "$dst/entrypoint.sh"
    cp "$REPO_ROOT/Dockerfile" "$dst/Dockerfile"
    cp "$REPO_ROOT/docker-compose.example.yml" "$dst/docker-compose.example.yml"
    if [[ -f "$REPO_ROOT/docker-compose.yml" ]]; then
        cp "$REPO_ROOT/docker-compose.yml" "$dst/docker-compose.yml"
    fi
    mkdir -p "$dst/config"
    cp "$REPO_ROOT/config/settings.json" "$dst/config/settings.json"
    cp "$REPO_ROOT/config/.aiexclude" "$dst/config/.aiexclude"
}

# Write a fake Vibe host config that satisfies the launch preconditions.
write_fake_vibe_config() {
    local home="$1"
    mkdir -p "$home/.vibe"
    cat > "$home/.vibe/config.toml" <<'EOF'
[tools.read_file]
denylist = ["**/.env", "**/.env.*", "**/.env~", "**/.envrc", "**/.envrc.*", "**/.bashrc_env", "**/.bashrc_env~"]
[tools.write_file]
denylist = ["**/.env", "**/.env.*", "**/.env~", "**/.envrc", "**/.envrc.*", "**/.bashrc_env", "**/.bashrc_env~"]
[tools.edit]
denylist = ["**/.env", "**/.env.*", "**/.env~", "**/.envrc", "**/.envrc.*", "**/.bashrc_env", "**/.bashrc_env~"]
EOF
    echo "# host agents" > "$home/.vibe/AGENTS.md"
}

# Write a minimal fake OpenCode host config for launch tests.
write_fake_opencode_config() {
    local home="$1"
    mkdir -p "$home/.config/opencode"
    cat > "$home/.config/opencode/opencode.test.json" <<'EOF'
{"$schema": "https://opencode.ai/config.json", "model": "ollama/test", "providers": {}}
EOF
    printf '# host agents\n' > "$home/.config/opencode/AGENTS.md"
}

# Install a fake docker binary that records its arguments and exits 0.
install_fake_docker() {
    local bin="$1" log="$2"
    mkdir -p "$bin"
    cat > "$bin/docker" <<EOF
#!/usr/bin/env bash
printf '%s\0' "\$@" >> "$log"
exit 0
EOF
    chmod +x "$bin/docker"
}

# Read the NUL-separated fake docker log as a readable argument list.
read_fake_docker_log() {
    local log="$1"
    [[ -f "$log" ]] || { printf ''; return 0; }
    tr '\0' '\n' < "$log"
}
