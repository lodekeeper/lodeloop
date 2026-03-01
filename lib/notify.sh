#!/usr/bin/env bash
# Notification — sends completion/failure alerts

write_result() {
  local file="$1"
  local status="$2"
  local iterations="$3"
  local completed="$4"
  local total="$5"
  local duration="$6"
  local error="$7"

  cat > "$file" << RESULT
{
  "status": "$status",
  "iterations": $iterations,
  "stories_completed": $completed,
  "stories_total": $total,
  "duration_seconds": $duration,
  "last_error": "$error",
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
RESULT
}

send_notification() {
  local cmd="$1"
  local status="$2"
  local iterations="$3"
  local stories="$4"

  [[ -z "$cmd" ]] && return 0

  # Replace placeholders
  cmd="${cmd//\{status\}/$status}"
  cmd="${cmd//\{iterations\}/$iterations}"
  cmd="${cmd//\{stories\}/$stories}"

  eval "$cmd" 2>/dev/null || true
}
