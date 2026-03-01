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
    progress=$(cat "$progress_file")
  fi

  # Load context files
  local context=""
  local context_files
  context_files=$(jq -r '.context_files[]? // empty' "$task_file" 2>/dev/null)
  if [[ -n "$context_files" ]]; then
    while IFS= read -r cf; do
      local resolved="${cf/#\~/$HOME}"
      # Try relative to workdir first, then absolute
      if [[ -f "$workdir/$resolved" ]]; then
        context+="### $cf"$'\n'"$(cat "$workdir/$resolved")"$'\n\n'
      elif [[ -f "$resolved" ]]; then
        context+="### $cf"$'\n'"$(cat "$resolved")"$'\n\n'
      fi
    done <<< "$context_files"
  fi

  # Verification commands
  local verify_cmds
  verify_cmds=$(jq -r '.verify.commands | join(" && ")' "$task_file" 2>/dev/null || echo "echo 'no verification defined'")

  # Build failure section
  local failure_section=""
  if [[ -n "$failure_context" ]]; then
    failure_section=$(cat << FAIL

## Previous Iteration Failed

The previous iteration's verification failed. Here's the output:

\`\`\`
$failure_context
\`\`\`

Fix these issues in this iteration before moving on to new work.
FAIL
)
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
6. Write what you learned to a \`## Codebase Patterns\` section in progress if applicable.

## Rules

- Work on ONE story per iteration. Complete it fully before stopping.
- Do NOT modify the task.json file — the loop runner handles story completion tracking.
- Always run verification before committing.
- Follow existing code patterns and conventions.
- If you encounter an error you cannot fix, leave a clear note in your commit message.
PROMPT
}
