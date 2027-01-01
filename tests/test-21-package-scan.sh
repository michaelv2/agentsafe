#!/usr/bin/env bash
# package-scan.sh runtime contract: one-off scan job mounts only scan root + overlay,
# reports on host, and rejects symlinked or missing paths.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
shared="$TEST_TMP/scan root"
overlay="$TEST_TMP/overlay"
outdir="$TEST_TMP/out"
mkdir -p "$shared" "$overlay" "$outdir"
printf 'print("hello")\n' > "$shared/sample.py"

bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
install_fake_docker "$bin" "$log"
# The fake docker simulates stdout/stderr and exit code from the job container.
cat > "$bin/docker" <<EOF
#!/usr/bin/env bash
printf '%s\0' "\$@" >> "$log"
printf '## Security Scan Report\n'
printf 'warning line\n' >&2
exit 0
EOF
chmod +x "$bin/docker"

version="$(cd "$repo" && bash scripts/package-scan.sh --version)"
assert_eq "$version" "agentsafe-package-scan 1" "wrong runtime contract version"
caps="$(cd "$repo" && bash scripts/package-scan.sh --capabilities)"
assert_contains "$caps" '"contract":1' "capabilities missing contract version"
assert_contains "$caps" '"ollama"' "capabilities missing ollama egress"

out="$outdir/report.md"
login="$outdir/runtime.log"
(cd "$repo" && PATH="$bin:$PATH" bash scripts/package-scan.sh \
    --scan-root "$shared" --overlay "$overlay" --report-out "$out" --log-out "$login" -- \
    opencode --standalone run --agent package-scanner "scan /scan") >/dev/null 2>"$outdir/stderr"
args="$(read_fake_docker_log "$log")"
assert_contains "$args" "package-scan" "service name not passed"
assert_contains "$args" "$shared:/scan:ro" "scan root not mounted read-only at /scan"
assert_contains "$args" "$overlay:/home/claude/.config/opencode:ro" "overlay not mounted read-only"
assert_contains "$args" "/scan" "job working directory not /scan"
assert_contains "$args" "opencode" "command not forwarded"
assert_contains "$args" "scan /scan" "command arguments not forwarded"
assert_not_contains "$args" "$repo" "repo path leaked into container args"
assert_eq "$(cat "$out")" "## Security Scan Report" "report output not captured"
assert_contains "$(cat "$login")" "warning line" "log output not captured"
assert_eq "$(stat -c '%a' "$out")" "600" "report file mode is not 600"
[[ ! -e "$shared/.package-lookup.json" ]] || fail "scan launcher wrote into scan root"

# A non-zero job exit propagates while still capturing output.
cat > "$bin/docker" <<EOF
#!/usr/bin/env bash
printf 'partial report\n'
printf 'model failed\n' >&2
exit 7
EOF
chmod +x "$bin/docker"
set +e
(cd "$repo" && PATH="$bin:$PATH" bash scripts/package-scan.sh \
    --scan-root "$shared" --overlay "$overlay" --report-out "$out" -- \
    opencode run --agent package-scanner "scan") >/dev/null 2>"$outdir/stderr"
rc=$?
set -e
assert_eq "$rc" "7" "job exit code was not preserved"
assert_eq "$(cat "$out")" "partial report" "partial report not captured on failure"

# Symlinked or missing inputs fail before docker starts.
ln -s "$shared" "$TEST_TMP/shared-link"
: > "$log"
if (cd "$repo" && PATH="$bin:$PATH" bash scripts/package-scan.sh \
    --scan-root "$TEST_TMP/shared-link" --overlay "$overlay" --report-out "$out" -- true) >/dev/null 2>&1; then
    fail "accepted symlinked scan root"
fi
if (cd "$repo" && PATH="$bin:$PATH" bash scripts/package-scan.sh \
    --scan-root "$TEST_TMP/missing" --overlay "$overlay" --report-out "$out" -- true) >/dev/null 2>&1; then
    fail "accepted missing scan root"
fi
if (cd "$repo" && PATH="$bin:$PATH" bash scripts/package-scan.sh \
    --scan-root "$shared" --overlay "$overlay" --report-out "$TEST_TMP/missing-dir/out" -- true) >/dev/null 2>&1; then
    fail "accepted missing report directory"
fi
if (cd "$repo" && PATH="$bin:$PATH" bash scripts/package-scan.sh \
    --scan-root "$shared" --overlay "$overlay" --report-out "$out") >/dev/null 2>&1; then
    fail "accepted missing command"
fi
assert_eq "$(read_fake_docker_log "$log")" "" "docker ran despite invalid arguments"

# The package-scan service has restricted egress and no mounted host state.
compose="$(cat "$REPO_ROOT/docker-compose.yml")"
assert_contains "$compose" "package-scan:" "compose missing package-scan service"
assert_contains "$compose" "AGENTSAFE_EGRESS=ollama" "package-scan service not restricted to Ollama egress"
