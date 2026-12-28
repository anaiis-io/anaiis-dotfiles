#!/usr/bin/env bash
# Runs one CodeRabbit review of <base>..HEAD on this machine, so its findings come before the first push.
#
# Usage, inside the repo: bash ~/.claude/workflows/lib/coderabbit-review.sh <base> <out-file>
#   <out-file>  the findings, in the shape of codex-review.schema.json. The raw output is <out-file>.raw.
# It prints "coderabbit: <n> findings (<out-file>)" or "coderabbit: FAIL <reason>".
# Exit 0 for a complete review, 1 for any other result, 2 on a usage error.
#
# The review runs in a temporary clone: an ignored file of this checkout (a secret, spec/, tasks/) is not in it. The docs of
# CodeRabbit do not say whether the CLI reads ignored files.
# --deep uses the policy of a pull request review. No --use-credits: a review over the included limit must fail.
set -u
HERE="$(CDPATH='' cd "$(dirname "$0")" && pwd -P)" || exit 2
# shellcheck source=claude/workflows/lib/clean-env.sh
. "$HERE/clean-env.sh" || exit 2
clean_env "$HERE/coderabbit-review.sh" "$@" || exit 2

refuse() {
	echo "coderabbit-review: $1" >&2
	exit 2
}
failed() {
	echo "coderabbit: FAIL $1 (see $out.raw)"
	exit 1
}

[ "$#" -eq 2 ] || refuse "usage: coderabbit-review.sh <base> <out-file>"
cd "$(git rev-parse --show-toplevel)" || exit 2
base="$(git rev-parse --verify -q --end-of-options "$1^{commit}")" || refuse "'$1' is not a commit"
branch="$(git branch --show-current)"
[ -n "$branch" ] || refuse "detached HEAD; check out the branch of the run first"
[ -z "$(git status --porcelain)" ] || refuse "uncommitted changes; commit them first (the review sees commits)"
! git diff --quiet "$base...HEAD" || refuse "git diff $1...HEAD is empty; nothing to review"
mkdir -p "$(dirname "$2")" || exit 1
out="$(CDPATH='' cd "$(dirname "$2")" && pwd)/$(basename "$2")" || exit 1
# A result of an earlier review must not count for this one.
rm -f "$out" "$out.raw" "$out.log" || exit 1

head="$(git rev-parse HEAD)"
tmp="$(mktemp -d)" || exit 1
trap 'rm -rf "$tmp"' EXIT
# The branch only, as commits: the clone gets no hook and no setting of this checkout.
git clone -q --no-hardlinks --single-branch --branch "$branch" "file://$PWD" "$tmp/repo" || exit 1
# The branch can move before the clone reads it; the review is of the commit that was checked above.
git -C "$tmp/repo" reset -q --hard "$head" || exit 1
# CodeRabbit finds the plan and its limits by the remote.
if url="$(git remote get-url origin 2>/dev/null)"; then git -C "$tmp/repo" remote set-url origin "$url"; fi

# The plan includes a few reviews an hour. Past them, a review fails or costs money, as the settings of the plan say.
usage="$(cd "$tmp/repo" && coderabbit usage --agent </dev/null 2>/dev/null | jq -r '.includedReviews | select(.state == "available") | "\(.remaining) \(.limit) \((.fullCapacityInMs // 0) / 60000 | ceil)"' 2>/dev/null)"
read -r remaining limit minutes <<<"$usage"
if [ "${remaining:-}" = 0 ]; then
	echo "coderabbit: FAIL no included review is left; all $limit are back in $minutes minutes"
	exit 1
fi
echo "coderabbit: ${remaining:-an unknown number} of ${limit:-the} included reviews left before this one"

# The CLI says that a review can take up to 15 minutes. perl, because macOS 26 has no timeout command: its alarm outlives exec
# and ends the review with SIGALRM (128 + 14).
(cd "$tmp/repo" && perl -e 'alarm shift; exec @ARGV' 1800 coderabbit review --agent --deep --fresh --committed --base-commit "$base" </dev/null) >"$out.raw" 2>"$out.log"
rc=$?
[ "$rc" -ne 142 ] || failed "no result after 30 minutes"
# An error record can come with exit 0.
why="$(jq -rs '[.[] | select(.type == "error") | .message // .errorType // "error"] | join("; ")' "$out.raw" 2>/dev/null)" || failed "the output is not JSON lines, exit $rc"
[ -z "$why" ] || failed "$why"
[ "$rc" -eq 0 ] || failed "exit $rc"
# A complete review names itself so, skips no file, and gives as many findings as it counts.
jq -es '([.[] | select(.type == "complete")]) as $c | ([.[] | select(.type == "finding")] | length) as $n
	| ($c | length) == 1 and ($c[0] | .status == "review_completed" and (.outcome // "completed") == "completed"
		and (.unreviewedFileCount // 0) == 0 and .findings == $n)' "$out.raw" >/dev/null || failed "the review is not complete"
[ "$(git rev-parse HEAD)" = "$head" ] || failed "the branch changed during the review"
jq -s '{findings: [.[] | select(.type == "finding")] | to_entries | map(.key as $i | .value | {
	id: "LO-\($i + 1)",
	severity: ({critical: "critical", major: "high", minor: "medium", trivial: "low", info: "low", none: "low"}[.severity] // "medium"),
	file: (.fileName // ""), line: (.startLine // 0),
	scenario: ([.comment, .codegenInstructions, .title] | map(select(. != null and . != "")) | first // ""),
	suggested_fix: (.suggestions[0]? // "see the scenario" | tostring)
})}' "$out.raw" >"$out.new" || failed "the findings have another shape"
jq -e 'all(.findings[]; .file != "" and .scenario != "")' "$out.new" >/dev/null || failed "a finding has no file or no text"
mv "$out.new" "$out" || exit 1
echo "coderabbit: $(jq '.findings | length' "$out") findings ($out)"
