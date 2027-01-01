# AgentSafe: Secure Sandbox for Local Coding Agents

## Overview

A custom Docker image running in WSL2 with NVIDIA GPU passthrough. The main `agentsafe` container runs Claude CLI and OpenAI Codex CLI as a non-root user with controlled network egress, explicitly mounted projects only, no published ports or SSH, and a GitHub machine user for code access; it is reached only through `docker exec` and is stopped by default. Mistral Vibe and OpenCode run in throwaway containers that mount only the projects named at launch (writable by default, or read-only with `-r`/`--read`).

```
┌─────────────────────────────────────────────────────┐
│  Windows 11 Host                                    │
│  ┌───────────────────────────────────────────────┐  │
│  │  WSL2 (Ubuntu)                                │  │
│  │  ┌─────────────────────────────────────────┐  │  │
│  │  │  Docker Container (agentsafe)           │  │  │
│  │  │                                         │  │  │
│  │  │   claude (non-root user)                │  │  │
│  │  │   ├── Claude CLI (OAuth)                │  │  │
│  │  │   ├── Codex CLI (API key)               │  │  │
│  │  │   ├── Python 3 + venv                   │  │  │
│  │  │   └── git (machine user, HTTPS PAT)     │  │  │
│  │  │                                         │  │  │
│  │  │   Volumes:                              │  │  │
│  │  │   ├── /workspace/scratch ← host mount   │  │  │
│  │  │   ├── explicit projects only            │  │  │
│  │  │   └── /home/claude/.claude ← config     │  │  │
│  │  │                                         │  │  │
│  │  │   Network:                              │  │  │
│  │  │   ├── ✅ HTTPS outbound (443)           │  │  │
│  │  │   ├── ✅ Ollama LAN host (11434)        │  │  │
│  │  │   ├── ✅ no published inbound ports     │  │  │
│  │  │   └── ❌ Everything else denied         │  │  │
│  │  │                                         │  │  │
│  │  │   GPU: NVIDIA runtime passthrough       │  │  │
│  │  └─────────────────────────────────────────┘  │  │
│  │                                               │  │
│  │  /mnt/c ← NOT mounted into container          │  │
│  └───────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────┘
```

## Component Breakdown

### 1. Custom Dockerfile

Multi-stage build borrowing patterns from [cabinlab/claude-code-sdk-docker](https://github.com/cabinlab/claude-code-sdk-docker).

- **Base:** `node:22-slim` (Debian). NVIDIA Container Toolkit handles GPU driver mounting at runtime, so no CUDA base image needed. Pre-built PyTorch wheels bundle their own CUDA runtime.
- Non-root `claude` user baked into image
- Tools: Python 3, pip, git, curl, common CLI utils
- Claude CLI and Codex CLI installed globally via npm
- `.claude/` scaffolding: hooks dir, `.aiexclude`, settings
- Build deps (build-essential, etc.) stripped via multi-stage

### 2. docker-compose.yml

- NVIDIA runtime + GPU device reservation
- Volume mounts: scratch workspace (read/write), explicit project mounts only, Claude config, GitHub credentials
- Port mappings: none; no SSH or web app ports published
- `cap_drop: ALL` with selective `cap_add` (see Security Hardening)
- `env_file` for agent API keys (`~/.config/agentsafe/.env`)
- Restart policy: `no`

### 3. Network Isolation

Custom Docker network with iptables rules applied in entrypoint:

- **Allow:** HTTPS outbound (ports 443, 80) for Claude API, web research, pip, GitHub
- **Allow:** Ollama LAN host IP on configurable port (default 11434, set via `OLLAMA_HOST` env var, supports `ip:port` format)
- **Block:** All other RFC 1918 LAN ranges (prevents lateral movement); no inbound ports are published
- `/mnt/c` is never in scope (not mounted)

### 4. GitHub Access via Machine User (HTTPS)

A dedicated GitHub account with a **fine-grained Personal Access Token (PAT)**:

- **Why HTTPS over SSH:** Fine-grained PATs can be scoped to specific repos AND specific permissions (e.g., `contents:write` only). An SSH key grants full access to whatever repos the machine user collaborates on — no per-permission scoping.
- Machine user is added as a collaborator on each repo the agent needs (minimum required role)
- PAT stored on host in `~/.config/agentsafe/git-credentials` with `600` permissions (prefer `root:root` so only the root entrypoint can read the seed)
- Bind-mounted read-only into the container
- Git credential helper configured to read from the mounted file
- `.aiexclude` prevents Claude from reading the credentials file
- Distinct git identity (e.g., `agentsafe-bot <agentsafe-bot@users.noreply.github.com>`) for audit trail
- **Blast radius if compromised:** Only the repos and permissions granted to the PAT. Revoke the token without affecting any personal account.
- **Note:** GitHub fine-grained PATs can be set to expire (recommended: 1 year for a local sandbox with calendar reminder to rotate). "All repositories" scope is acceptable since the machine user account itself is the containment boundary.
- **Branch protection** on `main` is recommended to prevent direct merges without approval.

### 5. OAuth Token Handling (Claude Max)

- Run `claude /login` on host to authenticate, which writes `~/.claude/.credentials.json`
- Copy that file to `~/.config/agentsafe/.credentials.json` with `600` permissions (prefer `root:root` for the seed)
- Bind-mounted **read-only** into the container at a staging path (`.credentials-seed.json`)
- Entrypoint copies the seed to a **writable** `.credentials.json` so Claude CLI can refresh short-lived access tokens using the refresh token
- Tokens are re-seeded from the host file on each container restart
- **Tradeoff:** Any tokens refreshed inside the container are lost on restart. If the host seed's access token has expired, the CLI will use the refresh token to obtain a new one on next launch.
- **Not** passed as an env var (avoids `docker inspect` exposure)

### 6. Codex CLI Authentication

- Run `codex login --device-auth` inside the container (via `scripts/codex.sh` or `docker exec`)
- Prints a URL and code — open the URL in any browser and enter the code to authenticate
- Credentials are stored in `~/.codex/auth.json` inside the container
- Credentials persist until the container is recreated (`docker compose down` + `up` preserves them; `docker compose down -v` or `docker rm` does not)
- **Alternative:** Set `OPENAI_API_KEY` in `~/.config/agentsafe/.env` to skip OAuth entirely (but misses ChatGPT Plus/Pro API credits)

### 7. Environment Variables

- Agent API keys and secrets stored in `~/.config/agentsafe/.env` (e.g., `OPENAI_API_KEY` for Codex CLI)
- Loaded via `env_file` in docker-compose.yml
- Added to `.aiexclude` to prevent Claude from reading the file
- Visible via `docker inspect` (acceptable for a local sandbox)
- Throwaway Vibe/OpenCode sessions resolve host keys through
  `scripts/agentsafe-secret` from `~/.config/agentsafe/secrets.env` (mode 600)
  and `~/.config/agentsafe/project-keys.yaml` (mode 600). The access map grants
  only selected secret names per tool/profile/project and maps them to the
  environment variable names the tool expects. The resolver writes only those
  values into the launchers' private `/run/agentsafe-env` mount, loaded after
  privileges drop; resolver values override project `.envrc` values and the
  source files are never mounted. As with any value in the agent's environment,
  the sandbox process can read it; use dedicated, spend-capped keys. The old
  `opencode.env` file is no longer read.

### 8. Security Hardening

- `cap_drop: ALL` with only required capabilities added back:
  - `CHOWN`, `FOWNER` — fix ownership on mounted volumes
  - `SETUID`, `SETGID` — gosu privilege drop
  - `DAC_OVERRIDE` — entrypoint file setup
  - `NET_ADMIN`, `NET_RAW` — iptables egress rules
- `no-new-privileges` is enabled on the main, Vibe, and OpenCode services
- No SSH server is installed; the main container publishes no ports and does not grant sshd-only capabilities (`SYS_CHROOT`, `AUDIT_WRITE`)
- No Docker socket mounted (agent cannot control Docker)
- `.aiexclude` patterns prevent Claude from reading credentials, SSH keys, `.env`, etc.
- Python packages installed via `venv` (never `--break-system-packages`)

## File Structure

```
agentsafe/
├── SPEC.md                 # This file
├── SANDBOX.md              # Original requirements
├── Dockerfile              # Multi-stage custom image
├── docker-compose.yml      # Orchestration + GPU + networking
├── entrypoint.sh           # Process setup, permissions
├── config/
│   ├── .aiexclude          # Convenience denylist for Claude file tools
│   ├── codex-config.toml   # Codex defaults
│   └── settings.json       # Claude CLI settings
├── ~/.config/agentsafe/    # Host-side secrets (outside ~/projects): seeds, PAT, .env
└── scripts/
    ├── claude.sh           # Shortcut: launch Claude CLI in container
    ├── codex.sh            # Shortcut: launch Codex CLI in container
    ├── setup-host.sh       # One-time: install NVIDIA toolkit, create dirs
    ├── shell.sh            # Shortcut: bash shell in container
    └── start.sh            # Daily: launch the sandbox
```

## Remaining Security Risks

| Risk | Severity | Mitigation |
|---|---|---|
| **OAuth token in bind-mounted file** | Medium | File is `600`-permed and `.aiexclude`d, but root in container could read it. Non-root user + cap-drop reduce this. |
| **Agent can exfiltrate data via HTTPS** | Medium | Claude needs outbound HTTPS to function. Could add DNS-level filtering (e.g., Pi-hole) but adds complexity. |
| **GitHub PAT in bind-mounted file** | Medium | Same mitigations as OAuth token. Fine-grained scoping limits blast radius. Set token expiry to 90 days. |
| **GPU driver exploits** | Low | NVIDIA container runtime is a kernel-level interface. Keep drivers updated. |
| **Supply chain (npm/pip packages)** | Medium | Agent can `pip install` anything. Consider a curated allowlist or private PyPI mirror for high-security use. |
| **Container escape via kernel exploit** | Low | WSL2 kernel + Docker. Keep both updated. Seccomp + cap-drop reduce surface. |
| **Web research content injection** | Low | Agent processes untrusted web content. Claude's prompt injection resistance is the primary defense. |

## Setup Sequence

1. **Install NVIDIA Container Toolkit** in WSL2 (`scripts/setup-host.sh`)
2. **Create GitHub machine user** account, generate fine-grained PAT scoped to needed repos
3. **Build the Docker image:** `docker build --build-arg CLAUDE_UID="$(id -u)" --build-arg CLAUDE_GID="$(id -g)" -t agentsafe:latest .`
4. **Run `claude /login`** on host, then copy `~/.claude/.credentials.json` to `~/.config/agentsafe/.credentials.json`
5. **Codex auth:** Run `scripts/codex.sh login --device-auth` (or set `OPENAI_API_KEY` in `~/.config/agentsafe/.env`)
6. **Save GitHub PAT** to `~/.config/agentsafe/git-credentials`
7. **Create workspace directory** on host
8. **Optional main container:** `docker compose up -d`, then connect with `docker exec -it -u claude agentsafe bash`
9. **Throwaway sessions:** run `scripts/vibe.sh` or `scripts/opencode.sh` with the projects to mount
10. **Package scan jobs:** build the current image, then `scripts/package-scan.sh` runs one read-only scan job for `agentsafe-workflows` with Ollama-only egress (`AGENTSAFE_EGRESS=ollama`)

## References

- [cabinlab/claude-code-sdk-docker](https://github.com/cabinlab/claude-code-sdk-docker) — Multi-stage Dockerfile patterns, OAuth token handling
- [nezhar/claude-container](https://github.com/nezhar/claude-container) — API traffic logging, UID/GID mapping patterns
- [Patrick McCanna: Limiting agent access to secrets](https://patrickmccanna.net/a-better-way-to-limit-claude-code-and-other-coding-agents-access-to-secrets/)
- [Claude Code Docker Compose guide](https://www.claudedirectory.co/blog/claude-code-with-docker-compose-local-dev-environments)
- [Claude Code settings](https://code.claude.com/docs/en/settings)
- [Composio secure agent setup](https://composio.dev/blog/secure-openclaw-moltbot-clawdbot-setup)
