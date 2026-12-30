#!/usr/bin/env bash
# Item 1: launchers must not mount the host-control agentsafe repository writable.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
mkdir -p "$home/projects/agentsafe"
write_fake_vibe_config "$home"
write_fake_opencode_config "$home"
mkdir -p "$home/projects/agentsafe"
# A symlink alias must not bypass the check either.
ln -s agentsafe "$home/projects/agentsafe-link"
bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
install_fake_docker "$bin" "$log"

run_launcher() {
    local name="$1"
    : > "$log"
    set +e
    out="$(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash "scripts/$name" agentsafe --shell 2>&1)"
    rc=$?
    set -e
    if [[ $rc -eq 0 ]]; then
        fail "$name accepted protected project 'agentsafe'"
    fi
    if read_fake_docker_log "$log" | grep -q '/workspace/projects/agentsafe'; then
        fail "$name passed a writable mount for agentsafe to docker"
    fi
}

run_launcher vibe.sh
run_launcher opencode.sh

# Symlink alias should also be rejected.
: > "$log"
set +e
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh agentsafe-link --shell >/dev/null 2>&1)
rc=$?
set -e
if [[ $rc -eq 0 ]]; then
    fail "opencode.sh accepted symlink alias to agentsafe"
fi

# mount-project.sh must refuse to promote agentsafe to rw.
cat > "$repo/docker-compose.yml" <<'EOF'
services:
  agentsafe:
    volumes:
      # Use scripts/mount-project.sh to add/remove projects here
      - ~/projects/other:/workspace/projects/other
EOF
cp "$repo/docker-compose.yml" "$TEST_TMP/compose.before"
set +e
out="$(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh agentsafe rw 2>&1)"
rc=$?
set -e
if [[ $rc -eq 0 ]]; then
    fail "mount-project.sh accepted protected project 'agentsafe'"
fi
if ! cmp -s "$repo/docker-compose.yml" "$TEST_TMP/compose.before"; then
    fail "mount-project.sh modified compose for protected project"
fi

set +e
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/mount-project.sh agentsafe-link rw >/dev/null 2>&1)
rc=$?
set -e
if [[ $rc -eq 0 ]]; then
    fail "mount-project.sh accepted symlink alias to agentsafe"
fi
