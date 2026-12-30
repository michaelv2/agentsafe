#!/usr/bin/env bash
# Main container: no published SSH, no broad ~/projects mount, no auto-restart.
source "$(dirname "$0")/lib.sh"

for name in docker-compose.yml docker-compose.example.yml; do
    f="$REPO_ROOT/$name"
    text="$(cat "$f")"

    if grep -q '~/projects:/workspace/projects' "$f"; then
        fail "$name still mounts all of ~/projects"
    fi
    if grep -q '2222' "$f"; then
        fail "$name still references or publishes SSH port 2222"
    fi
    if grep -q 'AGENTSAFE_NO_SSHD' "$f"; then
        fail "$name still has the stale AGENTSAFE_NO_SSHD flag"
    fi

    main_block="$(awk '
        /^  agentsafe:/ { in_main = 1 }
        in_main && /^  [A-Za-z0-9_-]+:/ && !/^  agentsafe:/ { exit }
        in_main { print }
    ' "$f")"
    if [[ -z "$main_block" ]]; then
        fail "$name does not define the main agentsafe service"
    fi
    if grep -Eq '^[[:space:]]*ports:' <<<"$main_block"; then
        fail "$name main service still publishes ports"
    fi
    if grep -Eq '^[[:space:]]*restart:[[:space:]]*"?unless-stopped"?' <<<"$main_block"; then
        fail "$name main service still restarts automatically"
    fi
    if ! grep -Eq '^[[:space:]]*restart:[[:space:]]*"?no"?' <<<"$main_block"; then
        fail "$name main service does not disable restart policy"
    fi
    if grep -Eq '^[[:space:]]*-[[:space:]]*(SYS_CHROOT|AUDIT_WRITE)([[:space:]]|$)' <<<"$main_block"; then
        fail "$name main service still grants sshd-only capabilities"
    fi
    if ! grep -Eq '^[[:space:]]*security_opt:' <<<"$main_block" \
        || ! grep -Eq '^[[:space:]]*-[[:space:]]*no-new-privileges:true' <<<"$main_block"; then
        fail "$name main service does not enable no-new-privileges"
    fi

    active_main="$(grep -Ev '^[[:space:]]*#' <<<"$main_block")"
    if grep -Eq '^[[:space:]]*-[[:space:]]+~/projects/[^:]+:/workspace/projects/' <<<"$active_main"; then
        fail "$name main service still mounts a project by default"
    fi
    if grep -Eq '^[[:space:]]*-[[:space:]]+/dev/null:/workspace/projects/' <<<"$active_main"; then
        fail "$name main service still has project secret masks without project mounts"
    fi
    if grep -Eq '^[[:space:]]*-[[:space:]]+\./data/venvs/' <<<"$active_main"; then
        fail "$name main service still mounts per-project virtualenvs without project mounts"
    fi
done

dockerfile="$(cat "$REPO_ROOT/Dockerfile")"
if grep -Eq '^[[:space:]]*EXPOSE[[:space:]]+22([[:space:]]|$)' <<<"$dockerfile"; then
    fail "Dockerfile still exposes SSH port 22"
fi
for needle in 'openssh-server' 'sshd' 'pam_loginuid'; do
    if grep -qF "$needle" <<<"$dockerfile"; then
        fail "Dockerfile still contains SSH artifact: $needle"
    fi
done

entrypoint="$(cat "$REPO_ROOT/entrypoint.sh")"
for needle in 'sshd' 'ssh-keygen' 'authorized_keys' 'AGENTSAFE_NO_SSHD'; do
    if grep -qF "$needle" <<<"$entrypoint"; then
        fail "entrypoint.sh still contains SSH artifact: $needle"
    fi
done

[[ ! -e "$REPO_ROOT/config/sshd_config" ]] || fail "config/sshd_config still exists"
if grep -qF 'config/authorized_keys' "$REPO_ROOT/.gitignore"; then
    fail ".gitignore still lists authorized_keys"
fi
aiexclude="$(cat "$REPO_ROOT/config/.aiexclude")"
for needle in 'authorized_keys' 'sshd_config'; do
    if grep -qxF "$needle" <<<"$aiexclude"; then
        fail ".aiexclude still lists $needle"
    fi
done

start="$(cat "$REPO_ROOT/scripts/start.sh")"
for needle in '2222' 'ssh -p' 'pgrep sshd' 'SSH from'; do
    if grep -qF "$needle" <<<"$start"; then
        fail "start.sh still references removed main SSH behavior: $needle"
    fi
done

rebuild="$(cat "$REPO_ROOT/scripts/rebuild.sh")"
if grep -Eq 'docker compose.*up[[:space:]]+-d' <<<"$rebuild"; then
    fail "rebuild.sh still starts the main container"
fi

if command -v docker >/dev/null 2>&1; then
    for name in docker-compose.yml docker-compose.example.yml; do
        out="$(cd "$REPO_ROOT" && CLAUDE_UID="$(id -u)" CLAUDE_GID="$(id -g)" \
            docker compose -f "$name" config 2>/dev/null || true)"
        if [[ -n "$out" ]]; then
            assert_not_contains "$out" "published:" "$name still renders a published port"
        fi
    done
fi
