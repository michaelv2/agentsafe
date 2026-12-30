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
# (each with its whole .git directory read-only, so host git cannot run agent-written metadata),
# and the session starts in the first. To write to another project, relaunch with it named. Edit
# files and review diffs; the user commits and pushes from the host. Secrets stay hidden:
# .env/.envrc files, keys and credentials files appear empty, and the folders listed in
# opencode/hide.txt (credentials, agent transcripts) appear as empty folders. Both lists are
# rebuilt at every launch.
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
# OpenCode's state lives in data/opencode-data (opencode.db, sessions, logs). Its config is
# generated fresh on every launch from ~/.config/opencode, with secret fields/auth headers stripped
# and `~/projects` paths rewritten to /workspace/projects, then mounted read-only (edit the host
# config; in-container changes do not persist). Host ~/.config/opencode/commands and
# ~/.claude/AGENTS.md are mounted read-only on top.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/project-guard.sh"
source "$SCRIPT_DIR/git-guard.sh"
source "$SCRIPT_DIR/secret-hiding.sh"
cd "$SCRIPT_DIR/.."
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
    if project_is_protected "$ROOT" "$1"; then
        echo "Error: project '$1' is host-control code and cannot be mounted writable" >&2
        exit 1
    fi
    git_layout_is_safe "$ROOT/$1" || exit 1
    PROJECTS+=("$1")
    shift
done
if [[ ${#PROJECTS[@]} -eq 0 ]]; then
    echo "Usage: $0 <project> [project...] [opencode options...]" >&2
    exit 1
fi

# OpenCode state persists, but config is generated fresh from the host on every launch,
# sanitized, and mounted read-only. In-container config changes do not carry forward.
mkdir -p -m 700 data/opencode-data
CONFIG_TMP="$(mktemp -d "${TMPDIR:-/tmp}/agentsafe-opencode-config.XXXXXX")"
chmod 700 "$CONFIG_TMP"
ENV_FILE=""
cleanup_files() {
    if [[ -n "$ENV_FILE" ]]; then
        rm -f -- "$ENV_FILE"
    fi
    if [[ -n "$CONFIG_TMP" ]]; then
        rm -rf -- "$CONFIG_TMP"
    fi
}
trap cleanup_files EXIT
python3 - "$HOME/.config/opencode" "$CONFIG_TMP" <<'PYEOF'
import json, os, sys

src, dst = sys.argv[1], sys.argv[2]
SECRET_KEYS = {
    "apikey", "token", "accesstoken", "refreshtoken", "secret",
    "clientsecret", "password", "authorization", "xapikey", "cookie",
    "credentials", "privatekey",
}

def sanitize(node):
    if isinstance(node, dict):
        out = {}
        for key, value in node.items():
            norm = key.lower().replace("-", "").replace("_", "")
            if norm in SECRET_KEYS:
                continue
            out[key] = sanitize(value)
        return out
    if isinstance(node, list):
        return [sanitize(item) for item in node]
    return node

def write_sanitized(name, required=True):
    path = os.path.join(src, name)
    if not os.path.isfile(path):
        return
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except Exception as exc:
        if required:
            raise
        print(f"[opencode.sh] warning: skipping unsanitizable {name}: {exc}", file=sys.stderr)
        return
    data = sanitize(data)
    text = json.dumps(data, indent=2).replace("~/projects", "/workspace/projects")
    out = os.path.join(dst, name)
    with open(out, "w", encoding="utf-8") as f:
        f.write(text + "\n")
    os.chmod(out, 0o600)

write_sanitized("opencode.json", required=True)
write_sanitized("cli.json", required=False)
PYEOF
echo "[opencode.sh] generated sanitized OpenCode config from ~/.config/opencode (read-only)" >&2

# --shell: a bash shell with exactly the mounts and hiding a session gets, to see what it can see
# --standalone: a private server for this container, so no background service lingers after exit
CMD=(opencode --standalone)
if [[ "${1:-}" == "--shell" ]]; then
    shift
    CMD=(bash)
fi

# All projects read-only; the named ones writable on top. For git repos the
# whole .git directory stays read-only so host git cannot run agent-written
# metadata (config, hooks, commondir, index, alternates); edit and commit from
# the host.
MOUNTS=(-v "$ROOT:$WS:ro" -v "$CONFIG_TMP:/home/claude/.config/opencode:ro")
for p in "${PROJECTS[@]}"; do
    MOUNTS+=(-v "$ROOT/$p:$WS/$p")
    if [[ -d "$ROOT/$p/.git" ]]; then
        MOUNTS+=(-v "$ROOT/$p/.git:$WS/$p/.git:ro")
    fi
    mkdir -p "data/venvs/$p"
    MOUNTS+=(-v "$PWD/data/venvs/$p:/home/claude/venvs/$p")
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

# Secret files show up empty, wherever they are (those in hidden folders are covered already).
# Symlinks are rejected up front if secret-named or escaping a writable project.
validate_secret_symlinks "$ROOT" "${PROJECTS[@]}" || exit 1
HIDDEN=0
while IFS= read -r -d '' f; do
    rel="${f#"$ROOT/"}"
    for d in "${HIDDEN_DIRS[@]}"; do
        [[ "$rel" == "$d"* ]] && continue 2
    done
    MOUNTS+=(-v "/dev/null:$WS/$rel:ro")
    HIDDEN=$((HIDDEN + 1))
done < <(find_secret_paths "$ROOT")
echo "[opencode.sh] writable: ${PROJECTS[*]}; all other projects read-only; $HIDDEN secret files hidden" >&2

# Each named project's .envrc becomes a private map mounted read-only. The container
# loads it in agentsafe-run after gosu drops root, so it never enters the root
# entrypoint's environment. Other lines (source, dotenv, layout, PATH_add) are ignored.
for p in "${PROJECTS[@]}"; do
    f="$ROOT/$p/.envrc"
    [[ -f "$f" ]] || continue
    if [[ -z "$ENV_FILE" ]]; then
        ENV_FILE="$(mktemp "${TMPDIR:-/tmp}/agentsafe-env.XXXXXX")"
        chmod 600 "$ENV_FILE"
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            printf '%s=%s\n' "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" >> "$ENV_FILE"
        fi
    done < "$f"
    other=$(grep -cvE '^[[:space:]]*(#.*)?$|^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' "$f" || true)
    echo "[opencode.sh] env vars from $p/.envrc$([[ $other -gt 0 ]] && echo " (ignored $other host-only line(s))")" >&2
done
if [[ -n "$ENV_FILE" ]]; then
    MOUNTS+=(-v "$ENV_FILE:/run/agentsafe-env:ro")
fi

docker compose --profile opencode run --rm "${MOUNTS[@]}" -w "$WS/${PROJECTS[0]}" \
    opencode "${CMD[@]}" "$@"
