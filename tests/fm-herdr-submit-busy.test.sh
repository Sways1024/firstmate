#!/usr/bin/env bash
# tests/fm-herdr-submit-busy.test.sh - Herdr busy-queued Enter.
#
# An agent that is mid-turn (Claude Code, OpenCode) accepts Enter as "send when
# this turn ends" but keeps the typed text in its composer until then. Herdr's
# submit check used to read that as a swallowed Enter, so fm-send exited 1 for
# a message the agent did receive, inviting a duplicate resend and leaving a
# --resolve-key decision open. This mirrors tests/fm-tmux-submit-busy.test.sh
# for the Herdr adapter and drives the real fm-send executable over a stateful
# fake `herdr` CLI:
#   - adapter: busy + text left -> queued; idle + text left -> pending;
#     busy + composer cleared -> empty; idle + cleared -> empty; unknown busy
#     state + text left -> pending; blocked (a dialog) + text left -> pending.
#   - Pi: a working Pi steer -> queued, but not when Pi was blocked before the
#     Enter or the Enter key send failed; an idle Pi steer is unchanged; `/quit`
#     -> empty only when the agent left a resting shell, never queued, and no
#     further Enter once the agent has left the pane.
#   - fm-send: a queued send exits 0, prints a `queued:` line, and closes a
#     --resolve-key decision; the task's semantic busy source also proves a
#     queue when native state reads idle, but never when it reads blocked; an
#     idle target stays a failure that closes nothing; a remote host's queued
#     outcome crosses the transport.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/herdr-test-safety.sh
. "$(dirname "${BASH_SOURCE[0]}")/herdr-test-safety.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the herdr adapter)"; exit 0; }
herdr_forget_inherited_pane

SEND="$ROOT/bin/fm-send.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
BUSY_EVENT="$ROOT/bin/fm-busy-event.sh"
TMP_ROOT=$(fm_test_tmproot fm-herdr-submit-busy)
export FM_BACKEND_HERDR_SUBMIT_MIN_SLEEP=0
export FM_BACKEND_HERDR_SUBMIT_POLLS=1

PENDING_ROW='  ╭────────────────────────╮\n  │ ❯ hello captain        │\n  ╰──────── Composer ─────╯\n'
EMPTY_ROW='  ╭────────────────────────╮\n  │ ❯                      │\n  ╰──────── Composer ─────╯\n'

# make_fake_herdr <dir>: a stateful `herdr` stub. The composer lives in
# $FM_FAKE_COMPOSER and is what `pane read` returns. `pane send-keys <p> enter`
# clears it unless $FM_FAKE_KEEP_TEXT=1 (the busy agent keeps queued text
# visible), and fails without effect when $FM_FAKE_ENTER_FAIL=1. `agent get`
# reports $FM_FAKE_AGENT_BEFORE until the first Enter and $FM_FAKE_AGENT_AFTER
# for the first read after it, then $FM_FAKE_AGENT_LATER (default: the after
# value); the value `fail` makes the read exit 1.
make_fake_herdr() {  # <dir> -> echoes fakebin dir
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "${FM_HERDR_LOG:?}"
entered="${FM_FAKE_COMPOSER:?}.entered"
case "${1:-} ${2:-}" in
  "status --json") printf '{"client":{"version":"0.8.0","protocol":19},"server":{"running":true}}\n' ;;
  "pane get") printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "${3:-}" ;;
  "pane send-text") : ;;
  "pane send-keys")
    [ "${FM_FAKE_ENTER_FAIL:-0}" = 1 ] && exit 1
    if [ "${4:-}" = enter ]; then
      touch "$entered"
      [ "${FM_FAKE_KEEP_TEXT:-0}" = 1 ] || printf '%b' "$FM_FAKE_EMPTY_ROW" > "$FM_FAKE_COMPOSER"
    fi
    ;;
  "pane read") cat "$FM_FAKE_COMPOSER" ;;
  "agent get")
    if [ -e "$entered" ]; then
      printf '.' >> "$entered"
      s=${FM_FAKE_AGENT_AFTER:-idle}
      [ "$(wc -c < "$entered")" -le 1 ] || s=${FM_FAKE_AGENT_LATER:-$s}
    else
      s=${FM_FAKE_AGENT_BEFORE:-idle}
    fi
    [ "$s" = fail ] && exit 1
    if [ "$s" = gone ]; then
      printf '{"error":{"code":"agent_not_found","message":"no agent"}}\n'
      exit 1
    fi
    printf '{"result":{"agent":{"agent":"%s","agent_status":"%s"}}}\n' "${FM_FAKE_AGENT_NAME:-}" "$s"
    ;;
  "pane process-info")
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_process_group_id":4242,"foreground_processes":[{"pid":4242,"name":"zsh","argv0":"zsh"}]}}}\n' "${4:-}"
    ;;
esac
exit 0
SH
  chmod +x "$fb/herdr"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
  # The shell's operating-system state for the agent-exit proof, handed to the
  # adapter through FM_HERDR_PS_BIN: S (at rest) unless $FM_FAKE_SHELL_STAT
  # says otherwise.
  cat > "$fb/ps-stat" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FM_FAKE_SHELL_STAT:-Ss}"
SH
  chmod +x "$fb/ps-stat"
  cat > "$fb/fake-ssh" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf '%s\n' "$*" >> "$FM_SSH_LOG"
[ -z "${FM_FAKE_SSH_STDERR:-}" ] || printf '%s\n' "$FM_FAKE_SSH_STDERR" >&2
exit "${FM_FAKE_SSH_RC:-0}"
SH
  chmod +x "$fb/fake-ssh"
  printf '%s\n' "$fb"
}

# case_env <name>: fresh dir with fakebin and a composer holding typed text.
case_env() {  # <name> -> sets DIR FB
  DIR="$TMP_ROOT/$1"
  mkdir -p "$DIR"
  FB=$(make_fake_herdr "$DIR")
  : > "$DIR/herdr.log"
  printf '%b' "$PENDING_ROW" > "$DIR/composer"
}

# submit <before> <after> <keep-text>: run the adapter submit, echo its verdict.
submit() {
  PATH="$FB:$PATH" FM_HERDR_LOG="$DIR/herdr.log" FM_FAKE_COMPOSER="$DIR/composer" \
    FM_FAKE_EMPTY_ROW="$EMPTY_ROW" FM_FAKE_AGENT_BEFORE="$1" FM_FAKE_AGENT_AFTER="$2" FM_FAKE_KEEP_TEXT="$3" \
    bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_send_text_submit default:w1:p2 "hello captain" 3 0.01 0' "$ROOT"
}

enter_count() {
  grep -c 'pane send-keys w1:p2 enter' "$DIR/herdr.log" || true
}

test_busy_text_left_is_queued() {
  local out
  case_env busy-left
  out=$(submit working working 1)
  [ "$out" = queued ] || fail "busy agent + text left after Enter should be queued, got '$out'"
  [ "$(enter_count)" -eq 3 ] || fail "the full Enter retry budget should run before the queue fallback, sent $(enter_count)"
  pass "herdr submit: a working agent with text still in the composer reports queued"
}

test_idle_text_left_is_pending() {
  local out
  case_env idle-left
  out=$(submit idle idle 1)
  [ "$out" = pending ] || fail "idle agent + text left should stay pending, got '$out'"
  case_env busy-then-idle-left
  out=$(submit working idle 1)
  [ "$out" = pending ] || fail "an agent idle by the end with text left should stay pending, got '$out'"
  pass "herdr submit: an idle agent with text left in the composer is still a genuine failure"
}

test_busy_cleared_is_empty() {
  local out
  case_env busy-cleared
  out=$(submit working working 0)
  [ "$out" = empty ] || fail "busy agent + cleared composer should be empty, got '$out'"
  [ "$(enter_count)" -eq 1 ] || fail "a cleared composer needs one Enter, sent $(enter_count)"
  pass "herdr submit: a working agent whose composer clears reports empty"
}

test_idle_cleared_is_empty() {
  local out
  case_env idle-cleared
  out=$(submit idle working 0)
  [ "$out" = empty ] || fail "idle agent that starts a turn should be empty, got '$out'"
  case_env unread-cleared
  out=$(submit fail fail 0)
  [ "$out" = empty ] || fail "an unreadable native state with a cleared composer should be empty, got '$out'"
  pass "herdr submit: an idle agent whose Enter lands reports empty"
}

test_unknown_text_left_is_pending() {
  local out
  case_env unknown-left
  out=$(submit fail fail 1)
  [ "$out" = pending ] || fail "unknown busy state + text left should stay pending, got '$out'"
  case_env blocked-left
  out=$(submit blocked blocked 1)
  [ "$out" = pending ] || fail "a blocked agent (a dialog) + text left must not be queued, got '$out'"
  pass "herdr submit: an unknown or blocked agent with text left is still a failure"
}

# --- Pi ----------------------------------------------------------------------
# Pi has no prompt glyph: its composer sits between two separator rules and is
# classified only while native identity reads Pi idle, done, or blocked. A
# working Pi queues typed text plus Enter as a steering message, and `/quit`
# succeeds by removing the agent from the pane (agent get: agent_not_found)
# and leaving the pane's shell at rest.

PI_PENDING_ROW='  ──────────────────────────\n  hello captain\n  ──────────────────────────\n'
PI_EMPTY_ROW='  ──────────────────────────\n\n  ──────────────────────────\n'

# pi_submit <agent-name> <before> <after> <keep-text> <text>: run the adapter
# submit against a Pi-shaped pane, echo its verdict.
pi_submit() {
  printf '%b' "$PI_PENDING_ROW" > "$DIR/composer"
  PATH="$FB:$PATH" FM_HERDR_PS_BIN="$FB/ps-stat" FM_HERDR_LOG="$DIR/herdr.log" FM_FAKE_COMPOSER="$DIR/composer" \
    FM_FAKE_EMPTY_ROW="$PI_EMPTY_ROW" FM_FAKE_AGENT_NAME="$1" FM_FAKE_AGENT_BEFORE="$2" \
    FM_FAKE_AGENT_AFTER="$3" FM_FAKE_KEEP_TEXT="$4" \
    bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_send_text_submit default:w1:p2 "$1" 3 0.01 0' "$ROOT" "$5"
}

test_pi_working_steer_is_queued() {
  local out
  case_env pi-busy
  out=$(pi_submit pi working working 1 "hello captain")
  [ "$out" = queued ] || fail "a working Pi that took the text and Enter should be queued, got '$out'"
  [ "$(enter_count)" -eq 1 ] || fail "a working Pi needs one Enter, sent $(enter_count)"
  case_env pi-busy-noname
  out=$(pi_submit "" working working 1 "hello captain")
  [ "$out" = unknown ] || fail "a working pane whose identity is not Pi must stay unknown, got '$out'"
  pass "herdr submit: a working Pi steer reports queued, an unidentified working pane stays unknown"
}

test_pi_working_steer_needs_working_baseline_and_enter() {
  local out
  case_env pi-blocked-baseline
  out=$(pi_submit pi blocked working 0 "hello captain")
  [ "$out" = unknown ] || fail "a Pi blocked by a dialog before the Enter must not be queued, got '$out'"
  case_env pi-enter-failed
  out=$(FM_FAKE_ENTER_FAIL=1 pi_submit pi working working 1 "hello captain")
  [ "$out" = unknown ] || fail "a working Pi whose Enter key send failed must not be queued, got '$out'"
  pass "herdr submit: a Pi steer is queued only from a working baseline with a delivered Enter"
}

test_pi_idle_steer_unchanged() {
  local out
  case_env pi-idle-ok
  out=$(pi_submit pi idle working 0 "hello captain")
  [ "$out" = empty ] || fail "an idle Pi that starts a turn should be empty, got '$out'"
  case_env pi-idle-swallow
  out=$(pi_submit pi idle idle 1 "hello captain")
  [ "$out" = pending ] || fail "an idle Pi that keeps the text and never starts a turn should stay pending, got '$out'"
  [ "$(enter_count)" -eq 3 ] || fail "a swallowed Enter should use the full retry budget, sent $(enter_count)"
  pass "herdr submit: an idle Pi steer is empty when it lands and pending when swallowed"
}

test_pi_quit_with_agent_gone_is_empty() {
  local out
  case_env pi-quit
  out=$(pi_submit pi idle gone 0 /quit)
  [ "$out" = empty ] || fail "Pi /quit that left a resting shell should be empty, got '$out'"
  [ "$(enter_count)" -eq 1 ] || fail "a Pi that exited must get no further Enter, sent $(enter_count)"
  case_env pi-quit-swallow
  out=$(pi_submit pi idle idle 1 /quit)
  [ "$out" = pending ] || fail "a /quit that Pi never acted on should stay pending, got '$out'"
  case_env pi-quit-shell-busy
  out=$(FM_FAKE_SHELL_STAT=R pi_submit pi idle gone 0 /quit)
  [ "$out" = unknown ] || fail "an agent-less pane whose shell is not at rest must not prove the exit, got '$out'"
  case_env quit-not-pi
  out=$(pi_submit claude idle gone 0 /quit)
  [ "$out" = unknown ] || fail "/quit to a non-Pi agent keeps the generic verdict, got '$out'"
  pass "herdr submit: Pi /quit is confirmed by the agent leaving a resting shell, and only then"
}

test_pi_quit_is_never_queued() {
  local out
  case_env pi-quit-busy
  out=$(pi_submit pi working working 1 /quit)
  [ "$out" = unknown ] || fail "a /quit a working Pi has not acted on must not be queued, got '$out'"
  pass "herdr submit: Pi /quit without a proven exit is never reported as queued"
}

test_pi_quit_no_enter_after_agent_left() {
  local out
  case_env pi-quit-left-late
  out=$(FM_FAKE_SHELL_STAT=R FM_FAKE_AGENT_LATER=gone pi_submit pi idle idle 1 /quit)
  [ "$out" = unknown ] || fail "a /quit whose agent left without a resting shell should be unknown, got '$out'"
  [ "$(enter_count)" -eq 1 ] || fail "no further Enter may reach a pane whose agent has left, sent $(enter_count)"
  pass "herdr submit: Pi /quit sends no further Enter once the agent has left the pane"
}

# --- fm-send end to end -------------------------------------------------------

setup_home() {  # <name> <harness> -> echoes a home with a recorded Herdr task t1
  local home="$TMP_ROOT/home-$1"
  mkdir -p "$home/state"
  fm_write_meta "$home/state/t1.meta" "window=default:w1:p2" "backend=herdr" \
    "herdr_session=default" "herdr_pane_id=w1:p2" "kind=ship" "harness=$2"
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$home/state/t1.status"
  printf '%s\n' "$home"
}

run_send() {  # <home> <before> <after> <keep-text> <args...>; stderr -> $DIR/err
  local home=$1 before=$2 after=$3 keep=$4
  shift 4
  env PATH="$FB:$PATH" FM_HERDR_PS_BIN="$FB/ps-stat" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_SEND_SETTLE=0 \
    FM_HERDR_LOG="$DIR/herdr.log" FM_FAKE_COMPOSER="$DIR/composer" FM_FAKE_EMPTY_ROW="${SEND_EMPTY_ROW:-$EMPTY_ROW}" \
    FM_FAKE_AGENT_NAME="${SEND_AGENT_NAME:-}" FM_FAKE_AGENT_BEFORE="$before" FM_FAKE_AGENT_AFTER="$after" FM_FAKE_KEEP_TEXT="$keep" \
    "$SEND" "$@" </dev/null >/dev/null 2>"$DIR/err"
}

decision_open() {  # <home>
  FM_STATE_OVERRIDE="$1/state" "$DRAIN" 2>/dev/null | grep -F '[key=api-shape]' >/dev/null
}

test_fm_send_queued_closes_resolve_key() {
  local home rc
  case_env send-queued
  home=$(setup_home send-queued claude)
  run_send "$home" working working 1 t1 --resolve-key api-shape "go with REST"; rc=$?
  expect_code 0 "$rc" "a queued send is a delivery and must exit 0"$'\n'"$(cat "$DIR/err")"
  assert_grep 'queued: text reached default:w1:p2' "$DIR/err" "fm-send should say the text was queued behind a running turn"
  assert_no_grep 'not submitted' "$DIR/err" "a queued send must not report a failure"
  grep -F 'resolved [key=api-shape]: answered: go with REST' "$home/state/t1.status" >/dev/null \
    || fail "a queued answer should close its decision:"$'\n'"$(cat "$home/state/t1.status")"
  decision_open "$home" && fail "the answered decision still lists as open after a queued send"
  pass "fm-send: a queued Herdr send exits 0, says queued, and closes its --resolve-key decision"
}

test_fm_send_submitted_does_not_say_queued() {
  local home rc
  case_env send-submitted
  home=$(setup_home send-submitted claude)
  run_send "$home" idle working 0 t1 "hello"; rc=$?
  expect_code 0 "$rc" "an ordinary submit should succeed"
  assert_no_grep 'queued:' "$DIR/err" "an immediate submit must not be reported as queued"
  pass "fm-send: an immediate Herdr submit is not reported as queued"
}

test_fm_send_semantic_busy_proves_queue() {
  local home rc
  case_env send-semantic
  home=$(setup_home send-semantic claude)
  "$BUSY_EVENT" arm "$home/state" t1 --state busy --source claude-hook --event UserPromptSubmit >/dev/null \
    || fail "could not arm the semantic busy record"
  # Native state reads idle throughout, as during a long foreground tool call.
  run_send "$home" idle idle 1 t1 --resolve-key api-shape "go with REST"; rc=$?
  expect_code 0 "$rc" "a semantic-busy target with text left should be queued"$'\n'"$(cat "$DIR/err")"
  assert_grep 'queued: ' "$DIR/err" "the semantic-busy queue should be reported"
  decision_open "$home" && fail "the decision should close on a semantic-busy queued send"
  pass "fm-send: the task's semantic busy source proves a queue when native state reads idle"
}

test_fm_send_idle_text_left_fails_and_keeps_decision() {
  local home rc
  case_env send-idle
  home=$(setup_home send-idle claude)
  "$BUSY_EVENT" arm "$home/state" t1 --state idle --source claude-hook --event Stop >/dev/null \
    || fail "could not arm the semantic idle record"
  run_send "$home" idle idle 1 t1 --resolve-key api-shape "go with REST"; rc=$?
  [ "$rc" -ne 0 ] || fail "an idle target with text left must fail"
  assert_grep 'not submitted' "$DIR/err" "the idle failure should be reported as not submitted"
  assert_no_grep 'queued:' "$DIR/err" "an idle failure must not claim a queue"
  decision_open "$home" || fail "an unconfirmed send must leave the decision open"
  case_env send-unknown
  home=$(setup_home send-unknown claude)
  run_send "$home" fail fail 1 t1 --resolve-key api-shape "go with REST"; rc=$?
  [ "$rc" -ne 0 ] || fail "an unknown-state target with no busy record and text left must fail"
  decision_open "$home" || fail "an unknown-state failure must leave the decision open"
  pass "fm-send: an idle or unknown Herdr target with text left still fails and closes nothing"
}

test_fm_send_blocked_semantic_busy_fails_and_keeps_decision() {
  local home rc
  case_env send-blocked
  home=$(setup_home send-blocked claude)
  "$BUSY_EVENT" arm "$home/state" t1 --state busy --source claude-hook --event UserPromptSubmit >/dev/null \
    || fail "could not arm the semantic busy record"
  # A dialog is open throughout: native state reads blocked while the busy
  # record stays armed and the dialog row still reads as composer text.
  run_send "$home" blocked blocked 1 t1 --resolve-key api-shape "go with REST"; rc=$?
  [ "$rc" -ne 0 ] || fail "a blocked target with a busy record and text left must fail"$'\n'"$(cat "$DIR/err")"
  assert_no_grep 'queued:' "$DIR/err" "a blocked target must not be reported as queued"
  assert_grep 'not submitted' "$DIR/err" "the blocked failure should be reported as not submitted"
  decision_open "$home" || fail "a blocked-target failure must leave the decision open"
  pass "fm-send: a blocked Herdr target is never queued by its semantic busy record and closes nothing"
}

test_fm_send_pi_busy_and_quit() {
  local home rc
  case_env send-pi-busy
  printf '%b' "$PI_PENDING_ROW" > "$DIR/composer"
  home=$(setup_home send-pi-busy pi)
  SEND_AGENT_NAME=pi SEND_EMPTY_ROW=$PI_EMPTY_ROW
  run_send "$home" working working 1 t1 --resolve-key api-shape "go with REST"; rc=$?
  expect_code 0 "$rc" "a steer a working Pi queued must exit 0"$'\n'"$(cat "$DIR/err")"
  assert_grep 'queued: text reached default:w1:p2' "$DIR/err" "fm-send should say the Pi steer was queued"
  decision_open "$home" && fail "a queued Pi answer should close its decision"
  case_env send-pi-quit
  printf '%b' "$PI_PENDING_ROW" > "$DIR/composer"
  home=$(setup_home send-pi-quit pi)
  run_send "$home" idle gone 0 t1 /quit; rc=$?
  expect_code 0 "$rc" "a /quit that Pi obeyed must exit 0"$'\n'"$(cat "$DIR/err")"
  assert_no_grep 'not submitted' "$DIR/err" "a completed Pi /quit must not report a failure"
  case_env send-pi-quit-busy
  printf '%b' "$PI_PENDING_ROW" > "$DIR/composer"
  home=$(setup_home send-pi-quit-busy pi)
  run_send "$home" working working 1 t1 /quit; rc=$?
  SEND_AGENT_NAME="" SEND_EMPTY_ROW=""
  [ "$rc" -ne 0 ] || fail "a /quit a busy Pi never acted on must fail"$'\n'"$(cat "$DIR/err")"
  assert_no_grep 'queued:' "$DIR/err" "a /quit without a proven exit must not be reported as queued"
  assert_grep 'not submitted' "$DIR/err" "a /quit without a proven exit should be reported as not submitted"
  pass "fm-send: a busy Pi steer is a queued delivery, a completed Pi /quit succeeds, an unproven one fails"
}

test_fm_send_remote_queued_crosses_transport() {
  local home rc ssh_log
  case_env send-remote
  ssh_log="$DIR/ssh.log"; : > "$ssh_log"
  home="$TMP_ROOT/home-remote"
  mkdir -p "$home/state" "$home/data"
  fm_write_meta "$home/state/rsm.meta" "window=fm-remote:w1:p1" "endpoint_task_id=rsm" \
    "harness=claude" "kind=secondmate" "mode=secondmate" "yolo=off" \
    "remote_host=remote-mac" "remote_root=/remote/root" "remote_backend=herdr" \
    "remote_herdr_session=fm-remote" "remote_target=fm-remote:w1:p1"
  printf -- '- rsm - remote test domain (host: remote-mac; root: /remote/root; home: /remote/home; scope: remote testing; projects: alpha; added 2026-08-02)\n' \
    > "$home/data/secondmates.md"
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$home/state/rsm.status"
  env PATH="$FB:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_SEND_SETTLE=0 \
    FM_SSH_BIN="$FB/fake-ssh" FM_SSH_LOG="$ssh_log" FM_FAKE_SSH_RC=0 \
    FM_FAKE_SSH_STDERR="queued: text reached fm-remote:w1:p1 while its agent was mid-turn and is waiting in its composer; it submits when that turn ends. Delivered - do not resend." \
    "$SEND" rsm --resolve-key api-shape "go with REST" </dev/null >/dev/null 2>"$DIR/err"; rc=$?
  expect_code 0 "$rc" "a remote queued send should succeed"$'\n'"$(cat "$DIR/err")"
  assert_grep 'queued: text reached remote:rsm' "$DIR/err" "the remote target's queued outcome should be reported on this side"
  decision_open "$home" && fail "a remote queued answer should close its decision"
  pass "fm-send: a remote host's queued delivery is reported for the remote target and closes the decision"
}

test_busy_text_left_is_queued
test_idle_text_left_is_pending
test_busy_cleared_is_empty
test_idle_cleared_is_empty
test_unknown_text_left_is_pending
test_pi_working_steer_is_queued
test_pi_working_steer_needs_working_baseline_and_enter
test_pi_idle_steer_unchanged
test_pi_quit_with_agent_gone_is_empty
test_pi_quit_is_never_queued
test_pi_quit_no_enter_after_agent_left
test_fm_send_queued_closes_resolve_key
test_fm_send_submitted_does_not_say_queued
test_fm_send_semantic_busy_proves_queue
test_fm_send_idle_text_left_fails_and_keeps_decision
test_fm_send_blocked_semantic_busy_fails_and_keeps_decision
test_fm_send_pi_busy_and_quit
test_fm_send_remote_queued_crosses_transport
