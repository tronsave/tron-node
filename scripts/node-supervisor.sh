#!/bin/bash
set -uo pipefail

poll="${WATCHDOG_POLL_SEC:-1}"
max_restarts="${WATCHDOG_MAX_RESTARTS:-2}"
restart_stall="${WATCHDOG_RESTART_STALL_SEC:-120}"
start_limit="${WATCHDOG_START_SEC:-1800}"
silent_limit="${WATCHDOG_SILENT_SEC:-600}"
reset_after="${WATCHDOG_RESET_SEC:-3600}"
stop_limit="${WATCHDOG_STOP_SEC:-280}"
references="${WATCHDOG_REFERENCE_URLS:-}"
state_file="${HEALTH_STATE_FILE:-/tmp/node-health}"
own_url="http://127.0.0.1:${HTTP_PORT:-8090}"

child=""
stopping=false
phase=starting
head_number=""
advanced_at=0
restarts=0

say() { echo "node-supervisor: $*"; }
now() { local up; read -r up _ < /proc/uptime; echo "${up%%.*}"; }

save_state() {
  printf '%s %s %s\n' "$phase" "$advanced_at" "$restarts" > "${state_file}.new" \
    && mv -f "${state_file}.new" "$state_file"
}

read_head() {
  curl -sf -m "$2" -X POST "${1%/}/wallet/getnowblock" \
    | grep -o '"number":[0-9]*' | head -1 | cut -d: -f2
}

pause() { sleep "$1" & wait $! 2> /dev/null; }

alive() { [ -n "$child" ] && kill -0 "$child" 2> /dev/null; }

on_stop() {
  stopping=true
  alive && kill -TERM "$child" 2> /dev/null
}
trap on_stop TERM INT

reap() {
  local code=0
  while :; do
    wait "$child"; code=$?
    alive || break
  done
  return "$code"
}

start_child() {
  head_number=""
  started_at=$(now)
  answered_at=$started_at
  running_since=""
  held=false
  "$@" &
  child=$!
  [ "$stopping" = true ] && kill -TERM "$child" 2> /dev/null
}

stop_child() {
  local deadline=$(( $(now) + stop_limit ))
  kill -TERM "$child" 2> /dev/null
  while alive && [ "$stopping" = false ] && [ "$(now)" -lt "$deadline" ]; do pause 1; done
  if [ "$stopping" = false ] && alive; then
    say "java did not stop within ${stop_limit}s, killing it"
    kill -KILL "$child" 2> /dev/null
  fi
  reap
}

network_moves() {
  [ -n "$references" ] || return 0
  local url number list
  IFS=',' read -ra list <<< "$references"
  for url in "${list[@]}"; do
    number=$(read_head "${url// /}" 3)
    [ -n "$number" ] && [ "$number" -gt "${head_number:-0}" ] && return 0
  done
  return 1
}

declare_dead() {
  phase=dead
  save_state
  say "DEAD: $1; ${restarts} restarts did not help. Restart the container by hand to try again"
  while [ "$stopping" = false ]; do pause 60; done
  exit 1
}

next_attempt() {
  local reason="$1"
  shift
  [ "$restarts" -lt "$max_restarts" ] || declare_dead "$reason"
  restarts=$((restarts + 1))
  phase=restarting
  save_state
  say "restart ${restarts}/${max_restarts}: ${reason}"
  start_child "$@"
}

fail_attempt() {
  local reason="$1"
  shift
  if ! network_moves; then
    [ "$held" = true ] || say "not restarting (${reason}): no reference node is ahead of this one"
    held=true
    return
  fi
  phase=restarting
  save_state
  say "stopping java: ${reason}"
  stop_child
  [ "$stopping" = true ] && exit 0
  next_attempt "$reason" "$@"
}

for name in poll max_restarts restart_stall start_limit silent_limit reset_after stop_limit; do
  [[ "${!name}" =~ ^[0-9]+$ ]] || { echo "ERROR: watchdog setting ${name} must be a non-negative integer (got '${!name}')" >&2; exit 1; }
done
[ "$poll" -gt 0 ] || poll=1

save_state
start_child "$@"
while :; do
  pause "$poll"
  if ! alive; then
    reap; code=$?
    [ "$stopping" = true ] && exit "$code"
    say "java exited with code ${code}"
    [ "$max_restarts" -gt 0 ] || exit "$code"
    phase=restarting
    save_state
    next_attempt "java exited with code ${code}" "$@"
    continue
  fi
  if [ "$stopping" = true ]; then
    reap
    exit $?
  fi

  number=$(read_head "$own_url" 10)
  time=$(now)
  [ -n "$number" ] && answered_at=$time
  if [ -n "$number" ] && [ "$number" != "$head_number" ]; then
    if [ -n "$head_number" ]; then
      [ "$phase" = running ] || say "head block is moving (block ${number})"
      phase=running
      advanced_at=$time
      held=false
      [ -n "$running_since" ] || running_since=$time
    fi
    head_number=$number
  fi
  save_state

  if [ "$phase" = running ]; then
    stall=$((time - advanced_at))
    silent=$((time - answered_at))
    [ $((stall * 2)) -ge "$restart_stall" ] && running_since=""
    if [ "$restarts" -gt 0 ] && [ -n "$running_since" ] && [ $((advanced_at - running_since)) -ge "$reset_after" ]; then
      say "stable for ${reset_after}s, restart counter reset"
      restarts=0
    fi
    if [ "$max_restarts" -gt 0 ] && [ "$silent" -ge "$silent_limit" ]; then
      fail_attempt "HTTP API has given no valid answer for ${silent}s" "$@"
    elif [ "$max_restarts" -gt 0 ] && [ "$silent" -eq 0 ] && [ "$stall" -ge "$restart_stall" ]; then
      fail_attempt "head block ${head_number} has not moved for ${stall}s" "$@"
    fi
  elif [ "$phase" = restarting ] && [ $((time - started_at)) -ge "$start_limit" ]; then
    fail_attempt "head block did not move within ${start_limit}s after the restart" "$@"
  fi
done
