#!/usr/bin/env bash
# Global opencode-safe env file: allowlisted keys load after gosu, override
# project .envrc values, never enter docker args, and fail closed on unsafe files.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
mkdir -p "$home/projects/demo" "$home/.config/agentsafe"
chmod 700 "$home/.config/agentsafe"
write_fake_vibe_config "$home"
write_fake_opencode_config "$home"
cat > "$home/projects/demo/.envrc" <<'EOF'
export SAFE_VAR=hello
export FIREWORKS_API_KEY=project-secret
EOF

bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
captured="$TEST_TMP/captured-env"
captured_mode="$TEST_TMP/captured-mode"
install_fake_docker "$bin" "$log"
cat > "$bin/docker" <<EOF
#!/usr/bin/env bash
printf '%s\0' "\$@" >> "$log"
for arg in "\$@"; do
    if [[ "\$arg" == *:/run/agentsafe-env:ro ]]; then
        src="\${arg%%:/run/agentsafe-env:ro}"
        cp "\$src" "$captured"
        stat -c '%a' "\$src" > "$captured_mode"
    fi
done
exit 0
EOF
chmod +x "$bin/docker"

global_env="$home/.config/agentsafe/opencode.env"
cat > "$global_env" <<'EOF'
# host-only keys
FIREWORKS_API_KEY=global-secret
EOF
chmod 600 "$global_env"
: > "$log"
output="$(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --profile test --shell 2>&1)"
args="$(read_fake_docker_log "$log")"
assert_contains "$args" ":/run/agentsafe-env:ro" "global env file was not mounted"
[[ -f "$captured" ]] || fail "global env file was not passed to the container"
contents="$(cat "$captured")"
assert_contains "$contents" "SAFE_VAR=hello" "project .envrc variable was lost"
got="$(awk -F= '$1 == "FIREWORKS_API_KEY" { value = $2 } END { print value }' "$captured")"
assert_eq "$got" "global-secret" "global opencode.env did not override project .envrc"
assert_eq "$(cat "$captured_mode")" "600" "env file is not private"
assert_not_contains "$args" "global-secret" "global key appeared in docker arguments"
assert_not_contains "$output" "global-secret" "global key appeared in launcher output"
assert_not_contains "$output" "project-secret" "project key appeared in launcher output"

# Without any project .envrc, the global file alone still creates the private map.
rm -f "$home/projects/demo/.envrc" "$captured" "$captured_mode"
: > "$log"
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --profile test --shell >/dev/null 2>&1)
args="$(read_fake_docker_log "$log")"
assert_contains "$args" ":/run/agentsafe-env:ro" "global env file alone was not mounted"
assert_eq "$(cat "$captured_mode")" "600" "standalone env file is not private"

# Vibe does not read the OpenCode-only global file.
rm -f "$captured" "$captured_mode"
: > "$log"
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/vibe.sh demo --shell >/dev/null 2>&1)
args="$(read_fake_docker_log "$log")"
assert_not_contains "$args" ":/run/agentsafe-env:ro" "vibe loaded the OpenCode global env file"

# Refuse symlinks, loose permissions, malformed lines, empty values and non-allowlisted keys.
run_bad() {
    local desc="$1"
    if (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --profile test --shell >/dev/null 2>&1); then
        fail "opencode.sh accepted $desc"
    fi
}
ln -sf /etc/hostname "$TEST_TMP/link.env"
rm -f "$global_env"
ln -s "$TEST_TMP/link.env" "$global_env"
run_bad "a symlinked opencode.env"
rm -f "$global_env"
printf 'FIREWORKS_API_KEY=loose\n' > "$global_env"
chmod 644 "$global_env"
run_bad "a group/world-readable opencode.env"
chmod 600 "$global_env"
printf 'FIREWORKS_API_KEY=\n' > "$global_env"
run_bad "an empty key value"
printf 'FIREWORKS_API_KEY="quoted"\n' > "$global_env"
run_bad "a quoted key value"
printf 'FIREWORKS_API_KEY=ok extra\n' > "$global_env"
run_bad "a value containing whitespace"
printf 'OPENAI_API_KEY=not-allowed\n' > "$global_env"
run_bad "a non-allowlisted key"
printf 'SYSTEM=$(touch /tmp/should-not-run)\n' > "$global_env"
run_bad "a non-allowlisted command substitution"
[[ ! -e /tmp/should-not-run ]] || fail "global env parsing executed a command"
