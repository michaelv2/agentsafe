#!/usr/bin/env bash
# package-scan.sh — run one package-scanner job in an ephemeral, read-only AgentSafe container.
#
# Runtime contract v1 (see agentsafe-workflows/docs/runtime-contract.md):
#   scripts/package-scan.sh --version
#   scripts/package-scan.sh --capabilities
#   scripts/package-scan.sh --scan-root DIR --overlay DIR --report-out FILE
#       [--log-out FILE] [--timeout SECONDS] -- COMMAND [ARGS...]
#
# The scan root is mounted read-only at /scan (the job working directory). The
# overlay is mounted read-only at /home/claude/.config/opencode. No host
# projects, secrets, credentials, Docker socket, GPU, or persistent state are
# mounted. Egress is limited to the Ollama endpoint (always) and, when
# MISTRAL_API_KEY is set in this script's environment, api.mistral.ai:443
# (resolved on the host and passed as validated IP lists). The key itself is
# passed through with a bare -e flag so it never appears in argv or logs.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.."

VERSION=1
SCAN_ROOT=""
OVERLAY=""
REPORT_OUT=""
LOG_OUT=""
TIMEOUT=600
CMD=()

die() {
    echo "package-scan: $*" >&2
    exit 2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            echo "agentsafe-package-scan ${VERSION}"
            exit 0
            ;;
        --capabilities)
            egress='["ollama"]'
            if [[ -n "${MISTRAL_API_KEY:-}" ]]; then
                egress='["ollama","mistral"]'
            fi
            printf '{"contract":%s,"egress":%s,"mounts":["scan-ro","overlay-ro"]}\n' "$VERSION" "$egress"
            exit 0
            ;;
        --scan-root)
            [[ $# -ge 2 ]] || die "--scan-root requires a path"
            SCAN_ROOT="$2"; shift 2 ;;
        --scan-root=*)
            SCAN_ROOT="${1#*=}"; shift ;;
        --overlay)
            [[ $# -ge 2 ]] || die "--overlay requires a path"
            OVERLAY="$2"; shift 2 ;;
        --overlay=*)
            OVERLAY="${1#*=}"; shift ;;
        --report-out)
            [[ $# -ge 2 ]] || die "--report-out requires a path"
            REPORT_OUT="$2"; shift 2 ;;
        --report-out=*)
            REPORT_OUT="${1#*=}"; shift ;;
        --log-out)
            [[ $# -ge 2 ]] || die "--log-out requires a path"
            LOG_OUT="$2"; shift 2 ;;
        --log-out=*)
            LOG_OUT="${1#*=}"; shift ;;
        --timeout)
            [[ $# -ge 2 ]] || die "--timeout requires seconds"
            TIMEOUT="$2"; shift 2 ;;
        --timeout=*)
            TIMEOUT="${1#*=}"; shift ;;
        --)
            shift
            CMD=("$@")
            break
            ;;
        -h|--help)
            sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            die "unknown argument: $1" ;;
    esac
done

[[ -n "$SCAN_ROOT" ]] || die "--scan-root is required"
[[ -n "$OVERLAY" ]] || die "--overlay is required"
[[ -n "$REPORT_OUT" ]] || die "--report-out is required"
[[ ${#CMD[@]} -gt 0 ]] || die "command is required after --"
[[ "$TIMEOUT" =~ ^[0-9]+$ ]] || die "--timeout must be a non-negative integer"
[[ -d "$SCAN_ROOT" && ! -L "$SCAN_ROOT" ]] || die "scan root must be a non-symlink directory: $SCAN_ROOT"
[[ -d "$OVERLAY" && ! -L "$OVERLAY" ]] || die "overlay must be a non-symlink directory: $OVERLAY"
SCAN_ROOT="$(realpath -e -- "$SCAN_ROOT")"
OVERLAY="$(realpath -e -- "$OVERLAY")"

# Resolve output paths without following a final symlink component.
resolve_out() {
    local path="$1" dir base
    [[ "$path" != */ ]] || die "output path must be a file: $path"
    dir="$(dirname -- "$path")"
    base="$(basename -- "$path")"
    [[ -d "$dir" && ! -L "$dir" ]] || die "output directory does not exist: $dir"
    [[ -n "$base" && "$base" != "." && "$base" != ".." ]] || die "invalid output path: $path"
    [[ ! -L "$path" ]] || die "refusing to write through symlink: $path"
    printf '%s/%s\n' "$(realpath -e -- "$dir")" "$base"
}
REPORT_OUT="$(resolve_out "$REPORT_OUT")"
if [[ -n "$LOG_OUT" ]]; then
    LOG_OUT="$(resolve_out "$LOG_OUT")"
fi

OUT_TMP="$(mktemp -d "${TMPDIR:-/tmp}/agentsafe-package-scan.XXXXXX")"
chmod 700 "$OUT_TMP"
cleanup() {
    rm -rf -- "$OUT_TMP"
}
trap cleanup EXIT

EGRESS="ollama"
RUN_ENV_ARGS=(-e AGENTSAFE_EGRESS="$EGRESS")
if [[ -n "${MISTRAL_API_KEY:-}" ]]; then
    EGRESS="ollama,mistral"
    RUN_ENV_ARGS=(-e AGENTSAFE_EGRESS="$EGRESS" -e MISTRAL_API_KEY)
    MISTRAL_API_IPS="$(getent ahostsv4 api.mistral.ai | awk '{print $1}' | sort -u | paste -sd, -)"
    MISTRAL_API_IP6S="$(getent ahostsv6 api.mistral.ai 2>/dev/null | awk '{print $1}' | sort -u | paste -sd, - || true)"
    [[ -n "$MISTRAL_API_IPS" ]] || die "cannot resolve api.mistral.ai while MISTRAL_API_KEY is set"
    RUN_ENV_ARGS+=(-e "MISTRAL_API_IPS=$MISTRAL_API_IPS")
    [[ -z "$MISTRAL_API_IP6S" ]] || RUN_ENV_ARGS+=(-e "MISTRAL_API_IP6S=$MISTRAL_API_IP6S")
fi

DOCKER_ARGS=(
    compose --profile package-scan run --rm -T
    "${RUN_ENV_ARGS[@]}"
    -v "$SCAN_ROOT:/scan:ro"
    -v "$OVERLAY:/home/claude/.config/opencode:ro"
    -w /scan
    package-scan "${CMD[@]}"
)

set +e
if [[ "$TIMEOUT" -gt 0 ]]; then
    timeout --signal=TERM --kill-after=15 "$TIMEOUT" docker "${DOCKER_ARGS[@]}" \
        >"$OUT_TMP/report" 2>"$OUT_TMP/log" </dev/null
    rc=$?
else
    docker "${DOCKER_ARGS[@]}" >"$OUT_TMP/report" 2>"$OUT_TMP/log" </dev/null
    rc=$?
fi
set -e

umask 077
cp -- "$OUT_TMP/report" "$REPORT_OUT"
chmod 600 "$REPORT_OUT"
if [[ -n "$LOG_OUT" ]]; then
    cp -- "$OUT_TMP/log" "$LOG_OUT"
    chmod 600 "$LOG_OUT"
fi
if [[ -s "$OUT_TMP/log" && -z "$LOG_OUT" ]]; then
    cat -- "$OUT_TMP/log" >&2
fi
exit "$rc"
