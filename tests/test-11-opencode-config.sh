#!/usr/bin/env bash
# Item 11: generate fresh sanitized OpenCode config per launch and mount it read-only.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
write_fake_vibe_config "$home"
mkdir -p "$home/.config/opencode" "$home/projects/demo"
cat > "$home/.config/opencode/opencode.json" <<'EOF'
{
  "provider": {"cloud": {"options": {"apiKey": "sk-secret-value", "baseURL": "http://example"}}},
  "mcp": {"x": {"headers": {"Authorization": "Bearer secret-header", "X-Api-Key": "hdr-secret", "Accept": "json"}}},
  "token": "top-token",
  "accessToken": "access-token",
  "nested": [{"clientSecret": "nested-secret", "safe": "keep-me"}],
  "path": "~/projects/demo",
  "max_tokens": 4096
}
EOF
cat > "$home/.config/opencode/cli.json" <<'EOF'
{"refreshToken": "refresh-secret", "auth": {"token": "auth-token", "safe": "yes"}, "apiKey": "cli-secret"}
EOF
printf '{"serviceToken":"service-secret"}\n' > "$home/.config/opencode/service.json"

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

(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --shell --config "$home/.config/opencode/opencode.json" >/dev/null)
args="$(read_fake_docker_log "$log")"
assert_contains "$args" ":/home/claude/.config/opencode:ro" "opencode config is not mounted read-only"
assert_not_contains "$args" "data/opencode-config" "opencode.sh still mounts persistent data/opencode-config"
[[ -f "$capture/opencode.json" ]] || fail "captured opencode config missing"
cfg="$(cat "$capture/opencode.json")"
for secret in sk-secret-value secret-header hdr-secret top-token access-token nested-secret refresh-secret; do
    assert_not_contains "$cfg" "$secret" "opencode.json leaked $secret"
done
assert_contains "$cfg" "max_tokens" "opencode.json lost a non-secret setting"
assert_contains "$cfg" "keep-me" "opencode.json lost a safe nested value"
assert_contains "$cfg" "/workspace/projects/demo" "opencode.json did not rewrite ~/projects"
[[ -f "$capture/cli.json" ]] || fail "captured cli.json missing"
cli="$(cat "$capture/cli.json")"
for secret in refresh-secret auth-token cli-secret; do
    assert_not_contains "$cli" "$secret" "cli.json leaked $secret"
done
assert_contains "$cli" "yes" "cli.json lost safe setting"
[[ ! -e "$capture/service.json" ]] || fail "service.json was copied into the container config"
src="$(cat "$srcpath")"
[[ ! -e "$src" ]] || fail "temporary OpenCode config dir was not removed after exit"

# A new launch picks up host changes fresh instead of reusing persistent state.
python3 - "$home/.config/opencode/opencode.json" <<'PY'
import json, sys
p = sys.argv[1]
with open(p) as f:
    d = json.load(f)
d["fresh"] = "new-launch"
with open(p, "w") as f:
    json.dump(d, f)
PY
: > "$log"
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --shell --config "$home/.config/opencode/opencode.json" >/dev/null)
cfg="$(cat "$capture/opencode.json")"
assert_contains "$cfg" "new-launch" "second launch did not regenerate config from host"

# Compose files must not mount the persistent writable config directory.
for f in "$REPO_ROOT/docker-compose.yml" "$REPO_ROOT/docker-compose.example.yml"; do
    assert_not_contains "$(cat "$f")" "./data/opencode-config:/home/claude/.config/opencode" \
        "$(basename "$f") still mounts writable data/opencode-config"
done
