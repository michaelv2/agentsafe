#!/usr/bin/env bash
# Container instructions: package-scanner review is the install gate (no extra user wait on PASS).
source "$(dirname "$0")/lib.sh"

for f in vibe/AGENTS.container.md opencode/AGENTS.container.md; do
    text="$(cat "$REPO_ROOT/$f")"
    assert_contains "$text" "package-scanner" "$f does not name the package-scanner skill"
    assert_contains "$text" "PASS" "$f does not require a clear PASS from the scanner"
    assert_contains "$text" '$(agentsafe-venv)' "$f does not restrict installs to the project venv"
    assert_not_contains "$text" "Install only after the user approves" \
        "$f still requires manual approval after a passing scan"
    assert_not_contains "$text" "(after the user approves" \
        "$f still tells agents to wait for user approval after scanning"
done

# OpenCode's generated agent instructions must include the updated gate.
repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
write_fake_opencode_config "$home"
mkdir -p "$home/projects/demo" "$home/.config/opencode"
printf '# Host global rules\n' > "$home/.config/opencode/AGENTS.md"
bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
capture="$TEST_TMP/capture"
install_fake_docker "$bin" "$log"
cat > "$bin/docker" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
    if [[ "\$arg" == *:/home/claude/.config/opencode:ro ]]; then
        src="\${arg%%:/home/claude/.config/opencode:ro}"
        rm -rf "$capture"
        cp -R "\$src" "$capture"
    fi
done
exit 0
EOF
chmod +x "$bin/docker"
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --profile test --shell >/dev/null)
agents="$(cat "$capture/AGENTS.md")"
assert_contains "$agents" "package-scanner" "generated OpenCode AGENTS.md is missing the package gate"
