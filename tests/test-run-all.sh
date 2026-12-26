#!/usr/bin/env bash
# tests/test-run-all.sh -- tests/run-all.sh is red when a suite fails, stops halfway, or checks nothing.
#
# The pre-push hook and the CI trust this one exit code. Each case copies run-all.sh next to made-up suites.

set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# new_run: an empty tests folder with the runner in it, and one suite that passes
new_run() {
	rm -rf "$WORK/tests"
	mkdir "$WORK/tests"
	cp "$REPO_DIR/tests/run-all.sh" "$WORK/tests/"
	suite good <<<'assert_eq "one" 1 1'
}

# suite <name> <<<body; the library comes first and the summary last
suite() {
	{
		printf '. "%s/tests/lib/assert.sh"\n' "$REPO_DIR"
		cat
		printf 'summary\n'
	} >"$WORK/tests/test-$1.sh"
}

run_all() {
	OUT="$("$BASH" "$WORK/tests/run-all.sh" 2>&1)"
	RC=$?
}

# red <name> <suite>: the run fails and its last line names only this suite
red() {
	run_all
	assert_eq "$1" "1 Failed: test-$2" "$RC $(tail -n 1 <<<"$OUT")"
}

new_run
suite skips <<<'pass "a"; echo "  SKIP  b needs a tool"'
run_all
assert_eq "1.1 all suites pass: exit 0" 0 "$RC"
assert_contains "1.2 the count" "Suites passed: 2 of 2" "$OUT"
assert_contains "1.3 the counts of a suite" "test-good: 1 passed, 0 failed" "$OUT"
assert_contains "1.4 a skipped case stays visible" "SKIP  b needs a tool" "$OUT"

new_run
suite bad <<<'assert_eq "the planted case" 1 2'
red "2.1 a failed case" bad
assert_contains "2.2 the failed case and its values are in the output" "FAIL  the planted case
        expected: 1
        actual:   2" "$OUT"

new_run
suite halfway <<<'pass "a"; exit 0'
red "3.1 a suite that stops halfway with exit 0" halfway
assert_contains "3.1b the output says why" "test-halfway: no summary line, so the suite stopped early" "$OUT"
new_run
suite empty <<<':'
red "3.2 a suite that checks nothing" empty
new_run
suite late <<<'trap "exit 3" EXIT'$'\n''pass "a"'
red "3.3 a suite that fails after its summary" late
new_run
suite killed <<<'pass "a"; kill -9 $PPID'
run_all
assert_eq "3.4 a worker that dies takes the run down" 1 "$RC"
rm "$WORK"/tests/test-*.sh
run_all
assert_eq "3.5 no suite at all" 1 "$RC"

# Each suite waits for the file of the other one. One after another, the first would wait in vain.
new_run
for pair in "a b" "b a"; do
	suite "${pair% *}" <<-SUITE
		touch "$WORK/tests/${pair% *}"
		for i in 1 2 3 4 5 6 7 8 9 10; do [ -e "$WORK/tests/${pair#* }" ] || sleep 0.5; done
		assert_file_exists "the other suite runs too" "$WORK/tests/${pair#* }"
	SUITE
done
run_all
assert_eq "4.1 suites run at the same time" 0 "$RC"

# The pre-push hook starts the runner inside git. A leaked GIT_DIR points each test repo at the real one.
new_run
suite git <<<'assert_eq "no git variables" "" "$(env | grep "^GIT_[DWIO]")"'
OUT="$(GIT_DIR=/x GIT_WORK_TREE=/x GIT_INDEX_FILE=/x GIT_OBJECT_DIRECTORY=/x "$BASH" "$WORK/tests/run-all.sh" 2>&1)"
assert_eq "5.1 the GIT variables of a hook do not reach a suite" 0 "$?"

summary
