#!/usr/bin/env bash
# opencode.sh — run OpenCode in a throwaway AgentSafe container.
#
# Usage: scripts/opencode.sh <project> [project...] --profile <name> [opencode options...]
#        scripts/opencode.sh -r <project> [project...] -w <project> --profile <name> [...]
#        scripts/opencode.sh <project> [project...] --config <host-config.json> [opencode options...]
#        scripts/opencode.sh <project> --shell --profile <name>   # inspect the same mounts
#
# Only the projects named on the command line are mounted at /workspace/projects/<name>.
# Positional projects, and those after -w/--write, are writable; projects after -r/--read are
# read-only. Writable projects have their whole .git directory read-only, so host git cannot run
# agent-written metadata. Unnamed projects are not mounted at all. The session starts in the first
# project. To change projects, relaunch; exit while OpenCode waits for input and use -c to continue.
# Keep the same first project: -c continues the most recent session started in that folder.
#
# Edit files and review diffs; the user commits and pushes from the host. Secrets stay hidden
# inside mounted projects: .env/.envrc files, keys and credentials files appear empty, repository
# opencode config/plugins are hidden, and the folders listed in opencode/hide.txt (credentials,
# agent transcripts) appear as empty folders. Both lists are rebuilt at every launch.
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
# OpenCode's config is generated fresh on every launch from the selected host profile:
#   --profile <name>  reads ~/.config/opencode/opencode.<name>.json
#   --config <path>   reads that host JSON file
# The profile is explicit so local-model and hosted-model permission sets do not mix by accident.
# Secret fields/auth headers are stripped, container overrides disable updates and sharing,
# `~/projects` paths are rewritten, and AGENTS.md combines the host global file with
# opencode/AGENTS.container.md. The generated directory is mounted read-only; edit the host config.
# Host commands/, agents/, and skills/ are copied into it with symlinks resolved,
# so links to host-only repos (such as claude-config) work inside the sandbox.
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

# Pull out launcher options wherever they appear, leaving OpenCode args in order.
RAW=("$@")
PASS=()
PROFILE=""
CONFIG_PATH=""
SHELL_MODE=0
declare -a EXTRA_ENV_FILES=() EXTRA_RO_MOUNTS=() EXTRA_SKILL_DIRS=() EXTRA_INSTRUCTIONS=()
i=0
while [[ "$i" -lt "${#RAW[@]}" ]]; do
    arg="${RAW[$i]}"
    case "${arg}" in
        --skill-dir)
            if [[ $((i + 1)) -ge ${#RAW[@]} ]]; then
                echo "Error: --skill-dir requires a path" >&2
                exit 1
            fi
            EXTRA_SKILL_DIRS+=("${RAW[$((i + 1))]}")
            i=$((i + 2))
            ;;
        --skill-dir=*)
            EXTRA_SKILL_DIRS+=("${arg#*=}")
            i=$((i + 1))
            ;;
        --append-instructions)
            if [[ $((i + 1)) -ge ${#RAW[@]} ]]; then
                echo "Error: --append-instructions requires a path" >&2
                exit 1
            fi
            EXTRA_INSTRUCTIONS+=("${RAW[$((i + 1))]}")
            i=$((i + 2))
            ;;
        --append-instructions=*)
            EXTRA_INSTRUCTIONS+=("${arg#*=}")
            i=$((i + 1))
            ;;
        --mount-ro)
            if [[ $((i + 1)) -ge ${#RAW[@]} ]]; then
                echo "Error: --mount-ro requires HOST:CONTAINER" >&2
                exit 1
            fi
            EXTRA_RO_MOUNTS+=("${RAW[$((i + 1))]}")
            i=$((i + 2))
            ;;
        --mount-ro=*)
            EXTRA_RO_MOUNTS+=("${arg#*=}")
            i=$((i + 1))
            ;;
        --env-file)
            if [[ $((i + 1)) -ge ${#RAW[@]} ]]; then
                echo "Error: --env-file requires a path" >&2
                exit 1
            fi
            EXTRA_ENV_FILES+=("${RAW[$((i + 1))]}")
            i=$((i + 2))
            ;;
        --env-file=*)
            EXTRA_ENV_FILES+=("${arg#*=}")
            i=$((i + 1))
            ;;
        --profile)
            if [[ $((i + 1)) -ge ${#RAW[@]} ]]; then
                echo "Error: --profile requires a name" >&2
                exit 1
            fi
            PROFILE="${RAW[$((i + 1))]}"
            i=$((i + 2))
            ;;
        --profile=*)
            PROFILE="${arg#*=}"
            i=$((i + 1))
            ;;
        --config)
            if [[ $((i + 1)) -ge ${#RAW[@]} ]]; then
                echo "Error: --config requires a path" >&2
                exit 1
            fi
            CONFIG_PATH="${RAW[$((i + 1))]}"
            i=$((i + 2))
            ;;
        --config=*)
            CONFIG_PATH="${arg#*=}"
            i=$((i + 1))
            ;;
        --shell)
            SHELL_MODE=1
            i=$((i + 1))
            ;;
        *)
            PASS+=("${arg}")
            i=$((i + 1))
            ;;
    esac
done
set -- "${PASS[@]}"

declare -a VALIDATED_RO_MOUNTS=()
for spec in "${EXTRA_RO_MOUNTS[@]}"; do
    [[ "$spec" == *:* ]] || { echo "Error: --mount-ro expects HOST:CONTAINER: $spec" >&2; exit 1; }
    host_path="${spec%:*}"
    container_path="${spec##*:}"
    [[ -n "$host_path" && "$container_path" == /* ]] \
        || { echo "Error: --mount-ro expects HOST:CONTAINER with an absolute container path: $spec" >&2; exit 1; }
    [[ -e "$host_path" && ! -L "$host_path" ]] \
        || { echo "Error: --mount-ro host path must exist and not be a symlink: $host_path" >&2; exit 1; }
    host_path="$(realpath -e -- "$host_path")"
    VALIDATED_RO_MOUNTS+=("$host_path:$container_path")
done
for f in "${EXTRA_ENV_FILES[@]}"; do
    [[ -f "$f" && ! -L "$f" ]] \
        || { echo "Error: --env-file must be a regular non-symlink file: $f" >&2; exit 1; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] \
            || { echo "Error: invalid line in env file $f (expected KEY=VALUE)" >&2; exit 1; }
    done < "$f"
done
declare -a VALIDATED_SKILL_DIRS=()
for d in "${EXTRA_SKILL_DIRS[@]}"; do
    name="$(basename -- "$d")"
    [[ "$d" == */ || "$d" == "." || "$d" == ".." || ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
        && { echo "Error: invalid --skill-dir: $d" >&2; exit 1; }
    [[ -d "$d" && ! -L "$d" && -f "$d/SKILL.md" && ! -L "$d/SKILL.md" ]] \
        || { echo "Error: --skill-dir must be a non-symlink directory containing SKILL.md: $d" >&2; exit 1; }
    VALIDATED_SKILL_DIRS+=("$(realpath -e -- "$d")")
done
declare -a VALIDATED_INSTRUCTIONS=()
for f in "${EXTRA_INSTRUCTIONS[@]}"; do
    [[ -f "$f" && ! -L "$f" ]] \
        || { echo "Error: --append-instructions must be a regular non-symlink file: $f" >&2; exit 1; }
    VALIDATED_INSTRUCTIONS+=("$(realpath -e -- "$f")")
done

declare -a PROJECTS=() PROJECTS_RW=() PROJECTS_RO=()
PROJECT_MODE="rw"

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

# `run`/`serve` etc. are positional subcommands, not project names: stop parsing
# projects at the first one (vibe has no subcommands, so vibe.sh doesn't need this)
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
        -*)
            break
            ;;
    esac
    case " $1 " in
        *" run "*|*" serve "*|*" mini "*|*" acp "*|*" api "*|*" models "*|*" auth "*|*" mcp "*|*" plugin "*|*" stats "*|*" session "*|*" service "*|*" reload "*|*" machine "*|*" pair "*|*" completions "*|*" upgrade "*|*" update "*|*" uninstall "*|*" wizard "*|*" help "*|*" debug "*) break ;;
    esac
    add_project "$1" "$PROJECT_MODE"
    shift
done
if [[ ${#PROJECTS[@]} -eq 0 ]]; then
    echo "Usage: $0 [-r|--read] [-w|--write] <project> [project...] --profile <name>|--config <path> [opencode options...]" >&2
    exit 1
fi

# Resolve the explicitly selected host config profile.
if [[ -n "$PROFILE" && -n "$CONFIG_PATH" ]]; then
    echo "Error: choose either --profile <name> or --config <path>, not both" >&2
    exit 1
elif [[ -n "$PROFILE" ]]; then
    if [[ ! "$PROFILE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        echo "Error: invalid profile name '$PROFILE'" >&2
        exit 1
    fi
    CONFIG_SRC="$HOME/.config/opencode/opencode.${PROFILE}.json"
    CONFIG_LABEL="profile '${PROFILE}'"
elif [[ -n "$CONFIG_PATH" ]]; then
    case "$CONFIG_PATH" in
        \~/*) CONFIG_PATH="$HOME/${CONFIG_PATH#\~/}" ;;
        \~) CONFIG_PATH="$HOME" ;;
    esac
    CONFIG_SRC="$CONFIG_PATH"
    CONFIG_LABEL="config '${CONFIG_SRC}'"
else
    echo "Error: choose an OpenCode config explicitly: --profile <name> or --config <path>" >&2
    for f in "$HOME/.config/opencode"/opencode.*.json; do
        [[ -f "$f" ]] || continue
        name="${f##*/}"
        name="${name#opencode.}"
        name="${name%.json}"
        echo "  available profile: ${name}" >&2
    done
    exit 1
fi
if [[ ! -f "$CONFIG_SRC" ]]; then
    echo "Error: OpenCode config not found: ${CONFIG_SRC}" >&2
    exit 1
fi

# OpenCode state persists, but config is generated fresh from the selected host
# profile on every launch, sanitized, and mounted read-only.
mkdir -p -m 700 data/opencode-data
CONFIG_TMP="$(mktemp -d "${TMPDIR:-/tmp}/agentsafe-opencode-config.XXXXXX")"
chmod 700 "$CONFIG_TMP"
STATE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/agentsafe-opencode-state.XXXXXX")"
chmod 700 "$STATE_TMP"
mkdir -p "$STATE_TMP/opencode"
chmod 700 "$STATE_TMP/opencode"
# Seed TUI/UI preferences (theme, sidebar, timestamps, etc.) from the host without
# exposing the rest of the host OpenCode state directory.
if [[ -f "$HOME/.local/state/opencode/kv.json" && ! -L "$HOME/.local/state/opencode/kv.json" ]]; then
    cp -- "$HOME/.local/state/opencode/kv.json" "$STATE_TMP/opencode/kv.json"
    chmod 600 "$STATE_TMP/opencode/kv.json"
fi
ENV_FILE=""
RESOLVER_ENV=""
cleanup_files() {
    if [[ -n "$ENV_FILE" ]]; then
        rm -f -- "$ENV_FILE"
    fi
    if [[ -n "$RESOLVER_ENV" ]]; then
        rm -f -- "$RESOLVER_ENV"
    fi
    if [[ -n "$CONFIG_TMP" ]]; then
        rm -rf -- "$CONFIG_TMP"
    fi
    if [[ -n "$STATE_TMP" ]]; then
        rm -rf -- "$STATE_TMP"
    fi
}
trap cleanup_files EXIT

# Resolve host-only keys through the access map; append after project .envrc
# values so granted keys win on collision. A missing access map means no host
# grants (legacy projects still work); a present but invalid map fails closed.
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

python3 - "$CONFIG_SRC" "$CONFIG_TMP" "$HOME/.config/opencode" <<'PYEOF'
import json, os, re, sys

src, dst, host_config_dir = sys.argv[1], sys.argv[2], sys.argv[3]
SECRET_KEYS = {"cookie"}
SECRET_SUFFIXES = (
    "apikey", "token", "secret", "password", "credential", "credentials",
    "authorization", "privatekey", "cookie",
)

def is_secret_key(key):
    norm = re.sub(r"[^a-z0-9]", "", key.lower())
    if norm in SECRET_KEYS:
        return True
    return any(norm.endswith(suffix) for suffix in SECRET_SUFFIXES)

def sanitize(node):
    if isinstance(node, dict):
        out = {}
        for key, value in node.items():
            if is_secret_key(key):
                continue
            out[key] = sanitize(value)
        return out
    if isinstance(node, list):
        return [sanitize(item) for item in node]
    return node

def write_json(out_name, data):
    text = json.dumps(data, indent=2).replace("~/projects", "/workspace/projects")
    out = os.path.join(dst, out_name)
    with open(out, "w", encoding="utf-8") as f:
        f.write(text + "\n")
    os.chmod(out, 0o600)

with open(src, encoding="utf-8") as f:
    cfg = json.load(f)
cfg = sanitize(cfg)
# Container overrides: the image pins OpenCode, and sharing is not part of the sandbox.
cfg["update"] = "disable"
cfg["share"] = "disabled"
cfg["autoupdate"] = False
write_json("opencode.json", cfg)

cli_src = os.path.join(host_config_dir, "cli.json")
if os.path.isfile(cli_src):
    try:
        with open(cli_src, encoding="utf-8") as f:
            cli = json.load(f)
    except Exception as exc:
        print(f"[opencode.sh] warning: skipping unsanitizable cli.json: {exc}", file=sys.stderr)
    else:
        write_json("cli.json", sanitize(cli))
PYEOF

HOST_AGENTS=""
if [[ -f "$HOME/.config/opencode/AGENTS.md" ]]; then
    HOST_AGENTS="$HOME/.config/opencode/AGENTS.md"
elif [[ -f "$HOME/.claude/AGENTS.md" ]]; then
    HOST_AGENTS="$HOME/.claude/AGENTS.md"
fi
{
    if [[ -n "$HOST_AGENTS" ]]; then
        cat "$HOST_AGENTS"
        printf '\n'
    fi
    cat opencode/AGENTS.container.md
    for f in "${VALIDATED_INSTRUCTIONS[@]}"; do
        printf '\n'
        cat "$f"
    done
} > "$CONFIG_TMP/AGENTS.md"
chmod 600 "$CONFIG_TMP/AGENTS.md"
echo "[opencode.sh] generated sanitized OpenCode config from ${CONFIG_LABEL} (read-only)" >&2

# --shell: a bash shell with exactly the mounts and hiding a session gets, to see what it can see
# --standalone: a private server for this container, so no background service lingers after exit
# --auto: container is the boundary, so approve OpenCode tool calls like Vibe-safe
CMD=(opencode --standalone --auto)
if [[ "$SHELL_MODE" == "1" ]]; then
    CMD=(bash)
fi

# Only the named projects are mounted. For writable git repos the whole .git
# directory stays read-only so host git cannot run agent-written metadata
# (config, hooks, commondir, index, alternates); edit and commit from the host.
MOUNTS=(-v "$CONFIG_TMP:/home/claude/.config/opencode:ro" -v "$STATE_TMP:/home/claude/.local/state:rw")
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

# Host custom components stay read-only in the generated config dir. Copy them
# with symlinks resolved so links into host-only repos work inside the container.
for d in commands agents skills; do
    if [[ -d "$HOME/.config/opencode/$d" ]]; then
        cp -RL -- "$HOME/.config/opencode/$d" "$CONFIG_TMP/$d"
        chmod -R u+rwX,go+rX,go-w "$CONFIG_TMP/$d"
    fi
done
for sd in "${VALIDATED_SKILL_DIRS[@]}"; do
    name="$(basename -- "$sd")"
    mkdir -p "$CONFIG_TMP/skills"
    [[ ! -e "$CONFIG_TMP/skills/$name" ]] \
        || { echo "Error: --skill-dir name conflicts with an existing skill: $name" >&2; exit 1; }
    cp -RL -- "$sd" "$CONFIG_TMP/skills/$name"
    chmod -R u+rwX,go+rX,go-w "$CONFIG_TMP/skills/$name"
done
for spec in "${VALIDATED_RO_MOUNTS[@]}"; do
    MOUNTS+=(-v "$spec:ro")
done

# Paths listed in opencode/hide.txt show up empty, only inside the named projects.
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
done < opencode/hide.txt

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
echo "[opencode.sh] rw: ${rw_display}; ro: ${ro_display}; other projects not mounted; $HIDDEN secret files hidden" >&2

# Repository-controlled OpenCode config and plugin directories must not load inside the
# throwaway session; mask them in mounted projects even if OpenCode's project-config
# disable flag is ignored.
while IFS= read -r -d '' f; do
    rel="${f#"$ROOT/"}"
    MOUNTS+=(-v "/dev/null:$WS/$rel:ro")
done < <(for p in "${PROJECTS[@]}"; do find "$ROOT/$p" -name .git -prune -o -type f \( -name opencode.json -o -name opencode.jsonc \) -print0 2>/dev/null; done)
while IFS= read -r -d '' d; do
    rel="${d#"$ROOT/"}"
    MOUNTS+=(-v "$PWD/data/empty:$WS/$rel:ro")
done < <(for p in "${PROJECTS[@]}"; do find "$ROOT/$p" -name .git -prune -o -type d \( -name .opencode -o -name .agents \) -print0 2>/dev/null; done)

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

# Resolver-granted keys load after project .envrc values, so they win on collision.
append_resolved_env opencode "${PROFILE:-}" "${PROJECTS[@]}"
# Workflow-provided env files are appended last (already validated as KEY=VALUE lines).
for f in "${EXTRA_ENV_FILES[@]}"; do
    if [[ -z "$ENV_FILE" ]]; then
        ENV_FILE="$(mktemp "${TMPDIR:-/tmp}/agentsafe-env.XXXXXX")"
        chmod 600 "$ENV_FILE"
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        printf '%s\n' "$line" >> "$ENV_FILE"
    done < "$f"
done
if [[ -n "$ENV_FILE" ]]; then
    MOUNTS+=(-v "$ENV_FILE:/run/agentsafe-env:ro")
fi

docker compose --profile opencode run --rm "${MOUNTS[@]}" -w "$WS/${PROJECTS[0]}" \
    opencode "${CMD[@]}" "$@"
