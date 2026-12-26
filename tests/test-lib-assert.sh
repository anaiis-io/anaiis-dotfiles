#!/usr/bin/env bash
# tests/test-lib-assert.sh -- the assert helpers of tests/lib/assert.sh find a wrong value.
#
# Every suite trusts these helpers. A helper that always passes would turn all suites green, so this
# file compares with plain shell and does not use the library to judge the library.

set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASSED=0
FAILED=0

# same <name> <expected> <actual>
same() {
	if [ "$2" = "$3" ]; then
		PASSED=$((PASSED + 1))
	else
		printf '  FAIL  %s\n--- expected\n%s\n--- actual\n%s\n' "$1" "$2" "$3"
		FAILED=$((FAILED + 1))
	fi
}

# suite <name> <<<body: run the body as a suite with the library, under the strictest options in use
suite() {
	{
		printf 'set -euo pipefail\n. "%s/tests/lib/assert.sh"\n' "$REPO_DIR"
		cat
	} >"$WORK/$1.sh"
	OUT="$("$BASH" "$WORK/$1.sh" 2>&1)"
	RC=$?
}

suite good <<'SUITE'
assert_eq "equal" a a
assert_eq "both empty" "" ""
assert_contains "text inside" "b*c" "a b*c d"
assert_not_contains "text absent" "b*c" "a bxc d"
assert_file_exists "file" "$0"
assert_file_absent "no file" "$0.none"
summary
SUITE
same "right values pass" '  PASS  equal
  PASS  both empty
  PASS  text inside
  PASS  text absent
  PASS  file
  PASS  no file

good: 6 passed, 0 failed' "$OUT"
same "a suite with no failure exits 0" 0 "$RC"

suite bad <<'SUITE'
assert_eq "different" a b
assert_eq "empty" a ""
assert_contains "text absent" "b*c" "a bxc d"
assert_not_contains "text inside" "b*c" "a b*c d"
assert_file_exists "no file" /none
assert_file_absent "a real file" "$0"
pass "still running after a failure"
summary
SUITE
same "wrong values fail, with the reason, and the suite goes on" "  FAIL  different
        expected: a
        actual:   b
  FAIL  empty
        expected: a
        actual:   <none>
  FAIL  text absent
        expected to contain: b*c
        actual:   a bxc d
  FAIL  text inside
        expected not to contain: b*c
        actual:   a b*c d
  FAIL  no file
        no such file: /none
  FAIL  a real file
        the file exists: $WORK/bad.sh
  PASS  still running after a failure

bad: 1 passed, 6 failed" "$OUT"
same "a suite with a failure exits 1" 1 "$RC"

echo "test-lib-assert: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
