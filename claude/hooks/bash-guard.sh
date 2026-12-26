#!/usr/bin/env bash
# bash-guard.sh: PreToolUse hook for Bash. The rules are in guard.py; this file only starts it.
# A missing python3 ends with 127, and onFailure "block" in settings.json then stops the call.
# -I: no module from the working folder can take the place of a standard one.
exec python3 -I -S "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/guard.py"
