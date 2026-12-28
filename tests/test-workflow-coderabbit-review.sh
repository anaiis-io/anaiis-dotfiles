#!/usr/bin/env bash
# shellcheck disable=SC2329,SC1091 # the helpers are called through assert
# Offline test for claude/workflows/lib/coderabbit-review.sh. A fake coderabbit records its arguments, its folder, and the
# variables that must not reach it, then prints the records in the file reply and exits with the code in the file code.
# The records have the fields of a real review (CLI of 2026-11-16); the texts are made up.
set -u
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
# shellcheck source=tests/lib/workflow.sh
. "$REPO_DIR/tests/lib/workflow.sh"

mkdir -p "$tmp/bin" "$tmp/rec"
cat >"$tmp/bin/coderabbit" <<'FAKE'
#!/usr/bin/env bash
rec="$(dirname "$0")/../rec"
[ "$1" != usage ] || exec cat "$rec/usage"
printf '%s\n' "$@" >"$rec/args"
printf '%s\n' "${SECRET_STORE_TOKEN:-none}" >"$rec/leak"
git ls-files -o >"$rec/untracked"
git ls-files >"$rec/tracked"
git remote get-url origin >"$rec/origin"
git rev-parse HEAD >"$rec/head"
[ ! -e "$rec/hang" ] || kill -ALRM "$$"
cat "$rec/reply"
[ ! -e "$rec/move" ] || git -C "$(cat "$rec/move")" commit -q --allow-empty -m "a commit during the review"
exit "$(cat "$rec/code")"
FAKE
chmod +x "$tmp/bin/coderabbit"
export PATH="$tmp/bin:$PATH"

repo="$tmp/repo"
git init -q -b main "$repo"
cd "$repo" || exit 1
git config user.name t
git config user.email t@example.com
git remote add origin https://example.com/o/r.git
echo secret/ >.gitignore
git add .gitignore && git commit -qm base
base="$(git rev-parse HEAD)"
git switch -qc claude-fix/abc-1-x
echo 'echo hi' >a.sh && git add a.sh && git commit -qm change
mkdir secret && echo private >secret/key

CTX='{"type":"review_context","reviewType":"committed","currentBranch":"b","baseBranch":"main","workingDirectory":"/x"}
{"type":"heartbeat","status":"reviewing"}'
finding() { jq -nc --arg s "$1" '{type:"finding",severity:$s,fileName:"a.sh",title:"T",comment:"**T**\n\nmade up",startLine:3,endLine:4,codegenInstructions:"do",suggestions:[]}'; }
complete() { jq -nc --argjson n "$1" '{type:"complete",status:"review_completed",findings:$n,reviewedFiles:["a.sh"],outcome:"completed",message:"Review completed"}'; }
left() { jq -nc --argjson n "$1" '{type:"status",phase:"usage",includedReviews:{state:"available",limit:5,remaining:$n,fullCapacityInMs:2124507}}' >"$tmp/rec/usage"; }
left 4
result="$tmp/out/local/findings.json"
# review <exit code of the fake> <records>: runs the script with them
review() {
	printf '%s' "$1" >"$tmp/rec/code"
	printf '%s\n' "$CTX" "$2" >"$tmp/rec/reply"
	SECRET_STORE_TOKEN=x bash "$LIB/coderabbit-review.sh" "$base" "$result"
}

expect_run "a complete review passes" 0 "coderabbit: 2 findings" review 0 "$(
	finding major
	finding info
	complete 2
)"
assert "the findings have the shape and the severities of the Codex schema" holds "$(cat "$result")" '.findings == [{id:"LO-1",severity:"high",file:"a.sh",line:3,scenario:"**T**\n\nmade up",suggested_fix:"see the scenario"},{id:"LO-2",severity:"low",file:"a.sh",line:3,scenario:"**T**\n\nmade up",suggested_fix:"see the scenario"}]'
assert_eq "the review compares HEAD with the base under the policy of a PR, and spends no credit" "review --agent --deep --fresh --committed --base-commit $base" "$(paste -sd ' ' "$tmp/rec/args")"
assert_eq "no variable of the caller reaches the CLI" none "$(cat "$tmp/rec/leak")"
assert_eq "the CLI sees HEAD" "$(git rev-parse HEAD)" "$(cat "$tmp/rec/head")"
assert_eq "an ignored file of the checkout is out of reach" "" "$(cat "$tmp/rec/untracked")"
assert_eq "the clone names the real remote" https://example.com/o/r.git "$(cat "$tmp/rec/origin")"

# Each planted fault must fail and take away the findings file of an earlier review.
bad() {
	echo stale >"$result"
	expect_run "planted: $1" 1 "$2" review "$3" "$4"
	assert "no findings file after: $1" test ! -e "$result"
}
expect_run "a clean review passes" 0 "coderabbit: 0 findings" review 0 "$(complete 0)"
bad "an error record with exit 0" "FAIL made-up error" 0 "$(
	echo '{"type":"error","message":"made-up error"}'
	complete 0
)"
bad "a stop before the end" "not complete" 0 "$(finding minor)"
bad "a lost finding" "not complete" 0 "$(
	finding minor
	complete 2
)"
bad "a skipped review" "not complete" 0 '{"type":"complete","status":"review_skipped","findings":0}'
bad "a review with warnings" "not complete" 0 "$(complete 0 | jq -c '.outcome = "completed_with_warnings"')"
bad "a file that was not reviewed" "not complete" 0 "$(complete 0 | jq -c '.unreviewedFileCount = 1')"
bad "a failed command" "FAIL exit 1" 1 "$(complete 0)"
bad "text that is no JSON" "not JSON lines" 0 "Rate limit"
bad "a finding with no text" "no file or no text" 0 "$(
	finding minor | jq -c 'del(.comment, .codegenInstructions, .title)'
	complete 1
)"

touch "$tmp/rec/hang"
bad "a review that does not end" "no result after 30 minutes" 0 "$(complete 0)"
rm "$tmp/rec/hang"
echo "$repo" >"$tmp/rec/move"
bad "a commit during the review" "the branch changed" 0 "$(complete 0)"
rm "$tmp/rec/move"

# A review past the included ones could cost money.
left 0
rm "$tmp/rec/args"
bad "no included review is left" "all 5 are back in 36 minutes" 0 "$(complete 0)"
assert "no review starts then" test ! -e "$tmp/rec/args"
echo '{"includedReviews":{"state":"unavailable"}}' >"$tmp/rec/usage"
expect_run "an unknown number of reviews does not stop the run" 0 "an unknown number" review 0 "$(complete 0)"
left 4

echo dirty >>a.sh
expect_run "uncommitted changes are refused" 2 "uncommitted changes" review 0 "$(complete 0)"
git checkout -q a.sh
base=nope
expect_run "a base that is no commit is refused" 2 "not a commit" review 0 "$(complete 0)"
base=HEAD
expect_run "an empty diff is refused" 2 "nothing to review" review 0 "$(complete 0)"

summary
