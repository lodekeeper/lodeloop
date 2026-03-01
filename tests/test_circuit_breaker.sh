#!/usr/bin/env bash
# Tests for circuit breaker module
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/circuit_breaker.sh"

TMPDIR=$(mktemp -d)
trap "rm -rf $TMPDIR" EXIT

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

echo "═══ Circuit Breaker Tests ═══"
echo ""

# Test 1: Init creates valid state
echo "Test 1: Initialization"
CB_FILE="$TMPDIR/cb1.json"
init_circuit_breaker "$CB_FILE"
assert_eq "state file created" "true" "$([[ -f "$CB_FILE" ]] && echo true || echo false)"
assert_eq "initial state is CLOSED" "CLOSED" "$(jq -r '.state' "$CB_FILE")"
assert_eq "no_progress starts at 0" "0" "$(jq -r '.consecutive_no_progress' "$CB_FILE")"

# Test 2: Progress keeps circuit closed
echo ""; echo "Test 2: Progress keeps CLOSED"
CB_FILE="$TMPDIR/cb2.json"
init_circuit_breaker "$CB_FILE"
record_loop_result "$CB_FILE" 1 5 "false" || true
assert_eq "state stays CLOSED with progress" "CLOSED" "$(jq -r '.state' "$CB_FILE")"
assert_eq "no_progress resets" "0" "$(jq -r '.consecutive_no_progress' "$CB_FILE")"

# Test 3: No progress → HALF_OPEN → OPEN
echo ""; echo "Test 3: Stagnation → HALF_OPEN → OPEN"
CB_FILE="$TMPDIR/cb3.json"
init_circuit_breaker "$CB_FILE"
record_loop_result "$CB_FILE" 1 0 "false" 2>/dev/null || true  # no_prog=1
record_loop_result "$CB_FILE" 2 0 "false" 2>/dev/null || true  # no_prog=2 → HALF_OPEN
assert_eq "moves to HALF_OPEN at 2" "HALF_OPEN" "$(jq -r '.state' "$CB_FILE")"
result=0
record_loop_result "$CB_FILE" 3 0 "false" 2>/dev/null || result=$?
assert_eq "moves to OPEN at 3" "OPEN" "$(jq -r '.state' "$CB_FILE")"
assert_eq "record returns 1 on OPEN" "1" "$result"

# Test 4: Recovery from HALF_OPEN
echo ""; echo "Test 4: Recovery from HALF_OPEN"
CB_FILE="$TMPDIR/cb4.json"
init_circuit_breaker "$CB_FILE"
record_loop_result "$CB_FILE" 1 0 "false" 2>/dev/null || true
record_loop_result "$CB_FILE" 2 0 "false" 2>/dev/null || true  # → HALF_OPEN
assert_eq "in HALF_OPEN" "HALF_OPEN" "$(jq -r '.state' "$CB_FILE")"
record_loop_result "$CB_FILE" 3 3 "false" 2>/dev/null || true  # progress!
assert_eq "recovers to CLOSED" "CLOSED" "$(jq -r '.state' "$CB_FILE")"

# Test 5: can_execute blocks on OPEN
echo ""; echo "Test 5: can_execute blocks on OPEN"
CB_FILE="$TMPDIR/cb5.json"
init_circuit_breaker "$CB_FILE"
assert_eq "can execute when CLOSED" "0" "$(can_execute "$CB_FILE" && echo 0 || echo 1)"
# Force OPEN
jq '.state = "OPEN"' "$CB_FILE" > "$TMPDIR/tmp.json" && mv "$TMPDIR/tmp.json" "$CB_FILE"
assert_eq "cannot execute when OPEN" "1" "$(can_execute "$CB_FILE" && echo 0 || echo 1)"

# Test 6: Repeated errors → OPEN
echo ""; echo "Test 6: Repeated errors"
CB_FILE="$TMPDIR/cb6.json"
init_circuit_breaker "$CB_FILE"
for i in $(seq 1 5); do
  record_loop_result "$CB_FILE" "$i" 1 "true" 2>/dev/null || true
done
assert_eq "opens on repeated errors" "OPEN" "$(jq -r '.state' "$CB_FILE")"

echo ""
echo "═══════════════════════════════"
echo "  Results: $PASSED passed, $FAILED failed"
echo "═══════════════════════════════"
[[ $FAILED -eq 0 ]] && exit 0 || exit 1
