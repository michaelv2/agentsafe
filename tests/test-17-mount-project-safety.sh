#!/usr/bin/env bash
# mount-project.sh must mask secret files, reject unsafe symlinks for rw and ro
# mounts, reject control characters in project names and mask paths, and
# YAML-quote generated paths so space-hash names are not read as comments.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
mkdir -p "$home/projects/demo/.git" \
         "$home/projects/demo/nested" \
         "$home/projects/secret-symlink" \
         "$home/projects/escape-symlink"
printf 'ref: refs/heads/main\n' > "$home/projects/demo/.git/HEAD"
printf '[core]\n\trepositoryformatversion = 0\n' > "$home/projects/demo/.git/config"
printf 'dummy\n' > "$home/projects/demo/.env"
printf 'dummy\n' > "$home/projects/demo/nested/.env.local"
printf 'dummy\n' > "$home/projects/demo/key.pem"
printf 'dummy\n' > "$home/projects/demo/token"
printf 'EXAMPLE=1\n' > "$home/projects/demo/.env.example"
printf 'dummy\n' > "$home/projects/demo/normal.txt"
ln -s /etc/hostname "$home/projects/secret-symlink/.env"
ln -s /home/claude/.claude/.credentials.json "$home/projects/escape-symlink/payload"

cat > "$repo/docker-compose.yml" <<'EOF'
services:
  agentsafe:
    volumes:
      # Use scripts/mount-project.sh to add/remove projects here
      - ~/projects/other:/workspace/projects/other
EOF

bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
install_fake_docker "$bin" "$log"

out="$(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh demo rw 2>&1)"
compose="$(cat "$repo/docker-compose.yml")"
assert_contains "$compose" "~/projects/demo:/workspace/projects/demo" \
    "mount-project.sh did not add writable project mount"
assert_contains "$compose" "~/projects/demo/.git:/workspace/projects/demo/.git:ro" \
    "mount-project.sh did not protect writable project .git"
for f in .env nested/.env.local key.pem token .git/config; do
    assert_contains "$compose" "/dev/null:/workspace/projects/demo/${f}:ro" \
        "mount-project.sh did not mask ${f}"
done
assert_not_contains "$compose" "demo/.env.example" \
    "mount-project.sh masked .env.example"
assert_contains "$out" "secret-file masks" \
    "mount-project.sh did not warn about secret-mask staleness"
assert_contains "$out" "rerun" \
    "mount-project.sh warning does not tell the user to rerun"
assert_contains "$out" "hide.txt" \
    "mount-project.sh does not mention that hide.txt paths are not applied"

# Switching to ro must remove the rw/git/venv mounts but keep masks, without duplicates.
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh demo ro >/dev/null)
compose="$(cat "$repo/docker-compose.yml")"
assert_contains "$compose" "~/projects/demo:/workspace/projects/demo:ro" \
    "mount-project.sh did not add read-only mount"
assert_not_contains "$compose" "~/projects/demo:/workspace/projects/demo$" \
    "mount-project.sh kept the rw mount after switching to ro"
assert_not_contains "$compose" "~/projects/demo/.git:/workspace/projects/demo/.git:ro" \
    "mount-project.sh kept .git mount for a read-only project"
assert_not_contains "$compose" "demo/venvs" \
    "mount-project.sh kept venv mount for a read-only project"
assert_contains "$compose" "/dev/null:/workspace/projects/demo/.env:ro" \
    "mount-project.sh removed secret masks on read-only mount"
assert_eq "$(grep -cF '/dev/null:/workspace/projects/demo/.env:ro' "$repo/docker-compose.yml")" "1" \
    "mount-project.sh duplicated secret masks"

# Switching back to rw still has one copy of each secret mask.
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh demo rw >/dev/null)
assert_eq "$(grep -cF '/dev/null:/workspace/projects/demo/.env:ro' "$repo/docker-compose.yml")" "1" \
    "mount-project.sh duplicated secret masks after rw switch"

# Unsafe symlinks must be rejected for both rw and ro without editing compose.
for action in rw ro; do
    for project in secret-symlink escape-symlink; do
        cp "$repo/docker-compose.yml" "$TEST_TMP/compose.before"
        set +e
        (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh "$project" "$action" >/dev/null 2>&1)
        rc=$?
        set -e
        if [[ $rc -eq 0 ]]; then
            fail "mount-project.sh accepted unsafe symlink in ${project} (${action})"
        fi
        if ! cmp -s "$repo/docker-compose.yml" "$TEST_TMP/compose.before"; then
            fail "mount-project.sh modified compose for unsafe symlink in ${project} (${action})"
        fi
    done
done

# Control characters in the project name must fail closed before compose changes.
bad_project=$'bad-project\n      ports:\n        - "2222:22"'
mkdir -p "$home/projects/$bad_project"
cp "$repo/docker-compose.yml" "$TEST_TMP/compose.before"
set +e
out="$(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh "$bad_project" rw 2>&1)"
rc=$?
set -e
if [[ $rc -eq 0 ]]; then
    fail "mount-project.sh accepted project name containing a control character"
fi
assert_contains "$out" "control character" \
    "mount-project.sh did not report control character in project name"
if ! cmp -s "$repo/docker-compose.yml" "$TEST_TMP/compose.before"; then
    fail "mount-project.sh modified compose for project name containing a control character"
fi

# Control characters in a secret-file mask path must fail closed before compose changes.
mkdir -p "$home/projects/mask-evil"
bad_mask_dir=$'nested\n      ports:\n        - "2222:22"'
mkdir -p "$home/projects/mask-evil/$bad_mask_dir"
printf 'dummy\n' > "$home/projects/mask-evil/$bad_mask_dir/.env"
for action in rw ro; do
    cp "$repo/docker-compose.yml" "$TEST_TMP/compose.before"
    set +e
    out="$(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh mask-evil "$action" 2>&1)"
    rc=$?
    set -e
    if [[ $rc -eq 0 ]]; then
        fail "mount-project.sh accepted mask path containing a control character (${action})"
    fi
    assert_contains "$out" "control character" \
        "mount-project.sh did not report control character in mask path (${action})"
    if ! cmp -s "$repo/docker-compose.yml" "$TEST_TMP/compose.before"; then
        fail "mount-project.sh modified compose for mask path containing a control character (${action})"
    fi
done

# Secret filenames with " #" (space + hash) must be YAML-quoted so they are not
# truncated as comments; quotes and backslashes in names must be escaped.
mkdir -p "$home/projects/hash-secret"
printf 'dummy\n' > "$home/projects/hash-secret/x #.pem"
printf 'dummy\n' > "$home/projects/hash-secret/y\"z.pem"
printf 'dummy\n' > "$home/projects/hash-secret/back\\slash.pem"
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh hash-secret rw >/dev/null 2>&1)
compose="$(cat "$repo/docker-compose.yml")"
assert_contains "$compose" '      - "/dev/null:/workspace/projects/hash-secret/x #.pem:ro"' \
    "mount-project.sh did not YAML-quote a mask path containing space-hash"
assert_contains "$compose" '      - "/dev/null:/workspace/projects/hash-secret/y\"z.pem:ro"' \
    "mount-project.sh did not escape double quotes in a mask path"
assert_contains "$compose" '      - "/dev/null:/workspace/projects/hash-secret/back\\slash.pem:ro"' \
    "mount-project.sh did not escape backslashes in a mask path"

# Project names with " #" must be quoted too, otherwise the mount itself is
# comment-truncated to a different path.
hash_project='hash #project'
mkdir -p "$home/projects/$hash_project"
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh "$hash_project" ro >/dev/null 2>&1)
compose="$(cat "$repo/docker-compose.yml")"
assert_contains "$compose" "      - \"~/projects/${hash_project}:/workspace/projects/${hash_project}:ro\"" \
    "mount-project.sh did not YAML-quote a project mount containing space-hash"
