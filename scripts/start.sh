#!/bin/bash
# =============================================================================
# AgentSafe — Launch the sandbox
# =============================================================================
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SECRETS_DIR="${AGENTSAFE_SECRETS_DIR:-${HOME}/.config/agentsafe}"

echo "=== AgentSafe Start ==="

# -------------------------------------------------------------------------
# Pre-flight checks
# -------------------------------------------------------------------------

# Check required config files exist and are non-empty
check_file() {
    local file="$1"
    local desc="$2"
    if [ ! -f "${file}" ] || [ ! -s "${file}" ]; then
        echo "[ERROR] ${desc} is missing or empty: ${file}"
        echo "        Run scripts/setup-host.sh first"
        exit 1
    fi
}

check_file "${SECRETS_DIR}/.credentials.json" "Claude OAuth credentials"
check_file "${SECRETS_DIR}/git-credentials"   "GitHub machine user credentials"
check_file "${SECRETS_DIR}/authorized_keys"   "SSH authorized keys"

check_seed_permissions() {
    local file="$1" desc="$2" owner mode
    owner="$(stat -c '%u' "${file}")"
    mode="$(stat -c '%a' "${file}")"
    if [[ "${owner}" != "0" || $(( 8#${mode} & 077 )) -ne 0 ]]; then
        echo "[WARN] ${desc} should be root-owned mode 600 so the claude user cannot read the seed: ${file}"
    fi
}

check_seed_permissions "${SECRETS_DIR}/.credentials.json" "Claude OAuth credentials"
check_seed_permissions "${SECRETS_DIR}/git-credentials"   "GitHub machine user credentials"

# -------------------------------------------------------------------------
# Build image if needed
# -------------------------------------------------------------------------
if ! docker image inspect agentsafe:latest &>/dev/null; then
    echo "[BUILD] Image not found, building..."
    docker build \
        --build-arg CLAUDE_UID="$(id -u)" \
        --build-arg CLAUDE_GID="$(id -g)" \
        -t agentsafe:latest "${PROJECT_DIR}"
fi

# -------------------------------------------------------------------------
# Launch
# -------------------------------------------------------------------------
echo "[START] Launching agentsafe container..."
export CLAUDE_UID="$(id -u)"
export CLAUDE_GID="$(id -g)"
docker compose -f "${PROJECT_DIR}/docker-compose.yml" up -d

# Wait for SSH to be ready
echo "[WAIT] Waiting for SSH..."
for i in $(seq 1 30); do
    if docker exec agentsafe pgrep sshd &>/dev/null; then
        break
    fi
    sleep 1
done

# -------------------------------------------------------------------------
# Connection info
# -------------------------------------------------------------------------
WSL_IP=$(hostname -I | awk '{print $1}')

echo ""
echo "=== AgentSafe Running ==="
echo ""
echo "  SSH from this machine:  ssh -p 2222 claude@localhost"
echo "  SSH from LAN:           ssh -p 2222 claude@${WSL_IP}"
echo "  Container shell:        docker exec -it -u claude agentsafe bash"
echo "  Logs:                   docker compose -f ${PROJECT_DIR}/docker-compose.yml logs -f"
echo "  Stop:                   docker compose -f ${PROJECT_DIR}/docker-compose.yml down"
echo ""
