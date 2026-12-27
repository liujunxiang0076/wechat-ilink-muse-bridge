#!/usr/bin/env bash
# Warm wait: after sending a reply (or prewarming), the worker stays
# alive instead of exiting, so follow-up messages are handled by the
# already-warm worker (context loaded) instead of paying a cold start.
#
# PILOT daytime-resident trial (2026-12-27, user-approved):
#   08:00-23:00 Asia/Shanghai: no idle timeout. The wait runs until
#     the next even-hour boundary (10:00, 12:00, ..., 22:00) or 23:00,
#     whichever is sooner, then exits TOTAL_CAP. A prewarm cron every
#     2 hours from 08:00 starts the next resident worker (pre-reads
#     MEMORY.md), so sessions rotate ~every 2 hours and context does
#     not grow all day. Messages landing in the rotation gap cold-wake
#     via the hook as before — nothing is lost.
#   Night (23:00-08:00): idle 600s / total 1800s, as before.
#   Set ILINK_WARM_DAY_RESIDENT=0 to roll back to idle/total always.
#
# Protocol: this script owns $STATE_DIR/ilink-warm.json
# ({since, activity, heartbeat, until, mode}). While the heartbeat is
# fresh (<=45s) and until is in the future, the hook script does NOT
# wake a second worker for newly landed batches — this waiter sees the
# pending file within seconds and the worker claims it. If the worker
# dies, the heartbeat goes stale and the hook resumes normal waking.
#
# Prints exactly one line:
#   NEW_MESSAGES  batch waiting in pending queue — claim and handle it
#   IDLE_TIMEOUT  night idle window elapsed — exit quietly
#   TOTAL_CAP     rotation boundary / 23:00 / night total cap — exit
#   KILL_SWITCH   kill switch present — exit, marker removed
#   ALREADY_WARM  another worker's heartbeat is fresh — exit at once
#                 (prewarm duplicate guard; never two resident workers)
#
# Env: ILINK_HOOK_STATE_DIR (legacy ILINK_HOOK_STATE),
#      ILINK_WARM_IDLE (600), ILINK_WARM_TOTAL (1800),
#      ILINK_WARM_POLL (2), ILINK_WARM_DAY_RESIDENT (1),
#      ILINK_WARM_FAKE_EPOCH (tests only: pretend this is now;
#      the wait still uses real sleep, so use small IDLE/TOTAL).
set -uo pipefail
umask 077

STATE_DIR=${ILINK_HOOK_STATE_DIR:-${ILINK_HOOK_STATE:-$HOME/workspace/wechat-bridge-pilot/state}}
BRIDGE=${ILINK_DATA_DIR:-$HOME/workspace/wechat-bridge-pilot/data}
WARM=$STATE_DIR/ilink-warm.json
PENDING=$STATE_DIR/ilink-pending.json
IDLE=${ILINK_WARM_IDLE:-600}
TOTAL=${ILINK_WARM_TOTAL:-1800}
POLL=${ILINK_WARM_POLL:-2}
RESIDENT=${ILINK_WARM_DAY_RESIDENT:-1}
mkdir -p "$STATE_DIR"

REAL_START=$(date +%s)
now_s() {
  if [ -n "${ILINK_WARM_FAKE_EPOCH:-}" ]; then
    echo $((ILINK_WARM_FAKE_EPOCH + $(date +%s) - REAL_START))
  else date +%s; fi
}
# Seconds since local midnight (Asia/Shanghai) for an epoch.
local_secs() {
  local hms
  hms=$(TZ=Asia/Shanghai date -d "@$1" '+%H %M %S' 2>/dev/null) || hms="0 0 0"
  set -- $hms
  echo $((10#$1 * 3600 + 10#$2 * 60 + 10#$3))
}

start=$(now_s)
lsec=$(local_secs "$start")
day_start=$((start - lsec + 8 * 3600))
day_end=$((start - lsec + 23 * 3600))
mode=night
cap=0
if [ "$RESIDENT" = "1" ] && [ "$start" -ge "$day_start" ] && [ "$start" -lt "$day_end" ]; then
  mode=day
  # Next even-hour boundary strictly after now, capped at 23:00.
  boundary=$((start - lsec + (lsec / 7200 + 1) * 7200))
  cap=$boundary
  [ "$cap" -gt "$day_end" ] && cap=$day_end
fi

# Continue `since` from a fresh marker (same worker, successive waits);
# a stale marker is a dead session. A fresh marker whose session cap
# is still ahead AND was not written by this worker's previous wait
# would mean another resident worker — but successive waits of the
# same worker also see a fresh marker, so ownership is tracked by pid
# file: only the recorded owner may continue; others exit ALREADY_WARM.
OWNER_FILE=$STATE_DIR/ilink-warm-owner.pid
since=$start
if [ -f "$WARM" ]; then
  prev=$(jq -r '.since // empty' "$WARM" 2>/dev/null || true)
  prev_hb=$(jq -r '.heartbeat // 0' "$WARM" 2>/dev/null || echo 0)
  prev_until=$(jq -r '.until // 0' "$WARM" 2>/dev/null || echo 0)
  case "$prev_hb" in ''|*[!0-9]*) prev_hb=0 ;; esac
  case "$prev_until" in ''|*[!0-9]*) prev_until=0 ;; esac
  owner_pid=$(cat "$OWNER_FILE" 2>/dev/null || echo "")
  # Owner identity: the worker shell that launched us. $$ is this
  # script; the worker passes ILINK_WARM_OWNER (its session tag) so
  # successive waits from the same worker match. Without a tag, a
  # fresh marker is treated as another worker (prewarm guard).
  if [ $((start - prev_hb)) -le 45 ] && [ "$prev_until" -gt "$start" ]; then
    if [ -n "${ILINK_WARM_OWNER:-}" ] && [ "$owner_pid" = "$ILINK_WARM_OWNER" ]; then
      [ -n "$prev" ] && since=$prev
    elif [ -n "${ILINK_WARM_OWNER:-}" ] && [ -z "$owner_pid" ]; then
      [ -n "$prev" ] && since=$prev
    else
      echo ALREADY_WARM
      exit 0
    fi
  fi
fi
[ -n "${ILINK_WARM_OWNER:-}" ] && printf '%s' "$ILINK_WARM_OWNER" > "$OWNER_FILE"

activity=$start
if [ "$mode" = "day" ]; then
  deadline=$cap
else
  cap=$((since + TOTAL))
  deadline=$((activity + IDLE))
  [ "$deadline" -gt "$cap" ] && deadline=$cap
fi

write_marker() {
  local tmp="$WARM.tmp.$$"
  jq -n --argjson s "$since" --argjson a "$activity" \
        --argjson h "$(now_s)" --argjson u "$cap" --arg m "$mode" \
        '{since: $s, activity: $a, heartbeat: $h, until: $u, mode: $m}' \
        > "$tmp" 2>/dev/null && mv "$tmp" "$WARM" 2>/dev/null || true
}
write_marker

while :; do
  n=$(now_s)
  if [ -f "$BRIDGE/KILL_SWITCH" ]; then
    rm -f "$WARM" "$OWNER_FILE"
    echo KILL_SWITCH
    exit 0
  fi
  if [ -s "$PENDING" ]; then
    cnt=$(jq '[.msgs[]?] | length' "$PENDING" 2>/dev/null || echo 0)
    if [ "${cnt:-0}" -gt 0 ] 2>/dev/null; then
      echo NEW_MESSAGES
      exit 0
    fi
  fi
  if [ "$n" -ge "$deadline" ]; then
    rm -f "$WARM" "$OWNER_FILE"
    if [ "$mode" = "day" ] || [ "$n" -ge "$cap" ]; then echo TOTAL_CAP;
    else echo IDLE_TIMEOUT; fi
    exit 0
  fi
  write_marker
  sleep "$POLL"
done
