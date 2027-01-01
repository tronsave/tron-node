#!/bin/bash
# Container healthcheck: java runs, the HTTP API answers, the head block keeps moving and is recent.
# HEALTH_STALL_SEC=0 skips the "keeps moving" check, HEALTH_MAX_LAG_SEC=0 skips the "recent" check.
set -uo pipefail

max_lag="${HEALTH_MAX_LAG_SEC:-300}"
max_stall="${HEALTH_STALL_SEC:-10}"
state_file="${HEALTH_STATE_FILE:-/tmp/node-health}"

read -r phase advanced_at restarts < "$state_file" || { echo "no state from node-supervisor"; exit 1; }
if [ "$max_stall" -gt 0 ] 2> /dev/null; then
  [ "$phase" = running ] || { echo "node is ${phase} (restarts: ${restarts})"; exit 1; }
  read -r up _ < /proc/uptime
  stall=$(( ${up%%.*} - advanced_at ))
  [ "$stall" -le "$max_stall" ] || { echo "head block has not moved for ${stall}s (limit ${max_stall}s)"; exit 1; }
fi

body=$(curl -sf -m 8 -X POST "http://127.0.0.1:${HTTP_PORT:-8090}/wallet/getnowblock") || { echo "HTTP API does not answer"; exit 1; }
[ "$max_lag" -gt 0 ] 2> /dev/null || exit 0

# The first "timestamp" in the response is the block header's (milliseconds).
ts=$(printf '%s' "$body" | grep -o '"timestamp":[0-9]*' | head -1 | cut -d: -f2)
[ -n "$ts" ] || exit 1
lag=$(( $(date +%s) - ts / 1000 ))
[ "$lag" -le "$max_lag" ] || { echo "head block is ${lag}s old (limit ${max_lag}s)"; exit 1; }
