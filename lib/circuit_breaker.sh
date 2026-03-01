#!/usr/bin/env bash
# Circuit breaker — detects stagnation and halts the loop
# States: CLOSED (normal) → HALF_OPEN (monitoring) → OPEN (halted)

CB_NO_PROGRESS_THRESHOLD=${CB_NO_PROGRESS_THRESHOLD:-3}
CB_SAME_ERROR_THRESHOLD=${CB_SAME_ERROR_THRESHOLD:-5}

init_circuit_breaker() {
  local file="$1"
  if [[ ! -f "$file" ]]; then
    cat > "$file" << CBJSON
{
  "state": "CLOSED",
  "consecutive_no_progress": 0,
  "consecutive_same_error": 0,
  "last_progress_iteration": 0,
  "total_opens": 0,
  "reason": ""
}
CBJSON
  fi
}

can_execute() {
  local file="$1"
  [[ ! -f "$file" ]] && return 0
  local state
  state=$(jq -r '.state' "$file" 2>/dev/null || echo "CLOSED")
  [[ "$state" != "OPEN" ]]
}

record_loop_result() {
  local file="$1"
  local iteration="$2"
  local files_changed="$3"
  local has_errors="$4"

  local data
  data=$(cat "$file")
  local state no_prog same_err total_opens
  state=$(echo "$data" | jq -r '.state')
  no_prog=$(echo "$data" | jq -r '.consecutive_no_progress')
  same_err=$(echo "$data" | jq -r '.consecutive_same_error')
  total_opens=$(echo "$data" | jq -r '.total_opens')

  # Progress detection
  if [[ "$files_changed" -gt 0 ]]; then
    no_prog=0
  else
    no_prog=$((no_prog + 1))
  fi

  # Error tracking
  if [[ "$has_errors" == "true" ]]; then
    same_err=$((same_err + 1))
  else
    same_err=0
  fi

  # State transitions
  local new_state="$state"
  local reason=""

  case "$state" in
    CLOSED)
      if [[ $no_prog -ge $CB_NO_PROGRESS_THRESHOLD ]]; then
        new_state="OPEN"
        reason="No progress in $no_prog consecutive iterations"
      elif [[ $same_err -ge $CB_SAME_ERROR_THRESHOLD ]]; then
        new_state="OPEN"
        reason="Same error repeated $same_err times"
      elif [[ $no_prog -ge 2 ]]; then
        new_state="HALF_OPEN"
        reason="Monitoring: $no_prog iterations without progress"
      fi
      ;;
    HALF_OPEN)
      if [[ "$files_changed" -gt 0 ]]; then
        new_state="CLOSED"
        reason="Progress detected, recovered"
      elif [[ $no_prog -ge $CB_NO_PROGRESS_THRESHOLD ]]; then
        new_state="OPEN"
        reason="No recovery after $no_prog iterations"
      fi
      ;;
    OPEN)
      reason="Circuit breaker is open"
      ;;
  esac

  if [[ "$new_state" == "OPEN" && "$state" != "OPEN" ]]; then
    total_opens=$((total_opens + 1))
  fi

  local last_prog
  if [[ "$files_changed" -gt 0 ]]; then
    last_prog="$iteration"
  else
    last_prog=$(echo "$data" | jq -r '.last_progress_iteration')
  fi

  cat > "$file" << CBJSON
{
  "state": "$new_state",
  "consecutive_no_progress": $no_prog,
  "consecutive_same_error": $same_err,
  "last_progress_iteration": $last_prog,
  "total_opens": $total_opens,
  "reason": "$reason",
  "last_iteration": $iteration,
  "updated_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
CBJSON

  # Log transitions
  if [[ "$new_state" != "$state" ]]; then
    case "$new_state" in
      OPEN)     echo "🚨 CIRCUIT BREAKER → OPEN: $reason" ;;
      HALF_OPEN) echo "⚠️  CIRCUIT BREAKER → HALF_OPEN: $reason" ;;
      CLOSED)   echo "✅ CIRCUIT BREAKER → CLOSED: $reason" ;;
    esac
  fi

  [[ "$new_state" == "OPEN" ]] && return 1
  return 0
}
