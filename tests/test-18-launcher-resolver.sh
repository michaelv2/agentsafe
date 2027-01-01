#!/usr/bin/env bash
# Launchers resolve host keys through agentsafe-secret using project-keys.yaml.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
conf="$home/.config/agentsafe"
mkdir -p "$home/projects/fintools" "$home/projects/empty" "$conf"
chmod 700 "$conf"
unset AGENTSAFE_SECRETS_DIR
write_fake_vibe_config "$home"
write_fake_opencode_config "$home"
cp "$home/.config/opencode/opencode.test.json" "$home/.config/opencode/opencode.hosted.json"
cp "$home/.config/opencode/opencode.test.json" "$home/.config/opencode/opencode.local.json"

cat > "$home/projects/fintools/.envrc" <<'EOF'
export SAFE_VAR=hello
export FRED_API_KEY=project-old
EOF

cat > "$conf/secrets.env" <<'EOF'
FIREWORKS_API_KEY_AGENTSAFE=fw-secret
MISTRAL_API_KEY=mistral-secret
MISTRAL_STUDIO_API_KEY=studio-secret
FRED_API_KEY=fred-secret
UNUSED_KEY=unused-secret
EOF
chmod 600 "$conf/secrets.env"

cat > "$conf/project-keys.yaml" <<'EOF'
version: 1
tools:
  opencode:
    profiles:
      local: []
      hosted:
        - secret: FIREWORKS_API_KEY_AGENTSAFE
          env: FIREWORKS_API_KEY
  vibe:
    - secret: MISTRAL_API_KEY
      env: MISTRAL_API_KEY
    - secret: MISTRAL_STUDIO_API_KEY
      env: MISTRAL_STUDIO_API_KEY
projects:
  fintools:
    - secret: FRED_API_KEY
      env: FRED_API_KEY
  empty: []
EOF
chmod 600 "$conf/project-keys.yaml"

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

run_launcher() {
    local script="$1"; shift
    (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash "scripts/$script" "$@" 2>&1)
}

# OpenCode hosted: resolver tool key + project key, overriding project .envrc.
rm -f "$log" "$captured" "$captured_mode"
output="$(run_launcher opencode.sh fintools --profile hosted --shell)"
args="$(read_fake_docker_log "$log")"
assert_contains "$args" ":/run/agentsafe-env:ro" "opencode did not mount resolved env"
assert_eq "$(cat "$captured_mode")" "600" "opencode env file is not mode 600"
contents="$(cat "$captured")"
assert_contains "$contents" "FIREWORKS_API_KEY=fw-secret" "opencode hosted missing resolver key"
assert_contains "$contents" "SAFE_VAR=hello" "opencode lost project .envrc variable"
got_fred="$(awk -F= '$1 == "FRED_API_KEY" { value = $2 } END { print value }' "$captured")"
assert_eq "$got_fred" "fred-secret" "resolver key did not override project .envrc"
assert_not_contains "$contents" "MISTRAL_API_KEY" "opencode got Vibe key"
assert_not_contains "$contents" "UNUSED_KEY" "opencode got ungranted key"
assert_not_contains "$output" "fw-secret" "opencode printed a secret"
assert_not_contains "$args" "fw-secret" "opencode passed a secret in docker args"

# OpenCode local: no hosted tool key, project grant still applies.
rm -f "$log" "$captured" "$captured_mode"
run_launcher opencode.sh fintools --profile local --shell >/dev/null
contents="$(cat "$captured")"
assert_contains "$contents" "FRED_API_KEY=fred-secret" "opencode local missing project key"
assert_not_contains "$contents" "FIREWORKS_API_KEY" "opencode local got hosted key"

# Vibe: resolver supplies its Mistral keys (and satisfies the key check), plus project key.
rm -f "$log" "$captured" "$captured_mode"
run_launcher vibe.sh fintools >/dev/null
args="$(read_fake_docker_log "$log")"
assert_contains "$args" ":/run/agentsafe-env:ro" "vibe did not mount resolved env"
contents="$(cat "$captured")"
assert_contains "$contents" "MISTRAL_API_KEY=mistral-secret" "vibe missing resolver Mistral key"
assert_contains "$contents" "MISTRAL_STUDIO_API_KEY=studio-secret" "vibe missing Studio key"
assert_contains "$contents" "FRED_API_KEY=fred-secret" "vibe missing project key"
assert_not_contains "$contents" "FIREWORKS_API_KEY" "vibe got OpenCode key"

# Unmapped/empty project gets no project key but still gets Vibe's tool key.
rm -f "$log" "$captured" "$captured_mode"
run_launcher vibe.sh empty >/dev/null
contents="$(cat "$captured")"
assert_contains "$contents" "MISTRAL_API_KEY=mistral-secret" "vibe tool key missing for empty project"
assert_not_contains "$contents" "FRED_API_KEY" "empty project got a key"

# Vibe without a Mistral grant and without legacy .env fails early.
cp "$conf/project-keys.yaml" "$TEST_TMP/map.good"
python3 - "$conf/project-keys.yaml" <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    data = yaml.safe_load(f)
data["tools"]["vibe"] = []
with open(sys.argv[1], "w") as f:
    yaml.safe_dump(data, f)
PY
chmod 600 "$conf/project-keys.yaml"
rm -f "$repo/data/vibe/.env" "$log"
if run_launcher vibe.sh fintools >/dev/null; then
    fail "vibe launched without any Mistral key"
fi
mv "$TEST_TMP/map.good" "$conf/project-keys.yaml"
chmod 600 "$conf/project-keys.yaml"

# Invalid secrets store fails closed before docker starts.
cp "$conf/secrets.env" "$TEST_TMP/secrets.good"
printf 'FIREWORKS_API_KEY_AGENTSAFE="quoted"\n' > "$conf/secrets.env"
chmod 600 "$conf/secrets.env"
: > "$log"
if run_launcher opencode.sh fintools --profile hosted --shell >/dev/null; then
    fail "opencode launched with malformed secrets store"
fi
assert_eq "$(read_fake_docker_log "$log")" "" "docker ran despite resolver failure"
cp "$TEST_TMP/secrets.good" "$conf/secrets.env"
chmod 600 "$conf/secrets.env"
