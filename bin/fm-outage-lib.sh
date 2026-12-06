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
# Summary alarm: one level for the whole main home, open while any outage
# source is open (fm_outage_open_sources): this home's fresh primary record, a
# worker whose last model-error blocked/resolved line is blocked, or a child
# second mate whose last blocked/resolved line for model-outage or one of its
# model-outage-<task> keys is blocked. Only a blocked line opens a source and
# only a resolved line closes it, so a captain-held line leaves it open.
# fm_outage_alarm_evaluate posts one notification when the level turns open and
# one when it turns clear, never two within FM_OUTAGE_ALARM_INTERVAL_SECS
# (default 1800). Its state, state/.model-outage-alarm, holds only the last
# posted level and time:
#
#   v1 level=<open|clear> at=<epoch>
#
# Each evaluation compares the current level with the posted one, so a change
# during the gap posts at the first evaluation after it, and a change that
# flips back within the gap posts nothing. The watcher evaluates on its check
# cadence (fm_outage_check), which is the guarantee; the StopFailure and Stop
# hooks and the watcher's outage-line scan also evaluate for promptness.
# A clear level whose primary record is still present only aged out, since a
# real recovery removes it, so that post says no recovery was confirmed
# instead of announcing one.
#
# Worker status lines: a Claude worker's StopFailure appends
# "blocked [key=model-error]: ..." to its own status log, and its next turn
# appends the matching "resolved [key=model-error]: ..." when it starts, while
# that decision is still open (bin/fm-claude-turnend-event.sh).
#
# Where the alert goes depends on the home, never on the platform:
#   - The main home raises the summary alarm through bin/fm-alert-lib.sh,
#     whose channels config/wedge-alarm chooses.
#   - A second mate home never alerts locally. It appends a keyed line to its
#     parent's routed status channel instead, so the parent home counts it in
#     its alarm: a local route appends to <parent_home>/state/<id>.status, and a
#     remote route appends to this home's state/parent-replies.status, which the
#     parent mirrors (docs/remote-secondmates.md). A Linux host therefore never
#     tries to notify the captain's Mac itself.
#
# Parent keys: "model-outage" for the second mate's own Claude session, once
# per episode, and "model-outage-<task>" for one of its workers.
# Worker forwarding follows each worker's last model-error line, not its last
# line, and remembers every task whose blocker reached the parent in
# state/.model-outage-forwarded, one task per line. A remembered task forwards
# its resolution once its log is gone or its last model-error line is no longer
# blocked, on the changed-file scan or the scheduled check, and is forgotten.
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
FM_OUTAGE_UNKNOWN_TITLE='firstmate: model outage status unknown'

fm_outage_marker_path() {  # <state-dir>
  printf '%s/.model-outage' "$1"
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

# How long a primary record stays fresh after its last failure, in seconds.
fm_outage_fresh_secs() {
  printf '%s' $((2 * $(fm_outage_probe_max_secs)))
}

# The primary outage record exists and is fresh (see "Freshness" above).
fm_outage_active() {  # <state-dir>
  local last now
  fm_outage_recorded "$1" || return 1
  last=$(fm_outage_field "$1" last) || return 1
  case "$last" in ''|*[!0-9]*) return 1 ;; esac
  now=$(date +%s)
  [ $((now - last)) -le "$(fm_outage_fresh_secs)" ]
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

# Append <line> to a second mate home's routed parent channel; a no-op when the
# parent binding is unreadable.
fm_outage_parent_append() {  # <home> <line>
  local parent
  parent=$(fm_outage_parent_status "$1") || return 0
  printf '%s\n' "$2" >> "$parent" 2>/dev/null || true
}

# The labels of every open outage source in a main home, one per line.
# Reads each status file once with awk and never folds whole decision logs.
# shellcheck disable=SC2016 # An awk program: its $fields are awk's, not the shell's.
FM_OUTAGE_SOURCES_AWK='
FNR == 1 { task = FILENAME; sub(/^.*\//, "", task); sub(/\.status$/, "", task) }
$2 ~ /^\[key=model-[A-Za-z0-9._-]+\]:$/ {
  key = substr($2, 6, length($2) - 7)
  if (key == "model-error") label = "worker " task
  else if (key == "model-outage") label = "second mate " task
  else if (key ~ /^model-outage-./) label = "worker " substr(key, 14) " of second mate " task
  else next
  if ($1 == "blocked") {
    cls = ""
    if (match($0, /model API error \([A-Za-z0-9._-]+\)/)) cls = " " substr($0, RSTART + 16, RLENGTH - 16)
    opened[label] = label cls
  } else if ($1 == "resolved") {
    delete opened[label]
  }
}
END { for (l in opened) print opened[l] }
'

fm_outage_open_sources() {  # <state-dir>
  local state=$1 f
  local -a status_logs=()
  if fm_outage_active "$state"; then
    printf 'firstmate (%s)\n' "$(fm_outage_field "$state" error 2>/dev/null || printf unknown)"
  fi
  for f in "$state"/*.status; do
    [ -f "$f" ] && [ ! -L "$f" ] && status_logs+=("$f")
  done
  [ "${#status_logs[@]}" -gt 0 ] || return 0
  awk "$FM_OUTAGE_SOURCES_AWK" "${status_logs[@]}" 2>/dev/null | LC_ALL=C sort
}

# Evaluate the summary alarm (see "Summary alarm" above). Posts at most one
# notification and never fails its caller. A second mate home never posts.
fm_outage_alarm_evaluate() {  # <home> <state-dir>
  local home=$1 state=$2 alarm sources level posted=clear at=0 line field interval now summary title fresh last span
  fm_root_is_secondmate_home "$home" && return 0
  alarm="$state/.model-outage-alarm"
  sources=$(fm_outage_open_sources "$state")
  level=clear
  [ -z "$sources" ] || level=open
  if [ -f "$alarm" ] && [ ! -L "$alarm" ] && IFS= read -r line < "$alarm" 2>/dev/null; then
    for field in $line; do
      case "$field" in
        level=open|level=clear) posted=${field#level=} ;;
        at=*) at=${field#at=} ;;
      esac
    done
  fi
  case "$at" in ''|*[!0-9]*) at=0 ;; esac
  [ "$level" != "$posted" ] || return 0
  interval=${FM_OUTAGE_ALARM_INTERVAL_SECS:-$FM_OUTAGE_ALARM_INTERVAL_SECS_DEFAULT}
  case "$interval" in ''|*[!0-9]*) interval=$FM_OUTAGE_ALARM_INTERVAL_SECS_DEFAULT ;; esac
  now=$(date +%s)
  [ "$at" -eq 0 ] || [ $((now - at)) -ge "$interval" ] || return 0
  printf 'v1 level=%s at=%s\n' "$level" "$now" > "$alarm.tmp.$$" 2>/dev/null \
    && mv -f "$alarm.tmp.$$" "$alarm" 2>/dev/null
  rm -f "$alarm.tmp.$$" 2>/dev/null || true
  if [ "$level" = open ]; then
    summary="Model API errors stopped: $(printf '%s\n' "$sources" | awk 'NR > 1 { printf ", " } { printf "%s", $0 }'). Supervision retries on its own; nothing is lost."
    title=$FM_OUTAGE_OUTAGE_TITLE
  else
    summary="Every model outage has cleared and supervision has resumed."
    title=$FM_OUTAGE_RECOVERY_TITLE
    fresh=$(fm_outage_fresh_secs)
    last=$(fm_outage_field "$state" last 2>/dev/null || true)
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if fm_outage_recorded "$state" && [ "$last" -ge $((at - fresh)) ]; then
      if [ "$fresh" -ge 7200 ]; then
        span="$((fresh / 3600)) hours"
      elif [ "$fresh" -ge 3600 ]; then
        span="1 hour"
      else
        span="$(((fresh + 59) / 60)) min"
      fi
      summary="No model recovery confirmed for $span; check firstmate."
      title=$FM_OUTAGE_UNKNOWN_TITLE
    fi
  fi
  wedge_alarm_notify "$summary" "$alarm" "$title" || true
  return 0
}

# A primary StopFailure: record it, then report it. A second mate home appends
# its parent blocker once per episode; the main home evaluates its alarm.
# Prints the failure count.
fm_outage_primary_failed() {  # <home> <state-dir> <error-class>
  local home=$1 state=$2 class=$3 count
  count=$(fm_outage_record "$state" "$class")
  if fm_root_is_secondmate_home "$home"; then
    [ "$count" != 1 ] || fm_outage_parent_append "$home" \
      "blocked [key=model-outage]: $(fm_outage_home_label "$home") stopped on a model API error ($class); it retries on its own and reports recovery here"
  else
    fm_outage_alarm_evaluate "$home" "$state"
  fi
  printf '%s' "$count"
}

# A primary Stop after an outage: the model answers again. Clears the record,
# fresh or finished, then appends the parent resolution (second mate home) or
# evaluates the alarm (main home). Returns 1 when no outage was recorded.
fm_outage_recover() {  # <home> <state-dir>
  local home=$1 state=$2 class since now dur
  fm_outage_recorded "$state" || return 1
  class=$(fm_outage_field "$state" error 2>/dev/null || printf 'unknown')
  since=$(fm_outage_field "$state" since 2>/dev/null || true)
  now=$(date +%s)
  case "$since" in ''|*[!0-9]*) since=$now ;; esac
  dur=$(( (now - since) / 60 ))
  rm -f "$(fm_outage_marker_path "$state")" 2>/dev/null || true
  if fm_root_is_secondmate_home "$home"; then
    fm_outage_parent_append "$home" \
      "resolved [key=model-outage]: $(fm_outage_home_label "$home") answers again after ${dur} min of model errors ($class); supervision resumed"
  else
    fm_outage_alarm_evaluate "$home" "$state"
  fi
  return 0
}

# The last [key=model-error] line of a worker status log; empty when it has none.
fm_outage_last_model_error() {  # <status-file>
  grep '^[^[:space:]]* \[key=model-error\]:' "$1" 2>/dev/null | tail -1
}

# Second mate home: bring the parent's model-outage-<task> key of each named
# worker in line with that worker's last model-error line (see "Worker
# forwarding" above). Never fails its caller.
fm_outage_forward_workers() {  # <home> <state-dir> <task>...
  local home=$1 state=$2 record task f last verb note label tmp
  shift 2
  record="$state/.model-outage-forwarded"
  [ ! -L "$record" ] || return 0
  label=$(fm_outage_home_label "$home")
  for task in "$@"; do
    f="$state/$task.status"
    last=''
    [ ! -f "$f" ] || [ -L "$f" ] || last=$(fm_outage_last_model_error "$f")
    verb=${last%% *}
    note=${last#*\]:}
    note=${note#"${note%%[![:space:]]*}"}
    if [ -f "$record" ] && grep -qxF -- "$task" "$record" 2>/dev/null; then
      [ "$verb" != blocked ] || continue
      if [ ! -f "$f" ]; then
        note="its status log is gone"
      elif [ "$verb" != resolved ]; then
        note="no longer blocked on a model error${verb:+ ($verb)}"
      fi
      fm_outage_parent_append "$home" "resolved [key=model-outage-$task]: worker $task in $label: $note"
      tmp="$record.tmp.$$"
      grep -vxF -- "$task" "$record" > "$tmp" 2>/dev/null
      mv -f "$tmp" "$record" 2>/dev/null || rm -f "$tmp" 2>/dev/null
    elif [ "$verb" = blocked ]; then
      fm_outage_parent_append "$home" "blocked [key=model-outage-$task]: worker $task in $label: $note"
      printf '%s\n' "$task" >> "$record" 2>/dev/null || true
    fi
  done
  return 0
}

# Watcher hook over the changed status files. A second mate home forwards each
# changed worker's model-error blocker and resolution to its parent as
# model-outage-<task>; the main home evaluates its alarm when a changed file
# ends on an outage line. Never fails its caller.
fm_outage_signal_scan() {  # <home> <state-dir> <file>...
  local home=$1 state=$2 f evaluate=0
  local -a outage_tasks=()
  shift 2
  if ! fm_root_is_secondmate_home "$home"; then
    for f in "$@"; do
      case "$f" in *.status) ;; *) continue ;; esac
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      case "$(grep -v '^[[:space:]]*$' "$f" 2>/dev/null | tail -1)" in
        'blocked [key=model-error]:'*|'resolved [key=model-error]:'*|'blocked [key=model-outage'*|'resolved [key=model-outage'*)
          evaluate=1
          break
          ;;
      esac
    done
    [ "$evaluate" = 0 ] || fm_outage_alarm_evaluate "$home" "$state"
    return 0
  fi
  for f in "$@"; do
    case "$f" in "$state"/*.status) outage_tasks+=("$(basename "$f" .status)") ;; esac
  done
  [ "${#outage_tasks[@]}" -eq 0 ] || fm_outage_forward_workers "$home" "$state" "${outage_tasks[@]}"
  return 0
}

# The watcher's scheduled check (bin/fm-watch.sh, every FM_CHECK_INTERVAL): the
# main home evaluates its summary alarm, and a second mate home re-checks every
# remembered forwarded worker, so a worker torn down or closed between scans
# still resolves its parent key. Never fails its caller.
fm_outage_check() {  # <home> <state-dir>
  local home=$1 state=$2 task
  local -a outage_tasks=()
  if ! fm_root_is_secondmate_home "$home"; then
    fm_outage_alarm_evaluate "$home" "$state"
    return 0
  fi
  [ -f "$state/.model-outage-forwarded" ] && [ ! -L "$state/.model-outage-forwarded" ] || return 0
  while IFS= read -r task; do
    [ -z "$task" ] || outage_tasks+=("$task")
  done < "$state/.model-outage-forwarded"
  [ "${#outage_tasks[@]}" -eq 0 ] || fm_outage_forward_workers "$home" "$state" "${outage_tasks[@]}"
  return 0
}
