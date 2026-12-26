#!/usr/bin/env bash
# tests/test-bootstrap-doctor.sh -- verify claude/scripts/bootstrap-doctor.sh.
#
# Why this matters: on the first fresh machine the install looked fine, but plugins were not
# loaded because of a missing GitHub host key, and nothing said so. The doctor lists each gap with
# the command that fixes it. A doctor that reports ok on a broken machine, or that changes the
# machine it inspects, is worse than none.
#
# Method: a table. Each row builds a healthy throwaway HOME, breaks one thing, and names the lines that
# differ from the output of a healthy machine. A row also fails when the exit code or the summary line
# does not fit the MISSING lines, when the number of lines is not the healthy one and the row does not
# say so, or when the HOME changed. The doctor runs with a PATH that holds only the tools it may use, so
# the real gh and the real Homebrew never answer. The rows run side by side.
#
# Env override, used for the fail-to-fail check:
#   DOCTOR   path of the script under test
#
# Usage: bash tests/test-bootstrap-doctor.sh        (COV=1 adds line coverage on bash 4.1 or later)

# shellcheck disable=SC2016 # the setup of a row is code that runs later, and the fixtures hold a literal $HOME
set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
DOCTOR="${DOCTOR:-$REPO_DIR/claude/scripts/bootstrap-doctor.sh}"

# Check 10 runs `git config --global`. These variables would make git read another file than $HOME/.gitconfig.
unset GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM GIT_CONFIG_COUNT XDG_CONFIG_HOME 2>/dev/null || true

# The approved bash majors are the one line APPROVED_BASH_MAJORS in the doctor. The stub bash prints the
# first one, and the wrong-major rows use one below and one above the list. An approval needs no edit here.
APPROVED="$(sed -n 's/^APPROVED_BASH_MAJORS="\(.*\)"$/\1/p' "$DOCTOR")"
APPROVED="${APPROVED:-5}"
FIRST="${APPROVED%% *}"
HIGH=$((${APPROVED##* } + 1))

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/test-bootstrap-doctor.XXXXXX")"
trap 'rm -rf "$TMPD"' EXIT

if [ -n "${COV:-}" ]; then
	# shellcheck source-path=SCRIPTDIR
	# shellcheck source=lib/cov.sh
	. "$REPO_DIR/tests/lib/cov.sh"
	cov_begin "$TMPD/cov.log"
fi

# ---- Tools on PATH ----------------------------------------------------------
mkdir -p "$TMPD/stub"
cat >"$TMPD/stub/gh" <<'EOF'
#!/bin/sh
# POSIX sh, not env bash: the doctor runs with a PATH that holds no env and no bash.
# Accepts exactly three calls. config get git_protocol --host github.com (the value for github.com) and
# config get git_protocol (the global value): STUB_PROTOCOL is the github.com value, and empty means the
# key is unset; STUB_GLOBAL_PROTOCOL is the global value (default https). api user --jq <the expression of
# gh-noreply-address.sh>: STUB_GH_USER is the address to print, and empty makes the stub fail, like a gh
# that is not signed in.
case "$*" in
	"config get git_protocol --host github.com")
		[ -n "${STUB_PROTOCOL:-}" ] || exit 1
		echo "$STUB_PROTOCOL"
		exit 0
		;;
	"config get git_protocol")
		echo "${STUB_GLOBAL_PROTOCOL:-https}"
		exit 0
		;;
	'api user --jq "\(.id)+\(.login)@users.noreply.github.com"')
		[ -z "${STUB_GH_LOG:-}" ] || echo "$*" >>"$STUB_GH_LOG"
		[ -n "${STUB_GH_USER:-}" ] || exit 4
		echo "$STUB_GH_USER"
		exit 0
		;;
esac
echo "stub gh: unexpected arguments: $*" >&2
exit 64
EOF
chmod +x "$TMPD/stub/gh"
cat >"$TMPD/stub/claude" <<'EOF'
#!/bin/sh
# POSIX sh, for the same reason as the stub gh. Accepts exactly: --version.
# STUB_CLAUDE_VERSION is the whole line to print. It may be empty. The doctor always sets it.
[ "$*" = "--version" ] || {
	echo "stub claude: unexpected arguments: $*" >&2
	exit 64
}
echo "$STUB_CLAUDE_VERSION"
EOF
chmod +x "$TMPD/stub/claude"
cat >"$TMPD/stub/bash" <<'EOF'
#!/bin/sh
# POSIX sh, for the same reason as the stub gh. The pin in the fixture settings.json points here by
# absolute path. Accepts exactly: -c <script>. The doctor asks for the major version of bash.
# STUB_BASH_V is the major to print. It may be empty. The doctor always sets it.
[ "$1" = "-c" ] || {
	echo "stub bash: unexpected arguments: $*" >&2
	exit 64
}
printf '%s' "$STUB_BASH_V"
EOF
chmod +x "$TMPD/stub/bash"
cat >"$TMPD/stub/sqlfmt" <<'EOF'
#!/bin/sh
# POSIX sh, for the same reason as the stub gh. Accepts exactly: --version.
# STUB_SQLFMT_V is the whole line to print. Empty makes it fail, like a broken install.
[ "$*" = "--version" ] || {
	echo "stub sqlfmt: unexpected arguments: $*" >&2
	exit 64
}
[ -n "$STUB_SQLFMT_V" ] || exit 1
echo "$STUB_SQLFMT_V"
EOF
chmod +x "$TMPD/stub/sqlfmt"

# One PATH folder with every tool that the doctor may call, and one more for each tool that a row takes away.
for without in nothing gh jq python3 claude sqlfmt; do
	mkdir -p "$TMPD/bin-$without"
	for tool in dirname basename readlink grep git python3 jq ssh-keygen gh claude sqlfmt; do
		[ "$tool" = "$without" ] && continue
		real="$TMPD/stub/$tool"
		[ -e "$real" ] || real="$(command -v "$tool")"
		ln -s "$real" "$TMPD/bin-$without/$tool"
	done
done

# ---- Fixture HOME -----------------------------------------------------------
ssh-keygen -q -t ed25519 -N '' -C '' -f "$TMPD/hostkey" >/dev/null
KEYTEXT="$(awk '{print $1, $2}' "$TMPD/hostkey.pub")"
STUB_PIN="$TMPD/stub/bash"
NOREPLY="123456+octo@users.noreply.github.com"
PATH_LINE='export PATH="$HOME/anaiis-dotfiles/bin:$PATH"'
SHARED_LINE='source "$HOME/anaiis-dotfiles/bash/shared.bash"'
LOGIN_LINE='[ -f "$HOME/.bashrc" ] && . "$HOME/.bashrc"'

# lines <file> <line>...: write a file of the HOME of the row
lines() {
	local file="$1"
	shift
	printf '%s\n' "$@" >"$H/$file"
}

# The parts without a path of their own are built once. The clone sits outside the HOME, and
# ~/anaiis-dotfiles links to it, as install.sh arranges when the clone is not at the canonical path.
H="$TMPD/template"
mkdir -p "$H/.claude/memory" "$H/.ssh" "$H/.config/anaiis-dotfiles" "$H/.claude/plugins/cache/mk1/alpha" "$H/.claude/plugins/cache/mk2/beta"
mkdir -p "$H.repo/claude/"{rules,commands,skills,agents,hooks,scripts,workflows}
lines .bashrc '# mine' "$PATH_LINE" "$SHARED_LINE"
lines .bash_profile "$LOGIN_LINE"
lines .ssh/known_hosts "github.com $KEYTEXT"
lines .gitconfig '[user]' "email = $NOREPLY"
lines .config/anaiis-dotfiles/employer-terms.txt zz-fixture-term
# Two enabled plugins and one disabled, a pin to the stub bash, and two commands with the pin prefix.
jq -n --arg pin "$STUB_PIN" --arg cmd '${CLAUDE_CODE_SHELL:-bash} $HOME/.claude/hooks/a.sh' '{
	enabledPlugins: {"alpha@mk1": true, "beta@mk2": true, "off@mk3": false},
	env: {CLAUDE_CODE_SHELL: $pin},
	hooks: {Stop: [{hooks: [{type: "command", command: $cmd}]}]},
	statusLine: {type: "command", command: $cmd}}' >"$H.repo/claude/settings.json"
echo '{}' >"$H.repo/claude/keybindings.json"
git init -q "$H.repo"
git -C "$H.repo" remote add origin https://github.com/anaiis-io/anaiis-dotfiles.git
NAMES="settings.json keybindings.json rules commands skills agents hooks scripts workflows"

# build_home <path>: a healthy HOME, with the links that install.sh makes
build_home() {
	cp -R "$TMPD/template" "$1"
	cp -R "$TMPD/template.repo" "$1.repo"
	ln -s "$1.repo" "$1/anaiis-dotfiles"
	ln -s "$1/anaiis-dotfiles/claude/"* "$1/.claude/"
}

# doctor: run the script on the HOME of the row and print the output. The setup of a row sets these:
#   drop         the tool that is not on PATH
#   PROTO        the gh protocol for github.com (default ssh); PROTO_GLOBAL the global one (default https)
#   CLAUDE_V     the line of claude --version;  SQLFMT_V the line of sqlfmt --version (empty: it fails)
#   BASH_V       the major that the pinned bash prints
#   GH_USER      the address of the signed-in gh user (empty: not signed in); GH_LOG a log of these calls
#   TERMS_ENV, TERMS_XDG   EMPLOYER_TERMS_FILE and XDG_CONFIG_HOME
doctor() {
	HOME="$H" PATH="$TMPD/bin-${drop:-nothing}" STUB_PROTOCOL="${PROTO-ssh}" STUB_GLOBAL_PROTOCOL="${PROTO_GLOBAL-https}" \
		EMPLOYER_TERMS_FILE="${TERMS_ENV-}" XDG_CONFIG_HOME="${TERMS_XDG-}" STUB_GH_USER="${GH_USER-}" STUB_GH_LOG="${GH_LOG-}" \
		STUB_CLAUDE_VERSION="${CLAUDE_V-2.1.318 (Claude Code)}" STUB_BASH_V="${BASH_V-$FIRST}" \
		STUB_SQLFMT_V="${SQLFMT_V-sqlfmt, version 0.32.0}" "$BASH" "$DOCTOR" 2>&1
}

echo "--- 0. a healthy HOME"
H="$TMPD/healthy"
build_home "$H"
HEALTHY="$(doctor)"
assert_eq "0.1 exit code 0" 0 "$?"
assert_eq "0.2 every line, and nothing about the disabled plugin" "ok ~/.bashrc PATH line
ok ~/.bashrc shared.bash line
ok ~/.bash_profile mentions ~/.bashrc
$(for name in $NAMES; do echo "ok ~/.claude/$name -> ~/anaiis-dotfiles/claude"; done)
ok ~/.claude/memory (local folder)
ok plugin alpha@mk1
ok plugin beta@mk2
ok github.com host key (gh protocol ssh)
ok claude version 2.1.318
ok harness bash $STUB_PIN (major $FIRST)
ok hook commands start with the pin prefix (2)
ok sqlfmt 0.32.0
ok employer terms file
ok git email $NOREPLY
doctor: 0 missing" "$HEALTHY"
HEALTHY_COUNT="$(grep -c . <<<"$HEALTHY")"

# compare: what the doctor says about this HOME, and what it says about a healthy one, differ in these lines
compare() {
	local out rc missing count
	touch "$H.before"
	out="$(doctor)"
	rc=$?
	grep -vxF -- "$HEALTHY" <<<"$out" | grep -v '^doctor: '
	missing="$(grep -c '^MISSING ' <<<"$out")"
	[ "$(tail -n 1 <<<"$out"), exit $rc" = "doctor: $missing missing, exit $((missing > 0))" ] || echo "summary: $(tail -n 1 <<<"$out"), exit $rc"
	count="$(grep -c . <<<"$out")"
	[ "$count" -eq "$HEALTHY_COUNT" ] || echo "$((count - HEALTHY_COUNT)) lines"
	sort <<<"$out" | uniq -d | sed 's/^/twice: /'
	# -newercm: the change time also moves for a chmod
	[ -z "$(find "$H" "$H.repo" -newercm "$H.before")" ] || echo "the HOME changed"
}

# row <name> <setup> [the lines that differ]
ROWS=()
WANT=()
row() {
	local i=${#ROWS[@]}
	ROWS[i]="$1"
	WANT[i]="${3-}"
	(
		H="$TMPD/home.$i"
		build_home "$H"
		eval "$2"
		compare
	) >"$TMPD/out.$i" 2>&1 &
	[ $((i % 8)) -ne 7 ] || wait # bash 3.2 has no wait -n
}

FIX_BASHRC='bash ~/anaiis-dotfiles/install.sh --bashrc-only'
FIX_LINKS='bash ~/anaiis-dotfiles/install.sh --symlinks-only'
FIX_KEYS='bash ~/anaiis-dotfiles/install.sh --hostkeys-only'
FIX_LOGIN="add this line to it: $LOGIN_LINE"

# 1. ~/.bashrc
row "1.1 no .bashrc" 'rm "$H/.bashrc"' "MISSING ~/.bashrc (absent): $FIX_BASHRC
-1 lines"
row "1.2 no PATH line" 'lines .bashrc "$SHARED_LINE"' "MISSING ~/.bashrc PATH line: $FIX_BASHRC"
row "1.3 no shared.bash line" 'lines .bashrc "$PATH_LINE"' "MISSING ~/.bashrc shared.bash line: $FIX_BASHRC"
row "1.4 the shell never reads a commented-out line" 'lines .bashrc "# $PATH_LINE" "$SHARED_LINE"' "MISSING ~/.bashrc PATH line: $FIX_BASHRC"
row "1.5 also when it is indented" 'lines .bashrc "$PATH_LINE" "  # $SHARED_LINE"' "MISSING ~/.bashrc shared.bash line: $FIX_BASHRC"
row "1.6 a line that ends in a comment counts" 'lines .bashrc "$PATH_LINE # tools" "$SHARED_LINE # prompt"'

# 2. The login shell file. bash reads only the first of the three.
NEVER="MISSING ~/.bash_profile (never mentions ~/.bashrc): $FIX_LOGIN"
row "2.1 no login file" 'rm "$H/.bash_profile"' "MISSING login shell file (no ~/.bash_profile, ~/.bash_login, or ~/.profile): $FIX_BASHRC"
row "2.2 .bash_profile never mentions .bashrc" 'lines .bash_profile "export EDITOR=vi"' "$NEVER"
row "2.3 a good .profile is enough alone" 'rm "$H/.bash_profile"; lines .profile "$LOGIN_LINE"' "ok ~/.profile mentions ~/.bashrc"
row "2.4 bash reads .bash_login before a good .profile" \
	'rm "$H/.bash_profile"; lines .bash_login "export EDITOR=vi"; lines .profile "$LOGIN_LINE"' "MISSING ~/.bash_login (never mentions ~/.bashrc): $FIX_LOGIN"
# A file that sources only ~/.bashrc.local never loads ~/.bashrc, and .bashrc_old is another file.
for line in "# $LOGIN_LINE" 'source "$HOME/.bashrc.local"' '. ~/.bashrc_old' '[ -f ~/.bashrc.bak ] && . ~/.bashrc.bak'; do
	row "2.5 '$line' does not count" 'lines .bash_profile "$line"' "$NEVER"
done
for line in 'source ~/.bashrc' '. ~/.bashrc' '. "${HOME}/.bashrc"' 'if [ -f ~/.bashrc ]; then . ~/.bashrc; fi' '[ -r ~/.bashrc ] && source ~/.bashrc # shell config'; do
	row "2.6 '$line' counts" 'lines .bash_profile "$line"'
done
row "2.7 a .bashrc.local line does not hide a real one" 'lines .bash_profile "source ~/.bashrc.local" ". ~/.bashrc"'

# 3. The links, and the memory folder. A new machine has no memory yet, so its gaps are only a WARN.
link() { rm -r "$H/.claude/$1" && ln -s "$2" "$H/.claude/$1"; }
for name in ${NAMES#settings.json }; do
	row "3.1 $name is absent" 'rm "$H/.claude/$name"' "MISSING ~/.claude/$name (absent): $FIX_LINKS"
done
row "3.2 without settings.json, the plugin list is unreadable too" 'rm "$H/.claude/settings.json"' "MISSING ~/.claude/settings.json (absent): $FIX_LINKS
MISSING plugin list (~/.claude/settings.json absent): $FIX_LINKS
-3 lines"
row "3.3 a real folder instead of a link" 'rm "$H/.claude/rules"; mkdir "$H/.claude/rules"' "MISSING ~/.claude/rules (not a link): $FIX_LINKS"
row "3.4 a dangling link" 'link hooks "$H/none"' "MISSING ~/.claude/hooks (dangling): $FIX_LINKS"
row "3.5 a link out of the repo" 'mkdir "$H/skills"; link skills "$H/skills"' "MISSING ~/.claude/skills (points outside ~/anaiis-dotfiles/claude): $FIX_LINKS"
row "3.6 a relative link into the repo is fine" 'link commands ../anaiis-dotfiles/claude/commands'
row "3.7 a link to another folder of the repo" 'link rules "$H/anaiis-dotfiles/claude/hooks"' \
	"MISSING ~/.claude/rules (points to the wrong place, expected ~/anaiis-dotfiles/claude/rules): $FIX_LINKS"
row "3.8 no memory folder" 'rm -r "$H/.claude/memory"' "WARN ~/.claude/memory (absent): $FIX_LINKS"
row "3.9 a link, as before install.sh converts it" 'mkdir "$H.repo/claude/memory"; link memory "$H.repo/claude/memory"' "WARN ~/.claude/memory (a link, not a local folder): $FIX_LINKS"
row "3.10 a file" 'rm -r "$H/.claude/memory"; lines .claude/memory x' "WARN ~/.claude/memory (not a folder): back it up and remove it, then $FIX_LINKS"

# 4. Plugins, and the tools that read them
settings() { jq "$1" "$TMPD/template.repo/claude/settings.json" >"$H.repo/claude/settings.json"; }
row "4.1 a plugin folder is absent" 'rm -r "$H/.claude/plugins/cache/mk1/alpha"' \
	"MISSING plugin alpha@mk1: start Claude Code once, run /reload-plugins, and read the /plugin Errors tab. A GitHub clone over SSH needs the host key from the github.com check (fix: $FIX_KEYS)."
row "4.2 settings.json is not valid JSON: one gap, and check 7 stays silent" 'lines anaiis-dotfiles/claude/settings.json "{\"enabledPlugins\": {"' \
	"MISSING plugin list (~/.claude/settings.json is not valid JSON): repair the file, then run this script again
-3 lines"
row "4.3 no plugin is enabled" 'settings ".enabledPlugins = {}"' "ok plugins (none enabled)
-1 lines"
row "4.4 no jq" 'drop=jq' "MISSING jq (needed to read the plugin list): brew install jq
-3 lines"
row "4.5 no python3" 'drop=python3' "MISSING python3 3.9 or later (the guard hooks need it): xcode-select --install
1 lines"
row "4.6 an old python3" 'cp -R "$TMPD/bin-python3" "$TMPD/bin-old"; printf "#!/bin/sh\nexit 1\n" >"$TMPD/bin-old/python3"; chmod +x "$TMPD/bin-old/python3"; drop=old' \
	"MISSING python3 3.9 or later (the first one on PATH is older or does not start): put a newer python3 first on PATH, or run xcode-select --install
1 lines"

# 5. The GitHub host key. An SSH origin needs it too, whatever gh says (issue 16).
KEY="MISSING github.com host key (~/.ssh/known_hosts;"
NO_KEY="ok github.com host key (not needed:"
nokey='rm "$H/.ssh/known_hosts";'
origin() { git -C "$H.repo" remote set-url origin "$1"; }
ssh='origin git@github.com:anaiis-io/anaiis-dotfiles.git;'
row "5.1 ssh protocol, no known_hosts" "$nokey" "$KEY gh protocol ssh): $FIX_KEYS"
row "5.2 ssh protocol, only another host" 'lines .ssh/known_hosts "example.org $KEYTEXT"' "$KEY gh protocol ssh): $FIX_KEYS"
row "5.3 https everywhere" "$nokey PROTO=https" "$NO_KEY gh protocol https, origin https)"
row "5.4 no protocol" "$nokey PROTO=" "$NO_KEY gh protocol unset, origin https)"
row "5.5 no gh" "$nokey drop=gh" "$NO_KEY gh not found)"
row "5.6 https protocol, ssh origin" "$nokey $ssh PROTO=https" "$KEY origin remote ssh): $FIX_KEYS"
row "5.7 no protocol, ssh origin" "$nokey $ssh PROTO=" "$KEY origin remote ssh): $FIX_KEYS"
row "5.8 both ssh" "$nokey $ssh" "$KEY gh protocol ssh, origin remote ssh): $FIX_KEYS"
row "5.9 ssh origin with a key" "$ssh PROTO=https" "ok github.com host key (origin remote ssh)"
row "5.10 an ssh:// origin" "$nokey PROTO=https; origin ssh://git@github.com/anaiis-io/anaiis-dotfiles.git" "$KEY origin remote ssh): $FIX_KEYS"
row "5.11 no origin" "$nokey PROTO=https; git -C \"\$H.repo\" remote remove origin" "$NO_KEY gh protocol https, origin none)"
row "5.12 an origin that is not GitHub" "$nokey PROTO=https; origin /srv/git/anaiis-dotfiles.git" "$NO_KEY gh protocol https, origin other)"
row "5.13 the value for github.com wins over the global one, as in gh" "$nokey PROTO=https; PROTO_GLOBAL=ssh" "$NO_KEY gh protocol https, origin https)"

# 6. The Claude Code version. 2.1.295 is the first with onFailure. Text order puts 1000 before 295.
for v in 2.1.294 2.0.999 1.9.9999 "" "not a version" 2.1 2.1.295.1; do
	row "6.1 version '$v' is too old or no version" 'CLAUDE_V="$v${v:+ (Claude Code)}"' "MISSING claude version: update Claude Code"
done
for v in 2.1.295 2.1.1000 2.2.0 3.0.0; do
	row "6.2 version $v is fine" 'CLAUDE_V="$v (Claude Code)"' "ok claude version $v"
done
row "6.3 no claude" 'drop=claude' "ok claude version (not needed: claude not found)"

# 7. The harness bash: a lost pin, or a major that nobody approved, is a gap.
FIX_PIN='set env.CLAUDE_CODE_SHELL in ~/anaiis-dotfiles/claude/settings.json to the Homebrew bash path, for example /opt/homebrew/bin/bash'
FIX_MAJOR="approved: $APPROVED): install an approved bash (brew install bash), or approve this major by editing APPROVED_BASH_MAJORS in ~/anaiis-dotfiles/claude/scripts/bootstrap-doctor.sh"
row "7.1 no pin" 'settings "del(.env)"' "MISSING harness bash pin (env.CLAUDE_CODE_SHELL absent in ~/.claude/settings.json): $FIX_PIN"
row "7.2 the pin is no file" 'settings ".env.CLAUDE_CODE_SHELL = \"/none/bash\""' "MISSING harness bash pin (/none/bash is not an executable file): $FIX_PIN"
row "7.2b the pin is a file that nobody can run" 'settings ".env.CLAUDE_CODE_SHELL = \"$TMPD/hostkey\""' "MISSING harness bash pin ($TMPD/hostkey is not an executable file): $FIX_PIN"
row "7.3 a major below the list" 'BASH_V=$((FIRST - 1))' "MISSING harness bash $STUB_PIN (major $((FIRST - 1)), $FIX_MAJOR"
row "7.4 a major above the list" 'BASH_V=$HIGH' "MISSING harness bash $STUB_PIN (major $HIGH, $FIX_MAJOR"
row "7.5 the pin prints nothing" 'BASH_V=' "MISSING harness bash $STUB_PIN (major unknown, $FIX_MAJOR"
row "7.6 one of three commands starts with a bare bash" 'settings ".hooks.Stop[0].hooks += [{command: \"bash b.sh\"}]"' \
	'MISSING hook commands without the pin prefix (1 of 3): start each command in ~/anaiis-dotfiles/claude/settings.json with ${CLAUDE_CODE_SHELL:-bash} (a bare bash follows PATH)'

# 8. sqlfmt. The hooks skip SQL without it, so its gaps are only a WARN.
FIX_SQLFMT='uv tool install shandy-sqlfmt'
row "8.1 no sqlfmt" 'drop=sqlfmt' "WARN sqlfmt (absent: the hooks skip SQL formatting): $FIX_SQLFMT"
row "8.2 only in ~/.local/bin, where uv puts it" 'drop=sqlfmt; mkdir -p "$H/.local/bin"; ln -s "$TMPD/stub/sqlfmt" "$H/.local/bin/"'
row "8.3 it does not run" 'SQLFMT_V=' "WARN sqlfmt ($TMPD/bin-nothing/sqlfmt does not run): $FIX_SQLFMT"
row "8.4 it prints other text" 'SQLFMT_V="usage: sqlfmt"' "WARN sqlfmt ($TMPD/bin-nothing/sqlfmt does not run): $FIX_SQLFMT"

# 9. The employer terms file. Without it, tests/test-public-tree.sh skips a check and looks green (issue 15).
FIX_TERMS='list one employer term per line in ~/.config/anaiis-dotfiles/employer-terms.txt, or set EMPLOYER_TERMS_FILE. Without terms, tests/test-public-tree.sh skips its employer check.'
row "9.1 no file" 'rm "$H/.config/anaiis-dotfiles/employer-terms.txt"' "WARN employer terms file (absent): $FIX_TERMS"
row "9.2 only blank lines" 'lines .config/anaiis-dotfiles/employer-terms.txt "" "  "' "WARN employer terms file (empty): $FIX_TERMS"
row "9.3 EMPLOYER_TERMS_FILE names the file" 'mv "$H/.config/anaiis-dotfiles/employer-terms.txt" "$H/own.txt"; TERMS_ENV="$H/own.txt"'
row "9.4 XDG_CONFIG_HOME moves the folder" 'mv "$H/.config" "$H/xdg"; TERMS_XDG="$H/xdg"'
row "9.5 EMPLOYER_TERMS_FILE names no file" 'TERMS_ENV="$H/none"' "WARN employer terms file (absent): $FIX_TERMS"

# 10. The global git email. A work machine may keep a work address, so the gaps are only a WARN.
UNSET="WARN git email (global user.email is unset): git config --global user.email"
OTHER="WARN git email (pat@example.com is not a GitHub noreply address): git config --global user.email"
UNKNOWN='<id>+<login>@users.noreply.github.com'
email() { lines .gitconfig '[user]' "email = $1"; }
row "10.1 the short noreply form" 'email octo@users.noreply.github.com' "ok git email octo@users.noreply.github.com"
row "10.2 no email" 'rm "$H/.gitconfig"' "$UNSET $UNKNOWN"
row "10.3 an empty email" 'email ""' "$UNSET $UNKNOWN"
row "10.4 no email, gh is signed in: the fix holds the address" 'rm "$H/.gitconfig"; GH_USER=$NOREPLY' "$UNSET $NOREPLY"
row "10.5 no email, no gh" 'rm "$H/.gitconfig"; GH_USER=$NOREPLY; drop=gh' "$NO_KEY gh not found)
$UNSET $UNKNOWN"
row "10.6 a work address" 'email pat@example.com' "$OTHER $UNKNOWN"
row "10.7 a work address, gh is signed in" 'email pat@example.com; GH_USER=$NOREPLY' "$OTHER $NOREPLY"
row "10.8 a look-alike domain" 'email octo@users.noreply.github.com.evil.io' \
	"WARN git email (octo@users.noreply.github.com.evil.io is not a GitHub noreply address): git config --global user.email $UNKNOWN"
# The helper asks gh over the network, so only a WARN may call it.
row "10.9 a good email: gh is not asked" 'GH_LOG="$TMPD/gh.good"'
row "10.10 an empty email: gh is asked" 'email ""; GH_LOG="$TMPD/gh.empty"' "$UNSET $UNKNOWN"

row "11. a fresh HOME reports every gap" 'rm -r "$H"; mkdir -p "$H/.claude"' "MISSING ~/.bashrc (absent): $FIX_BASHRC
MISSING login shell file (no ~/.bash_profile, ~/.bash_login, or ~/.profile): $FIX_BASHRC
$(for name in $NAMES; do echo "MISSING ~/.claude/$name (absent): $FIX_LINKS"; done)
WARN ~/.claude/memory (absent): $FIX_LINKS
MISSING plugin list (~/.claude/settings.json absent): $FIX_LINKS
$KEY gh protocol ssh): $FIX_KEYS
WARN employer terms file (absent): $FIX_TERMS
$UNSET $UNKNOWN
-4 lines"

wait
for i in "${!ROWS[@]}"; do
	assert_eq "${ROWS[i]}" "${WANT[i]}" "$(cat "$TMPD/out.$i")"
done
assert_eq "10.11 the calls of gh in 10.9 and 10.10" "0 1" "$(cat "$TMPD/gh.good" 2>/dev/null | grep -c .) $(grep -c . "$TMPD/gh.empty")"

if [ -n "${COV:-}" ]; then
	cov_end
	cov_report "$DOCTOR"
fi

summary
