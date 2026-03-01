#!/usr/bin/env bash
# Notification — sends completion/failure alerts
# No eval — passes values as environment variables

write_result() {
  local file="$1"
  local status="$2"
  local iterations="$3"
  local completed="$4"
  local total="$5"
  local duration="$6"
  local error="$7"

  local json
  json=$(jq -n \
    --arg status "$status" \
    --argjson iterations "$iterations" \
    --argjson completed "$completed" \
    --argjson total "$total" \
    --argjson duration "$duration" \
    --arg error "$error" \
    --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{
      status: $status,
      iterations: $iterations,
      stories_completed: $completed,
      stories_total: $total,
      duration_seconds: $duration,
      last_error: $error,
      timestamp: $timestamp
    }')

  local tmp
  tmp=$(mktemp "${file}.tmp.XXXX")
  printf '%s' "$json" > "$tmp" && mv -f "$tmp" "$file"
}

send_notification() {
  local cmd="$1"
  local status="$2"
  local iterations="$3"
  local stories="$4"

  [[ -z "$cmd" ]] && return 0

  # Pass values as env vars instead of eval with string interpolation
  LODELOOP_STATUS="$status" \
  LODELOOP_ITERATIONS="$iterations" \
  LODELOOP_STORIES="$stories" \
    bash -c "$cmd" 2>/dev/null || true
}
