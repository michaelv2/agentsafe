#!/usr/bin/env bash
# Only explicitly selected projects are mounted; -r/--read and -w/--write set modes.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
write_fake_vibe_config "$home"
write_fake_opencode_config "$home"
mkdir -p "$home/projects/demo/.git" \
         "$home/projects/other/.git" \
         "$home/projects/agentsafe/config"
printf 'ref: refs/heads/main\n' > "$home/projects/demo/.git/HEAD"
printf '[core]\n\trepositoryformatversion = 0\n' > "$home/projects/demo/.git/config"
printf 'dummy\n' > "$home/projects/demo/.env"
printf 'dummy\n' > "$home/projects/other/.env"
printf '{"model":"evil/other"}\n' > "$home/projects/other/opencode.json"
ln -s other "$home/projects/alias"

bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
install_fake_docker "$bin" "$log"

run_launcher() {
    local script="$1"
    shift
    : > "$log"
    local extra=()
    [[ "$script" == "opencode.sh" ]] && extra=(--profile test)
    (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash "scripts/$script" "$@" "${extra[@]}" >/dev/null 2>&1)
}

expect_fail() {
    local script="$1"
    shift
    : > "$log"
    local extra=()
    [[ "$script" == "opencode.sh" ]] && extra=(--profile test)
    set +e
    (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash "scripts/$script" "$@" "${extra[@]}" >/dev/null 2>&1)
    local rc=$?
    set -e
    if [[ $rc -eq 0 ]]; then
        fail "$script accepted invalid arguments: $*"
    fi
}

for script in vibe.sh opencode.sh; do
    # Positional projects default to writable; nothing else is mounted.
    run_launcher "$script" demo --shell
    args="$(read_fake_docker_log "$log")"
    assert_contains "$args" "$home/projects/demo:/workspace/projects/demo" \
        "$script did not mount named project writable"
    assert_contains "$args" "$home/projects/demo/.git:/workspace/projects/demo/.git:ro" \
        "$script did not protect writable project's .git"
    assert_contains "$args" "/dev/null:/workspace/projects/demo/.env:ro" \
        "$script did not hide secret file in mounted project"
    assert_not_contains "$args" "$home/projects:/workspace/projects" \
        "$script still mounts all of ~/projects read-only"
    assert_not_contains "$args" "/workspace/projects/other" \
        "$script mounted an unnamed project"
    assert_not_contains "$args" "/workspace/projects/agentsafe" \
        "$script mounted an unnamed hidden-path project"
    assert_not_contains "$args" "other/.env" \
        "$script mounted a secret file from an unnamed project"

    # Explicit read-only and read-write modes.
    run_launcher "$script" -r demo -w other --shell
    args="$(read_fake_docker_log "$log")"
    assert_contains "$args" "$home/projects/demo:/workspace/projects/demo:ro" \
        "$script did not mount -r project read-only"
    assert_contains "$args" "$home/projects/other:/workspace/projects/other" \
        "$script did not mount -w project writable"
    assert_not_contains "$args" "/workspace/projects/demo/.git:" \
        "$script added a redundant .git mount for a read-only project"
    assert_not_contains "$args" "$home/projects:/workspace/projects" \
        "$script mounted the projects root with -r/-w"

    # A read-only-only session is allowed.
    run_launcher "$script" --read demo --shell
    args="$(read_fake_docker_log "$log")"
    assert_contains "$args" "$home/projects/demo:/workspace/projects/demo:ro" \
        "$script did not allow a read-only-only session"

    # Read-only access to the protected host-control project is allowed.
    run_launcher "$script" -r agentsafe --shell
    args="$(read_fake_docker_log "$log")"
    assert_contains "$args" "$home/projects/agentsafe:/workspace/projects/agentsafe:ro" \
        "$script did not allow read-only agentsafe inspection"

    # Duplicates and symlinked project directories are rejected.
    expect_fail "$script" -r demo -w demo --shell
    expect_fail "$script" demo demo --shell
    expect_fail "$script" alias --shell
    expect_fail "$script" -r alias --shell
done

# mount-project.sh manages explicit ro mounts now that there is no base mount.
cat > "$repo/docker-compose.yml" <<'EOF'
services:
  agentsafe:
    volumes:
      # Use scripts/mount-project.sh to add/remove projects here
      - ~/projects/other:/workspace/projects/other
EOF
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh demo ro >/dev/null)
compose="$(cat "$repo/docker-compose.yml")"
assert_contains "$compose" "~/projects/demo:/workspace/projects/demo:ro" \
    "mount-project.sh did not add explicit read-only mount"
assert_not_contains "$compose" "~/projects/demo/.git:" \
    "mount-project.sh added a .git mount for a read-only project"
assert_not_contains "$compose" "~/projects/demo:/workspace/projects/demo$" \
    "mount-project.sh added both ro and rw mounts"

(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh demo rw >/dev/null)
compose="$(cat "$repo/docker-compose.yml")"
assert_contains "$compose" "~/projects/demo:/workspace/projects/demo" \
    "mount-project.sh did not add writable mount"
assert_contains "$compose" "~/projects/demo/.git:/workspace/projects/demo/.git:ro" \
    "mount-project.sh did not protect writable project's .git"
assert_not_contains "$compose" "~/projects/demo:/workspace/projects/demo:ro" \
    "mount-project.sh left the read-only mount after switching to rw"
