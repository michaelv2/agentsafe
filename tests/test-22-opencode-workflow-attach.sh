#!/usr/bin/env bash
# opencode.sh supports generic read-only workflow mounts and private env files.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
mkdir -p "$home/projects/demo"
write_fake_opencode_config "$home"

extra="$TEST_TMP/extra-ro"
mkdir -p "$extra"
printf 'client-data\n' > "$extra/client"
envfile="$TEST_TMP/workflow.env"
printf 'AGENTSAFE_SCAN_SOCKET=/run/agentsafe-scan/scan.sock\nAGENTSAFE_SCAN_TOKEN=token-123\n' > "$envfile"
chmod 600 "$envfile"
skilldir="$TEST_TMP/agentsafe-scan"
mkdir -p "$skilldir"
printf -- '---\nname: agentsafe-scan\ndescription: test\n---\nSkill body\n' > "$skilldir/SKILL.md"
instr="$TEST_TMP/scan-instructions.md"
printf 'WORKFLOW_SCAN_INSTRUCTIONS\n' > "$instr"
ln -s "$envfile" "$TEST_TMP/workflow-link.env"
ln -s "$extra" "$TEST_TMP/extra-link"
ln -s "$skilldir" "$TEST_TMP/skill-link"
ln -s "$instr" "$TEST_TMP/instr-link"

bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
captured="$TEST_TMP/captured-env"
captured_cfg="$TEST_TMP/captured-config"
install_fake_docker "$bin" "$log"
cat > "$bin/docker" <<EOF
#!/usr/bin/env bash
printf '%s\0' "\$@" >> "$log"
for arg in "\$@"; do
    if [[ "\$arg" == *:/run/agentsafe-env:ro ]]; then
        src="\${arg%%:/run/agentsafe-env:ro}"
        cp "\$src" "$captured"
    fi
    if [[ "\$arg" == *:/home/claude/.config/opencode:ro ]]; then
        src="\${arg%%:/home/claude/.config/opencode:ro}"
        rm -rf "$captured_cfg"
        cp -R "\$src" "$captured_cfg"
    fi
done
exit 0
EOF
chmod +x "$bin/docker"

run_opencode() {
    (cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --profile test --shell "$@" 2>&1)
}

run_opencode --mount-ro "$extra:/run/agentsafe-scan" --env-file "$envfile" \
    --skill-dir "$skilldir" --append-instructions "$instr" >/dev/null
args="$(read_fake_docker_log "$log")"
assert_contains "$args" "$extra:/run/agentsafe-scan:ro" "workflow read-only mount missing"
env_contents="$(cat "$captured")"
assert_contains "$env_contents" "AGENTSAFE_SCAN_SOCKET=/run/agentsafe-scan/scan.sock" "env file not loaded into private env map"
assert_contains "$env_contents" "AGENTSAFE_SCAN_TOKEN=token-123" "env token not loaded into private env map"
assert_contains "$(cat "$captured_cfg/AGENTS.md")" "WORKFLOW_SCAN_INSTRUCTIONS" "appended instructions missing"
[[ -f "$captured_cfg/skills/agentsafe-scan/SKILL.md" && ! -L "$captured_cfg/skills/agentsafe-scan" ]] \
    || fail "extra skill directory was not copied into generated config"

# Symlinked mount/env inputs and invalid env lines fail before docker starts.
: > "$log"
if run_opencode --mount-ro "$TEST_TMP/extra-link:/run/agentsafe-scan" >/dev/null; then
    fail "accepted symlinked --mount-ro host path"
fi
if run_opencode --mount-ro "$extra:relative/path" >/dev/null; then
    fail "accepted relative --mount-ro container path"
fi
if run_opencode --env-file "$TEST_TMP/workflow-link.env" >/dev/null; then
    fail "accepted symlinked --env-file"
fi
printf 'not a valid line\n' > "$TEST_TMP/bad.env"
chmod 600 "$TEST_TMP/bad.env"
if run_opencode --env-file "$TEST_TMP/bad.env" >/dev/null; then
    fail "accepted malformed env file line"
fi
if run_opencode --skill-dir "$TEST_TMP/skill-link" >/dev/null; then
    fail "accepted symlinked --skill-dir"
fi
if run_opencode --append-instructions "$TEST_TMP/instr-link" >/dev/null; then
    fail "accepted symlinked --append-instructions"
fi
mkdir -p "$TEST_TMP/no-skill"
if run_opencode --skill-dir "$TEST_TMP/no-skill" >/dev/null; then
    fail "accepted skill directory without SKILL.md"
fi
assert_eq "$(read_fake_docker_log "$log")" "" "docker ran despite invalid workflow attach inputs"
