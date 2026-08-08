#!/usr/bin/env bash
# Regression tests for fm-teardown.sh's live-sibling worktree guard.
#
# The worktree pool decides a slot is in use by looking for live processes whose
# cwd sits inside it, so an idle agent reads as absent and the pool hands its
# slot to the next `treehouse get`. Firstmate owns the durable record the pool
# cannot see: every task writes `worktree=` into state/<id>.meta. Teardown must
# check that record before returning or cleaning a worktree, or it can reset a
# slot that a live sibling task already received.
#
# These cases drive the record directly rather than racing a real pool, because
# the live bug needs an IDLE agent to reproduce.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-teardown-sibling-worktree)

# make_case <name> builds a home with state/data/config, a project with one real
# worktree, and a fakebin directory. The fake tmux defaults to a missing-session
# response so a sibling with no special configuration reads as dead/missing.
make_case() {
  local name=$1 case_dir fakebin
  case_dir="$TMP_ROOT/$name"
  fakebin=$(fm_fakebin "$case_dir")
  mkdir -p "$case_dir/home/state" "$case_dir/home/data" \
    "$case_dir/home/config" "$case_dir/project" "$case_dir/wt"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s' "$*" >> "${FM_FAKE_TMUX_LOG:?}"
printf '\n' >> "$FM_FAKE_TMUX_LOG"
case "$*" in
  *"list-windows"*) exit 0 ;;  # empty window list -> missing
  *"display-message"*) printf 'zsh\n'; exit 0 ;;
  "kill-window"*) exit 0 ;;
esac
exit 0
SH

  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s' "$*" >> "${FM_FAKE_TREEHOUSE_LOG:?}"
printf '\n' >> "$FM_FAKE_TREEHOUSE_LOG"
exit 0
SH

  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" ; exit 0 ;;
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH

  chmod +x "$fakebin/tmux" "$fakebin/treehouse" "$fakebin/gh-axi"

  fm_git_worktree "$case_dir/project" "$case_dir/wt" "wt-$name"
  touch "$case_dir/home/state/.last-watcher-beat"

  printf '%s\n' "$case_dir"
}

# write_meta <case-dir> <id> <worktree> [window]
write_meta() {
  local case_dir=$1 id=$2 worktree=$3 window=${4:-}
  [ -n "$window" ] || window="firstmate:fm-$id"
  fm_write_meta "$case_dir/home/state/$id.meta" \
    "window=$window" \
    "endpoint_task_id=$id" \
    "worktree=$worktree" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=no-mistakes"
}

# run_teardown <case-dir> <id> [extra args...]
run_teardown() {
  local case_dir=$1 id=$2
  shift 2
  FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$case_dir/home/state" \
    FM_DATA_OVERRIDE="$case_dir/home/data" \
    FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    FM_FAKE_TMUX_LOG="$case_dir/tmux.log" \
    FM_FAKE_TREEHOUSE_LOG="$case_dir/treehouse.log" \
    PATH="$case_dir/fakebin:$PATH" \
    "$TEARDOWN" "$id" "$@"
}

# Make the fake tmux report that <window> exists with an agent foreground command.
configure_live_sibling() {
  local case_dir=$1 window=$2
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
printf '%s' "\$*" >> "\${FM_FAKE_TMUX_LOG:?}"
printf '\\n' >> "\$FM_FAKE_TMUX_LOG"
case "\$*" in
  *"list-windows"*) printf '%s\\n' "$window"; exit 0 ;;
  *"display-message"*) printf 'claude\\n'; exit 0 ;;
  "kill-window"*) exit 0 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
}

# Make the fake tmux report an unreadable inventory error (not a missing session).
configure_unreadable_sibling() {
  local case_dir=$1
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s' "$*" >> "${FM_FAKE_TMUX_LOG:?}"
printf '\n' >> "$FM_FAKE_TMUX_LOG"
case "$*" in
  *"list-windows"*) printf '%s\n' "connection to server timed out" >&2; exit 1 ;;
  *"display-message"*) printf 'claude\n'; exit 0 ;;
  "kill-window"*) exit 0 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
}

# A live sibling recording the exact same worktree path refuses teardown.
test_live_sibling_same_path_refuses() {
  local case_dir rc wt_real
  case_dir=$(make_case live-sibling)
  wt_real=$(cd "$case_dir/wt" && pwd -P)
  write_meta "$case_dir" task-x1 "$case_dir/wt"
  write_meta "$case_dir" task-x2 "$case_dir/wt"
  configure_live_sibling "$case_dir" "fm-task-x2"

  set +e
  run_teardown "$case_dir" task-x1 --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  [ "$rc" -ne 0 ] || fail "live-sibling: teardown should refuse"
  assert_grep "REFUSED" "$case_dir/stderr" "live-sibling: no REFUSED line"
  assert_grep "task-x2" "$case_dir/stderr" "live-sibling: refusal did not name sibling"
  assert_grep "$wt_real" "$case_dir/stderr" "live-sibling: refusal did not name shared worktree"
  assert_absent "$case_dir/treehouse.log" \
    "live-sibling: treehouse return ran despite refusal"
  pass "live sibling with same worktree path refuses teardown"
}

# A sibling whose endpoint is authoritatively missing no longer blocks reuse.
test_missing_sibling_same_path_allows() {
  local case_dir rc
  case_dir=$(make_case missing-sibling)
  write_meta "$case_dir" task-x1 "$case_dir/wt"
  write_meta "$case_dir" task-x2 "$case_dir/wt"
  # Default fake tmux returns an empty window list -> missing.

  run_teardown "$case_dir" task-x1 --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "missing-sibling: teardown should succeed"
  ! grep -q REFUSED "$case_dir/stderr" || fail "missing-sibling: unexpected REFUSED line"
  assert_grep "treehouse return" "$case_dir/treehouse.log" \
    "missing-sibling: treehouse return did not run"
  pass "missing sibling with same worktree path allows teardown"
}

# An unreadable sibling endpoint must refuse rather than guess.
test_unreadable_sibling_refuses() {
  local case_dir rc
  case_dir=$(make_case unreadable-sibling)
  write_meta "$case_dir" task-x1 "$case_dir/wt"
  write_meta "$case_dir" task-x2 "$case_dir/wt"
  configure_unreadable_sibling "$case_dir"

  set +e
  run_teardown "$case_dir" task-x1 --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  [ "$rc" -ne 0 ] || fail "unreadable-sibling: teardown should refuse"
  assert_grep "REFUSED" "$case_dir/stderr" "unreadable-sibling: no REFUSED line"
  assert_grep "task-x2" "$case_dir/stderr" "unreadable-sibling: refusal did not name sibling"
  assert_absent "$case_dir/treehouse.log" \
    "unreadable-sibling: treehouse return ran despite refusal"
  pass "unreadable sibling endpoint refuses teardown"
}

# A sibling record spelling the same directory through a symlinked or trailing-
# slash path still collides when both sides are resolved physically.
test_differently_spelled_path_is_caught() {
  local case_dir rc wt_real link
  case_dir=$(make_case spelled-differently)
  wt_real=$(cd "$case_dir/wt" && pwd -P)
  link="$case_dir/wt-link"
  ln -s "$case_dir/wt" "$link"
  write_meta "$case_dir" task-x1 "$case_dir/wt"
  write_meta "$case_dir" task-x2 "$link/"
  configure_live_sibling "$case_dir" "fm-task-x2"

  set +e
  run_teardown "$case_dir" task-x1 --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  [ "$rc" -ne 0 ] || fail "spelled-differently: teardown should refuse"
  assert_grep "task-x2" "$case_dir/stderr" "spelled-differently: refusal did not name sibling"
  assert_grep "$wt_real" "$case_dir/stderr" "spelled-differently: refusal did not name resolved worktree"
  assert_absent "$case_dir/treehouse.log" \
    "spelled-differently: treehouse return ran despite refusal"
  pass "symlinked/trailing-slash spelling of same worktree is caught"
}

# --force skips the landed-work check but does not bypass the sibling guard.
test_force_does_not_bypass_live_sibling() {
  local case_dir rc
  case_dir=$(make_case force-vs-sibling)
  write_meta "$case_dir" task-x1 "$case_dir/wt"
  write_meta "$case_dir" task-x2 "$case_dir/wt"
  configure_live_sibling "$case_dir" "fm-task-x2"

  set +e
  run_teardown "$case_dir" task-x1 --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  [ "$rc" -ne 0 ] || fail "force-vs-sibling: teardown should refuse despite --force"
  assert_grep "REFUSED" "$case_dir/stderr" "force-vs-sibling: no REFUSED line"
  assert_grep "task-x2" "$case_dir/stderr" "force-vs-sibling: refusal did not name sibling"
  pass "--force does not bypass the live-sibling worktree guard"
}

# A task's own record must never block its own teardown.
test_own_record_does_not_refuse_itself() {
  local case_dir rc
  case_dir=$(make_case own-record)
  write_meta "$case_dir" task-x1 "$case_dir/wt"
  configure_live_sibling "$case_dir" "fm-task-x1"

  run_teardown "$case_dir" task-x1 --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "own-record: teardown should succeed"
  ! grep -q REFUSED "$case_dir/stderr" || fail "own-record: unexpected REFUSED line"
  pass "a task's own recorded worktree never refuses its own teardown"
}

test_live_sibling_same_path_refuses
test_missing_sibling_same_path_allows
test_unreadable_sibling_refuses
test_differently_spelled_path_is_caught
test_force_does_not_bypass_live_sibling
test_own_record_does_not_refuse_itself

echo "# all fm-teardown-sibling-worktree tests passed"
