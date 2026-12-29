# AgentSafe

A hardened Docker sandbox for running coding agents locally with GPU support, network isolation, and SSH access. Claude CLI and Codex CLI run in the main `agentsafe` container; Mistral Vibe and OpenCode run in throwaway containers, one per session.

See [SPEC.md](SPEC.md) for architecture, security details, and setup instructions.

## Throwaway sessions: Vibe and OpenCode

`scripts/vibe.sh` and `scripts/opencode.sh` start Vibe or OpenCode in a fresh container that is removed when you exit, so the main `agentsafe` container is left alone and nothing needs restarting. Both scripts take the same arguments: one or more project names from `~/projects`, followed by options for the tool.

Run these on the host, from the repository's `scripts/` folder:

```bash
alias vibe-safe='~/projects/agentsafe/scripts/vibe.sh'
alias opencode-safe='~/projects/agentsafe/scripts/opencode.sh'

opencode-safe myproject                      # session starts in ~/projects/myproject
opencode-safe myproject other-project        # both are writable; the session starts in the first
opencode-safe myproject -c                   # continue the most recent session started in that folder
opencode-safe myproject --shell              # bash with the same mounts, to check what is visible
opencode-safe myproject run "fix the test"   # subcommands and options are passed through
```

### What a session can see

- Every project in `~/projects` is readable at `/workspace/projects`. The projects you name are writable, with `.git/hooks` and `.git/config` read-only so nothing planted there runs when you use git on the host. To write to another project, exit and relaunch with it named.
- Secrets stay hidden. `.env` and `.envrc` files, keys and credentials files appear empty, and the folders listed in `vibe/hide.txt` or `opencode/hide.txt` appear as empty folders. Both lists are rebuilt at every launch.
- Each named project's `.envrc` is loaded into the session's environment, so the same file serves direnv on the host and the agent here. Only its `export KEY=value` lines are loaded.
- **Vibe's config is a copy of your host file.** At every launch, `vibe.sh` copies `~/.vibe/config.toml` into the container, so edit the host file. A change made inside the container, such as a `/model` pick, lasts until the next launch. The settings that differ in the container (auto-approve, tool permissions enforced, updates and telemetry off) are `VIBE_*` variables in `docker-compose.yml`; the tool denylists stay in the copied config.
- There is no GPU, no forwarded ports, no SSH and no host credentials. The only local network address it can reach is Ollama on `llm-server`.
- The session can commit but not push. Review and push from the host.

### Differences between the two

| | `vibe-safe` | `opencode-safe` |
|---|---|---|
| Compose service | `vibe` | `opencode` |
| State kept between runs | `data/vibe` | `data/opencode-config` and `data/opencode-data` |
| First-run setup | `vibe-safe <project> --setup` stores a Vibe-only Mistral key | None: the config is seeded from `~/.config/opencode/opencode.json` |
| Continue the last session | `-c` | `-c` |

### Things to know before the first OpenCode run

- **Rebuild the image first.** The OpenCode binary is baked into the image (version `OPENCODE_VERSION` in the Dockerfile), so an image built before the binary was added won't have it. `scripts/start.sh` only builds when the image is missing, so it will not pick up the change. Either run `bash scripts/rebuild.sh`, which also stops and restarts the main container, or build without touching it:

  ```bash
  docker build --build-arg CLAUDE_UID="$(id -u)" --build-arg CLAUDE_GID="$(id -g)" -t agentsafe:latest .
  ```

- **API keys are stripped when the config is seeded.** On the first run, the script copies `~/.config/opencode/opencode.json` to `data/opencode-config/opencode.json`, removes every `apiKey` field and rewrites `~/projects` paths to `/workspace/projects`. Cloud providers therefore won't work inside the container; Ollama on `llm-server` is the intended provider. The file is not re-seeded, so edit `data/opencode-config/opencode.json` to change it.
- **Sessions outlive the container.** They are saved in `data/opencode-data`, so `-c` finds the last one after a restart.
