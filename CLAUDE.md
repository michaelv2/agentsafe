# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

AgentSafe is a hardened Docker sandbox for running coding agents locally on WSL2. It provides GPU passthrough (NVIDIA), network isolation via iptables, and GitHub integration through a machine user PAT. The main container has no published ports or SSH and only mounts explicitly configured projects; Vibe and OpenCode run in isolated throwaway containers that mount only the projects named at launch. The codebase is primarily Bash scripts and Docker/YAML configuration, with shell regression tests under `tests/`.

## Build & Run Commands

```bash
# One-time host setup (NVIDIA toolkit, directory creation, placeholder configs)
scripts/setup-host.sh

# Optional main-container launch (pre-flight checks, auto-build if needed, docker compose up)
scripts/start.sh

# Rebuild the image without starting the main container
scripts/rebuild.sh

# Build image manually (pass your UID/GID; the Dockerfile falls back to 1000, which locks you out of data/vibe and data/venvs if your UID differs)
docker build --build-arg CLAUDE_UID="$(id -u)" --build-arg CLAUDE_GID="$(id -g)" -t agentsafe:latest .

# Run all shell regression tests
bash tests/run.sh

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
    │   4. Apply iptables egress rules (default: block RFC 1918, allow public internet + Ollama; or offline/ollama-only)
    │   5. Drop privileges and exec CMD as the claude user
    │
    ├── Bind-mounted volumes (all secrets are read-only from host):
    │   /workspace (rw), explicitly named projects only, credentials-seed (ro),
    │   git-credentials (ro), settings.json (ro), statusline.sh (ro),
    │   CLAUDE.md (ro, from host ~/.claude/), .aiexclude (ro)
    │
    ├── CUDA runtime (from nvidia/cuda:12.8.1-cudnn-runtime-ubuntu24.04):
    │   libcudart 12.8, libcublas 12.8, cuDNN 9.8
    │   Available for local embeddings, ML inference, and GPU compute
    │
    └── Security layers:
        cap_drop ALL + selective cap_add, non-root user, no-new-privileges,
        no published ports or SSH, .aiexclude blocks credential reads
```

**Key design decisions:**
- OAuth credentials are copied from a read-only seed to a writable path so the CLI can refresh tokens; refreshed tokens are lost on container restart (by design).
- GitHub uses HTTPS with a fine-grained PAT (not SSH keys) for per-repo permission scoping.
- Network egress blocks all RFC 1918/link-local ranges to prevent LAN lateral movement, but allows public internet (HTTPS, pip, GitHub) and a configurable Ollama host by default. `AGENTSAFE_EGRESS=offline` allows loopback only, and `AGENTSAFE_EGRESS=ollama` allows loopback plus the exact configured `OLLAMA_HOSTS` only (default DROP); `package-scan.sh` uses `ollama` mode.
- `config/.aiexclude` prevents the Claude CLI from reading any secrets mounted into the container.

## File Roles

| File | Purpose |
|---|---|
| `Dockerfile` | Multi-stage build: builder (`node:22-slim`) + runtime (`nvidia/cuda:12.8.1-cudnn-runtime-ubuntu24.04` with Node.js 22 via NodeSource). Installs Claude CLI, Python venv, iptables, tini. CUDA runtime + cuDNN 9 available for GPU workloads |
| `docker-compose.yml` | Main container config: GPU runtime, no project mounts by default (use `mount-project.sh`), no published ports or SSH, no automatic restart, volume mounts, env, capabilities |
| `entrypoint.sh` | Container init: credential setup, git config, iptables rules, privilege drop |
| `scripts/setup-host.sh` | Host one-time setup: NVIDIA toolkit install, directory/placeholder creation |
| `scripts/start.sh` | Optional main-container launcher: pre-flight config checks, auto-build, compose up |
| `scripts/rebuild.sh` | Rebuilds the image without starting the main container |
| `scripts/mount-project.sh` | Adds, changes, or shows explicit read-only/writable project mounts in `docker-compose.yml`; validates secret/escape symlinks and generates `/dev/null` secret masks via `secret-hiding.sh` |
| `config/settings.json` | Claude CLI settings: tool permissions, deny rules for secrets, statusline, auto-update disabled |
| `config/statusline.sh` | Claude CLI statusline script (model, cwd, context bar, cost) |
| `config/.aiexclude` | Glob patterns preventing Claude from reading secrets |
| `scripts/vibe.sh` | Runs Mistral Vibe in a throwaway container (`vibe` compose service, profile `vibe`) that mounts only the named projects: positional projects and `-w`/`--write` projects writable (whole `.git` read-only), `-r`/`--read` projects read-only; unnamed projects are absent. Secret files (incl. `.envrc`) and `vibe/hide.txt` paths are shown empty inside mounted projects (`--shell` gives bash with the same view), and each named project's `.envrc` is loaded as env vars in place of direnv (only its `export KEY=value` lines; `source`, `dotenv` etc. are ignored), and keys granted by `scripts/agentsafe-secret` from host `secrets.env` + `project-keys.yaml` are merged after them (resolver values win; Vibe's own Mistral key can come from the resolver instead of `data/vibe/.env`). No GPU, ports, SSH, credentials beyond Vibe's own key, or LAN except llm-server's Ollama port (for local subagents); host `~/.vibe/agents` and `~/.vibe/skills` copied with symlinks resolved and mounted read-only; can't commit or push. `data/vibe/config.toml` is a copy of the host's `~/.vibe/config.toml`, refreshed at every launch (a change saved inside the container lasts until then); the settings that differ in the container are `VIBE_*` variables in the compose files. State in `data/vibe` |
| `vibe/` | Tracked Vibe templates: `constraints.txt` (audited, pinned dependency set for the image), `AGENTS.container.md` (appended to the host's `~/.vibe/AGENTS.md` on every run), `hide.txt` (paths sessions see as empty) |
| `opencode/` | Tracked OpenCode templates: `AGENTS.container.md` (appended to the host's global AGENTS.md in the generated config), `hide.txt` (paths sessions see as empty) |
| `scripts/opencode.sh` | Runs OpenCode in a throwaway container (`opencode` compose service, profile `opencode`), same isolated mount/hiding model as `vibe.sh`: only named projects are mounted, `-r`/`--read` read-only and `-w`/`--write` writable with whole `.git` read-only; secret files and `opencode/hide.txt` paths shown empty; `--shell` gives bash with the same view; each named project's `.envrc` loaded after the user drop, and keys granted by `scripts/agentsafe-secret` from host `~/.config/agentsafe/secrets.env` + `project-keys.yaml` (used by both `opencode.sh` and `vibe.sh`; source files never mounted) are merged after them so resolver values win. No GPU, ports, SSH, credentials, or LAN except llm-server's Ollama. Requires an explicit `--profile <name>` (`~/.config/opencode/opencode.<name>.json`) or `--config <path>` so local/hosted permission sets never mix. Config is generated fresh each launch, secrets stripped, updates/sharing disabled, `~/projects` rewritten, and mounted read-only; generated `AGENTS.md` combines host instructions with `opencode/AGENTS.container.md`; host `commands/`, `agents/`, `skills/` copied into the generated config dir with symlinks resolved (read-only); ephemeral container state seeded from host `~/.local/state/opencode/kv.json` UI prefs (mounted at `/home/claude/.local/state`, writable only for the session); repository `opencode.json(c)`, `.opencode`, and `.agents` paths masked in mounted projects. Accepts generic workflow attachment options: repeatable `--mount-ro HOST:CONTAINER` (read-only, non-symlink host path), `--env-file FILE` (regular non-symlink `KEY=VALUE` file appended to the private env map), `--skill-dir DIR` (non-symlink dir with `SKILL.md`, copied into generated config `skills/`), and `--append-instructions FILE` (regular non-symlink file appended to generated `AGENTS.md`). Runs `--standalone --auto`. State in `data/opencode-data`. Binary pinned via `OPENCODE_VERSION` in the Dockerfile (GitHub release, sha256-verified) |
| `default-venv.txt` | Audited, hash-pinned packages for the image's default venv (`/home/claude/.venv`, first on PATH): httpx, pyyaml, python-dotenv and their dependencies. Installed with `--require-hashes --only-binary=:all:`; per-project venvs don't include them. Change only after a new dependency audit |
| `scripts/agentsafe-venv` | In the image as `/usr/local/bin/agentsafe-venv`: prints (and creates) the project's container virtualenv under `~/venvs` (`data/venvs`), since host `.venv` folders point at the host's Python |
| `scripts/package-scan.sh` | Runtime contract v1 for `agentsafe-workflows` package-scan jobs: `--version`, `--capabilities`, or `--scan-root DIR --overlay DIR --report-out FILE [--log-out FILE] [--timeout SECONDS] -- COMMAND...`. Runs an ephemeral `package-scan` container with only the scan root and overlay mounted read-only, captures stdout/stderr on the host, and uses `AGENTSAFE_EGRESS=ollama` (no host secrets, projects, Docker socket, GPU, or persistent state). Requires an image rebuilt with the current `entrypoint.sh` |
| `docker-compose.yml` / `docker-compose.example.yml` | Services: main `agentsafe`, throwaway `vibe` and `opencode`, and the ephemeral `package-scan` job service (profile `package-scan`). Launchers add the per-run mounts and never rely on `docker compose run` directly |

## Important Conventions

- The global `CLAUDE.md` is bind-mounted from the host's `~/.claude/CLAUDE.md` (not a local copy in `config/`), so container preferences stay in sync with the host automatically.
- Host secrets live under `~/.config/agentsafe/` and are bind-mounted read-only. Never bake secrets into the Docker image.
- The container runs as non-root user `claude`, built with the host user's UID/GID (`start.sh` passes them; `rebuild.sh` exports them for compose; the Dockerfile default of 1000 is only a fallback) so bind-mounted `data/` folders stay usable from both sides. Entrypoint runs as root only for setup, then drops privileges via `gosu`.
- iptables rules are applied in `entrypoint.sh` — any network policy changes go there.
- `config/settings.json` is mounted read-only into the container as the Claude CLI's user settings. It controls tool permissions (Read, Edit, Write, Glob, Grep, Bash), deny rules for secrets, statusline, and disables auto-updates (which can't work in the container since the CLI is installed as root at build time).
- The `docker-compose.example.yml` is the user-facing template; `docker-compose.yml` is the active config (gitignored).
