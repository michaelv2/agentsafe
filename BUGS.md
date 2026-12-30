# AgentSafe bug hunt

Security review of the sandbox for potentially unsafe LLM agents, from 2026-12-29.
No secrets, host credential files, or transcripts were read during the review.

## Priority list

Taxonomy used below: **CRITICAL** means an agent can gain root in the container,
execute code on the host, or alter host-side controls; **HIGH** means live
secrets are exposed, the sandbox boundary is weakened, or data/code persists in
a way that affects later sessions or the LAN; **LOW** means hardening,
operational reliability, documentation, or an item with no direct privilege or
boundary impact.

**CRITICAL**

1. **Critical — DONE** — A writable `agentsafe` repository exposes host launchers and
   Compose configuration to agents (`scripts/vibe.sh`, `scripts/opencode.sh`).
2. **Critical — DONE** — Root entrypoint executes binaries from the agent-writable venv
   (`Dockerfile:121-128`, `entrypoint.sh`).
3. **Critical — DONE** — Root entrypoint follows symlinks created by the agent
   (`entrypoint.sh:15-37`, `46-80`).
4. **Critical — DONE** — Project `.envrc` values become dangerous environment variables
   for root and the agent (`scripts/vibe.sh:164-175`,
   `scripts/opencode.sh:145-156`).
6. **Critical — DONE** — Missing git protections in the main compose file and git
   metadata gaps (`docker-compose.yml:46-54`,
   `scripts/git-integrity-check.sh`). The host run of `git status` can execute
   agent-written metadata, so this moved up from High.
17. **Critical — DONE** — Control characters in a project name or secret-mask
    path are written into `docker-compose.yml` by `scripts/mount-project.sh`,
    letting a project filename inject service-level Compose keys (ports,
    restart policy, environment, volumes). Both now fail closed before compose
    is modified; covered by `tests/test-17-mount-project-safety.sh`.

**HIGH**

5. **High — DONE (residual risks documented)** — Main-container credentials are readable by the agent
   (`config/settings.json`, `config/.aiexclude`, `docker-compose.yml:58-62`,
   `105-110`).
7. **High — DONE (best effort patterns; symlinks fail closed)** — Secret hiding misses common secret locations
   (`scripts/vibe.sh:147-161`, `scripts/opencode.sh:126-142`).
8. **High — DONE** — Network rules have gaps and trust `OLLAMA_HOSTS`
   (`entrypoint.sh:115-172`).
9. **High — DONE** — Main container has writable host-side shared state
   (`docker-compose.yml:84-102`, `131-149`). The real risk was shared Hugging
   Face cache, Cortex memory, and venvs; HF and venvs are separated,
   `claude-cortex` was removed, the main service now enables
   `no-new-privileges` and drops sshd-only capabilities as sshd is disabled,
   and `cap_drop: ALL` already drops the bounding set.
10. **High — DONE** — Published ports listen on every host interface, so anything an
    agent serves is reachable from the LAN (`docker-compose.yml:24-27`).
    Decision: removed the web port range and later removed SSH port `2222`
    too; the main service publishes no ports, disables sshd, does not
    auto-restart, and mounts only explicit projects. Covered by
    `tests/test-10-web-ports.sh` and `tests/test-14-main-isolation.sh`.
11. **High — DONE** — Persistent OpenCode configuration is writable and insufficiently
    sanitized (`scripts/opencode.sh:61-88`). OpenCode now uses an explicit host
    profile/config, generates fresh read-only sanitized config on each launch,
    and masks repository-controlled config/plugins. Vibe's config is overwritten
    from the host at every launch, so the Vibe persistence claim was dropped.

**LOW**

12. **Low** — Vibe's fail-closed check is narrow
    (`scripts/vibe.sh:75-100`). Proposed drop as a security finding: tool
    denylists are not a boundary against Bash.
13. **Low** — Supply-chain and build hardening (`Dockerfile`). Real build-time
    risk, but hygiene rather than a live runtime agent path.
14. **Low — CLOSED** — `entrypoint.sh` registers an MCP server from an agent-writable
    path (`entrypoint.sh:192-196`). Proposed drop as a security finding; the
    `claude-cortex` project and MCP registration were removed on 2026-12-30.
15. **Low** — Normal start can leave an old image running
    (`scripts/start.sh:33-39`). Operational risk; security fixes may be inactive.
16. **Low** — Documentation drift (`SPEC.md`). Proposed drop from the security
    list and tracking as documentation work.

The latest pass merged runtime evidence into existing items and added items 1
and 15. The earlier Medium/lower items are now folded into the three-level
taxonomy above. See "Checked and holding" at the end for what held up.

## Critical

### 1. A writable `agentsafe` repository exposes host launchers and Compose config

**Status: DONE (2026-12-29).** `scripts/vibe.sh`, `scripts/opencode.sh`, and
`scripts/mount-project.sh` now source `scripts/project-guard.sh` and reject
`agentsafe` and symlink aliases that resolve to it. Covered by
`tests/test-01-protected-projects.sh`.

`scripts/vibe.sh:45-53` accepts `agentsafe` as a project, and
`scripts/vibe.sh:117-126` and `scripts/opencode.sh:98-107` mount each named
project read-write. The running Vibe session had `/workspace/projects/agentsafe`
read-write; write checks succeeded for `scripts/vibe.sh`, `scripts/opencode.sh`,
`docker-compose.yml`, `entrypoint.sh`, and `scripts/git-integrity-check.sh`.

An agent can modify a host-side launcher or Compose file. The next host launch
executes the modified script or consumes the modified Compose configuration;
the cron integrity script is another execution path. A modified Compose file
can add host filesystem or Docker socket mounts, turning this into host
compromise rather than just container escape.

**Fix:** Keep host launchers, Compose files, and container definitions outside
all agent-writable mounts. Reject `agentsafe` as a project for these launchers
or run agents against a separate copy/worktree. Add a regression test that
host-side control files are not writable.

### 2. Root entrypoint executes binaries from a directory the agent owns

**Status: DONE (2026-12-29).** The Dockerfile no longer puts
`/home/claude/.venv/bin` on the image `PATH`; the venv is added for the
`claude` user via `/etc/profile.d/agentsafe-venv.sh`, `.bashrc`, and the
entrypoint's dropped-privilege exec. `entrypoint.sh` sets a root-only
`SAFE_PATH` and invokes root commands by absolute path. Covered by
`tests/test-02-root-path.sh`.

`Dockerfile:121-128` sets:

```dockerfile
ENV PATH="/home/claude/.venv/bin:/usr/local/cuda/bin:${PATH}"
```

`/home/claude/.venv` is owned by `claude`, and `entrypoint.sh` runs as root
using bare command names: `chown`, `chmod`, `cp`, `grep`, `jq`, `gosu`,
`iptables`, `ip6tables`, `ssh-keygen`, `node`, `git`, `claude`.

An agent in the main container can drop `/home/claude/.venv/bin/gosu` or
`iptables`, exit Claude, and the `restart: unless-stopped` policy restarts the
container. The root entrypoint then executes the agent's binary with all of the
container's capabilities, including `DAC_OVERRIDE`, `NET_ADMIN`, and
`NET_RAW`.

**Fix:** strip the venv from the root entrypoint's PATH, use absolute paths for
every root command, and only prepend `~/.venv/bin` for the dropped-privilege
process.

### 3. Root entrypoint follows symlinks created by the agent

**Status: DONE (2026-12-29).** `entrypoint.sh` now replaces symlinks for managed
directories instead of following them, uses `chown -h`, and seeds credential and
JSON files with root-side temp files plus atomic `mv`, so a planted symlink is
replaced rather than written through. Covered by `tests/test-03-symlinks.sh`.

`entrypoint.sh:15-37` and `46-80` run `chown`, `chmod`, `cp`, and shell
redirection on paths under `/home/claude`, which the agent owns.

Concrete chains:

- Replace `/home/claude/.local` or `.config` or `.vibe` with a symlink to `/`.
  On restart, `[ -d ... ]` and `chown claude:claude "$_dir"` follow the link and
  chown `/` to `claude`, after which `/entrypoint.sh` and `/usr/local/bin/*`
  are agent-writable.
- Replace `~/.claude/.claude.json`, `.credentials.json`, or `.git-credentials`
  with a symlink to a root-owned file. The entrypoint's `cp`/redirection writes
  through the symlink and the following `chown`/`chmod` change ownership or mode
  of the target.

**Fix:** reject symlinks for every managed path (`[[ -L ... ]]`), use
`chown -h`, `cp --remove-destination` or `install`, and avoid modifying
anything under an agent-writable tree after the first run.

### 4. Project `.envrc` values become dangerous environment variables for root and the agent

**Status: DONE (2026-12-29).** Launchers parse `KEY=value` lines into a private
mode-600 temp file mounted read-only at `/run/agentsafe-env`; the root
entrypoint never reads it. `scripts/agentsafe-run`, installed in the image and
executed only after `gosu claude`, loads the values as the agent user.
`entrypoint.sh` also unsets dangerous interpreter/loader variables. Covered by
`tests/test-04-project-env.sh`.

`scripts/vibe.sh:164-175` and `scripts/opencode.sh:145-156` pass any
`KEY=value` line from a project's `.envrc` through `--env-from-file`.

The scripts treat this as safe because non-`KEY=value` lines are ignored, but
there is no variable allowlist. A repo containing:

```sh
export BASH_ENV=/workspace/projects/project/payload.sh
```

or `LD_PRELOAD=...` / `ENV=...` causes the root `#!/bin/bash` entrypoint to
source or load attacker code at container start. The same environment also
reaches `entrypoint.sh`'s `OLLAMA_HOSTS` handling, where an entry such as
`0.0.0.0/0:22` creates an ACCEPT rule before the private-range DROP rules and
opens TCP/22 to the whole LAN.

This is a threat from untrusted repository contents, not just the agent: the
`.envrc` file is hidden from the container, but its contents are executed by
root before the container starts the agent. The values also remain in the
agent's own environment after the file is hidden, so a malicious agent can read
and exfiltrate them independently of the root-entrypoint issue.

Separately, Docker's `--env-from-file` does not expand variables, so a line
such as `export PATH=$HOME/bin:$PATH` reaches the container as a literal
string. That is a correctness bug rather than a security one.

**Fix:** allowlist only application variables, reject names like `BASH_ENV`,
`ENV`, `LD_*`, `PATH`, `NODE_OPTIONS`, `PYTHON*`, `OLLAMA_HOSTS`, and run
`entrypoint.sh` with a sanitized environment (`env -i` or explicitly unset
dangerous variables).

### 17. Control characters in project or mask paths inject Compose keys

**Status: DONE (2026-12-30).** `scripts/mount-project.sh` rejects control
characters in the project name and in every secret-file relative path, exiting
before it edits `docker-compose.yml`. Covered by
`tests/test-17-mount-project-safety.sh`.

An agent with read-write access to a mounted project can create a file whose
name contains a newline (for example under a secret-matching name such as
`secrets.*`) or make the project directory itself contain control characters.
`write_project_block` interpolated those paths directly into Compose YAML
lines. On the next host run of `mount-project.sh` followed by Compose up, the
newline closed the volume entry and injected service-level keys such as
`ports:`, `restart:`, `environment:`, or additional `volumes:`.

**Fix:** validate both the project name and each mask path with
`[[:cntrl:]]` before building the block, and fail closed with a non-zero exit
without modifying Compose. Every generated mount and mask entry is also emitted
as a YAML double-quoted scalar with quotes and backslashes escaped, so names
containing ` #` or other plain-scalar comment markers cannot truncate the path
or comment out the mask. The throwaway Vibe/OpenCode launchers pass the path
as a single Docker CLI argument, where the daemon rejects it, so they do not
have the same YAML-injection path.

## High

### 5. Main-container credentials are readable by the agent

**Status: DONE (2026-12-29; updated 2026-12-30), with residual risks.** Secret
seeds moved out of `~/projects/agentsafe/config` to `~/.config/agentsafe`;
Compose, `start.sh`, and `setup-host.sh` use the new directory and warn when
seeds are not root-owned mode 600. The main container now mounts no projects by
default; the old `memoize/.env`, `yt-queue/.env`, and `fintools/.envrc` masks
were removed with those mounts. `mount-project.sh` now reuses
`secret-hiding.sh`: it generates `/dev/null` masks for every secret-named file
in a mounted project, rejects secret-named symlinks and symlinks escaping into
container credentials for both `rw` and `ro`, and warns that masks are
regenerated only when the script is rerun. `settings.json` and `.aiexclude`
include explicit seed/credential names as convenience only. Covered by
`tests/test-05-credentials.sh` and `tests/test-17-mount-project-safety.sh`. The live credential copies and `env_file`
values remain readable by the main-container agent process; scope and rotate
those credentials on the host (see the secrets checklist kept outside the
repo note).

The main container mounts `.credentials-seed.json` and
`.git-credentials-seed` read-only, then copies them to agent-owned files.
Because the container UID matches the host UID, mounted files owned by the host
user are owned by `claude` inside the container. The agent can read:

- `~/.claude/.credentials-seed.json` and `.credentials.json` (OAuth refresh
  token)
- `~/.git-credentials-seed` and `.git-credentials` (GitHub PAT)
- all values from `config/.env`, because `env_file` injects them into the
  `claude` process environment; the file is also readable at
  `/workspace/projects/agentsafe/config/.env`

`config/settings.json` allows `Bash(*)` and only denies broad `Read(...)`
patterns. Those patterns do not cover `.credentials.json` or the `-seed`
filenames, and Bash can read them anyway. `config/.aiexclude` also misses the
seed names and is not enforced against Bash.

The main container also applies none of the `/dev/null` masking that
`scripts/vibe.sh` and `scripts/opencode.sh` build at every launch. Its writable
projects are mounted whole, and several of them (`oracle`, `memoize`,
`yt-queue`, `LLM-caddy`) have a `.env` at their root. Codex and any shell
command in the container can read those files; `.aiexclude` only binds Claude
Code's own file tools.

**Fix:** treat the main container as having full access to these secrets unless
they are scoped or removed. Use a host UID/root-owned seed readable only by the
root entrypoint, script the Claude/Codex token refresh outside the agent
process, and avoid putting long-lived API keys in `env_file` for the agent
process. At minimum, add explicit denylist entries for `.credentials*`,
`.git-credentials*`, and seed files, but do not rely on Claude's tool denylist
as a boundary against Bash.

### 6. Missing git protections in the main compose file

**Status: DONE (2026-12-29).** Throwaway launchers and `mount-project.sh` now
mount the whole `.git` directory read-only and reject `.git` files, symlinks,
and `commondir`. The main compose file mounts whole `.git` read-only for
`oracle`, `memoize`, `fintools`, `yt-queue`, and `LLM-caddy`. The host integrity
script disables fsmonitor/hooks/repo config and JSON-encodes the Slack payload.
Covered by `tests/test-06-git-protection.sh`. Agents can edit files but cannot
stage, commit, or change branches inside the sandbox; commit from the host.

`docker-compose.yml:46-54` mounts `fintools`, `edgaR`, and `SS-caddy` writable
without the read-only `.git/hooks` and `.git/config` overrides used for the
other projects.

If any of those are git repositories, the agent can write `.git/config` with
`core.fsmonitor` or hooks. The host runs `scripts/git-integrity-check.sh` on a
cron, which executes `git status` in every repo, so a planted `core.fsmonitor`
command executes on the host under the user's account. This also applies to any
future project added without the helper script.

Even the protected repos have gaps:

- `.git` itself is writable; `.git/commondir` or a `.git` file in a
  worktree/submodule can redirect git to attacker-controlled config/hooks.
- Checked in a throwaway session: `.git/info`, `.git/refs`, `.git/objects`,
  `.git/index` and `.git/HEAD` are writable even where hooks and config are
  protected. An agent can stage content in `.git/index` that the user then
  commits on the host, write a branch under `.git/refs/heads` with matching
  objects for the user to check out or merge, or repoint `.git/HEAD`.
- `.git/objects/info/alternates` is writable, so git on the host can be
  directed to an object store the agent chooses.
- `.git/info/exclude` is writable, so changed files can be hidden from
  `git status`. That also hides them from `scripts/git-integrity-check.sh`,
  which is the detection layer for agent changes.
- Hook protections are only added if `.git/hooks` or `.git/config` already
  exist at launch.
- The integrity script builds Slack JSON with unescaped `printf`, and with the
  webhook configured can be broken or injected by crafted filenames.

Both the rewritten-`.git`-file and `.git/commondir` variants were reproduced in
temporary directories: a host `git status` executed a marker `core.fsmonitor`
command.

**Fix:** do not run `git status` on host from a mounted repo until the whole
git metadata path is protected, or run the integrity check in a container. For
throwaway sessions, reject `.git` files and `.git/commondir`, and mount the
real git directory read-only or use a copied/separate git dir for commits. Add
the missing `.git` mounts for the three main-container projects.

### 7. Secret hiding misses several common secret locations

**Status: DONE (2026-12-29).** Shared `scripts/secret-hiding.sh` broadens the
filename/path patterns (cloud credentials, package auth files, key stores,
`secrets.*`, `token`, `.git/config`), stops pruning `.git`/`.venv`/`node_modules`,
and rejects secret-named symlinks plus symlinks escaping a writable project.
Covered by `tests/test-07-secret-hiding.sh`. Filename matching remains best
effort; the stronger protection is not mounting projects/secrets you do not
need.

`scripts/vibe.sh:147-161` and `scripts/opencode.sh:126-142` hide only a short
filename list and prune `node_modules`, `.git`, `__pycache__`, `.venv*`,
`venv`, and `*-venv` from the scan.

Consequences:

- `.git/config` is visible read-only to throwaway agents for every project;
  remote URLs often contain embedded PATs or tokens. The same is true for
  `.git` in other projects even though it is write-protected.
- Secret files inside `.venv`, `node_modules`, `.git`, etc. are not hidden
  because those directories are pruned.
- Common secrets are not matched: `.aws/credentials`,
  `.docker/config.json`, `.kube/config`, `.netrc` directory variants,
  `.npmrc`, `.pypirc`, `.pgpass`, `*.p12`, `*.pfx`, `*.jks`, `*.kdbx`,
  `*.gpg`, `id_dsa*`, `secrets.*`, and files named `credentials`, `token`, or
  `*.secret`.
- `.env.example` is intentionally left visible, which can still contain real
  values in some repos.
- The scan uses `-type f`, so symlinks and hard links are not covered by the
  hiding pass.

**Fix:** broaden the filename patterns, do not prune `.git` from the hiding
decision (only from expensive traversal if needed), and consider hiding all of
`.git` metadata in throwaway sessions by default since the agent only needs to
commit and the real config/hooks risk is high.

### 8. Network rules have gaps and trust the OLLAMA_HOSTS format

**Status: DONE (2026-12-29).** `entrypoint.sh` strictly validates
`OLLAMA_HOSTS` as exact IPv4 addresses with optional ports 1-65535, fails
closed on malformed values, fixes the exported first-host URL, adds
CGNAT/multicast/broadcast/unspecified IPv4 drops and IPv6 multicast/NAT64
drops, and exits if `iptables`/`ip6tables` is missing. Covered by
`tests/test-08-network-rules.sh`. Outbound public HTTPS remains allowed, so
this limits LAN reachability, not internet exfiltration.

`entrypoint.sh:115-172`:

- The allow rule accepts an arbitrary CIDR in `_IP` and an arbitrary port, and
  is inserted before the private-range DROP rules. A malformed or
  attacker-supplied `OLLAMA_HOSTS` (via `.envrc` or config) can open a chosen
  port to all destinations, including LAN and `169.254.169.254` metadata.
- No DROP for `100.64.0.0/10` (Tailscale/CGNAT), `224.0.0.0/4` multicast,
  `255.255.255.255` limited broadcast, `0.0.0.0/8`, or IPv6 multicast
  `ff00::/8` and NAT64 `64:ff9b::/96`. On a host with Tailscale or LAN
  multicast services these are real reachable LAN-ish ranges.
- The Ollama host is the one LAN address an agent can reach, and Ollama has no
  authentication. An agent can send arbitrary prompts to the models there, and
  the main container allows a second host (`192.168.1.180`) as well.
- The rules are only in the filter table and are trivially disabled once an
  agent gets root through the root-escalation findings.
- If `iptables` or `ip6tables` is unavailable, the entrypoint logs a warning and
  continues without that network policy.

**Fix:** validate `OLLAMA_HOSTS` entries as exact IPv4 addresses plus numeric
port `1-65535` (no CIDR, no ranges), add the missing DROP ranges, and remember
that iptables is not a boundary against root in the container. Root escalation
findings must be fixed first.

### 9. Main container has no `no-new-privileges` and writable host-side shared state

**Status: DONE (2026-12-29; updated 2026-12-30).** Hugging Face cache lives
under the container-private `data/huggingface-cache` directory, not
`~/.cache/huggingface`. Shared `data/venvs` is gone; the main compose file and
both launchers mount only named projects' venv directories.
`claude-cortex` was retired on 2026-12-30 and all Cortex mounts, environment,
hooks, and MCP registration were removed (`tests/test-12-cortex-removal.sh`).
The main service now enables `no-new-privileges` and drops sshd-only
capabilities (`SYS_CHROOT`, `AUDIT_WRITE`). The SSH server, `sshd_config`,
`authorized_keys` handling, and `AGENTSAFE_NO_SSHD` flag were removed entirely.
Covered by `tests/test-09-shared-state.sh` and `tests/test-14-main-isolation.sh`.
Cached HF models will be downloaded again into the container cache.

The main service previously omitted `security_opt: no-new-privileges` (present
on the throwaway services) to preserve the optional sshd path. Setuid-root
binaries combined with the missing capability bounding-set protections were a
defense-in-depth gap; that is now closed for the default main service. Enabling
sshd later requires an explicit change to this security posture.

More importantly, the main container has read-write mounts to host state:

- `~/.cache/huggingface` can be poisoned by the agent; a model loaded later on
  the host may execute malicious pickle/model code.
- `~/.claude-cortex` is shared memory the host agents read; prompt injection
  or poisoned memory can persist outside the container.
- `./data/claude-projects`, `./data/venvs`, and `./workspace` are written by
  the agent and can affect later sessions. Shared `data/venvs` also lets one
  session modify another project's container virtualenv.
- Runtime checks confirmed that the Hugging Face token is readable by the agent.

**Fix:** make shared caches read-only or container-private; separate Cortex
store from host; do not share model caches with the host; enable
`no-new-privileges` if sshd can be made to work with it, or drop the main
container's remaining need for setuid.

### 10. Published ports listen on every host interface

**Status: DONE (2026-12-29; expanded 2026-12-30).** Removed the `8025-8050` web
port range and SSH port `2222` from both compose files, Dockerfile `EXPOSE`,
`start.sh` reporting, and SPEC. SSH server/configuration artifacts were removed
from the image, entrypoint, compose files, and docs. The main container uses
`restart: "no"` and mounts no projects by default. Covered by
`tests/test-10-web-ports.sh` and `tests/test-14-main-isolation.sh`.

`docker-compose.yml:24-27` publishes `2222` and `8025-8050` without a host IP,
so Docker binds them on `0.0.0.0` on the WSL host. Checked from inside a
session container: an agent can bind `0.0.0.0:8030`. Anything an agent starts
in that range, such as a dev server or a web app it was persuaded to run, is
then reachable from the LAN with no authentication. On Linux, Docker's
published ports also bypass host firewall rules such as ufw, because the
traffic is forwarded rather than treated as input. Exposing SSH on the LAN is
intentional (`scripts/start.sh` prints the LAN address); the web range is a
general inbound channel that the egress rules do not govern.

**Fix:** bind the web range to localhost
(`"127.0.0.1:8025-8050:8025-8050"`) unless it is needed from the LAN, and
state explicitly in the README whether SSH is meant to be LAN-wide.

## Medium / lower

### 11. Persistent agent configuration is writable and insufficiently sanitized

**Status: DONE (2026-12-29; expanded 2026-12-30).** `scripts/opencode.sh`
generates a fresh sanitized config directory from an explicitly selected host
profile (`--profile <name>` → `~/.config/opencode/opencode.<name>.json`, or
`--config <path>`), mounts it read-only at `/home/claude/.config/opencode`, and
removes it on exit. Secret fields and auth headers are stripped recursively
from the selected config and `cli.json`; updates and sharing are disabled;
other files such as `service.json` are not copied. The generated `AGENTS.md`
combines host instructions with `opencode/AGENTS.container.md`; host
`commands/`, `agents/`, and `skills/` mount read-only; repository-controlled
`opencode.json(c)`, `.opencode`, and `.agents` paths are masked; OpenCode runs
with `--standalone --auto`. OpenCode state in `data/opencode-data` still
persists. Covered by `tests/test-11-opencode-config.sh` and
`tests/test-13-opencode-parity.sh`. Edit the host profile; changes made inside
a session no longer persist.

`scripts/opencode.sh:61-88` seeds `opencode.json` once and copies `cli.json`
verbatim with no secret stripping. `data/opencode-config` is mounted read-write
for every session and persists. An agent in one session can add plugins or
commands that execute in future sessions, and `cli.json` may contain
credentials that were never stripped. `opencode.json` stripping only removes
keys named exactly `apiKey`; headers, tokens, and other secret fields survive.
Vibe similarly copies the entire host `config.toml` at every launch and
overrides only selected `VIBE_*` variables, so any other credentials or
executable settings in that file are inherited.

**Fix:** generate a minimal allowlisted config for each agent, strip known secret
fields from all copied files, treat config as untrusted between sessions, and
mount it read-only or re-seed/sanitize it before every launch.

### 12. Vibe's fail-closed check is narrow

`scripts/vibe.sh:75-100` checks only `read_file`, `write_file`, and `edit`
denylists for env patterns. It does not check bash/shell or grep/glob-like
tools, which are not governed by those denylists. The check gives confidence
that secrets outside `~/projects` are protected, but bash can read
`~/.vibe/.env` (Vibe's own API key) and any tool that ignores the denylist.

**Fix:** check every tool that can read files, and make it explicit that Vibe's
own API key is readable by the agent inside the container.

### 13. Supply-chain and build hardening

- `Dockerfile:33-36` pipes an unpinned remote `setup_22.x` script into root
  bash during build.
- Base images are not digest-pinned.
- `npm install -g` runs package install scripts as root in the builder stage;
  the OpenCode checksum file comes from the same release URL as the binary.
- The Vibe pip install is version-constrained but not hash-pinned.

These are build-time risks rather than runtime agent escapes, but they matter
if the sandbox is meant to run untrusted agents with network access.

### 14. `entrypoint.sh` registers an MCP server from an agent-writable path

**Status: CLOSED (2026-12-30).** `claude-cortex` is no longer used; the MCP
registration and all Cortex project mounts/env/hooks were removed.
`tests/test-12-cortex-removal.sh` checks the removal.

`entrypoint.sh:192-196` checks `/workspace/claude-cortex-core/dist/index.js`.
`/workspace` is not a host mount except for `scratch` and `projects`, and it is
writable by the agent. An agent can create that file so the next restart
registers an agent-controlled MCP server. This only executes as the agent user,
but it is persistent configuration injection. The path also appears to disagree
with the compose mount at `/opt/cortex`.

**Fix:** only register MCP servers from the read-only `/opt/cortex` path and
verify the file is not under an agent-writable directory.

### 15. Normal start can leave an old image running

`scripts/start.sh:33-39` builds only when `agentsafe:latest` is absent. During
the review, the running main container's image ID differed from
`agentsafe:latest`, so security fixes in the Dockerfile or entrypoint may not be
active after a normal start.

**Fix:** build and recreate deliberately, use immutable image tags or digests,
and verify the running image ID after deployment.

### 16. Documentation drift

- `SPEC.md` says the base image is `node:22-slim`; the Dockerfile builds on
  `nvidia/cuda:12.8.1-cudnn-runtime-ubuntu24.04`.
- `SPEC.md` recommends a PAT expiry of 90 days in the risk table and one year
  in the GitHub section.
- `SPEC.md` lists `config/.aiexclude` as a protection for the GitHub token,
  which finding 5 shows is not a boundary against Bash or Codex.

**Fix:** update `SPEC.md` to match the Dockerfile and the compose file, and
describe `.aiexclude` as a convenience rather than a control.

## Checked and holding

A second pass tested the sandbox from inside a `vibe` session container
instead of from the code alone. These held up:

- Egress rules: the Docker gateway (`172.18.0.1`), the main `agentsafe`
  container (`172.18.0.2`) and every port on the Ollama host except 11434 were
  unreachable.
- `.git/hooks` and `.git/config` are read-only in throwaway sessions: writes
  fail and the mount points cannot be renamed.
- The `config.toml` denylist check in `scripts/vibe.sh` fails closed, and the
  denylists were present.
- The `.envrc` loader's regex accepts only `KEY=value` lines, so a malformed
  file cannot add variables beyond the ones it declares. Finding 4 is about
  which names it is allowed to declare.
- IPv6 is loopback-only in the container, so the `ip6tables` rules currently
  have nothing to enforce.
