#!/usr/bin/env bash
# shellcheck disable=SC2329 # the helpers are called through assert
# Offline test for claude/workflows/lib/fold.sh with real git in scratch repos.
set -u
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
# shellcheck source=tests/lib/workflow.sh
. "$REPO_DIR/tests/lib/workflow.sh"

g() { git -C "$repo" "$@"; }
# $1 a file, $2 its text, then the arguments of git commit.
put() {
	printf '%s\n' "$2" >"$repo/$1"
	g add "$1"
	g commit -q "${@:3}"
}
# A new repo with one base commit on main and the branch claude-feat/x.
fresh() {
	repo="$tmp/$1"
	git init -q -b main "$repo"
	g config user.name t
	g config user.email t@example.com
	g config core.hooksPath /dev/null
	# With this setting git adds the diff to the message and cuts the message there, so the moved footer was lost.
	g config commit.verbose true
	g config commit.cleanup scissors
	put a.txt base -m base
	g switch -q -c claude-feat/x
	put a.txt one -m "feat(a): change a" -m "The reason for a." -m "Refs: ABC-1"
	put b.txt one -m "feat(b): add b" -m "Refs: ABC-1"
}
fold() { (cd "$repo" && SECRET_STORE_TOKEN=from-shell bash "$LIB/fold.sh" "${1:-main}" 2>&1); }
subjects() { g log --reverse --format=%s main..HEAD | paste -sd '|' -; }
tree() { g rev-parse 'HEAD^{tree}'; }

fresh plain
head="$(g rev-parse HEAD)"
expect_run "a branch with no correction has nothing to fold" 0 "nothing to fold" fold
assert "a branch with no correction does not move" test "$(g rev-parse HEAD)" = "$head"
assert "a branch with no correction gets no tag" test -z "$(g tag)"

# Two corrections, one of each kind, and a correction of a correction.
put b.txt two --fixup=HEAD
put a.txt two --squash=HEAD~2 -m "The form needs two."
put b.txt three --fixup=HEAD~1
raw="$(g rev-parse HEAD)" want="$(tree)"
out="$(fold)"
rc=$?
assert "corrections fold (exit $rc, got: $out)" test "$rc" -eq 0
assert "the units stay, in order" test "$(subjects)" = "feat(a): change a|feat(b): add b"
assert "the final tree is identical" test "$(tree)" = "$want"
assert "a correction lands in its owner" test "$(g show HEAD~1:a.txt)" = two
assert "a fixup of a fixup lands in the owner too" test "$(g show HEAD:b.txt)" = three
assert "the body of the owner, the reason of the correction, and one last footer" test "$(g log -1 --format=%B HEAD~1)" = "$(printf 'feat(a): change a\n\nThe reason for a.\n\nThe form needs two.\n\nRefs: ABC-1')"
assert "git reads the footer" test "$(g log -1 --format='%(trailers:key=Refs,valueonly)' HEAD~1)" = ABC-1
assert "the raw series stays under a tag" test "$(g rev-parse 'safety/pre-fold-claude-feat/x')" = "$raw"
assert "the output names the counts" grep -qF 'folded: 5 commits into 2' <<<"$out"
assert "the base did not move" test "$(g merge-base main HEAD)" = "$(g rev-parse main)"

# A repair after the gate: the second fold gets its own tag.
put b.txt four --fixup=HEAD
raw2="$(g rev-parse HEAD)"
fold >/dev/null
assert "a second fold keeps the first tag" test "$(g rev-parse 'safety/pre-fold-claude-feat/x')" = "$raw"
assert "a second fold has its own tag" test "$(g rev-parse 'safety/pre-fold-claude-feat/x-2')" = "$raw2"

# Every footer line stays a footer, in its order, and once.
fresh footers
put a.txt two -m "feat(a): own" -m "Why." -m "Reviewed-by: R <r@example.com>
Co-Authored-By: C <c@example.com>
Closes: ABC-1
Refs: ABC-2"
put a.txt three --squash=HEAD -m "More." -m "Refs: ABC-2"
fold >/dev/null
assert "a squash keeps each footer line (got: $(g log -1 --format='%(trailers)'))" test "$(g log -1 --format='%(trailers)' | paste -sd '|' -)" = "Reviewed-by: R <r@example.com>|Co-Authored-By: C <c@example.com>|Closes: ABC-1|Refs: ABC-2|"

# main moved on: the fold must not carry the branch to the new main.
fresh moved
put b.txt two --fixup=HEAD
g switch -q main
put m.txt m -m "feat(m): move main"
old="$(g rev-parse main~1)"
g switch -q claude-feat/x
expect_run "a base that is not an ancestor is refused" 2 "not an ancestor" fold main
fold "$old" >/dev/null
assert "the fold holds the old base" test "$(g merge-base main HEAD)" = "$old"

# Each refusal leaves the branch as it was.
stays() { test "$(g rev-parse claude-feat/x)" = "$head" && test "$(g branch --show-current)" = claude-feat/x && test -z "$(g status --porcelain)"; }
fresh conflict
put a.txt two -m "feat(a): change a again" -m "Refs: ABC-1"
put a.txt three --fixup=HEAD~2
head="$(g rev-parse HEAD)"
out="$(fold)"
rc=$?
assert "a conflict fails (exit $rc)" test "$rc" -eq 1
assert "a conflict names the file and the correction (got: $out)" bash -c 'grep -qF a.txt <<<"$0" && grep -qF "fixup! feat(a): change a" <<<"$0"' "$out"
assert "a conflict leaves the branch as it was" stays

fresh orphan
put b.txt two -m "fixup! feat(z): no such commit"
head="$(g rev-parse HEAD)"
expect_run "a correction with no owner is refused" 2 "0 commits before it have the subject" fold
assert "a refused correction leaves the branch as it was" stays

fresh twins
put b.txt two -m "feat(b): add b" -m "Refs: ABC-1"
put b.txt three --fixup=HEAD
head="$(g rev-parse HEAD)"
expect_run "a correction with two possible owners is refused" 2 "2 commits before it have the subject" fold
assert "two possible owners leave the branch as it was" stays

fresh empty
put b.txt two -m "feat(b): change b" -m "Refs: ABC-1"
put b.txt one --fixup=HEAD
head="$(g rev-parse HEAD)"
expect_run "a correction that undoes its whole owner fails" 1 "fold: FAIL" fold
assert "an empty owner leaves the branch as it was" stays

fresh pushed
git init -q --bare "$tmp/origin.git"
g remote add origin "$tmp/origin.git"
put b.txt two --fixup=HEAD
head="$(g rev-parse HEAD)"
fold >/dev/null
assert "a branch that origin does not have folds" test "$(subjects)" = "feat(a): change a|feat(b): add b"
g push -q origin claude-feat/x
put b.txt three --fixup=HEAD
head="$(g rev-parse HEAD)"
expect_run "a pushed branch is never folded" 2 "is on origin" fold
assert "a pushed branch stays as it was" stays
g remote set-url origin "$tmp/no-such.git"
expect_run "an origin that does not answer is refused" 2 "cannot read origin" fold

fresh dirty
put b.txt two --fixup=HEAD
echo change >"$repo/b.txt"
expect_run "uncommitted changes are refused" 2 "uncommitted changes" fold
g checkout -q -- b.txt
g checkout -q --detach
expect_run "a detached HEAD is refused" 2 "check out the module branch" fold
g switch -q claude-feat/x
g switch -q -C main
expect_run "main is never folded" 2 "check out the module branch" fold HEAD~1
expect_run "no base is a usage error" 2 "usage:" bash -c 'cd "$0" && bash "$1"' "$repo" "$LIB/fold.sh"

summary
