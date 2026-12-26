#!/usr/bin/env bash
# tests/run-all.sh -- run every suite (tests/test-*.sh), four at a time.
#
# Prints one line per suite, then the full output of each failed suite. Exits 0 only if every suite
# exits 0 and prints its summary line with at least one passed case (tests/lib/assert.sh).
# Works on bash 3.2, which has no "wait -n". Therefore xargs hands out the suites.

set -u

# Under a git hook, git sets these. A test repo would then use the real repo instead of its own.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY 2>/dev/null || true

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
OUT="$(mktemp -d)" || exit 1
trap 'rm -rf "$OUT"' EXIT
export OUT

# run_suite <file>: print one line, and rename the log to <name>.ok when the suite is green
run_suite() {
	local name log skipped
	name="$(basename "$1" .sh)"
	log="$OUT/$name"
	if bash "$1" >"$log" 2>&1 && grep -q "^$name: [1-9][0-9]* passed, 0 failed\$" "$log"; then
		skipped="$(grep '^ *SKIP ' "$log")"
		printf 'ok    %3ds  %s\n' "$SECONDS" "$(grep "^$name: " "$log")${skipped:+$'\n'$skipped}"
		mv "$log" "$log.ok"
	else
		printf 'FAIL  %3ds  %s\n' "$SECONDS" "$(grep "^$name: " "$log" || echo "$name: no summary line, so the suite stopped early")"
	fi
}
export -f run_suite

# The largest files first: they are the slowest suites, and a slow suite that starts last sets the time.
suites="$(ls -S tests/test-*.sh)" || exit 1
xargs -n 1 -P 4 bash -c 'run_suite "$1"' _ <<<"$suites"

total=0
failed=""
for suite in $suites; do
	name="$(basename "$suite" .sh)"
	total=$((total + 1))
	[ -e "$OUT/$name.ok" ] && continue
	failed="$failed $name"
	printf '\n=== %s ===\n' "$name"
	cat "$OUT/$name"
done
printf '\nSuites passed: %d of %d in %ds\n' "$((total - $(wc -w <<<"$failed")))" "$total" "$SECONDS"
[ -z "$failed" ] || {
	echo "Failed:$failed"
	exit 1
}
