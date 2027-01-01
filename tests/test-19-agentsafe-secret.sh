#!/usr/bin/env bash
# agentsafe-secret: resolve tool/profile/project grants into a private env map.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
conf="$home/.config/agentsafe"
mkdir -p "$conf"
chmod 700 "$conf"
unset AGENTSAFE_SECRETS_DIR

write_secrets() {
    cat > "$conf/secrets.env" <<'EOF'
FIREWORKS_API_KEY_AGENTSAFE=fw-dev-secret
MISTRAL_API_KEY=mistral-secret
MISTRAL_STUDIO_API_KEY=studio-secret
FRED_API_KEY=fred-secret
FINANCIAL_DATA_API_KEY=fin-secret
UNUSED_KEY=unused-secret
EOF
    chmod 600 "$conf/secrets.env"
}

write_map() {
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
    - secret: FINANCIAL_DATA_API_KEY
      env: FINANCIAL_DATA_API_KEY
  another-finance-project:
    - secret: FRED_API_KEY
      env: FRED_API_KEY
  agentsafe-workflows: []
EOF
    chmod 600 "$conf/project-keys.yaml"
}

write_secrets
write_map
resolver="$repo/scripts/agentsafe-secret"
out="$TEST_TMP/out.env"

run_render() {
    (cd "$repo" && HOME="$home" "$resolver" "$@")
}

# OpenCode hosted profile gets its Fireworks key and project keys.
rm -f "$out"
render_out="$(run_render render --tool opencode --profile hosted --project fintools --out "$out" 2>&1)"
assert_eq "$(stat -c '%a' "$out")" "600" "rendered env file is not mode 600"
contents="$(cat "$out")"
assert_contains "$contents" "FIREWORKS_API_KEY=fw-dev-secret" "opencode hosted missing Fireworks key"
assert_contains "$contents" "FRED_API_KEY=fred-secret" "opencode missing FRED key"
assert_contains "$contents" "FINANCIAL_DATA_API_KEY=fin-secret" "opencode missing financial key"
assert_not_contains "$contents" "MISTRAL_API_KEY=" "opencode got Vibe key"
assert_not_contains "$contents" "UNUSED_KEY" "opencode got ungranted key"
assert_not_contains "$render_out" "fw-dev-secret" "resolver printed a secret value"
assert_not_contains "$render_out" "fred-secret" "resolver printed a project secret"

# OpenCode local profile gets no tool key.
rm -f "$out"
run_render render --tool opencode --profile local --project fintools --out "$out" >/dev/null
contents="$(cat "$out")"
assert_contains "$contents" "FRED_API_KEY=fred-secret" "local profile lost project key"
assert_not_contains "$contents" "FIREWORKS_API_KEY" "local profile got hosted key"

# Vibe gets its own keys plus project keys.
rm -f "$out"
run_render render --tool vibe --project fintools --out "$out" >/dev/null
contents="$(cat "$out")"
assert_contains "$contents" "MISTRAL_API_KEY=mistral-secret" "vibe missing Mistral key"
assert_contains "$contents" "MISTRAL_STUDIO_API_KEY=studio-secret" "vibe missing studio key"
assert_contains "$contents" "FRED_API_KEY=fred-secret" "vibe missing project key"
assert_not_contains "$contents" "FIREWORKS_API_KEY" "vibe got OpenCode key"

# Empty project list form works.
rm -f "$out"
run_render render --tool vibe --project agentsafe-workflows --out "$out" >/dev/null
contents="$(cat "$out")"
assert_contains "$contents" "MISTRAL_API_KEY=mistral-secret" "vibe tool key lost with empty project list"
assert_not_contains "$contents" "FRED_API_KEY" "empty project list got a project key"

# The older grant: mapping form remains accepted for compatibility.
cp "$conf/project-keys.yaml" "$TEST_TMP/map.direct"
python3 - "$conf/project-keys.yaml" <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    data = yaml.safe_load(f)
data["tools"]["vibe"] = {"grant": data["tools"]["vibe"]}
data["projects"]["agentsafe-workflows"] = {"grant": []}
with open(sys.argv[1], "w") as f:
    yaml.safe_dump(data, f)
PY
chmod 600 "$conf/project-keys.yaml"
rm -f "$out"
run_render render --tool vibe --project agentsafe-workflows --out "$out" >/dev/null
contents="$(cat "$out")"
assert_contains "$contents" "MISTRAL_API_KEY=mistral-secret" "grant mapping form lost Vibe key"
assert_not_contains "$contents" "FRED_API_KEY" "grant mapping form got a project key"
mv "$TEST_TMP/map.direct" "$conf/project-keys.yaml"
chmod 600 "$conf/project-keys.yaml"

# Multiple projects union their grants and dedupe FRED; repeatable secrets are deduped.
rm -f "$out"
run_render render --tool vibe --project fintools --project another-finance-project --out "$out" >/dev/null
contents="$(cat "$out")"
assert_eq "$(grep -c '^FRED_API_KEY=' "$out")" "1" "FRED key was duplicated"
assert_contains "$contents" "FINANCIAL_DATA_API_KEY=fin-secret" "union lost project key"

# A project not in the map gets no project keys.
rm -f "$out"
run_render render --tool vibe --project unnamed-project --out "$out" >/dev/null
contents="$(cat "$out")"
assert_not_contains "$contents" "FRED_API_KEY" "unmapped project got a key"

# get prints exactly one granted value for direnv/host scripts.
assert_eq "$(run_render get --project fintools FRED_API_KEY)" "fred-secret" "get project value wrong"
assert_eq "$(run_render get --tool vibe --project fintools MISTRAL_API_KEY)" "mistral-secret" "get tool value wrong"
assert_eq "$(run_render get --tool opencode --profile hosted --project fintools FIREWORKS_API_KEY)" "fw-dev-secret" "get mapped env name wrong"
if run_render get --tool opencode --profile local --project fintools FIREWORKS_API_KEY >/dev/null 2>&1; then
    fail "get returned ungranted hosted key for local profile"
fi
if run_render get --project fintools UNUSED_KEY >/dev/null 2>&1; then
    fail "get returned an ungranted secret"
fi

# exec runs a command with only granted keys in its environment.
exec_out="$(run_render exec --tool vibe --project fintools -- /bin/sh -c 'printf "%s|%s|%s" "$MISTRAL_API_KEY" "$FRED_API_KEY" "${FIREWORKS_API_KEY:-unset}"')"
assert_eq "$exec_out" "mistral-secret|fred-secret|unset" "exec environment wrong"

# Fail closed: missing profile, unknown profile, missing secret.
if run_render render --tool opencode --project fintools --out "$TEST_TMP/bad" >/dev/null 2>&1; then
    fail "resolver accepted opencode without a profile"
fi
if run_render render --tool opencode --profile nope --project fintools --out "$TEST_TMP/bad" >/dev/null 2>&1; then
    fail "resolver accepted an unknown profile"
fi
cp "$conf/project-keys.yaml" "$TEST_TMP/map.bak"
cat > "$conf/project-keys.yaml" <<'EOF'
version: 1
tools:
  vibe:
    grant:
      - secret: MISSING_SECRET
        env: MISSING_SECRET
EOF
chmod 600 "$conf/project-keys.yaml"
if run_render render --tool vibe --out "$TEST_TMP/bad" >/dev/null 2>&1; then
    fail "resolver accepted a missing secret"
fi
mv "$TEST_TMP/map.bak" "$conf/project-keys.yaml"

# Fail closed: loose permissions, symlinks, malformed secrets, bad map shape, unsafe output.
chmod 644 "$conf/secrets.env"
if run_render render --tool vibe --out "$TEST_TMP/bad" >/dev/null 2>&1; then
    fail "resolver accepted group/world-readable secrets"
fi
chmod 600 "$conf/secrets.env"
mv "$conf/secrets.env" "$TEST_TMP/secrets.bak"
ln -s "$TEST_TMP/secrets.bak" "$conf/secrets.env"
if run_render render --tool vibe --out "$TEST_TMP/bad" >/dev/null 2>&1; then
    fail "resolver accepted a symlinked secrets file"
fi
rm -f "$conf/secrets.env"
mv "$TEST_TMP/secrets.bak" "$conf/secrets.env"

cp "$conf/secrets.env" "$TEST_TMP/secrets.good"
printf 'FIREWORKS_API_KEY_AGENTSAFE="quoted"\n' > "$conf/secrets.env"
chmod 600 "$conf/secrets.env"
if run_render render --tool vibe --out "$TEST_TMP/bad" >/dev/null 2>&1; then
    fail "resolver accepted a quoted secret value"
fi
printf 'FIREWORKS_API_KEY_AGENTSAFE=ok extra\n' > "$conf/secrets.env"
chmod 600 "$conf/secrets.env"
if run_render render --tool vibe --out "$TEST_TMP/bad" >/dev/null 2>&1; then
    fail "resolver accepted whitespace in a secret value"
fi
cp "$TEST_TMP/secrets.good" "$conf/secrets.env"
chmod 600 "$conf/secrets.env"

cp "$conf/project-keys.yaml" "$TEST_TMP/map.good"
printf 'version: 1\ntools: {}\nprojects: {}\nunknown: true\n' > "$conf/project-keys.yaml"
chmod 600 "$conf/project-keys.yaml"
if run_render render --tool vibe --out "$TEST_TMP/bad" >/dev/null 2>&1; then
    fail "resolver accepted an unknown map field"
fi
cp "$TEST_TMP/map.good" "$conf/project-keys.yaml"
chmod 600 "$conf/project-keys.yaml"

ln -sf "$TEST_TMP/secrets.good" "$TEST_TMP/out-link"
if run_render render --tool vibe --out "$TEST_TMP/out-link" >/dev/null 2>&1; then
    fail "resolver wrote through a symlinked output"
fi
