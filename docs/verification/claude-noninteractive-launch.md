# Claude non-interactive launch verification

Audience: maintainer verification.

This record contains reusable version-scoped evidence for the guarantee that launching a claude crewmate renders no blocking dialog and needs no keystroke.
`bin/fm-claude-launch-lib.sh` and `bin/fm-spawn.sh` own the mechanism; the `harness-adapters` skill owns the operating facts.
Exact task chronology, branch names, temporary homes, and delivery transcripts remain in private reports or PR evidence.

All observations below are from Claude Code 2.1.222 on macOS, 2026-08-05.

## The two startup gates

A launch with `--dangerously-skip-permissions` renders two modal gates in sequence.
Both were reproduced in a clean-room config directory seeded with working credentials, so the captain's own config was never modified to produce this evidence.

The folder-trust gate:

```
 Accessing workspace:
 <worktree>/scratchproj
 Quick safety check: Is this a project you created or one you trust? ...
 ❯ 1. Yes, I trust this folder
   2. No, exit
```

The Bypass Permissions gate, shown after trust is granted:

```
  WARNING: Claude Code running in Bypass Permissions mode
  ...
  ❯ 1. No, exit
    2. Yes, I accept
```

The highlighted default of the second gate is **No, exit**.
That is the whole reason this guarantee exists: a launch that answers these gates with a keystroke destroys the agent whenever the key lands early, late, or during a redraw, and the surviving shell then looks like a wedged crewmate.

## Which store gates which dialog

Bypass Permissions is gated by the `skipDangerousModePermissionPrompt` setting.
The binary reads it from user, **local**, CLI-flag, and policy settings:

```js
function yV(){return!!(Mr("userSettings")?.skipDangerousModePermissionPrompt
  ||Mr("localSettings")?.skipDangerousModePermissionPrompt
  ||Mr("flagSettings")?.skipDangerousModePermissionPrompt
  ||Mr("policySettings")?.skipDangerousModePermissionPrompt)}
```

`localSettings` is `<cwd>/.claude/settings.local.json`, which is why the pre-acceptance rides the per-worktree file `fm-spawn` already writes for the turn-end hook and touches nothing global.
The older top-level `bypassPermissionsModeAccepted` key in `.claude.json` is legacy: the binary migrates it into this setting and deletes it.

Folder trust has no setting.
Claude Code's own diagnostic names the supported non-interactive path:

```
Run Claude Code interactively here once and accept the trust dialog,
or set projects[<key>].hasTrustDialogAccepted: true in <config file>.
```

## The trust key is the main repository

Launching in a linked worktree registers the **main repository root**, not the worktree.
Verified by launching in a treehouse worktree, accepting the dialog once, and reading back the key that Claude Code itself wrote:

```
worktree launched in : <pool>/scratchproj-90ac53/1/scratchproj
key claude recorded  : /private/tmp/fm-claude-test/projects/scratchproj
```

`fm_claude_trust_key` reproduces that key from `git rev-parse --git-common-dir`, resolved symlink-free.
One entry therefore covers every present and future task worktree of a project instead of accumulating one entry per task.

## Config file location

`CLAUDE_CONFIG_DIR` relocates the config root, and `.claude.json` then lives **inside** it:

```sh
$ CLAUDE_CONFIG_DIR=/tmp/fm-cfgprobe claude -p 'reply OK' --max-turns 1
$ find /tmp/fm-cfgprobe -maxdepth 1
/tmp/fm-cfgprobe/.claude.json
```

Without the variable the file is `$HOME/.claude.json`.

## Live result: three consecutive non-interactive launches

Three consecutive `bin/fm-spawn.sh ... --harness claude` launches, each from a cold start (the project's trust entry was removed before every run, so each run exercised the full pre-acceptance path).
No keystroke was sent to any crewmate pane; the only Enter involved is the one `fm-spawn` issues to submit the shell command line.
Every run reached its first turn:

```
RUN 1  trust registered? false -> spawned probe-1 -> trust registered? true -> ⏺ LAUNCHOK1
RUN 2  trust registered? false -> spawned probe-2 -> trust registered? true -> ⏺ LAUNCHOK2
RUN 3  trust registered? false -> spawned probe-3 -> trust registered? true -> ⏺ LAUNCHOK3
```

Every pane ended in `⏵⏵ bypass permissions on`, and no dialog text appeared in any capture.
The per-worktree settings file carried both pre-acceptances:

```json
{"skipDangerousModePermissionPrompt":true,"hooks":{"Stop":[{"hooks":[{"type":"command","command":"touch '.../probe-1.turn-ended'"}]}]}}
```

## Agent liveness probes as `ambiguous`, not `alive`

A natively installed Claude Code runs its versioned binary, so the pane's foreground command is a bare version string:

```
t=1s cmd=2.1.222 state=ambiguous
t=15s cmd=2.1.222 state=ambiguous
```

`fm_backend_tmux_agent_state` matches `*claude*`, which a version string does not, so a perfectly healthy claude agent never reports `alive`.
The launch-survival gate in `fm-spawn` therefore fails only on a definitive `dead` verdict and never requires `alive`.
This also means the secondmate liveness sweep cannot confirm a native-install claude agent as alive; it is recorded here because it constrains any future check built on that verdict.

The gate is also scoped to backends whose `dead` verdict carries the shell-fallback fact (`fm_backend_dead_means_shell_fallback`).
Only tmux does: its classifier prints `dead` only for a login shell as `pane_current_command`.
Herdr reaches the same word from `no-agent` — the pane exists but no agent is *registered* — which is the normal state in the seconds after firstmate creates a plain tab and types the launch line, so the gate would fail healthy herdr spawns.
`docs/herdr-backend.md` scopes that reading to the session-start sweep, where agent-less does reliably mean a restored husk.
The evidence below was captured on tmux; no non-tmux backend was exercised for this gate, which is why it opts in per backend rather than by default.

## Dead endpoint after a failed launch

A killed agent leaves a live pane at a shell prompt:

```
pane cmd now: zsh
agent_state:  dead
```

One watcher pass produces a single wake that names the real condition, with no wedge timer armed:

```
stale: firstmate:fm-probe-gone (endpoint dead - the agent process exited and
left its shell; not a wedge, do not wait it out)
```

The repetition that made this expensive came from the abandoned prompt itself: it carries a clock, so its content hash changes on its own and every change read as a brand-new stale pane.

```
before:  ░▒▓   …/scratchproj   HEAD   20:03
after:   ░▒▓   …/scratchproj   HEAD   23:26
```

After that change, a second watcher pass absorbed the endpoint and queued nothing:

```
repeat dead-endpoint wakes queued: 0
```

Suppression is therefore keyed on the death episode, not the pane hash.

## Residual gate: dangerous variable-path deletions

One class of blocking prompt cannot be pre-accepted at all.
Claude Code refuses `rm`/`rmdir` whose target begins with a shell variable expansion that would resolve to the filesystem root or a top-level directory when that variable is unset or empty, including inside command substitution.
Its message states the constraint directly:

```
Dangerous <op> operation detected: '<target>'
This target is a shell variable expansion that points at the filesystem <root>
...
This requires explicit approval and cannot be auto-allowed by permission rules.
```

Because it is outside the permission system by construction, neither `--dangerously-skip-permissions` nor `skipDangerousModePermissionPrompt` covers it, and an unattended agent that hits one waits for a human indefinitely.
Firstmate's answer is avoidance, not a setting: deletions live inside `bin/*.sh` scripts, which the gate does not inspect, and no fleet-generated instruction hands an agent such a command.
`tests/fm-claude-launch.test.sh` guards the agent-facing surfaces against reintroducing the pattern.

## Rejected alternative

`CLAUDE_CODE_SANDBOXED=1` short-circuits the same trust check and would have needed no config write.
It was rejected because firstmate's crewmates are not sandboxed, so setting it asserts something untrue about the environment; the variable's meaning could acquire real sandbox semantics in any release, and the launch would then be relying on a side effect rather than on the documented mechanism.
