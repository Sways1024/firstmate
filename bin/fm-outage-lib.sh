#!/usr/bin/env bash
# fm-outage-lib.sh - the ONE owner of firstmate's model-outage record, alarm,
# and parent report (docs/watcher-continuity.md "Model outages").
#
# A model-side outage is a turn that Claude ended on an API error (a usage or
# rate limit, billing, authentication, overload, or any other StopFailure
# class) instead of an ordinary completion.
# Claude fires StopFailure instead of Stop for such a turn, so no Stop-owned
# continuity runs, and every outage signal here exists to keep that silence from
# going unnoticed.
#
# Primary record: state/.model-outage, one line, written only by
# bin/fm-claude-stop-failure.sh through fm_outage_record and removed only by
# fm_outage_recover when a later Stop proves the model answers again:
#
#   v1 error=<class> since=<epoch> last=<epoch> count=<n>
#
# Freshness: a probing outage refreshes last= at least once per probe cap
# (fm_outage_probe_max_secs), so a record whose last= is older than twice that
# cap outlived its outage, for example when the home moved to another harness
# or its session died. Such a record is finished: fm_outage_active (the
# daemon's hold) reads it as inactive, and the next failure starts a new
# episode at count=1 with a fresh alert, parent blocker, and short first probe.
#
# Alarm ledger: state/.model-outage-alarm holds the epoch of the last outage
# alert, so outage alerts fire at most once per FM_OUTAGE_ALARM_INTERVAL_SECS
# (default 1800), and a recovery never resets that limit. An episode whose
# outage alert was actually posted leaves state/.model-outage-alarm.<episode>
# behind, and its recovery alert fires only by consuming that marker, so a
# flapping model cannot post an unbounded stream of alert pairs. Episodes:
# "primary" for this home's own Claude session, "status-<task>" for a child
# second mate's own outage reported on <task>.status. An episode's alert stays
# owed until it posts: every failure of a primary episode, and every watcher
# scan while a child's model-outage decision stays open, retries it while its
# marker is absent, so a first attempt the ledger suppressed still alerts once
# the window allows.
#
# Worker status lines: a Claude worker's StopFailure appends
# "blocked [key=model-error]: ..." to its own status log, and its next turn
# appends the matching "resolved [key=model-error]: ..." when it starts, while
# that decision is still open (bin/fm-claude-turnend-event.sh).
#
# Where the alert goes depends on the home, never on the platform:
#   - The main home raises the out-of-band alert through
#     bin/fm-alert-lib.sh, whose channels config/wedge-alarm chooses.
#   - A second mate home never alerts locally. It appends a keyed line to its
#     parent's routed status channel instead, so the parent home raises the
#     alert: a local route appends to <parent_home>/state/<id>.status, and a
#     remote route appends to this home's state/parent-replies.status, which the
#     parent mirrors (docs/remote-secondmates.md). A Linux host therefore never
#     tries to notify the captain's Mac itself.
#
# Parent keys: "model-outage" for the second mate's own Claude session, and
# "model-outage-<task>" for one of its workers.
#
# Sourcing: set -u safe; defines functions only. Requires bin/fm-alert-lib.sh
# (sourced below) and the caller's FM_HOME.

FM_OUTAGE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-alert-lib.sh
. "$FM_OUTAGE_LIB_DIR/fm-alert-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$FM_OUTAGE_LIB_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$FM_OUTAGE_LIB_DIR/fm-secondmate-parent-lib.sh"

FM_OUTAGE_ALARM_INTERVAL_SECS_DEFAULT=1800
FM_OUTAGE_OUTAGE_TITLE='firstmate: model outage'
FM_OUTAGE_RECOVERY_TITLE='firstmate: model answering again'

fm_outage_marker_path() {  # <state-dir>
  printf '%s/.model-outage' "$1"
}

fm_outage_alerted_path() {  # <state-dir> <episode>
  printf '%s/.model-outage-alarm.%s' "$1" "$2"
}

# The recovery probe's backoff bounds in seconds
# (bin/fm-claude-stop-failure.sh): FM_OUTAGE_PROBE_BASE_SECS, default 300 and
# at least 1, and FM_OUTAGE_PROBE_MAX_SECS, default 3600 and never below base.
fm_outage_probe_base_secs() {
  local base=${FM_OUTAGE_PROBE_BASE_SECS:-300}
  case "$base" in ''|*[!0-9]*) base=300 ;; esac
  [ "$base" -ge 1 ] || base=1
  printf '%s' "$base"
}

fm_outage_probe_max_secs() {
  local base max=${FM_OUTAGE_PROBE_MAX_SECS:-3600}
  base=$(fm_outage_probe_base_secs)
  case "$max" in ''|*[!0-9]*) max=3600 ;; esac
  [ "$max" -ge "$base" ] || max=$base
  printf '%s' "$max"
}

# Reduce a vendor error value to a safe token: Claude's StopFailure matcher
# values (rate_limit, billing_error, ...) pass unchanged; anything empty,
# oversized, or carrying other bytes reads as "unknown".
fm_outage_error_class() {  # <raw>
  local raw=${1:-}
  case "$raw" in
    ''|*[!A-Za-z0-9._-]*) printf 'unknown' ;;
    *)
      if [ "${#raw}" -gt 64 ]; then
        printf 'unknown'
      else
        printf '%s' "$raw"
      fi
      ;;
  esac
}

# Print one field of the primary outage record; fails when absent or unreadable.
fm_outage_field() {  # <state-dir> <key>
  local f line field
  f=$(fm_outage_marker_path "$1")
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  IFS= read -r line < "$f" 2>/dev/null || return 1
  for field in $line; do
    case "$field" in
      "$2"=*) printf '%s' "${field#"$2"=}"; return 0 ;;
    esac
  done
  return 1
}

# A primary outage record exists, fresh or not.
fm_outage_recorded() {  # <state-dir>
  local f
  f=$(fm_outage_marker_path "$1")
  [ -f "$f" ] && [ ! -L "$f" ]
}

# The primary outage record exists and is fresh (see "Freshness" above).
fm_outage_active() {  # <state-dir>
  local last now
  fm_outage_recorded "$1" || return 1
  last=$(fm_outage_field "$1" last) || return 1
  case "$last" in ''|*[!0-9]*) return 1 ;; esac
  now=$(date +%s)
  [ $((now - last)) -le $((2 * $(fm_outage_probe_max_secs))) ]
}

# Record one more failed primary turn and print the episode's failure count.
# A missing or finished record starts a new episode.
fm_outage_record() {  # <state-dir> <error-class>
  local state=$1 class=$2 now since='' count='' f tmp
  now=$(date +%s)
  f=$(fm_outage_marker_path "$state")
  if fm_outage_active "$state"; then
    since=$(fm_outage_field "$state" since 2>/dev/null || true)
    count=$(fm_outage_field "$state" count 2>/dev/null || true)
  else
    rm -f "$(fm_outage_alerted_path "$state" primary)" 2>/dev/null || true
  fi
  case "$since" in ''|*[!0-9]*) since=$now ;; esac
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  count=$((count + 1))
  tmp="$f.tmp.$$"
  printf 'v1 error=%s since=%s last=%s count=%s\n' "$class" "$since" "$now" "$count" > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$f" 2>/dev/null
  rm -f "$tmp" 2>/dev/null || true
  printf '%s' "$count"
}

# A short human label for this home, used in alert and parent-line text.
fm_outage_home_label() {  # <home>
  local home=$1 id
  if fm_root_is_secondmate_home "$home"; then
    IFS= read -r id < "$home/.fm-secondmate-home"
    printf 'second mate %s' "${id//[[:space:]]/}"
  else
    printf 'firstmate'
  fi
}

# Print the routed parent status file of a genuine second mate home; fails for
# the main home or an unreadable parent binding.
fm_outage_parent_status() {  # <home>
  local home=$1 id
  fm_root_is_secondmate_home "$home" || return 1
  fm_secondmate_parent_record_parse "$home/.fm-secondmate-parent" || return 1
  IFS= read -r id < "$home/.fm-secondmate-home" || return 1
  id=${id//[[:space:]]/}
  case "$FM_SECONDMATE_PARENT_ROUTE" in
    local)
      [ -d "$FM_SECONDMATE_PARENT_HOME/state" ] || return 1
      printf '%s/state/%s.status' "$FM_SECONDMATE_PARENT_HOME" "$id"
      ;;
    remote)
      [ -d "$home/state" ] || return 1
      printf '%s/state/parent-replies.status' "$home"
      ;;
    *) return 1 ;;
  esac
}

# Rate-limited outage alert from the main home. A posted alert for <episode>
# leaves that episode's marker, which its recovery alert consumes. Returns 0
# whether or not a channel fired; the durable record stays the source of truth.
fm_outage_alarm() {  # <state-dir> <summary> [<episode>]
  local state=$1 summary=$2 episode=${3:-} ledger interval last now
  ledger="$state/.model-outage-alarm"
  interval=${FM_OUTAGE_ALARM_INTERVAL_SECS:-$FM_OUTAGE_ALARM_INTERVAL_SECS_DEFAULT}
  case "$interval" in ''|*[!0-9]*) interval=$FM_OUTAGE_ALARM_INTERVAL_SECS_DEFAULT ;; esac
  now=$(date +%s)
  last=$(cat "$ledger" 2>/dev/null || true)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$last" -gt 0 ] && [ $((now - last)) -lt "$interval" ]; then
    return 0
  fi
  printf '%s\n' "$now" > "$ledger" 2>/dev/null || true
  if [ -n "$episode" ]; then
    { : > "$(fm_outage_alerted_path "$state" "$episode")"; } 2>/dev/null || true
  fi
  wedge_alarm_notify "$summary" "$(fm_outage_marker_path "$state")" "$FM_OUTAGE_OUTAGE_TITLE" || true
  return 0
}

# Recovery alert for <episode>, posted only when that episode's outage alert
# was posted. The rate-limit ledger stays untouched.
fm_outage_alarm_recovered() {  # <state-dir> <summary> <episode>
  local state=$1 summary=$2 marker
  marker=$(fm_outage_alerted_path "$state" "${3:-}")
  [ -n "${3:-}" ] && [ -f "$marker" ] || return 0
  rm -f "$marker" 2>/dev/null || true
  wedge_alarm_notify "$summary" "$(fm_outage_marker_path "$state")" "$FM_OUTAGE_RECOVERY_TITLE" || true
  return 0
}

# Route one outage event: a second mate home appends <parent-line> to its
# parent channel, and the main home raises the alert with <summary>.
# <kind> is outage or recovered; <episode> pairs a recovery alert with its
# outage alert (fm_outage_alarm).
fm_outage_notify() {  # <home> <state-dir> <outage|recovered> <summary> <parent-line> [<episode>]
  local home=$1 state=$2 kind=$3 summary=$4 parent_line=$5 episode=${6:-} parent
  if fm_root_is_secondmate_home "$home"; then
    parent=$(fm_outage_parent_status "$home") || return 0
    printf '%s\n' "$parent_line" >> "$parent" 2>/dev/null || true
    return 0
  fi
  case "$kind" in
    recovered) fm_outage_alarm_recovered "$state" "$summary" "$episode" ;;
    *) fm_outage_alarm "$state" "$summary" "$episode" ;;
  esac
}

# A primary StopFailure: record it, then report it. A second mate home appends
# its parent blocker once per episode; the main home tries its rate-limited
# alert on every failure until the episode's alert has posted. Prints the
# failure count.
fm_outage_primary_failed() {  # <home> <state-dir> <error-class>
  local home=$1 state=$2 class=$3 count label owed=1
  count=$(fm_outage_record "$state" "$class")
  label=$(fm_outage_home_label "$home")
  if fm_root_is_secondmate_home "$home"; then
    [ "$count" = 1 ] || owed=0
  else
    [ ! -f "$(fm_outage_alerted_path "$state" primary)" ] || owed=0
  fi
  if [ "$owed" = 1 ]; then
    fm_outage_notify "$home" "$state" outage \
      "$label stopped on a model API error ($class). Supervision is paused and retries on its own; nothing is lost." \
      "blocked [key=model-outage]: $label stopped on a model API error ($class); it retries on its own and reports recovery here" \
      primary
  fi
  printf '%s' "$count"
}

# A primary Stop after an outage: the model answers again. Clears the record,
# fresh or finished, and raises the recovery alert or parent resolution.
# Returns 1 when no outage was recorded.
fm_outage_recover() {  # <home> <state-dir>
  local home=$1 state=$2 class since now dur label
  fm_outage_recorded "$state" || return 1
  class=$(fm_outage_field "$state" error 2>/dev/null || printf 'unknown')
  since=$(fm_outage_field "$state" since 2>/dev/null || true)
  now=$(date +%s)
  case "$since" in ''|*[!0-9]*) since=$now ;; esac
  dur=$(( (now - since) / 60 ))
  rm -f "$(fm_outage_marker_path "$state")" 2>/dev/null || true
  label=$(fm_outage_home_label "$home")
  fm_outage_notify "$home" "$state" recovered \
    "$label answers again after ${dur} min of model errors ($class). Supervision resumed." \
    "resolved [key=model-outage]: $label answers again after ${dur} min of model errors ($class); supervision resumed" \
    primary
  return 0
}

# Watcher hook: inspect the last line of each changed status file and raise or
# forward model-error and model-outage events. Never fails its caller.
fm_outage_signal_scan() {  # <home> <state-dir> <file>...
  local home=$1 state=$2 f task last note secondmate=0 label
  shift 2
  fm_root_is_secondmate_home "$home" && secondmate=1
  label=$(fm_outage_home_label "$home")
  for f in "$@"; do
    case "$f" in *.status) ;; *) continue ;; esac
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    task=$(basename "$f" .status)
    last=$(grep -v '^[[:space:]]*$' "$f" 2>/dev/null | tail -1)
    note=${last#*:}
    note=${note#"${note%%[![:space:]]*}"}
    case "$last" in
      'blocked [key=model-error]:'*)
        if [ "$secondmate" = 1 ]; then
          fm_outage_notify "$home" "$state" outage "" \
            "blocked [key=model-outage-$task]: worker $task in $label: $note"
        else
          fm_outage_notify "$home" "$state" outage "worker $task: $note" ""
        fi
        ;;
      'resolved [key=model-error]:'*)
        [ "$secondmate" = 1 ] || continue
        fm_outage_notify "$home" "$state" recovered "" \
          "resolved [key=model-outage-$task]: worker $task in $label: $note"
        ;;
      'blocked [key=model-outage-'*)
        [ "$secondmate" = 0 ] || continue
        fm_outage_notify "$home" "$state" outage "$note" ""
        ;;
    esac
  done
  [ "$secondmate" = 1 ] || fm_outage_child_alerts "$state"
  return 0
}

# Main home only: reconcile each child second mate's own outage episode
# ("status-<task>") with its model-outage decision on <task>.status. An open
# decision whose alert has not posted retries the rate-limited alert, and a
# closed decision whose alert posted raises the paired recovery alert.
fm_outage_child_alerts() {  # <state-dir>
  local state=$1 f task last note open
  grep -l '^[^ ]* \[key=model-outage\]:' "$state"/*.status 2>/dev/null | while IFS= read -r f; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    task=$(basename "$f" .status)
    last=$(grep '^[^ ]* \[key=model-outage\]:' "$f" 2>/dev/null | tail -1)
    note=${last#*:}
    note=${note#"${note%%[![:space:]]*}"}
    open=0
    case "$last" in
      'blocked [key=model-outage]:'*)
        open=1
        # shellcheck source=bin/fm-classify-lib.sh
        if declare -F status_decision_open >/dev/null \
           || . "$FM_OUTAGE_LIB_DIR/fm-classify-lib.sh" 2>/dev/null; then
          status_decision_open "$f" model-outage || open=0
        fi
        ;;
    esac
    if [ "$open" = 1 ]; then
      [ -f "$(fm_outage_alerted_path "$state" "status-$task")" ] \
        || fm_outage_alarm "$state" "$note" "status-$task"
    else
      fm_outage_alarm_recovered "$state" "$note" "status-$task"
    fi
  done
  return 0
}
