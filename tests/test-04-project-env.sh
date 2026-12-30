#!/usr/bin/env bash
# Item 4: project .envrc must not enter root's environment; load it after dropping privileges.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
mkdir -p "$home/projects/demo"
write_fake_vibe_config "$home"
write_fake_opencode_config "$home"
cat > "$home/projects/demo/.envrc" <<'EOF'
export SAFE_VAR=hello
LD_PRELOAD=/workspace/projects/demo/payload.so
TRICK=$(touch /tmp/should-not-run)
# comment
source .venv/bin/activate
EOF

bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
captured="$TEST_TMP/captured-env"
captured_mode="$TEST_TMP/captured-mode"
install_fake_docker "$bin" "$log"
# Extend the fake docker to capture the mounted project-env file before exit.
cat > "$bin/docker" <<EOF
#!/usr/bin/env bash
printf '%s\0' "\$@" >> "$log"
prev=""
for arg in "\$@"; do
    if [[ "\$arg" == *:/run/agentsafe-env:ro ]]; then
        src="\${arg%%:/run/agentsafe-env:ro}"
        cp "\$src" "$captured"
        stat -c '%a' "\$src" > "$captured_mode"
    fi
    prev="\$arg"
done
exit 0
EOF
chmod +x "$bin/docker"

for script in vibe.sh opencode.sh; do
    rm -f "$log" "$captured" "$captured_mode"
    extra=()
    [[ "$script" == "opencode.sh" ]] && extra=(--profile test)
    (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash "scripts/$script" demo --shell "${extra[@]}" >/dev/null)
    args="$(read_fake_docker_log "$log")"
    assert_not_contains "$args" "--env-from-file" "$script still passes .envrc as container-wide env"
    assert_contains "$args" ":/run/agentsafe-env:ro" "$script does not mount the parsed env file"
    [[ -f "$captured" ]] || fail "$script did not mount a readable project env file"
    env_contents="$(cat "$captured")"
    assert_contains "$env_contents" "SAFE_VAR=hello" "$script lost a safe .envrc variable"
    assert_contains "$env_contents" "LD_PRELOAD=/workspace/projects/demo/payload.so" "$script lost an env variable"
    assert_not_contains "$env_contents" "source .venv" "$script wrote a host-only .envrc line"
    assert_not_contains "$env_contents" "export " "$script left export prefixes in the env file"
    assert_eq "$(cat "$captured_mode")" "600" "$script env file is not private"
    [[ ! -e /tmp/should-not-run ]] || fail "env parsing executed command substitution"
done

# The in-container wrapper loads the file only after the user drop.
wrapper="$repo/scripts/agentsafe-run"
[[ -x "$wrapper" ]] || fail "scripts/agentsafe-run wrapper is missing or not executable"
entrypoint="$(cat "$repo/entrypoint.sh")"
if grep -q 'agentsafe-env' "$repo/entrypoint.sh"; then
    fail "entrypoint reads the project env file as root"
fi
if ! grep -Eq 'exec[[:space:]]+/usr/sbin/gosu[[:space:]]+.*agentsafe-run' "$repo/entrypoint.sh"; then
    fail "entrypoint does not exec through agentsafe-run after dropping privileges"
fi
if ! grep -q 'agentsafe-run' "$repo/Dockerfile"; then
    fail "Dockerfile does not install agentsafe-run"
fi

envfile="$TEST_TMP/wrapper-env"
cat > "$envfile" <<'EOF'
WRAPPER_VAR=works
TRICK=$(touch /tmp/wrapper-trick)
EOF
out="$(AGENTSAFE_PROJECT_ENV_FILE="$envfile" "$wrapper" /bin/sh -c 'printf "%s|%s\n" "$WRAPPER_VAR" "$TRICK"')"
assert_eq "$out" 'works|$(touch /tmp/wrapper-trick)' "wrapper expanded variable content"
[[ ! -e /tmp/wrapper-trick ]] || fail "wrapper evaluated command substitution in env value"

# A symlinked env file must not be followed.
ln -s "$envfile" "$TEST_TMP/link-env"
out="$(AGENTSAFE_PROJECT_ENV_FILE="$TEST_TMP/link-env" "$wrapper" /bin/sh -c 'printf "%s" "${WRAPPER_VAR:-unset}"')"
assert_eq "$out" "unset" "wrapper followed a symlinked env file"
