#!/usr/bin/env bash
# Item 7: broad secret hiding, no pruning of secret-bearing directories, explicit symlink handling.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
write_fake_vibe_config "$home"
write_fake_opencode_config "$home"
proj="$home/projects/demo"
mkdir -p "$proj/.aws" "$proj/.docker" "$proj/.kube" "$proj/.git" \
         "$proj/.venv/lib" "$proj/node_modules/pkg" "$proj/sub"
for f in \
    .aws/credentials .docker/config.json .kube/config .npmrc .pypirc .pgpass \
    foo.p12 bar.pfx x.jks y.kdbx z.gpg id_dsa secrets.yaml credentials token x.secret \
    .venv/lib/.env node_modules/pkg/.env sub/.env.local .git/config; do
    printf 'dummy\n' > "$proj/$f"
done
printf 'EXAMPLE=1\n' > "$proj/.env.example"
# Normal internal and benign absolute symlinks should be allowed.
ln -s sub "$proj/internal-link"
ln -s /usr/bin/python3 "$proj/python-link"
bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
install_fake_docker "$bin" "$log"

for script in vibe.sh opencode.sh; do
    : > "$log"
    extra=()
    [[ "$script" == "opencode.sh" ]] && extra=(--profile test)
    (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash "scripts/$script" demo --shell "${extra[@]}" >/dev/null)
    args="$(read_fake_docker_log "$log")"
    for f in \
        .aws/credentials .docker/config.json .kube/config .npmrc .pypirc .pgpass \
        foo.p12 bar.pfx x.jks y.kdbx z.gpg id_dsa secrets.yaml credentials token x.secret \
        .venv/lib/.env node_modules/pkg/.env sub/.env.local .git/config; do
        assert_contains "$args" "/dev/null:/workspace/projects/demo/${f}:ro" \
            "$script did not hide $f"
    done
    assert_not_contains "$args" "demo/.env.example" "$script hid .env.example"
done

# Secret-named symlinks must be rejected, not silently followed/passed through.
ln -s /etc/hostname "$home/projects/demo/.env"
for script in vibe.sh opencode.sh; do
    extra=()
    [[ "$script" == "opencode.sh" ]] && extra=(--profile test)
    set +e
    (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash "scripts/$script" demo --shell "${extra[@]}" >/dev/null 2>&1)
    rc=$?
    set -e
    if [[ $rc -eq 0 ]]; then
        fail "$script accepted a secret-named symlink"
    fi
done
rm "$home/projects/demo/.env"

# A symlink in a writable project that escapes the project must also be rejected.
ln -s /home/claude/.vibe/.env "$home/projects/demo/leak"
for script in vibe.sh opencode.sh; do
    extra=()
    [[ "$script" == "opencode.sh" ]] && extra=(--profile test)
    set +e
    (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash "scripts/$script" demo --shell "${extra[@]}" >/dev/null 2>&1)
    rc=$?
    set -e
    if [[ $rc -eq 0 ]]; then
        fail "$script accepted a symlink escaping the project"
    fi
done
