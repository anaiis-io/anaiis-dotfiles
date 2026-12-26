#!/usr/bin/env bash
# shellcheck disable=SC2329 # tested and on_branch are called through assert
# Offline test for claude/workflows/lib/gate.sh. A temporary git repo holds the settings file and three commits, which the
# gate tests in two worktrees (the order of the runs is free, the order of the output is not); stub
# make records each test run (the commit and the args), keeps a stand-in build per part, and fails where a marker
# file says so.
set -u
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
# shellcheck source=tests/lib/workflow.sh
. "$REPO_DIR/tests/lib/workflow.sh"

mkdir -p "$tmp/bin" "$tmp/rec"
cat >"$tmp/bin/direnv" <<'FAKE'
#!/usr/bin/env bash
# The gate must not run direnv: .envrc loads the secrets file. A call is recorded.
echo called >>"$(dirname "$0")/../rec/direnv"
shift 2
exec "$@"
FAKE
cat >"$tmp/bin/make" <<'FAKE'
#!/usr/bin/env bash
# Only "make build|test SITE=acme WORKER=<w>" is known; any other target or site fails with exit 9.
[[ "$*" =~ ^(build|test)\ SITE=acme\ WORKER=. ]] || exit 9
rec="$(dirname "$0")/../rec"
c="$(git rev-parse --short HEAD)"
w="${3#WORKER=}"
# No token of the caller's shell may reach make (the gate test passes two); the first PATH entry is recorded.
for v in SECRET_STORE_TOKEN CR_API_KEY BASH_ENV; do
	[ -z "${!v:-}" ] || echo "$c $w $v" >>"$rec/token"
done
[ "${PATH%%:*}" = "$(pwd -P)/node_modules/.bin" ] || echo "$1 ${PATH%%:*}" >>"$rec/path"
# A marker edit makes each run change a tracked file; one that starts with the change of another commit is recorded.
if [ -e "$rec/edit" ] && [ "$1" = build ] && [ "$w" = web ]; then
	[ "$(cat f1.txt)" = 1 ] || echo "$c" >>"$rec/carried"
	echo edited >f1.txt
	[ ! -e .build/left ] || echo "$c" >>"$rec/carried"
	mkdir -p .build && touch .build/left
fi
# A marker pair makes each run wait until two commits have started.
if [ -e "$rec/pair" ]; then
	touch "$rec/started-$c"
	for _ in $(seq 50); do
		[ "$(find "$rec" -name 'started-*' | wc -l)" -lt 2 ] || break
		sleep 0.1
	done
	[ "$(find "$rec" -name 'started-*' | wc -l)" -ge 2 ] || echo "$c" >>"$rec/alone"
fi
# A marker kill-<commit> stops the lane; a marker slow makes the run last.
[ ! -e "$rec/kill-$c" ] || kill -9 "$PPID"
[ ! -e "$rec/slow" ] || { echo "$$" >>"$rec/pids" && sleep 30; }
# A marker build-fail-<commit>-<worker> makes "make build" fail with exit 5, and leaves the old build in place.
if [ "$1" = build ] && [ -e "$rec/build-fail-$c-$w" ]; then
	echo "planted build error"
	exit 5
fi
# Both targets build this part, as a Makefile with "test: build" does. The build names its commit.
mkdir -p "${2#SITE=}/$w/.build"
echo "$c" >"${2#SITE=}/$w/.build/commit"
[ "$1" = test ] || exit 0
echo "$c $w" >>"$rec/runs"
# The built tests of a client read the build of each part: one of another commit, or none, fails with exit 4.
for l in $(cat "$rec/listed" 2>/dev/null); do
	[ "$(cat "${2#SITE=}/$l/.build/commit" 2>/dev/null)" = "$c" ] || exit 4
done
# A marker fail-<commit>-<worker> makes that run fail with exit 3.
[ ! -e "$rec/fail-$c-$w" ] || exit 3
FAKE
chmod +x "$tmp/bin/direnv" "$tmp/bin/make"
export PATH="$tmp/bin:$PATH"

repo="$tmp/repo"
# settings <repo> <json>: commit the settings file of the workflow
settings() {
	mkdir -p "$1/.claude"
	printf '%s\n' "$2" >"$1/.claude/factory.json"
	git -C "$1" add .claude
	git -C "$1" -c user.name=t -c user.email=t@example.com commit -q -m settings
}
MAKE='{"build": "make build SITE=<project> WORKER=<part>", "test": "make test SITE=<project> WORKER=<part>"}'
git init -q -b main "$repo"
echo .build/ >>"$repo/.git/info/exclude"
settings "$repo" "$MAKE"
git -C "$repo" switch -q -c feature
for n in 1 2 3; do
	echo "$n" >"$repo/f$n.txt"
	git -C "$repo" add "f$n.txt"
	git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q -m "c$n"
done
base="$(git -C "$repo" rev-parse main)"
c1="$(git -C "$repo" rev-parse --short HEAD~2)"
c2="$(git -C "$repo" rev-parse --short HEAD~1)"
c3="$(git -C "$repo" rev-parse --short HEAD)"
gate() { (cd "$repo" && SECRET_STORE_TOKEN=from-shell CR_API_KEY=from-shell BASH_ENV=/dev/null bash "$LIB/gate.sh" "$@" 2>&1); }
# $1 the expected record of test runs, one "<commit> <worker>" per line; each commit runs its parts in this order.
tested() { test "$(sort -s -k1,1 "$tmp/rec/runs" 2>/dev/null)" = "$(sort -s -k1,1 <<<"$1")"; }
# The checkout did not move, not even for a moment, and no worktree is left.
moves="$(git -C "$repo" reflog | wc -l)"
still() { test "$(git -C "$repo" branch --show-current)" = feature && test "$(git -C "$repo" reflog | wc -l)" = "$moves" && test "$(git -C "$repo" worktree list | wc -l)" -eq 1; }

out="$(gate "$base" "$tmp/l1" acme web api)"
rc=$?
assert "a clean branch passes (exit $rc)" test "$rc" -eq 0
assert "no token of the caller's shell reaches make" test ! -e "$tmp/rec/token"
assert "the gate does not run direnv" test ! -e "$tmp/rec/direnv"
assert "make finds the tools of its own checkout first, by the real path (got: $(cat "$tmp/rec/path" 2>/dev/null))" test ! -e "$tmp/rec/path"
assert "the output is oldest first" test "$(grep -oE "^($c1|$c2|$c3)" <<<"$out" | paste -sd ' ' -)" = "$c1 $c2 $c3"
assert "every commit is tested, web before api" tested "$(printf '%s web\n%s api\n%s web\n%s api\n%s web\n%s api' "$c1" "$c1" "$c2" "$c2" "$c3" "$c3")"
assert "one line per commit with each exit code" grep -qE "^$c2 web=0 api=0 secs=[0-9]+$" <<<"$out"
assert "the last line is PASS" test "$(tail -1 <<<"$out")" = PASS
assert "the checkout does not move, and no worktree is left" still
assert "each run has its own log" test -f "$tmp/l1/$c2-api.log"

rm -f "$tmp/rec/runs"
touch "$tmp/rec/fail-$c2-api"
out="$(gate "$base" "$tmp/l2" acme web api)"
rc=$?
assert "a failed run fails the gate (exit $rc)" test "$rc" -eq 1
assert "the line keeps the real exit code of the failed run" grep -qE "^$c2 web=0 api=3 " <<<"$out"
assert "the commits after a failure are still tested" grep -qE "^$c3 web=0 api=0 " <<<"$out"
assert "the last line is FAIL" test "$(tail -1 <<<"$out")" = FAIL
assert "the checkout does not move after a failure" still
rm -f "$tmp/rec/fail-$c2-api"

# Two commits at a time, each in its own worktree.
touch "$tmp/rec/pair"
gate "$base" "$tmp/l14" acme web api >/dev/null
assert "two commits run at the same time (alone: $(cat "$tmp/rec/alone" 2>/dev/null))" test ! -e "$tmp/rec/alone"
rm -f "$tmp"/rec/{pair,started-*}
touch "$tmp/rec/edit"
gate "$base" "$tmp/l15" acme web api >/dev/null
assert "a changed file and an ignored file of a run do not reach the next commit" test ! -e "$tmp/rec/carried"
assert "a file that a run changes does not reach the checkout" test "$(cat "$repo/f1.txt")" = 1
rm -f "$tmp/rec/edit"
# A lane that dies leaves its commits without a result: the results of the run before must not stand in for them.
# The lane of the first commit dies, so it never reaches the third one.
touch "$tmp/rec/kill-$c1"
out="$(gate "$base" "$tmp/l15" acme web api)"
rc=$?
assert "a commit with no result fails the gate (exit $rc, got: $out)" bash -c 'test "$0" -eq 1 && grep -qx "gate: FAIL $1 was not tested" <<<"$3" && grep -qx "gate: FAIL $2 was not tested" <<<"$3"' "$rc" "$c1" "$c3" "$out"
assert "a dead lane leaves no worktree" still
rm -f "$tmp/rec/kill-$c1"
# A result that cannot be deleted must not count as a new one.
chmod a-w "$tmp/l15"
out="$(gate "$base" "$tmp/l15" acme web api)"
rc=$?
chmod u+w "$tmp/l15"
assert "a log dir with old results that is read-only stops the gate (exit $rc)" test "$rc" -eq 2
# An interrupt stops the runs of both lanes too.
touch "$tmp/rec/slow"
(cd "$repo" && exec bash "$LIB/gate.sh" "$base" "$tmp/l16" acme web api >/dev/null 2>&1) &
pid=$!
for _ in $(seq 100); do
	[ "$(wc -l 2>/dev/null <"$tmp/rec/pids" || echo 0)" -lt 2 ] || break
	sleep 0.1
done
kill -TERM "$pid"
wait "$pid" 2>/dev/null
rc=$?
rm -f "$tmp/rec/slow"
stopped() {
	while read -r p; do ! kill -0 "$p" 2>/dev/null || return 1; done <"$tmp/rec/pids"
}
assert "both lanes ran before the interrupt" test "$(wc -l <"$tmp/rec/pids")" -eq 2
assert "an interrupted gate exits with an error (exit $rc)" test "$rc" -ne 0
assert "an interrupt leaves no run behind" stopped
assert "an interrupt leaves no worktree" still

# A build of another commit on disk must not change the result, in any part order. The first run starts with
# stale builds of both parts, the second one with no build.
echo "web api" >"$tmp/rec/listed"
for w in web api; do mkdir -p "$repo/acme/$w/.build" && echo stale >"$repo/acme/$w/.build/commit"; done
out="$(gate "$base" "$tmp/l11" acme web api)"
assert "a stale build does not fail a correct commit (web, api)" test "$(grep -cE '^[0-9a-f]{7,40} web=0 api=0 secs=[0-9]+$' <<<"$out")" -eq 3
assert "the gate passes over stale builds" test "$(tail -1 <<<"$out")" = PASS
rm -f "$repo"/acme/*/.build/commit
out="$(gate "$base" "$tmp/l12" acme api web)"
assert "a missing build does not fail a correct commit (api, web)" test "$(grep -cE '^[0-9a-f]{7,40} api=0 web=0 secs=[0-9]+$' <<<"$out")" -eq 3
rm -f "$tmp/rec/listed"

# A failed build, with test runs that all pass: the gate must fail and name the build, not print zeros and a bare FAIL.
rm -f "$tmp/rec/runs"
touch "$tmp/rec/build-fail-$c2-api"
out="$(gate "$base" "$tmp/l13" acme web api)"
rc=$?
assert "a failed build fails the gate (exit $rc)" test "$rc" -eq 1
assert "the output names the failed build and its exit code" grep -qx "build: FAIL $c2 api=5" <<<"$out"
assert "the output of the failed build is kept" grep -qx "planted build error" "$tmp/l13/$c2-api.build.log"
assert "a failed build adds no line that starts with a sha" test "$(grep -cE '^[0-9a-f]{7,40} ' <<<"$out")" -eq 3
assert "the last line after a failed build is FAIL" test "$(tail -1 <<<"$out")" = FAIL
assert "the tests still run after a failed build" tested "$(printf '%s web\n%s api\n%s web\n%s api\n%s web\n%s api' "$c1" "$c1" "$c2" "$c2" "$c3" "$c3")"
rm -f "$tmp/rec/build-fail-$c2-api"

# --head builds every listed part first too: both builds on disk are of the previous commit.
rm -f "$tmp/rec/runs"
echo "web api" >"$tmp/rec/listed"
for w in web api; do echo "$c2" >"$repo/acme/$w/.build/commit"; done
out="$(gate --head "$base" "$tmp/l3" acme web api)"
assert "--head tests HEAD only" tested "$(printf '%s web\n%s api' "$c3" "$c3")"
assert "--head passes over builds of the previous commit" test "$(tail -1 <<<"$out")" = PASS
rm -f "$tmp/rec/listed"

rm -f "$tmp/rec/runs"
echo dirty >"$repo/f1.txt"
expect_run "uncommitted changes stop the gate before any test" 2 "uncommitted changes" gate "$base" "$tmp/l4" acme web
git -C "$repo" checkout -q -- f1.txt
git -C "$repo" checkout -q --detach HEAD
expect_run "a detached HEAD stops the gate" 2 "detached HEAD" gate "$base" "$tmp/l4" acme web
git -C "$repo" switch -q feature
expect_run "an unknown base stops the gate" 2 "not a commit" gate nope "$tmp/l4" acme web
expect_run "a base equal to HEAD has nothing to test" 2 "no commits" gate HEAD "$tmp/l4" acme web
expect_run "no worker is a usage error" 2 "usage:" gate "$base" "$tmp/l4" acme
assert "no usage error ran a test" test ! -e "$tmp/rec/runs"

# A shell file that shfmt or shellcheck rejects fails the gate, even when every test passes.
# shellcheck disable=SC2016 # the literal $1 is the shellcheck warning that the bad file must carry
printf '#!/usr/bin/env bash\necho $1\n' >"$repo/bad.sh"
git -C "$repo" add bad.sh
git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q -m bad
out="$(gate --head "$base" "$tmp/l5" acme web)"
assert "a changed shell file with a shellcheck warning fails the gate" grep -qx "shell: FAIL bad.sh" <<<"$out"
assert "the lint failure makes the last line FAIL" test "$(tail -1 <<<"$out")" = FAIL

# A reflog base: right after a commit, HEAD@{1} is its parent.
cp "$repo/bad.sh" "$repo/bad3.sh"
git -C "$repo" add bad3.sh
git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q -m bad3
out="$(gate 'HEAD@{1}' "$tmp/l6" acme web)"
assert "a reflog base works" grep -qx "shell: FAIL bad3.sh" <<<"$out"

# git quotes a non-ASCII path name unless -z is set; the quoted name is no file, so the lint skipped it.
cp "$repo/bad.sh" "$repo/bád.sh"
git -C "$repo" add bád.sh
git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q -m bad4
out="$(gate --head "$base" "$tmp/l7" acme web)"
assert "a non-ASCII shell file name is linted too" grep -qx "shell: FAIL bád.sh" <<<"$out"

# With CDPATH set, cd prints the folder; a script path built from $(cd ... && pwd) then held a newline.
out="$(cd "$repo" && CDPATH=. bash "$LIB/gate.sh" --head "$base" "$tmp/l8" acme web 2>&1)"
assert "the gate runs with CDPATH set" grep -qE "^[0-9a-f]+ web=0 " <<<"$out"

# An older commit that tracks a file which is now ignored: the gate tests it, and the local copy stays out of reach.
ig="$tmp/ig"
git init -q -b main "$ig"
settings "$ig" "$MAKE"
git -C "$ig" switch -q -c feature
echo tracked >"$ig/local.txt"
git -C "$ig" add local.txt
git -C "$ig" -c user.name=t -c user.email=t@example.com commit -q -m track
git -C "$ig" rm -q --cached local.txt
echo local.txt >"$ig/.gitignore"
git -C "$ig" add .gitignore
git -C "$ig" -c user.name=t -c user.email=t@example.com commit -q -m ignore
echo local-secret >"$ig/local.txt"
out="$(cd "$ig" && bash "$LIB/gate.sh" main "$tmp/l9" acme web 2>&1)"
rc=$?
assert "a commit that tracks a now ignored file is tested (exit $rc, got: $out)" test "$rc:$(grep -c "web=0" <<<"$out")" = 0:2
assert "the ignored local file keeps its content" test "$(cat "$ig/local.txt")" = local-secret

# A repo with one part: the commands name no part, the run gives none, and the line says "all".
solo="$tmp/solo"
git init -q -b main "$solo"
settings "$solo" '{"test": "test -f ok.txt && ! read -r x"}'
git -C "$solo" switch -q -c feature
touch "$solo/ok.txt"
git -C "$solo" add ok.txt
git -C "$solo" -c user.name=t -c user.email=t@example.com commit -q -m ok
# This commit breaks the check and weakens the test command. The gate must use the command of the base.
git -C "$solo" rm -q ok.txt
settings "$solo" '{"test": "true"}'
solo() { (cd "$solo" && bash "$LIB/gate.sh" "$@" 2>&1); }
out="$(solo main "$tmp/s1")"
assert "a repo with no parts and no build is tested (got: $out)" grep -qE "^$(git -C "$solo" rev-parse --short HEAD~1) all=0 secs=" <<<"$out"
assert "a commit under test cannot change the test command (got: $out)" grep -qE "^$(git -C "$solo" rev-parse --short HEAD) all=1 secs=" <<<"$out"
expect_run "a name that no command uses is refused" 2 "no command uses 'web'" solo main "$tmp/s2" web
expect_run "a name with shell syntax is refused" 2 "bad name" gate "$base" "$tmp/s3" acme 'web;id'
git -C "$solo" switch -q --orphan bare
git -C "$solo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m bare
git -C "$solo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m next
expect_run "a base with no settings file is refused" 2 "no usable .claude/factory.json" solo HEAD~1 "$tmp/s4"

summary
