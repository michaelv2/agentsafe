#!/usr/bin/env bash
# Symlinked host custom components (agents/skills) are dereferenced into the
# throwaway launchers, so links into host-only repos work inside the container.
source "$(dirname "$0")/lib.sh"

repo="$TEST_TMP/repo"
make_script_repo "$repo"
home="$TEST_TMP/home"
mkdir -p "$home/projects/demo"
write_fake_vibe_config "$home"
write_fake_opencode_config "$home"

shared="$TEST_TMP/host-only-config"
mkdir -p "$shared/agents" "$shared/skills/linked" \
         "$shared/vibe-agents" "$shared/vibe-skills/linked"
printf 'opencode linked agent\n' > "$shared/agents/linked.md"
printf 'opencode linked skill\n' > "$shared/skills/linked/SKILL.md"
printf 'vibe linked agent\n' > "$shared/vibe-agents/linked.toml"
printf 'vibe linked skill\n' > "$shared/vibe-skills/linked/SKILL.md"

mkdir -p "$home/.config/opencode/agents" "$home/.config/opencode/skills"
ln -s "$shared/agents/linked.md" "$home/.config/opencode/agents/linked.md"
ln -s "$shared/skills/linked" "$home/.config/opencode/skills/linked"
mkdir -p "$home/.vibe/agents" "$home/.vibe/skills"
ln -s "$shared/vibe-agents/linked.toml" "$home/.vibe/agents/linked.toml"
ln -s "$shared/vibe-skills/linked" "$home/.vibe/skills/linked"

# Vibe's key check only needs a legacy state key for this fake launch.
mkdir -p -m 700 "$repo/data/vibe"
printf 'MISTRAL_API_KEY=dummy\n' > "$repo/data/vibe/.env"
chmod 600 "$repo/data/vibe/.env"

bin="$TEST_TMP/bin"
log="$TEST_TMP/docker.log"
cap="$TEST_TMP/capture"
mkdir -p "$bin" "$cap"
cat > "$bin/docker" <<EOF
#!/usr/bin/env bash
printf '%s\0' "\$@" >> "$log"
mkdir -p "$cap"
for arg in "\$@"; do
    case "\$arg" in
        *:/home/claude/.config/opencode:ro)
            src="\${arg%%:/home/claude/.config/opencode:ro}"
            rm -rf "$cap/opencode"; cp -R "\$src" "$cap/opencode" ;;
        *:/home/claude/.vibe/agents:ro)
            src="\${arg%%:/home/claude/.vibe/agents:ro}"
            rm -rf "$cap/vibe-agents"; cp -R "\$src" "$cap/vibe-agents" ;;
        *:/home/claude/.vibe/skills:ro)
            src="\${arg%%:/home/claude/.vibe/skills:ro}"
            rm -rf "$cap/vibe-skills"; cp -R "\$src" "$cap/vibe-skills" ;;
    esac
done
exit 0
EOF
chmod +x "$bin/docker"

# OpenCode: copied components are regular files with dereferenced symlink targets.
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/opencode.sh demo --profile test --shell >/dev/null)
args="$(read_fake_docker_log "$log")"
assert_not_contains "$args" "$home/.config/opencode/agents:/home/claude/.config/opencode/agents" \
    "opencode still bind-mounts host agents instead of copying them"
[[ -f "$cap/opencode/agents/linked.md" && ! -L "$cap/opencode/agents/linked.md" ]] \
    || fail "opencode symlinked agent was not dereferenced"
[[ -f "$cap/opencode/skills/linked/SKILL.md" && ! -L "$cap/opencode/skills/linked" ]] \
    || fail "opencode symlinked skill was not dereferenced"
assert_contains "$(cat "$cap/opencode/agents/linked.md")" "opencode linked agent" \
    "opencode symlinked agent content missing"
assert_contains "$(cat "$cap/opencode/skills/linked/SKILL.md")" "opencode linked skill" \
    "opencode symlinked skill content missing"

# Vibe: copied components are regular files with dereferenced symlink targets.
: > "$log"
(cd "$repo" && HOME="$home" PATH="$bin:$PATH" bash scripts/vibe.sh demo >/dev/null)
args="$(read_fake_docker_log "$log")"
assert_contains "$args" ":/home/claude/.vibe/agents:ro" "vibe did not mount generated agents"
assert_contains "$args" ":/home/claude/.vibe/skills:ro" "vibe did not mount generated skills"
assert_not_contains "$args" "$home/.vibe/agents:/home/claude/.vibe/agents" \
    "vibe still bind-mounts host agents instead of copying them"
[[ -f "$cap/vibe-agents/linked.toml" && ! -L "$cap/vibe-agents/linked.toml" ]] \
    || fail "vibe symlinked agent was not dereferenced"
[[ -f "$cap/vibe-skills/linked/SKILL.md" && ! -L "$cap/vibe-skills/linked" ]] \
    || fail "vibe symlinked skill was not dereferenced"
assert_contains "$(cat "$cap/vibe-agents/linked.toml")" "vibe linked agent" \
    "vibe symlinked agent content missing"
assert_contains "$(cat "$cap/vibe-skills/linked/SKILL.md")" "vibe linked skill" \
    "vibe symlinked skill content missing"

# Compose files must not hardcode the host component mounts again.
for f in docker-compose.yml docker-compose.example.yml; do
    text="$(cat "$REPO_ROOT/$f")"
    assert_not_contains "$text" "~/.vibe/agents:" "$(basename "$f") still hardcodes the Vibe agents mount"
    assert_not_contains "$text" "~/.vibe/skills:" "$(basename "$f") still hardcodes the Vibe skills mount"
done
