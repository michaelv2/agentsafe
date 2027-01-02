#!/bin/bash
set -e

# Root startup must not search agent-writable directories. Every root command
# below uses an absolute path; only the dropped-privilege process gets the venv
# on PATH.
SAFE_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH="$SAFE_PATH"

CLAUDE_USER="claude"
CLAUDE_GROUP="${CLAUDE_GROUP:-${CLAUDE_USER}}"
CLAUDE_HOME="/home/${CLAUDE_USER}"
IPTABLES_BIN="/usr/sbin/iptables"
IP6TABLES_BIN="/usr/sbin/ip6tables"

# =============================================================================
# Managed paths: never follow agent-created symlinks and replace atomically
# =============================================================================

ensure_dir() {
    local path="$1" mode="${2:-}"

    if [ -L "${path}" ]; then
        /usr/bin/unlink -- "${path}" 2>/dev/null || /usr/bin/rm -f -- "${path}"
    elif [ -e "${path}" ] && [ ! -d "${path}" ]; then
        /usr/bin/rm -f -- "${path}"
    fi
    if [ ! -d "${path}" ]; then
        /usr/bin/mkdir -p -- "${path}"
    fi
    # -h: if a link appeared, change the link itself, never its target.
    /usr/bin/chown -h "${CLAUDE_USER}:${CLAUDE_GROUP}" "${path}" 2>/dev/null || true
    if [ -n "${mode}" ]; then
        /usr/bin/chmod "${mode}" "${path}"
    fi
}

seed_secret_file() {
    local seed="$1" live="$2" dir tmp

    [ -f "${seed}" ] && [ ! -L "${seed}" ] || return 1
    dir="$(dirname -- "${live}")"
    tmp="$(/usr/bin/mktemp "${dir}/.agentsafe-tmp.XXXXXX")"
    if ! /usr/bin/cp -- "${seed}" "${tmp}"; then
        /usr/bin/rm -f -- "${tmp}"
        return 1
    fi
    /usr/bin/chown "${CLAUDE_USER}:${CLAUDE_GROUP}" "${tmp}"
    /usr/bin/chmod 600 "${tmp}"
    if [ -d "${live}" ] && [ ! -L "${live}" ]; then
        /usr/bin/rm -rf -- "${live}"
    fi
    # rename replaces an existing symlink itself instead of writing through it
    /usr/bin/mv -f -- "${tmp}" "${live}"
}

ensure_claude_json() {
    local path="$1" tmp

    if [ -L "${path}" ]; then
        /usr/bin/rm -f -- "${path}"
    elif [ -d "${path}" ]; then
        /usr/bin/rm -rf -- "${path}"
    elif [ -e "${path}" ] && [ ! -f "${path}" ]; then
        /usr/bin/rm -f -- "${path}"
    fi

    if [ ! -f "${path}" ]; then
        tmp="$(/usr/bin/mktemp "$(dirname -- "${path}")/.claude-json.XXXXXX")"
        /usr/bin/printf '%s\n' '{"autoUpdates":false}' > "${tmp}"
    elif ! /usr/bin/grep -q '"autoUpdates"' "${path}"; then
        tmp="$(/usr/bin/mktemp "$(dirname -- "${path}")/.claude-json.XXXXXX")"
        if ! /usr/bin/jq '. + {"autoUpdates":false}' "${path}" > "${tmp}"; then
            /usr/bin/rm -f -- "${tmp}"
            return 1
        fi
    else
        /usr/bin/chown -h "${CLAUDE_USER}:${CLAUDE_GROUP}" "${path}"
        /usr/bin/chmod 600 "${path}"
        return 0
    fi

    /usr/bin/chown "${CLAUDE_USER}:${CLAUDE_GROUP}" "${tmp}"
    /usr/bin/chmod 600 "${tmp}"
    /usr/bin/mv -f -- "${tmp}" "${path}"
}

prepare_managed_paths() {
    # Workspace directory (bind-mounted from host, may arrive as root-owned)
    ensure_dir /workspace

    ensure_dir "${CLAUDE_HOME}/.claude" 700
    ensure_dir "${CLAUDE_HOME}/.claude/projects"
    ensure_dir "${CLAUDE_HOME}/.claude/usage-data"

    # Vibe's home, OpenCode's config/state, and per-project container virtualenvs
    local dir
    for dir in "${CLAUDE_HOME}/.vibe" "${CLAUDE_HOME}/.config" \
               "${CLAUDE_HOME}/.config/opencode" "${CLAUDE_HOME}/.local" \
               "${CLAUDE_HOME}/.local/share" "${CLAUDE_HOME}/.local/share/opencode" \
               "${CLAUDE_HOME}/venvs"; do
        ensure_dir "${dir}"
    done
}

main() {
    # Ignore dangerous interpreter/loader variables even if something up the
    # stack sets them; project .envrc values are loaded only after the user drop.
    local unsafe
    for unsafe in BASH_ENV ENV CDPATH LD_PRELOAD LD_AUDIT LD_DEBUG LD_PROFILE \
                  NODE_OPTIONS PYTHONHOME PYTHONPATH PYTHONSTARTUP PERL5OPT RUBYOPT; do
        unset "${unsafe}" 2>/dev/null || true
    done

    # =========================================================================
    # 1. Fix ownership and permissions on mounted volumes
    # =========================================================================
    prepare_managed_paths

    # =========================================================================
    # 2. Copy OAuth credentials to a writable location for token refresh
    # =========================================================================
    local cred_seed="${CLAUDE_HOME}/.claude/.credentials-seed.json"
    local cred_live="${CLAUDE_HOME}/.claude/.credentials.json"

    if [ -L "${cred_seed}" ]; then
        echo "[agentsafe] WARNING: refusing symlink credentials seed ${cred_seed}" >&2
    elif [ -f "${cred_seed}" ]; then
        seed_secret_file "${cred_seed}" "${cred_live}"
        echo "[agentsafe] OAuth credentials seeded (writable copy for token refresh)" >&2
    else
        echo "[agentsafe] WARNING: No credentials seed found at ${cred_seed}" >&2
    fi

    # =========================================================================
    # 3. Seed Claude CLI state (disable auto-updates; can't work in container)
    # =========================================================================
    local claude_json="${CLAUDE_HOME}/.claude/.claude.json"
    ensure_claude_json "${claude_json}"

    # =========================================================================
    # 4. Copy git credentials to a writable location for credential-store
    # =========================================================================
    local git_cred_seed="${CLAUDE_HOME}/.git-credentials-seed"
    local git_cred_live="${CLAUDE_HOME}/.git-credentials"

    if [ -L "${git_cred_seed}" ]; then
        echo "[agentsafe] WARNING: refusing symlink git credentials seed ${git_cred_seed}" >&2
    elif [ -f "${git_cred_seed}" ]; then
        seed_secret_file "${git_cred_seed}" "${git_cred_live}"
        echo "[agentsafe] Git credentials seeded (writable copy for credential-store)" >&2
    else
        echo "[agentsafe] WARNING: No git credentials seed found at ${git_cred_seed}" >&2
    fi

    # =========================================================================
    # 5. Configure git for the machine user (HTTPS credential helper)
    # =========================================================================
    /usr/sbin/gosu ${CLAUDE_USER} /usr/bin/git config --global credential.helper "store --file=${CLAUDE_HOME}/.git-credentials"
    /usr/sbin/gosu ${CLAUDE_USER} /usr/bin/git config --global user.name "${GIT_AUTHOR_NAME:-agentsafe-bot}"
    /usr/sbin/gosu ${CLAUDE_USER} /usr/bin/git config --global user.email "${GIT_AUTHOR_EMAIL:-agentsafe-bot@users.noreply.github.com}"

    # Rewrite SSH GitHub URLs to HTTPS so the PAT credential helper is used,
    # without modifying the actual remote (which is bind-mounted from the host).
    /usr/sbin/gosu ${CLAUDE_USER} /usr/bin/git config --global url."https://github.com/".insteadOf "git@github.com:"

    # =========================================================================
    # 6. Network egress rules — AGENTSAFE_EGRESS=default|offline|ollama
    # =========================================================================
    if [ ! -x "${IPTABLES_BIN}" ]; then
        echo "[agentsafe] ERROR: iptables not available at ${IPTABLES_BIN}" >&2
        exit 1
    fi
    apply_network_rules
    echo "[agentsafe] IPv4 network egress rules applied" >&2

    if [ ! -x "${IP6TABLES_BIN}" ]; then
        echo "[agentsafe] ERROR: ip6tables not available at ${IP6TABLES_BIN}" >&2
        exit 1
    fi
    apply_network_rules_ipv6
    echo "[agentsafe] IPv6 network egress rules applied" >&2

    # =========================================================================
    # 7. Drop to non-root user and exec CMD
    # =========================================================================
    echo "[agentsafe] Ready — dropping to user '${CLAUDE_USER}'" >&2
    exec /usr/sbin/gosu ${CLAUDE_USER} /usr/bin/env PATH="${CLAUDE_HOME}/.venv/bin:/usr/local/cuda/bin:${SAFE_PATH}" /usr/local/bin/agentsafe-run "$@"
}

parse_ollama_hosts() {
    local list="$1" entry ip port octet
    local -a entries octets

    VALID_OLLAMA_ENTRIES=()
    VALID_OLLAMA_FIRST=""
    [ -z "${list}" ] && return 0
    if [[ "${list}" =~ (^|,)[[:space:]]*(,|$) ]]; then
        return 1
    fi

    IFS=',' read -ra entries <<< "${list}"
    for entry in "${entries[@]}"; do
        entry="${entry//[[:space:]]/}"
        [ -n "${entry}" ] || return 1
        if [[ ! "${entry}" =~ ^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})(:([0-9]{1,5}))?$ ]]; then
            return 1
        fi
        ip="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[3]:-11434}"
        IFS='.' read -ra octets <<< "${ip}"
        if [ "${#octets[@]}" -ne 4 ]; then
            return 1
        fi
        for octet in "${octets[@]}"; do
            (( 10#${octet} <= 255 )) || return 1
        done
        port=$((10#${port}))
        (( port >= 1 && port <= 65535 )) || return 1
        [ "${ip}" != "0.0.0.0" ] || return 1
        VALID_OLLAMA_ENTRIES+=("${ip}:${port}")
    done
    VALID_OLLAMA_FIRST="${VALID_OLLAMA_ENTRIES[0]}"
    return 0
}

egress_mode() {
    # Comma-separated tokens from: default, offline, ollama, mistral.
    local mode="${AGENTSAFE_EGRESS:-default}" token
    MODE_LIST=""
    local IFS=','
    for token in ${mode}; do
        token="${token//[[:space:]]/}"
        case "${token}" in
            default|offline|ollama|mistral) ;;
            *) return 1 ;;
        esac
        MODE_LIST="${MODE_LIST}${MODE_LIST:+,}${token}"
    done
    printf '%s\n' "${MODE_LIST}"
}

egress_has() {
    case ",${MODE_LIST}," in
        *",$1,"*) return 0 ;;
        *) return 1 ;;
    esac
}

# Validate a comma-separated list of plain IPv4 addresses into VALID_IPS.
parse_ipv4_list() {
    local list="$1" entry octet
    local -a entries octets
    VALID_IPS=()
    [ -z "${list}" ] && return 0
    IFS=',' read -ra entries <<< "${list}"
    for entry in "${entries[@]}"; do
        entry="${entry//[[:space:]]/}"
        [ -n "${entry}" ] || return 1
        if [[ ! "${entry}" =~ ^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})$ ]]; then
            return 1
        fi
        IFS='.' read -ra octets <<< "${entry}"
        [ "${#octets[@]}" -eq 4 ] || return 1
        for octet in "${octets[@]}"; do
            (( 10#${octet} <= 255 )) || return 1
        done
        [ "${entry}" != "0.0.0.0" ] || return 1
        VALID_IPS+=("${entry}")
    done
    return 0
}

# Validate a comma-separated list of IPv6 addresses (containing ':') into VALID_IP6S.
parse_ipv6_list() {
    local list="$1" entry
    local -a entries
    VALID_IP6S=()
    [ -z "${list}" ] && return 0
    IFS=',' read -ra entries <<< "${list}"
    for entry in "${entries[@]}"; do
        entry="${entry//[[:space:]]/}"
        [ -n "${entry}" ] || return 1
        [[ "${entry}" =~ ^[0-9a-fA-F:]+$ && "${entry}" == *:* ]] || return 1
        VALID_IP6S+=("${entry}")
    done
    return 0
}

apply_network_rules() {
    local list="${OLLAMA_HOSTS:-${OLLAMA_HOST:-}}"
    local entry ip port net mode

    if [ ! -x "${IPTABLES_BIN}" ]; then
        echo "[agentsafe] ERROR: iptables not available at ${IPTABLES_BIN}" >&2
        return 1
    fi
    if ! mode="$(egress_mode)"; then
        echo "[agentsafe] ERROR: invalid AGENTSAFE_EGRESS '${AGENTSAFE_EGRESS}' (expected comma-separated tokens: default, offline, ollama, mistral)" >&2
        return 1
    fi
    if ! parse_ollama_hosts "${list}"; then
        echo "[agentsafe] ERROR: invalid OLLAMA_HOSTS '${list}' (expected comma-separated IPv4 or IPv4:port)" >&2
        return 1
    fi
    if ! parse_ipv4_list "${MISTRAL_API_IPS:-}"; then
        echo "[agentsafe] ERROR: invalid MISTRAL_API_IPS '${MISTRAL_API_IPS:-}' (expected comma-separated IPv4)" >&2
        return 1
    fi

    # Flush any existing OUTPUT rules
    "${IPTABLES_BIN}" -F OUTPUT 2>/dev/null || true

    if egress_has default; then
        # Default: allow outbound (we selectively block LAN ranges below)
        "${IPTABLES_BIN}" -P OUTPUT ACCEPT
    else
        # offline/ollama/mistral: deny everything not explicitly allowed below
        "${IPTABLES_BIN}" -P OUTPUT DROP
    fi

    # Allow loopback
    "${IPTABLES_BIN}" -A OUTPUT -o lo -j ACCEPT

    # Allow established/related connections
    "${IPTABLES_BIN}" -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT

    if egress_has default || egress_has ollama; then
        # Allow only validated exact Ollama host/port pairs.
        for entry in "${VALID_OLLAMA_ENTRIES[@]}"; do
            ip="${entry%:*}"
            port="${entry##*:}"
            "${IPTABLES_BIN}" -A OUTPUT -d "${ip}" -p tcp --dport "${port}" -j ACCEPT
        done
        if [ -n "${list}" ]; then
            export OLLAMA_HOST="http://${VALID_OLLAMA_FIRST}"
        fi
    fi

    if egress_has mistral; then
        # Allow only validated api.mistral.ai IPs on HTTPS.
        for ip in "${VALID_IPS[@]}"; do
            "${IPTABLES_BIN}" -A OUTPUT -d "${ip}" -p tcp --dport 443 -j ACCEPT
        done
    fi

    if ! egress_has default; then
        return 0
    fi

    # default: block RFC 1918, CGNAT/Tailscale, link-local, multicast, broadcast,
    # and reserved/unspecified ranges; public internet stays allowed.
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 \
               100.64.0.0/10 169.254.0.0/16 0.0.0.0/8 \
               224.0.0.0/4 240.0.0.0/4 255.255.255.255/32; do
        "${IPTABLES_BIN}" -A OUTPUT -d "${net}" -j DROP
    done
}

apply_network_rules_ipv6() {
    local mode

    if [ ! -x "${IP6TABLES_BIN}" ]; then
        echo "[agentsafe] ERROR: ip6tables not available at ${IP6TABLES_BIN}" >&2
        return 1
    fi
    if ! mode="$(egress_mode)"; then
        echo "[agentsafe] ERROR: invalid AGENTSAFE_EGRESS '${AGENTSAFE_EGRESS}' (expected comma-separated tokens: default, offline, ollama, mistral)" >&2
        return 1
    fi
    if ! parse_ipv6_list "${MISTRAL_API_IP6S:-}"; then
        echo "[agentsafe] ERROR: invalid MISTRAL_API_IP6S" >&2
        return 1
    fi

    # Flush any existing OUTPUT rules
    "${IP6TABLES_BIN}" -F OUTPUT 2>/dev/null || true

    if egress_has default; then
        # Default: allow outbound
        "${IP6TABLES_BIN}" -P OUTPUT ACCEPT
    else
        "${IP6TABLES_BIN}" -P OUTPUT DROP
    fi

    # Allow loopback
    "${IP6TABLES_BIN}" -A OUTPUT -o lo -j ACCEPT

    # Allow established/related connections
    "${IP6TABLES_BIN}" -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT

    if egress_has mistral; then
        for ip in "${VALID_IP6S[@]}"; do
            "${IP6TABLES_BIN}" -A OUTPUT -d "${ip}" -p tcp --dport 443 -j ACCEPT
        done
    fi

    if ! egress_has default; then
        return 0
    fi

    for net in ::1/128 fe80::/10 fc00::/7 ::ffff:0:0/96 ff00::/8 64:ff9b::/96; do
        "${IP6TABLES_BIN}" -A OUTPUT -d "${net}" -j DROP
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
