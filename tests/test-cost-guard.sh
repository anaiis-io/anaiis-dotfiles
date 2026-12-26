#!/usr/bin/env bash
# tests/test-cost-guard.sh -- cost-guard.sh asks before a session with many agents starts more.
#
# It is the only automatic brake on runaway agents. It must see the agents of a workflow, where no hook
# fires, and an accepted question must let the work go on.

set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
HOOK="$REPO_DIR/claude/hooks/cost-guard.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"     # the hook writes its log there
unset COST_GUARD_AGENT_LIMIT # shared.bash exports it
LOG="$HOME/.claude/logs/cost-guard-blocks.log"

# session <name>: a new session with no agents
session() { AGENTS="$WORK/$1/subagents"; }

# agents <n> [folder]: add n agent files, as Claude Code writes them
agents() {
	local dir="$AGENTS${2:+/$2}" i
	mkdir -p "$dir"
	for ((i = 0; i < $1; i++)); do : >"$dir/agent-$RANDOM-$SECONDS-$i-$RANDOM.jsonl"; done
}

# event <PreToolUse|PostToolUse> <call id> [tool]
event() {
	jq -nc --arg e "$1" --arg id "$2" --arg t "${3:-Workflow}" --arg p "${AGENTS%/subagents}.jsonl" \
		'{hook_event_name: $e, tool_use_id: $id, tool_name: $t, transcript_path: $p, session_id: "s1", tool_input: {}}' \
		| "$BASH" "$HOOK"
}

# start <call id> [tool]: print the decision for a start, "go" when the hook says nothing
start() {
	local out
	out="$(event PreToolUse "$@")" || { echo "exit $?" && return; }
	jq -r '.hookSpecificOutput.permissionDecision' <<<"${out:-{\"hookSpecificOutput\":{\"permissionDecision\":\"go\"\}\}}"
}

echo "--- 1. What counts"
session one
assert_eq "1.1 the first start of a session" go "$(start a)"
agents 100
agents 99 workflows/wf_1
: >"$AGENTS/workflows/wf_1/journal.jsonl"
: >"$AGENTS/agent-1.meta.json"
assert_eq "1.2 199 agents, and files that are no agents" go "$(start b)"
assert_eq "1.3 no question, no log" no "$([ -e "$LOG" ] && echo yes || echo no)"
agents 1 workflows/wf_2
assert_eq "1.4 200 agents, half of them in workflows: a workflow start asks" ask "$(start c)"
assert_eq "1.5 an agent start asks too" ask "$(start d Agent)"
assert_eq "1.6 the reason names the count, in the dialog and in the message after it" "200 agents 200 agents" \
	"$(event PreToolUse e | jq -r '[.hookSpecificOutput.permissionDecisionReason, .systemMessage | capture("(?<n>[0-9]+ agents)").n] | join(" ")')"
assert_eq "1.7 one log line for each question: session, count, tool" $'s1\t200\tWorkflow\ns1\t200\tAgent\ns1\t200\tWorkflow' "$(cut -f2- "$LOG")"

echo "--- 2. Yes and no"
session two
agents 200
assert_eq "2.1 the question" ask "$(start a)"
agents 5
assert_eq "2.2 after a no, the next start asks again, also when running work added agents" ask "$(start b)"
event PostToolUse b
assert_eq "2.3 after a yes, the next start goes" go "$(start c)"
agents 199
assert_eq "2.4 199 agents after the yes" go "$(start d)"
agents 1
assert_eq "2.5 200 agents after the yes: a new question" ask "$(start e)"

session three
agents 199
assert_eq "2.6 a start below the limit" go "$(start a Agent)"
agents 1
event PostToolUse a Agent
assert_eq "2.7 its end above the limit is not a yes" ask "$(start b)"

# The yes to an agent in the foreground arrives when that agent is done. Others can start in between.
session late
agents 200
start a Agent >/dev/null
agents 200
event PostToolUse a Agent
assert_eq "2.8 the next question counts from the question, not from the end of the agent" ask "$(start b)"
event PostToolUse b
event PostToolUse a Agent
assert_eq "2.9 the late yes to an older question does not replace a newer one" go "$(start c)"

echo "--- 3. The limit"
session four
agents 3
assert_eq "3.1 a lower limit" ask "$(COST_GUARD_AGENT_LIMIT=3 start a)"
assert_eq "3.2 a value that is no number means 200" go "$(COST_GUARD_AGENT_LIMIT=many start b)"
assert_eq "3.3 shared.bash exports 200" 200 "$(sed -n 's/^export COST_GUARD_AGENT_LIMIT="\(.*\)"$/\1/p' "$REPO_DIR/bash/shared.bash")"

echo "--- 4. settings.json"
wired() { jq -r --arg e "$1" '.hooks[$e][] | select(any(.hooks[]; .command | endswith("/cost-guard.sh"))) | .matcher' "$REPO_DIR/claude/settings.json"; }
assert_eq "4.1 the question before a start" "Agent|Workflow" "$(wired PreToolUse)"
assert_eq "4.2 the yes after it" "Agent|Workflow" "$(wired PostToolUse)"

summary
