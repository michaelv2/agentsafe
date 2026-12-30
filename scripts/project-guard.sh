#!/usr/bin/env bash
# Host-control repositories that must never be mounted writable into an agent
# container. A writable mount here lets an agent edit launchers or Compose files
# that run on the host outside the sandbox.

PROTECTED_PROJECTS=(agentsafe)

# Return 0 when name (or the canonical path it resolves to) is protected.
project_is_protected() {
    local root="$1" name="$2"
    local canonical base protected

    canonical="$(realpath -m -- "$root/$name" 2>/dev/null || printf '%s' "$root/$name")"
    base="$(basename -- "$canonical")"
    for protected in "${PROTECTED_PROJECTS[@]}"; do
        if [[ "$name" == "$protected" || "$base" == "$protected" ]]; then
            return 0
        fi
        if [[ "$canonical" == "$root/$protected" || "$canonical" == "$root/$protected/"* ]]; then
            return 0
        fi
    done
    return 1
}
