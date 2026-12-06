#!/usr/bin/env bash
# Behavior tests for the Claude primary StopFailure hook
# (bin/fm-claude-stop-failure.sh) and the model-outage library it shares with
# the Stop auto-arm and the watcher (bin/fm-outage-lib.sh;
# docs/watcher-continuity.md "Model outages").
#
# The hook runs hermetically as a child of a fake harness (a bash symlink named
# "claude") whose pid is written into the fixture home's state/.lock, exactly as
# tests/fm-claude-stop-autoarm.test.sh does. Every alert goes through the
# FM_WEDGE_ALARM_EXEC recorder, so no test can post a real notification, and no
# real watcher, model, or fleet state is touched.
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME expands inside the fake harness child
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# The hook resolves its scope from its own checkout; the wake harness's root
# override would point that check elsewhere.
unset FM_ROOT_OVERRIDE

TMP_ROOT=$(fm_test_tmproot fm-claude-stop-failure)
fm_git_identity fmtest fmtest@example.invalid

FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"
export FAKE_CLAUDE

# A recorder that also keeps the title, so outage and recovery alerts differ.
ALARM_REC="$TMP_ROOT/alarm-rec"
cat > "$ALARM_REC" <<'REC'
#!/usr/bin/env bash
printf '%s\t%s\t%s\n' "${1:-}" "${2:-}" "${3:-}" >> "${FM_WEDGE_ALARM_LOG:-/dev/null}"
exit 0
REC
chmod +x "$ALARM_REC"
export FM_WEDGE_ALARM_EXEC="$ALARM_REC"
export FM_WEDGE_ALARM_CHANNEL=osascript
export FM_OUTAGE_PROBE_TICK_SECS=1

install_hook_scripts() {
  local dir=$1 f
  mkdir -p "$dir/bin"
  for f in fm-claude-stop-failure.sh fm-primary-scope-lib.sh fm-supervision-lib.sh \
    fm-wake-lib.sh fm-session-lock-lib.sh fm-outage-lib.sh fm-alert-lib.sh \
    fm-secondmate-parent-lib.sh; do
    cp "$ROOT/bin/$f" "$dir/bin/$f"
  done
  chmod +x "$dir/bin/fm-claude-stop-failure.sh"
}

make_primary_dir() {  # <dir>
  local dir=$1
  mkdir -p "$dir/state"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  install_hook_scripts "$dir"
  printf '%s\n' "$dir"
}

# A second mate home bound to <parent> (a local route) or to a remote parent.
make_secondmate_dir() {  # <dir> <local|remote> [parent-home]
  local dir=$1 route=$2 parent=${3:-}
  make_primary_dir "$dir" >/dev/null
  printf 'sm-outage-1\n' > "$dir/.fm-secondmate-home"
  if [ "$route" = local ]; then
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$dir/.fm-secondmate-parent"
  else
    printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=mac\n' > "$dir/.fm-secondmate-parent"
  fi
  printf '%s\n' "$dir"
}

with_work() {  # <dir>
  printf 'window=fm:fm-task\n' > "$1/state/task.meta"
}

# Run the hook as a child of the fake harness holding the fixture home's
# session lock. $2 = StopFailure payload. Prints stderr; returns the exit code.
run_hook() {  # <dir> <payload>
  local dir=$1 payload=$2 rc=0
  printf '%s\n' "$payload" | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      "$FM_HOME/bin/fm-claude-stop-failure.sh"
    ' 2>&1 || rc=$?
  return "$rc"
}

payload() {  # <error>
  printf '{"hook_event_name":"StopFailure","error":"%s","error_details":null}' "$1"
}

test_linked_worktree_and_foreign_lock_stay_inert() {
  local base wt dir out rc
  base=$(make_primary_dir "$TMP_ROOT/inert-base")
  wt="$TMP_ROOT/inert-wt"
  fm_git_worktree "$base" "$wt" fm/stop-failure-inert
  : > "$wt/AGENTS.md"
  install_hook_scripts "$wt"
  rc=0
  printf '%s\n' "$(payload rate_limit)" | FM_HOME="$wt" "$wt/bin/fm-claude-stop-failure.sh" >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "a crew worktree must stay inert"
  [ ! -e "$wt/state" ] || fail "the hook wrote a state dir into a crew worktree"

  dir=$(make_primary_dir "$TMP_ROOT/foreign-lock")
  with_work "$dir"
  printf '1\n' > "$dir/state/.lock"
  rc=0
  out=$(printf '%s\n' "$(payload rate_limit)" | FM_HOME="$dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-failure.sh"' 2>&1) || rc=$?
  expect_code 0 "$rc" "a session that does not hold the lock must stay inert: $out"
  [ ! -e "$dir/state/.model-outage" ] || fail "a non-owner session recorded an outage"
  pass "StopFailure hook stays inert in crew worktrees and in sessions that do not own the home"
}

test_primary_failure_records_alerts_once_and_probes_with_backoff() {
  local dir out rc start elapsed log
  dir=$(make_primary_dir "$TMP_ROOT/primary")
  with_work "$dir"
  log="$TMP_ROOT/primary-alarms.log"
  export FM_WEDGE_ALARM_LOG="$log"
  export FM_OUTAGE_PROBE_BASE_SECS=1 FM_OUTAGE_PROBE_MAX_SECS=60

  rc=0
  out=$(run_hook "$dir" "$(payload rate_limit)") || rc=$?
  expect_code 2 "$rc" "a failed turn with supervision need must schedule one rewake probe: $out"
  assert_contains "$out" "model API error (rate_limit)" "the probe banner names the error class"
  assert_contains "$out" "bin/fm-wake-drain.sh" "the probe turn drains the wakes missed during the outage"
  grep -q '^v1 error=rate_limit since=[0-9]* last=[0-9]* count=1$' "$dir/state/.model-outage" \
    || fail "the outage record is missing or malformed: $(cat "$dir/state/.model-outage" 2>/dev/null)"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "the first failure must raise exactly one alert: $(cat "$log")"
  grep -q $'^osascript\tModel API errors stopped: firstmate (rate_limit)\\..*\tfirstmate: model outage$' "$log" \
    || fail "the alert must name the class under the outage title: $(cat "$log")"

  rc=0
  start=$SECONDS
  out=$(run_hook "$dir" "$(payload rate_limit)") || rc=$?
  elapsed=$((SECONDS - start))
  expect_code 2 "$rc" "a second failure must schedule the next probe: $out"
  [ "$elapsed" -ge 2 ] || fail "the second probe must wait twice the base backoff, waited ${elapsed}s"
  grep -q 'count=2$' "$dir/state/.model-outage" || fail "the second failure was not counted"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "a continuing outage must not alert again: $(cat "$log")"
  unset FM_WEDGE_ALARM_LOG FM_OUTAGE_PROBE_BASE_SECS FM_OUTAGE_PROBE_MAX_SECS
  pass "a primary StopFailure records the class, alerts once per outage, and probes with doubling backoff"
}

test_probe_is_single_flight_and_yields_to_recovery() {
  local dir pid rc out
  dir=$(make_primary_dir "$TMP_ROOT/single-flight")
  with_work "$dir"
  export FM_WEDGE_ALARM_LOG="$TMP_ROOT/single-flight.log"
  export FM_OUTAGE_PROBE_BASE_SECS=30

  run_hook "$dir" "$(payload overloaded)" > "$TMP_ROOT/single-flight.out" 2>&1 &
  pid=$!
  for _ in $(seq 1 50); do
    [ -d "$dir/state/.model-outage-probe.lock" ] && break
    sleep 0.1
  done
  [ -d "$dir/state/.model-outage-probe.lock" ] || fail "the first failure never took the probe lock"

  rc=0
  out=$(run_hook "$dir" "$(payload overloaded)") || rc=$?
  expect_code 0 "$rc" "a second failure while a probe waits must not start another: $out"
  grep -q 'count=2$' "$dir/state/.model-outage" || fail "the concurrent failure was not counted"

  # A Stop (the model answered) clears the record; the waiting probe must exit
  # without waking the session.
  rm -f "$dir/state/.model-outage"
  rc=0
  wait "$pid" || rc=$?
  expect_code 0 "$rc" "a probe whose outage already recovered must exit silently: $(cat "$TMP_ROOT/single-flight.out")"
  [ ! -s "$TMP_ROOT/single-flight.out" ] || fail "a recovered probe printed: $(cat "$TMP_ROOT/single-flight.out")"
  unset FM_WEDGE_ALARM_LOG FM_OUTAGE_PROBE_BASE_SECS
  pass "the recovery probe is single-flight and exits quietly once a Stop proves recovery"
}

test_idle_home_records_and_alerts_without_probing() {
  local dir rc out
  dir=$(make_primary_dir "$TMP_ROOT/idle")
  export FM_WEDGE_ALARM_LOG="$TMP_ROOT/idle.log"
  export FM_OUTAGE_PROBE_BASE_SECS=30
  rc=0
  out=$(run_hook "$dir" "$(payload billing_error)") || rc=$?
  expect_code 0 "$rc" "an idle home must not probe: $out"
  grep -q 'error=billing_error' "$dir/state/.model-outage" || fail "an idle home must still record the outage"
  [ "$(wc -l < "$TMP_ROOT/idle.log")" -eq 1 ] || fail "an idle home must still alert once"
  unset FM_WEDGE_ALARM_LOG FM_OUTAGE_PROBE_BASE_SECS
  pass "an idle home records and alerts on a model error without spending a probe"
}

test_secondmate_reports_to_parent_instead_of_alerting() {
  local parent local_sm remote_sm log rc
  parent="$TMP_ROOT/parent-home"
  mkdir -p "$parent/state"
  log="$TMP_ROOT/secondmate.log"
  export FM_WEDGE_ALARM_LOG="$log"
  : > "$log"

  local_sm=$(make_secondmate_dir "$TMP_ROOT/sm-local" local "$parent")
  rc=0
  run_hook "$local_sm" "$(payload rate_limit)" >/dev/null || rc=$?
  expect_code 0 "$rc" "an idle second mate must not probe"
  grep -qx 'blocked \[key=model-outage\]: second mate sm-outage-1 stopped on a model API error (rate_limit); it retries on its own and reports recovery here' \
    "$parent/state/sm-outage-1.status" \
    || fail "a local second mate must raise a keyed blocker on its parent channel: $(cat "$parent/state/sm-outage-1.status" 2>/dev/null)"
  run_hook "$local_sm" "$(payload rate_limit)" >/dev/null || true
  [ "$(grep -c 'model-outage' "$parent/state/sm-outage-1.status")" -eq 1 ] \
    || fail "a continuing outage must not repeat the parent blocker"

  remote_sm=$(make_secondmate_dir "$TMP_ROOT/sm-remote" remote)
  run_hook "$remote_sm" "$(payload server_error)" >/dev/null || true
  grep -q '^blocked \[key=model-outage\]: second mate sm-outage-1 stopped on a model API error (server_error)' \
    "$remote_sm/state/parent-replies.status" \
    || fail "a remote second mate must append to its parent relay log"
  printf 'blocked [key=model-error]: model API error (rate_limit) ended the turn; steer\n' > "$local_sm/state/w5.status"
  evaluate_alarm "$local_sm"
  [ ! -s "$log" ] || fail "a second mate must never raise a local alert: $(cat "$log")"
  unset FM_WEDGE_ALARM_LOG
  pass "a second mate reports its outage on the parent channel and never alerts locally"
}

# Run the summary alarm's evaluation in <home>, as the watcher's check cadence
# and the hooks do.
evaluate_alarm() {  # <home>
  FM_HOME="$1" bash -c '. "$1/bin/fm-outage-lib.sh"; fm_outage_alarm_evaluate "$2" "$2/state"' _ "$ROOT" "$1"
}

# Move the alarm's last post 30 minutes and one second into the past, as if the
# minimum gap had elapsed since it posted.
age_past_gap() {  # <home>
  local f="$1/state/.model-outage-alarm" line at
  IFS= read -r line < "$f" || fail "no summary alarm state to age in $1"
  at=${line##* at=}
  printf '%s at=%s\n' "${line% at=*}" "$((at - 1801))" > "$f"
}

alert_count() {  # <log>
  wc -l < "$1" | tr -d ' '
}

test_summary_alarm_posts_once_per_transition_across_sources() {
  local home log
  home="$TMP_ROOT/summary"
  mkdir -p "$home/state"
  log="$TMP_ROOT/summary.log"
  : > "$log"
  export FM_WEDGE_ALARM_LOG="$log"
  printf 'working: build\nblocked [key=model-error]: model API error (rate_limit) ended the turn; steer the worker to continue once the model answers again\n' > "$home/state/w1.status"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 1 ] || fail "the first open outage must post one alert: $(cat "$log")"
  grep -q $'^osascript\tModel API errors stopped: worker w1 (rate_limit)\\. .*\tfirstmate: model outage$' "$log" \
    || fail "the outage alert must name the open source and its class: $(cat "$log")"

  printf 'blocked [key=model-outage]: second mate sm-a stopped on a model API error (overloaded); it retries on its own and reports recovery here\n' > "$home/state/sm-a.status"
  age_past_gap "$home"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 1 ] || fail "a second source opening while one is open must not post: $(cat "$log")"

  printf 'resolved [key=model-error]: the model answered again\n' >> "$home/state/w1.status"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 1 ] || fail "closing one source while another stays open must not post: $(cat "$log")"

  printf 'captain-held [key=model-outage]: parked until the plan renews\n' >> "$home/state/sm-a.status"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 1 ] || fail "a captain-held line must leave its source open: $(cat "$log")"

  printf 'resolved [key=model-outage]: answered: carry on once the model answers\n' >> "$home/state/sm-a.status"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 2 ] || fail "closing the last open source must post one recovery alert: $(cat "$log")"
  sed -n 2p "$log" | grep -q $'^osascript\tEvery model outage has cleared and supervision has resumed\\.\tfirstmate: model answering again$' \
    || fail "the second alert must be the recovery notice: $(cat "$log")"
  age_past_gap "$home"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 2 ] || fail "a cleared alarm must stay quiet: $(cat "$log")"
  unset FM_WEDGE_ALARM_LOG
  pass "the summary alarm posts once when an outage opens and once when every source closes, and a captain hold keeps a source open"
}

test_summary_alarm_keeps_a_minimum_gap() {
  local home log
  home="$TMP_ROOT/gap"
  mkdir -p "$home/state"
  log="$TMP_ROOT/gap.log"
  : > "$log"
  export FM_WEDGE_ALARM_LOG="$log"
  FM_HOME="$home" bash -c '. "$1/bin/fm-outage-lib.sh"; fm_outage_primary_failed "$2" "$2/state" overloaded >/dev/null' _ "$ROOT" "$home"
  [ "$(alert_count "$log")" -eq 1 ] || fail "the primary's first failure must post the outage alert: $(cat "$log")"
  grep -q $'\tModel API errors stopped: firstmate (overloaded)\\. ' "$log" \
    || fail "the outage alert must name the primary and its class: $(cat "$log")"

  FM_HOME="$home" bash -c '. "$1/bin/fm-outage-lib.sh"; fm_outage_recover "$2" "$2/state"' _ "$ROOT" "$home" \
    || fail "recovery found no outage record"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 1 ] || fail "a recovery inside the minimum gap must wait: $(cat "$log")"
  age_past_gap "$home"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 2 ] || fail "the pending recovery must post at the first evaluation after the gap: $(cat "$log")"
  sed -n 2p "$log" | grep -q $'\tfirstmate: model answering again$' \
    || fail "the pending alert must be the recovery notice: $(cat "$log")"

  printf 'blocked [key=model-error]: model API error (rate_limit) ended the turn; steer\n' > "$home/state/w2.status"
  evaluate_alarm "$home"
  printf 'resolved [key=model-error]: answered: continue\n' >> "$home/state/w2.status"
  evaluate_alarm "$home"
  age_past_gap "$home"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 2 ] || fail "an outage that opens and closes inside the gap must post nothing: $(cat "$log")"

  printf 'blocked [key=model-error]: model API error (rate_limit) ended the turn; steer\n' >> "$home/state/w2.status"
  printf 'blocked [key=model-outage-w9]: worker w9 in second mate sm-b: model API error (overloaded) ended the turn\n' > "$home/state/sm-b.status"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 3 ] || fail "an outage after the gap must post at once: $(cat "$log")"
  sed -n 3p "$log" | grep -q $'\tModel API errors stopped: worker w2 (rate_limit), worker w9 of second mate sm-b (overloaded)\\. ' \
    || fail "the outage alert must list every open source: $(cat "$log")"
  unset FM_WEDGE_ALARM_LOG
  pass "the summary alarm keeps 30 minutes between posts, posts a pending change after the gap, and drops a flip back inside it"
}

# A primary record that ages out was never seen to recover, so a clear that
# rests on it must not claim the model answers again; a record that had
# already finished before the alarm opened does not count.
test_summary_alarm_aged_out_record_posts_unknown_status() {
  local home log old stale
  home="$TMP_ROOT/aged-out"
  mkdir -p "$home/state"
  log="$TMP_ROOT/aged-out.log"
  : > "$log"
  export FM_WEDGE_ALARM_LOG="$log"
  old=$(( $(date +%s) - 20000 ))
  printf 'v1 error=rate_limit since=%s last=%s count=2\n' "$old" "$old" > "$home/state/.model-outage"
  printf 'blocked [key=model-error]: model API error (rate_limit) ended the turn; steer\n' > "$home/state/w1.status"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 1 ] || fail "a worker outage must post the outage alert: $(cat "$log")"
  grep -q 'firstmate (' "$log" && fail "a finished primary record must not count as an open source: $(cat "$log")"
  printf 'resolved [key=model-error]: the model answered again\n' >> "$home/state/w1.status"
  age_past_gap "$home"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 2 ] || fail "the worker's recovery must post: $(cat "$log")"
  sed -n 2p "$log" | grep -q $'\tfirstmate: model answering again$' \
    || fail "a record that finished before the outage opened must not make its clear unknown: $(cat "$log")"

  age_past_gap "$home"
  FM_HOME="$home" bash -c '. "$1/bin/fm-outage-lib.sh"; fm_outage_primary_failed "$2" "$2/state" overloaded >/dev/null' _ "$ROOT" "$home"
  [ "$(alert_count "$log")" -eq 3 ] || fail "the primary's new outage must post: $(cat "$log")"
  stale=$(( $(date +%s) - 7201 ))
  printf 'v1 error=overloaded since=%s last=%s count=1\n' "$stale" "$stale" > "$home/state/.model-outage"
  age_past_gap "$home"
  evaluate_alarm "$home"
  [ "$(alert_count "$log")" -eq 4 ] || fail "a clear after the primary record aged out must post once: $(cat "$log")"
  [ "$(sed -n 4p "$log")" = $'osascript\tNo model recovery confirmed for 2 hours; check firstmate.\tfirstmate: model outage status unknown' ] \
    || fail "an aged-out primary record must post the unknown-status notice, not a recovery: $(cat "$log")"
  unset FM_WEDGE_ALARM_LOG
  pass "a clear that rests on an aged-out primary record posts an unknown-status notice instead of a recovery"
}

# A record whose last failure is older than twice the probe cap outlived its
# outage (the home moved off Claude, or its session died). The next failure is
# a new episode: it alerts, reports to the parent, and probes at the base wait.
test_finished_record_starts_a_fresh_episode() {
  local dir parent sm log out rc start elapsed old since
  dir=$(make_primary_dir "$TMP_ROOT/finished")
  with_work "$dir"
  log="$TMP_ROOT/finished.log"
  : > "$log"
  export FM_WEDGE_ALARM_LOG="$log"
  export FM_OUTAGE_PROBE_BASE_SECS=1 FM_OUTAGE_PROBE_MAX_SECS=30
  old=$(( $(date +%s) - 3600 ))
  printf 'v1 error=rate_limit since=%s last=%s count=7\n' "$old" "$old" > "$dir/state/.model-outage"
  FM_HOME="$dir" bash -c '. "$1/bin/fm-outage-lib.sh"; fm_outage_active "$1/state"' _ "$dir" \
    && fail "a finished outage record must not read as an active outage"

  rc=0
  start=$SECONDS
  out=$(run_hook "$dir" "$(payload rate_limit)") || rc=$?
  elapsed=$((SECONDS - start))
  expect_code 2 "$rc" "a new episode with supervision need must probe: $out"
  assert_contains "$out" "failure 1 of this outage" "a new episode must restart the failure count"
  [ "$elapsed" -lt 10 ] || fail "a new episode's first probe must wait the base backoff, waited ${elapsed}s"
  grep -q 'count=1$' "$dir/state/.model-outage" || fail "a new episode must restart at count=1: $(cat "$dir/state/.model-outage")"
  since=$(sed -n 's/.* since=\([0-9]*\) .*/\1/p' "$dir/state/.model-outage")
  [ "${since:-0}" -gt "$old" ] || fail "a new episode must restart its since: $(cat "$dir/state/.model-outage")"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "a new episode must raise the outage alarm: $(cat "$log")"
  FM_HOME="$dir" bash -c '. "$1/bin/fm-outage-lib.sh"; fm_outage_active "$1/state"' _ "$dir" \
    || fail "a just-recorded failure must read as an active outage"

  parent="$TMP_ROOT/finished-parent"
  mkdir -p "$parent/state"
  sm=$(make_secondmate_dir "$TMP_ROOT/finished-sm" local "$parent")
  printf 'v1 error=rate_limit since=%s last=%s count=4\n' "$old" "$old" > "$sm/state/.model-outage"
  run_hook "$sm" "$(payload rate_limit)" >/dev/null || true
  grep -q '^blocked \[key=model-outage\]: second mate sm-outage-1 stopped on a model API error (rate_limit)' \
    "$parent/state/sm-outage-1.status" 2>/dev/null \
    || fail "a second mate's new episode must raise its parent blocker again"
  unset FM_WEDGE_ALARM_LOG FM_OUTAGE_PROBE_BASE_SECS FM_OUTAGE_PROBE_MAX_SECS
  pass "a finished outage record reads as inactive, and the next failure starts a new episode"
}

# Run the watcher's outage scan in <home> over the given changed files.
scan_home() {  # <home> <file>...
  local home=$1
  shift
  FM_HOME="$home" bash -c '. "$1/bin/fm-outage-lib.sh"; h=$2; shift 2; fm_outage_signal_scan "$h" "$h/state" "$@"' \
    _ "$ROOT" "$home" "$@"
}

# The watcher hands every changed status file to fm_outage_signal_scan.
test_signal_scan_evaluates_in_main_home_and_forwards_from_secondmate() {
  local main sm parent log
  log="$TMP_ROOT/scan.log"
  : > "$log"
  export FM_WEDGE_ALARM_LOG="$log"
  main="$TMP_ROOT/scan-main"
  mkdir -p "$main/state"
  printf 'working: x\nblocked [key=model-error]: model API error (rate_limit) ended the turn; steer\n' > "$main/state/w1.status"
  printf 'done: PR ready\n' > "$main/state/w2.status"
  scan_home "$main" "$main/state/w1.status" "$main/state/w2.status" "$main/state/w1.turn-ended"
  scan_home "$main" "$main/state/w1.status"
  [ "$(alert_count "$log")" -eq 1 ] || fail "the main home must post one outage alert for a worker model error: $(cat "$log")"
  grep -q $'\tModel API errors stopped: worker w1 (rate_limit)\\. ' "$log" || fail "worker alert missing: $(cat "$log")"
  printf 'resolved [key=model-error]: the model answered again\n' >> "$main/state/w1.status"
  age_past_gap "$main"
  scan_home "$main" "$main/state/w1.status"
  [ "$(alert_count "$log")" -eq 2 ] || fail "the scan of the worker's resolved line must post the recovery: $(cat "$log")"
  sed -n 2p "$log" | grep -q $'\tfirstmate: model answering again$' || fail "the second alert must be the recovery notice: $(cat "$log")"
  unset FM_WEDGE_ALARM_LOG

  parent="$TMP_ROOT/scan-parent"
  mkdir -p "$parent/state"
  sm=$(make_secondmate_dir "$TMP_ROOT/scan-sm" local "$parent")
  printf 'blocked [key=model-error]: model API error (overloaded) ended the turn; steer\n' > "$sm/state/w9.status"
  : > "$log"
  FM_WEDGE_ALARM_LOG="$log" FM_HOME="$sm" bash -c '
    . "$1/bin/fm-outage-lib.sh"
    fm_outage_signal_scan "$2" "$2/state" "$2/state/w9.status"
    printf "resolved [key=model-error]: the model answered again\n" >> "$2/state/w9.status"
    fm_outage_signal_scan "$2" "$2/state" "$2/state/w9.status"
  ' _ "$ROOT" "$sm"
  [ ! -s "$log" ] || fail "a second mate home must not alert locally: $(cat "$log")"
  grep -q '^blocked \[key=model-outage-w9\]: worker w9 in second mate sm-outage-1: model API error (overloaded)' "$parent/state/sm-outage-1.status" \
    || fail "a second mate must forward its worker's model error to the parent: $(cat "$parent/state/sm-outage-1.status" 2>/dev/null)"
  grep -q '^resolved \[key=model-outage-w9\]: worker w9 in second mate sm-outage-1' "$parent/state/sm-outage-1.status" \
    || fail "a second mate must forward its worker's recovery to the parent"
  pass "the watcher scan updates the summary alarm in the main home and forwards worker model errors from a second mate"
}

# Run the watcher's scheduled outage check in <home>.
check_home() {  # <home>
  FM_HOME="$1" bash -c '. "$1/bin/fm-outage-lib.sh"; fm_outage_check "$2" "$2/state"' _ "$ROOT" "$1"
}

# A second mate's forwarded worker source must close however the worker stops
# being blocked, or it would pin the parent's summary alarm open for good.
test_secondmate_closes_forwarded_worker_sources() {
  local parent sm channel log w
  parent="$TMP_ROOT/fwd-parent"
  mkdir -p "$parent/state"
  sm=$(make_secondmate_dir "$TMP_ROOT/fwd-sm" local "$parent")
  channel="$parent/state/sm-outage-1.status"
  log="$TMP_ROOT/fwd.log"
  : > "$log"
  export FM_WEDGE_ALARM_LOG="$log"
  for w in w1 w2 w3; do
    printf 'working: build\nblocked [key=model-error]: model API error (rate_limit) ended the turn; steer\n' > "$sm/state/$w.status"
  done
  scan_home "$sm" "$sm/state/w1.status" "$sm/state/w2.status" "$sm/state/w3.status"
  scan_home "$sm" "$sm/state/w1.status"
  check_home "$sm"
  [ "$(grep -c '^blocked \[key=model-outage-w1\]:' "$channel")" -eq 1 ] \
    || fail "a still-blocked worker must reach the parent exactly once: $(cat "$channel")"
  [ "$(grep -c '^blocked \[key=model-outage-' "$channel")" -eq 3 ] || fail "every blocked worker must reach the parent: $(cat "$channel")"
  [ ! -s "$log" ] || fail "a second mate home must not alert locally: $(cat "$log")"
  evaluate_alarm "$parent"
  [ "$(alert_count "$log")" -eq 1 ] || fail "the parent must count forwarded workers as open: $(cat "$log")"

  rm -f "$sm/state/w1.status"
  printf 'resolved [key=model-error]: the model answered again\nworking: continuing the build\n' >> "$sm/state/w2.status"
  printf 'captain-held [key=model-error]: tracked by hold-1\n' >> "$sm/state/w3.status"
  scan_home "$sm" "$sm/state/w2.status"
  grep -qx 'resolved \[key=model-outage-w2\]: worker w2 in second mate sm-outage-1: the model answered again' "$channel" \
    || fail "a resolved line followed by another status line must still close the parent key: $(cat "$channel")"
  check_home "$sm"
  grep -qx 'resolved \[key=model-outage-w1\]: worker w1 in second mate sm-outage-1: its status log is gone' "$channel" \
    || fail "a worker torn down while blocked must close its parent key on the scheduled check: $(cat "$channel")"
  grep -qx 'resolved \[key=model-outage-w3\]: worker w3 in second mate sm-outage-1: no longer blocked on a model error (captain-held)' "$channel" \
    || fail "a captain-held close in the second mate must close its parent key: $(cat "$channel")"
  check_home "$sm"
  [ "$(grep -c '^resolved ' "$channel")" -eq 3 ] || fail "each closed worker must resolve its parent key once: $(cat "$channel")"
  age_past_gap "$parent"
  evaluate_alarm "$parent"
  [ "$(alert_count "$log")" -eq 2 ] || fail "the parent alarm must clear once every forwarded worker closes: $(cat "$log")"
  sed -n 2p "$log" | grep -q $'\tfirstmate: model answering again$' || fail "the parent's clear must be the recovery notice: $(cat "$log")"

  printf 'blocked [key=model-error]: model API error (overloaded) ended the turn; steer\n' >> "$sm/state/w2.status"
  scan_home "$sm" "$sm/state/w2.status"
  [ "$(grep -c '^blocked \[key=model-outage-w2\]:' "$channel")" -eq 2 ] \
    || fail "a worker that fails again must be forwarded again: $(cat "$channel")"
  unset FM_WEDGE_ALARM_LOG
  pass "a second mate closes a forwarded worker key after a teardown, a later status line, or a captain-held close"
}

test_linked_worktree_and_foreign_lock_stay_inert
test_primary_failure_records_alerts_once_and_probes_with_backoff
test_probe_is_single_flight_and_yields_to_recovery
test_idle_home_records_and_alerts_without_probing
test_secondmate_reports_to_parent_instead_of_alerting
test_summary_alarm_posts_once_per_transition_across_sources
test_summary_alarm_keeps_a_minimum_gap
test_summary_alarm_aged_out_record_posts_unknown_status
test_finished_record_starts_a_fresh_episode
test_signal_scan_evaluates_in_main_home_and_forwards_from_secondmate
test_secondmate_closes_forwarded_worker_sources

echo "all fm-claude-stop-failure tests passed"
