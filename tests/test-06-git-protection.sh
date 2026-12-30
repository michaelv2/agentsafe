#!/usr/bin/env bash
# Item 6: whole .git read-only for writable projects, reject gitfile/commondir, harden host integrity check.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
write_fake_vibe_config "$home"
write_fake_opencode_config "$home"
proj="$home/projects/demo"
mkdir -p "$proj/.git/hooks" "$proj/.git/info"
printf 'ref: refs/heads/main\n' > "$proj/.git/HEAD"
printf '[core]\n\trepositoryformatversion = 0\n' > "$proj/.git/config"
bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
install_fake_docker "$bin" "$log"

for script in vibe.sh opencode.sh; do
    : > "$log"
    extra=()
    [[ "$script" == "opencode.sh" ]] && extra=(--profile test)
    (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash "scripts/$script" demo --shell "${extra[@]}" >/dev/null)
    args="$(read_fake_docker_log "$log")"
    assert_contains "$args" "-v" "$script did not pass docker -v flags"
    expected="$proj/.git:/workspace/projects/demo/.git:ro"
    assert_contains "$args" "$expected" "$script did not mount the whole .git directory read-only"
done

# Reject .git file (worktree/submodule), symlink, and commondir.
cp -a "$home/projects/demo" "$home/projects/gitfile-proj"
rm -rf "$home/projects/gitfile-proj/.git"
printf 'gitdir: /tmp/other/.git/worktrees/demo\n' > "$home/projects/gitfile-proj/.git"
ln -s demo "$home/projects/gitlink-proj"
ln -s "$home/projects/demo/.git" "$home/projects/demo/.git-link"
cp -a "$home/projects/demo" "$home/projects/commondir-proj"
printf '../other/.git\n' > "$home/projects/commondir-proj/.git/commondir"
mkdir -p "$home/projects/linkgit"
ln -s "$home/projects/demo/.git" "$home/projects/linkgit/.git"

for script in vibe.sh opencode.sh; do
    for bad in gitfile-proj commondir-proj linkgit; do
        : > "$log"
        set +e
        (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash "scripts/$script" "$bad" --shell >/dev/null 2>&1)
        rc=$?
        set -e
        if [[ $rc -eq 0 ]]; then
            fail "$script accepted unsafe git metadata layout in $bad"
        fi
    done
done

# mount-project.sh must add the whole .git read-only and reject unsafe layouts.
cat > "$repo/docker-compose.yml" <<'EOF'
services:
  agentsafe:
    volumes:
      # Use scripts/mount-project.sh to add/remove projects here
      - ~/projects/other:/workspace/projects/other
EOF
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh demo rw >/dev/null)
compose="$(cat "$repo/docker-compose.yml")"
assert_contains "$compose" "~/projects/demo/.git:/workspace/projects/demo/.git:ro" "mount-project.sh did not protect whole .git"
assert_not_contains "$compose" "~/projects/demo/.git/hooks:/workspace/projects/demo/.git/hooks" \
    "mount-project.sh still uses per-file git hooks mount"
assert_not_contains "$compose" "~/projects/demo/.git/config:/workspace/projects/demo/.git/config" \
    "mount-project.sh still uses per-file git config mount"
for bad in gitfile-proj commondir-proj linkgit; do
    set +e
    (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh "$bad" rw >/dev/null 2>&1)
    rc=$?
    set -e
    if [[ $rc -eq 0 ]]; then
        fail "mount-project.sh accepted unsafe git metadata layout in $bad"
    fi
done

# Main compose files must not use per-file .git hooks/config mounts.
for f in "$REPO_ROOT/docker-compose.yml" "$REPO_ROOT/docker-compose.example.yml"; do
    if grep -Eq '\.git/(hooks|config):' "$f"; then
        fail "$(basename "$f") still mounts only .git hooks/config"
    fi
done
if grep -Eq '^[[:space:]]*-[[:space:]]+~/projects/[^:]+:/workspace/projects/' "$REPO_ROOT/docker-compose.yml"; then
    fail "docker-compose.yml still mounts projects by default without documented .git protection"
fi

# git-integrity-check.sh must not execute attacker-written core.fsmonitor.
idir="$TEST_TMP/projects"
mkdir -p "$idir/evil"
git -C "$idir/evil" init -q
marker="$TEST_TMP/fsmonitor-ran"
git -C "$idir/evil" config core.fsmonitor "/bin/sh -c 'touch $marker'"
ihome="$TEST_TMP/ihome"
mkdir -p "$ihome"
HOME="$ihome" INTEGRITY_PROJECTS_DIR="$idir" SLACK_WEBHOOK_URL="" \
    bash "$REPO_ROOT/scripts/git-integrity-check.sh" >/dev/null 2>&1 || true
if [[ -e "$marker" ]]; then
    fail "git-integrity-check.sh executed core.fsmonitor from a repo"
fi

# Slack payload must remain valid JSON with quotes/newlines in filenames.
jdir="$TEST_TMP/json-projects"
mkdir -p "$jdir/weird"
git -C "$jdir/weird" init -q
printf 'x\n' > "$jdir/weird/bad\"name"
jhome="$TEST_TMP/jhome"
mkdir -p "$jhome"
jbin="$TEST_TMP/jbin"
mkdir -p "$jbin"
payload="$TEST_TMP/payload.json"
cat > "$jbin/curl" <<EOF
#!/usr/bin/env bash
prev=""
for a in "\$@"; do
    if [[ "\$prev" == "--data" || "\$prev" == "-d" ]]; then
        printf '%s' "\$a" > "$payload"
    fi
    prev="\$a"
done
exit 0
EOF
chmod +x "$jbin/curl"
HOME="$jhome" PATH="$jbin:$PATH" INTEGRITY_PROJECTS_DIR="$jdir" \
    SLACK_WEBHOOK_URL="https://example.invalid/hook" \
    bash "$REPO_ROOT/scripts/git-integrity-check.sh" >/dev/null 2>&1
[[ -s "$payload" ]] || fail "integrity check did not post a Slack payload"
python3 - "$payload" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
assert isinstance(data.get("text"), str), data
assert "weird" in data["text"], data
PY
