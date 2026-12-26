#!/usr/bin/env bash
# tests/test-bash-guard.sh -- the guard hooks, from the JSON of Claude Code to the exit code.
#
# tests/guard_cases.py holds the rules, one row each. This file checks the way in and out: both hook
# scripts start the guard, exit 2 refuses, a refusal is in the log, and a broken guard refuses.
# After a change to a rule, also run: python3 tests/fault_check.py

set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOKS="$REPO_DIR/claude/hooks"
TEST_HOME="$(mktemp -d)"
trap 'rm -rf "$TEST_HOME"' EXIT
LOG="$TEST_HOME/.claude/logs/guard-blocks.log"
PASS=0
FAIL=0

check() {
	if [ "$2" = "$3" ]; then
		PASS=$((PASS + 1))
	else
		echo "  FAIL  $1: want $2, got $3"
		FAIL=$((FAIL + 1))
	fi
}

# hook <script> <json>; prints the exit code
hook() {
	HOME="$TEST_HOME" "$BASH" "$1" <<<"$2" >/dev/null 2>"$TEST_HOME/err"
	echo $?
}

bash_call() { jq -nc --arg c "$1" '{session_id: "s1", tool_name: "Bash", cwd: "/", tool_input: {command: $c}}'; }
file_call() { jq -nc --arg t "$1" --arg f "$2" '{session_id: "s1", tool_name: $t, cwd: "/", tool_input: {file_path: $f}}'; }

python3 "$REPO_DIR/tests/guard_cases.py"
check "every rule in guard_cases.py" 0 $?

check "an allowed command" 0 "$(hook "$HOOKS/bash-guard.sh" "$(bash_call 'git status')")"
check "nothing in the log" no "$([ -e "$LOG" ] && echo yes || echo no)"
check "a refused command" 2 "$(hook "$HOOKS/bash-guard.sh" "$(bash_call 'cat /srv/.env')")"
check "the reason is on stderr" 1 "$(grep -c '^BLOCK: ' "$TEST_HOME/err")"
check "one line in the log" $'s1\tprotected-path\tcat /srv/.env' "$(cut -f2- "$LOG")"
check "a refused file" 2 "$(hook "$HOOKS/block-sensitive-writes.sh" "$(file_call Read /srv/.env)")"
check "an allowed file" 0 "$(hook "$HOOKS/block-sensitive-writes.sh" "$(file_call Write /srv/a.md)")"
check "two lines in the log" 2 "$(grep -c . "$LOG")"
check "input that is not JSON" 2 "$(hook "$HOOKS/bash-guard.sh" 'not json')"
ln -s "$HOOKS" "$TEST_HOME/hooks"
check "a start through a link, as in ~/.claude" 2 "$(hook "$TEST_HOME/hooks/bash-guard.sh" "$(bash_call 'cat /srv/.env')")"

# The settings of Claude Code protect the same places for the file tools.
missing="$(
	python3 -I - "$HOOKS" "$REPO_DIR/claude/settings.json" <<'EOF'
import json, os, sys
sys.path.insert(0, sys.argv[1])
import guard
deny = json.load(open(sys.argv[2]))["permissions"]["deny"]
def covered(tool, place):
    return any(f"{tool}({p})" in deny for p in (f"~/{place}", f"~/{place}/**", f"**/{place}/**", f"~/{os.path.dirname(place)}/**"))
print(" ".join(f"{t}:{p}" for p in guard.HOME_PLACES for t in ("Read", "Edit") if not covered(t, p)))
EOF
)" || missing="the probe failed"
check "settings.json denies each place of the guard" "" "$missing"

places="$(cd "$HOOKS" && python3 -B -c 'import guard; print("\n".join(sorted("~/" + p for p in guard.HOME_PLACES)))')"
check "the sandbox hides each place of the guard" "$places" "$(jq -r '.sandbox.filesystem.denyRead | sort | .[]' "$REPO_DIR/claude/sandbox.json")"

echo "test-bash-guard: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
