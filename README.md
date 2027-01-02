# AgentSafe

A hardened Docker sandbox for running coding agents locally with GPU support and network isolation. Claude CLI and Codex CLI can run in the main `agentsafe` container, but it has no published ports or SSH, enables `no-new-privileges`, drops sshd-only capabilities, is stopped by default, and mounts no projects unless you add them explicitly with `scripts/mount-project.sh`. Mistral Vibe and OpenCode run in throwaway containers, one per session, and only mount the projects named at launch.

If you mount a project into the main container, `mount-project.sh` rejects symlinks that could expose container credentials and mounts secret-named files as `/dev/null`. The masks reflect files present when the script runs: rerun it and recreate the container if secret files change. Paths in `vibe/hide.txt` are not applied to the main container.

See [SPEC.md](SPEC.md) for architecture, security details, and setup instructions.

## Throwaway sessions: Vibe and OpenCode

`scripts/vibe.sh` and `scripts/opencode.sh` start Vibe or OpenCode in a fresh container that is removed when you exit, so nothing needs restarting. Both take one or more project names from `~/projects`, followed by options for the tool. Only the named projects are mounted. Positional projects default to writable; `-r`/`--read` makes following projects read-only and `-w`/`--write` switches back to writable. OpenCode also requires an explicit config profile (`--profile <name>` or `--config <path>`) so local-model and hosted-model permission sets are never mixed by accident. `scripts/opencode.sh` also accepts generic workflow attachment options: repeatable `--mount-ro HOST:CONTAINER` (host path must exist and not be a symlink; mounted read-only), repeatable `--env-file FILE` (regular non-symlink file of `KEY=VALUE` lines appended to the private env map loaded after privilege drop), repeatable `--skill-dir DIR` (non-symlink directory containing `SKILL.md`, copied into the generated config `skills/`), and repeatable `--append-instructions FILE` (regular non-symlink file appended to the generated `AGENTS.md`).

Run these on the host, from the repository's `scripts/` folder:

```bash
alias vibe-safe='~/projects/agentsafe/scripts/vibe.sh'
alias opencode-safe='~/projects/agentsafe/scripts/opencode.sh'

opencode-safe myproject --profile local      # reads ~/.config/opencode/opencode.local.json
opencode-safe myproject --profile hosted     # reads ~/.config/opencode/opencode.hosted.json
opencode-safe myproject --config ~/opencode.other.json
opencode-safe myproject other-project --profile local   # both writable; starts in the first
opencode-safe -r docs-project -w myproject --profile local  # docs-project read-only, myproject writable
vibe-safe -r shared-lib myproject            # shared-lib read-only, myproject writable
opencode-safe myproject --profile local -c   # continue the most recent session in that folder
opencode-safe myproject --profile local --shell   # bash with the same mounts
opencode-safe myproject --profile local run "fix the test"
```

Local-model permission sets should stay separate from hosted-model ones. Note that a throwaway session still has the AgentSafe network policy (no LAN except Ollama), so an SSH-to-router permission is not reachable inside this container even with a local profile.

### Package scan jobs (runtime contract)

`scripts/package-scan.sh` runs one ephemeral `package-scan` job container for `agentsafe-workflows`. It mounts only a clean scan root read-only at `/scan` and a generated read-only OpenCode overlay at `/home/claude/.config/opencode`, captures stdout/stderr to host files, and enforces Ollama-only egress (`AGENTSAFE_EGRESS=ollama`: iptables default DROP, allow loopback and the configured `OLLAMA_HOSTS`). Other egress modes: `AGENTSAFE_EGRESS=offline` (loopback only) and the default internet-allow/LAN-block policy. Build/provision details are in `agentsafe-workflows/docs/runtime-contract.md`.

### What a session can see

- Only the named projects are mounted at `/workspace/projects/<name>`. Unnamed projects are absent and cannot be read. Writable projects have their whole `.git` directory read-only so host git never runs agent-written metadata. Edit files and review diffs; commit and push from the host. To access another project, exit and relaunch with it named (use `-r` if it should be read-only).
- Secrets stay hidden inside mounted projects. `.env` and `.envrc` files, keys and credentials files appear empty, and the folders listed in `vibe/hide.txt` or `opencode/hide.txt` appear as empty folders. Both lists are rebuilt at every launch. Secret-named symlinks and symlinks pointing into container secrets are rejected.
- Each named project's `.envrc` is loaded into the session's environment, so the same file serves direnv on the host and the agent here. Only its `export KEY=value` lines are loaded, after privileges drop inside the container. Host-resolved keys are appended after `.envrc` values and win on collision.
- Host-only keys live in `~/.config/agentsafe/secrets.env` (mode 600), and `~/.config/agentsafe/project-keys.yaml` grants only selected secret names per tool/profile/project, mapping each to the environment variable the tool expects (blank template: `config/project-keys.example.yaml`). `scripts/agentsafe-secret` runs on the host, reads both files, and writes only the granted values into the private temp env map mounted read-only at `/run/agentsafe-env` and loaded after privileges drop. The source files are never mounted. Both `scripts/opencode.sh` and `scripts/vibe.sh` use this resolver; malformed or unsafe store/map files fail the launch. Note that the running sandbox process can read its own environment, so use dedicated, spend-capped keys and rotate them if a session is compromised. The old `opencode.env` file is no longer read; move its values to `secrets.env` and grant them in `project-keys.yaml`.
- **Vibe's config is a copy of your host file.** At every launch, `vibe.sh` copies `~/.vibe/config.toml` into the container, so edit the host file. A change made inside the container, such as a `/model` pick, lasts until the next launch. The settings that differ in the container (auto-approve, tool permissions enforced, updates and telemetry off) are `VIBE_*` variables in `docker-compose.yml`; the tool denylists stay in the copied config.
- There is no GPU, no forwarded ports, no SSH and no host credentials. The only local network address it can reach is Ollama on `llm-server`.
- The session cannot commit or push because `.git` is read-only. Review diffs and commit from the host.

### Differences between the two

| | `vibe-safe` | `opencode-safe` |
|---|---|---|
| Compose service | `vibe` | `opencode` |
| State kept between runs | `data/vibe` | `data/opencode-data` |
| First-run setup | Grant `MISTRAL_API_KEY` in `project-keys.yaml`/`secrets.env`, or run `vibe-safe <project> --setup` for a legacy Vibe-only key in `data/vibe/.env` | Create `~/.config/opencode/opencode.<profile>.json`; select it with `--profile <name>`. Add hosted API keys to `secrets.env` and grant them under the profile in `project-keys.yaml` |
| Continue the last session | `-c` | `-c` |

### Things to know before the first OpenCode run

- **Rebuild the image first.** The OpenCode binary is baked into the image (version `OPENCODE_VERSION` in the Dockerfile), so an image built before the binary was added won't have it. `scripts/start.sh` only builds when the image is missing, so it will not pick up the change. Either run `bash scripts/rebuild.sh`, which rebuilds the image without starting the main container, or build directly:

  ```bash
  docker build --build-arg CLAUDE_UID="$(id -u)" --build-arg CLAUDE_GID="$(id -g)" -t agentsafe:latest .
  ```

- **Config is regenerated and sanitized on every launch.** `opencode.sh` reads the selected profile (`~/.config/opencode/opencode.<name>.json` or `--config <path>`) plus `cli.json`, strips secret fields and auth headers recursively, forces `update: disable` and `share: disabled`, rewrites `~/projects` paths to `/workspace/projects`, and mounts the generated directory read-only. It also generates `AGENTS.md` from the host global instructions plus `opencode/AGENTS.container.md`, copies host `commands/`, `agents/`, and `skills/` into the generated config directory with symlinks resolved (so links into host-only repos such as `claude-config` work; the directory is mounted read-only), seeds the ephemeral session state from the host's `~/.local/state/opencode/kv.json` UI preferences (so theme/sidebar/timestamp settings match the host without exposing the rest of host state), and hides repository-controlled `opencode.json`, `opencode.jsonc`, `.opencode`, and `.agents` paths. Edit the host profile; changes made inside the container do not persist. Secret fields are stripped from the config and the host's OpenCode auth store (`~/.local/share/opencode/auth.json`) is not mounted, so a hosted profile gets its API key through the resolver from `secrets.env` according to `project-keys.yaml` (e.g. `FIREWORKS_API_KEY_AGENTSAFE` mapped to `FIREWORKS_API_KEY`), or from an `export <PROVIDER>_API_KEY=...` line in a named project's `.envrc`; resolver-granted values win on collision. Without such a key, only Ollama on `llm-server` is available. The old `data/opencode-config` directory is no longer mounted.
- **Tool calls are auto-approved in the sandbox.** OpenCode runs with `--standalone --auto`; the container boundary is the security control, matching Vibe-safe.
- **Sessions outlive the container.** They are saved in `data/opencode-data`, so `-c` finds the last one after a restart.
