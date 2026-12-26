#!/usr/bin/env bash
# The deterministic gate of a run. On each commit after <base>: the build command of the repo for every part, then its
# test command for each. Then shfmt and shellcheck -x on the changed shell files. It uses no Claude agent.
#
# Usage, inside the repo: bash ~/.claude/workflows/lib/gate.sh [--head] <base> <log-dir> [<project>] [<part>...]
#   --head     test HEAD only, in this checkout; without it, every commit in <base>..HEAD
#   <project>  only when a command of the repo uses <project>; <part> only when one uses <part> or <parts>
# The commands are "build" (optional) and "test" of .claude/factory.json at <base>: no commit under test changes them.
# Every commit runs in one of two temporary worktrees, two commits at a time, so this checkout does not move
# and an ignored file of it (a secret, a local setting) is out of reach. Three worktrees overload this Mac and are no
# faster. nice: the user keeps a Mac that answers.
# Prints, oldest commit first, "build: FAIL <sha> <part>=<exit>" for each failed build (the tests still run) and one
# line per commit, "<sha> <part>=<exit> ... secs=<n>" (the exit codes of the tests; the part is "all" in a repo with no
# parts), then "shell: FAIL <file>" for each rejected shell file, then PASS or FAIL.
# Logs: <log-dir>/<sha>-<part>.build.log and <log-dir>/<sha>-<part>.log.
# Exit 0 PASS, 1 FAIL, 2 usage or a refusal.
# It refuses a dirty tree (the changes would not be tested) and a detached HEAD (no branch of a run).
set -u
HERE="$(CDPATH='' cd "$(dirname "$0")" && pwd -P)" || exit 2
# shellcheck source=claude/workflows/lib/clean-env.sh
. "$HERE/clean-env.sh" || exit 2
clean_env "$HERE/gate.sh" "$@" || exit 2

# Runs one command of the repo. $1 the command, $2 the part. The names hold only safe characters (checked in main).
run() {
	local cmd="${1//<project>/$project}"
	cmd="${cmd//<parts>/${parts[*]}}"
	# No stdin: a command that asks a question must fail, not wait.
	bash -c "${cmd//<part>/$2}" </dev/null
}

# Builds and tests the commit that is checked out in the current folder. Writes its lines to <log-dir>/<sha>.txt.
# $1 the short sha.
one() {
	local s="$1" start="$SECONDS" line="$1" p rc
	# No direnv: .envrc loads the secrets file before any filter could run. Builds and tests need only the shared tools.
	local PATH="$PWD/node_modules/.bin:$PATH"
	{
		for p in "${parts[@]}"; do
			[ -n "$build" ] || break
			run "$build" "$p" >"$logs/$s-$p.build.log" 2>&1
			rc=$?
			[ "$rc" -eq 0 ] || echo "build: FAIL $s $p=$rc"
		done
		for p in "${parts[@]}"; do
			run "$test" "$p" >"$logs/$s-$p.log" 2>&1
			rc=$?
			line="$line $p=$rc"
		done
		echo "$line secs=$((SECONDS - start))"
	} >"$logs/$s.txt"
}

# One lane: a worktree that tests every second commit. $1 the lane (0 or 1), $2 the repo. Reads the global commits.
lane() {
	local tree="$tmp/$1" repo="$2" i="$1"
	git -C "$repo" worktree add -q --detach "$tree" "${commits[$i]}" || return 1
	# A clone of the files (APFS), not a link: two builds must not write to one cache.
	[ ! -d "$repo/node_modules" ] || cp -cR "$repo/node_modules" "$tree/node_modules" || return 1
	cd "$tree" || return 1
	for (( ; i < ${#commits[@]}; i += 2)); do
		# A run can change a tracked file or leave an ignored one, and the next commit must not see it.
		git checkout -q -f --detach "${commits[$i]}" && git clean -qffdx -e /node_modules && one "$(git rev-parse --short "${commits[$i]}")"
	done
}

# Runs on each exit, also after an interrupt. Each lane is a process group, so its tests stop with it.
# shellcheck disable=SC2329 # called by the trap
cleanup() {
	local p t
	for p in $(jobs -pr); do kill -- "-$p" 2>/dev/null; done
	wait
	for t in "$tmp"/[01]; do
		[ ! -d "$t" ] || git worktree remove --force "$t"
	done
	rm -rf "$tmp"
}

usage() {
	echo "gate: $1; usage: gate.sh [--head] <base> <log-dir> [<project>] [<part>...]" >&2
	exit 2
}

main() {
	local head_only=0 ref base config c s f fail=0
	if [ "${1:-}" = --head ]; then
		head_only=1
		shift
	fi
	[ "$#" -ge 2 ] || usage "missing arguments"
	ref="$1" logs="$2"
	shift 2
	cd "$(git rev-parse --show-toplevel)" || return 2
	if [ -z "$(git branch --show-current)" ]; then
		echo "gate: detached HEAD; check out the branch of the run first" >&2
		return 2
	fi
	if [ -n "$(git status --short)" ]; then
		echo "gate: uncommitted changes; commit them first (the gate tests commits)" >&2
		return 2
	fi
	if ! base="$(git rev-parse --verify -q "$ref^{commit}")"; then
		echo "gate: '$ref' is not a commit" >&2
		return 2
	fi
	if ! config="$(git show "$base:.claude/factory.json")" || ! test="$(jq -er '.test | strings' <<<"$config")" \
		|| ! build="$(jq -r '.build // "" | strings' <<<"$config")"; then
		echo "gate: no usable .claude/factory.json with a \"test\" command at $ref" >&2
		return 2
	fi
	project='' parts=(all)
	if [[ "$config" == *"<project>"* ]]; then
		[ "$#" -ge 1 ] || usage "a command uses <project>"
		project="$1"
		shift
	fi
	if [[ "$config" == *"<part>"* || "$config" == *"<parts>"* ]]; then
		[ "$#" -ge 1 ] || usage "a command uses the parts"
		parts=("$@")
		shift "$#"
	fi
	[ "$#" -eq 0 ] || usage "no command uses '$1'"
	for c in "$project" "${parts[@]}"; do
		[[ "$c" =~ ^[a-z0-9-]*$ ]] || usage "bad name '$c'"
	done
	if [ "$head_only" -eq 1 ]; then
		commits=("$(git rev-parse HEAD)")
	else
		commits=()
		while read -r c; do commits+=("$c"); done < <(git rev-list --reverse "$base..HEAD")
	fi
	if [ "${#commits[@]}" -eq 0 ]; then
		echo "gate: no commits after $base" >&2
		return 2
	fi
	# The lanes run in other folders, so the log dir must be absolute.
	mkdir -p "$logs" && logs="$(CDPATH='' cd "$logs" && pwd)" || return 2
	# A result of an earlier run must not count for a commit that this run could not test.
	for c in "${commits[@]}"; do rm -f "$logs/$(git rev-parse --short "$c").txt" || return 2; done
	if [ "$head_only" -eq 1 ]; then
		one "$(git rev-parse --short HEAD)"
	else
		# The real path: mktemp gives one through the symlink /var, and a tool that asks for its folder gets the other one.
		tmp="$(mktemp -d)" && tmp="$(CDPATH='' cd "$tmp" && pwd -P)" || return 2
		trap cleanup EXIT
		trap 'exit 130' INT TERM
		renice -n 10 $$ >/dev/null 2>&1
		# Job control gives each lane its own process group (cleanup).
		set -m
		lane 0 "$PWD" &
		[ "${#commits[@]}" -lt 2 ] || lane 1 "$PWD" &
		wait
	fi
	for c in "${commits[@]}"; do
		s="$(git rev-parse --short "$c")"
		if [ ! -s "$logs/$s.txt" ]; then
			echo "gate: FAIL $s was not tested"
			fail=1
			continue
		fi
		cat "$logs/$s.txt"
		! grep -qE '^build: FAIL|=[1-9][0-9]* .*secs=' "$logs/$s.txt" || fail=1
	done
	# The changed shell files that still exist at HEAD.
	# -z: git quotes an unusual path name without it, and the quoted name is not a file.
	while IFS= read -r -d '' f; do
		[ -f "$f" ] || continue
		if ! shfmt -d -i 0 -bn -ci "$f" >/dev/null 2>&1 || ! shellcheck -x "$f" >/dev/null 2>&1; then
			echo "shell: FAIL $f"
			fail=1
		fi
	done < <(git diff -z --name-only "$base..HEAD" -- '*.sh')
	if [ "$fail" -eq 0 ]; then echo PASS; else echo FAIL; fi
	return "$fail"
}
main "$@"
exit $?
