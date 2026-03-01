#!/usr/bin/env bash
# Prompt builder — assembles the agent prompt from task, progress, and context

build_prompt() {
  local task_file="$1"
  local progress_file="$2"
  local script_dir="$3"
  local failure_context="$4"
  local workdir="$5"

  local project feature
  project=$(jq -r '.project // "project"' "$task_file")
  feature=$(jq -r '.feature // "feature"' "$task_file")

  local task_json
  task_json=$(cat "$task_file")

  local progress=""
  if [[ -f "$progress_file" ]]; then
    progress=$(tail -100 "$progress_file")
  fi

  # Load context files (with size cap and deny list)
  local context=""
  local context_files
  context_files=$(jq -r '.context_files[]? // empty' "$task_file" 2>/dev/null)
  if [[ -n "$context_files" ]]; then
    while IFS= read -r cf; do
      local resolved="${cf/#\~/$HOME}"
      local full_path=""
      if [[ -f "$workdir/$resolved" ]]; then
        full_path="$workdir/$resolved"
      elif [[ -f "$resolved" ]]; then
        full_path="$resolved"
      fi
      if [[ -n "$full_path" ]]; then
        # Skip sensitive files
        case "$(basename "$full_path")" in
          .env|.env.*|id_rsa*|*.pem|*.key|*.p12) continue ;;
        esac
        # Cap at 20KB per file
        local size
        size=$(wc -c < "$full_path" 2>/dev/null || echo "0")
        if [[ "$size" -le 20000 ]]; then
          context+="### $cf"$'\n'"$(cat "$full_path")"$'\n\n'
        else
          context+="### $cf (skipped: ${size} bytes, >20KB)"$'\n\n'
        fi
      fi
    done <<< "$context_files"
  fi

  # Verification commands
  local verify_cmds
  verify_cmds=$(jq -r '.verify.commands | join(" && ")' "$task_file" 2>/dev/null || echo "echo 'no verification defined'")

  # Build failure section (capped)
  local failure_section=""
  if [[ -n "$failure_context" ]]; then
    # Already capped to 200 lines by caller, but also cap chars
    local capped
    capped=$(echo "$failure_context" | head -100 | cut -c1-10000)
    failure_section="
## Previous Iteration Failed

Fix these issues before moving on to new work:

\`\`\`
$capped
\`\`\`
"
  fi

  # Output the prompt
  cat << PROMPT
# Task: $feature ($project)

You are implementing a feature. Work on ONE story per iteration.

## Context
$context
## Task Definition

\`\`\`json
$task_json
\`\`\`

## Progress So Far

$progress
$failure_section

## Instructions

1. Read the task definition above. Pick the highest-priority story where \`passes: false\`.
2. Implement that single story in the current working directory.
3. Run verification: \`$verify_cmds\`
4. If verification passes, commit with: \`feat($project): <story-id> — <title>\`
5. If verification fails, fix the issues and try again.
6. After completing a story, output exactly: \`LODELOOP_DONE: <story-id>\`

## Rules

- Work on ONE story per iteration. Complete it fully before stopping.
- Do NOT modify task.json — the loop runner tracks completion.
- Always run verification before committing.
- Follow existing code patterns and conventions.
- Prefer targeted fixes over large refactors.
- Do NOT modify files in .lodeloop/ directory.
- If stuck, reduce scope and fix the failing test first.
- After completing work, always output: LODELOOP_DONE: <story-id>
PROMPT
}
