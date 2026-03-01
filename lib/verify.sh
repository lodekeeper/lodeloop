#!/usr/bin/env bash
# Verification gates — runs project-defined checks

run_verification() {
  local task_file="$1"
  local workdir="$2"
  local verify_timeout
  verify_timeout=$(jq -r '.verify.timeout // 300' "$task_file")

  local commands
  commands=$(jq -r '.verify.commands[]' "$task_file" 2>/dev/null)

  if [[ -z "$commands" ]]; then
    echo "⚠️  No verification commands defined — skipping"
    return 0
  fi

  cd "$workdir"
  local failed=0

  while IFS= read -r cmd; do
    [[ -z "$cmd" ]] && continue
    echo "🔍 Running: $cmd"
    if timeout "$verify_timeout" bash -c "$cmd" 2>&1; then
      echo "   ✅ $cmd"
    else
      echo "   ❌ $cmd"
      failed=1
    fi
  done <<< "$commands"

  return $failed
}
