#!/usr/bin/env bash
# Integration test — runs lodeloop with a mock agent against a temp repo
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR=$(mktemp -d)
trap "rm -rf $TMPDIR" EXIT

echo "═══ Integration Test ═══"
echo "Temp dir: $TMPDIR"

# Create a mock git repo
cd "$TMPDIR"
git init -q
git config user.name "test"
git config user.email "test@test.com"
echo "hello" > file.txt
git add -A && git commit -q -m "init"

# Create a mock codex that adds a file and exits
mkdir -p "$TMPDIR/bin"
cat > "$TMPDIR/bin/codex" << 'MOCK'
#!/bin/bash
# Mock codex — reads prompt, creates a file, commits
shift  # skip "exec"
shift  # skip "--dangerously-bypass-approvals-and-sandbox"
echo "Mock codex running..."
echo "world" > file2.txt
git add -A
git commit -q -m "feat(test): S1 — Add file2.txt" --no-gpg-sign
echo "Done"
MOCK
chmod +x "$TMPDIR/bin/codex"

# Create task file
cat > "$TMPDIR/task.json" << 'TASK'
{
  "project": "test",
  "feature": "Add files",
  "workdir": null,
  "verify": {
    "commands": ["test -f file2.txt"],
    "timeout": 10
  },
  "stories": [
    {
      "id": "S1",
      "title": "Add file2.txt",
      "description": "Create file2.txt",
      "acceptance": ["file2.txt exists"],
      "priority": 1,
      "passes": false,
      "notes": ""
    }
  ]
}
TASK

# Run lodeloop with mock codex in PATH
echo ""
echo "Running lodeloop..."
PATH="$TMPDIR/bin:$PATH" NVM_DIR="" bash "$SCRIPT_DIR/lodeloop.sh" -n 3 "$TMPDIR/task.json" 2>&1 || true

echo ""

# Check results
PASSED=0
FAILED=0

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "  ✅ $desc"
    PASSED=$((PASSED + 1))
  else
    echo "  ❌ $desc: expected '$expected', got '$actual'"
    FAILED=$((FAILED + 1))
  fi
}

assert_eq "result.json exists" "true" "$([[ -f "$TMPDIR/.lodeloop/result.json" ]] && echo true || echo false)"
if [[ -f "$TMPDIR/.lodeloop/result.json" ]]; then
  assert_eq "status is complete" "complete" "$(jq -r '.status' "$TMPDIR/.lodeloop/result.json")"
  assert_eq "stories_completed is 1" "1" "$(jq -r '.stories_completed' "$TMPDIR/.lodeloop/result.json")"
fi
assert_eq "story marked as passes" "true" "$(jq -r '.stories[0].passes' "$TMPDIR/task.json")"
assert_eq "progress.md exists" "true" "$([[ -f "$TMPDIR/.lodeloop/progress.md" ]] && echo true || echo false)"
assert_eq "file2.txt was created" "true" "$([[ -f "$TMPDIR/file2.txt" ]] && echo true || echo false)"

echo ""
echo "═══════════════════════════════"
echo "  Results: $PASSED passed, $FAILED failed"
echo "═══════════════════════════════"
[[ $FAILED -eq 0 ]] && exit 0 || exit 1
