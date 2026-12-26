# shellcheck shell=bash
# The environment of every script of the workflow that starts Codex, the gate, or the fold. Sourced.
#
# clean_env <script> [args]: runs <script> again under env -i with a fixed set of variables, once. Nothing of .envrc
# or of the caller's shell reaches the script or its children (make, git, git hooks, codex): not
# the token of a secrets manager, not another token, and not BASH_ENV,
# NODE_OPTIONS, a proxy, or an exported shell function. The set is an allow list, so a new secret name needs no
# change here. In the second run CLEAN_ENV_DONE is set (and unset after the check, so children clean their own run); if any variable or function outside the set is still there
# (a caller that set CLEAN_ENV_DONE by hand), the script stops with exit 2.
CLEAN_ENV_KEEP='PATH|HOME|TERM|LANG|TMPDIR|CODEX_HOME|CLEAN_ENV_DONE'

clean_env() {
	local extra keep name
	if [ -z "${CLEAN_ENV_DONE:-}" ]; then
		keep=(CLEAN_ENV_DONE=1 PATH="$PATH" HOME="$HOME" TERM="${TERM:-dumb}" LANG="${LANG:-C}" TMPDIR="${TMPDIR:-/tmp}")
		[ -z "${CODEX_HOME:-}" ] || keep+=(CODEX_HOME="$CODEX_HOME")
		exec /usr/bin/env -i "${keep[@]}" bash "$@"
	fi
	# Read the names from env -0, not compgen -e: bash leaves a name such as a.b or an exported function
	# (BASH_FUNC_f%%) out of compgen but still passes it to children. /usr/bin/env by path: a forged caller can
	# export a function named env. bash sets PWD, OLDPWD, SHLVL, and _ itself.
	extra=
	while IFS= read -r -d '' name; do
		name="${name%%=*}"
		[[ "$name" =~ ^($CLEAN_ENV_KEEP|PWD|OLDPWD|SHLVL|_)$ ]] || extra="$extra $name"
	done < <(/usr/bin/env -0)
	if [ -n "$extra" ]; then
		echo "clean-env: names outside the allow list:$extra" >&2
		exit 2
	fi
	# Children do not inherit the marker: a script that they start cleans its own environment again.
	unset CLEAN_ENV_DONE
}
