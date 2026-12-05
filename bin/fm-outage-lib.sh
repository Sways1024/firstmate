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
# Alarm ledger: state/.model-outage-alarm holds the epoch of the last outage
# alert, so a burst of failures alerts at most once per
# FM_OUTAGE_ALARM_INTERVAL_SECS (default 1800). A recovery alert always fires
# and clears the ledger, so the next outage alerts at once.
#
# Worker status lines: a Claude worker's StopFailure appends
# "blocked [key=model-error]: ..." to its own status log, and its next completed
# turn appends the matching "resolved [key=model-error]: ..." when that
# decision is still open (bin/fm-claude-turnend-event.sh).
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

fm_outage_active() {  # <state-dir>
  local f
  f=$(fm_outage_marker_path "$1")
  [ -f "$f" ] && [ ! -L "$f" ]
}

# Record one more failed primary turn and print the episode's failure count.
fm_outage_record() {  # <state-dir> <error-class>
  local state=$1 class=$2 now since count f tmp
  now=$(date +%s)
  f=$(fm_outage_marker_path "$state")
  since=$(fm_outage_field "$state" since 2>/dev/null || true)
  count=$(fm_outage_field "$state" count 2>/dev/null || true)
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

# Rate-limited outage alert from the main home. Returns 0 whether or not a
# channel fired; the durable record stays the source of truth.
fm_outage_alarm() {  # <state-dir> <summary>
  local state=$1 summary=$2 ledger interval last now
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
  wedge_alarm_notify "$summary" "$(fm_outage_marker_path "$state")" "$FM_OUTAGE_OUTAGE_TITLE" || true
  return 0
}

fm_outage_alarm_recovered() {  # <state-dir> <summary>
  local state=$1 summary=$2
  rm -f "$state/.model-outage-alarm" 2>/dev/null || true
  wedge_alarm_notify "$summary" "$(fm_outage_marker_path "$state")" "$FM_OUTAGE_RECOVERY_TITLE" || true
  return 0
}

# Route one outage event: a second mate home appends <parent-line> to its
# parent channel, and the main home raises the alert with <summary>.
# <kind> is outage or recovered.
fm_outage_notify() {  # <home> <state-dir> <outage|recovered> <summary> <parent-line>
  local home=$1 state=$2 kind=$3 summary=$4 parent_line=$5 parent
  if fm_root_is_secondmate_home "$home"; then
    parent=$(fm_outage_parent_status "$home") || return 0
    printf '%s\n' "$parent_line" >> "$parent" 2>/dev/null || true
    return 0
  fi
  case "$kind" in
    recovered) fm_outage_alarm_recovered "$state" "$summary" ;;
    *) fm_outage_alarm "$state" "$summary" ;;
  esac
}

# A primary StopFailure: record it and raise the alert or parent report once
# per episode (the alarm is rate-limited on top). Prints the failure count.
fm_outage_primary_failed() {  # <home> <state-dir> <error-class>
  local home=$1 state=$2 class=$3 count label
  count=$(fm_outage_record "$state" "$class")
  label=$(fm_outage_home_label "$home")
  if [ "$count" = 1 ]; then
    fm_outage_notify "$home" "$state" outage \
      "$label stopped on a model API error ($class). Supervision is paused and retries on its own; nothing is lost." \
      "blocked [key=model-outage]: $label stopped on a model API error ($class); it retries on its own and reports recovery here"
  fi
  printf '%s' "$count"
}

# A primary Stop after an outage: the model answers again. Clears the record
# and raises the recovery alert or parent resolution. Returns 1 when no outage
# was recorded.
fm_outage_recover() {  # <home> <state-dir>
  local home=$1 state=$2 class since now dur label
  fm_outage_active "$state" || return 1
  class=$(fm_outage_field "$state" error 2>/dev/null || printf 'unknown')
  since=$(fm_outage_field "$state" since 2>/dev/null || true)
  now=$(date +%s)
  case "$since" in ''|*[!0-9]*) since=$now ;; esac
  dur=$(( (now - since) / 60 ))
  rm -f "$(fm_outage_marker_path "$state")" 2>/dev/null || true
  label=$(fm_outage_home_label "$home")
  fm_outage_notify "$home" "$state" recovered \
    "$label answers again after ${dur} min of model errors ($class). Supervision resumed." \
    "resolved [key=model-outage]: $label answers again after ${dur} min of model errors ($class); supervision resumed"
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
      'blocked [key=model-outage]:'*|'blocked [key=model-outage-'*)
        [ "$secondmate" = 0 ] || continue
        fm_outage_notify "$home" "$state" outage "$note" ""
        ;;
      'resolved [key=model-outage]:'*)
        [ "$secondmate" = 0 ] || continue
        fm_outage_notify "$home" "$state" recovered "$note" ""
        ;;
    esac
  done
  return 0
}
