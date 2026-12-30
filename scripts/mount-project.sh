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
# Other projects remain unmounted. The stopped main container is not started automatically.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/project-guard.sh"
source "$SCRIPT_DIR/git-guard.sh"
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
if [[ "$PROJECT" == */* || "$PROJECT" == .* || ! -d "$PROJECTS_DIR/$PROJECT" ]]; then
    echo "Error: project '$PROJECT' not found in $PROJECTS_DIR/"
    exit 1
fi
if [[ -L "$PROJECTS_DIR/$PROJECT" ]]; then
    echo "Error: project '$PROJECT' is a symlink; refusing mount" >&2
    exit 1
fi
if [[ "$ACTION" == "rw" ]]; then
    if project_is_protected "$PROJECTS_DIR" "$PROJECT"; then
        echo "Error: project '$PROJECT' is host-control code and cannot be mounted writable" >&2
        exit 1
    fi
    git_layout_is_safe "$PROJECTS_DIR/$PROJECT" || exit 1
fi

# Mount lines managed for this project.
RW_MOUNT_LINE="      - ~/projects/${PROJECT}:/workspace/projects/${PROJECT}"
RO_MOUNT_LINE="      - ~/projects/${PROJECT}:/workspace/projects/${PROJECT}:ro"
GIT_MOUNT_LINE="      - ~/projects/${PROJECT}/.git:/workspace/projects/${PROJECT}/.git:ro"
VENV_MOUNT_LINE="      - ./data/venvs/${PROJECT}:/home/claude/venvs/${PROJECT}"
OLD_GIT_LINES=()
for _path in .git/hooks .git/config; do
    OLD_GIT_LINES+=("      - ~/projects/${PROJECT}/${_path}:/workspace/projects/${PROJECT}/${_path}:ro")
done

is_rw() {
    grep -qxF "$RW_MOUNT_LINE" "$COMPOSE_FILE" 2>/dev/null
}

is_ro() {
    grep -qxF "$RO_MOUNT_LINE" "$COMPOSE_FILE" 2>/dev/null
}

has_git_protection() {
    grep -qxF "$GIT_MOUNT_LINE" "$COMPOSE_FILE" 2>/dev/null
}

remove_line() {
    local line="$1" escaped
    escaped="$(printf '%s\n' "$line" | sed 's/[[\.*^$()+?{|]/\\&/g')"
    sed -i "\|${escaped}|d" "$COMPOSE_FILE"
}

insert_lines() {
    local insert_file="$1"
    local marker="# Use scripts/mount-project.sh to add/remove projects here"
    local last_override
    if grep -qF "$marker" "$COMPOSE_FILE"; then
        sed -i "\|$marker|r $insert_file" "$COMPOSE_FILE"
    else
        last_override="$(grep -n '^\s*- ~/projects/[^:]*:/workspace/projects/' "$COMPOSE_FILE" | tail -1 | cut -d: -f1)"
        if [[ -n "$last_override" ]]; then
            sed -i "${last_override}r $insert_file" "$COMPOSE_FILE"
        else
            echo "Error: could not find insertion point in $COMPOSE_FILE"
            exit 1
        fi
    fi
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
    rw)
        if is_rw && has_git_protection; then
            echo "$PROJECT is already mounted rw"
            exit 0
        fi
        if is_rw && [[ ! -d "$PROJECTS_DIR/$PROJECT/.git" ]]; then
            echo "$PROJECT is already mounted rw"
            exit 0
        fi

        for _line in "$RO_MOUNT_LINE" "$RW_MOUNT_LINE" "$GIT_MOUNT_LINE" "$VENV_MOUNT_LINE" "${OLD_GIT_LINES[@]}"; do
            remove_line "$_line"
        done

        INSERT_FILE="$(mktemp)"
        trap 'rm -f "$INSERT_FILE"' EXIT
        printf '%s\n' "$RW_MOUNT_LINE" > "$INSERT_FILE"
        if [[ -d "$PROJECTS_DIR/$PROJECT/.git" ]]; then
            printf '%s\n' "$GIT_MOUNT_LINE" >> "$INSERT_FILE"
        fi
        mkdir -p "${REPO_DIR}/data/venvs/${PROJECT}"
        printf '%s\n' "$VENV_MOUNT_LINE" >> "$INSERT_FILE"
        insert_lines "$INSERT_FILE"

        echo "Mounted $PROJECT rw"
        ;;
    ro)
        if is_ro; then
            echo "$PROJECT is already mounted ro"
            exit 0
        fi

        for _line in "$RW_MOUNT_LINE" "$RO_MOUNT_LINE" "$GIT_MOUNT_LINE" "$VENV_MOUNT_LINE" "${OLD_GIT_LINES[@]}"; do
            remove_line "$_line"
        done

        INSERT_FILE="$(mktemp)"
        trap 'rm -f "$INSERT_FILE"' EXIT
        printf '%s\n' "$RO_MOUNT_LINE" > "$INSERT_FILE"
        insert_lines "$INSERT_FILE"

        echo "Mounted $PROJECT ro"
        ;;
    *)
        usage
        ;;
esac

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
