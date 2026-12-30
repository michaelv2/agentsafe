#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Build with the host UID/GID so bind-mounted data/ folders stay writable
export CLAUDE_UID="$(id -u)"
export CLAUDE_GID="$(id -g)"

# Rebuild the image only; do not start the main container.
docker compose down && docker compose build
