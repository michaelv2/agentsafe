#!/usr/bin/env bash
# Item 2: root startup must not search the agent-writable venv; only the dropped user gets it.
source "$(dirname "$0")/lib.sh"

dockerfile="$(cat "$REPO_ROOT/Dockerfile")"
entrypoint="$(cat "$REPO_ROOT/entrypoint.sh")"

if grep -Eq '^ENV[[:space:]]+PATH=.*/home/\$\{?CLAUDE_USER\}?/\.venv/bin|^ENV[[:space:]]+PATH=.*/home/claude/\.venv/bin' <<<"$dockerfile"; then
    fail "Dockerfile still puts the agent-owned venv on root's PATH"
fi

if grep -Eq '(^|[[:space:]])SAFE_PATH=.*(/usr/bin|/usr/local/bin)' <<<"$entrypoint" \
    && grep -Eq '^[[:space:]]*export[[:space:]]+PATH=.*SAFE_PATH' <<<"$entrypoint"; then
    : # expected safe PATH below
else
    fail "entrypoint does not reset PATH to root-owned directories"
fi

if grep -Eq '^([[:space:]]*export[[:space:]]+)?PATH=.*(\.venv|/home/)' <<<"$entrypoint"; then
    fail "entrypoint puts an agent-owned directory on the root PATH"
fi
if grep -Eq '^[[:space:]]*SAFE_PATH=.*(\.venv|/home/)' <<<"$entrypoint"; then
    fail "entrypoint's SAFE_PATH contains an agent-owned directory"
fi

if ! tr '\n' ' ' <<<"$entrypoint" | grep -Eq 'exec[[:space:]]+/usr/sbin/gosu[[:space:]]+.*(env[[:space:]]+PATH=|agentsafe-run)'; then
    fail "entrypoint does not restore the venv PATH only when dropping to claude"
fi

if grep -Eq '/usr/bin/gosu([[:space:]]|$)' <<<"$entrypoint"; then
    fail "entrypoint uses /usr/bin/gosu, but the image installs gosu at /usr/sbin/gosu"
fi

# Root commands should not rely on PATH lookup from an agent-owned directory.
# Allow comments, message-only lines and the shebang; inspect command lines.
if grep -Ev '^[[:space:]]*#|^[[:space:]]*$|^[[:space:]]*(echo|printf)[[:space:]]' <<<"$entrypoint" \
    | grep -Eq '(^|[[:space:]])(chown|chmod|cp|gosu|iptables|ip6tables|ssh-keygen|jq)[[:space:]]'; then
    fail "entrypoint still invokes a root command by bare name"
fi

# The claude user still needs the venv in interactive shells.
if ! grep -Eq '/etc/profile\.d|\.bashrc' <<<"$dockerfile"; then
    fail "claude user loses the venv PATH in interactive shells"
fi
