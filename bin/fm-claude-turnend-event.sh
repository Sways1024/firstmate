#!/usr/bin/env bash
# fm-claude-turnend-event.sh - a Claude worker's turn-boundary hook
# (UserPromptSubmit, Stop, and StopFailure), written into the worker's
# settings.local.json by bin/fm-spawn.sh.
#
# Usage (Claude pipes the hook payload JSON on stdin):
#   fm-claude-turnend-event.sh submit       <state-dir> <id> <turn-ended-file> <gen>
#   fm-claude-turnend-event.sh stop         <state-dir> <id> <turn-ended-file> <gen>
#   fm-claude-turnend-event.sh stop-failure <state-dir> <id> <turn-ended-file> <gen>
#
# Every mode records the semantic turn boundary through bin/fm-busy-event.sh
# (contract owner: bin/fm-busy-lib.sh) with source claude-hook; stop and
# stop-failure also touch the turn-ended NOTIFICATION file for the watcher.
#
# stop-failure: Claude ended the turn on an API error instead of completing it.
# The record's event is "stop-failure.<error-class>" (Claude's StopFailure
# matcher value from the payload's "error" field, or "unknown"), and the status
# log gains one keyed blocker so the watcher wakes at once and names the class:
#   blocked [key=model-error]: model API error (<class>) ended the turn; ...
# The worker cannot report this itself because its model is the thing failing,
# and a stopped worker never retries on its own, so the blocker stays open until
# a steer resolves it (fm-send --resolve-key model-error) or the next turn
# starts below.
#
# submit: a new turn opens. When the status log still holds an open
# model-error blocker, the worker has been steered on, so this appends the
# matching "resolved [key=model-error]: ..." line before the worker can write
# anything, which keeps the worker's own last status line last. A turn that
# fails again reopens the blocker through stop-failure.
#
# stop: an ordinary completion; it leaves the status log alone.
#
# A refused busy event (a stale gen from an earlier incarnation) writes no
# status line. Always exits 0 and prints nothing, so it can never disturb
# Claude's own lifecycle.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODE=${1:-}
STATE=${2:-}
ID=${3:-}
TURNEND=${4:-}
GEN=${5:-}

PAYLOAD=$(cat 2>/dev/null || true)

case "$MODE" in submit|stop|stop-failure) ;; *) exit 0 ;; esac
[ -n "$STATE" ] && [ -n "$ID" ] && [ -n "$GEN" ] || exit 0
case "$ID" in *[!A-Za-z0-9._-]*) exit 0 ;; esac
[ -d "$STATE" ] || exit 0
STATUS="$STATE/$ID.status"

if [ "$MODE" = submit ]; then
  "$SCRIPT_DIR/fm-busy-event.sh" apply "$STATE" "$ID" busy --gen "$GEN" \
    --source claude-hook --event user-prompt-submit >/dev/null 2>&1 || exit 0
  [ -f "$STATUS" ] || exit 0
  grep -q '\[key=model-error\]' "$STATUS" 2>/dev/null || exit 0
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh"
  if status_decision_open "$STATUS" model-error; then
    printf 'resolved [key=model-error]: the worker was steered into a new turn; a further model error reopens this blocker\n' >> "$STATUS" 2>/dev/null || true
  fi
  exit 0
fi

[ -z "$TURNEND" ] || touch "$TURNEND" 2>/dev/null || true

if [ "$MODE" = stop-failure ]; then
  # shellcheck source=bin/fm-outage-lib.sh
  . "$SCRIPT_DIR/fm-outage-lib.sh"
  RAW=
  if command -v jq >/dev/null 2>&1; then
    RAW=$(printf '%s' "$PAYLOAD" | jq -r '.error // empty' 2>/dev/null || true)
  fi
  CLASS=$(fm_outage_error_class "$RAW")
  "$SCRIPT_DIR/fm-busy-event.sh" apply "$STATE" "$ID" idle --gen "$GEN" \
    --source claude-hook --event "stop-failure.$CLASS" >/dev/null 2>&1 || exit 0
  printf "blocked [key=model-error]: model API error (%s) ended the turn; steer the worker to continue once the model answers again\n" \
    "$CLASS" >> "$STATUS" 2>/dev/null || true
  exit 0
fi

"$SCRIPT_DIR/fm-busy-event.sh" apply "$STATE" "$ID" idle --gen "$GEN" \
  --source claude-hook --event stop >/dev/null 2>&1 || true
exit 0
