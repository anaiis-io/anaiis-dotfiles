#!/usr/bin/env bash
# tests/test-no-rtk.sh -- rtk must not exist anywhere in the tracked repo except one Brewfile line.
#
# Why: rtk was measured and removed (2026-10-28). Its hook rewrote commands, 4,208 filter parses failed,
# and a median session saved about 3% of its tokens. A stray reference would bring back a rewrite hook,
# a dangling import, or a rule that tells Claude to use a tool that is not wired. The package stays in
# the Brewfile, so a new machine still installs it for use in other repos.
#
# Usage: bash tests/test-no-rtk.sh

set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"

# names_rtk <file>: true when the text of the file mentions rtk. The file name of this suite does not
# count: a file that lists suites by name wires nothing.
names_rtk() {
	grep -Ii rtk "$1" | sed 's/test-no-rtk\.sh//g' | grep -iq rtk
}

# tracked_hits <pathspec...>: tracked files whose text mentions rtk, one per line.
# The two tests that assert rtk is absent must name it, so they are not counted.
tracked_hits() {
	local f
	while IFS= read -r -d '' f; do
		case "$f" in
			tests/test-no-rtk.sh | tests/e2e-nested-session.sh) continue ;;
		esac
		names_rtk "$REPO_DIR/$f" && printf '%s\n' "$f"
	done < <(git -C "$REPO_DIR" ls-files -z -- "$@")
}

# json_hits <file>: number of strings in a JSON file that mention rtk.
json_hits() {
	jq '[.. | strings | select(test("rtk"; "i"))] | length' "$1"
}

# ── 0. The detectors catch what they guard (fail-to-fail) ──────────────────
echo "# 0. Detectors fail on a tree that still has rtk"
FIX=$(mktemp -d)
trap 'rm -rf "$FIX"' EXIT
printf 'imports\n@RTK.md\n' >"$FIX/context.md"
printf 'clean\n' >"$FIX/clean.md"
printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"rtk hook claude"}]}]}}\n' >"$FIX/settings.json"
printf '{"hooks":{}}\n' >"$FIX/clean.json"
names_rtk "$FIX/context.md"
assert_eq "0.1 text detector flags an @RTK.md import" 0 $?
names_rtk "$FIX/clean.md"
assert_eq "0.2 text detector passes a clean file" 1 $?
assert_eq "0.3 json detector flags an rtk hook" 1 "$(json_hits "$FIX/settings.json")"
assert_eq "0.4 json detector passes a clean file" 0 "$(json_hits "$FIX/clean.json")"
assert_eq "0.5 path check exempts only this test" "claude/RTK.md" \
	"$(printf 'claude/RTK.md\ntests/test-no-rtk.sh\n' | grep -i rtk | grep -vx tests/test-no-rtk.sh)"
printf 'see tests/test-no-rtk.sh\n' >"$FIX/suite-name.md"
printf 'tests/test-no-rtk.sh, and an rtk hook\n' >"$FIX/suite-and-tool.md"
names_rtk "$FIX/suite-name.md"
assert_eq "0.6 text detector passes the file name of this suite" 1 $?
names_rtk "$FIX/suite-and-tool.md"
assert_eq "0.7 text detector flags rtk next to the file name of this suite" 0 $?

# ── 1. Wiring ──────────────────────────────────────────────────────────────
echo "# 1. Wiring"
assert_eq "1.1 no tracked path names rtk" "" "$(git -C "$REPO_DIR" ls-files | grep -i rtk | grep -vx tests/test-no-rtk.sh)"
assert_eq "1.2 settings.json holds no rtk string" 0 "$(json_hits "$REPO_DIR/claude/settings.json")"
assert_eq "1.3 install.sh does not mention rtk" "" "$(tracked_hits install.sh)"
# The context rule file holds the global project facts that CLAUDE.md held. It must be tracked, or the check below is empty.
assert_eq "1.4 context.md is tracked" "claude/rules/context.md" "$(git -C "$REPO_DIR" ls-files claude/rules/context.md)"
assert_eq "1.5 context.md does not mention rtk" "" "$(tracked_hits claude/rules/context.md)"
assert_eq "1.6 Brewfile keeps exactly one brew rtk line" 1 "$(grep -c '^brew "rtk"$' "$REPO_DIR/Brewfile")"

# ── 2. Rules and docs ──────────────────────────────────────────────────────
echo "# 2. Rules and docs"
assert_eq "2.1 no rule file mentions rtk" "" "$(tracked_hits claude/rules)"
assert_eq "2.2 README does not mention rtk" "" "$(tracked_hits README.md)"
assert_eq "2.3 no tracked file other than Brewfile mentions rtk" "" "$(tracked_hits . | grep -vx Brewfile)"

printf '\ntest-no-rtk: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
