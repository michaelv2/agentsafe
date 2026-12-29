#!/usr/bin/env bash
# opencode.sh — run OpenCode in a throwaway AgentSafe container.
#
# Usage: scripts/opencode.sh <project> [project...] [opencode options...]
#        scripts/opencode.sh <project> --shell     # bash with the same mounts, to check what's visible
#
# Sessions outlive the container (they're saved in data/opencode-data), so to make another project
# writable mid-session, exit while OpenCode is waiting for input and relaunch with the extra project
# and -c. Keep the same first project: -c continues the most recent session started in that folder.
#
# Every project in ~/projects is readable at /workspace/projects. The ones you name are writable
# (each with .git/hooks and .git/config read-only, so nothing planted there runs when you use git
# on the host), and the session starts in the first. To write to another project, relaunch with it
# named. Secrets stay hidden: .env/.envrc files, keys and credentials files appear empty, and the
# folders listed in opencode/hide.txt (credentials, agent transcripts) appear as empty folders.
# Both lists are rebuilt at every launch. The container can commit but not push: review and push
# from the host.
#
# Each run starts a fresh container (the "opencode" service in docker-compose.yml) and removes it on
# exit, so nothing needs restarting and the main agentsafe container is left alone. The project
# mounts are added here rather than in docker-compose.yml so they never go in without the hiding.
#
# Each named project's .envrc is loaded into the session's environment, so the same file serves
# direnv on the host and OpenCode here. Only its `export KEY=value` lines are loaded; other lines
# (source .venv/bin/activate, dotenv, PATH_add) are host-only and ignored. The file itself appears
# empty inside the container, but OpenCode can see every loaded value with `env`.
#
# OpenCode's state lives in data/opencode-data (opencode.db, sessions, logs) and its config in
# data/opencode-config. The config is seeded once, on first run, from ~/.config/opencode with all
# apiKey fields stripped (the only cloud provider in it, together, is then unusable — Ollama on
# llm-server is the intended provider in here) and `~/projects` paths rewritten to
# /workspace/projects. Edit data/opencode-config/opencode.json afterwards; it is not re-seeded.
# Host ~/.config/opencode/commands and ~/.claude/AGENTS.md are mounted read-only on top.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$HOME/projects"
WS=/workspace/projects

PROJECTS=()
# `run`/`serve` etc. are positional subcommands, not project names: stop parsing
# projects at the first one (vibe has no subcommands, so vibe.sh doesn't need this)
while [[ $# -gt 0 && "$1" != -* ]]; do
    case " $1 " in
        *" run "*|*" serve "*|*" mini "*|*" acp "*|*" api "*|*" models "*|*" auth "*|*" mcp "*|*" plugin "*|*" stats "*|*" session "*|*" service "*|*" reload "*|*" machine "*|*" pair "*|*" completions "*|*" upgrade "*|*" update "*|*" uninstall "*|*" wizard "*|*" help "*) break ;;
    esac
    if [[ "$1" == */* || "$1" == .* || ! -d "$ROOT/$1" ]]; then
        echo "Error: no project '$1' in ~/projects" >&2
        exit 1
    fi
    PROJECTS+=("$1")
    shift
done
if [[ ${#PROJECTS[@]} -eq 0 ]]; then
    echo "Usage: $0 <project> [project...] [opencode options...]" >&2
    exit 1
fi

# OpenCode's config and state: created private on first run, config seeded from the host
mkdir -p -m 700 data/opencode-config data/opencode-data data/venvs
if [[ ! -f data/opencode-config/opencode.json && -f "$HOME/.config/opencode/opencode.json" ]]; then
    python3 - "$HOME/.config/opencode/opencode.json" data/opencode-config/opencode.json <<'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    cfg = json.load(f)
def strip(node):
    if isinstance(node, dict):
        for key in list(node):
            if key == "apiKey":
                del node[key]
            else:
                strip(node[key])
    elif isinstance(node, list):
        for item in node:
            strip(item)
strip(cfg)
# Inside the container, ~/projects is /workspace/projects
cfg = json.dumps(cfg).replace("~/projects", "/workspace/projects")
# Fix the ollama provider to the container's extra_hosts name is unnecessary:
# llm-server resolves to 192.168.1.74 inside the container, so baseURL is unchanged.
with open(sys.argv[2], "w") as f:
    f.write(cfg + "\n")
PYEOF
    echo "[opencode.sh] seeded data/opencode-config/opencode.json from ~/.config/opencode (apiKeys stripped)" >&2
fi
if [[ ! -f data/opencode-config/cli.json && -f "$HOME/.config/opencode/cli.json" ]]; then
    cp "$HOME/.config/opencode/cli.json" data/opencode-config/cli.json
fi

# --shell: a bash shell with exactly the mounts and hiding a session gets, to see what it can see
# --standalone: a private server for this container, so no background service lingers after exit
CMD=(opencode --standalone)
if [[ "${1:-}" == "--shell" ]]; then
    shift
    CMD=(bash)
fi

# All projects read-only; the named ones writable on top
MOUNTS=(-v "$ROOT:$WS:ro")
for p in "${PROJECTS[@]}"; do
    MOUNTS+=(-v "$ROOT/$p:$WS/$p")
    for g in .git/hooks .git/config; do
        if [[ -e "$ROOT/$p/$g" ]]; then
            MOUNTS+=(-v "$ROOT/$p/$g:$WS/$p/$g:ro")
        fi
    done
done

# Paths listed in opencode/hide.txt show up empty: folders as empty folders, files as empty files
mkdir -p data/empty
chmod 555 data/empty
HIDDEN_DIRS=()
while IFS= read -r line; do
    line="${line%%#*}"
    line="${line%"${line##*[![:space:]]}"}"
    if [[ -z "$line" ]]; then
        continue
    elif [[ -d "$ROOT/$line" ]]; then
        MOUNTS+=(-v "$PWD/data/empty:$WS/$line:ro")
        HIDDEN_DIRS+=("${line%/}/")
    elif [[ -f "$ROOT/$line" ]]; then
        MOUNTS+=(-v "/dev/null:$WS/$line:ro")
    fi
done < opencode/hide.txt

# Secret files show up empty, wherever they are (those in hidden folders are covered already)
HIDDEN=0
while IFS= read -r -d '' f; do
    rel="${f#"$ROOT/"}"
    for d in "${HIDDEN_DIRS[@]}"; do
        [[ "$rel" == "$d"* ]] && continue 2
    done
    MOUNTS+=(-v "/dev/null:$WS/$rel:ro")
    HIDDEN=$((HIDDEN + 1))
done < <(find "$ROOT" \
    \( -name node_modules -o -name .git -o -name __pycache__ -o -name .mypy_cache \
       -o -name '.venv*' -o -name venv -o -name '*-venv' \) -prune \
    -o -type f \( -name .env -o \( -name '.env.*' ! -name .env.example \) -o -name .envrc -o -name .netrc \
       -o -name .bashrc_env -o -name '.bashrc_env~' \
       -o -name '*.pem' -o -name '*.key' -o -name '*credentials*.json' -o -name git-credentials \
       -o -name .git-credentials -o -name 'id_rsa*' -o -name 'id_ed25519*' -o -name 'id_ecdsa*' \) \
    -print0 2>/dev/null)
echo "[opencode.sh] writable: ${PROJECTS[*]}; all other projects read-only; $HIDDEN secret files hidden" >&2

# Each named project's .envrc as environment variables (later projects win on conflicts)
ENV_ARGS=()
for p in "${PROJECTS[@]}"; do
    f="$ROOT/$p/.envrc"
    [[ -f "$f" ]] || continue
    # Only the KEY=value lines, through a pipe (no temp file with the values) that stays open
    # across the exec below. Other lines (source, dotenv, layout, PATH_add) are host-only.
    exec {fd}< <(grep -E '^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' "$f")
    ENV_ARGS+=(--env-from-file "/dev/fd/$fd")
    other=$(grep -cvE '^[[:space:]]*(#.*)?$|^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' "$f" || true)
    echo "[opencode.sh] env vars from $p/.envrc$([[ $other -gt 0 ]] && echo " (ignored $other host-only line(s))")" >&2
done

exec docker compose --profile opencode run --rm "${MOUNTS[@]}" "${ENV_ARGS[@]}" -w "$WS/${PROJECTS[0]}" \
    opencode "${CMD[@]}" "$@"
