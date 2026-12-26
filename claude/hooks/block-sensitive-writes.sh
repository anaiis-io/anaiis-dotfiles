#!/usr/bin/env bash
# block-sensitive-writes.sh: PreToolUse hook for Read, Write, and Edit. It uses the same list of
# secret places as bash-guard.sh. The rules are in guard.py; this file only starts it.
exec python3 -I -S "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/guard.py"
