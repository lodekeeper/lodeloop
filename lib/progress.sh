#!/usr/bin/env bash
# Progress tracking — append-only log of iteration outcomes

init_progress() {
  local file="$1"
  if [[ ! -f "$file" ]]; then
    cat > "$file" << MD
# lodeloop Progress

## Codebase Patterns

*(Agent-discovered patterns will be added here)*

---
MD
  fi
}

append_progress() {
  local file="$1"
  local iteration="$2"
  local story_id="$3"
  local status="$4"
  local files_changed="$5"
  local timestamp
  timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  cat >> "$file" << MD

## Iteration $iteration — $timestamp — $story_id
- Status: $status
- Files changed: $files_changed
---
MD
}
