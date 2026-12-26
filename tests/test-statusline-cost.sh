#!/usr/bin/env bash
# tests/test-statusline-cost.sh -- the cost table of statusline-command.sh prices each pinned family.
#
# Why this matters: the status line shows the spend of the repo and the session. A stale price table
# (mid-2025 Opus at $15 in) overstated Opus 5.5 spend 3.75 times, and Fable fell through to Sonnet prices.
# Method: extract the _COST_JQ program from the script and run it on one fake assistant message per model.
set -u
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
script="$REPO_DIR/claude/scripts/statusline-command.sh"
prog="$(awk "/^_COST_JQ='\$/{f=1;next} f&&/^'\$/{exit} f" "$script")"

# cost_is <model> <usage JSON> <expected USD>
cost_is() {
	local got
	got="$(printf '[{"type":"assistant","message":{"model":"%s","usage":%s}}]' "$1" "$2" | jq -r "$prog")"
	if [ "$(jq -n --argjson g "$got" --argjson w "$3" '($g - $w) | fabs < 0.000001')" = true ]; then
		pass "$1 costs $3"
	else
		fail "$1 costs $3" "actual: $got"
	fi
}

m='{"input_tokens":1000000,"output_tokens":1000000,"cache_creation_input_tokens":1000000,"cache_read_input_tokens":1000000}'
cost_is claude-fable-5-2 "$m" 58.20
cost_is claude-opus-5-6 "$m" 29.20
cost_is claude-sonnet-5-6 "$m" 14.60
cost_is claude-haiku-5-5 "$m" 0.735
# Self-check: a wrong expectation must fail, or the helper proves nothing.
assert_contains "a wrong price fails" FAIL "$(cost_is claude-opus-5-6 "$m" 113.25)"

summary
