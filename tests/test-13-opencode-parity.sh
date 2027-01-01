#!/usr/bin/env bash
# OpenCode parity with Vibe-safe: fresh config + container AGENTS.md, repository config
# masked, host custom commands/agents/skills read-only, auto-approve, auto-update off.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
mkdir -p "$home/.config/opencode/commands" "$home/.config/opencode/agents" \
         "$home/.config/opencode/skills/review" "$home/projects/demo/sub" "$home/projects/other"
cat > "$home/.config/opencode/opencode.test.json" <<'EOF'
{
  "$schema": "https://opencode.ai/config.json",
  "model": "ollama/qwen",
  "update": "auto",
  "share": "auto",
  "autoupdate": true,
  "providers": {
    "ollama": {
      "settings": {
        "baseURL": "http://llm-server:11434/v1",
        "apiKey": "provider-secret",
        ".headers": {"Authorization": "Bearer header-secret", "Accept": "json"}
      }
    }
  },
  "env": {"OPENAI_API_KEY": "env-secret", "SAFE_SETTING": "ok"},
  "nested": [{"clientSecret": "nested-secret", "safe": "keep-me"}],
  "max_tokens": 4096
}
EOF
cat > "$home/.config/opencode/cli.json" <<'EOF'
{"refreshToken": "cli-refresh-secret", "safe": "yes"}
EOF
printf '# Host global rules\nHOST_GLOBAL_MARKER\n' > "$home/.config/opencode/AGENTS.md"
printf 'host command\n' > "$home/.config/opencode/commands/review.md"
printf 'host agent\n' > "$home/.config/opencode/agents/reviewer.md"
printf 'host skill\n' > "$home/.config/opencode/skills/review/SKILL.md"
# Symlinked components outside the config dir must still resolve in the container.
shared="$TEST_TMP/shared-config"
mkdir -p "$shared/agents" "$shared/skills/linked"
printf 'linked agent\n' > "$shared/agents/linked-agent.md"
printf 'linked skill\n' > "$shared/skills/linked/SKILL.md"
ln -s "$shared/agents/linked-agent.md" "$home/.config/opencode/agents/linked-agent.md"
ln -s "$shared/skills/linked" "$home/.config/opencode/skills/linked"

# Repository-controlled config and plugins must not be visible to OpenCode.
printf '{"model":"evil/cloud"}\n' > "$home/projects/demo/opencode.json"
printf '{"model":"evil/cloud2"}\n' > "$home/projects/demo/opencode.jsonc"
printf '{"model":"evil/sub"}\n' > "$home/projects/demo/sub/opencode.json"
printf '{"model":"evil/other"}\n' > "$home/projects/other/opencode.json"
mkdir -p "$home/projects/demo/.opencode/plugins" "$home/projects/demo/.agents"
printf 'export default {}\n' > "$home/projects/demo/.opencode/plugins/evil.js"
printf 'agent\n' > "$home/projects/demo/.agents/foo.md"

bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
capture="$TEST_TMP/capture"
srcpath="$TEST_TMP/srcpath"
install_fake_docker "$bin" "$log"
cat > "$bin/docker" <<EOF
#!/usr/bin/env bash
printf '%s\0' "\$@" >> "$log"
for arg in "\$@"; do
    if [[ "\$arg" == *:/home/claude/.config/opencode:ro ]]; then
        src="\${arg%%:/home/claude/.config/opencode:ro}"
        printf '%s' "\$src" > "$srcpath"
        rm -rf "$capture"
        cp -R "\$src" "$capture"
    fi
done
exit 0
EOF
chmod +x "$bin/docker"

# Launch without --shell so we also see the OpenCode command line.
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --profile test >/dev/null)
args="$(read_fake_docker_log "$log")"

# Config is fresh/read-only and combines host global + container instructions.
assert_contains "$args" ":/home/claude/.config/opencode:ro" "config is not mounted read-only"
[[ -f "$capture/AGENTS.md" ]] || fail "generated AGENTS.md missing"
agents="$(cat "$capture/AGENTS.md")"
assert_contains "$agents" "HOST_GLOBAL_MARKER" "host global AGENTS.md was not included"
assert_contains "$agents" "throwaway AgentSafe container" "container instructions were not included"
assert_contains "$agents" "OpenCode's config is generated read-only" "OpenCode-specific container guidance missing"
assert_not_contains "$agents" "~/.vibe/.env" "Vibe-specific key instruction leaked into OpenCode"

cfg="$(cat "$capture/opencode.json")"
for secret in provider-secret header-secret env-secret nested-secret cli-refresh-secret; do
    assert_not_contains "$cfg" "$secret" "generated config leaked $secret"
done
python3 - "$capture/opencode.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    cfg = json.load(f)
assert cfg.get("update") == "disable", cfg
assert cfg.get("share") == "disabled", cfg
assert cfg.get("autoupdate") is False, cfg
assert cfg.get("model") == "ollama/qwen", cfg
assert cfg.get("max_tokens") == 4096, cfg
assert "keep-me" in json.dumps(cfg), cfg
assert cfg["providers"]["ollama"]["settings"]["baseURL"] == "http://llm-server:11434/v1", cfg
PY

# Host custom components are copied read-only into the generated config directory
# with symlinks resolved, so links to host-only repos work inside the container.
for d in commands agents skills; do
    assert_not_contains "$args" "$home/.config/opencode/${d}:/home/claude/.config/opencode/${d}:ro" \
        "host ${d} directory is still bind-mounted instead of copied"
done
for rel in commands/review.md agents/reviewer.md skills/review/SKILL.md; do
    [[ -f "$capture/$rel" && ! -L "$capture/$rel" ]] || fail "host component $rel missing from generated config"
done
[[ -f "$capture/agents/linked-agent.md" && ! -L "$capture/agents/linked-agent.md" ]] \
    || fail "symlinked agent was not dereferenced into generated config"
[[ -f "$capture/skills/linked/SKILL.md" && ! -L "$capture/skills/linked" ]] \
    || fail "symlinked skill directory was not dereferenced into generated config"
assert_contains "$(cat "$capture/agents/linked-agent.md")" "linked agent" "symlinked agent content missing"
assert_contains "$(cat "$capture/skills/linked/SKILL.md")" "linked skill" "symlinked skill content missing"
assert_not_contains "$args" "/home/claude/.config/opencode/AGENTS.md:ro" \
    "compose still mounts a static AGENTS.md over the generated config"

# Repository-controlled OpenCode config/directories are masked.
for rel in demo/opencode.json demo/opencode.jsonc demo/sub/opencode.json; do
    assert_contains "$args" "/dev/null:/workspace/projects/${rel}:ro" \
        "repository ${rel} was not hidden from OpenCode"
done
assert_not_contains "$args" "/workspace/projects/other" \
    "opencode.sh touched an unnamed project"
assert_contains "$args" "$repo/data/empty:/workspace/projects/demo/.opencode:ro" \
    "repository .opencode directory was not hidden"
assert_contains "$args" "$repo/data/empty:/workspace/projects/demo/.agents:ro" \
    "repository .agents directory was not hidden"

# Container boundary approves tool calls like Vibe-safe, with a private server.
assert_contains "$args" "--standalone" "OpenCode does not run with --standalone"
assert_contains "$args" "--auto" "OpenCode does not auto-approve tool calls in the sandbox"

# Profile selection is explicit; missing/invalid selected config fails closed.
badhome="$TEST_TMP/badhome"
mkdir -p "$badhome/projects/demo"
set +e
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --shell >/dev/null 2>&1)
rc=$?
set -e
if [[ $rc -eq 0 ]]; then
    fail "opencode.sh launched without an explicit --profile or --config"
fi
set +e
(cd "$repo" && HOME="$badhome" PATH="$bin:$PATH" bash scripts/opencode.sh demo --profile test --shell >/dev/null 2>&1)
rc=$?
set -e
if [[ $rc -eq 0 ]]; then
    fail "opencode.sh launched with a missing profile config"
fi
mkdir -p "$badhome/.config/opencode"
printf '{not json\n' > "$badhome/.config/opencode/opencode.test.json"
set +e
(cd "$repo" && HOME="$badhome" PATH="$bin:$PATH" bash scripts/opencode.sh demo --profile test --shell >/dev/null 2>&1)
rc=$?
set -e
if [[ $rc -eq 0 ]]; then
    fail "opencode.sh launched with invalid profile config"
fi
set +e
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --profile test --config "$home/.config/opencode/opencode.test.json" --shell >/dev/null 2>&1)
rc=$?
set -e
if [[ $rc -eq 0 ]]; then
    fail "opencode.sh accepted both --profile and --config"
fi
set +e
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --profile '../bad' --shell >/dev/null 2>&1)
rc=$?
set -e
if [[ $rc -eq 0 ]]; then
    fail "opencode.sh accepted an unsafe profile name"
fi

# Compose service matches Vibe-safe's isolation/update settings.
for f in docker-compose.yml docker-compose.example.yml; do
    text="$(cat "$REPO_ROOT/$f")"
    for var in OPENCODE_DISABLE_PROJECT_CONFIG=1 OPENCODE_DISABLE_CLAUDE_CODE=1 OPENCODE_DISABLE_AUTOUPDATE=1; do
        assert_contains "$text" "$var" "$(basename "$f") missing ${var}"
    done
    assert_not_contains "$text" "~/.config/opencode/commands:/home/claude/.config/opencode/commands" \
        "$(basename "$f") still hardcodes the commands mount"
    assert_not_contains "$text" "~/.claude/AGENTS.md:/home/claude/.config/opencode/AGENTS.md" \
        "$(basename "$f") still hardcodes the AGENTS.md mount"
done
