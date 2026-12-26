#!/usr/bin/env bash
# The fold step of a module: each correction (a "fixup!" or "squash!" commit) goes into the commit of this
# branch that it corrects, so the series that a person reads holds one commit for each change, with its reason.
# Every other commit stays as its author wrote it. It runs before the first push only, and it never pushes.
#
# Usage: bash ~/.claude/workflows/lib/fold.sh <base>, inside the repo
#   fixup!   the correction disappears into its owner; squash! also adds its body to the message of the owner
# The base stays fixed: a fold onto a newer main would mix its conflicts with the ones of the corrections.
# The raw series stays under the tag safety/pre-fold-<branch> (-2, -3, ... for a later fold of the same branch).
# Exit 0 folded, or nothing to fold; 1 a conflict or a changed tree (the branch is as it was); 2 a refusal.
set -u
# git runs the hooks of the repo: no token of the caller may reach them.
HERE="$(CDPATH='' cd "$(dirname "$0")" && pwd -P)" || exit 2
# shellcheck source=claude/workflows/lib/clean-env.sh
. "$HERE/clean-env.sh" || exit 2
clean_env "$HERE/fold.sh" "$@" || exit 2
cd "$(git rev-parse --show-toplevel)" || exit 2

refuse() {
	echo "fold: $1" >&2
	exit 2
}

# The body is a function: bash reads it fully before it runs, and in the dotfiles repo the rebase can change this file.
main() {
	[ "$#" -eq 1 ] || refuse "usage: fold.sh <base>"
	local base branch old marked sha subject owner n remote tag i=1 out left
	branch="$(git branch --show-current)"
	case "$branch" in "" | main | master) refuse "check out the module branch first" ;; esac
	[ -z "$(git status --porcelain)" ] || refuse "uncommitted changes; commit them first"
	base="$(git rev-parse --verify -q "$1^{commit}")" || refuse "'$1' is not a commit"
	git merge-base --is-ancestor "$base" HEAD || refuse "'$1' is not an ancestor of $branch"
	[ -z "$(git rev-list --merges "$base..HEAD")" ] || refuse "a merge commit is on $branch"
	old="$(git rev-parse HEAD)"
	marked="$(git log --reverse --format='%H %s' "$base..HEAD" | grep -E '^[0-9a-f]+ (fixup|squash|amend)! ')"
	if [ -z "$marked" ]; then
		echo "folded: nothing to fold"
		return 0
	fi
	if git remote get-url origin >/dev/null 2>&1; then
		remote="$(git ls-remote origin "refs/heads/$branch")" || refuse "cannot read origin, so it is not sure that $branch is unpublished"
		[ -z "$remote" ] || refuse "$branch is on origin; a published commit is never rewritten, so correct it with a new commit"
	fi
	# git finds an owner by its subject. It leaves a correction with no owner in place and takes the first of two.
	while read -r sha subject; do
		owner="$subject"
		while [[ "$owner" =~ ^(fixup|squash|amend)!\ (.*)$ ]]; do owner="${BASH_REMATCH[2]}"; done
		n="$(git log --format=%s "$base..$sha^" | grep -cxF -- "$owner")"
		[ "$n" -eq 1 ] || refuse "$n commits before it have the subject of ${sha:0:7} $subject"
	done <<<"$marked"

	tag="safety/pre-fold-$branch"
	while git rev-parse -q --verify "refs/tags/$tag" >/dev/null; do
		i=$((i + 1))
		tag="safety/pre-fold-$branch-$i"
	done
	git tag "$tag" "$old" || return 1

	# Outside the repo, because the rebase changes the files of the checkout.
	tmp="$(mktemp -d)" || return 1
	trap 'rm -rf "$tmp"' EXIT
	# The message of a squash: git puts the added body after the footer, so the footer lines move back to the end, each
	# one once.
	cat >"$tmp/editor" <<'EDITOR'
#!/usr/bin/env bash
footer='^(Refs|Closes|[A-Z][A-Za-z]*(-[A-Za-z]+)+): '
lines="$(grep -E "$footer" "$1" | awk '!seen[$0]++')"
{
	grep -vE "$footer" "$1"
	[ -z "$lines" ] || printf '\n%s\n' "$lines"
} >"$1.new" && mv "$1.new" "$1"
EDITOR
	chmod +x "$tmp/editor"
	if ! out="$(GIT_SEQUENCE_EDITOR=: GIT_EDITOR="$tmp/editor" git -c core.commentChar='#' -c rebase.autoStash=false -c commit.verbose=false -c commit.cleanup=strip \
		rebase -i --autosquash --no-update-refs "$base" 2>&1)"; then
		echo "fold: FAIL ${branch}: git could not fold this commit:"
		git log -1 --format='  %h %s' REBASE_HEAD 2>/dev/null
		git diff --name-only --diff-filter=U | sed 's/^/  conflict in /'
		printf '%s\n' "$out" | tail -5 | sed 's/^/  | /'
		git rebase --abort
		echo "fold: $branch is as it was. A correction belongs to the newest commit that touched its lines."
		return 1
	fi
	left="$(git log --format=%s "$base..HEAD" | grep -cE '^(fixup|squash|amend)! ')"
	if [ "$left" -ne 0 ] || [ "$(git rev-parse 'HEAD^{tree}')" != "$(git rev-parse "$old^{tree}")" ]; then
		echo "fold: FAIL $left corrections are left, or the final tree changed; $branch goes back to ${old:0:7}"
		git reset -q --keep "$old"
		return 1
	fi
	git log --reverse --format='%h %s' "$base..HEAD"
	echo "folded: $(git rev-list --count "$base..$old") commits into $(git rev-list --count "$base..HEAD"); the final tree is identical; raw series: $tag"
}
main "$@"
exit $?
