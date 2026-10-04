#!/usr/bin/env bash
# lodeloop v0.2.0 — Autonomous coding agent loop
# Wraps AI coding CLIs (Codex, Claude) in a verification loop
# until all task stories pass or a circuit breaker trips.
#
# Usage: lodeloop [OPTIONS] <task.json>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="0.2.0"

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
  --notify CMD            Command on completion (env: \$LODELOOP_STATUS, \$LODELOOP_ITERATIONS, \$LODELOOP_STORIES)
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

# ─── Helpers ────────────────────────────────────────────────────────────────
require_arg() {
  local opt="$1"
  local val="${2-}"
  if [[ -z "$val" || "$val" == -* ]]; then
    echo "Error: $opt requires a value" >&2
    exit 1
  fi
}

check_dependencies() {
  local missing=()
  for cmd in jq git timeout; do
    command -v "$cmd" &>/dev/null || missing+=("$cmd")
  done
  if [[ "$AGENT" == "codex" ]]; then
    if ! command -v codex &>/dev/null; then
      # Check if NVM can provide it
      if [[ -f "$HOME/.nvm/nvm.sh" ]]; then
        source "$HOME/.nvm/nvm.sh" 2>/dev/null || true
        nvm use 24 2>/dev/null || true
      fi
      command -v codex &>/dev/null || missing+=("codex")
    fi
  elif [[ "$AGENT" == "claude" ]]; then
    command -v claude &>/dev/null || missing+=("claude")
  fi
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "Error: missing dependencies: ${missing[*]}" >&2
    exit 1
  fi
}

# Atomic JSON write — write to temp, validate, then mv
atomic_json_write() {
  local target="$1"
  local content="$2"
  local tmp
  tmp=$(mktemp "${target}.tmp.XXXX")
  printf '%s' "$content" > "$tmp"
  if ! jq -e . "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"
    echo "Error: invalid JSON would be written to $target" >&2
    return 1
  fi
  mv -f "$tmp" "$target"
}

# ─── Argument Parsing ───────────────────────────────────────────────────────
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n|--max-iterations) require_arg "$1" "${2-}"; MAX_ITERATIONS="$2"; shift 2 ;;
      -a|--agent) require_arg "$1" "${2-}"; AGENT="$2"; shift 2 ;;
      -t|--timeout) require_arg "$1" "${2-}"; ITER_TIMEOUT="$2"; shift 2 ;;
      --notify) require_arg "$1" "${2-}"; NOTIFY_CMD="$2"; shift 2 ;;
      --dry-run) DRY_RUN=true; shift ;;
      --resume) RESUME=true; shift ;;
      --reset) RESET=true; shift ;;
      --status) STATUS_ONLY=true; shift ;;
      --verbose) VERBOSE=true; shift ;;
      -h|--help) usage; exit 0 ;;
      -v|--version) echo "lodeloop v${VERSION}"; exit 0 ;;
      -*) echo "Error: Unknown option $1" >&2; usage; exit 1 ;;
      *)
        if [[ -n "$TASK_FILE" ]]; then
          echo "Error: multiple task files provided: '$TASK_FILE' and '$1'" >&2
          exit 1
        fi
        TASK_FILE="$1"; shift ;;
    esac
  done

  if [[ -z "$TASK_FILE" ]]; then
    echo "Error: task file required" >&2; usage; exit 1
  fi
  if [[ ! -f "$TASK_FILE" ]]; then
    echo "Error: task file not found: $TASK_FILE" >&2; exit 1
  fi
  # Validate numeric inputs
  [[ "$MAX_ITERATIONS" =~ ^[0-9]+$ ]] || { echo "Error: --max-iterations must be an integer" >&2; exit 1; }
  [[ "$ITER_TIMEOUT" =~ ^[0-9]+$ ]] || { echo "Error: --timeout must be an integer" >&2; exit 1; }
  if [[ "$AGENT" != "codex" && "$AGENT" != "claude" ]]; then
    echo "Error: agent must be 'codex' or 'claude', got '$AGENT'" >&2; exit 1
  fi
}

# ─── Resolve Paths ──────────────────────────────────────────────────────────
resolve_paths() {
  local task_dir
  task_dir="$(cd "$(dirname "$TASK_FILE")" && pwd)"
  TASK_FILE="$task_dir/$(basename "$TASK_FILE")"

  WORKDIR=$(jq -r '.workdir // empty' "$TASK_FILE" 2>/dev/null || echo "")
  if [[ -z "$WORKDIR" || "$WORKDIR" == "null" ]]; then
    WORKDIR="$task_dir"
  elif [[ "$WORKDIR" != /* && "$WORKDIR" != ~* ]]; then
    # Relative path — resolve relative to task file directory
    WORKDIR="$task_dir/$WORKDIR"
  fi
  WORKDIR="${WORKDIR/#\~/$HOME}"

  if [[ ! -d "$WORKDIR" ]]; then
    echo "Error: workdir does not exist: $WORKDIR" >&2
    exit 1
  fi

  STATE_DIR="$WORKDIR/.lodeloop"
  mkdir -p "$STATE_DIR/logs"
  PROGRESS_FILE="$STATE_DIR/progress.md"
  CIRCUIT_FILE="$STATE_DIR/circuit.json"
  RESULT_FILE="$STATE_DIR/result.json"
  LOCK_FILE="$STATE_DIR/lock"
}

# ─── Locking ────────────────────────────────────────────────────────────────
acquire_lock() {
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    echo "Error: another lodeloop is already running in $WORKDIR" >&2
    exit 2
  fi
}

# ─── Handle Reset / Status ──────────────────────────────────────────────────
handle_reset() {
  if [[ "$RESET" == true ]]; then
    echo "🔄 Resetting lodeloop state..."
    rm -f "$CIRCUIT_FILE" "$RESULT_FILE"
    [[ -f "$PROGRESS_FILE" ]] && rm -f "$PROGRESS_FILE"
    local updated
    updated=$(jq '.stories[] |= (.passes = false | .notes = "")' "$TASK_FILE")
    atomic_json_write "$TASK_FILE" "$updated"
    echo "✅ Reset complete"
    exit 0
  fi
}

handle_status() {
  if [[ "$STATUS_ONLY" == true ]]; then
    echo "═══════════════════════════════════════════════"
    echo "  lodeloop status"
    echo "═══════════════════════════════════════════════"
    local total done feature
    total=$(jq '.stories | length' "$TASK_FILE")
    done=$(jq '[.stories[] | select(.passes == true)] | length' "$TASK_FILE")
    feature=$(jq -r '.feature // .project // "unknown"' "$TASK_FILE")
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

  # Run in own process group for clean timeout kill
  case "$AGENT" in
    codex)
      if [[ "$VERBOSE" == true ]]; then
        timeout --kill-after=10 "$ITER_TIMEOUT" bash -c "${nvm_setup}"'codex exec --dangerously-bypass-approvals-and-sandbox "$1"' _ "$prompt" 2>&1 | tee "$output_file" || exit_code=$?
      else
        timeout --kill-after=10 "$ITER_TIMEOUT" bash -c "${nvm_setup}"'codex exec --dangerously-bypass-approvals-and-sandbox "$1"' _ "$prompt" > "$output_file" 2>&1 || exit_code=$?
      fi
      ;;
    claude)
      # Restricted tool allowlist by default
      local -a allowed_tools=("Read" "Write" "Edit" "Bash(git *)" "Bash(npm *)" "Bash(pnpm *)" "Bash(yarn *)" "Bash(npx *)" "Bash(node *)" "Bash(python *)" "Bash(pytest *)" "Bash(make *)" "Bash(cargo *)" "Bash(go *)" "Bash(cat *)" "Bash(ls *)" "Bash(grep *)" "Bash(find *)" "Bash(head *)" "Bash(tail *)" "Bash(wc *)" "Bash(diff *)" "Bash(mkdir *)" "Bash(cp *)" "Bash(mv *)")
      if [[ "$VERBOSE" == true ]]; then
        timeout --kill-after=10 "$ITER_TIMEOUT" claude -p "$prompt" --allowedTools "${allowed_tools[@]}" 2>&1 | tee "$output_file" || exit_code=$?
      else
        timeout --kill-after=10 "$ITER_TIMEOUT" claude -p "$prompt" --allowedTools "${allowed_tools[@]}" > "$output_file" 2>&1 || exit_code=$?
      fi
      ;;
  esac

  if [[ $exit_code -eq 124 ]]; then
    echo "⏱️  Agent timed out after ${ITER_TIMEOUT}s"
  elif [[ $exit_code -ne 0 ]]; then
    echo "⚠️  Agent exited with code $exit_code"
  fi

  # Return actual exit code so circuit breaker can use it
  return "$exit_code"
}

# ─── Detect Story Completion ────────────────────────────────────────────────
# Parse agent output for explicit completion signal: LODELOOP_DONE: <story_id>
detect_completed_story() {
  local log_file="$1"
  local task_file="$2"

  [[ -f "$log_file" ]] || return 1

  # Look for explicit signal from agent
  local signal_id=""
  signal_id=$(grep -oP 'LODELOOP_DONE:\s*\K\S+' "$log_file" 2>/dev/null | tail -1 || echo "")

  if [[ -n "$signal_id" ]]; then
    # Validate the story ID exists in task file
    local exists
    exists=$(jq --arg sid "$signal_id" '[.stories[] | select(.id == $sid)] | length' "$task_file" 2>/dev/null || echo "0")
    if [[ "$exists" -gt 0 ]]; then
      echo "$signal_id"
      return 0
    fi
  fi

  # Fallback: check commit messages for story IDs
  local story_ids
  story_ids=$(jq -r '.stories[] | select(.passes != true) | .id' "$task_file" 2>/dev/null || echo "")
  local last_commit_msg
  last_commit_msg=$(git log --format='%s' -1 2>/dev/null || echo "")

  while IFS= read -r sid; do
    [[ -z "$sid" ]] && continue
    if echo "$last_commit_msg" | grep -qF "$sid"; then
      echo "$sid"
      return 0
    fi
  done <<< "$story_ids"

  return 1
}

# ─── Main Loop ──────────────────────────────────────────────────────────────
main() {
  parse_args "$@"
  resolve_paths
  check_dependencies
  acquire_lock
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

  # Check for git conflicts at start
  if git ls-files -u 2>/dev/null | grep -q .; then
    echo "Error: unresolved git conflicts in $WORKDIR" >&2
    exit 1
  fi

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
      local duration=$(($(date +%s) - start_time))
      write_result "$RESULT_FILE" "complete" "$i" "$total_stories" "$total_stories" "$duration" ""
      send_notification "$NOTIFY_CMD" "complete" "$i" "$total_stories"
      exit 0
    fi
    echo "📋 Stories remaining: $remaining / $total_stories"

    if ! can_execute "$CIRCUIT_FILE"; then
      echo "🚨 Circuit breaker is OPEN — aborting"
      local reason duration completed
      reason=$(jq -r '.reason // "unknown"' "$CIRCUIT_FILE")
      duration=$(($(date +%s) - start_time))
      completed=$(jq '[.stories[] | select(.passes == true)] | length' "$TASK_FILE")
      write_result "$RESULT_FILE" "circuit_breaker" "$i" "$completed" "$total_stories" "$duration" "$reason"
      send_notification "$NOTIFY_CMD" "circuit_breaker" "$i" "$total_stories"
      exit 1
    fi

    # Check disk space (need at least 100MB)
    local avail_kb
    avail_kb=$(df -Pk . 2>/dev/null | awk 'NR==2{print $4}' || echo "999999")
    if [[ "$avail_kb" -lt 102400 ]]; then
      echo "🚨 Low disk space (<100MB) — aborting"
      local duration=$(($(date +%s) - start_time))
      local completed=$(jq '[.stories[] | select(.passes == true)] | length' "$TASK_FILE")
      write_result "$RESULT_FILE" "disk_full" "$i" "$completed" "$total_stories" "$duration" "Low disk space: ${avail_kb}KB"
      send_notification "$NOTIFY_CMD" "disk_full" "$i" "$total_stories"
      exit 1
    fi

    local start_sha
    start_sha=$(git rev-parse HEAD 2>/dev/null || echo "none")

    local prompt
    prompt=$(build_prompt "$TASK_FILE" "$PROGRESS_FILE" "$SCRIPT_DIR" "$last_failure_context" "$WORKDIR")

    # Run agent (capture exit code)
    local agent_exit=0
    run_agent "$prompt" "$i" || agent_exit=$?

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

    if [[ $verify_result -eq 0 && $agent_exit -ne 124 ]]; then
      echo "✅ Verification passed"
      last_failure_context=""

      # Auto-commit if agent left uncommitted changes
      if [[ $uncommitted -gt 0 ]]; then
        local next_story
        next_story=$(jq -r '[.stories[] | select(.passes != true)] | sort_by(.priority // 999) | .[0].id // "work"' "$TASK_FILE")
        git add -A
        git commit -m "feat($project): $next_story" --no-gpg-sign 2>/dev/null || true
        files_changed=$((files_changed > 0 ? files_changed : 1))
      fi

      # Detect which story was completed (explicit signal or commit match)
      local completed_story=""
      local log_file="$STATE_DIR/logs/iteration_${i}.log"
      completed_story=$(detect_completed_story "$log_file" "$TASK_FILE" 2>/dev/null || echo "")

      # Fallback: assume first incomplete story (legacy behavior)
      if [[ -z "$completed_story" ]]; then
        completed_story=$(jq -r '[.stories[] | select(.passes != true)] | sort_by(.priority // 999) | .[0].id // ""' "$TASK_FILE")
      fi

      if [[ -n "$completed_story" && "$completed_story" != "null" ]]; then
        local updated
        updated=$(jq --arg sid "$completed_story" '(.stories[] | select(.id == $sid)).passes = true' "$TASK_FILE")
        atomic_json_write "$TASK_FILE" "$updated"
        echo "📝 Marked $completed_story as complete"
      fi
      append_progress "$PROGRESS_FILE" "$i" "$completed_story" "passed" "$files_changed"
    else
      echo "❌ Verification failed"
      # Cap failure context to last 200 lines to avoid blowing token budget
      last_failure_context=$(echo "$verify_output" | tail -200)
      append_progress "$PROGRESS_FILE" "$i" "N/A" "failed: $(echo "$verify_output" | tail -3)" "$files_changed"
    fi

    # Update circuit breaker with error hash for smarter "same error" detection
    local has_errors=$([[ $verify_result -ne 0 || $agent_exit -eq 124 ]] && echo "true" || echo "false")
    local error_hash=""
    if [[ "$has_errors" == "true" && -n "$verify_output" ]]; then
      error_hash=$(echo "$verify_output" | tail -50 | sha256sum | cut -d' ' -f1)
    fi
    if ! record_loop_result "$CIRCUIT_FILE" "$i" "$files_changed" "$has_errors" "$error_hash"; then
      echo "🚨 Circuit breaker tripped!"
      local reason duration completed
      reason=$(jq -r '.reason // "stagnation"' "$CIRCUIT_FILE")
      duration=$(($(date +%s) - start_time))
      completed=$(jq '[.stories[] | select(.passes == true)] | length' "$TASK_FILE")
      write_result "$RESULT_FILE" "circuit_breaker" "$i" "$completed" "$total_stories" "$duration" "$reason"
      send_notification "$NOTIFY_CMD" "circuit_breaker" "$i" "$total_stories"
      exit 1
    fi

    sleep 2
  done

  echo ""; echo "⚠️  Reached max iterations ($MAX_ITERATIONS)"
  local duration=$(($(date +%s) - start_time))
  local completed=$(jq '[.stories[] | select(.passes == true)] | length' "$TASK_FILE")
  write_result "$RESULT_FILE" "max_iterations" "$MAX_ITERATIONS" "$completed" "$total_stories" "$duration" ""
  send_notification "$NOTIFY_CMD" "max_iterations" "$MAX_ITERATIONS" "$total_stories"
  exit 1
}

main "$@"
