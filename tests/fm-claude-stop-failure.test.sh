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
  grep -q $'^osascript\t.*model API error (rate_limit).*\tfirstmate: model outage$' "$log" \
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
  [ ! -s "$log" ] || fail "a second mate must never raise a local alert: $(cat "$log")"
  unset FM_WEDGE_ALARM_LOG
  pass "a second mate reports its outage on the parent channel and never alerts locally"
}

test_alarm_rate_limit_survives_recovery() {
  local state log
  state="$TMP_ROOT/ratelimit/state"
  mkdir -p "$state"
  log="$TMP_ROOT/ratelimit.log"
  FM_WEDGE_ALARM_LOG="$log" FM_HOME="$TMP_ROOT/ratelimit" bash -c '
    . "$1/bin/fm-outage-lib.sh"
    fm_outage_alarm "$2" "one" primary
    fm_outage_alarm "$2" "two" status-sm-a
    fm_outage_alarm_recovered "$2" "back-sm-a" status-sm-a
    fm_outage_alarm_recovered "$2" "back" primary
    fm_outage_alarm_recovered "$2" "back-again" primary
    fm_outage_alarm "$2" "three" primary
    fm_outage_alarm_recovered "$2" "back-three" primary
    FM_OUTAGE_ALARM_INTERVAL_SECS=0 fm_outage_alarm "$2" "four" primary
  ' _ "$ROOT" "$state"
  [ "$(cut -f2 "$log" | tr '\n' ' ')" = "one back four " ] \
    || fail "outage alerts must stay rate-limited across a recovery, and only a posted alert owes a recovery: $(cat "$log")"
  grep -q $'\tback\tfirstmate: model answering again$' "$log" || fail "the recovery alert lacks its title"
  pass "outage alerts stay rate-limited across recoveries, and a recovery alert fires once, only for a posted outage alert"
}

# The incident ordering: a worker's model-error alert fills the rate-limit
# window, then the primary's own turns fail. The primary's alert stays owed
# while the window holds, a failing probe after the window posts it, and the
# recovery notice then pairs with it.
test_suppressed_primary_alert_stays_owed_until_it_posts() {
  local dir log rc out
  dir=$(make_primary_dir "$TMP_ROOT/owed")
  with_work "$dir"
  log="$TMP_ROOT/owed.log"
  : > "$log"
  export FM_WEDGE_ALARM_LOG="$log"
  export FM_OUTAGE_PROBE_BASE_SECS=1 FM_OUTAGE_PROBE_MAX_SECS=60
  printf 'blocked [key=model-error]: model API error (rate_limit) ended the turn; steer\n' > "$dir/state/w1.status"
  FM_HOME="$dir" bash -c '. "$1/bin/fm-outage-lib.sh"; fm_outage_signal_scan "$1" "$1/state" "$1/state/w1.status"' _ "$dir"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "the worker's model error must alert first: $(cat "$log")"

  rc=0
  out=$(run_hook "$dir" "$(payload rate_limit)") || rc=$?
  expect_code 2 "$rc" "the primary's first failure must still probe: $out"
  rc=0
  out=$(run_hook "$dir" "$(payload rate_limit)") || rc=$?
  expect_code 2 "$rc" "a failing probe must schedule the next probe: $out"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "the primary's alert must respect the rate-limit window: $(cat "$log")"

  printf '%s\n' "$(( $(date +%s) - 1801 ))" > "$dir/state/.model-outage-alarm"
  rc=0
  out=$(run_hook "$dir" "$(payload rate_limit)") || rc=$?
  expect_code 2 "$rc" "a failing probe after the window must still probe: $out"
  [ "$(wc -l < "$log")" -eq 2 ] || fail "a failing probe after the window must post the owed outage alert: $(cat "$log")"
  sed -n 2p "$log" | grep -q $'^osascript\tfirstmate stopped on a model API error (rate_limit).*\tfirstmate: model outage$' \
    || fail "the owed alert must be the primary's outage alert: $(cat "$log")"

  printf '%s\n' "$(( $(date +%s) - 1801 ))" > "$dir/state/.model-outage-alarm"
  rc=0
  out=$(run_hook "$dir" "$(payload rate_limit)") || rc=$?
  expect_code 2 "$rc" "a failing probe after a posted alert must still probe: $out"
  [ "$(wc -l < "$log")" -eq 2 ] || fail "a posted episode alert must not repeat in a later window: $(cat "$log")"

  FM_HOME="$dir" bash -c '. "$1/bin/fm-outage-lib.sh"; fm_outage_recover "$1" "$1/state"' _ "$dir" \
    || fail "recovery found no outage record"
  [ "$(wc -l < "$log")" -eq 3 ] || fail "recovery must post the notice paired with the owed alert: $(cat "$log")"
  sed -n 3p "$log" | grep -q $'\tfirstmate: model answering again$' \
    || fail "the last alert must be the recovery notice: $(cat "$log")"
  unset FM_WEDGE_ALARM_LOG FM_OUTAGE_PROBE_BASE_SECS FM_OUTAGE_PROBE_MAX_SECS
  pass "a primary outage alert the rate limit suppressed stays owed, posts on a later failure, and pairs with recovery"
}

# A model that fails, answers, and fails again must not post an alert pair per
# cycle: the 30-minute limit covers the whole flapping run.
test_flapping_model_posts_one_alert_pair() {
  local dir log rc n
  dir=$(make_primary_dir "$TMP_ROOT/flapping")
  log="$TMP_ROOT/flapping.log"
  : > "$log"
  export FM_WEDGE_ALARM_LOG="$log"
  for n in 1 2 3; do
    rc=0
    run_hook "$dir" "$(payload overloaded)" >/dev/null || rc=$?
    expect_code 0 "$rc" "failure $n in an idle home must not probe"
    FM_HOME="$dir" bash -c '. "$1/bin/fm-outage-lib.sh"; fm_outage_recover "$1" "$1/state"' _ "$dir" \
      || fail "recovery $n found no outage record"
  done
  [ "$(wc -l < "$log")" -eq 2 ] || fail "a flapping model must post one outage and one recovery alert: $(cat "$log")"
  [ "$(cut -f3 "$log" | tr '\n' '|')" = 'firstmate: model outage|firstmate: model answering again|' ] \
    || fail "the alert pair is out of order: $(cat "$log")"
  unset FM_WEDGE_ALARM_LOG
  pass "a flapping model posts one outage and recovery alert pair per rate-limit window"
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
  [ "$(wc -l < "$log")" -eq 1 ] || fail "a new episode must raise its outage alert again: $(cat "$log")"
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
test_signal_scan_alerts_in_main_home_and_forwards_from_secondmate() {
  local main sm parent log
  log="$TMP_ROOT/scan.log"
  : > "$log"
  main="$TMP_ROOT/scan-main"
  mkdir -p "$main/state"
  printf 'working: x\nblocked [key=model-error]: model API error (rate_limit) ended the turn; steer\n' > "$main/state/w1.status"
  printf 'blocked [key=model-outage]: second mate sm-x stopped on a model API error (rate_limit); it retries\n' > "$main/state/sm-x.status"
  printf 'done: PR ready\n' > "$main/state/w2.status"
  FM_WEDGE_ALARM_LOG="$log" FM_HOME="$main" bash -c '
    . "$1/bin/fm-outage-lib.sh"
    fm_outage_signal_scan "$2" "$2/state" "$2/state/w1.status" "$2/state/w2.status" "$2/state/w1.turn-ended"
    rm -f "$2/state/.model-outage-alarm"
    fm_outage_signal_scan "$2" "$2/state" "$2/state/sm-x.status"
    printf "resolved [key=model-outage]: second mate sm-x answers again\n" >> "$2/state/sm-x.status"
    fm_outage_signal_scan "$2" "$2/state" "$2/state/sm-x.status"
  ' _ "$ROOT" "$main"
  [ "$(wc -l < "$log")" -eq 3 ] || fail "the main home must alert once per posted outage and its recovery: $(cat "$log")"
  grep -q $'\tworker w1: model API error (rate_limit)' "$log" || fail "worker alert missing: $(cat "$log")"
  grep -q $'\tsecond mate sm-x stopped on a model API error' "$log" || fail "child second mate alert missing: $(cat "$log")"
  grep -q $'\tsecond mate sm-x answers again\tfirstmate: model answering again$' "$log" \
    || fail "a child second mate's recovery must follow its posted outage alert: $(cat "$log")"

  # A child outage whose alert the rate limit suppressed stays owed: a later
  # scan of any changed file posts it once the window allows, it never repeats,
  # and the child's resolved line then posts the paired recovery.
  : > "$log"
  export FM_WEDGE_ALARM_LOG="$log"
  printf 'blocked [key=model-outage]: second mate sm-y stopped on a model API error (rate_limit)\n' > "$main/state/sm-y.status"
  printf '%s\n' "$(date +%s)" > "$main/state/.model-outage-alarm"
  scan_home "$main" "$main/state/sm-y.status"
  scan_home "$main" "$main/state/w2.status"
  [ ! -s "$log" ] || fail "a child outage alert must respect the rate-limit window: $(cat "$log")"
  printf '%s\n' "$(( $(date +%s) - 1801 ))" > "$main/state/.model-outage-alarm"
  scan_home "$main" "$main/state/w2.status"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "a later scan after the window must post the owed child alert: $(cat "$log")"
  grep -q $'\tsecond mate sm-y stopped on a model API error (rate_limit)\tfirstmate: model outage$' "$log" \
    || fail "the owed alert must be the child's outage alert: $(cat "$log")"
  printf '%s\n' "$(( $(date +%s) - 1801 ))" > "$main/state/.model-outage-alarm"
  scan_home "$main" "$main/state/w2.status"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "a posted child alert must not repeat while its outage holds: $(cat "$log")"
  printf 'resolved [key=model-outage]: second mate sm-y answers again\n' >> "$main/state/sm-y.status"
  scan_home "$main" "$main/state/sm-y.status"
  [ "$(wc -l < "$log")" -eq 2 ] || fail "the child's recovery must post the notice paired with its owed alert: $(cat "$log")"
  sed -n 2p "$log" | grep -q $'\tsecond mate sm-y answers again\tfirstmate: model answering again$' \
    || fail "the last alert must be the child's recovery notice: $(cat "$log")"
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
  pass "the watcher scan alerts in the main home, keeps a suppressed child second mate alert owed, and forwards worker model errors from a second mate"
}

test_linked_worktree_and_foreign_lock_stay_inert
test_primary_failure_records_alerts_once_and_probes_with_backoff
test_probe_is_single_flight_and_yields_to_recovery
test_idle_home_records_and_alerts_without_probing
test_secondmate_reports_to_parent_instead_of_alerting
test_alarm_rate_limit_survives_recovery
test_suppressed_primary_alert_stays_owed_until_it_posts
test_flapping_model_posts_one_alert_pair
test_finished_record_starts_a_fresh_episode
test_signal_scan_alerts_in_main_home_and_forwards_from_secondmate

echo "all fm-claude-stop-failure tests passed"
