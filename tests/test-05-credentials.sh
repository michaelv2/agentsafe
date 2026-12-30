#!/usr/bin/env bash
# Item 5: move secret seeds out of ~/projects, mask secret files in the main container,
# and add explicit convenience denylist entries.
source "$(dirname "$0")/lib.sh"

# Secret seeds must not live under the repository tree mounted into agents.
for f in "$REPO_ROOT/docker-compose.yml" "$REPO_ROOT/docker-compose.example.yml"; do
    text="$(cat "$f")"
    assert_not_contains "$text" "config/.credentials.json" "$(basename "$f") still mounts seed from repo config"
    assert_not_contains "$text" "config/git-credentials" "$(basename "$f") still mounts git credentials from repo config"
    assert_not_contains "$text" "config/authorized_keys" "$(basename "$f") still mounts authorized_keys from repo config"
    assert_not_contains "$text" "config/.env" "$(basename "$f") still reads .env from repo config"
    assert_contains "$text" ".config/agentsafe" "$(basename "$f") does not reference the host secrets directory"
done

# Main container must mask secret files in writable projects (same idea as throwaway launchers).
compose="$(cat "$REPO_ROOT/docker-compose.yml")"
assert_contains "$compose" "/dev/null:/workspace/projects/memoize/.env:ro" "main compose does not mask memoize/.env"
assert_contains "$compose" "/dev/null:/workspace/projects/yt-queue/.env:ro" "main compose does not mask yt-queue/.env"
assert_contains "$compose" "/dev/null:/workspace/projects/fintools/.envrc:ro" "main compose does not mask fintools/.envrc"

# start.sh must check the host secrets directory.
start="$(cat "$REPO_ROOT/scripts/start.sh")"
assert_contains "$start" ".config/agentsafe" "start.sh does not check the host secrets directory"
assert_not_contains "$start" 'config/.credentials.json' "start.sh still checks repo config credentials"
assert_not_contains "$start" 'config/git-credentials' "start.sh still checks repo config git credentials"
assert_not_contains "$start" 'config/authorized_keys' "start.sh still checks repo config authorized_keys"

# setup-host.sh must create placeholders in the host secrets directory, not the repo.
srepo="$TEST_TMP/repo"
make_script_repo "$srepo"
mkdir -p "$srepo/scripts"
cp "$REPO_ROOT/scripts/setup-host.sh" "$srepo/scripts/setup-host.sh"
shome="$TEST_TMP/home"
mkdir -p "$shome"
sbin="$TEST_TMP/bin"
mkdir -p "$sbin"
for cmd in docker nvidia-ctk nvidia-smi; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$sbin/$cmd"
    chmod +x "$sbin/$cmd"
done
(cd "$srepo" && HOME="$shome" PATH="$sbin:$PATH" bash scripts/setup-host.sh >/dev/null)
[[ -f "$shome/.config/agentsafe/.credentials.json" ]] || fail "setup-host.sh did not create credentials placeholder in secrets dir"
[[ -f "$shome/.config/agentsafe/git-credentials" ]] || fail "setup-host.sh did not create git credentials placeholder in secrets dir"
[[ -f "$shome/.config/agentsafe/.env" ]] || fail "setup-host.sh did not create .env placeholder in secrets dir"
[[ -f "$shome/.config/agentsafe/authorized_keys" ]] || fail "setup-host.sh did not create authorized_keys placeholder in secrets dir"
[[ ! -e "$srepo/config/.credentials.json" ]] || fail "setup-host.sh wrote secrets into the repo tree"

# Convenience denylists must at least cover the seed and live credential names.
python3 - "$REPO_ROOT/config/settings.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    cfg = json.load(f)
deny = "\n".join(cfg["permissions"]["deny"])
for pat in (".credentials", ".git-credentials", ".credentials-seed", ".git-credentials-seed"):
    assert pat in deny, (pat, deny)
PY
aiexclude="$(cat "$REPO_ROOT/config/.aiexclude")"
for pat in ".credentials" ".git-credentials" ".credentials-seed" ".git-credentials-seed"; do
    assert_contains "$aiexclude" "$pat" ".aiexclude missing $pat"
done
