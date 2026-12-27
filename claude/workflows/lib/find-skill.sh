#!/usr/bin/env bash
# find-skill.sh [word]: the installed skills whose name or description holds the word, one per line: file, description.
# The agents of the workflow have no Skill tool, because it brings the description of every skill (22,000 tokens). They
# search here when the work needs one, so a new or removed skill needs no edit of an agent.
set -uo pipefail
shopt -s nullglob
# The skills of the repo and of the user, those that the claude.ai account syncs, then the installed plugins. A skill that is
# built into Claude Code has no file, so it is not here.
files=(.claude/skills/*/SKILL.md "$HOME"/.claude/skills/*/SKILL.md "$HOME"/.claude/skills/synced/*/*/SKILL.md
	"$HOME"/.claude/plugins/synced/*/*/skills/*/SKILL.md "$HOME"/.claude/plugins/synced/*/*/skills/*/*/SKILL.md)
while IFS= read -r root; do
	files+=("$root"/skills/*/SKILL.md)
done < <(jq -r '.plugins[][].installPath' "$HOME/.claude/plugins/installed_plugins.json" 2>/dev/null | sort -u)
found="$(for file in "${files[@]}"; do
	# A description can be one line or a folded block.
	awk -v file="$file" '
		/^---/ && ++marks == 2 { exit }
		/^[A-Za-z_-]+:/ { on = /^description:/; sub(/^description:[ >|-]*/, "") }
		on { gsub(/^ +/, ""); text = text " " $0 }
		END { print file ":" text }' "$file"
done | grep -iF -- "${1:-}" | cut -c1-400)"
[ -n "$found" ] || {
	echo "find-skill: no installed skill matches '${1:-}'" >&2
	exit 1
}
printf '%s\n' "$found"
