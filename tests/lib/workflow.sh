# shellcheck shell=bash
# tests/lib/workflow.sh -- the setup of the suites test-workflow-*.sh. Source it after tests/lib/assert.sh.

# shellcheck disable=SC2034 # the suites read it
LIB="$REPO_DIR/claude/workflows/lib"
# git prefers these variables to -C, so a suite that a git hook starts would work on the repo of the caller.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
tmp="$(cd "$(mktemp -d)" && pwd -P)"
trap 'chflags -R nouchg "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

# assert <name> <command>...: the command must succeed
assert() {
	if "${@:2}" >/dev/null 2>&1; then pass "$1"; else fail "$1"; fi
}

# expect_run <name> <exit code> <text that the output holds> <command>...
expect_run() {
	local out rc
	out="$("${@:4}" 2>&1)"
	rc=$?
	if [ "$rc" -eq "$2" ] && [[ "$out" == *"$3"* ]]; then pass "$1"; else fail "$1" "exit $rc, expected $2 and \"$3\"" "$(tail -3 <<<"$out")"; fi
}

# holds <json> <jq filter>
holds() { jq -e "$2" <<<"$1"; }
