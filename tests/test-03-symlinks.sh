#!/usr/bin/env bash
# Item 3: root startup must not follow agent-created symlinks when fixing paths.
source "$(dirname "$0")/lib.sh"

entrypoint="$REPO_ROOT/entrypoint.sh"
if ! grep -q 'BASH_SOURCE' "$entrypoint"; then
    fail "entrypoint is not sourceable for isolated tests (would run root setup on source)"
fi

# Load function definitions only; the main guard keeps root setup from running.
# shellcheck source=/dev/null
source "$entrypoint"

home="$TEST_TMP/home/claude"
mkdir -p "$home"
CLAUDE_USER="$(id -un)"
CLAUDE_GROUP="$(id -gn)"
CLAUDE_HOME="$home"
VICTIM="$TEST_TMP/victim"
mkdir -p "$VICTIM"
chmod 755 "$VICTIM"

# 1. Managed directory symlink must be replaced, not followed.
rm -rf "$home/.local"
ln -s "$VICTIM" "$home/.local"
ensure_dir "$home/.local" 700
[[ -d "$home/.local" && ! -L "$home/.local" ]] || fail "managed directory symlink was not replaced"
assert_eq "$(stat -c '%a' "$VICTIM")" "755" "ensure_dir followed symlink and changed victim mode"
assert_eq "$(stat -c '%a' "$home/.local")" "700" "ensure_dir did not set managed directory mode"

# 2. Seed copy must replace a symlink destination rather than write through it.
seed="$TEST_TMP/seed"
printf 'dummy-credential-seed\n' > "$seed"
victim_file="$VICTIM/root-owned-target"
printf 'do-not-touch\n' > "$victim_file"
chmod 644 "$victim_file"
live="$home/.credentials.json"
ln -s "$victim_file" "$live"
seed_secret_file "$seed" "$live"
[[ -f "$live" && ! -L "$live" ]] || fail "credential destination is still a symlink"
assert_eq "$(cat "$victim_file")" "do-not-touch" "seed_secret_file wrote through symlink"
assert_eq "$(cat "$live")" "dummy-credential-seed" "credential seed not copied"
assert_eq "$(stat -c '%a' "$victim_file")" "644" "seed_secret_file changed victim mode"
assert_eq "$(stat -c '%a' "$live")" "600" "credential file is not mode 600"

# 3. .claude.json creation/merge must also replace a symlink atomically.
victim_json="$VICTIM/target.json"
printf '{"keep":true}\n' > "$victim_json"
chmod 644 "$victim_json"
claude_json="$home/.claude.json"
ln -s "$victim_json" "$claude_json"
ensure_claude_json "$claude_json"
[[ -f "$claude_json" && ! -L "$claude_json" ]] || fail ".claude.json is still a symlink"
assert_eq "$(cat "$victim_json")" '{"keep":true}' "claude json setup wrote through symlink"
assert_eq "$(cat "$claude_json")" '{"autoUpdates":false}' "claude json was not seeded"
assert_eq "$(stat -c '%a' "$victim_json")" "644" "claude json setup changed victim mode"

# 4. Existing regular .claude.json gets autoUpdates merged without following links.
printf '{"theme":"dark"}\n' > "$claude_json"
ensure_claude_json "$claude_json"
python3 - "$claude_json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
assert data.get("autoUpdates") is False, data
assert data.get("theme") == "dark", data
PY

# 5. Static guardrails: chown must not dereference links and files are replaced atomically.
if grep -Eq '(^|[[:space:]])/usr/bin/chown([[:space:]]+[^-[:space:]][^[:space:]]*)+[[:space:]]+"?\$' "$entrypoint"; then
    : # chown -h is expected; plain chown on dynamic paths is checked below
fi
if grep -Eq '/usr/bin/chown[[:space:]]+[^-][^[:space:]]*[[:space:]]+"\$\{?(CRED_LIVE|GIT_CRED_LIVE|CLAUDE_JSON)' "$entrypoint"; then
    fail "entrypoint still runs plain chown on a managed file path"
fi
