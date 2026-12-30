#!/usr/bin/env bash
# mount-project.sh — Add or change an explicit project mount in docker-compose.yml
#
# Usage:
#   ./scripts/mount-project.sh <project-name> [rw|ro]
#
# Examples:
#   ./scripts/mount-project.sh fintools rw    # Mount writable (with .git read-only)
#   ./scripts/mount-project.sh fintools ro    # Mount read-only
#   ./scripts/mount-project.sh fintools       # Show current status
#
# Secret-named files inside the project are mounted as /dev/null and unsafe
# symlinks are rejected, using the same helpers as the throwaway launchers.
# Other projects remain unmounted. The stopped main container is not started
# automatically.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/project-guard.sh"
source "$SCRIPT_DIR/git-guard.sh"
source "$SCRIPT_DIR/secret-hiding.sh"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
COMPOSE_FILE="${REPO_DIR}/docker-compose.yml"
PROJECTS_DIR="$HOME/projects"

usage() {
    echo "Usage: $0 <project-name> [rw|ro]"
    echo ""
    echo "  rw   — mount writable, with .git read-only for git repos"
    echo "  ro   — mount read-only"
    echo "  omit — show current mount status for the project"
    exit 1
}

[[ $# -lt 1 ]] && usage

PROJECT="$1"
ACTION="${2:-status}"

# Validate project exists on host
if [[ "$PROJECT" =~ [[:cntrl:]] ]]; then
    printf 'Error: control character in project name\n' >&2
    exit 1
fi
if [[ "$PROJECT" == */* || "$PROJECT" == .* || ! -d "$PROJECTS_DIR/$PROJECT" ]]; then
    echo "Error: project '$PROJECT' not found in $PROJECTS_DIR/"
    exit 1
fi
if [[ -L "$PROJECTS_DIR/$PROJECT" ]]; then
    echo "Error: project '$PROJECT' is a symlink; refusing mount" >&2
    exit 1
fi

# Emit a YAML double-quoted scalar so spaces/hashes in project or secret-file
# names cannot be mistaken for comments. Control characters are rejected before
# this is called; quotes and backslashes are escaped.
yaml_quote() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    printf '"%s"' "$value"
}

volume_line() {
    printf '      - %s' "$(yaml_quote "$1")"
}

# Mount lines managed for this project. Generated lines are quoted; the
# unquoted forms are accepted when reading older Compose files.
rw_mount_line() {
    volume_line "~/projects/${1}:/workspace/projects/${1}"
}

ro_mount_line() {
    volume_line "~/projects/${1}:/workspace/projects/${1}:ro"
}

git_mount_line() {
    volume_line "~/projects/${1}/.git:/workspace/projects/${1}/.git:ro"
}

venv_mount_line() {
    volume_line "./data/venvs/${1}:/home/claude/venvs/${1}"
}

is_rw() {
    grep -qxF "$(rw_mount_line "$PROJECT")" "$COMPOSE_FILE" 2>/dev/null \
        || grep -qxF "      - ~/projects/${PROJECT}:/workspace/projects/${PROJECT}" "$COMPOSE_FILE" 2>/dev/null
}

is_ro() {
    grep -qxF "$(ro_mount_line "$PROJECT")" "$COMPOSE_FILE" 2>/dev/null \
        || grep -qxF "      - ~/projects/${PROJECT}:/workspace/projects/${PROJECT}:ro" "$COMPOSE_FILE" 2>/dev/null
}

has_git_protection() {
    grep -qxF "$(git_mount_line "$PROJECT")" "$COMPOSE_FILE" 2>/dev/null \
        || grep -qxF "      - ~/projects/${PROJECT}/.git:/workspace/projects/${PROJECT}/.git:ro" "$COMPOSE_FILE" 2>/dev/null
}

remove_project_block() {
    local project="$1" tmp
    tmp="$(mktemp "${COMPOSE_FILE}.XXXXXX")"
    awk -v begin="      # agentsafe:project ${project} begin" \
        -v end="      # agentsafe:project ${project} end" '
        $0 == begin { skip = 1; next }
        $0 == end { skip = 0; next }
        !skip { print }
    ' "$COMPOSE_FILE" > "$tmp"
    chmod --reference="$COMPOSE_FILE" "$tmp" 2>/dev/null || true
    mv "$tmp" "$COMPOSE_FILE"
}

remove_legacy_project_lines() {
    local project="$1" tmp
    tmp="$(mktemp "${COMPOSE_FILE}.XXXXXX")"
    awk -v rw="      - ~/projects/${project}:/workspace/projects/${project}" \
        -v ro="      - ~/projects/${project}:/workspace/projects/${project}:ro" \
        -v git="      - ~/projects/${project}/.git:/workspace/projects/${project}/.git:ro" \
        -v venv="      - ./data/venvs/${project}:/home/claude/venvs/${project}" \
        -v oldhooks="      - ~/projects/${project}/.git/hooks:/workspace/projects/${project}/.git/hooks:ro" \
        -v oldconfig="      - ~/projects/${project}/.git/config:/workspace/projects/${project}/.git/config:ro" \
        -v maskprefix="      - /dev/null:/workspace/projects/${project}/" '
        $0 == rw || $0 == ro || $0 == git || $0 == venv || $0 == oldhooks || $0 == oldconfig { next }
        index($0, maskprefix) == 1 { next }
        { print }
    ' "$COMPOSE_FILE" > "$tmp"
    chmod --reference="$COMPOSE_FILE" "$tmp" 2>/dev/null || true
    mv "$tmp" "$COMPOSE_FILE"
}

insert_block() {
    local block="$1" marker line_num tmp

    for marker in \
        "# Use scripts/mount-project.sh to add/remove/change projects here" \
        "# Use scripts/mount-project.sh to add/remove projects here"; do
        if grep -qF "$marker" "$COMPOSE_FILE"; then
            sed -i "\|$marker|r $block" "$COMPOSE_FILE"
            return 0
        fi
    done

    # Existing compose files without the marker: add it after the scratch mount.
    line_num="$(grep -nF '      - ./workspace:/workspace/scratch' "$COMPOSE_FILE" | head -1 | cut -d: -f1 || true)"
    if [[ -n "$line_num" ]]; then
        tmp="$(mktemp "${COMPOSE_FILE}.XXXXXX")"
        {
            printf '      %s\n' "# Use scripts/mount-project.sh to add/remove/change projects here"
            cat "$block"
        } > "$tmp"
        sed -i "${line_num}r $tmp" "$COMPOSE_FILE"
        rm -f "$tmp"
        return 0
    fi

    line_num="$(grep -n '^\s*- ~/projects/[^:]*:/workspace/projects/' "$COMPOSE_FILE" | tail -1 | cut -d: -f1 || true)"
    if [[ -n "$line_num" ]]; then
        sed -i "${line_num}r $block" "$COMPOSE_FILE"
        return 0
    fi

    echo "Error: could not find insertion point in $COMPOSE_FILE" >&2
    return 1
}

write_project_block() {
    local project="$1" mode="$2" block="$3" f rel
    local -a masks=()

    while IFS= read -r -d '' f; do
        rel="${f#"$PROJECTS_DIR/$project/"}"
        if [[ "$rel" =~ [[:cntrl:]] ]]; then
            printf 'Error: control character in path: %q\n' "$rel" >&2
            exit 1
        fi
        masks+=("$(volume_line "/dev/null:/workspace/projects/${project}/${rel}:ro")")
    done < <(find_secret_paths "$PROJECTS_DIR/$project")

    {
        printf '      # agentsafe:project %s begin\n' "$project"
        if [[ "$mode" == "rw" ]]; then
            rw_mount_line "$project"; printf '\n'
            if [[ -d "$PROJECTS_DIR/$project/.git" ]]; then
                git_mount_line "$project"; printf '\n'
            fi
            mkdir -p "${REPO_DIR}/data/venvs/${project}"
            venv_mount_line "$project"; printf '\n'
        else
            ro_mount_line "$project"; printf '\n'
        fi
        if [[ ${#masks[@]} -gt 0 ]]; then
            printf '%s\n' "${masks[@]}"
        fi
        printf '      # agentsafe:project %s end\n' "$project"
    } > "$block"
}

case "$ACTION" in
    status)
        if is_rw && has_git_protection; then
            echo "$PROJECT: rw (.git read-only)"
        elif is_rw; then
            echo "$PROJECT: rw"
        elif is_ro; then
            echo "$PROJECT: ro"
        else
            echo "$PROJECT: not mounted"
        fi
        exit 0
        ;;
    rw|ro)
        if [[ "$ACTION" == "rw" ]]; then
            if project_is_protected "$PROJECTS_DIR" "$PROJECT"; then
                echo "Error: project '$PROJECT' is host-control code and cannot be mounted writable" >&2
                exit 1
            fi
            git_layout_is_safe "$PROJECTS_DIR/$PROJECT" || exit 1
        fi
        validate_secret_symlinks "$PROJECTS_DIR" "$PROJECT" || exit 1

        BLOCK_FILE="$(mktemp)"
        TMP_INSERT=""
        trap 'rm -f "$BLOCK_FILE" "$TMP_INSERT"' EXIT
        write_project_block "$PROJECT" "$ACTION" "$BLOCK_FILE"
        remove_project_block "$PROJECT"
        remove_legacy_project_lines "$PROJECT"
        insert_block "$BLOCK_FILE"
        ;;
    *)
        usage
        ;;
esac

if [[ "$ACTION" == "rw" ]]; then
    echo "Mounted $PROJECT rw"
else
    echo "Mounted $PROJECT ro"
fi

echo "Warning: secret-file masks reflect files present under ~/projects/${PROJECT} now; rerun this script and recreate the container if secret files change. Paths in vibe/hide.txt are not applied to the main container." >&2

# Only recreate a running main container. If it is stopped or absent, keep it stopped.
CONTAINER="agentsafe"
if [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)" != "true" ]]; then
    echo "Main container is not running; compose updated without starting it."
    exit 0
fi

# Collect active shells from docker exec.
sessions="$(docker exec "$CONTAINER" ps -eo user,tty,comm --no-headers 2>/dev/null \
    | grep -E 'bash|sh|zsh' \
    | grep -v '^\s*root\s' \
    || true)"

if [[ -n "$sessions" ]]; then
    count="$(echo "$sessions" | wc -l | tr -d ' ')"
    echo ""
    echo "Warning: $count active shell session(s) detected in $CONTAINER:"
    echo "$sessions" | sed 's/^/  /'
    echo ""
    read -rp "Recreating will kill all sessions. Continue? [y/N] " confirm
    if [[ "$confirm" != [yY] ]]; then
        echo "Aborted. Mount config was updated but container was NOT restarted."
        echo "Run 'docker compose up -d' manually when ready."
        exit 0
    fi
fi

echo "Recreating container..."
cd "$(dirname "$COMPOSE_FILE")"
docker compose up -d
echo "Done. Container recreated with updated mounts."
