#!/usr/bin/env bash
# Behavior tests for the semantic busy-state contract (bin/fm-busy-lib.sh and
# its only writer bin/fm-busy-event.sh).
#
# Covers the captain-approved redesign invariants: busy/idle/unknown/dead with
# explicit source attribution; missing, malformed, stale (gen-mismatch), and
# untrusted (source-mismatch) semantic data classify unknown - never idle;
# adapter isolation (one adapter's writer or Grok's regex can never classify
# another adapter); endpoint death and a backend-proven agent exit are the only
# process-level overrides and yield dead, never busy, and the agent-exit
# override touches busy verdicts only; the turn-start sidecar records when the
# current busy turn began and never moves inside a turn; converted adapters
# never classify from rendered footer text.
# All hermetic over temp dirs; no real agent session is invoked.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-busy-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-busy-state)
EV="$ROOT/bin/fm-busy-event.sh"

new_state_dir() {  # <name>
  local d="$TMP_ROOT/$1/state"
  mkdir -p "$d"
  printf '%s' "$d"
}

# --- writer: arm and apply ---------------------------------------------------

test_arm_seeds_busy_spawn() {
  local state gen out
  state=$(new_state_dir arm-seed)
  gen=$("$EV" arm "$state" t1) || fail "arm failed"
  [ -f "$state/t1.busy-gen" ] || fail "arm did not write the gen sidecar"
  [ "$(cat "$state/t1.busy-gen")" = "$gen" ] || fail "sidecar gen does not match printed gen"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy fm-spawn" ] || fail "seed should classify 'busy fm-spawn', got '$out'"
  pass "arm mints a gen sidecar and seeds busy fm-spawn at seq=1"
}

test_apply_advances_seq_and_source() {
  local state gen out seq
  state=$(new_state_dir apply-seq)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop \
    || fail "apply idle failed"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "idle claude-hook" ] || fail "expected 'idle claude-hook', got '$out'"
  "$EV" apply "$state" t1 busy --gen "$gen" --source claude-hook --event user-prompt-submit \
    || fail "apply busy failed"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy claude-hook" ] || fail "expected 'busy claude-hook', got '$out'"
  seq=$(fm_busy_record_read "$state" t1 | awk '{print $4}')
  [ "$seq" = 3 ] || fail "expected seq 3 after seed + two applies, got '$seq'"
  pass "apply advances seq under the armed gen and attributes the writing source"
}

test_apply_current_gen_reset() {
  local state out
  state=$(new_state_dir apply-current)
  "$EV" arm "$state" t1 >/dev/null
  "$EV" apply "$state" t1 idle --current-gen --source fm-interrupt --event interrupt \
    || fail "apply --current-gen failed"
  out=$(fm_busy_classify tmux w1 pi t1 "$state")
  [ "$out" = "idle fm-interrupt" ] || fail "expected 'idle fm-interrupt', got '$out'"
  "$EV" apply "$state" t1 unknown --current-gen --source fm-recovery --event relaunch \
    || fail "apply unknown failed"
  out=$(fm_busy_classify tmux w1 pi t1 "$state")
  [ "$out" = "unknown fm-recovery" ] || fail "expected 'unknown fm-recovery', got '$out'"
  pass "firstmate-owned interrupt and recovery events bind to the current gen"
}

test_apply_unarmed_refused() {
  local state
  state=$(new_state_dir apply-unarmed)
  if "$EV" apply "$state" t1 busy --gen g1.2.3 --source claude-hook --event x 2>/dev/null; then
    fail "apply against an unarmed task must be refused"
  fi
  [ ! -f "$state/t1.busy-state" ] || fail "refused apply must not write a record"
  pass "apply is refused for a task whose busy contract was never armed"
}

test_retire_serializes_and_rejects_stale_gen() {
  local state old_gen new_gen out retire_pid i=0
  state=$(new_state_dir retire)
  old_gen=$("$EV" arm "$state" t1)
  mkdir "$state/t1.busy-state.lock"
  "$EV" retire "$state" t1 --gen "$old_gen" >/dev/null 2>&1 &
  retire_pid=$!
  while [ "$i" -lt 20 ] && ! kill -0 "$retire_pid" 2>/dev/null; do
    i=$((i + 1))
  done
  [ -e "$state/t1.busy-state" ] || fail "retire bypassed the writer lock"
  rmdir "$state/t1.busy-state.lock"
  wait "$retire_pid" || fail "retire failed after acquiring the writer lock"
  [ ! -e "$state/t1.busy-state" ] || fail "retire left the record behind"
  [ ! -e "$state/t1.busy-gen" ] || fail "retire left the gen sidecar behind"

  new_gen=$("$EV" arm "$state" t1)
  if "$EV" retire "$state" t1 --gen "$old_gen" 2>/dev/null; then
    fail "retire accepted a superseded incarnation"
  fi
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy fm-spawn" ] || fail "stale retirement changed the new incarnation, got '$out'"
  [ "$(cat "$state/t1.busy-gen")" = "$new_gen" ] || fail "stale retirement changed the new gen"
  pass "retire waits for the writer lock and cannot remove a new incarnation"
}

test_retire_missing_sidecar_is_idempotent() {
  local state gen
  state=$(new_state_dir retire-missing)
  gen=$("$EV" arm "$state" t1)
  rm -f "$state/t1.busy-gen"

  "$EV" retire "$state" t1 --gen "$gen" || fail "exact-gen retire rejected a missing sidecar"
  [ ! -e "$state/t1.busy-state" ] || fail "retire left an orphan record behind"
  "$EV" retire "$state" t1 --gen "$gen" || fail "repeated exact-gen retire was not idempotent"
  "$EV" retire "$state" t1 --current-gen || fail "current-gen retire was not idempotent"

  printf 'malformed gen\n' > "$state/t1.busy-gen"
  printf 'orphan\n' > "$state/t1.busy-state"
  if "$EV" retire "$state" t1 --gen "$gen" 2>/dev/null; then
    fail "retire accepted a malformed existing sidecar"
  fi
  [ -e "$state/t1.busy-state" ] || fail "retire removed the record for a malformed existing sidecar"
  pass "retire treats only an absent sidecar as already retired"
}

# --- stale event rejection ----------------------------------------------------

test_stale_gen_event_rejected() {
  local state old_gen new_gen out
  state=$(new_state_dir stale-event)
  old_gen=$("$EV" arm "$state" t1)
  new_gen=$("$EV" arm "$state" t1)
  [ "$old_gen" != "$new_gen" ] || fail "re-arm must mint a fresh gen"
  if "$EV" apply "$state" t1 idle --gen "$old_gen" --source claude-hook --event stop 2>/dev/null; then
    fail "an event carrying a stale gen must be rejected"
  fi
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy fm-spawn" ] || fail "stale event must not change the record, got '$out'"
  pass "a late event from a previous incarnation is rejected, record unchanged"
}

test_stale_gen_record_unknown() {
  local state gen out
  state=$(new_state_dir stale-record)
  gen=$("$EV" arm "$state" t1)
  # Simulate a record left behind by a superseded incarnation.
  printf 'g-superseded.1.1\n' > "$state/t1.busy-gen.new"
  mv "$state/t1.busy-gen.new" "$state/t1.busy-gen"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown gen-mismatch" ] || fail "stale record must classify 'unknown gen-mismatch', got '$out'"
  pass "a record from a stale incarnation classifies unknown, never idle"
}

# --- missing and malformed semantic data --------------------------------------

test_missing_record_unknown_not_idle() {
  local state out h
  state=$(new_state_dir missing)
  for h in claude opencode pi pi-signed; do
    out=$(fm_busy_classify tmux w1 "$h" t1 "$state")
    [ "$out" = "unknown missing" ] || fail "$h with no record must be 'unknown missing', got '$out'"
  done
  out=$(fm_busy_classify tmux w1 codex t1 "$state")
  [ "$out" = "unknown codex-unverified" ] || fail "codex with no verified source must be 'unknown codex-unverified', got '$out'"
  pass "a converted adapter with no record classifies unknown, never idle"
}

test_malformed_record_unknown() {
  local state gen out
  state=$(new_state_dir malformed)
  gen=$("$EV" arm "$state" t1)
  for bad in \
    'garbage' \
    "v0 gen=$gen seq=1 state=busy source=claude-hook event=x ts=1" \
    "v1 gen=$gen seq=NaN state=busy source=claude-hook event=x ts=1" \
    "v1 gen=$gen seq=1 state=frobbing source=claude-hook event=x ts=1" \
    "v1 gen=$gen seq=1 state=busy source=bad source event=x ts=1" \
    "v1 gen=$gen seq=1 state=busy source=claude-hook event=x ts=1 rogue=1"; do
    printf '%s\n' "$bad" > "$state/t1.busy-state"
    out=$(fm_busy_classify tmux w1 claude t1 "$state")
    [ "$out" = "unknown malformed" ] || fail "malformed record '$bad' must be 'unknown malformed', got '$out'"
  done
  printf 'v1 gen=%s seq=1 state=busy source=claude-hook event=x ts=1\nsecond line\n' "$gen" > "$state/t1.busy-state"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown malformed" ] || fail "multi-line record must be 'unknown malformed', got '$out'"
  pass "malformed records classify unknown malformed, never busy or idle"
}

test_record_without_sidecar_unknown() {
  local state out
  state=$(new_state_dir orphan-record)
  printf 'v1 gen=g1.1.1 seq=1 state=busy source=claude-hook event=x ts=1\n' > "$state/t1.busy-state"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown malformed" ] || fail "record without an armed gen must be unknown, got '$out'"
  pass "a record with no armed gen sidecar classifies unknown"
}

# --- adapter isolation ---------------------------------------------------------

test_source_mismatch_cross_adapter() {
  local state gen out
  state=$(new_state_dir cross-adapter)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 busy --gen "$gen" --source pi-ext --event agent-start
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown source-mismatch" ] || fail "pi-ext record on a claude task must be untrusted, got '$out'"
  out=$(fm_busy_classify tmux w1 pi t1 "$state")
  [ "$out" = "busy pi-ext" ] || fail "pi-ext record on a pi task must classify, got '$out'"
  out=$(fm_busy_classify tmux w1 grok t1 "$state")
  [ "$out" = "unknown source-mismatch" ] || fail "grok trusts no semantic source, got '$out'"
  pass "a record is trusted only by the adapter whose source wrote it"
}

test_converted_adapters_ignore_footer_text() {
  local state out h
  state=$(new_state_dir no-footer)
  local tail='• Working (6s • esc to interrupt)
   ■■■■⬝⬝⬝⬝  esc interrupt
Working...
Ctrl+c:cancel'
  for h in claude opencode pi pi-signed; do
    out=$(fm_busy_classify tmux w1 "$h" t1 "$state" "$tail")
    [ "$out" = "unknown missing" ] || fail "$h must never classify from footer text, got '$out'"
  done
  out=$(fm_busy_classify tmux w1 codex t1 "$state" "$tail")
  [ "$out" = "unknown codex-unverified" ] || fail "codex must never classify from footer text, got '$out'"
  pass "converted adapters never classify busy from rendered footer text"
}

test_grok_regex_isolated() {
  local state out
  state=$(new_state_dir grok-arm)
  out=$(fm_busy_classify tmux w1 grok t1 "$state" 'thinking hard
Ctrl+c:cancel')
  [ "$out" = "busy grok-regex" ] || fail "grok busy tail must classify 'busy grok-regex', got '$out'"
  out=$(fm_busy_classify tmux w1 grok t1 "$state" 'done.
> ')
  [ "$out" = "idle grok-regex" ] || fail "grok idle tail must classify 'idle grok-regex', got '$out'"
  # Another adapter's footer never makes grok busy either.
  out=$(fm_busy_classify tmux w1 grok t1 "$state" '• Working (6s • esc to interrupt)')
  [ "$out" = "idle grok-regex" ] || fail "a claude footer must not classify grok busy, got '$out'"
  pass "the grok fallback is regex-scoped to grok and classifies only grok tasks"
}

# --- kimi verification gate -----------------------------------------------------

test_codex_unverified_gate() {
  local state gen out
  state=$(new_state_dir codex-gate)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 busy --gen "$gen" --source codex-hook --event user-prompt-submit
  out=$(fm_busy_classify tmux w1 codex t1 "$state")
  [ "$out" = "unknown codex-unverified" ] || fail "unverified codex must classify unknown, got '$out'"
  [ -z "$(fm_busy_sources_for_harness codex)" ] \
    || fail "codex must trust no semantic source until one is verified"
  pass "codex classifies unknown until a semantic source passes its verification gate"
}

test_kimi_unverified_gate() {
  local state gen out
  state=$(new_state_dir kimi-gate)
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 busy --gen "$gen" --source kimi-hook --event user-prompt-submit
  out=$(fm_busy_classify tmux w1 kimi t1 "$state")
  [ "$out" = "unknown kimi-unverified" ] || fail "unverified kimi must classify unknown, got '$out'"
  out=$(fm_busy_classify tmux w1 kimi t1 "$state" '🌒 · thinking')
  [ "$out" = "unknown kimi-unverified" ] || fail "kimi must not classify from footer text, got '$out'"
  pass "standalone kimi classifies unknown until the live verification gate opens"
}

# --- endpoint death and native fallbacks ----------------------------------------

test_dead_endpoint_overrides() {
  local state gen out
  state=$(new_state_dir dead)
  gen=$("$EV" arm "$state" t1)
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify_live
  fm_backend_target_exists() { return 1; }
  out=$(fm_busy_classify_live tmux w1 claude t1 "$state")
  [ "$out" = "dead endpoint-gone" ] || fail "gone endpoint must classify dead, got '$out'"
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify_live
  fm_backend_target_exists() { return 0; }
  out=$(fm_busy_classify_live tmux w1 claude t1 "$state")
  [ "$out" = "busy fm-spawn" ] || fail "live endpoint must fall through to the record, got '$out'"
  out=$(fm_busy_classify_live tmux '' claude t1 "$state")
  [ "$out" = "unknown no-target" ] || fail "empty target must classify unknown, got '$out'"
  unset -f fm_backend_target_exists
  pass "a gone endpoint classifies dead endpoint-gone, never busy"
}

# The second process-level override: a busy verdict whose endpoint the backend
# proves holds no agent process classifies dead, because an agent that dies
# mid-turn without its closing event otherwise stays busy forever.
# The backend proof is stubbed here; the real tmux and Herdr proofs have their
# own suites (tests/fm-tmux-agent-liveness.test.sh, tests/fm-backend-herdr.test.sh).
test_agent_exited_overrides_busy_only() {
  local state gen out calls
  state=$(new_state_dir agent-exited)
  calls="$TMP_ROOT/agent-exited/probe.calls"
  : > "$calls"
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify
  fm_backend_agent_exited() { printf '%s %s\n' "$1" "$2" >> "$calls"; [ "$FAKE_EXITED" = 1 ]; }
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 busy --gen "$gen" --source claude-hook --event user-prompt-submit
  FAKE_EXITED=1
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "dead agent-exited" ] || fail "a busy record over a proven agent-free endpoint must classify dead, got '$out'"
  [ "$(cat "$calls")" = "tmux w1" ] || fail "the override must ask the backend about the task's own endpoint, got '$(cat "$calls")'"
  if fm_busy_is_busy tmux w1 claude t1 "$state"; then
    fail "the boolean view must not read an exited agent as busy"
  fi
  FAKE_EXITED=0
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy claude-hook" ] || fail "without a proven exit a busy record must stay busy, got '$out'"
  # The override answers busy verdicts only: an idle or unknown verdict is never
  # probed, so its classification and its cost are exactly as before.
  FAKE_EXITED=1
  : > "$calls"
  "$EV" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "idle claude-hook" ] || fail "an idle record must keep its idle verdict, got '$out'"
  printf 'garbage\n' > "$state/t1.busy-state"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown malformed" ] || fail "an unknown verdict must stay unknown, got '$out'"
  out=$(fm_busy_classify tmux w1 codex t2 "$state")
  [ "$out" = "unknown codex-unverified" ] || fail "an unverified harness must stay unknown, got '$out'"
  [ ! -s "$calls" ] || fail "a non-busy verdict probed the backend: $(cat "$calls")"
  # Every busy arm is covered, not just the record: Herdr's native busy with no
  # record of its own is overridden the same way.
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify
  fm_backend_busy_state() { printf busy; }
  out=$(fm_busy_classify herdr s:p claude t3 "$state")
  [ "$out" = "dead agent-exited" ] || fail "a native busy verdict over a proven agent-free pane must classify dead, got '$out'"
  unset -f fm_backend_agent_exited fm_backend_busy_state
  pass "a busy verdict whose agent the backend proves gone classifies dead agent-exited; idle and unknown are never probed"
}

# --- turn-start sidecar ---------------------------------------------------------

# Rewrite the sidecar's ts in place, keeping the writer's own gen and seq, so a
# case can tell a kept turn start from one the next write moved.
backdate_turn_start() {  # <state-dir> <id> <epoch>
  local f="$1/$2.busy-since" line
  IFS= read -r line < "$f" || fail "no turn-start sidecar to backdate"
  printf '%s ts=%s\n' "${line% ts=*}" "$3" > "$f"
}

test_turn_start_sidecar_lifecycle() {
  local state gen out rec_ts
  state=$(new_state_dir turn-start)
  gen=$("$EV" arm "$state" t1)
  out=$(fm_busy_turn_started_at "$state" t1) || fail "an armed busy seed must report when its turn began"
  rec_ts=$(fm_busy_record_read "$state" t1 | awk '{print $5}')
  [ "$out" = "$rec_ts" ] || fail "the seeded turn must start at the seed record's own ts ($rec_ts), got '$out'"
  # A busy event inside the same turn (a queued prompt, an OpenCode retry, a Pi
  # auto-retry) must not move the start, or a retry storm could hide forever.
  backdate_turn_start "$state" t1 1000
  "$EV" apply "$state" t1 busy --gen "$gen" --source claude-hook --event user-prompt-submit
  out=$(fm_busy_turn_started_at "$state" t1) || fail "a busy-to-busy event lost the turn start"
  [ "$out" = 1000 ] || fail "a busy-to-busy event moved the turn start to '$out'"
  # Leaving busy clears it, and the next busy turn starts afresh at its own write.
  "$EV" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop
  [ ! -e "$state/t1.busy-since" ] || fail "leaving busy left the turn-start sidecar behind"
  if fm_busy_turn_started_at "$state" t1 >/dev/null; then
    fail "an idle record must not report a turn start"
  fi
  "$EV" apply "$state" t1 busy --gen "$gen" --source claude-hook --event user-prompt-submit
  out=$(fm_busy_turn_started_at "$state" t1) || fail "a new busy turn did not record its start"
  rec_ts=$(fm_busy_record_read "$state" t1 | awk '{print $5}')
  [ "$out" = "$rec_ts" ] || fail "the new turn must start at its own record's ts ($rec_ts), got '$out'"
  grep -q "^v1 gen=$gen seq=4 ts=$rec_ts\$" "$state/t1.busy-since" \
    || fail "the turn-start sidecar does not bind the entering record: $(cat "$state/t1.busy-since")"
  "$EV" apply "$state" t1 unknown --gen "$gen" --source fm-recovery --event reset
  [ ! -e "$state/t1.busy-since" ] || fail "an unknown write left the turn-start sidecar behind"
  "$EV" apply "$state" t1 busy --gen "$gen" --source claude-hook --event user-prompt-submit
  "$EV" retire "$state" t1 --gen "$gen" || fail "retire failed"
  [ ! -e "$state/t1.busy-since" ] || fail "retire left the turn-start sidecar behind"
  "$EV" arm "$state" t2 --state idle --source fm-recovery --event reset >/dev/null
  [ ! -e "$state/t2.busy-since" ] || fail "a non-busy arm wrote a turn-start sidecar"
  pass "the turn-start sidecar records when a record enters busy, survives busy events inside the turn, and clears on leaving busy"
}

test_turn_start_reader_answers_only_its_own_busy_record() {
  local state gen other now
  state=$(new_state_dir turn-start-reader)
  gen=$("$EV" arm "$state" t1)
  now=$(date +%s)
  fm_busy_turn_started_at "$state" t1 >/dev/null || fail "precondition: a fresh busy seed reports its start"
  printf 'v1 gen=g0.other seq=1 ts=%s\n' "$now" > "$state/t1.busy-since"
  if fm_busy_turn_started_at "$state" t1 >/dev/null; then fail "a sidecar from another incarnation answered"; fi
  printf 'v1 gen=%s seq=9 ts=%s\n' "$gen" "$now" > "$state/t1.busy-since"
  if fm_busy_turn_started_at "$state" t1 >/dev/null; then fail "a sidecar newer than the record answered"; fi
  printf 'v1 gen=%s seq=1 ts=%s\n' "$gen" "$((now + 3600))" > "$state/t1.busy-since"
  if fm_busy_turn_started_at "$state" t1 >/dev/null; then fail "a turn start in the future answered"; fi
  for other in "v1 gen=$gen seq=1 ts=x" "v1 gen=$gen seq=1" "v2 gen=$gen seq=1 ts=$now" \
    "v1 gen=$gen seq=1 ts=$now extra=1"; do
    printf '%s\n' "$other" > "$state/t1.busy-since"
    if fm_busy_turn_started_at "$state" t1 >/dev/null; then fail "a malformed sidecar answered: $other"; fi
  done
  printf 'v1 gen=%s seq=1 ts=%s\nv1 gen=%s seq=1 ts=%s\n' "$gen" "$now" "$gen" "$now" > "$state/t1.busy-since"
  if fm_busy_turn_started_at "$state" t1 >/dev/null; then fail "a two-line sidecar answered"; fi
  rm -f "$state/t1.busy-since"
  if fm_busy_turn_started_at "$state" t1 >/dev/null; then fail "a busy record with no sidecar answered"; fi
  pass "the turn-start reader answers only for the current busy record of the same incarnation"
}

test_herdr_native_busy_only() {
  local state out
  state=$(new_state_dir herdr-native)
  # shellcheck disable=SC2329 # invoked indirectly through fm_busy_classify
  fm_backend_busy_state() { printf '%s' "$FAKE_NATIVE"; }
  FAKE_NATIVE=busy
  out=$(fm_busy_classify herdr s:p claude t1 "$state")
  [ "$out" = "busy herdr-native" ] || fail "native busy with no record must classify busy, got '$out'"
  FAKE_NATIVE=idle
  out=$(fm_busy_classify herdr s:p claude t1 "$state")
  [ "$out" = "unknown missing" ] || fail "native idle must NOT classify idle, got '$out'"
  # A valid record outranks the native verdict.
  local gen
  gen=$("$EV" arm "$state" t1)
  "$EV" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop
  FAKE_NATIVE=busy
  out=$(fm_busy_classify herdr s:p claude t1 "$state")
  [ "$out" = "idle claude-hook" ] || fail "the adapter record must outrank herdr's native verdict, got '$out'"
  unset -f fm_backend_busy_state
  pass "herdr's native verdict is trusted for busy only, and records outrank it"
}

# The record parser runs inside sourcing callers (the watcher, the daemon, the
# crew-state reader), so it must not disturb their shell: no clobbered
# positional parameters and no changed glob setting.
test_record_read_leaves_caller_shell_intact() {
  local state out
  state=$(new_state_dir parser-isolation)
  "$EV" arm "$state" t1 >/dev/null
  out=$(bash -c '
    set -f
    . "$1/bin/fm-busy-lib.sh"
    set -- keepme second
    fm_busy_record_read "$2" t1 >/dev/null
    printf "%s|%s|%s" "$1" "$#" "$-"
  ' _ "$ROOT" "$state")
  case "$out" in
    keepme\|2\|*f*) : ;;
    *) fail "record parsing disturbed the caller's shell: $out" ;;
  esac
  # A glob-shaped field must survive parsing literally rather than expanding.
  printf 'v1 gen=%s seq=1 state=busy source=* event=x ts=1\n' "$(cat "$state/t1.busy-gen")" \
    > "$state/t1.busy-state"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown malformed" ] || fail "a glob-shaped source must be rejected, not expanded, got '$out'"
  pass "record parsing never clobbers the caller's positional parameters, glob setting, or fields"
}

# --- staleness bound: a later terminal/pause status line contradicts busy ------
# The #1792 shape: hook wiring never fired for an incarnation, so the busy
# record stayed pinned at the launch turn while the worker went on to finish
# and append done:. A busy record contradicted by a LATER worker-written
# terminal or declared-pause status line must classify unknown busy-contradicted
# - never busy (the record is provably stale) and never idle (the contradiction
# does not prove idleness).
test_busy_record_contradicted_by_later_status_is_unknown() {
  local state gen out verb
  state=$(new_state_dir busy-contradicted)
  gen=$("$EV" arm "$state" t1)
  # Pin the record at a busy state whose ts predates any status append.
  printf 'v1 gen=%s seq=2 state=busy source=claude-hook event=user-prompt-submit ts=1\n' "$gen" \
    > "$state/t1.busy-state"
  for verb in 'done' failed paused; do
    printf '%s: the worker settled this itself\n' "$verb" > "$state/t1.status"
    out=$(fm_busy_classify tmux w1 claude t1 "$state")
    [ "$out" = "unknown busy-contradicted" ] \
      || fail "busy record contradicted by a later $verb: line must be 'unknown busy-contradicted', got '$out'"
  done
  printf 'done [key=ship]: keyed completion\n' > "$state/t1.status"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "unknown busy-contradicted" ] \
    || fail "a keyed later done: line must still contradict the busy record, got '$out'"
  # A nonterminal working: append is not a contradiction: the turn may
  # genuinely still be open.
  printf 'working: still compiling\n' > "$state/t1.status"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy claude-hook" ] \
    || fail "a later working: line must not downgrade a busy record, got '$out'"
  # A terminal line OLDER than the record never contradicts it: the bound only
  # trusts lines appended after the record's own timestamp.
  printf 'done: stale pre-turn completion\n' > "$state/t1.status"
  printf 'v1 gen=%s seq=3 state=busy source=claude-hook event=user-prompt-submit ts=9999999999\n' "$gen" \
    > "$state/t1.busy-state"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy claude-hook" ] \
    || fail "a terminal line older than the record must not contradict it, got '$out'"
  # No status log at all leaves the record fully trusted.
  rm -f "$state/t1.status"
  printf 'v1 gen=%s seq=4 state=busy source=claude-hook event=user-prompt-submit ts=1\n' "$gen" \
    > "$state/t1.busy-state"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "busy claude-hook" ] \
    || fail "a busy record with no status log must stay busy, got '$out'"
  # The bound applies to busy records only: an idle record after a done: line
  # is coherent, not contradicted.
  "$EV" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop \
    || fail "apply idle failed"
  printf 'done: shipped\n' > "$state/t1.status"
  out=$(fm_busy_classify tmux w1 claude t1 "$state")
  [ "$out" = "idle claude-hook" ] \
    || fail "the staleness bound must never touch a non-busy record, got '$out'"
  pass "a busy record contradicted by a later done:/failed:/paused: line classifies unknown, never idle"
}

test_boolean_view_never_promotes_unknown() {
  local state gen
  state=$(new_state_dir boolean)
  gen=$("$EV" arm "$state" t1)
  fm_busy_is_busy tmux w1 claude t1 "$state" || fail "busy record must read busy"
  "$EV" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop
  if fm_busy_is_busy tmux w1 claude t1 "$state"; then
    fail "idle record must not read busy"
  fi
  printf 'garbage\n' > "$state/t1.busy-state"
  if fm_busy_is_busy tmux w1 claude t1 "$state"; then
    fail "malformed record must not read busy"
  fi
  pass "the boolean view reports busy only on an exact busy verdict"
}

test_arm_seeds_busy_spawn
test_apply_advances_seq_and_source
test_apply_current_gen_reset
test_apply_unarmed_refused
test_retire_serializes_and_rejects_stale_gen
test_retire_missing_sidecar_is_idempotent
test_stale_gen_event_rejected
test_stale_gen_record_unknown
test_missing_record_unknown_not_idle
test_malformed_record_unknown
test_record_without_sidecar_unknown
test_source_mismatch_cross_adapter
test_converted_adapters_ignore_footer_text
test_grok_regex_isolated
test_codex_unverified_gate
test_kimi_unverified_gate
test_dead_endpoint_overrides
test_agent_exited_overrides_busy_only
test_turn_start_sidecar_lifecycle
test_turn_start_reader_answers_only_its_own_busy_record
test_herdr_native_busy_only
test_record_read_leaves_caller_shell_intact
test_busy_record_contradicted_by_later_status_is_unknown
test_boolean_view_never_promotes_unknown

echo "all fm-busy-state tests passed"
