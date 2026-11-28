#!/usr/bin/env bash
# Real Claude/Herdr regression for a worker whose agent exits mid-turn.
#
# Opt-in because it launches a real interactive Claude Code worker, which makes
# real model requests, inside a real isolated Herdr lab session.
# An agent that dies mid-turn without its closing lifecycle event leaves its
# busy record busy, and a busy verdict used to hide the pane from stale
# detection until the one-hour busy-turn bound.
# A mid-turn /exit confirmed through Claude Code's background-work dialog still
# runs its SessionEnd hook and records idle (seen on 2.1.332), so the record is
# left busy only by an exit that skips the hook: a crash, a kill, or macOS
# memory-pressure termination.
# This test produces that exit by sending SIGKILL to the exact Claude process
# the lab pane's own process information names, part-way through a foreground
# tool call, and proves through the production watcher that:
#   - while the real agent is busy in that tool call the backend reads it alive,
#     the agent-exit proof refuses, and the watcher raises nothing;
#   - after the kill the record still reads busy, Herdr reads the pane
#     agent-free with its own shell at rest, and the watcher surfaces a bare stale
#     within minutes rather than after the hour;
#   - bin/fm-crew-state.sh reports the exited agent instead of working.
#
# The worker's metadata and lifecycle hooks mirror what bin/fm-spawn.sh writes
# for a Claude task, without allocating a treehouse worktree outside the test's
# own temporary root.
# Every Herdr call, including the production adapter's, goes through
# bin/fm-herdr-lab.sh, exactly as tests/fm-watch-turnend-duplicate-herdr-live-e2e.test.sh
# routes them.
# A caller may pass HERDR_LAB_SESSION, a name from the helper's own `name`
# command; otherwise the test generates one.
# The watcher runs with its production poll and signal-grace defaults unless
# FM_POLL or FM_SIGNAL_GRACE are set.
# Claude starts with --strict-mcp-config, so no MCP server is started on a
# memory-constrained host or orphaned by the kill.
# Every process the kill orphans is recorded by exact pid and command and
# stopped by exact pid at cleanup.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ "${FM_WATCH_EXITED_AGENT_HERDR_E2E:-0}" != 1 ]; then
  echo "skip: set FM_WATCH_EXITED_AGENT_HERDR_E2E=1 to run the real Claude/Herdr exited-agent regression"
  exit 0
fi

for tool in git herdr jq claude perl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not found"; exit 0; }
done

# A run from inside a live fleet pane inherits that pane's Herdr identity, including the fleet server's socket.
# It is dropped here so nothing this test starts can reach the fleet except through the lab helper.
INHERITED_SOCKET=${HERDR_SOCKET_PATH:-}
# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
herdr_forget_inherited_pane
# A run from inside a Claude Code session also inherits that session's identity and messaging socket.
# The lab server and the worker Claude are started without it, so the worker cannot attach to the running session.
CLAUDE_SESSION_UNSET=()
while IFS='=' read -r name _; do
  case "$name" in
    CLAUDECODE|CLAUDE_CODE_*|CLAUDE_PID|CLAUDE_EFFORT) CLAUDE_SESSION_UNSET+=(-u "$name") ;;
  esac
done < <(env)

LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
SESSION=${HERDR_LAB_SESSION:-$("$LAB_HELPER" name fm-exited-agent)}
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-exited-agent-herdr-e2e.XXXXXX")
HOME_DIR="$TMP_ROOT/home"
STATE="$HOME_DIR/state"
PROJECT="$TMP_ROOT/project"
FAKEBIN="$TMP_ROOT/fakebin"
ROUNDS_LOG="$TMP_ROOT/rounds.log"
ORPHANS="$TMP_ROOT/orphans"
ORIGINAL_PATH=$PATH
ID='exited-agent'
MODEL=${FM_WATCH_EXITED_AGENT_E2E_MODEL:-claude-haiku-5-5}
BUSY_ROUND_SECS=${FM_WATCH_EXITED_AGENT_E2E_BUSY_ROUND_SECS:-50}
SURFACE_SECS=${FM_WATCH_EXITED_AGENT_E2E_SURFACE_SECS:-300}
MARKER='select(undef,undef,undef,240.7)'
WATCH_PID=
: > "$ORPHANS"

stop_orphans() {
  local pid cmd
  while IFS="$(printf '\t')" read -r pid cmd; do
    [ -n "$pid" ] || continue
    [ "$(ps -p "$pid" -o command= 2>/dev/null)" = "$cmd" ] || continue
    kill "$pid" 2>/dev/null || true
  done < "$ORPHANS"
}

cleanup() {
  local rc=$?
  trap - EXIT
  if [ -n "$WATCH_PID" ]; then
    kill "$WATCH_PID" 2>/dev/null || true
    wait "$WATCH_PID" 2>/dev/null || true
  fi
  stop_orphans
  if ! "$LAB_HELPER" teardown "$SESSION"; then
    rc=1
  fi
  if [ "$rc" -ne 0 ] && [ -f "$ROUNDS_LOG" ]; then
    echo "--- rounds" >&2
    cat "$ROUNDS_LOG" >&2
    echo "--- wake queue" >&2
    cat "$STATE/.wake-queue" >&2 2>/dev/null || true
    echo "--- triage log" >&2
    cat "$STATE/.watch-triage.log" >&2 2>/dev/null || true
    echo "--- busy record" >&2
    cat "$STATE/$ID.busy-state" >&2 2>/dev/null || true
  fi
  rm -rf "$TMP_ROOT"
  exit "$rc"
}
trap cleanup EXIT

mkdir -p "$STATE" "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/projects" "$PROJECT" "$FAKEBIN"

cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
set -euo pipefail
helper='$LAB_HELPER'
session='$SESSION'
real_path='$ORIGINAL_PATH'
args=("\$@")
n=\${#args[@]}
if [ "\$n" -ge 2 ] && [ "\${args[\$((n-2))]}" = --session ]; then
  [ "\${args[\$((n-1))]}" = "\$session" ] || { echo "wrapper refused foreign session" >&2; exit 97; }
  args=("\${args[@]:0:\$((n-2))}")
else
  [ "\${HERDR_SESSION:-}" = "\$session" ] || { echo "wrapper requires the isolated lab session" >&2; exit 98; }
  for arg in "\${args[@]}"; do
    case "\$arg" in
      --session|--session=*) echo "wrapper refused non-trailing session flag" >&2; exit 99 ;;
    esac
  done
fi
PATH="\$real_path" exec "\$helper" run "\$session" "\${args[@]}"
EOF
chmod +x "$FAKEBIN/herdr"

lab() { "$LAB_HELPER" run "$SESSION" "$@"; }
pane_text() { lab pane read "$PANE" --source recent --lines 200 2>/dev/null | tail -n 40; }

# The production backend's own verdicts on the lab pane, through the lab-routed herdr.
backend_verdict() {  # state|exited
  PATH="$FAKEBIN:$ORIGINAL_PATH" HERDR_SESSION="$SESSION" FM_HOME="$HOME_DIR" bash -c '
    . "$1/bin/fm-backend.sh"
    case "$3" in
      state) fm_backend_agent_state herdr "$2" ;;
      exited) if fm_backend_agent_exited herdr "$2"; then printf exited; else printf held; fi ;;
    esac
  ' _ "$ROOT" "$TARGET" "$1" 2>/dev/null
}

git -C "$PROJECT" init -q
git -C "$PROJECT" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init

env ${CLAUDE_SESSION_UNSET[@]+"${CLAUDE_SESSION_UNSET[@]}"} "$LAB_HELPER" provision "$SESSION"
OUT=$(env ${CLAUDE_SESSION_UNSET[@]+"${CLAUDE_SESSION_UNSET[@]}"} "$LAB_HELPER" run "$SESSION" \
  workspace create --cwd "$PROJECT" --label "fm-$ID" --no-focus) || fail "could not create the lab workspace"
WS=$(printf '%s' "$OUT" | jq -r '.result.workspace.workspace_id')
PANE=$(printf '%s' "$OUT" | jq -r '.result.root_pane.pane_id')
[ -n "$PANE" ] && [ "$PANE" != null ] || fail "the lab workspace reported no root pane: $OUT"
TARGET="$SESSION:$PANE"

# The lab pane must carry the lab server's own socket, never the fleet's, before a real agent runs in it.
# The answer is printed as a short word because a long socket path would wrap in the pane.
# The quotes split each word in the echoed command line, so only the answer itself matches.
# shellcheck disable=SC2016  # the lab pane's shell expands these, not this script
PROBE=$(printf 'if [ -n "$HERDR_SOCKET_PATH" ] && [ "$HERDR_SOCKET_PATH" != %q ] && [ -z "${CLAUDE_CODE_SESSION_ID:-}" ]; then echo fm-env-"clean"; else echo fm-env-"tainted"; fi' "$INHERITED_SOCKET")
lab pane run "$PANE" "$PROBE" >/dev/null || fail "could not probe the lab pane's environment"
probe=
for _ in $(seq 1 30); do
  probe=$(pane_text | grep -o 'fm-env-clean\|fm-env-tainted' | tail -n 1)
  [ -n "$probe" ] && break
  sleep 1
done
[ "$probe" = fm-env-clean ] \
  || fail "the lab pane lacks its own Herdr socket, carries the fleet's, or inherited this Claude session's identity: ${probe:-no answer} $(pane_text)"

# The lifecycle hooks bin/fm-spawn.sh writes for a Claude task.
GEN=$("$ROOT/bin/fm-busy-event.sh" arm "$STATE" "$ID") || fail "could not arm the lifecycle record"
TURNEND="$STATE/$ID.turn-ended"
pre="$(printf '%q' "$ROOT/bin/fm-busy-event.sh") apply $(printf '%q' "$STATE") $(printf '%q' "$ID")"
suf="--gen $(printf '%q' "$GEN") --source claude-hook"
mkdir -p "$PROJECT/.claude"
jq -n --arg s "$pre busy $suf --event user-prompt-submit 2>/dev/null || true" \
  --arg t "touch $(printf '%q' "$TURNEND"); $pre idle $suf --event stop 2>/dev/null || true" \
  --arg f "$pre idle $suf --event stop-failure 2>/dev/null || true" \
  --arg e "$pre idle $suf --event session-end 2>/dev/null || true" \
  '{hooks:{UserPromptSubmit:[{hooks:[{type:"command",command:$s}]}],Stop:[{hooks:[{type:"command",command:$t}]}],StopFailure:[{hooks:[{type:"command",command:$f}]}],SessionEnd:[{hooks:[{type:"command",command:$e}]}]}}' \
  > "$PROJECT/.claude/settings.local.json"
cat > "$STATE/$ID.meta" <<EOF
window=$TARGET
endpoint_task_id=$ID
worktree=$PROJECT
project=$PROJECT
harness=claude
kind=scout
model=$MODEL
busy_gen=$GEN
backend=herdr
herdr_session=$SESSION
herdr_workspace_id=$WS
herdr_pane_id=$PANE
EOF

# A foreground tool call long enough to outlast the busy round and the kill.
# A bare `sleep` is refused by Claude Code's sandbox and moved to the background,
# which ends the turn, so the wait is a perl select instead.
PROMPT="Run this exact shell command in the foreground with a 300000 ms timeout, never in the background, and wait for it to finish: perl -e '$MARKER' . Then reply with the single word OK and stop."
CLAUDE_ENV_PREFIX=''
for arg in ${CLAUDE_SESSION_UNSET[@]+"${CLAUDE_SESSION_UNSET[@]}"}; do
  CLAUDE_ENV_PREFIX="$CLAUDE_ENV_PREFIX $(printf '%q' "$arg")"
done
CMD=$(printf 'cd %q && env%s CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --dangerously-skip-permissions --strict-mcp-config --model %q %q' \
  "$PROJECT" "$CLAUDE_ENV_PREFIX" "$MODEL" "$PROMPT")
lab pane run "$PANE" "$CMD" >/dev/null || fail "could not launch Claude in the lab pane"

# Answer the first-launch folder-trust dialog, whose default is to exit.
# Enter is pressed only once the selection has visibly moved, because a key sent
# before the dialog accepts input leaves "No, exit" selected.
# shellcheck disable=SC2009 # pgrep -f takes a regex and the marker contains parentheses, so match it as a fixed string.
tool_running() { ps -axo command= | grep -F "perl -e $MARKER" | grep -vq grep; }
trusted=0
for _ in $(seq 1 180); do
  text=$(pane_text)
  if [ "$trusted" -eq 0 ] && printf '%s' "$text" | grep -q 'Yes, I trust this folder'; then
    sleep 1
    pane_text | grep -q '❯ No, exit' && lab pane send-keys "$PANE" down >/dev/null
    for _ in $(seq 1 20); do
      pane_text | grep -q '❯ Yes, I trust this folder' && break
      sleep 0.3
    done
    pane_text | grep -q '❯ Yes, I trust this folder' || fail "the trust dialog selection never moved to Yes: $(pane_text)"
    lab pane send-keys "$PANE" enter >/dev/null
    trusted=1
  fi
  if printf '%s' "$text" | grep -q "Claude Code didn't start"; then
    fail "Claude refused to start in the lab pane: $text"
  fi
  grep -q 'event=user-prompt-submit' "$STATE/$ID.busy-state" 2>/dev/null && tool_running && break
  sleep 1
done
grep -q 'state=busy source=claude-hook event=user-prompt-submit' "$STATE/$ID.busy-state" \
  || fail "the real worker's UserPromptSubmit hook never opened its turn: $(cat "$STATE/$ID.busy-state")"
tool_running || fail "the real worker never started its foreground tool call: $(pane_text)"

# One watcher run: 0 when it exited with a wake, 1 when it was still blocking
# after <secs>.
# The host sleeping mid-run invalidates the timing, so that fails loudly.
watch_round() {  # <label> <secs>
  local label=$1 secs=$2 out="$TMP_ROOT/round-$1.out" start elapsed i=0 rc=1
  start=$(date +%s)
  env PATH="$FAKEBIN:$ORIGINAL_PATH" HERDR_SESSION="$SESSION" FM_HOME="$HOME_DIR" \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$ROOT/bin/fm-watch.sh" > "$out" 2>>"$TMP_ROOT/watch.stderr" &
  WATCH_PID=$!
  while [ "$i" -lt "$secs" ]; do
    if ! kill -0 "$WATCH_PID" 2>/dev/null; then
      wait "$WATCH_PID" 2>/dev/null
      rc=0
      break
    fi
    sleep 1
    i=$((i + 1))
  done
  if [ "$rc" -ne 0 ]; then
    kill "$WATCH_PID" 2>/dev/null || true
    wait "$WATCH_PID" 2>/dev/null || true
  fi
  WATCH_PID=
  elapsed=$(( $(date +%s) - start ))
  printf '%s\trc=%s\telapsed=%ss\t%s\n' "$label" "$rc" "$elapsed" "$(tr '\n' ' ' < "$out")" >> "$ROUNDS_LOG"
  [ "$elapsed" -le $((i + 30)) ] || fail "the host slept during watcher round $label (${elapsed}s wall time for ${i}s of polling); rerun with the host awake"
  ROUND_OUT=$(cat "$out")
  return "$rc"
}

# --- the live agent mid-turn: busy, alive, and nothing raised ---------------
[ "$(backend_verdict state)" = alive ] || fail "Herdr did not read the busy Claude worker alive: $(backend_verdict state)"
[ "$(backend_verdict exited)" = held ] || fail "the agent-exit proof accepted a live Claude worker busy in a tool call"
if watch_round busy "$BUSY_ROUND_SECS"; then
  fail "the watcher woke while the real agent was busy in its tool call: $ROUND_OUT"
fi
tool_running || fail "the tool call ended during the busy round, so the kill below would not land mid-turn: $(pane_text)"
grep -q 'state=busy' "$STATE/$ID.busy-state" || fail "the turn closed during the busy round: $(cat "$STATE/$ID.busy-state")"
[ "$(backend_verdict state)" = alive ] || fail "Herdr stopped reading the busy Claude worker alive: $(backend_verdict state)"
[ "$(backend_verdict exited)" = held ] || fail "the agent-exit proof accepted the live Claude worker after the busy round"
[ ! -s "$STATE/.wake-queue" ] || fail "the busy round queued a wake: $(cat "$STATE/.wake-queue")"
pass "real Claude on Herdr: a live worker busy in a tool call reads alive and the watcher raises nothing"

# --- the agent dies mid-turn without its closing hook ------------------------
INFO=$(lab pane process-info --pane "$PANE") || fail "could not read the lab pane's process information"
SHELL_PID=$(printf '%s' "$INFO" | jq -r '.result.process_info.shell_pid')
CLAUDE_PID=$(printf '%s' "$INFO" | jq -r '[.result.process_info.foreground_processes[] | select((.argv0 // "") == "claude") | .pid] | first // empty')
[ -n "$CLAUDE_PID" ] || fail "the lab pane's process information names no Claude process: $INFO"
[ "$(ps -p "$CLAUDE_PID" -o ppid= | tr -d '[:space:]')" = "$SHELL_PID" ] \
  || fail "the Claude process $CLAUDE_PID is not a child of the lab pane's own shell $SHELL_PID"
# Record every descendant by pid and command, so the processes the kill orphans
# can be stopped by exact pid afterwards.
ALL=$(ps -axo pid=,ppid=)
queue=$CLAUDE_PID
while [ -n "$queue" ]; do
  parent=${queue%% *}
  if [ "$queue" = "$parent" ]; then queue=; else queue=${queue#* }; fi
  for child in $(printf '%s\n' "$ALL" | awk -v p="$parent" '$2 == p { print $1 }'); do
    printf '%s\t%s\n' "$child" "$(ps -p "$child" -o command= 2>/dev/null)" >> "$ORPHANS"
    queue=$(printf '%s %s' "$queue" "$child" | sed 's/^ //')
  done
done
KILLED_AT=$(date +%s)
kill -KILL "$CLAUDE_PID" || fail "could not kill the lab Claude process $CLAUDE_PID"
for _ in $(seq 1 30); do
  kill -0 "$CLAUDE_PID" 2>/dev/null || break
  sleep 1
done
kill -0 "$CLAUDE_PID" 2>/dev/null && fail "the lab Claude process $CLAUDE_PID survived SIGKILL"
exited=held
for _ in $(seq 1 30); do
  exited=$(backend_verdict exited)
  [ "$exited" = exited ] && break
  sleep 1
done
grep -q 'state=busy source=claude-hook event=user-prompt-submit' "$STATE/$ID.busy-state" \
  || fail "the killed worker's record no longer reads busy, so this run proves nothing: $(cat "$STATE/$ID.busy-state")"
[ "$exited" = exited ] || fail "Herdr never proved the killed worker's pane agent-free with its own shell at rest: $(backend_verdict state) $(lab pane process-info --pane "$PANE")"
[ "$(backend_verdict state)" = dead ] || fail "Herdr did not read the killed worker's pane agent-free: $(backend_verdict state)"

# --- the exited agent surfaces promptly --------------------------------------
watch_round exited "$SURFACE_SECS" || fail "the killed worker's pane never surfaced within ${SURFACE_SECS}s: its busy record still hid it"
[ "$ROUND_OUT" = "stale: $TARGET" ] || fail "the killed worker surfaced the wrong wake: $ROUND_OUT"
SURFACED_AFTER=$(( $(date +%s) - KILLED_AT ))
assert_no_grep "possible wedge" "$STATE/.wake-queue" "the killed worker surfaced only through the busy-turn bound's wedge escalation"
pass "real Claude on Herdr: a worker killed mid-turn with its record left busy surfaces a stale ${SURFACED_AFTER}s after the kill"

CREW=$(PATH="$FAKEBIN:$ORIGINAL_PATH" HERDR_SESSION="$SESSION" FM_HOME="$HOME_DIR" "$ROOT/bin/fm-crew-state.sh" "$ID" 2>/dev/null)
case "$CREW" in
  *"state: unknown"*"agent-exited"*) : ;;
  *) fail "crew state did not report the exited agent: $CREW" ;;
esac
pass "real Claude on Herdr: crew state reports the exited agent instead of working"

# The Herdr version is left to the caller's evidence, because every Herdr call here goes through the lab helper, which takes no global options.
printf 'evidence: claude %s, model %s, surfaced %ss after the kill, crew state: %s\n' \
  "$(claude --version 2>/dev/null)" "$MODEL" "$SURFACED_AFTER" "$CREW"
cat "$ROUNDS_LOG"
