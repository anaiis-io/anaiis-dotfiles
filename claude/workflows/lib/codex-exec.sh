# shellcheck shell=bash
# The one way that the workflow starts Codex. Sourced by codex-review.sh.
#
# The model and the effort are pinned here on the command line, not in ~/.codex/config.toml, so every run uses the
# same model whatever the user config says. --ignore-user-config keeps user MCP servers and settings out; auth
# still comes from CODEX_HOME. --ignore-rules skips the execpolicy .rules files of the user and of the repo, so no
# allow rule runs a command outside the sandbox. The run is ephemeral (no session files).
# codex starts under env -i with a fixed set of variables, so no token of .envrc or the shell reaches Codex or the
# commands it runs (one token of a secrets manager can read the secrets of many projects).
#
# The permission profile repo-read is read-only, and Seatbelt denies every read outside the repo, the
# platform paths (:minimal), and /opt/homebrew (codex, jq, rg). Inside the repo it denies the local secret files and
# exports/, and each path of CODEX_PRIVATE ("private" in .claude/factory.json): what Codex reads goes to OpenAI.
# --sandbox is not passed: it would switch codex back to the old sandbox settings, which read the whole disk.
# The -c key parser keeps quotes in a dotted key, so the profile is one inline TOML table. git runs with an empty
# global config, because ~/.gitconfig is outside the profile. Login shells are off: they would load the profile
# files of the user. The shell snapshot is off too: codex 0.174 takes it with a login shell outside the profile.
CODEX_MODEL=gpt-6.2-sol
CODEX_EFFORT=high
CODEX_PROFILE='permissions={repo-read={extends=":read-only",filesystem={":root"="deny",":minimal"="read","/opt/homebrew"="read",":tmpdir"="deny",":slash_tmp"="deny",":workspace_roots"={"."="read",".envrc.local"="deny","**/.envrc.local"="deny","**/.dev.vars*"="deny","**/.neon"="deny","**/.mcp.json"="deny","exports"="deny"}}}}'

# codex_run <schema> <out-json> <log>: runs codex on the prompt from stdin. Removes a stale <out-json> first.
codex_run() {
	local root gitdir common profile tail='}}}'
	# Remove the old result and log first, before any refusal: a stale result would pass for this run, a refusal
	# must not point to the log of an earlier run, and the 2> redirect below would follow a symlink at the log path.
	rm -f "$2" "$3" || return 1
	root="$(git rev-parse --show-toplevel)" \
		&& gitdir="$(git rev-parse --path-format=absolute --git-dir)" \
		&& common="$(git rev-parse --path-format=absolute --git-common-dir)" || return 1
	# Codex reads a key with *, ?, [, or ] as a glob. Under such a checkout root it lets a workspace deny glob
	# (**/.dev.vars*) deny the whole root, so the review could not read the repo: stop with the reason.
	case "$root" in
		*[][*?]*)
			echo "codex-exec: the checkout path $root holds a glob character (*, ?, [, ]); Codex cannot read it under the profile" | tee "$3" >&2
			return 1
			;;
	esac
	# A linked worktree keeps its git files outside the checkout, so the profile also reads the git dir of this
	# checkout and the shared git dir; without them git diff fails. They go in as nested-table keys, which codex
	# reads as literal paths, so a bracket in them is fine. A TOML string cannot hold a quote, a backslash, or a
	# control character (a newline, a carriage return) unescaped: refuse those.
	case "$gitdir$common" in
		*\"* | *\\* | *[[:cntrl:]]*)
			echo "codex-exec: the git path $gitdir has a character that the permission profile cannot hold" | tee "$3" >&2
			return 1
			;;
	esac
	# CODEX_PRIVATE: one path per line, checked by loadConfig in run-state.mjs; here only the characters that could end the key.
	local private='' p
	while IFS= read -r p; do
		case "$p" in
			"") continue ;;
			. | .. | */. | */.. | ./* | ../* | */./* | */../* | *[!A-Za-z0-9._/-]*)
				echo "codex-exec: bad private path $p" | tee "$3" >&2
				return 1
				;;
		esac
		# TOML rejects a key twice.
		[[ "$CODEX_PROFILE$private" == *"\"$p\"="* ]] || private="$private,\"$p\"=\"deny\""
	done <<<"${CODEX_PRIVATE:-}"
	profile="${CODEX_PROFILE%"}$tail"}$private},\"$gitdir\"={\".\"=\"read\"}"
	# In the main checkout both are one folder, and TOML rejects a key twice.
	[ "$common" = "$gitdir" ] || profile="$profile,\"$common\"={\".\"=\"read\"}"
	profile="$profile$tail"
	local envs=(PATH="$PATH" HOME="$HOME" TERM="${TERM:-dumb}" LANG="${LANG:-C}" TMPDIR="${TMPDIR:-/tmp}" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1)
	[ -z "${CODEX_HOME:-}" ] || envs+=(CODEX_HOME="$CODEX_HOME")
	# approval_policy never: a headless run rejects every approval request; pinning it states that and drops the warning.
	env -i "${envs[@]}" codex exec -m "$CODEX_MODEL" -c "model_reasoning_effort=\"$CODEX_EFFORT\"" -c 'approval_policy="never"' \
		-c 'default_permissions="repo-read"' -c "$profile" -c allow_login_shell=false -c features.shell_snapshot=false \
		--ephemeral --ignore-user-config --ignore-rules --color never \
		--output-schema "$1" -o "$2" - >/dev/null 2>"$3"
}

# codex_check <exit> <log>: true when the run counts; else prints the reason and fails.
codex_check() {
	local header
	# The run header of codex is the block between the first two "--------" lines. The prompt and the command output
	# follow it in the same log, so only the header counts: a prompt line "model: ..." cannot stand in for it.
	if [ "$1" -ne 0 ]; then
		echo "codex exit $1"
		return 1
	fi
	header="$(awk '/^--------$/ { if (++n == 2) exit; next } n == 1' "$2" 2>/dev/null)"
	# The profile extends :read-only, and codex prints the sandbox of the run; a writable sandbox does not count.
	if ! grep -Fqx "sandbox: read-only" <<<"$header"; then
		echo "codex ran without the read-only sandbox"
		return 1
	fi
	# codex prints the model and the effort that ran; a fallback to another one does not count.
	if ! grep -Fqx "model: $CODEX_MODEL" <<<"$header" || ! grep -Fqx "reasoning effort: $CODEX_EFFORT" <<<"$header"; then
		echo "codex ran another model or effort"
		return 1
	fi
	# codex 0.174 prints "model rerouted: ..." when the server moves a turn to another model. A prompt line with that
	# text fails the run too, which errs on the safe side.
	if grep -q '^model rerouted: ' "$2"; then
		echo "codex rerouted the run to another model"
		return 1
	fi
}
