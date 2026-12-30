#!/usr/bin/env bash
# git-integrity-check.sh — Host-side integrity monitor for ~/projects
#
# Scans all git repos under ~/projects for unexpected uncommitted changes
# and posts to Slack if any are found. Designed for cron:
#
#   */15 * * * * ~/projects/agentsafe/scripts/git-integrity-check.sh
#
# Slack: SLACK_WEBHOOK_URL from the environment, else read from ~/.bashrc_env
# (cron doesn't read ~/.bashrc, and interactive shells no longer export secrets)
# Optional: INTEGRITY_PROJECTS_DIR to override default ~/projects

set -euo pipefail

PROJECTS_DIR="${INTEGRITY_PROJECTS_DIR:-$HOME/projects}"
SLACK_WEBHOOK="${SLACK_WEBHOOK_URL:-}"
if [[ -z "$SLACK_WEBHOOK" && -f "$HOME/.bashrc_env" ]]; then
    SLACK_WEBHOOK=$(set +eu; . "$HOME/.bashrc_env" >/dev/null 2>&1; printf '%s' "${SLACK_WEBHOOK_URL:-}")
fi

# Collect repos with unexpected changes
dirty_repos=""

for dir in "$PROJECTS_DIR"/*/; do
    [[ -d "$dir/.git" ]] || continue

    project="$(basename "$dir")"

    # Never let repo metadata run code on the host: disable fsmonitor/hooks and
    # ignore user/system config plus excludes/attributes files from the repo.
    status="$(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_OPTIONAL_LOCKS=0 \
        git --no-optional-locks -C "$dir" \
        -c core.fsmonitor=false \
        -c core.hooksPath=/dev/null \
        -c core.excludesFile=/dev/null \
        -c core.attributesFile=/dev/null \
        status --short 2>/dev/null)" || continue

    if [[ -n "$status" ]]; then
        # Count changes
        count="$(printf '%s\n' "$status" | wc -l | tr -d ' ')"
        dirty_repos+="• *${project}* — ${count} change(s)"$'\n'
        dirty_repos+="$(printf '%s\n' "$status" | head -5 | sed 's/^/    /')"$'\n'
        if [[ "$count" -gt 5 ]]; then
            dirty_repos+="    ... and $((count - 5)) more"$'\n'
        fi
    fi
done

# Nothing to report
if [[ -z "$dirty_repos" ]]; then
    exit 0
fi

message=":warning: *AgentSafe Integrity Check*
Uncommitted changes detected in ~/projects:

${dirty_repos}"

# Post to Slack if webhook is configured
if [[ -n "$SLACK_WEBHOOK" ]]; then
    payload="$(python3 -c 'import json,sys; print(json.dumps({"text": sys.argv[1]}))' "$message")"
    curl -sS -X POST -H 'Content-type: application/json' \
        --data "$payload" \
        "$SLACK_WEBHOOK" >/dev/null 2>&1
else
    # No webhook — print to stdout (useful for manual runs / cron mail)
    printf '%s' "$message"
fi
