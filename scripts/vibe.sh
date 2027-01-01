#!/usr/bin/env bash
# vibe.sh — run Mistral Vibe in a throwaway AgentSafe container.
#
# Usage: scripts/vibe.sh <project> [project...] [vibe options...]
#        scripts/vibe.sh -r <project> [project...] -w <project> [vibe options...]
#        scripts/vibe.sh <project> --setup     # first time: store a Vibe-only Mistral key
#        scripts/vibe.sh <project> --shell     # bash with the same mounts, to check what's visible
#        scripts/vibe.sh <project> [project...] -c   # continue the last session (e.g. after adding a project)
#
# Only the projects named on the command line are mounted at /workspace/projects/<name>.
# Positional projects, and those after -w/--write, are writable; projects after -r/--read are
# read-only. Writable projects have their whole .git directory read-only, so host git cannot run
# agent-written metadata. Unnamed projects are not mounted at all. The session starts in the first
# project. To change projects, relaunch; exit while Vibe waits for input and use -c to continue.
# Keep the same first project: -c continues the most recent session started in that folder.
# --resume without an ID picks from older sessions instead.
#
# Edit files and review diffs; the user commits and pushes from the host. Secrets stay hidden
# inside mounted projects: .env/.envrc files, keys and credentials files appear empty, and the
# folders listed in vibe/hide.txt (credentials, agent transcripts) appear as empty folders. Both
# lists are rebuilt at every launch.
#
# Each run starts a fresh container (the "vibe" service in docker-compose.yml) and removes it on
# exit, so nothing needs restarting and the main agentsafe container is left alone. The project
# mounts are added here rather than in docker-compose.yml so they never go in without the hiding.
#
# Each named project's .envrc is loaded into the session's environment, so the same file serves
# direnv on the host and Vibe here. Only its `export KEY=value` lines are loaded; other lines
# (source .venv/bin/activate, dotenv, PATH_add) are host-only and ignored. The file itself appears
# empty inside the container, but Vibe can see every loaded value with `env`.
#
# Vibe's config is a copy of your host ~/.vibe/config.toml, made at every launch, so the host file
# is the one to edit and the two can't drift apart for long. A change made inside the container
# (/model, /config, an edit to the file) lasts until the next launch, which replaces the file. The
# settings that differ in the container (auto-approve, tool permissions enforced, updates and
# telemetry off) are VIBE_* variables in docker-compose.yml; the tool denylists stay in the
# copied config.toml, and the empty-file mounts below hide secret files from every tool.
#
# Vibe's state lives in data/vibe (.env with the key, sessions). AGENTS.md there is rebuilt on every
# run from ~/.vibe/AGENTS.md plus vibe/AGENTS.container.md, so edit those instead.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/project-guard.sh"
source "$SCRIPT_DIR/git-guard.sh"
source "$SCRIPT_DIR/secret-hiding.sh"
cd "$SCRIPT_DIR/.."
ROOT="$HOME/projects"
WS=/workspace/projects
SECRETS_DIR="${AGENTSAFE_SECRETS_DIR:-$HOME/.config/agentsafe}"
PROJECT_KEYS_FILE="$SECRETS_DIR/project-keys.yaml"

declare -a PROJECTS=() PROJECTS_RW=() PROJECTS_RO=()
PROJECT_MODE="rw"
SHELL_MODE=0

add_project() {
    local name="$1" mode="$2" existing
    if [[ "$name" == */* || "$name" == .* || ! -d "$ROOT/$name" ]]; then
        echo "Error: no project '$name' in ~/projects" >&2
        exit 1
    fi
    if [[ -L "$ROOT/$name" ]]; then
        echo "Error: project '$name' is a symlink; refusing mount" >&2
        exit 1
    fi
    for existing in "${PROJECTS[@]}"; do
        if [[ "$existing" == "$name" ]]; then
            echo "Error: project '$name' named more than once" >&2
            exit 1
        fi
    done
    if [[ "$mode" == "rw" ]]; then
        if project_is_protected "$ROOT" "$name"; then
            echo "Error: project '$name' is host-control code and cannot be mounted writable" >&2
            exit 1
        fi
        git_layout_is_safe "$ROOT/$name" || exit 1
        PROJECTS_RW+=("$name")
    else
        PROJECTS_RO+=("$name")
    fi
    PROJECTS+=("$name")
}

project_mounted() {
    local name="$1" existing
    for existing in "${PROJECTS[@]}"; do
        [[ "$existing" == "$name" ]] && return 0
    done
    return 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -r|--read)
            PROJECT_MODE="ro"
            shift
            continue
            ;;
        -w|--write)
            PROJECT_MODE="rw"
            shift
            continue
            ;;
        --shell)
            SHELL_MODE=1
            shift
            continue
            ;;
        -*)
            break
            ;;
    esac
    add_project "$1" "$PROJECT_MODE"
    shift
done
if [[ ${#PROJECTS[@]} -eq 0 ]]; then
    echo "Usage: $0 [-r|--read] [-w|--write] <project> [project...] [vibe options...]" >&2
    exit 1
fi

# Vibe's home: created private on first run. Its config.toml is a fresh copy of the host's on every
# run, so edit ~/.vibe/config.toml on the host; changes saved inside the container are replaced.
if [[ ! -f "$HOME/.vibe/config.toml" ]]; then
    echo "Error: no ~/.vibe/config.toml on the host. The container runs on a copy of that file;" >&2
    echo "create it on the host (Vibe writes it when you save a setting there) and relaunch." >&2
    exit 1
fi
mkdir -p -m 700 data/vibe
cp "$HOME/.vibe/config.toml" data/vibe/config.toml
chmod 600 data/vibe/config.toml   # match the host file: a fresh cp would leave it world-readable

# Fail closed if the host config lost the env-file denylists: the container relies on the
# copied config for them (the empty-file mounts below are the other layer, but only cover
# ~/projects). To drop the denylists deliberately, remove this check — that makes the
# decision explicit instead of silent.
python3 - data/vibe/config.toml <<'PYEOF'
import sys
import tomllib

ENV_FILE_PATTERNS = (
    "**/.env", "**/.env.*", "**/.env~",
    "**/.envrc", "**/.envrc.*",
    "**/.bashrc_env", "**/.bashrc_env~",
)
with open(sys.argv[1], "rb") as f:
    tools = tomllib.load(f).get("tools", {})
problems = []
for tool in ("read_file", "write_file", "edit"):
    denylist = (tools.get(tool) or {}).get("denylist") or []
    missing = [p for p in ENV_FILE_PATTERNS if p not in denylist]
    if missing:
        problems.append(f"tools.{tool} denylist missing: {', '.join(missing)}")
if problems:
    print("Error: the copied config.toml no longer denies env files; the container relies on"
          " this (the empty-file mounts only cover ~/projects).", file=sys.stderr)
    for p in problems:
        print(f"  {p}", file=sys.stderr)
    print("Restore the denylists in ~/.vibe/config.toml on the host, or remove this check in"
          " scripts/vibe.sh to drop them intentionally.", file=sys.stderr)
    sys.exit(1)
PYEOF

{ cat "$HOME/.vibe/AGENTS.md" 2>/dev/null || true; cat vibe/AGENTS.container.md; } > data/vibe/AGENTS.md

# --shell: a bash shell with exactly the mounts and hiding a session gets, to see what it can see
CMD=(vibe --trust --add-dir "$WS")
if [[ "$SHELL_MODE" == "1" ]]; then
    CMD=(bash)
fi

# Only the named projects are mounted. For writable git repos the whole .git
# directory stays read-only so host git cannot run agent-written metadata
# (config, hooks, commondir, index, alternates); edit and commit from the host.
MOUNTS=()
for p in "${PROJECTS_RW[@]}"; do
    MOUNTS+=(-v "$ROOT/$p:$WS/$p")
    if [[ -d "$ROOT/$p/.git" ]]; then
        MOUNTS+=(-v "$ROOT/$p/.git:$WS/$p/.git:ro")
    fi
    mkdir -p "data/venvs/$p"
    MOUNTS+=(-v "$PWD/data/venvs/$p:/home/claude/venvs/$p")
done
for p in "${PROJECTS_RO[@]}"; do
    MOUNTS+=(-v "$ROOT/$p:$WS/$p:ro")
    mkdir -p "data/venvs/$p"
    MOUNTS+=(-v "$PWD/data/venvs/$p:/home/claude/venvs/$p")
done

# Paths listed in vibe/hide.txt show up empty, only inside the named projects.
mkdir -p data/empty
chmod 555 data/empty
HIDDEN_DIRS=()
while IFS= read -r line; do
    line="${line%%#*}"
    line="${line%"${line##*[![:space:]]}"}"
    if [[ -z "$line" ]]; then
        continue
    fi
    top="${line%%/*}"
    if ! project_mounted "$top"; then
        continue
    fi
    if [[ -d "$ROOT/$line" ]]; then
        MOUNTS+=(-v "$PWD/data/empty:$WS/$line:ro")
        HIDDEN_DIRS+=("${line%/}/")
    elif [[ -f "$ROOT/$line" ]]; then
        MOUNTS+=(-v "/dev/null:$WS/$line:ro")
    fi
done < vibe/hide.txt

# Secret files show up empty inside mounted projects (those in hidden folders are covered already).
# Symlinks are rejected up front if secret-named or escaping into container secrets.
validate_secret_symlinks "$ROOT" "${PROJECTS[@]}" || exit 1
HIDDEN=0
while IFS= read -r -d '' f; do
    rel="${f#"$ROOT/"}"
    for d in "${HIDDEN_DIRS[@]}"; do
        [[ "$rel" == "$d"* ]] && continue 2
    done
    MOUNTS+=(-v "/dev/null:$WS/$rel:ro")
    HIDDEN=$((HIDDEN + 1))
done < <(for p in "${PROJECTS[@]}"; do find_secret_paths "$ROOT/$p"; done)
rw_display="${PROJECTS_RW[*]:-}"
ro_display="${PROJECTS_RO[*]:-}"
[[ -n "$rw_display" ]] || rw_display="(none)"
[[ -n "$ro_display" ]] || ro_display="(none)"
echo "[vibe.sh] rw: ${rw_display}; ro: ${ro_display}; other projects not mounted; $HIDDEN secret files hidden" >&2

# Each named project's .envrc becomes a private map mounted read-only. The container
# loads it in agentsafe-run after gosu drops root, so it never enters the root
# entrypoint's environment. Other lines (source, dotenv, layout, PATH_add) are ignored.
ENV_FILE=""
RESOLVER_ENV=""
COMPONENTS_TMP=""
cleanup_files() {
    if [[ -n "$ENV_FILE" ]]; then
        rm -f -- "$ENV_FILE"
    fi
    if [[ -n "$RESOLVER_ENV" ]]; then
        rm -f -- "$RESOLVER_ENV"
    fi
    if [[ -n "$COMPONENTS_TMP" ]]; then
        rm -rf -- "$COMPONENTS_TMP"
    fi
}
trap cleanup_files EXIT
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
    echo "[vibe.sh] env vars from $p/.envrc$([[ $other -gt 0 ]] && echo " (ignored $other host-only line(s))")" >&2
done

# Resolve host-only keys through the access map; append after project .envrc
# values so granted keys win on collision. A missing access map means no host
# grants; a present but invalid map fails closed.
append_resolved_env() {
    local tool="$1" profile="$2"
    shift 2
    [[ -e "$PROJECT_KEYS_FILE" || -L "$PROJECT_KEYS_FILE" ]] || return 0
    RESOLVER_ENV="$(mktemp "${TMPDIR:-/tmp}/agentsafe-resolved-env.XXXXXX")"
    chmod 600 "$RESOLVER_ENV"
    local -a resolver_args=(render --tool "$tool" --out "$RESOLVER_ENV")
    if [[ -n "$profile" ]]; then
        resolver_args+=(--profile "$profile")
    fi
    local project
    for project in "$@"; do
        resolver_args+=(--project "$project")
    done
    "$SCRIPT_DIR/agentsafe-secret" "${resolver_args[@]}" >&2
    if [[ -s "$RESOLVER_ENV" ]]; then
        if [[ -z "$ENV_FILE" ]]; then
            ENV_FILE="$(mktemp "${TMPDIR:-/tmp}/agentsafe-env.XXXXXX")"
            chmod 600 "$ENV_FILE"
        fi
        cat "$RESOLVER_ENV" >> "$ENV_FILE"
    fi
}
append_resolved_env vibe "" "${PROJECTS[@]}"
if [[ -n "$ENV_FILE" ]]; then
    MOUNTS+=(-v "$ENV_FILE:/run/agentsafe-env:ro")
fi

# Host custom agents and skills stay read-only. Copy them with symlinks resolved
# so links into host-only repos work inside the container.
COMPONENTS_TMP="$(mktemp -d "${TMPDIR:-/tmp}/agentsafe-vibe-components.XXXXXX")"
chmod 700 "$COMPONENTS_TMP"
for d in agents skills; do
    if [[ -d "$HOME/.vibe/$d" ]]; then
        cp -RL -- "$HOME/.vibe/$d" "$COMPONENTS_TMP/$d"
        chmod -R u+rwX,go+rX,go-w "$COMPONENTS_TMP/$d"
        MOUNTS+=(-v "$COMPONENTS_TMP/$d:/home/claude/.vibe/$d:ro")
    fi
done

# Vibe needs a Mistral key from the resolver or the legacy state .env.
if [[ "${CMD[0]}" == vibe && " $* " != *" --setup "* ]]; then
    has_vibe_key=0
    if [[ -f data/vibe/.env ]]; then
        has_vibe_key=1
    fi
    if [[ -n "$RESOLVER_ENV" && -s "$RESOLVER_ENV" ]] && grep -q '^MISTRAL_API_KEY=' "$RESOLVER_ENV"; then
        has_vibe_key=1
    fi
    if [[ "$has_vibe_key" != 1 ]]; then
        echo "No Mistral key for the container. Grant MISTRAL_API_KEY in $PROJECT_KEYS_FILE" >&2
        echo "(from $SECRETS_DIR/secrets.env), or create a separate Vibe key and run:  $0 ${PROJECTS[0]} --setup" >&2
        exit 1
    fi
fi

docker compose --profile vibe run --rm "${MOUNTS[@]}" -w "$WS/${PROJECTS[0]}" \
    vibe "${CMD[@]}" "$@"
