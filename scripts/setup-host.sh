#!/bin/bash
# =============================================================================
# AgentSafe — One-time host setup (run in WSL2)
# =============================================================================
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG_DIR="${PROJECT_DIR}/config"
SECRETS_DIR="${AGENTSAFE_SECRETS_DIR:-${HOME}/.config/agentsafe}"

echo "=== AgentSafe Host Setup ==="
echo "Project directory: ${PROJECT_DIR}"
echo ""

# -------------------------------------------------------------------------
# 1. Install NVIDIA Container Toolkit (if not already present)
# -------------------------------------------------------------------------
install_nvidia_toolkit() {
    if command -v nvidia-ctk &>/dev/null; then
        echo "[OK] NVIDIA Container Toolkit already installed"
        return
    fi

    echo "[INSTALL] NVIDIA Container Toolkit..."

    # Add NVIDIA package repository
    curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
        | sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg

    curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
        | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
        | sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list

    sudo apt-get update
    sudo apt-get install -y nvidia-container-toolkit

    # Configure Docker to use the NVIDIA runtime
    sudo nvidia-ctk runtime configure --runtime=docker
    sudo systemctl restart docker 2>/dev/null || sudo service docker restart

    echo "[OK] NVIDIA Container Toolkit installed and configured"
}

# -------------------------------------------------------------------------
# 2. Verify Docker is running
# -------------------------------------------------------------------------
check_docker() {
    if ! command -v docker &>/dev/null; then
        echo "[ERROR] Docker is not installed. Install Docker Engine first."
        echo "  See: https://docs.docker.com/engine/install/ubuntu/"
        exit 1
    fi

    if ! docker info &>/dev/null; then
        echo "[ERROR] Docker daemon is not running."
        echo "  Try: sudo service docker start"
        exit 1
    fi

    echo "[OK] Docker is running"
}

# -------------------------------------------------------------------------
# 3. Create directory structure
# -------------------------------------------------------------------------
create_dirs() {
    echo "[SETUP] Creating directory structure..."

    mkdir -p "${PROJECT_DIR}/workspace"
    mkdir -p "${CONFIG_DIR}"
    mkdir -p "${SECRETS_DIR}"
    chmod 700 "${SECRETS_DIR}"

    echo "[OK] Directories created (secrets: ${SECRETS_DIR})"
}

# -------------------------------------------------------------------------
# 4. Create placeholder config files (if missing)
# -------------------------------------------------------------------------
create_placeholders() {
    # Claude OAuth credentials placeholder
    if [ ! -f "${SECRETS_DIR}/.credentials.json" ]; then
        echo '{}' > "${SECRETS_DIR}/.credentials.json"
        chmod 600 "${SECRETS_DIR}/.credentials.json"
        echo "[TODO] ${SECRETS_DIR}/.credentials.json created (placeholder)"
        echo "       Run 'claude /login' on host, then: cp ~/.claude/.credentials.json ${SECRETS_DIR}/.credentials.json"
    else
        echo "[OK] .credentials.json already exists"
    fi

    # GitHub machine user credentials placeholder
    if [ ! -f "${SECRETS_DIR}/git-credentials" ]; then
        cat > "${SECRETS_DIR}/git-credentials" <<'EOF'
# GitHub machine user credentials
# Format: https://<username>:<fine-grained-PAT>@github.com
# Example: https://agentsafe-bot:YOUR_FINE_GRAINED_PAT_HERE@github.com
EOF
        chmod 600 "${SECRETS_DIR}/git-credentials"
        echo "[TODO] ${SECRETS_DIR}/git-credentials created (placeholder)"
        echo "       Add your machine user PAT in the format shown in the file"
    else
        echo "[OK] git-credentials already exists"
    fi

    # Agent API keys placeholder
    if [ ! -f "${SECRETS_DIR}/.env" ]; then
        cat > "${SECRETS_DIR}/.env" <<'EOF'
# Agent API keys and secrets
# Format: KEY=value (no quotes, no spaces around =)
OPENAI_API_KEY=
# TAVILY_API_KEY=
EOF
        chmod 600 "${SECRETS_DIR}/.env"
        echo "[TODO] ${SECRETS_DIR}/.env created (placeholder)"
        echo "       Add any API keys the agent needs"
    else
        echo "[OK] .env already exists"
    fi

    # Host-only value store and access map for sandbox launchers
    if [ ! -f "${SECRETS_DIR}/secrets.env" ]; then
        cat > "${SECRETS_DIR}/secrets.env" <<'EOF'
# Host-only API keys for AgentSafe sandbox sessions.
# Format: KEY=value (no quotes, no spaces). Keep mode 600; never commit.
# FIREWORKS_API_KEY_AGENTSAFE=
# MISTRAL_API_KEY=
# FRED_API_KEY=
EOF
        chmod 600 "${SECRETS_DIR}/secrets.env"
        echo "[TODO] ${SECRETS_DIR}/secrets.env created (placeholder)"
        echo "       Add sandbox API keys there, then grant them in project-keys.yaml"
    else
        echo "[OK] secrets.env already exists"
    fi

    if [ ! -f "${SECRETS_DIR}/project-keys.yaml" ]; then
        cat > "${SECRETS_DIR}/project-keys.yaml" <<'EOF'
version: 1
tools:
  opencode:
    profiles:
      local: []
      hosted: []
  vibe: []
projects: {}
EOF
        chmod 600 "${SECRETS_DIR}/project-keys.yaml"
        echo "[TODO] ${SECRETS_DIR}/project-keys.yaml created (placeholder)"
        echo "       Grant only the keys each tool/profile/project needs"
    else
        echo "[OK] project-keys.yaml already exists"
    fi

    # Codex defaults placeholder
    if [ ! -f "${CONFIG_DIR}/codex-config.toml" ]; then
        cat > "${CONFIG_DIR}/codex-config.toml" <<'EOF'
approval_policy = "never"
sandbox_mode = "workspace-write"
web_search = true

[sandbox_workspace_write]
network_access = true

[projects."/workspace"]
trust_level = "trusted"

[projects."/workspace/projects_safe"]
trust_level = "trusted"
EOF
        chmod 644 "${CONFIG_DIR}/codex-config.toml"
        echo "[TODO] ${CONFIG_DIR}/codex-config.toml created (autonomous Codex defaults)"
        echo "       Review approval/sandbox/search settings for your risk tolerance"
    else
        echo "[OK] codex-config.toml already exists"
    fi
}

# -------------------------------------------------------------------------
# 5. Verify NVIDIA GPU is visible
# -------------------------------------------------------------------------
check_gpu() {
    if command -v nvidia-smi &>/dev/null; then
        echo ""
        echo "[GPU] Detected:"
        nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader
    else
        echo "[WARN] nvidia-smi not found — GPU may not be available in WSL2"
        echo "       Ensure NVIDIA drivers are installed on Windows"
    fi
}

# -------------------------------------------------------------------------
# Run all steps
# -------------------------------------------------------------------------
check_docker
install_nvidia_toolkit
create_dirs
create_placeholders
check_gpu

echo ""
echo "=== Setup Complete ==="
echo ""
echo "Next steps:"
echo "  1. Copy Claude credentials:   cp ~/.claude/.credentials.json ${SECRETS_DIR}/.credentials.json"
echo "  2. Add GitHub PAT to:         ${SECRETS_DIR}/git-credentials"
echo "  3. Restrict seeds to root:    sudo chown root:root ${SECRETS_DIR}/.credentials.json ${SECRETS_DIR}/git-credentials && sudo chmod 600 ${SECRETS_DIR}/.credentials.json ${SECRETS_DIR}/git-credentials"
echo "  4. Review Codex defaults:     ${CONFIG_DIR}/codex-config.toml"
echo "  5. Build the image:           docker build --build-arg CLAUDE_UID=$(id -u) --build-arg CLAUDE_GID=$(id -g) -t agentsafe:latest ${PROJECT_DIR}"
echo "  6. Launch:                    docker compose -f ${PROJECT_DIR}/docker-compose.yml up -d"
echo ""
