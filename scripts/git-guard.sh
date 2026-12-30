#!/usr/bin/env bash
# Validation helpers for writable git repositories. Host git must never read
# attacker-written metadata outside a read-only, plain .git directory.

# Return 0 when the project's .git metadata is safe to mount read-only.
git_layout_is_safe() {
    local dir="$1"
    local git="$dir/.git"

    if [[ -L "$git" ]]; then
        echo "Error: $dir/.git is a symlink; refusing writable mount" >&2
        return 1
    fi
    if [[ -e "$git" && ! -d "$git" ]]; then
        echo "Error: $dir/.git is a file (worktree/submodule); refusing writable mount" >&2
        return 1
    fi
    if [[ -d "$git" ]]; then
        if [[ -e "$git/commondir" ]]; then
            echo "Error: $dir/.git/commondir redirects metadata; refusing writable mount" >&2
            return 1
        fi
        if [[ -n "$(find "$git" -type l -print -quit 2>/dev/null)" ]]; then
            echo "Error: $dir/.git contains a symlink; refusing writable mount" >&2
            return 1
        fi
    fi
    return 0
}
