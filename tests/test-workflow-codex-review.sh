#!/usr/bin/env bash
# shellcheck disable=SC2329,SC1091 # has_arg, flag_is, and mode_case are called through assert or by name
# Offline test for claude/workflows/lib/codex-review.sh. A fake codex records its arguments, its prompt (stdin), and the names of
# variables that must not reach it, then writes the -o file as the mode file says: valid (default), empty, invalid
# (not JSON), badseverity, fraction, extrakey, extratop, twodocs, missing (no file), fail (exit 3), othermodel, loweffort, spoofed (another run header), rerouted, or writable. codex runs under env -i, so the fake finds its record
# folder and the mode file next to itself, not in a variable.
set -u
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
# shellcheck source=tests/lib/workflow.sh
. "$REPO_DIR/tests/lib/workflow.sh"

mkdir -p "$tmp/bin" "$tmp/rec"
cat >"$tmp/bin/codex" <<'FAKE'
#!/usr/bin/env bash
rec="$(dirname "$0")/../rec"
out=
prev=
for a in "$@"; do
	[ "$prev" = -o ] && out="$a"
	prev="$a"
done
lens="$(basename "$out" .json)"
printf '%s\n' "$@" >"$rec/$lens.args"
cat >"$rec/$lens.prompt"
leaks=
for v in SECRET_STORE_TOKEN CLOUDFLARE_API_TOKEN NEON_API_KEY OPENAI_API_KEY BASH_ENV NODE_OPTIONS HTTPS_PROXY; do
	[ -z "${!v:-}" ] || leaks="$leaks $v"
done
printf '%s\n' "$leaks" >"$rec/$lens.leaks"
printf 'GIT_CONFIG_GLOBAL=%s\n' "${GIT_CONFIG_GLOBAL:-}" >"$rec/$lens.git"
mode="$(cat "$rec/../mode" 2>/dev/null || echo valid)"
# codex exec prints its run header between two "--------" lines to stderr, then echoes the prompt; othermodel and
# loweffort stand for a silent fallback; spoofed has another model in the header and the pinned lines in the prompt.
m=gpt-6.2-sol
e=high
[ "$mode" = spoofed ] && m=gpt-5.5
# othermodel is the previous pin: a fallback to it must fail.
[ "$mode" = othermodel ] && m=gpt-6.3-astra
[ "$mode" = loweffort ] && e=medium
sb=read-only
[ "$mode" = writable ] && sb=workspace-write
printf 'OpenAI Codex\n--------\nmodel: %s\nprovider: openai\nsandbox: %s\nreasoning effort: %s\n--------\nuser\n' "$m" "$sb" "$e" >&2
[ "$mode" = spoofed ] && printf 'model: gpt-6.2-sol\nreasoning effort: high\n' >&2
[ "$mode" = rerouted ] && printf 'model rerouted: gpt-6.2-sol -> gpt-5.5\n' >&2
case "$mode" in
	valid | othermodel | loweffort | spoofed | rerouted | writable) printf '{"findings":[{"id":"CR-1","severity":"low","file":"a.sh","line":1,"scenario":"s","suggested_fix":"f"}]}' >"$out" ;;
	empty) printf '{"findings":[]}' >"$out" ;;
	invalid) printf 'not json' >"$out" ;;
	badseverity) printf '{"findings":[{"id":"CR-1","severity":"urgent","file":"a.sh","line":1,"scenario":"s","suggested_fix":"f"}]}' >"$out" ;;
	fraction) printf '{"findings":[{"id":"CR-1","severity":"low","file":"a.sh","line":1.5,"scenario":"s","suggested_fix":"f"}]}' >"$out" ;;
	extrakey) printf '{"findings":[{"id":"CR-1","severity":"low","file":"a.sh","line":1,"scenario":"s","suggested_fix":"f","note":"x"}]}' >"$out" ;;
	extratop) printf '{"findings":[],"note":"x"}' >"$out" ;;
	twodocs) printf '{"findings":[]}{"findings":[]}' >"$out" ;;
	missing) ;;
	fail) exit 3 ;;
esac
FAKE
chmod +x "$tmp/bin/codex"
export PATH="$tmp/bin:$PATH"
# A fixture repo with a known diff: the script runs git there, so each prompt can be compared with the patch. Its
# git config sets an external diff and a textconv driver, which the script must not use.
fx="$tmp/fx"
git init -q -b main "$fx"
mkdir -p "$fx/.claude" "$fx/notes"
echo '{"test": "true", "private": ["notes", "old.d/raw", "notes", ".envrc.local", "exports"]}' >"$fx/.claude/factory.json"
printf 'one\n' >"$fx/a.txt"
printf 'secret\n' >"$fx/.mcp.json"
git -C "$fx" add .
git -C "$fx" -c user.name=t -c user.email=t@example.com commit -q -m base
fx_base="$(git -C "$fx" rev-parse HEAD)"
printf 'two\n' >"$fx/a.txt"
git -C "$fx" add a.txt
git -C "$fx" -c user.name=t -c user.email=t@example.com commit -q -m change
want="$(git -C "$fx" diff --no-ext-diff --no-textconv --no-color --patch "$fx_base...HEAD")"
git -C "$fx" config diff.external /bin/echo
printf 'a.txt diff=upper\n' >"$fx/.git/info/attributes"
git -C "$fx" config diff.upper.textconv 'tr a-z A-Z <'
cd "$fx" || exit 1
printf 'Goal: test brief.\nBase: %s\nFiles: a.txt\n' "$fx_base" >"$tmp/brief.md"

# $1 lens, $2 the arg to find. True when the recorded arguments hold that exact line.
has_arg() { grep -qxF -- "$2" "$tmp/rec/$1.args"; }
# $1 lens, $2 flag, $3 value. True when the value follows one occurrence of the flag (-c comes more than once).
flag_is() { grep -A1 -xF -- "$2" "$tmp/rec/$1.args" | grep -vxF -- "$2" | grep -qxF -- "$3"; }

out="$(env SECRET_STORE_TOKEN=x CLOUDFLARE_API_TOKEN=x NEON_API_KEY=x OPENAI_API_KEY=x BASH_ENV=x NODE_OPTIONS=x HTTPS_PROXY=x \
	bash "$LIB/codex-review.sh" "$tmp/r" "$tmp/brief.md" code security 2>&1)"
rc=$?
assert "two valid lenses exit 0" test "$rc" -eq 0
assert "each lens prints its finding count" grep -qx "code: 1 findings ($tmp/r/code.json)" <<<"$out"
assert "the second lens runs too" grep -qx "security: 1 findings ($tmp/r/security.json)" <<<"$out"
assert "the model is pinned to gpt-6.2-sol" flag_is code -m gpt-6.2-sol
assert "the effort is pinned to high" flag_is code -c 'model_reasoning_effort="high"'
assert "the repo-read permission profile is selected" flag_is code -c 'default_permissions="repo-read"'
assert "the profile denies reads outside the repo" grep -qF 'repo-read={extends=":read-only",filesystem={":root"="deny"' "$tmp/rec/code.args"
for rule in '".envrc.local"="deny"' '"**/.envrc.local"="deny"' '"**/.dev.vars*"="deny"' '"**/.neon"="deny"' '"**/.mcp.json"="deny"' '"exports"="deny"'; do
	assert "the profile denies $rule" grep -qF "$rule" "$tmp/rec/code.args"
done
assert "the private paths of the settings file are denied, inside the rules of the repo" grep -qF '"exports"="deny","notes"="deny","old.d/raw"="deny"},"' "$tmp/rec/code.args"
assert "login shells are off" flag_is code -c allow_login_shell=false
assert "the shell snapshot, which runs a login shell outside the profile, is off" flag_is code -c features.shell_snapshot=false
assert "the profile keeps the repo readable" grep -qF '":workspace_roots"={"."="read"' "$tmp/rec/code.args"
assert "the main checkout grants its git dir once" test "$(grep -oF "\"$(git rev-parse --path-format=absolute --git-dir)\"={\".\"=\"read\"}" "$tmp/rec/code.args" | wc -l | tr -d ' ')" = 1
assert "no --sandbox or -s flag switches back to the old full-disk read" bash -c '! grep -qE -- "^(--sandbox|-s)(=|$)" "$0"' "$tmp/rec/code.args"
assert "git gets an empty global config" grep -qx 'GIT_CONFIG_GLOBAL=/dev/null' "$tmp/rec/code.git"
assert "the run is ephemeral" has_arg code --ephemeral
assert "approval prompts are off" flag_is code -c 'approval_policy="never"'
assert "the codex run header is kept in the lens log" grep -qx 'model: gpt-6.2-sol' "$tmp/r/code.log"
assert "the user config is ignored" has_arg code --ignore-user-config
assert "no execpolicy rules file is loaded" has_arg code --ignore-rules
assert "the output schema is given" flag_is code --output-schema "$LIB/codex-review.schema.json"
assert "the output goes to <out-dir>/<lens>.json" flag_is security -o "$tmp/r/security.json"
assert "the prompt comes from stdin" test "$(tail -1 "$tmp/rec/code.args")" = -
assert "no write sandbox or bypass flag" bash -c '! grep -qE "workspace-write|danger|bypass" "$0"' "$tmp/rec/code.args"
assert "the leak record exists, so the next check reads a real record" test -e "$tmp/rec/code.leaks"
assert "no token, Node, or proxy variable reaches codex (got:$(cat "$tmp/rec/code.leaks"))" test -z "$(tr -d ' \n' <"$tmp/rec/code.leaks")"
assert "the prompt holds the brief" grep -qxF 'Goal: test brief.' "$tmp/rec/code.prompt"
# The diff part of each prompt is the built-in patch of the base, exactly: no external diff, no textconv output.
for l in code security; do
	assert "the $l prompt holds the exact patch of the base" test "$(sed -n '/^Diff:$/,$p' "$tmp/rec/$l.prompt" | tail -n +2)" = "$want"
done
assert "the code lens prompt names its lens and id prefix" grep -q 'CR-1, CR-2' "$tmp/rec/code.prompt"
assert "the security lens prompt names its lens and id prefix" grep -q 'SA-1, SA-2' "$tmp/rec/security.prompt"
assert "the prompt forbids edits" grep -q 'Do not edit' "$tmp/rec/code.prompt"

# $1 label, $2 the fake mode, $3 expected exit code, $4 a fixed string the output must hold.
mode_case() {
	printf '%s' "$2" >"$tmp/mode"
	expect_run "$1" "$3" "$4" bash "$LIB/codex-review.sh" "$tmp/m" "$tmp/brief.md" code
}
mode_case "an empty findings list is valid" empty 0 "code: 0 findings"
mode_case "output that is not JSON fails" invalid 1 "code: FAIL no valid findings JSON"
mode_case "a severity outside the enum fails" badseverity 1 "code: FAIL no valid findings JSON"
mode_case "a fractional line fails" fraction 1 "code: FAIL no valid findings JSON"
mode_case "an extra key in a finding fails" extrakey 1 "code: FAIL no valid findings JSON"
mode_case "an extra top-level key fails" extratop 1 "code: FAIL no valid findings JSON"
mode_case "two JSON documents fail" twodocs 1 "code: FAIL no valid findings JSON"
mode_case "a missing output file fails" missing 1 "code: FAIL no valid findings JSON"
mode_case "a codex error fails" fail 1 "code: FAIL codex exit 3"
mode_case "a run on another model fails" othermodel 1 "code: FAIL codex ran another model or effort"
mode_case "a run at another effort fails" loweffort 1 "code: FAIL codex ran another model or effort"
mode_case "the pinned lines after the run header do not count" spoofed 1 "code: FAIL codex ran another model or effort"
mode_case "a turn that codex rerouted to another model fails" rerouted 1 "code: FAIL codex rerouted the run"
mode_case "a run without the read-only sandbox fails" writable 1 "code: FAIL codex ran without the read-only sandbox"
# A stale result from an earlier run must not pass for a lens whose codex wrote nothing.
printf '{"findings":[]}' >"$tmp/m/code.json"
mode_case "a stale result of an earlier run does not count" missing 1 "code: FAIL"
# A stale result that cannot be removed (a locked file in a writable folder) must not pass, and codex must not start.
mkdir -p "$tmp/lk"
printf '{"findings":[]}' >"$tmp/lk/code.json"
chflags uchg "$tmp/lk/code.json"
rm -f "$tmp/rec/code.args"
printf valid >"$tmp/mode"
expect_run "a stale result that cannot be removed fails the lens" 1 "code: FAIL" bash "$LIB/codex-review.sh" "$tmp/lk" "$tmp/brief.md" code
assert "codex does not start when the stale result stays" test ! -e "$tmp/rec/code.args"
chflags nouchg "$tmp/lk/code.json"

# The earlier cases left records; a usage error must start no codex, so no new record may appear.
# A symlink at a lens log path must not lead the 2> redirect of codex_run to write through it.
mkdir -p "$tmp/sl"
echo victim >"$tmp/victim"
ln -s "$tmp/victim" "$tmp/sl/code.log"
printf valid >"$tmp/mode"
bash "$LIB/codex-review.sh" "$tmp/sl" "$tmp/brief.md" code >/dev/null 2>&1
assert "the lens log replaces a symlink instead of writing through it" test "$(cat "$tmp/victim")" = victim

rm -f "$tmp"/rec/*.args
expect_run "an unknown lens is a usage error" 2 "unknown lens 'style'" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/brief.md" code style
expect_run "a missing brief file is a usage error" 2 "usage:" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/nope.md" code
printf 'x\n' >"$tmp/locked.md"
chmod 000 "$tmp/locked.md"
expect_run "an unreadable brief is a usage error" 2 "cannot read the brief" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/locked.md" code
expect_run "no lens is a usage error" 2 "usage:" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/brief.md"
expect_run "a lens given twice is a usage error" 2 "given twice" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/brief.md" code code
printf 'Goal: no base.\n' >"$tmp/nobase.md"
expect_run "a brief without a Base line is refused" 2 "no line" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/nobase.md" code
printf 'Base: nope\n' >"$tmp/badbase.md"
expect_run "a base that is not a commit is refused" 2 "not a commit" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/badbase.md" code
printf 'Base: --output=%s/written\n' "$tmp" >"$tmp/optbase.md"
expect_run "a base that looks like an option is refused" 2 "not a commit" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/optbase.md" code
assert "a base that looks like an option writes no file" test ! -e "$tmp/written"
printf 'Base: HEAD\n' >"$tmp/emptybase.md"
expect_run "an empty diff is refused" 2 "nothing to review" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/emptybase.md" code
printf 'Base: %s extra\n' "$fx_base" >"$tmp/trail.md"
expect_run "a Base line with extra text is refused, not cut" 2 "not a commit" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/trail.md" code
# A deleted .mcp.json would reach Codex as removed lines, though the profile denies the file.
git -C "$fx" rm -q .mcp.json
git -C "$fx" -c user.name=t -c user.email=t@example.com commit -q -m drop
expect_run "a diff that touches a protected file is refused" 2 "protected file" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/brief.md" code
git -C "$fx" reset -q --hard HEAD~1
echo x >"$fx/notes/x.txt"
git -C "$fx" add notes
git -C "$fx" -c user.name=t -c user.email=t@example.com commit -q -m notes
expect_run "a diff that touches a private path is refused" 2 "touches the private path notes" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/brief.md" code
git -C "$fx" reset -q --hard HEAD~1
mkdir -p "$fx/exports"
echo x >"$fx/exports/x.csv"
git -C "$fx" add -f exports
git -C "$fx" -c user.name=t -c user.email=t@example.com commit -q -m exports
expect_run "a diff that touches exports is refused in every repo" 2 "protected file" bash "$LIB/codex-review.sh" "$tmp/u" "$tmp/brief.md" code
assert "a usage error runs no codex, not even for a valid lens before it" test -z "$(find "$tmp/rec" -name "*.args")"

# The profile reads the git dir: once in the main checkout (TOML rejects a key twice), and in a linked worktree
# both its own git dir and the shared one, which live outside the checkout.
# HEAD can move while the script runs. A fake tr (the name check pipes through tr) reads all of its input, then
# commits a .mcp.json once: the name check has seen the older HEAD, and the patch must come from that same commit.
rb="$(git -C "$fx" rev-parse HEAD)"
printf 'three\n' >"$fx/a.txt"
git -C "$fx" add a.txt
git -C "$fx" -c user.name=t -c user.email=t@example.com commit -q -m three
cat >"$tmp/bin/tr" <<'FAKE'
#!/usr/bin/env bash
out="$(/usr/bin/tr "$@"; printf x)"
m="$(dirname "$0")/../race"
if [ -e "$m" ]; then
	rm -f "$m"
	printf 'secret2\n' >.mcp.json
	git add .mcp.json
	git -c user.name=t -c user.email=t@example.com commit -q -m race
fi
printf '%s' "${out%x}"
FAKE
chmod +x "$tmp/bin/tr"
touch "$tmp/race"
printf 'Goal: race.\nBase: %s\n' "$rb" >"$tmp/race.md"
printf valid >"$tmp/mode"
rm -f "$tmp/rec/code.prompt"
bash "$LIB/codex-review.sh" "$tmp/rc" "$tmp/race.md" code >/dev/null 2>&1
rc=$?
rm -f "$tmp/bin/tr"
assert "the race review completes (exit $rc)" test "$rc" -eq 0
assert "the race run writes a fresh prompt" test -f "$tmp/rec/code.prompt"
assert "the race commit happened during the run" test ! -e "$tmp/race"
assert "the patch comes from the commit that the name check saw" bash -c '! grep -q secret2 "$0"' "$tmp/rec/code.prompt"

# The name check pipes git diff into tr. A fake git fails only the name listing: the review must stop, though the
# patch (another git diff) would work and would hold the .mcp.json of the race commit.
real_git="$(command -v git)"
# shellcheck disable=SC2016 # the $@ and $a belong to the fake git, not to this test
printf '#!/usr/bin/env bash\nfor a in "$@"; do [ "$a" = --name-only ] && exit 1; done\nexec %s "$@"\n' "$real_git" >"$tmp/bin/git"
chmod +x "$tmp/bin/git"
rm -f "$tmp/rec/code.prompt"
expect_run "a failed name listing stops the review" 2 "failed" bash "$LIB/codex-review.sh" "$tmp/pf" "$tmp/race.md" code
rm -f "$tmp/bin/git"
assert "a failed name listing sends no prompt" test ! -e "$tmp/rec/code.prompt"

git init -q -b main "$tmp/wtmain"
git -C "$tmp/wtmain" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base
git -C "$tmp/wtmain" worktree add -q "$tmp/wt" -b wt
mkdir -p "$tmp/wo"
(cd "$tmp/wt" && . "$LIB/codex-exec.sh" && codex_run "$LIB/codex-review.schema.json" "$tmp/wo/wt.json" "$tmp/wo/wt.log" </dev/null)
wt_git="$(git -C "$tmp/wt" rev-parse --path-format=absolute --git-dir)"
wt_common="$(git -C "$tmp/wt" rev-parse --path-format=absolute --git-common-dir)"
assert "a linked worktree grants its own git dir" grep -qF "\"$wt_git\"={\".\"=\"read\"}" "$tmp/rec/wt.args"
assert "a linked worktree grants the shared git dir" grep -qF "\"$wt_common\"={\".\"=\"read\"}" "$tmp/rec/wt.args"
# A git path with a quote would break the TOML of the profile: codex must not start.
mkdir -p "$tmp/q\"r"
git init -q "$tmp/q\"r"
(cd "$tmp/q\"r" && . "$LIB/codex-exec.sh" && codex_run "$LIB/codex-review.schema.json" "$tmp/wo/q.json" "$tmp/wo/q.log" </dev/null 2>/dev/null)
rc=$?
assert "a git path with a quote stops the run (exit $rc)" test "$rc" -ne 0
(cd "$tmp/wt" && . "$LIB/codex-exec.sh" && CODEX_PRIVATE=. codex_run "$LIB/codex-review.schema.json" "$tmp/wo/dot.json" "$tmp/wo/dot.log" </dev/null 2>/dev/null)
assert "a private path of . stops the run, with the reason" bash -c 'grep -q "bad private path" "$0" && test ! -e "$1"' "$tmp/wo/dot.log" "$tmp/rec/dot.args"
assert "a git path with a quote starts no codex" test ! -e "$tmp/rec/q.args"
# A carriage return in a git path would break the TOML key just as a quote would.
crdir="$tmp/c"$'\r'"r"
git init -q "$crdir"
(cd "$crdir" && . "$LIB/codex-exec.sh" && codex_run "$LIB/codex-review.schema.json" "$tmp/wo/cr.json" "$tmp/wo/cr.log" </dev/null 2>/dev/null)
rc=$?
assert "a git path with a carriage return stops the run (exit $rc)" test "$rc" -ne 0
assert "a git path with a carriage return starts no codex" test ! -e "$tmp/rec/cr.args"
# Codex reads a key with a glob character as a glob, and a checkout root with one would deny itself: stop first.
mkdir -p "$tmp/b[1]"
git init -q "$tmp/b[1]"
echo stale >"$tmp/wo/b.log"
out="$(cd "$tmp/b[1]" && . "$LIB/codex-exec.sh" && codex_run "$LIB/codex-review.schema.json" "$tmp/wo/b.json" "$tmp/wo/b.log" </dev/null 2>&1)"
rc=$?
assert "a checkout path with a bracket stops the run (exit $rc)" test "$rc" -ne 0
assert "a checkout path with a bracket names the reason" grep -q "glob character" <<<"$out"
assert "a checkout path with a bracket starts no codex" test ! -e "$tmp/rec/b.args"
assert "a refusal replaces the log of an earlier run" bash -c 'grep -q "glob character" "$0" && ! grep -q stale "$0"' "$tmp/wo/b.log"
# A linked worktree of a main checkout whose path holds a bracket: the git dirs go in as literal nested keys.
git init -q -b main "$tmp/m[2]"
git -C "$tmp/m[2]" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base
git -C "$tmp/m[2]" worktree add -q "$tmp/wt2" -b wt2
(cd "$tmp/wt2" && . "$LIB/codex-exec.sh" && codex_run "$LIB/codex-review.schema.json" "$tmp/wo/wt2.json" "$tmp/wo/wt2.log" </dev/null)
rc=$?
assert "a worktree of a bracketed main checkout runs (exit $rc)" test "$rc" -eq 0
assert "the bracketed shared git dir is a literal nested key" grep -qF "\"$(git -C "$tmp/wt2" rev-parse --path-format=absolute --git-common-dir)\"={\".\"=\"read\"}" "$tmp/rec/wt2.args"

summary
