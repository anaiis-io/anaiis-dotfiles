#!/usr/bin/env bash
# cost-guard.sh -- the brake on runaway agents: ask the user before a session with many agents starts more.
#
# PreToolUse on Agent and Workflow: no hook fires for the agents inside a workflow, but Claude Code writes
# one transcript for each agent of the session. This hook counts these files. From COST_GUARD_AGENT_LIMIT
# agents on (200, see bash/shared.bash), the start waits for the answer of the user.
#   Yes: the same call goes on. The next question comes after that many agents again.
#   No:  nothing starts. Work that already runs goes on in both cases.
# Without a person to ask (claude -p), Claude Code refuses the start.
# The dialog for a workflow does not show the reason of a hook, so systemMessage repeats it after the answer.
#
# PostToolUse on the same tools fires only for a start that went on, so it records the yes.

IFS=$'\t' read -r event call session tool transcript < <(
	jq -r '[.hook_event_name, .tool_use_id, .session_id, .tool_name, .transcript_path] | map(. // "-") | @tsv'
)
agents="${transcript%.jsonl}/subagents"
asked="$agents/.cost-guard-asked"       # one line for each question: the call and the number of agents then
accepted="$agents/.cost-guard-accepted" # the number of agents at each question with a yes; the highest counts
count="$(find "$agents" -name 'agent-*.jsonl' 2>/dev/null | wc -l | tr -d ' ')"

if [ "$event" = PostToolUse ]; then
	at="$(awk -F'\t' -v call="$call" '$1 == call { print $2 }' "$asked" 2>/dev/null)"
	[ -z "$at" ] || echo "$at" >>"$accepted"
	exit 0
fi

limit="${COST_GUARD_AGENT_LIMIT:-200}"
[[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=200
last="$(sort -n "$accepted" 2>/dev/null | tail -n 1)"
[ "$count" -ge "$((${last:-0} + limit))" ] || exit 0

printf '%s\t%s\n' "$call" "$count" >>"$asked"
mkdir -p "$HOME/.claude/logs"
printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$session" "$count" "$tool" >>"$HOME/.claude/logs/cost-guard-blocks.log"
jq -n --arg r "Cost guard: this session already started $count agents. Yes: this start goes on, and the next question comes after $limit more. No: nothing starts, and running work goes on. With no person to ask, set COST_GUARD_AGENT_LIMIT higher for that launch." \
	'{systemMessage: $r, hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $r}}'
