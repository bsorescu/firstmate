#!/usr/bin/env bash
# fm-claude-launch-lib.sh - pre-accept Claude Code's two blocking startup
# dialogs so a firstmate-launched claude agent reaches its first turn with no
# keystroke at all.
#
# Claude Code renders two modal gates before the first turn, and an unattended
# fleet may depend on neither:
#
#   1. the folder-trust dialog ("Is this a project you created or one you
#      trust?"), and
#   2. the Bypass Permissions warning that --dangerously-skip-permissions
#      triggers, whose highlighted default is "No, exit".
#
# The second dialog is why this file exists: its default ANSWER IS DESTRUCTIVE,
# so a launch that relies on a well-timed Enter kills the agent outright
# whenever the keystroke lands early, late, or during a redraw. Both gates are
# pre-accepted here, before launch, so neither dialog is ever rendered. Nothing
# in this file navigates a dialog after the fact.
#
# The two gates are pre-accepted through DIFFERENT mechanisms because Claude
# Code stores them in different places (verified against Claude Code 2.1.222;
# docs/verification/claude-noninteractive-launch.md records the evidence):
#
#   * Bypass Permissions reads the `skipDangerousModePermissionPrompt` SETTING,
#     honored from user, local, CLI-flag, and policy settings. Local settings
#     are <cwd>/.claude/settings.local.json, so it rides the same gitignored
#     per-worktree file fm-spawn already writes for the turn-end hook. No global
#     file is touched for this half. bin/fm-spawn.sh writes that file directly
#     for a per-task crewmate worktree (where its whole content is
#     firstmate-owned); fm_claude_pre_accept_bypass below merges the one key
#     into a home that may already have local settings of its own.
#
#   * Folder trust has NO setting. Claude Code's own diagnostic names the
#     supported non-interactive path: set projects[<key>].hasTrustDialogAccepted
#     in its config file. That is global state, so this file keeps the write to
#     the strict minimum: one boolean, for the one repository the agent is about
#     to work in, only when it is not already set.
#
# The trust key is the MAIN repository root, not the worktree: launching in a
# linked worktree registers the shared common-dir root, so one entry covers
# every present and future task worktree of that project rather than growing an
# entry per task. Non-repository directories key on the directory itself.
#
# Order matters between the two halves: an untrusted workspace has its
# .claude/ settings ignored, so trust must be pre-registered for the local
# settings file to be read at all.

# Guard against double-sourcing (fm-spawn sources several libs that share deps).
if [ -n "${FM_CLAUDE_LAUNCH_LIB_SOURCED:-}" ]; then
  return 0
fi
FM_CLAUDE_LAUNCH_LIB_SOURCED=1

# fm_claude_config_file: absolute path of the config file holding the
# per-project trust record. CLAUDE_CONFIG_DIR relocates the whole config root,
# and .claude.json then lives INSIDE it (verified empirically); otherwise the
# file sits at $HOME/.claude.json.
fm_claude_config_file() {
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
    printf '%s/.claude.json\n' "${CLAUDE_CONFIG_DIR%/}"
    return 0
  fi
  [ -n "${HOME:-}" ] || return 1
  printf '%s/.claude.json\n' "${HOME%/}"
}

# fm_claude_resolve_link <path>: <path> with a final symlink followed to the
# real file. Both files this library publishes are rewritten by atomic rename,
# and a rename onto a symlink REPLACES the link with a regular file - silently
# detaching a dotfile-managed .claude.json (which also carries user-scope
# mcpServers) or settings.local.json from its source of truth. Resolving the
# last component first keeps the atomic publish while renaming onto the file the
# link actually points at. Only the final component is resolved; a non-symlink,
# a broken link, or a cycle prints the best path reached and lets the caller's
# own existence checks decide.
fm_claude_resolve_link() {
  local path=$1 target hops=0
  while [ -L "$path" ] && [ "$hops" -lt 16 ]; do
    target=$(readlink "$path" 2>/dev/null) || break
    [ -n "$target" ] || break
    case "$target" in
      /*) path=$target ;;
      *) path="$(dirname "$path")/$target" ;;
    esac
    hops=$((hops + 1))
  done
  printf '%s\n' "$path"
}

# fm_claude_trust_key <dir>: the exact projects[] key Claude Code would use for
# an agent running in <dir>. Inside a repository that is the shared common-dir
# root (so every linked worktree maps to one key); elsewhere it is <dir> itself.
# Both are emitted symlink-resolved, matching Claude Code's own key.
fm_claude_trust_key() {
  local dir=$1 common
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  # --git-common-dir may answer relatively (plain ".git"), so resolve it against
  # <dir> before taking its parent. Avoids depending on --path-format=absolute.
  if common=$(git -C "$dir" rev-parse --git-common-dir 2>/dev/null) && [ -n "$common" ]; then
    case "$common" in
      /*) ;;
      *) common="$dir/$common" ;;
    esac
    if [ -d "$common" ]; then
      (cd "$common/.." && pwd -P) && return 0
    fi
  fi
  (cd "$dir" && pwd -P)
}

# fm_claude_trust_is_registered <config-file> <key>: true when the trust flag is
# already recorded. A missing file, unreadable file, or malformed JSON is "not
# registered", never a silent yes.
fm_claude_trust_is_registered() {
  local config=$1 key=$2 answer
  [ -f "$config" ] || return 1
  answer=$(jq -r --arg k "$key" '.projects[$k].hasTrustDialogAccepted // false' "$config" 2>/dev/null) || return 1
  [ "$answer" = true ]
}

# fm_lock_acquire_wait_bounded <lock> <attempts>: fm_lock_acquire_wait, but it
# gives up instead of spinning forever, so one wedged holder cannot hang a
# spawn. Mirrors the bounded-retry shape fm-spawn already uses for its
# cross-home Herdr lock. Needs fm-wake-lib.sh's lock primitives sourced.
fm_lock_acquire_wait_bounded() {
  local lock=$1 attempts=${2:-50} n=0
  while [ "$n" -lt "$attempts" ]; do
    if fm_lock_try_acquire "$lock"; then
      return 0
    fi
    sleep 0.1
    n=$((n + 1))
  done
  return 1
}

# fm_claude_trust_register <config-file> <key>: record the trust flag for <key>,
# preserving every other byte of meaning in the file. Serialized against other
# firstmate homes through a lock beside the config file, and published by
# atomic rename so a concurrent reader never observes a half-written file.
#
# A brand-new project entry is created with Claude Code's own default entry
# shape rather than a lone boolean, so a partially-shaped record can never be
# what a future schema rejects. An existing entry keeps all of its fields.
fm_claude_trust_register() {
  local config=$1 key=$2 lock tmp dir defaults rc=0
  [ -n "$config" ] && [ -n "$key" ] || return 1
  # Resolve BEFORE anything else: the temp file, the rename target and the lock
  # must all name the real file, so a symlinked config is updated in place
  # instead of being replaced, and every firstmate home serializes on the one
  # resource even when they reach it through different links.
  config=$(fm_claude_resolve_link "$config")
  [ -f "$config" ] || return 1
  dir=$(dirname "$config")
  [ -d "$dir" ] || return 1

  defaults='{"allowedTools":[],"mcpContextUris":[],"mcpServers":{},"enabledMcpjsonServers":[],"disabledMcpjsonServers":[],"hasTrustDialogAccepted":false,"projectOnboardingSeenCount":0,"hasClaudeMdExternalIncludesApproved":false,"hasClaudeMdExternalIncludesWarningShown":false}'

  # The lock lives beside the config file so every firstmate home on the machine
  # (primary and secondmates, whatever their FM_HOME) serializes on the one
  # resource being edited.
  lock="$dir/.fm-claude-trust.lock"
  if ! fm_lock_acquire_wait_bounded "$lock" 50; then
    return 1
  fi

  # Re-check under the lock: a concurrent spawn may have just registered it.
  if fm_claude_trust_is_registered "$config" "$key"; then
    fm_lock_release "$lock" || true
    return 0
  fi

  tmp=$(mktemp "$dir/.fm-claude-trust.XXXXXX") || {
    fm_lock_release "$lock" || true
    return 1
  }
  if jq --arg k "$key" --argjson d "$defaults" \
      '.projects = ((.projects // {}) | .[$k] = ($d + (.[$k] // {}) + {"hasTrustDialogAccepted": true}))' \
      "$config" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
    # The config file holds account state and Claude Code keeps it owner-only.
    # Set that explicitly rather than inheriting mktemp's mode; chmod
    # --reference is GNU-only, and narrowing is always the safe direction.
    chmod 600 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$config" || rc=1
  else
    rc=1
  fi
  rm -f "$tmp" 2>/dev/null || true
  fm_lock_release "$lock" || true
  [ "$rc" -eq 0 ] || return 1

  # Verify rather than assume: the write is only useful if a reader would now
  # see the flag.
  fm_claude_trust_is_registered "$config" "$key"
}

# fm_claude_pretrust_dir <dir>: ensure an agent launched in <dir> is not shown
# the folder-trust dialog. Idempotent, and after the first task for a project it
# is a pure read. Echoes a one-line reason on failure; callers decide whether an
# un-pre-accepted claude launch may proceed.
fm_claude_pretrust_dir() {
  local dir=$1 config key
  config=$(fm_claude_config_file) || {
    echo "cannot resolve claude config file (HOME and CLAUDE_CONFIG_DIR both unusable)"
    return 1
  }
  key=$(fm_claude_trust_key "$dir") || {
    echo "cannot resolve claude trust key for $dir"
    return 1
  }
  if fm_claude_trust_is_registered "$config" "$key"; then
    return 0
  fi
  if [ ! -f "$config" ]; then
    echo "claude config file $config does not exist; run claude once to create it"
    return 1
  fi
  if ! fm_claude_trust_register "$config" "$key"; then
    echo "could not record folder trust for $key in $config"
    return 1
  fi
  return 0
}

# fm_claude_pre_accept_bypass <dir>: ensure an agent launched in <dir> is not
# shown the Bypass Permissions warning, by setting
# skipDangerousModePermissionPrompt in <dir>/.claude/settings.local.json.
#
# The key is MERGED into whatever the file already holds. A per-task crewmate
# worktree gets a fresh firstmate-owned file every spawn, but a secondmate home
# is long-lived and may carry its own local settings (hooks, permissions,
# statusline); pre-acceptance must never be the thing that erases them. Existing
# keys win over nothing else - only this one boolean is asserted.
#
# Echoes a one-line reason on failure; callers decide whether an
# un-pre-accepted claude launch may proceed.
fm_claude_pre_accept_bypass() {
  local dir=$1 settings tmp
  [ -n "$dir" ] && [ -d "$dir" ] || {
    echo "cannot write claude local settings: $dir is not a directory"
    return 1
  }
  mkdir -p "$dir/.claude" 2>/dev/null || {
    echo "cannot create $dir/.claude"
    return 1
  }
  settings=$(fm_claude_resolve_link "$dir/.claude/settings.local.json")
  if [ ! -e "$settings" ]; then
    printf '%s\n' '{"skipDangerousModePermissionPrompt":true}' > "$settings" 2>/dev/null || {
      echo "cannot write $settings"
      return 1
    }
    return 0
  fi
  tmp=$(mktemp "$(dirname "$settings")/.fm-claude-settings.XXXXXX") || {
    echo "cannot create a temp file beside $settings"
    return 1
  }
  if jq '. + {"skipDangerousModePermissionPrompt": true}' "$settings" > "$tmp" 2>/dev/null \
     && [ -s "$tmp" ] && mv -f "$tmp" "$settings"; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  echo "could not merge skipDangerousModePermissionPrompt into $settings (unreadable or malformed JSON)"
  return 1
}
