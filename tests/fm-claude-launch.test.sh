#!/usr/bin/env bash
# tests/fm-claude-launch.test.sh - the non-interactive claude launch contract
# (bin/fm-claude-launch-lib.sh and bin/fm-spawn.sh's claude branch).
#
# Claude Code renders two blocking startup gates: the folder-trust dialog, and
# the Bypass Permissions warning that --dangerously-skip-permissions triggers.
# The second one's highlighted default is "No, exit", so any launch that relies
# on a well-timed Enter kills the crewmate whenever the keystroke lands wrong -
# the 2026-08 incident this contract exists to prevent. Both gates must be
# PRE-ACCEPTED before launch so neither dialog is rendered at all.
#
# These tests pin the parts a regression would silently break: which config file
# holds the trust record, that a linked worktree keys on its MAIN repository (so
# one entry serves every task worktree), that registration preserves the rest of
# the captain's config and stays idempotent, that the per-worktree settings file
# carries the bypass pre-acceptance alongside the turn-end hook, and that a
# claude spawn refuses rather than launching into a dialog it could not
# pre-accept.
#
# Live end-to-end evidence for the same guarantee:
# docs/verification/claude-noninteractive-launch.md.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-claude-launch-lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-claude-launch)

# A config file shaped like the captain's: unrelated top-level keys plus an
# unrelated project entry, so every test can assert nothing else was disturbed.
make_config() {  # <path>
  local path=$1
  mkdir -p "$(dirname "$path")"
  cat > "$path" <<'JSON'
{
  "numStartups": 226,
  "userID": "deadbeef",
  "projects": {
    "/some/other/project": { "hasTrustDialogAccepted": true, "lastCost": 1.25 }
  }
}
JSON
  chmod 600 "$path"
}

file_mode() {  # <path>
  if [ "$(uname)" = Darwin ]; then stat -f '%Lp' "$1"; else stat -c '%a' "$1"; fi
}

# --- config file resolution -------------------------------------------------

test_config_file_resolution() {
  local dir out
  dir="$TMP_ROOT/cfgres"; mkdir -p "$dir"

  out=$(CLAUDE_CONFIG_DIR="$dir/cfg" fm_claude_config_file)
  [ "$out" = "$dir/cfg/.claude.json" ] \
    || fail "CLAUDE_CONFIG_DIR must place .claude.json INSIDE the config dir, got '$out'"
  # A trailing slash must not produce a doubled separator.
  out=$(CLAUDE_CONFIG_DIR="$dir/cfg/" fm_claude_config_file)
  [ "$out" = "$dir/cfg/.claude.json" ] \
    || fail "trailing slash in CLAUDE_CONFIG_DIR produced '$out'"

  out=$(CLAUDE_CONFIG_DIR='' HOME="$dir/home" fm_claude_config_file)
  [ "$out" = "$dir/home/.claude.json" ] \
    || fail "without CLAUDE_CONFIG_DIR the file must be \$HOME/.claude.json, got '$out'"

  pass "fm_claude_config_file honors CLAUDE_CONFIG_DIR and falls back to \$HOME"
}

# --- trust key ---------------------------------------------------------------

# The regression that matters: Claude Code keys folder trust on the MAIN
# repository, not on the checkout it happens to be running in. A per-worktree
# key would register the wrong path, leave the dialog armed, and grow one dead
# entry per task.
test_trust_key_is_the_main_repository() {
  local dir repo wt key repo_real
  dir="$TMP_ROOT/trustkey"; mkdir -p "$dir"
  repo="$dir/repo"; wt="$dir/wt"
  fm_git_worktree "$repo" "$wt" trustkey-branch
  repo_real=$(cd "$repo" && pwd -P)

  key=$(fm_claude_trust_key "$wt")
  [ "$key" = "$repo_real" ] \
    || fail "a linked worktree must key on its main repository ($repo_real), got '$key'"

  key=$(fm_claude_trust_key "$repo")
  [ "$key" = "$repo_real" ] \
    || fail "the main checkout must key on itself ($repo_real), got '$key'"

  pass "fm_claude_trust_key maps every worktree of a repo to the one main-repository key"
}

test_trust_key_outside_a_repository() {
  local dir plain key plain_real
  dir="$TMP_ROOT/trustkey-plain"; plain="$dir/plain"
  mkdir -p "$plain"
  plain_real=$(cd "$plain" && pwd -P)
  key=$(fm_claude_trust_key "$plain")
  [ "$key" = "$plain_real" ] \
    || fail "a non-repository directory must key on itself ($plain_real), got '$key'"
  fm_claude_trust_key "$dir/does-not-exist" >/dev/null 2>&1 \
    && fail "a missing directory must not produce a trust key"
  pass "fm_claude_trust_key falls back to the directory itself outside a repository"
}

# --- registration ------------------------------------------------------------

test_register_creates_entry_and_preserves_the_rest() {
  local dir config key
  dir="$TMP_ROOT/register"; config="$dir/.claude.json"
  make_config "$config"
  key=/some/new/project

  fm_claude_trust_is_registered "$config" "$key" \
    && fail "an absent entry must not read as registered"
  fm_claude_trust_register "$config" "$key" \
    || fail "registration failed"
  fm_claude_trust_is_registered "$config" "$key" \
    || fail "the flag was not readable after registration"

  # Everything else survives untouched.
  [ "$(jq -r '.numStartups' "$config")" = 226 ] \
    || fail "an unrelated top-level key was lost"
  [ "$(jq -r '.userID' "$config")" = deadbeef ] \
    || fail "an unrelated top-level key was lost"
  [ "$(jq -r '.projects["/some/other/project"].hasTrustDialogAccepted' "$config")" = true ] \
    || fail "an unrelated project entry was lost"
  [ "$(jq -r '.projects["/some/other/project"].lastCost' "$config")" = 1.25 ] \
    || fail "an unrelated project entry's fields were lost"

  # A brand-new entry gets Claude Code's own default shape, not a lone boolean.
  [ "$(jq -r '.projects[$k] | has("allowedTools") and has("mcpServers") and has("projectOnboardingSeenCount")' \
      --arg k "$key" "$config")" = true ] \
    || fail "a new project entry was written without the default entry shape"

  [ "$(file_mode "$config")" = 600 ] \
    || fail "the config file must stay owner-only after rewrite, got $(file_mode "$config")"

  pass "registration adds the flag with a full entry shape and disturbs nothing else"
}

test_register_preserves_an_existing_entry() {
  local dir config key
  dir="$TMP_ROOT/register-existing"; config="$dir/.claude.json"
  make_config "$config"
  key=/some/other/project
  jq --arg k "$key" '.projects[$k].hasTrustDialogAccepted = false' "$config" > "$config.tmp"
  mv "$config.tmp" "$config"

  fm_claude_trust_register "$config" "$key" || fail "registration failed on an existing entry"
  [ "$(jq -r --arg k "$key" '.projects[$k].hasTrustDialogAccepted' "$config")" = true ] \
    || fail "the flag was not flipped on an existing entry"
  [ "$(jq -r --arg k "$key" '.projects[$k].lastCost' "$config")" = 1.25 ] \
    || fail "an existing entry's other fields were dropped"
  pass "registration flips an existing entry without dropping its fields"
}

test_pretrust_is_idempotent() {
  local dir config repo before after
  dir="$TMP_ROOT/idempotent"; config="$dir/.claude.json"
  make_config "$config"
  repo="$dir/repo"; fm_git_init_commit "$repo"

  CLAUDE_CONFIG_DIR="$dir" fm_claude_pretrust_dir "$repo" >/dev/null \
    || fail "first pre-trust failed"
  before=$(cat "$config")
  CLAUDE_CONFIG_DIR="$dir" fm_claude_pretrust_dir "$repo" >/dev/null \
    || fail "second pre-trust failed"
  after=$(cat "$config")
  [ "$before" = "$after" ] \
    || fail "a repeat pre-trust rewrote the config; it must be a pure read once registered"
  pass "pre-trust is idempotent: an already-trusted repository is never rewritten"
}

test_pretrust_reports_a_missing_config() {
  local dir out
  dir="$TMP_ROOT/nocfg"; mkdir -p "$dir/repo"
  fm_git_init_commit "$dir/repo"
  out=$(CLAUDE_CONFIG_DIR="$dir/absent" fm_claude_pretrust_dir "$dir/repo" 2>&1) \
    && fail "pre-trust must fail when the config file does not exist"
  assert_contains "$out" "does not exist" "the failure did not name the missing config file"
  pass "pre-trust fails with a concrete reason when the config file is absent"
}

# --- fm-spawn integration ----------------------------------------------------

make_spawn_case() {  # <name> <id>
  local name=$1 id=$2 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"; proj="$case_dir/project"; wt="$case_dir/wt"
  fakebin=$(fm_fakebin "$case_dir/fake")
  # Stateful on purpose: fm-spawn refuses a window that already exists, while the
  # post-launch liveness probe needs that same window to be listed. A window
  # therefore only appears in the inventory after new-window creates it.
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
created="$case_dir/created-windows"
case "\$*" in
  *"#{pane_current_path}"*) printf '%s\n' "$wt"; exit 0 ;;
  *pane_current_command*) printf '%s\n' "\${FM_FAKE_TMUX_CURRENT_COMMAND:-2.1.222}"; exit 0 ;;
esac
case "\${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) [ -f "\$created" ] && cat "\$created"; exit 0 ;;
  new-window)
    prev=
    for a in "\$@"; do
      [ "\$prev" = -n ] && printf '%s\n' "\$a" >> "\$created"
      prev=\$a
    done
    printf '@1\n'
    exit 0
    ;;
  has-session|new-session|kill-window|send-keys) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config"
  printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  touch "$home/state/.last-watcher-beat"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  make_config "$case_dir/claude/.claude.json"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

read_spawn_case() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF
$1
EOF
}

run_spawn() {  # <id> [extra env assignments...]
  local id=$1
  shift
  env "$@" FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" --harness claude 2>&1
}

test_spawn_pre_accepts_both_dialogs() {
  local rec id out status settings key
  id=claude-pre-accept-a1
  rec=$(make_spawn_case claude-pre-accept "$id"); read_spawn_case "$rec"

  out=$(run_spawn "$id" CLAUDE_CONFIG_DIR="$CASE_DIR/claude")
  status=$?
  expect_code 0 "$status" "a claude spawn should succeed once both dialogs are pre-accepted"
  assert_contains "$out" "spawned $id" "spawn did not report success"

  settings="$WT_DIR/.claude/settings.local.json"
  [ -f "$settings" ] || fail "the per-worktree settings file was not written"
  [ "$(jq -r '.skipDangerousModePermissionPrompt' "$settings")" = true ] \
    || fail "the Bypass Permissions dialog was not pre-accepted in local settings"
  # The turn-end hook must survive alongside it: both ride the same file.
  [ "$(jq -r '.hooks.Stop[0].hooks[0].command' "$settings")" != null ] \
    || fail "adding the bypass pre-acceptance dropped the turn-end hook"

  key=$(cd "$PROJ_DIR" && pwd -P)
  [ "$(jq -r --arg k "$key" '.projects[$k].hasTrustDialogAccepted' "$CASE_DIR/claude/.claude.json")" = true ] \
    || fail "folder trust was not pre-registered for the main repository"

  # Scoping: nothing was written for the worktree path itself.
  [ "$(jq -r --arg k "$WT_DIR" '.projects | has($k)' "$CASE_DIR/claude/.claude.json")" = false ] \
    || fail "a per-worktree trust entry was written; the key must be the main repository only"

  pass "a claude spawn pre-accepts folder trust and the Bypass Permissions warning before launch"
}

# Refusing is deliberate: launching claude into a dialog whose default is
# "No, exit" produces a dead pane, which is strictly worse than a loud refusal.
test_spawn_refuses_when_trust_cannot_be_pre_accepted() {
  local rec id out status
  id=claude-refuse-a2
  rec=$(make_spawn_case claude-refuse "$id"); read_spawn_case "$rec"

  out=$(run_spawn "$id" CLAUDE_CONFIG_DIR="$CASE_DIR/no-such-config")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn must refuse when the startup dialogs cannot be pre-accepted"
  assert_contains "$out" "cannot pre-accept claude's startup dialogs" \
    "the refusal did not name the cause"
  assert_contains "$out" "default exits" "the refusal did not explain why it is fatal"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn must not record task metadata"

  pass "a claude spawn refuses loudly rather than launching into a dialog whose default exits"
}

# --- launch survival gate ----------------------------------------------------

# A live natively-installed claude reports a bare version string as its pane
# command, so it probes `ambiguous`, never `alive`. The gate must therefore
# never require `alive` - only a definitive `dead`/`missing` may fail a launch.
test_launch_gate_accepts_an_ambiguous_agent() {
  local rec id out status
  id=claude-ambiguous-a3
  rec=$(make_spawn_case claude-ambiguous "$id"); read_spawn_case "$rec"

  out=$(run_spawn "$id" CLAUDE_CONFIG_DIR="$CASE_DIR/claude" FM_FAKE_TMUX_CURRENT_COMMAND=2.1.222)
  status=$?
  expect_code 0 "$status" "an ambiguous (unprovable) agent state must never fail a launch"
  assert_contains "$out" "spawned $id" "spawn did not report success for an ambiguous agent state"
  pass "the launch gate never requires a provable 'alive' verdict"
}

test_launch_gate_fails_a_collapsed_launch() {
  local rec id out status
  id=claude-collapsed-a4
  rec=$(make_spawn_case claude-collapsed "$id"); read_spawn_case "$rec"

  # The pane fell straight back to a shell prompt: the agent never started.
  out=$(run_spawn "$id" CLAUDE_CONFIG_DIR="$CASE_DIR/claude" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_LAUNCH_LIVE_POLLS=2 FM_LAUNCH_LIVE_INTERVAL=0)
  status=$?
  [ "$status" -ne 0 ] || fail "a launch that collapsed to a shell prompt must fail the spawn"
  assert_contains "$out" "did not start" "the failure did not name the collapsed launch"
  assert_grep 'failed: ' "$HOME_DIR/state/$id.status" \
    "a collapsed launch must record a failed: status instead of leaving silent work"
  # The record is kept: the worktree must stay inspectable, never torn down here.
  assert_present "$HOME_DIR/state/$id.meta" "a failed launch must keep its task record for inspection"

  pass "a launch that collapses to a shell prompt is reported as a failure, not recorded as live work"
}

# --- residual gate: dangerous variable-path deletions ------------------------

# Claude Code refuses rm/rmdir whose target is a variable expansion that would
# resolve to the filesystem root or a top-level directory when the variable is
# empty. Its own diagnostic says this "cannot be auto-allowed by permission
# rules", so --dangerously-skip-permissions does NOT cover it and an unattended
# agent that hits one waits for a human forever - the third launch-adjacent
# wedge, and the only one pre-acceptance provably cannot close.
#
# Firstmate's answer is to never hand an agent such a command: deletions live
# inside bin/*.sh scripts, which the gate does not inspect. This guards the
# surfaces that generate or carry agent-facing commands.
test_no_variable_path_deletions_in_agent_facing_surfaces() {
  local hits
  hits=$(cd "$ROOT" && grep -rnE '\b(rm|rmdir)\b[[:space:]]+(-[A-Za-z-]+[[:space:]]+)*("?\$|\$\()' \
    .agents/skills/ skills/ AGENTS.md CONTRIBUTING.md README.md 2>/dev/null || true)
  [ -z "$hits" ] || fail "agent-facing text hands a claude agent a variable-path deletion, which its hard-safety gate refuses and no permission setting can bypass:
$hits"

  # The brief scaffold is generated text an agent follows literally.
  hits=$(cd "$ROOT" && grep -nE '\b(rm|rmdir)\b[[:space:]]+(-[A-Za-z-]+[[:space:]]+)*("?\$|\$\()' \
    bin/fm-brief.sh 2>/dev/null || true)
  [ -z "$hits" ] || fail "the brief scaffold emits a variable-path deletion for the crewmate to run:
$hits"

  pass "no agent-facing surface hands a claude agent a deletion its hard-safety gate would refuse"
}

test_config_file_resolution
test_no_variable_path_deletions_in_agent_facing_surfaces
test_trust_key_is_the_main_repository
test_trust_key_outside_a_repository
test_register_creates_entry_and_preserves_the_rest
test_register_preserves_an_existing_entry
test_pretrust_is_idempotent
test_pretrust_reports_a_missing_config
test_spawn_pre_accepts_both_dialogs
test_spawn_refuses_when_trust_cannot_be_pre_accepted
test_launch_gate_accepts_an_ambiguous_agent
test_launch_gate_fails_a_collapsed_launch
