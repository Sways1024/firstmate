#!/usr/bin/env bash
# Claude primary StopFailure hook: model-outage record, alarm, and recovery probe.
#
# Registered in tracked .claude/settings.json as a StopFailure command hook with
# "asyncRewake": true. Claude Code fires StopFailure INSTEAD of Stop when an API
# error ended the turn (a usage or rate limit, billing, authentication,
# overload, or any other matcher class). Its own hook metadata calls the event
# fire-and-forget: output and exit codes cannot block or alter that turn. An
# asyncRewake hook still runs in the background, and its later exit 2 wakes the
# idle session exactly as a Stop rewake does (verified on Claude Code 2.1.337,
# docs/verification/supervision.md "Model outages").
#
# Why it exists: the Stop-owned auto-arm (bin/fm-claude-stop-autoarm.sh) is the
# only routine continuity for a Claude primary, and it never runs for a failed
# turn. Without this hook one API error during a wake-handling turn ended
# supervision for good, with no alarm, even after the limit reset.
#
# What it does, in order (state formats: bin/fm-outage-lib.sh):
#   - Scope: the same genuine-primary scope as the Stop hooks, checked before
#     anything can write, so a crew or scout worktree of this repo stays inert.
#   - Identity: only the session holding this home's session lock acts.
#   - Record: state/.model-outage gains one failure with the error class; a
#     missing or finished record (bin/fm-outage-lib.sh "Freshness") starts a
#     new episode.
#   - Alarm: the first failure of an episode raises the out-of-band alert (main
#     home) or appends "blocked [key=model-outage]" to the parent channel (a
#     second mate home). The main-home alarm is rate-limited, and an alert the
#     limit suppressed stays owed, so a later failure of the episode posts it.
#   - Probe: while supervision is needed or away mode is on, one single-flight
#     sleeper waits a bounded backoff that doubles with each failure of the
#     episode (FM_OUTAGE_PROBE_BASE_SECS, default 300, up to
#     FM_OUTAGE_PROBE_MAX_SECS, default 3600), then exits 2 to wake the session
#     for one recovery turn. A still-failing model fails that turn with another
#     StopFailure, which schedules the next, longer wait, so a holding limit
#     costs at most one request per wait and never a retry storm.
#     A Stop that lands meanwhile (the captain typed and the model answered)
#     clears the record, and the sleeper then exits without waking anything.
#   - Recovery: the next ordinary Stop clears the record, raises the recovery
#     alert or parent resolution, and arms the watcher as usual
#     (fm_outage_recover, called from bin/fm-claude-stop-autoarm.sh).
#
# It never prints to stdout; exit 0 is silent and exit 2 carries the probe
# banner on stderr.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
GRACE=${FM_GUARD_GRACE:-300}

# Only the side-effect-free scope predicate may be sourced before the scope gate
# (the same rule as bin/fm-claude-stop-autoarm.sh).
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"

PAYLOAD=$(cat 2>/dev/null || true)

fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0

# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-outage-lib.sh
. "$SCRIPT_DIR/fm-outage-lib.sh"

fm_session_lock_owned_by_self "$STATE" || exit 0

RAW=
if command -v jq >/dev/null 2>&1; then
  RAW=$(printf '%s' "$PAYLOAD" | jq -r '.error // empty' 2>/dev/null || true)
fi
CLASS=$(fm_outage_error_class "$RAW")
COUNT=$(fm_outage_primary_failed "$FM_HOME" "$STATE" "$CLASS")
case "$COUNT" in ''|*[!0-9]*) COUNT=1 ;; esac

# An idle home has nothing to supervise: the record and alarm stand, and the
# next Stop reports recovery, but no probe spends a request.
if [ ! -e "$STATE/.afk" ] && ! fm_supervision_needed "$STATE" "$GRACE"; then
  exit 0
fi

PROBE_LOCK="$STATE/.model-outage-probe.lock"
fm_lock_try_acquire "$PROBE_LOCK" || exit 0
trap 'fm_lock_release "$PROBE_LOCK"' EXIT

BASE=$(fm_outage_probe_base_secs)
MAX=$(fm_outage_probe_max_secs)
WAIT=$BASE
n=1
while [ "$n" -lt "$COUNT" ] && [ "$WAIT" -lt "$MAX" ]; do
  WAIT=$((WAIT * 2))
  n=$((n + 1))
done
[ "$WAIT" -le "$MAX" ] || WAIT=$MAX

TICK=${FM_OUTAGE_PROBE_TICK_SECS:-5}
case "$TICK" in ''|*[!0-9]*|0) TICK=5 ;; esac
waited=0
while [ "$waited" -lt "$WAIT" ]; do
  sleep "$TICK"
  waited=$((waited + TICK))
  # A Stop already proved recovery and cleared the record.
  fm_outage_recorded "$STATE" || exit 0
done
fm_outage_recorded "$STATE" || exit 0

{
  printf 'firstmate model-outage recovery probe - the last turn ended on a model API error (%s), failure %s of this outage.\n' "$CLASS" "$COUNT"
  printf 'If you can read this, the model answers again: run bin/fm-wake-drain.sh first, then review the whole fleet as on a heartbeat, because wakes that arrived during the outage were never handled. Watcher continuity re-arms automatically when this turn ends - do NOT run bin/fm-watch-arm.sh.\n'
} >&2
exit 2
