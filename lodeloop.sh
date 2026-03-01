#!/usr/bin/env bash
# lodeloop — Autonomous coding agent loop
# Wraps AI coding CLIs (Codex, Claude) in a verification loop
# until all task stories pass or a circuit breaker trips.
#
# Usage: lodeloop [OPTIONS] <task.json>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="0.1.0"

# Source library modules
source "$SCRIPT_DIR/lib/circuit_breaker.sh"
source "$SCRIPT_DIR/lib/progress.sh"
source "$SCRIPT_DIR/lib/verify.sh"
source "$SCRIPT_DIR/lib/notify.sh"
source "$SCRIPT_DIR/lib/prompt.sh"

# ─── Defaults ───────────────────────────────────────────────────────────────
MAX_ITERATIONS="${LODELOOP_MAX_ITER:-20}"
AGENT="${LODELOOP_AGENT:-codex}"
ITER_TIMEOUT="${LODELOOP_TIMEOUT:-600}"
NOTIFY_CMD=""
DRY_RUN=false
RESUME=false
RESET=false
STATUS_ONLY=false
VERBOSE=false
TASK_FILE=""

# ─── Usage ──────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
lodeloop v${VERSION} — Autonomous coding agent loop

Usage: lodeloop [OPTIONS] <task.json>

Arguments:
  <task.json>             Path to task file

Options:
  -n, --max-iterations N  Maximum iterations (default: ${MAX_ITERATIONS})
  -a, --agent AGENT       Agent: codex|claude (default: ${AGENT})
  -t, --timeout SECS      Per-iteration timeout (default: ${ITER_TIMEOUT})
  --notify CMD            Command on completion ({status}, {iterations}, {stories} placeholders)
  --dry-run               Print the prompt for iteration 1 and exit
  --resume                Resume from existing progress (skip completed stories)
  --reset                 Reset circuit breaker, progress, and state
  --status                Show current loop status and exit
  --verbose               Stream agent output to terminal
  -h, --help              Show this help
  -v, --version           Show version

Environment:
  LODELOOP_AGENT          Default agent
  LODELOOP_MAX_ITER       Default max iterations
  LODELOOP_TIMEOUT        Default per-iteration timeout
EOF
}

# ─── Argument Parsing ───────────────────────────────────────────────────────
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n|--max-iterations) MAX_ITERATIONS="$2"; shift 2 ;;
      -a|--agent) AGENT="$2"; shift 2 ;;
      -t|--timeout) ITER_TIMEOUT="$2"; shift 2 ;;
      --notify) NOTIFY_CMD="$2"; shift 2 ;;
      --dry-run) DRY_RUN=true; shift ;;
      --resume) RESUME=true; shift ;;
      --reset) RESET=true; shift ;;
      --status) STATUS_ONLY=true; shift ;;
      --verbose) VERBOSE=true; shift ;;
      -h|--help) usage; exit 0 ;;
      -v|--version) echo "lodeloop v${VERSION}"; exit 0 ;;
      -*) echo "Error: Unknown option $1" >&2; usage; exit 1 ;;
      *) TASK_FILE="$1"; shift ;;
    esac
  done

  if [[ -z "$TASK_FILE" ]]; then
    echo "Error: task file required" >&2; usage; exit 1
  fi
  if [[ ! -f "$TASK_FILE" ]]; then
    echo "Error: task file not found: $TASK_FILE" >&2; exit 1
  fi
  if [[ "$AGENT" != "codex" && "$AGENT" != "claude" ]]; then
    echo "Error: agent must be 'codex' or 'claude', got '$AGENT'" >&2; exit 1
  fi
}

# ─── Resolve Paths ──────────────────────────────────────────────────────────
resolve_paths() {
  TASK_FILE="$(cd "$(dirname "$TASK_FILE")" && pwd)/$(basename "$TASK_FILE")"
  WORKDIR=$(jq -r '.workdir // ""' "$TASK_FILE")
  if [[ -z "$WORKDIR" || "$WORKDIR" == "null" ]]; then
    WORKDIR="$(dirname "$TASK_FILE")"
  fi
  WORKDIR="${WORKDIR/#\~/$HOME}"
  STATE_DIR="$WORKDIR/.lodeloop"
  mkdir -p "$STATE_DIR/logs"
  PROGRESS_FILE="$STATE_DIR/progress.md"
  CIRCUIT_FILE="$STATE_DIR/circuit.json"
  RESULT_FILE="$STATE_DIR/result.json"
}

# ─── Handle Reset / Status ──────────────────────────────────────────────────
handle_reset() {
  if [[ "$RESET" == true ]]; then
    echo "🔄 Resetting lodeloop state..."
    rm -f "$CIRCUIT_FILE" "$RESULT_FILE"
    [[ -f "$PROGRESS_FILE" ]] && rm -f "$PROGRESS_FILE"
    local tmp=$(mktemp)
    jq '.stories[] |= (.passes = false | .notes = "")' "$TASK_FILE" > "$tmp" && mv "$tmp" "$TASK_FILE"
    echo "✅ Reset complete"
    exit 0
  fi
}

handle_status() {
  if [[ "$STATUS_ONLY" == true ]]; then
    echo "═══════════════════════════════════════════════"
    echo "  lodeloop status"
    echo "═══════════════════════════════════════════════"
    local total=$(jq '.stories | length' "$TASK_FILE")
    local done=$(jq '[.stories[] | select(.passes == true)] | length' "$TASK_FILE")
    local feature=$(jq -r '.feature // .project // "unknown"' "$TASK_FILE")
    echo "Feature:    $feature"
    echo "Progress:   $done / $total stories"
    if [[ -f "$CIRCUIT_FILE" ]]; then
      echo "Circuit:    $(jq -r '.state' "$CIRCUIT_FILE") (no-progress: $(jq -r '.consecutive_no_progress' "$CIRCUIT_FILE"))"
    else
      echo "Circuit:    Not started"
    fi
    if [[ -f "$RESULT_FILE" ]]; then
      echo "Last run:   $(jq -r '.status' "$RESULT_FILE") ($(jq -r '.iterations' "$RESULT_FILE") iterations)"
    fi
    if [[ -f "$PROGRESS_FILE" ]]; then
      echo ""; echo "─── Recent Progress ───"; tail -20 "$PROGRESS_FILE"
    fi
    exit 0
  fi
}

# ─── Run Agent ──────────────────────────────────────────────────────────────
run_agent() {
  local prompt="$1"
  local iteration="$2"
  local output_file="$STATE_DIR/logs/iteration_${iteration}.log"
  local prompt_file="$STATE_DIR/logs/prompt_${iteration}.md"
  echo "$prompt" > "$prompt_file"
  echo "🤖 Running $AGENT (iteration $iteration)..."

  local exit_code=0

  # Setup NVM only if codex is not already in PATH
  local nvm_setup=""
  if [[ "$AGENT" == "codex" ]] && ! command -v codex &>/dev/null; then
    nvm_setup="source ~/.nvm/nvm.sh 2>/dev/null; nvm use 24 2>/dev/null;"
  fi

  case "$AGENT" in
    codex)
      if [[ "$VERBOSE" == true ]]; then
        timeout "$ITER_TIMEOUT" bash -c "${nvm_setup} codex exec --full-auto \"\$1\"" _ "$prompt" 2>&1 | tee "$output_file" || exit_code=$?
      else
        timeout "$ITER_TIMEOUT" bash -c "${nvm_setup} codex exec --full-auto \"\$1\"" _ "$prompt" > "$output_file" 2>&1 || exit_code=$?
      fi
      ;;
    claude)
      if [[ "$VERBOSE" == true ]]; then
        timeout "$ITER_TIMEOUT" claude -p "$prompt" --allowedTools "Bash(.*)" "Read" "Write" "Edit" 2>&1 | tee "$output_file" || exit_code=$?
      else
        timeout "$ITER_TIMEOUT" claude -p "$prompt" --allowedTools "Bash(.*)" "Read" "Write" "Edit" > "$output_file" 2>&1 || exit_code=$?
      fi
      ;;
  esac

  if [[ $exit_code -eq 124 ]]; then
    echo "⏱️  Agent timed out after ${ITER_TIMEOUT}s"
  elif [[ $exit_code -ne 0 ]]; then
    echo "⚠️  Agent exited with code $exit_code"
  fi
  return 0
}

# ─── Main Loop ──────────────────────────────────────────────────────────────
main() {
  parse_args "$@"
  resolve_paths
  handle_reset
  handle_status

  init_circuit_breaker "$CIRCUIT_FILE"
  if [[ "$RESUME" != true ]]; then
    init_progress "$PROGRESS_FILE"
  fi

  local project feature total_stories start_time
  project=$(jq -r '.project // "project"' "$TASK_FILE")
  feature=$(jq -r '.feature // "feature"' "$TASK_FILE")
  total_stories=$(jq '.stories | length' "$TASK_FILE")
  start_time=$(date +%s)

  echo ""
  echo "═══════════════════════════════════════════════"
  echo "  lodeloop v${VERSION}"
  echo "  Project:    $project"
  echo "  Feature:    $feature"
  echo "  Agent:      $AGENT"
  echo "  Stories:    $total_stories"
  echo "  Max iter:   $MAX_ITERATIONS"
  echo "  Workdir:    $WORKDIR"
  echo "═══════════════════════════════════════════════"
  echo ""

  if [[ "$DRY_RUN" == true ]]; then
    build_prompt "$TASK_FILE" "$PROGRESS_FILE" "$SCRIPT_DIR" "" "$WORKDIR"
    exit 0
  fi

  cd "$WORKDIR"
  local last_failure_context=""

  for i in $(seq 1 "$MAX_ITERATIONS"); do
    echo ""
    echo "───────────────────────────────────────────────"
    echo "  Iteration $i / $MAX_ITERATIONS"
    echo "───────────────────────────────────────────────"

    local remaining
    remaining=$(jq '[.stories[] | select(.passes != true)] | length' "$TASK_FILE")
    if [[ "$remaining" -eq 0 ]]; then
      echo "🎉 All $total_stories stories complete!"
      local end_time=$(($(date +%s) - start_time))
      local completed=$total_stories
      write_result "$RESULT_FILE" "complete" "$i" "$completed" "$total_stories" "$end_time" ""
      send_notification "$NOTIFY_CMD" "complete" "$i" "$total_stories"
      exit 0
    fi
    echo "📋 Stories remaining: $remaining / $total_stories"

    if ! can_execute "$CIRCUIT_FILE"; then
      echo "🚨 Circuit breaker is OPEN — aborting"
      local reason=$(jq -r '.reason // "unknown"' "$CIRCUIT_FILE")
      local end_time=$(($(date +%s) - start_time))
      local completed=$(jq '[.stories[] | select(.passes == true)] | length' "$TASK_FILE")
      write_result "$RESULT_FILE" "circuit_breaker" "$i" "$completed" "$total_stories" "$end_time" "$reason"
      send_notification "$NOTIFY_CMD" "circuit_breaker" "$i" "$total_stories"
      exit 1
    fi

    local start_sha
    start_sha=$(git rev-parse HEAD 2>/dev/null || echo "none")

    local prompt
    prompt=$(build_prompt "$TASK_FILE" "$PROGRESS_FILE" "$SCRIPT_DIR" "$last_failure_context" "$WORKDIR")

    run_agent "$prompt" "$i"

    # Check git progress
    local current_sha files_changed uncommitted
    current_sha=$(git rev-parse HEAD 2>/dev/null || echo "none")
    files_changed=0
    if [[ "$start_sha" != "none" && "$current_sha" != "none" && "$start_sha" != "$current_sha" ]]; then
      files_changed=$(git diff --name-only "$start_sha" "$current_sha" 2>/dev/null | wc -l | tr -d ' ')
    fi
    uncommitted=$({ git diff --name-only 2>/dev/null; git diff --name-only --cached 2>/dev/null; } | sort -u | wc -l | tr -d ' ')
    files_changed=$((files_changed + uncommitted))

    # Run verification
    local verify_result=0 verify_output=""
    verify_output=$(run_verification "$TASK_FILE" "$WORKDIR" 2>&1) || verify_result=$?

    if [[ $verify_result -eq 0 ]]; then
      echo "✅ Verification passed"
      last_failure_context=""

      # Auto-commit if agent left uncommitted changes
      if [[ $uncommitted -gt 0 ]]; then
        local story_id
        story_id=$(jq -r '[.stories[] | select(.passes != true)] | sort_by(.priority // 999) | .[0].id // "work"' "$TASK_FILE")
        git add -A
        git commit -m "feat($project): $story_id" --no-gpg-sign 2>/dev/null || true
        files_changed=$((files_changed > 0 ? files_changed : 1))
      fi

      # Mark first incomplete story as done
      local story_id
      story_id=$(jq -r '[.stories[] | select(.passes != true)] | sort_by(.priority // 999) | .[0].id // ""' "$TASK_FILE")
      if [[ -n "$story_id" && "$story_id" != "null" ]]; then
        local tmp=$(mktemp)
        jq "(.stories[] | select(.id == \"$story_id\")).passes = true" "$TASK_FILE" > "$tmp" && mv "$tmp" "$TASK_FILE"
        echo "📝 Marked $story_id as complete"
      fi
      append_progress "$PROGRESS_FILE" "$i" "$story_id" "passed" "$files_changed"
    else
      echo "❌ Verification failed"
      last_failure_context="$verify_output"
      append_progress "$PROGRESS_FILE" "$i" "N/A" "failed: $(echo "$verify_output" | tail -3)" "$files_changed"
    fi

    # Update circuit breaker
    local has_errors=$([[ $verify_result -ne 0 ]] && echo "true" || echo "false")
    if ! record_loop_result "$CIRCUIT_FILE" "$i" "$files_changed" "$has_errors"; then
      echo "🚨 Circuit breaker tripped!"
      local reason=$(jq -r '.reason // "stagnation"' "$CIRCUIT_FILE")
      local end_time=$(($(date +%s) - start_time))
      local completed=$(jq '[.stories[] | select(.passes == true)] | length' "$TASK_FILE")
      write_result "$RESULT_FILE" "circuit_breaker" "$i" "$completed" "$total_stories" "$end_time" "$reason"
      send_notification "$NOTIFY_CMD" "circuit_breaker" "$i" "$total_stories"
      exit 1
    fi

    sleep 2
  done

  echo ""; echo "⚠️  Reached max iterations ($MAX_ITERATIONS)"
  local end_time=$(($(date +%s) - start_time))
  local completed=$(jq '[.stories[] | select(.passes == true)] | length' "$TASK_FILE")
  write_result "$RESULT_FILE" "max_iterations" "$MAX_ITERATIONS" "$completed" "$total_stories" "$end_time" ""
  send_notification "$NOTIFY_CMD" "max_iterations" "$MAX_ITERATIONS" "$total_stories"
  exit 1
}

main "$@"
