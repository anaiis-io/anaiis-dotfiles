#!/usr/bin/env bash
# tests/lib/assert.sh -- the assert helpers and the summary line of every suite. Source this file; do not run it.
#
# Use:
#   . "$REPO_DIR/tests/lib/assert.sh"
#   assert_eq "1.1 what must hold" expected "$actual"
#   summary # the last command: prints "<suite>: N passed, N failed" and sets the exit code
#
# tests/run-all.sh counts a suite without that line as failed, so a suite that stops halfway is red.
# Works on bash 3.2 and under set -e. An assert inside $( ) or ( ) does not reach the counts.

PASS=0
FAIL=0

pass() {
	printf '  PASS  %s\n' "$1"
	PASS=$((PASS + 1))
}

# fail <name> [detail line]...
fail() {
	printf '  FAIL  %s\n' "$1"
	shift
	[ $# -eq 0 ] || printf '        %s\n' "$@"
	FAIL=$((FAIL + 1))
}

# assert_eq <name> <expected> <actual>
assert_eq() {
	if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected: ${2:-<none>}" "actual:   ${3:-<none>}"; fi
}

# assert_contains <name> <text> <all>: the text is plain, not a pattern
assert_contains() {
	if [[ "$3" == *"$2"* ]]; then pass "$1"; else fail "$1" "expected to contain: $2" "actual:   $3"; fi
}

# assert_not_contains <name> <text> <all>
assert_not_contains() {
	if [[ "$3" != *"$2"* ]]; then pass "$1"; else fail "$1" "expected not to contain: $2" "actual:   $3"; fi
}

# assert_file_exists <name> <path>
assert_file_exists() {
	if [ -f "$2" ]; then pass "$1"; else fail "$1" "no such file: $2"; fi
}

# assert_file_absent <name> <path>
assert_file_absent() {
	if [ ! -f "$2" ]; then pass "$1"; else fail "$1" "the file exists: $2"; fi
}

summary() {
	printf '\n%s: %s passed, %s failed\n' "$(basename "$0" .sh)" "$PASS" "$FAIL"
	[ "$FAIL" -eq 0 ]
}
