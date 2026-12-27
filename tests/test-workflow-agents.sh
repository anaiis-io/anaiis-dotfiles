#!/usr/bin/env bash
# shellcheck disable=SC2329 # the helpers are called through assert
# Offline test for the agents of the workflow (claude/agents/factory-*.md) and for lib/find-skill.sh. Claude Code drops
# an unknown tool or skill of a definition with no warning, so these cases compare the definitions with their users.
set -u
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
# shellcheck source=tests/lib/workflow.sh
. "$REPO_DIR/tests/lib/workflow.sh"
cd "$REPO_DIR/claude" || exit 1

# field <name> <key>: one line of the front matter; skills <name>: its skills, sorted, on one line.
field() { sed -n "s/^$2: //p" "agents/factory-$1.md"; }
skills() { sed -n 's/^  - //p' "agents/factory-$1.md" | sort | paste -sd ' ' -; }

counted="$(node --input-type=module -e 'import { AGENTS } from "./workflows/lib/run-state.mjs"; console.log(AGENTS.map((x) => x.split("/").pop()).sort().join(" "))')"
assert_eq "the version of a run counts every definition" "$(cd agents && printf '%s\n' factory-*.md | paste -sd ' ' -)" "$counted"
for name in runner stage build decide fix repair docs; do
	assert_eq "factory-$name: the name is the name of the file" "factory-$name" "$(field "$name" name)"
	assert_eq "factory-$name: it starts without the rule files" true "$(field "$name" omitClaudeMd)"
	# One Skill entry brings the list of all skills; without ToolSearch every Linear tool loads in full.
	assert "factory-$name: ToolSearch and no Skill tool" bash -c '[[ ", $1," == *", ToolSearch,"* && ", $1," != *", Skill"* ]]' _ "$(field "$name" tools)"
done
assert_eq "the runner cannot edit a file" "Bash, Read, Monitor, ToolSearch" "$(field runner tools)"
for name in build decide fix repair docs; do
	assert_eq "factory-$name has the tools of factory-stage" "$(field stage tools)" "$(field "$name" tools)"
done
assert "a stage has every Linear tool, by no fixed name" bash -c '[[ "$1" == *"mcp__claude_ai_Linear__*" ]]' _ "$(field stage tools)"

# The prompt tells the agent which skills it has, so the two lists must agree.
for name in build decide fix repair; do
	want="$(sed -n "/^const SKILLS = {/,/^}/s/^  $name: \[\(.*\)\],\$/\1/p" workflows/module-review.js | tr -d "',")"
	assert_eq "factory-$name loads the skills that its prompt names" "$(tr ' ' '\n' <<<"$want" | sort | paste -sd ' ' -)" "$(skills "$name")"
done
assert_eq "factory-docs loads its skill" agent-skills:documentation-and-adrs "$(skills docs)"
assert_eq "both scripts tell the agents the same" "$(grep '^const LOOKUP = ' workflows/module-run.js)" "$(grep '^const LOOKUP = ' workflows/module-review.js)"

# find-skill.sh with made-up plugins.
export HOME="$tmp/home"
skill() {
	mkdir -p "$1"
	printf -- '---\nname: x\n%s\nother: hidden\n---\nbody text\n' "$2" >"$1/SKILL.md"
}
skill "$HOME/p/one/2.0/skills/alpha" 'description: Measures the load time of a page.'
skill "$HOME/p/one/1.0/skills/alpha" 'description: An old version, load time.'
skill "$HOME/p/one/2.0/.other/skills/alpha" 'description: A copy for another tool, load time.'
skill "$HOME/p/two/1.0/skills/beta" $'description: >\n  First line of a\n  folded block about schemas.'
skill "$HOME/.claude/skills/gamma" 'description: A skill of the user.'
skill "$HOME/.claude/plugins/synced/id/plugin/skills/group/delta" 'description: A synced plugin.'
skill "$tmp/repo/.claude/skills/epsilon" 'description: A skill of the repo.'
jq -n --arg p "$HOME/p" '{plugins: {one: [{installPath: ($p + "/one/2.0")}], two: [{installPath: ($p + "/two/1.0")}]}}' >"$HOME/.claude/plugins/installed_plugins.json"
find_skill() { bash "$LIB/find-skill.sh" "$@" 2>&1; }
assert_eq "it finds the installed version only, and no copy for another tool" "$HOME/p/one/2.0/skills/alpha/SKILL.md: Measures the load time of a page." "$(find_skill 'LOAD time')"
assert_eq "it reads a folded description" "$HOME/p/two/1.0/skills/beta/SKILL.md:  First line of a folded block about schemas." "$(find_skill schemas)"
assert_eq "it finds a skill by its name, also one of the user" "$HOME/.claude/skills/gamma/SKILL.md: A skill of the user." "$(find_skill gamma)"
assert_eq "it finds a skill of a synced plugin" "$HOME/.claude/plugins/synced/id/plugin/skills/group/delta/SKILL.md: A synced plugin." "$(find_skill delta)"
assert_eq "it finds a skill of the repo" ".claude/skills/epsilon/SKILL.md: A skill of the repo." "$(cd "$tmp/repo" && find_skill epsilon)"
assert_eq "with no word it lists all" 4 "$(find_skill | wc -l | tr -d ' ')"
expect_run "no match is an error, not an empty answer" 1 "no installed skill matches 'body text'" find_skill 'body text'

summary
