#!/usr/bin/env bash
# Exercise the Stop hook against a disposable Git repository.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/fresh-home.sh
source "$ROOT/tests/lib/fresh-home.sh"
test_home="$(fresh_home_new "$ROOT")"
trap 'rm -rf -- "$test_home"' EXIT
export HOME="$test_home"
HOOK="$HOME/.claude/hooks/stop-hook-git-check.sh"
DEFAULT_STOP='{"stop_hook_active":false,"permission_mode":"default"}'
FAIL=0

valid_feedback() {
	local file="$1"
	grep -Fq '[git] uncommitted changes' "$file" \
		&& grep -Fiq 'commit only completed work from this task' "$file" \
		&& grep -Fiq 'leave unrelated edits untouched' "$file" \
		&& grep -Fiq 'do not push' "$file" \
		&& grep -Fiq 'does not answer a pending question' "$file" \
		&& ! grep -Fiq 'reply only' "$file"
}

check_stop() {
	local label="$1" expected="$2" input="${3-$DEFAULT_STOP}" status=0
	bash "$HOOK" <<<"$input" >"$HOME/out" 2>"$HOME/err" || status=$?
	if [[ "$status" != "$expected" || -s "$HOME/out" ]]; then
		printf 'FAIL %s (got exit %s, expected %s, or unexpected stdout)\n' "$label" "$status" "$expected"
	elif [[ "$expected" == 0 && -s "$HOME/err" ]]; then
		printf 'FAIL %s (unexpected feedback)\n' "$label"
	elif [[ "$expected" == 2 ]] && ! valid_feedback "$HOME/err"; then
		printf 'FAIL %s (missing or conflicting instructions)\n' "$label"
	else
		printf 'PASS %s\n' "$label"
		return
	fi
	FAIL=$((FAIL + 1))
}

cd "$HOME"
check_stop "outside a repository" 0
git init -q -b main repo
cd repo
git config user.name "Stop test"
git config user.email "test@test.com"
printf 'initial\n' >tracked
git add tracked
git commit -qm "initial"
printf 'edit\n' >>tracked
check_stop "tracked changes without a remote" 0

# Create local tracking refs without contacting a remote.
git remote add origin "$HOME/remote.git"
git update-ref refs/remotes/origin/main HEAD
git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
check_stop "unstaged tracked change" 2
check_stop "plan mode with tracked changes" 0 '{"stop_hook_active":false,"permission_mode":"plan"}'
check_stop "empty input" 0 ''
check_stop "invalid JSON" 0 '{"stop_hook_active":invalid}'
check_stop "missing recursion flag" 0 '{}'
check_stop "null recursion flag" 0 '{"stop_hook_active":null}'
check_stop "string recursion flag" 0 '{"stop_hook_active":"false"}'
check_stop "numeric recursion flag" 0 '{"stop_hook_active":0}'
check_stop "recursion with pending work" 0 '{"stop_hook_active":true}'
git add tracked
check_stop "staged change" 2
check_stop "plan mode with staged changes" 0 '{"stop_hook_active":false,"permission_mode":"plan"}'
git commit -qm "local work"
check_stop "unpushed commit on a tracked branch" 0
git checkout -qb local-only
check_stop "no matching remote branch" 0
git update-ref refs/remotes/origin/local-only HEAD
check_stop "clean branch at remote tip" 0
printf 'local\n' >untracked
check_stop "untracked files alone" 0
git add untracked
before="$(git write-tree)"
check_stop "new file staged for commit" 2
[[ "$(git write-tree)" == "$before" && "$(git rev-parse HEAD)" == "$(git rev-parse origin/local-only)" ]] || {
	echo "FAIL hook changed the index or HEAD"
	exit 1
}
git commit -qm "new file"
git update-ref refs/remotes/origin/local-only HEAD
printf '## Deferred\nReview later\n' >"$HOME/.claude/coderabbit-deferred.md"
check_stop "deferred review alone" 0

exit "$FAIL"
