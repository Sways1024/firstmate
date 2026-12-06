# Watcher continuity

The watcher remains intentionally one-shot: one actionable reason closes one watcher cycle.
Must-work continuity now lives above that process boundary instead of depending on the model remembering a re-arm step.

## Ownership

Pi's `.pi/extensions/fm-primary-pi-watch.ts` and OpenCode's `.opencode/plugins/fm-primary-watch-arm.js` own continuous re-arm after an actionable child close.
Each adapter starts the next arm before delivering the wake prompt, checks current session-lock ownership at launch, preserves one child or scheduled retry at a time, and applies bounded exponential retry after an unexpected or failed close.
A failed follow-up never cancels continuity restoration.
Pi same-process session replacement follows the generation-owner contract in `.pi/extensions/fm-primary-pi-watch.ts`.
Claude's `.claude/settings.json` Stop `asyncRewake` hook (`bin/fm-claude-stop-autoarm.sh`) owns routine tokenless re-arm.
The hook fires on every Stop, and an eligible primary with supervision need admits one home-scoped owner that foregrounds `bin/fm-watch-arm.sh` inside the hook-owned process tree.
Because `.claude/settings.json` is tracked, that hook is also checked out into every crewmate and scout task worktree of this repo and Claude fires it there on each worker turn end, so the script's own `fm_primary_scope_matches` gate is what keeps a non-primary root inert and untouched.
Per-worktree neutralization is not an available alternative: Claude merges a tracked project `settings.json` hook with the lower-precedence `settings.local.json` that `bin/fm-spawn.sh` writes, so a local file can add hooks but never remove one (verified 2026-08-13 on Claude Code 2.1.229, where the tracked `PreToolUse` seatbelt denied a crewmate's Bash call from inside a linked worktree).
Nothing before that gate may write, which is why only the side-effect-free scope predicate is sourced above it.
A numeric session-lock owner that fails the shared `fm_harness_pid_alive` predicate is reclaimed through `bin/fm-lock.sh` before auto-arm state changes, while a live owner, absent lock, or malformed lock keeps the competing hook inert.
The stale-owner claim occurs only after the existing AFK and supervision-need gates pass.
After each non-actionable arm close, the hook rechecks the identity-matched watcher lock and fresh beacon before retrying a bounded number of times.
A cycle-end failure is benign when that live-watcher predicate is true, and the hook suppresses the arm output and continues silently.
Only an exhausted failure with no verified watcher emits one last-resort notice for the continuous failure episode; later consecutive Stop cycles exit 2 to guarantee another Stop-owned retry without repeating the notice until the turn-end guard consumes the attended fail-open.
The Claude turn-end guard owns the monotonic failure progression, one-time attended fail-open, post-alarm continuation suppression, and positive recovery reset described in [`turnend-guard.md`](turnend-guard.md#harness-integrations).
While supervision is still needed and away mode remains inactive, an actionable close wakes the idle session through exit 2.

## Actionable wake ordering

After an actionable Pi or OpenCode child close, the adapter starts and verifies one singleton successor before it delivers the original wake.
It waits at most one readiness timeout per attempt, then sends TERM and waits a bounded retirement confirmation before the next lock-verified exponential retry.
If the unready arm does not retire within that bound, the adapter keeps ownership, starts no overlapping retry, and delivers the typed fallback immediately.
When that retained arm later closes, its actual close is classified as a new supervised event without replaying the earlier fallback.
After the configured retry bound is exhausted, it delivers the original wake with a typed continuity-restoration failure even if every successor arm hung without reporting readiness.
This is deliberate Option B ordering: the fleet is protected before the model handles the wake whenever restoration succeeds, but the model is never left blind when it does not.

Claude's Stop hook starts the successor arm at the next Stop after the handling turn, rather than before notification as Pi and OpenCode do.
The durable wake queue preserves actionable events during the residual active-turn window, and the bounded turn-end guard enforces recovery at Stop when no watcher or auto-arm claim is present.
The model no longer re-arms after ordinary wakes.
No PreToolUse hook denies fleet commands based on watcher status.
A genuine auto-arm failure describes the automatic mechanism as broken and never directs a routine manual background arm.
Terminal arm-output classification (`started`, `attached`, or `FAILED`) remains defense in depth for the manual recovery path.
Codex retains its bounded foreground checkpoint protocol.
Grok retains its tracked background-task notification protocol.
No adapter starts a replacement with shell `&`.

The turn-end guard remains the final backstop rather than the normal continuity mechanism and cooperates with the auto-arm in its `--claude` mode.

## Arm-layer cycle contract

`bin/fm-watch-arm.sh` never returns a clean empty success.
An actionable child output returns that reason normally.
A zero/empty child return rechecks the home lock and beacon, attaches to a verified healthy successor when one exists, or resolves the close against the watcher's bounded terminal-delivery ledger.
An attached arm follows verified identity-matched successors and resolves the same way when that chain ends without one, because it holds no handle on the watcher's stdout and cannot read the reason line itself.
Before releasing its singleton lock after printing an actionable reason, the watcher records that reason with its PID and process identity in `state/.watch-deliveries.log`.
A matching PID and identity lets an attached arm report the delivered reason and exit zero even after the durable wake queue was drained, while an unrelated queue producer or a recycled PID cannot satisfy the match.
Only a cycle with no matching delivery record emits `watcher: FAILED - cycle ended without an actionable reason` and exits nonzero.

The arm layer appends one tab-separated record per observed cycle to `state/.watch-cycle-exits.log`.
Each record includes arm and watcher PIDs, start and end timestamps, exit code and signal, classified reason, beacon age, lock identity before and after close, and successor disposition.
The file is size-capped through `FM_WATCH_CYCLE_LOG_MAX_BYTES` and `FM_WATCH_CYCLE_LOG_KEEP_LINES`.
`state/.watch-triage.log` remains only the watcher's bounded absorbed-wake debug log and carries no lifecycle semantics.

The default 300-second grace is unchanged.
Only the watcher process touches `state/.last-watcher-beat`; no helper process can make a wedged watcher appear healthy.

## Model outages

Claude fires `StopFailure` instead of `Stop` when an API error ends a turn, such as a usage or rate limit, an overload, a billing or authentication error, or an unknown model.
The Stop-owned auto-arm never runs for such a turn, so one failed wake-handling turn used to end Claude supervision for good, with no alert, even after the limit reset.
`bin/fm-outage-lib.sh` owns the outage record, the summary alarm, and the report to a parent; each script below owns its own mechanics in its header.

- **Primary.**
  The tracked `.claude/settings.json` registers `bin/fm-claude-stop-failure.sh` as a `StopFailure` hook with `asyncRewake: true`, under the same primary scope, session-lock identity, and Grok marker guard as the Stop hooks.
  It records the error class in `state/.model-outage`, which counts as an open outage for the summary alarm below while the record is fresh.
  While supervision is needed or away mode is on, one single-flight sleeper waits a backoff that doubles with each failure of the episode, from 5 minutes up to 1 hour by default, then exits 2 to wake the session for one recovery turn.
  `StopFailure` is fire-and-forget, so a still-failing model simply ends that turn with another `StopFailure`, which schedules the next, longer wait; a holding limit costs at most one request per wait.
  The recovery turn is told to drain the durable wake queue and review the whole fleet, because wakes that arrived during the outage were never handled.
- **Recovery.**
  The next ordinary `Stop` proves the model answers again: `bin/fm-claude-stop-autoarm.sh` clears the record, evaluates the summary alarm, and then arms the watcher as usual.
  Recovery is reported before the away-mode and supervision-need gates, so it is never silent.
  A sleeper whose outage has already recovered exits without waking the session.
- **Away mode.**
  While the record is fresh, `bin/fm-supervise-daemon.sh` holds its escalation buffer instead of typing into a primary whose model cannot answer, and does not mistake that hold for an injection wedge.
  The held digest is injected once the record clears.
- **Finished records.**
  A probing outage refreshes the record at least once per `FM_OUTAGE_PROBE_MAX_SECS`, so a record whose last failure is older than twice that cap, 2 hours by default, outlived its outage, for example because the home moved to another harness or its session died.
  Such a record no longer counts as an open outage, holds the daemon's buffer, or suppresses its wedge alarm, and the next failure starts a new episode with a fresh parent blocker and short first probe.
- **Workers.**
  A Claude worker's `StopFailure` hook, written by `bin/fm-spawn.sh` and implemented by `bin/fm-claude-turnend-event.sh`, records the error class in the worker's busy state, touches its turn-end notification, and appends one keyed `blocked [key=model-error]` status line naming the class.
  The watcher surfaces that line at once, and `bin/fm-crew-state.sh` reports the worker as blocked on a model error rather than working.
  A stopped worker never retries on its own, so firstmate steers it with `fm-send --resolve-key model-error` once the model answers again; the worker's next turn also closes the decision itself when it starts, before the worker writes any status, and a turn that fails again reopens it.
- **Summary alarm.**
  Only the main home raises an out-of-band alarm, through the channels `config/wedge-alarm` chooses ([`wedge-alarm.md`](wedge-alarm.md)).
  It is one alarm for the whole home, open while any source is open: this home's fresh primary record, a worker whose last `model-error` blocked or resolved line is `blocked`, or a child second mate whose last blocked or resolved line for `model-outage` or one of its `model-outage-<task>` keys is `blocked`.
  Only a `blocked` line opens a source and only a `resolved` line closes it, so a `captain-held` line leaves the source open.
  The alarm posts one notification when the first outage opens and one when the last one closes, with at least `FM_OUTAGE_ALARM_INTERVAL_SECS`, 30 minutes by default, between any two.
  It keeps only the last posted level and time in `state/.model-outage-alarm`, so a change during that gap posts at the first evaluation after it, and a change that flips back within the gap posts nothing.
  The watcher evaluates it on its `FM_CHECK_INTERVAL` check cadence, so a pending notification never waits for unrelated fleet activity; the `StopFailure` and `Stop` hooks and the watcher's scan of a changed outage line also evaluate it for promptness.
  That scheduled evaluation runs only while a watcher runs, so in a home with no crew and no away mode, a clear that falls inside the minimum gap posts at the next evaluation after the gap, for example the first check of the next watcher.
  When the level clears only because the primary record aged out, no recovery was confirmed, so the alarm posts "model outage status unknown" instead of "model answering again".
- **Second mates.**
  A second mate home never alerts locally, so a Linux host never tries to notify the captain's Mac.
  Its own outage appends `blocked [key=model-outage]` to the routed parent channel and its recovery appends the matching `resolved` line; a model error from one of its workers is forwarded as `blocked [key=model-outage-<task>]`.
  Forwarding follows the worker's last `model-error` line rather than its last line, and the second mate remembers each forwarded worker in `state/.model-outage-forwarded`.
  The second mate's changed-file scan and its watcher's `FM_CHECK_INTERVAL` check both forward the matching `resolved` line once a remembered worker's log is gone or its last `model-error` line is no longer `blocked`, such as after a teardown, a later status line, or a `captain-held` close, so a forwarded source cannot pin the parent's alarm open.
  The parent's watcher wakes on those lines through the existing second mate status route, and the parent's summary alarm counts them as sources.

Only Claude primaries and Claude workers report model outages this way; the other harnesses expose no equivalent failed-turn event to Firstmate today.

## Regression coverage

`tests/fm-pi-watch-extension.test.sh` checks Pi's first-cycle-or-explicit-repair tool metadata and ownership-based redundant-call no-ops, then simulates actionable and empty child closes against the actual Pi and OpenCode close handlers, blocks prompt delivery to prove the successor launches first, verifies single-flight behavior, changes the session lock before close to prove ownership is rechecked, and hangs each successor arm to prove bounded fallback delivery includes the typed restoration failure.
The same suite covers ordinary same-process session replacement for `/new`, `/resume`, and `/fork`, same-instance shutdown-plus-start, stale prior-generation callbacks, repeated transitions with exactly one live cycle, disappearance of the shutting-down refusal after a valid replacement activates, and terminal quit still refusing late rearm.
`tests/fm-watcher-lock.test.sh` covers verified-successor attach, the typed self-eviction failure, bounded and successor-linked lifecycle rows, and a SIGSTOP counterfactual that distinguishes a live PID from a stale beacon before classifying termination.
`tests/fm-subagent-pretool-check.test.sh` proves Claude retains only the non-status Bash seatbelts.
`tests/fm-claude-stop-autoarm.test.sh` covers the auto-arm's scope, stale and live session owners, unchanged AFK and need boundaries, single-flight, bounded failure retries, benign live-watcher cycle ends, one-notice failure episodes, and exit-2 translation.
Two cases in it pin the no-write guarantee above, proving a linked task worktree and a plain non-home checkout each keep no state directory at all after the hook runs.
`FM_CLAUDE_LIVE_E2E=1 tests/fm-claude-stop-autoarm-live-e2e.test.sh` starts with the reproduced stale-lock state, runs session start first, completes two tokenless cycles, and checks the competing-live-owner negative control.
`tests/fm-turnend-guard.test.sh` covers the cooperative `--claude` guard, including monotonic failed-epoch progression, the integrated bounded fail-open, post-alarm continuation suppression, and positive recovery reset.
`tests/fm-claude-stop-failure.test.sh` covers the model-outage hook's scope and identity gates, the outage record, the fresh episode after a finished record, the doubling single-flight probe, the idle-home case, the summary alarm's sources, transitions, minimum gap, and aged-out wording, second mate parent reports and their forwarded-worker closes, and the watcher's outage scan.
The model-outage behavior of the other owners is covered in `tests/fm-claude-stop-autoarm.test.sh` (recovery), `tests/fm-daemon.test.sh` (the held buffer), `tests/fm-busy-adapter-wiring.test.sh` (the worker hook), `tests/fm-crew-state.test.sh` (the blocked worker state), and `tests/fm-watch-triage.test.sh` (the immediate wake and alert, and the summary alarm's scheduled evaluation on the check cadence).

## Active limits and verification

The goal is continuity without a Pi or OpenCode model-memory re-arm step.
No zero-latency guarantee is claimed because lock verification, watcher startup, and bounded retry delays remain deliberate safety work.
OpenCode support targets persistent TUI sessions rather than headless `opencode run`.
Claude depends on the Stop `asyncRewake` rewake, Grok retains native background-completion notifications, and Codex retains bounded foreground checkpoints.

[`verification/supervision.md`](verification/supervision.md#watcher-continuity) records the current five-harness live evidence, the 2026-07-24 Stop-owned Claude auto-arm results, and exact opt-in commands.
[`verification/supervision.md`](verification/supervision.md#model-outages) records the Claude Code 2.1.337 `StopFailure` rewake evidence.
