# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

AgentSafe is a hardened Docker sandbox for running Claude CLI agents locally on WSL2. It provides GPU passthrough (NVIDIA), network isolation via iptables, SSH remote access, and GitHub integration through a machine user PAT. The codebase is primarily Bash scripts and Docker/YAML configuration — there is no application source code, test suite, or build pipeline beyond the Docker image itself.

## Build & Run Commands

```bash
# One-time host setup (NVIDIA toolkit, directory creation, placeholder configs)
scripts/setup-host.sh

# Daily launch (pre-flight checks, auto-build if needed, docker compose up)
scripts/start.sh

# Build image manually (pass your UID/GID; the Dockerfile falls back to 1000, which locks you out of data/vibe and data/venvs if your UID differs)
docker build --build-arg CLAUDE_UID="$(id -u)" --build-arg CLAUDE_GID="$(id -g)" -t agentsafe:latest .

# Interactive Claude CLI inside running container
scripts/claude.sh <args>

# Bash shell inside running container
scripts/shell.sh
```

There are no linting, testing, or CI commands — validation happens via pre-flight checks in `scripts/start.sh`.

## Architecture

```
WSL2 Host
└── Docker Container (agentsafe)
    ├── entrypoint.sh (root) → drops to non-root 'claude' user via gosu
    │   1. Fix volume ownership
    │   2. Copy OAuth seed → writable credentials (enables token refresh)
    │   3. Configure git (HTTPS PAT credential helper)
    │   4. Apply iptables egress rules (block RFC 1918, allow public internet + Ollama)
    │   5. Start sshd, then exec CMD as claude user
    │
    ├── Bind-mounted volumes (all secrets are read-only from host):
    │   /workspace (rw), credentials-seed (ro), git-credentials (ro),
    │   authorized_keys (ro), sshd_config (ro), settings.json (ro),
    │   statusline.sh (ro), CLAUDE.md (ro, from host ~/.claude/),
    │   .aiexclude (ro)
    │
    ├── Optional: Cortex memory (shared with host):
    │   /opt/cortex (ro) — claude-cortex-core runtime
    │   ~/.claude-cortex (rw) — shared SQLite memory DB
    │
    ├── CUDA runtime (from nvidia/cuda:12.8.1-cudnn-runtime-ubuntu24.04):
    │   libcudart 12.8, libcublas 12.8, cuDNN 9.8
    │   Available for local embeddings, ML inference, and GPU compute
    │
    └── Security layers:
        cap_drop ALL + selective cap_add, non-root user,
        key-only SSH, .aiexclude blocks credential reads
```

**Key design decisions:**
- OAuth credentials are copied from a read-only seed to a writable path so the CLI can refresh tokens; refreshed tokens are lost on container restart (by design).
- GitHub uses HTTPS with a fine-grained PAT (not SSH keys) for per-repo permission scoping.
- Network egress blocks all RFC 1918/link-local ranges to prevent LAN lateral movement, but allows public internet (HTTPS, pip, GitHub) and a configurable Ollama host.
- `config/.aiexclude` prevents the Claude CLI from reading any secrets mounted into the container.

## File Roles

| File | Purpose |
|---|---|
| `Dockerfile` | Multi-stage build: builder (`node:22-slim`) + runtime (`nvidia/cuda:12.8.1-cudnn-runtime-ubuntu24.04` with Node.js 22 via NodeSource). Installs Claude CLI, Python venv, sshd, iptables, tini. CUDA runtime + cuDNN 9 available for GPU workloads |
| `docker-compose.yml` | Production config: GPU runtime, SSH port mapping (2222→22), volume mounts, env, capabilities |
| `entrypoint.sh` | Container init: credential setup, git config, iptables rules, sshd start, privilege drop |
| `scripts/setup-host.sh` | Host one-time setup: NVIDIA toolkit install, directory/placeholder creation |
| `scripts/start.sh` | Daily launcher: pre-flight config checks, auto-build, compose up, sshd readiness wait |
| `config/settings.json` | Claude CLI settings: tool permissions, deny rules for secrets, statusline, Cortex hooks, auto-update disabled |
| `config/statusline.sh` | Claude CLI statusline script (model, cwd, context bar, cost) |
| `config/.aiexclude` | Glob patterns preventing Claude from reading secrets |
| `config/sshd_config` | Hardened sshd: key-only auth, no root, no agent forwarding, local forwarding only |
| `scripts/vibe.sh` | Runs Mistral Vibe in a throwaway container (`vibe` compose service, profile `vibe`) with all of `~/projects` read-only and the named projects writable, secret files (incl. `.envrc`) and `vibe/hide.txt` paths shown empty (`--shell` gives bash with the same view), and each named project's `.envrc` loaded as env vars in place of direnv (only its `export KEY=value` lines; `source`, `dotenv` etc. are ignored): no GPU, ports, SSH, credentials beyond Vibe's own key, or LAN except llm-server's Ollama port (for local subagents); host `~/.vibe/agents` and `~/.vibe/skills` mounted read-only; commits but can't push. `data/vibe/config.toml` is a copy of the host's `~/.vibe/config.toml`, refreshed at every launch (a change saved inside the container lasts until then); the settings that differ in the container are `VIBE_*` variables in the compose files. State in `data/vibe` |
| `vibe/` | Tracked Vibe templates: `constraints.txt` (audited, pinned dependency set for the image), `AGENTS.container.md` (appended to the host's `~/.vibe/AGENTS.md` on every run), `hide.txt` (paths sessions see as empty) |
| `scripts/opencode.sh` | Runs OpenCode in a throwaway container (`opencode` compose service, profile `opencode`), same mount/hiding model as `vibe.sh` (all of `~/projects` read-only, named projects writable with whole `.git` read-only, secret files and `opencode/hide.txt` paths shown empty, `--shell` gives bash with the same view, each named project's `.envrc` loaded after the user drop): no GPU, ports, SSH, or credentials, or LAN except llm-server's Ollama. Config is generated fresh from `~/.config/opencode` on every launch, secrets stripped, `~/projects` rewritten to `/workspace/projects`, and mounted read-only; host `commands` and `AGENTS.md` mounted read-only. Sessions run with `--standalone` so no background server lingers. State in `data/opencode-data`. Binary pinned via `OPENCODE_VERSION` in the Dockerfile (GitHub release, sha256-verified) |
| `default-venv.txt` | Audited, hash-pinned packages for the image's default venv (`/home/claude/.venv`, first on PATH): httpx, pyyaml, python-dotenv and their dependencies. Installed with `--require-hashes --only-binary=:all:`; per-project venvs don't include them. Change only after a new dependency audit |
| `scripts/agentsafe-venv` | In the image as `/usr/local/bin/agentsafe-venv`: prints (and creates) the project's container virtualenv under `~/venvs` (`data/venvs`), since host `.venv` folders point at the host's Python |

## Important Conventions

- The global `CLAUDE.md` is bind-mounted from the host's `~/.claude/CLAUDE.md` (not a local copy in `config/`), so container preferences stay in sync with the host automatically.
- All secrets live under `config/` and are bind-mounted read-only. Never bake secrets into the Docker image.
- The container runs as non-root user `claude`, built with the host user's UID/GID (`start.sh` passes them; `rebuild.sh` exports them for compose; the Dockerfile default of 1000 is only a fallback) so bind-mounted `data/` folders stay usable from both sides. Entrypoint runs as root only for setup, then drops privileges via `gosu`.
- iptables rules are applied in `entrypoint.sh` — any network policy changes go there.
- `config/settings.json` is mounted read-only into the container as the Claude CLI's user settings. It controls tool permissions (Read, Edit, Write, Glob, Grep, Bash), deny rules for secrets, statusline, Cortex hooks, and disables auto-updates (which can't work in the container since the CLI is installed as root at build time).
- Cortex memory integration is optional. It requires `claude-cortex-core` cloned and built on the host, with volumes mounting the runtime (ro) and `~/.claude-cortex` data directory (rw). The shared SQLite DB uses WAL mode; concurrent host+container writes may cause contention.
- The `docker-compose.example.yml` is the user-facing template; `docker-compose.yml` is the active config (gitignored).
