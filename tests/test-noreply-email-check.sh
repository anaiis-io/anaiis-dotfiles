#!/usr/bin/env bash
# tests/test-noreply-email-check.sh -- the noreply email guard (issue 40).
#
# Contract: in a repo whose root holds .require-noreply-email, the pre-commit
# dispatcher rejects a commit whose author or committer email is not a GitHub
# noreply address, and the pre-push dispatcher rejects a push that sends such a
# commit, before the test suite runs. A repo without the marker is not checked.
# SKIP_EMAIL_CHECK=1 bypasses both.
#
# Push mode skips only history that the push destination already holds. When the
# old tip of the pushed ref is unknown, the check asks the destination for its refs
# (git ls-remote on the URL that git gives to pre-push) and trusts no other remote.
# Every remote in these cases is a local bare repo, so no case uses the network.
#
# Why: on 2026-11-05 a commit with a private address reached `git push`, and
# GitHub's GH007 caught it only at the server. GH007 does not know a work email,
# so a work email would have been published.
#
# Method: a table. Each row gets its own copy of a prepared repo, runs one thing in it, and names the
# full result: the verdict, and every address that the check reports. The rows run side by side.
#
# Hermetic: HOME points at a throwaway tree whose ~/.claude links into this checkout
# (tests/lib/fresh-home.sh). The real installer puts the shims into the prepared repos, and the commits
# and pushes under test run through them.

# shellcheck disable=SC2016,SC2034 # the body of a row is code that runs later, with these variables
set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
INSTALLER="$REPO_DIR/claude/scripts/install-repo-hooks.sh"
PRE_PUSH="$REPO_DIR/claude/hooks/repo-pre-push.sh"
COMMIT_MSG="$REPO_DIR/claude/hooks/repo-commit-msg.sh"
ENSURE="$REPO_DIR/claude/hooks/ensure-repo-hooks.sh"
GH_HELPER="$REPO_DIR/claude/scripts/gh-noreply-address.sh"

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/fresh-home.sh
. "$REPO_DIR/tests/lib/fresh-home.sh"
HOME="$(TMPDIR="$WORK" fresh_home_new "$REPO_DIR")"
if [ -n "${CHECK:-}" ]; then # a copy of the check with a planted fault
	rm "$HOME/.claude/scripts" && mkdir "$HOME/.claude/scripts"
	ln -s "$REPO_DIR"/claude/scripts/* "$HOME/.claude/scripts/"
	rm "$HOME/.claude/scripts/noreply-email-check.sh"
	cp "$CHECK" "$HOME/.claude/scripts/noreply-email-check.sh" || exit 1 # a copy, so it finds its neighbors here
fi
export HOME

# A stub gh answers the one call that gh-noreply-address.sh makes, so no row reads the real gh or the
# network. STUB_GH_USER is the address to print. Empty makes it fail, like a gh that is not signed in.
mkdir -p "$WORK/ghstub"
cat >"$WORK/ghstub/gh" <<'STUB'
#!/bin/sh
[ "$1 $2 $3" = "api user --jq" ] && [ "$4" = '"\(.id)+\(.login)@users.noreply.github.com"' ] || {
	echo "stub gh: unexpected arguments: $*" >&2
	exit 64
}
[ -n "${STUB_GH_USER:-}" ] || {
	echo "gh: not logged in" >&2
	exit 4
}
printf '%s\n' "$STUB_GH_USER"
STUB
chmod +x "$WORK/ghstub/gh"
export PATH="$WORK/ghstub:$PATH"
unset STUB_GH_USER GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL \
	GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE SKIP_EMAIL_CHECK 2>/dev/null || true

NR='123456+octo@users.noreply.github.com'
BAD='a@example.com'
ZERO=0000000000000000000000000000000000000000
UNKNOWN=1111111111111111111111111111111111111111
C='git commit -q --allow-empty -m x' # a row expands it without quotes, on purpose

# ---- Prepared repos ---------------------------------------------------------
# quiet <git arguments>: git with every hook off
quiet() { git -c core.hooksPath=/dev/null "$@"; }

# marked: the repo asks for noreply addresses. plain: it does not. Both hold a stub test suite.
for repo in marked plain; do
	git init -q -b main "$WORK/$repo"
	cd "$WORK/$repo" || exit 1
	git config user.name Octo
	git config user.email "$NR"
	mkdir tests
	printf '#!/usr/bin/env bash\ntouch .suite-ran\n' >tests/run-all.sh
	[ "$repo" = plain ] || echo '# opt-in marker' >.require-noreply-email
	git add .
	quiet commit -q -m init
	bash "$INSTALLER" >/dev/null 2>&1
done
# history: marked, plus a commit OLD with a private address and a good commit TOP after it
cp -R "$WORK/marked" "$WORK/history"
cd "$WORK/history" || exit 1
BASE="$(git rev-parse HEAD)"
GIT_AUTHOR_EMAIL="$BAD" quiet commit -q --allow-empty -m old
OLD="$(git rev-parse HEAD)"
quiet commit -q --allow-empty -m top
TOP="$(git rev-parse HEAD)"
cd "$REPO_DIR" || exit 1

# ---- What a row can do ------------------------------------------------------
# said: each finding of the check, short, and each word that its text must never hold
said() {
	sed -nE '/^noreply-email-check: /{s///; s/commit [0-9a-f]{12} /commit /; s/, which is not a GitHub noreply address\.$//; s/; skipping only.*//; p;}' "$D.out"
	grep -o -e '--amend' -e '--global' -e 'unbound variable' "$D.out"
}

# try <VAR=value>... <command>: did the command make a commit?
try() {
	local before
	before="$(git rev-parse HEAD)"
	env "$@" >"$D.out" 2>&1
	if [ "$(git rev-parse HEAD)" = "$before" ]; then echo rejected; else echo accepted; fi
	said
}

# push <git push arguments>: a real push through the shim
push() {
	if git push -q "$@" >"$D.out" 2>&1; then
		echo accepted
	elif grep -q '^noreply-email-check: .* uses "' "$D.out"; then
		echo rejected
	else
		echo "error: $(cat "$D.out")"
	fi
	said
}

# pre_push <sha> <old sha of the ref> [url]: the dispatcher, called as git does. The suite must run after a yes only.
pre_push() {
	rm -f .suite-ran
	if echo "refs/heads/x $1 refs/heads/x $2" | bash "$PRE_PUSH" origin "${3-$D.none}" >"$D.out" 2>&1; then echo accepted; else echo rejected; fi
	[ ! -e .suite-ran ] || echo "suite ran"
	said
}

# bare <name> [<sha> <ref>]: a destination, with one commit in it
bare() {
	git init -q --bare "$D.$1"
	[ $# -eq 1 ] || quiet push -q "$D.$1" "$2:refs/heads/$3"
}

# row <name> <repo> <body> <result>
ROWS=()
WANT=()
row() {
	local i=${#ROWS[@]}
	ROWS[i]="$1"
	WANT[i]="$4"
	(
		D="$WORK/row.$i"
		cp -R "$WORK/$2" "$D"
		cd "$D" || exit
		eval "$3"
	) >"$WORK/result.$i" 2>&1 &
	[ $((i % 8)) -ne 7 ] || wait # bash 3.2 has no wait -n
}

AUTHOR="the next commit's GIT_AUTHOR_IDENT uses"
COMMITTER="the next commit's GIT_COMMITTER_IDENT uses"
OLD_FOUND="commit (author) uses \"$BAD\""

# 1. A commit: every way to give an identity
row "1.1 a private author" marked 'try GIT_AUTHOR_EMAIL=$BAD $C' "rejected
$AUTHOR \"$BAD\""
row "1.2 a private committer" marked 'try GIT_COMMITTER_EMAIL=$BAD $C' "rejected
$COMMITTER \"$BAD\""
row "1.3 git -c user.email" marked 'try git -c user.email=$BAD commit -q --allow-empty -m x' "rejected
$AUTHOR \"$BAD\"
$COMMITTER \"$BAD\""
row "1.4 --author" marked 'try $C --author="A <$BAD>"' "rejected
$AUTHOR \"$BAD\""
row "1.5 --amend --reset-author" marked 'try git -c user.email=$BAD commit -q --amend --allow-empty --reset-author --no-edit' "rejected
$AUTHOR \"$BAD\"
$COMMITTER \"$BAD\""
row "1.6 a look-alike domain" marked 'try GIT_AUTHOR_EMAIL=octo@users.noreply.github.com.evil.io $C' "rejected
$AUTHOR \"octo@users.noreply.github.com.evil.io\""
for good in "$NR" octo@users.noreply.github.com '41898282+github-actions[bot]@users.noreply.github.com' noreply@github.com; do
	row "1.7 $good is fine" marked 'try GIT_AUTHOR_EMAIL="$good" GIT_COMMITTER_EMAIL="$good" $C' accepted
done
row "1.8 a repo without the marker" plain 'try GIT_AUTHOR_EMAIL=$BAD GIT_COMMITTER_EMAIL=$BAD $C' accepted
row "1.9 SKIP_EMAIL_CHECK=1" marked 'try SKIP_EMAIL_CHECK=1 GIT_AUTHOR_EMAIL=$BAD $C' accepted

# 2. A push: which commits count. The destination decides, and only what it holds is left out.
row "2.1 one private address in the range" history 'bare d; pre_push $TOP $BASE "$D.d"' "rejected
$OLD_FOUND"
row "2.2 a private committer" marked 'GIT_COMMITTER_EMAIL=$BAD quiet commit -q --allow-empty -m x; bare d; pre_push HEAD $BASE "$D.d"' "rejected
commit (committer) uses \"$BAD\""
row "2.3 a deletion sends nothing, so no suite" history 'pre_push $ZERO $OLD' accepted
row "2.4 a new branch, the destination holds the commit" history 'bare d $OLD legacy; pre_push $TOP $ZERO "$D.d"' "accepted
suite ran"
row "2.5 a new branch, the destination lacks it" history 'bare d; pre_push $TOP $ZERO "$D.d"' "rejected
$OLD_FOUND"
row "2.6 an old tip that the clone lacks, the destination lacks the commit" history 'bare d; pre_push $TOP $UNKNOWN "$D.d"' "rejected
$OLD_FOUND"
row "2.7 an old tip that the clone lacks, the destination holds the commit" history 'bare d $OLD legacy; pre_push $TOP $UNKNOWN "$D.d"' "accepted
suite ran"
row "2.8 a known old tip is enough, also when the destination does not answer" history 'pre_push $TOP $OLD | sed "s#$WORK/[^\"]*#URL#"' 'accepted
suite ran
could not list the refs of "URL"'
row "2.9 no answer and a new ref: the whole history counts" history 'pre_push $TOP $ZERO | sed "s#$WORK/[^\"]*#URL#"' "rejected
could not list the refs of \"URL\"
$OLD_FOUND"
row "2.10 no URL, as from an old shim" history 'pre_push $TOP $ZERO ""' "rejected
could not list the refs of the destination (no URL)
$OLD_FOUND"
row "2.11 a repo without the marker" history 'git rm -q .require-noreply-email; bare d; pre_push $TOP $BASE "$D.d"' "accepted
suite ran"
row "2.12 SKIP_EMAIL_CHECK=1" history 'export SKIP_EMAIL_CHECK=1; bare d; pre_push $TOP $BASE "$D.d"' "accepted
suite ran"
# ls-remote hangs: a wrapper git sleeps on it. The check gives up at the limit, long before the sleep ends.
row "2.13 a destination that hangs" history 'mkdir "$D.slow"
	printf "#!/bin/sh\n[ \"\$1\" = ls-remote ] && exec sleep 30\nexec \"%s\" \"\$@\"\n" "$(command -v git)" >"$D.slow/git"
	chmod +x "$D.slow/git"
	bare d $OLD legacy
	SECONDS=0
	PATH="$D.slow:$PATH" NOREPLY_LS_REMOTE_TIMEOUT=1 pre_push $TOP $ZERO "$D.d" | sed "s#$WORK/[^\"]*#URL#"
	[ $SECONDS -lt 15 ] || echo "waited $SECONDS s"' "rejected
could not list the refs of \"URL\"
$OLD_FOUND"

# 3. Real pushes: no other remote and no stale ref may vouch for a commit
row "3.1 only another remote holds the commit" history 'bare work $OLD x; bare origin
	git remote add work "$D.work"; git remote add origin "$D.origin"; git fetch -q work
	push origin main:refs/heads/x' "rejected
$OLD_FOUND"
row "3.2 the destination holds it" history 'bare origin $OLD legacy; git remote add origin "$D.origin"; push origin main:refs/heads/x' accepted
row "3.3 a stale tracking ref" history 'bare origin; git remote add origin "$D.origin"; git update-ref refs/remotes/origin/x $OLD; push origin main:refs/heads/y' "rejected
$OLD_FOUND"
row "3.4 a bare URL that lacks it" history 'bare d; push "$D.d" main:refs/heads/x' "rejected
$OLD_FOUND"
row "3.5 a bare URL that holds it" history 'bare d $OLD legacy; push "$D.d" main:refs/heads/x' accepted
split='bare fetch $OLD x; git remote add split "$D.fetch"; git remote set-url --push split "$D.push"; git fetch -q split;'
row "3.6 only the fetch URL holds it, the push goes elsewhere" history "$split"' bare push; push split main:refs/heads/x' "rejected
$OLD_FOUND"
row "3.7 the push URL holds it" history "$split"' bare push $OLD legacy; push split main:refs/heads/x' accepted
# A merge brings in history that the destination holds on another ref. The old tip alone is not enough.
merge='git checkout -q -b feat $BASE; quiet commit -q --allow-empty -m c2; tip=$(git rev-parse HEAD); quiet merge -q --no-ff -m merge $OLD;'
row "3.8 a merge of history that the destination holds" history "$merge"' bare d $OLD old; quiet push -q "$D.d" $tip:refs/heads/feat; push "$D.d" feat' accepted
row "3.9 the same merge, the destination lacks that history" history "$merge"' bare d $tip feat; push "$D.d" feat' "rejected
$OLD_FOUND"

# 4. Addresses in trailers. They are published like an author.
IN_MSG='the commit message trailer'
row "4.1 a work address in Co-Authored-By" marked 'try $C -m "Co-Authored-By: Pat <pat@example.com>"' "rejected
$IN_MSG \"Co-Authored-By\" lists \"pat@example.com\""
row "4.2 any trailer counts, and each bad one is named" marked 'try $C -m "Reviewed-by: Rae <rae@example.com>
Co-Authored-By: Pat <pat@example.com>"' "rejected
$IN_MSG \"Reviewed-by\" lists \"rae@example.com\"
$IN_MSG \"Co-Authored-By\" lists \"pat@example.com\""
GOOD="Co-Authored-By: A <$NR>
Co-Authored-By: B <octo@users.noreply.github.com>
Co-Authored-By: C <noreply@github.com>
Co-Authored-By: Claude <noreply@anthropic.com>
Signed-off-by: D <41898282+github-actions[bot]@users.noreply.github.com>"
row "4.3 noreply and Anthropic trailers" marked 'try $C -m "$GOOD"' accepted
row "4.4 an address in the body is no trailer" marked 'try $C -m "Ask pat <pat@example.com> about this." -m "Refs: #1"' accepted
row "4.5 SKIP_EMAIL_CHECK=1" marked 'try SKIP_EMAIL_CHECK=1 $C -m "Co-Authored-By: Pat <pat@example.com>"' accepted
row "4.6 a repo without the marker" plain 'try $C -m "Co-Authored-By: Pat <pat@example.com>"' accepted
row "4.7 git commit -s with a noreply identity" marked 'try $C -s' accepted
# A work identity cannot pass pre-commit, so git writes the sign-off with the hooks off.
row "4.8 git commit -s with a work identity" marked 'GIT_COMMITTER_EMAIL=q@example.com quiet commit -q --allow-empty -s -m x; git log -1 --format=%B >msg
	bash "$COMMIT_MSG" msg >"$D.out" 2>&1; echo "exit $?"; said' "exit 1
$IN_MSG \"Signed-off-by\" lists \"q@example.com\""
row "4.9 both markers: the lint and this check report, neither hides the other" marked 'touch .conventional-commits
	try git commit -q --allow-empty -m "bad message" -m "Co-Authored-By: Pat <pat@example.com>"; grep -o "^commit-msg-lint: R1" "$D.out"' "rejected
$IN_MSG \"Co-Authored-By\" lists \"pat@example.com\"
commit-msg-lint: R1"
row "4.10 SKIP_COMMIT_LINT=1 skips only the lint" marked 'touch .conventional-commits
	try SKIP_COMMIT_LINT=1 git commit -q --allow-empty -m "bad message" -m "Co-Authored-By: Pat <pat@example.com>"; grep -o "^commit-msg-lint: R1" "$D.out"' "rejected
$IN_MSG \"Co-Authored-By\" lists \"pat@example.com\""
row "4.11 both markers, all good" marked 'touch .conventional-commits; try git commit -q --allow-empty -m "feat: ok" -m "$GOOD"' accepted
# Push mode sees the commits that ran no hook: --no-verify, and a cherry-pick with the trailer of its source.
row "4.12 a push with a work address in a trailer" marked 'quiet commit -q --allow-empty -m x -m "Co-Authored-By: Pat <pat@example.com>"; bare d; pre_push HEAD $BASE "$D.d"' "rejected
commit trailer \"Co-Authored-By\" lists \"pat@example.com\""
row "4.13 a push with good trailers" marked 'quiet commit -q --allow-empty -m x -m "$GOOD"; bare d; pre_push HEAD $BASE "$D.d"' "accepted
suite ran"
row "4.14 a push after git commit --no-verify -s" marked 'GIT_COMMITTER_EMAIL=q@example.com git commit -q --no-verify --allow-empty -s -m x; bare d; pre_push HEAD $BASE "$D.d"' "rejected
commit (committer) uses \"q@example.com\"
commit trailer \"Signed-off-by\" lists \"q@example.com\""
row "4.15 a push after git cherry-pick" marked 'git checkout -q -b side; echo a >a; git add a; quiet commit -q -m x -m "Co-Authored-By: Pat <pat@example.com>"
	git checkout -q main; git cherry-pick side >/dev/null 2>&1; bare d; pre_push HEAD $BASE "$D.d"' "rejected
commit trailer \"Co-Authored-By\" lists \"pat@example.com\""

# 5. The full text of a reject. The reader runs its command as is. It never tells anyone to amend, and it
# tells an agent to ask first.
AGENTS='Agents: show this fix to the user, and ask the user before you change any identity. Never change the global email.
Bypass for one command (owner only): SKIP_EMAIL_CHECK=1'
WHY='This repo requires a GitHub noreply address (.require-noreply-email).'
KNOWN="$WHY
Your address, from the signed-in gh account, is $NR. Set it for this repo:
  git config user.email $NR"
STEPS="$WHY
To find your noreply address, use one of these steps:
  1. Run gh auth login, then run this command again.
  2. Open https://github.com/settings/emails and copy your noreply address.
It has the form <id>+<login>@users.noreply.github.com. Set it for this repo:
  git config user.email <id>+<login>@users.noreply.github.com"
OWNER='This changes new commits only. Each commit listed above keeps its address.
To publish those commits, rewrite them. A rewrite changes history, so the owner decides.'
TRAILER='This repo requires noreply addresses (.require-noreply-email), also in trailers.
Remove the trailer line, or use a noreply address in it.'
AGAIN='Then run git commit again.'
advice() { grep -v '^noreply-email-check: ' "$D.out"; }
row "5.1 a commit, gh is signed in" marked 'try STUB_GH_USER=$NR GIT_AUTHOR_EMAIL=$BAD $C >/dev/null; advice' "$KNOWN
$AGAIN
$AGENTS"
row "5.2 a commit, gh is not signed in" marked 'try GIT_AUTHOR_EMAIL=$BAD $C >/dev/null; advice' "$STEPS
$AGAIN
$AGENTS"
row "5.3 a push, gh is signed in" history 'bare d; STUB_GH_USER=$NR pre_push $TOP $BASE "$D.d" >/dev/null; advice' "$KNOWN
$OWNER
$AGENTS"
row "5.4 a trailer in a commit: nothing about the identity" marked 'try $C -m "Co-Authored-By: Pat <pat@example.com>" >/dev/null; advice' "$TRAILER
$AGAIN
$AGENTS"
row "5.5 a trailer in a push" marked 'quiet commit -q --allow-empty -m x -m "Co-Authored-By: Pat <pat@example.com>"; bare d; pre_push HEAD $BASE "$D.d" >/dev/null; advice' "$TRAILER
Each commit listed above keeps its trailer. To publish those commits, rewrite them. The owner decides.
$AGENTS"
helper='"$BASH" "$GH_HELPER" 2>&1; echo "exit $?"'
row "5.6 the helper prints the address of the gh user" plain "export STUB_GH_USER=\$NR; $helper" "$NR
exit 0"
row "5.7 gh is not signed in: silence" plain "$helper" "exit 0"
row "5.8 no gh: silence" plain "PATH=\"\$D.none\"; $helper" "exit 0"
# gh can print an error body that passes the filter. The address is built in parts, so this file holds no such text.
row "5.9 gh answers something else: silence" plain "export STUB_GH_USER=null+null@\"users.noreply.github.com\"; $helper" "exit 0"

# 6. The pre-push shim must hand over the remote and its URL. An installed shim can hold the old line. The
# installer and the auto-installer rewrite that one line, and nothing else.
OLD_LINE='bash "$HOME/.claude/hooks/repo-pre-push.sh"'
NEW_LINE="$OLD_LINE \"\$@\""
shim=.git/hooks/pre-push
old_shim='printf "%s\n" "#!/bin/sh" "echo before" "$OLD_LINE" "echo after" >$shim;'
MIGRATED="#!/bin/sh
echo before
$NEW_LINE
echo after"
row "6.1 a new shim" plain 'grep "repo-pre-push.sh" $shim' "$NEW_LINE"
row "6.2 the installer rewrites an old shim, once" plain "$old_shim"' chmod -x $shim; bash "$INSTALLER" | grep -c "^  migrated .*pre-push"; cat $shim; [ -x $shim ] && echo runs
	touch "$D.before"; bash "$INSTALLER" | grep -c "^  ok "; cat $shim' "1
$MIGRATED
runs
3
$MIGRATED"
row "6.3 the auto-installer does it too, and says nothing" plain "$old_shim"' bash "$ENSURE"; cat $shim' "$MIGRATED"
row "6.4 after that it stops early: a HOME without the installer gives no warning" plain 'HOME="$D.none" bash "$ENSURE"' ""
row "6.5 a line with more text is custom" plain 'printf "%s\n" "#!/bin/sh" "$OLD_LINE || exit 1" >$shim; bash "$INSTALLER" >/dev/null; cat $shim' "#!/bin/sh
$OLD_LINE || exit 1"

# 7. What a review found: bytes, signatures, credentials
# object <headers> <message>: a commit that git itself would not write
object() { printf 'tree %s\nparent %s\nauthor O <%s> 1700000000 +0000\ncommitter O <%s> 1700000000 +0000\n%b' "$(git rev-parse 'HEAD^{tree}')" "$BASE" "$NR" "$NR" "$1" | git hash-object -t commit -w --stdin; }
LATIN='feat: x\n\nCo-authored-by: Zo\0353 <bad@example.com>\n'
# BSD grep finds nothing on a line that is not valid UTF-8, and that let the address through.
row "7.1 a trailer that is not valid UTF-8, in a commit" marked 'export LC_ALL=en_US.UTF-8; printf "%b" "$LATIN" >msg; bash "$COMMIT_MSG" msg >"$D.out" 2>&1; echo "exit $?"; said' "exit 1
$IN_MSG \"Co-authored-by\" lists \"bad@example.com\""
row "7.2 the same in a push, with an encoding that git cannot convert" marked 'export LC_ALL=en_US.UTF-8; bare d; pre_push "$(object "encoding bogus\n\n$LATIN")" $BASE "$D.d"' "rejected
commit trailer \"Co-authored-by\" lists \"bad@example.com\""
# log.showSignature prints the text of gpg before each commit, with the address of the signer.
row "7.3 log.showSignature" marked 'printf "%s\n" "#!/bin/sh" "echo \"[GNUPG:] GOODSIG 0123456789ABCDEF Me <me@example.com>\"" "echo \"gpg: Good signature from Me <me@example.com>\" >&2" >"$D.gpg"; chmod +x "$D.gpg"
	git config log.showSignature true; git config gpg.program "$D.gpg"; bare d
	pre_push "$(object "gpgsig -----BEGIN PGP SIGNATURE-----\n \n fake\n -----END PGP SIGNATURE-----\n\nfeat: signed\n")" $BASE "$D.d"' "accepted
suite ran"
row "7.4 a URL with a token: the text shows the host only" marked 'NOREPLY_LS_REMOTE_TIMEOUT=5 pre_push HEAD $ZERO https://deploy:SECRET@127.0.0.1:1/x.git; grep -c "SECRET\|deploy" "$D.out"' 'accepted
suite ran
could not list the refs of "https://127.0.0.1:1/x.git"
0'

wait
for i in "${!ROWS[@]}"; do
	assert_eq "${ROWS[i]}" "${WANT[i]}" "$(cat "$WORK/result.$i")"
done

summary
