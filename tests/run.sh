#!/usr/bin/env bash
# Run all AgentSafe shell tests. Usage: bash tests/run.sh [test-file...]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [[ $# -gt 0 ]]; then
    tests=("$@")
else
    tests=("$ROOT"/tests/test-*.sh)
fi

failed=0
for t in "${tests[@]}"; do
    printf '== %s\n' "$(basename "$t")"
    if bash "$t"; then
        printf 'PASS: %s\n' "$(basename "$t")"
    else
        printf 'FAIL: %s\n' "$(basename "$t")" >&2
        failed=$((failed + 1))
    fi
done

if [[ $failed -gt 0 ]]; then
    printf '%d test file(s) failed\n' "$failed" >&2
    exit 1
fi
printf 'All tests passed\n'
