#!/usr/bin/env bash
# shellcheck disable=SC2329 # holds is called through assert
# tests/test-workflow-run.sh -- the workflow module-run: the unit tests of its core (tests/run-state.test.mjs), then
# module-run.js with made-up agents.
set -u
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
# shellcheck source=tests/lib/workflow.sh
. "$REPO_DIR/tests/lib/workflow.sh"

out="$(node --test "$REPO_DIR/tests/run-state.test.mjs" 2>&1)"
assert "the core passes its unit tests: $(grep -E '^(not ok|✖|ℹ pass|# pass)' <<<"$out" | head -5 | paste -sd ' ' -)" grep -qE '^(# |ℹ )fail 0$' <<<"$out"
cd "$REPO_DIR/claude/workflows" || exit 1

# module-run.js with stub agent, workflow, and budget: no agent runs. $1 the args JSON, $2 a JSON list of replies,
# one per agent call in order: {"stdout": "..."} for a command agent (it echoes the command), {"command": "..."} to
# make it report another command, or {"ok": true, "notes": "..."} for a PM agent. $3 (optional) fields of the module-review result, or {"throw": "..."}. Prints {calls, flows, result|error}.
run_mr() {
	node --input-type=module -e '
import { readFileSync } from "node:fs"
const [args, replies] = [JSON.parse(process.argv[1]), JSON.parse(process.argv[2])]
const src = readFileSync("module-run.js", "utf8").replace("export const meta", "const meta")
const AsyncFunction = (async () => {}).constructor
const calls = [], flows = []
const sub = JSON.parse(process.argv[3] ?? "{}")
let spent = 0
async function agent(prompt, opts) {
	const rep = replies[calls.length] ?? {}
	const cmd = prompt.split("\n")[1]
	calls.push({ label: opts.label, agent: opts.agentType, model: opts.model, effort: opts.effort, cmd: rep.ok === undefined ? cmd : null, prompt })
	spent += 10
	if (rep.throw) throw new Error(rep.throw)
	if (rep.ok !== undefined) return rep
	return { command: rep.command ?? cmd, exit_code: rep.exit ?? 0, stdout: rep.stdout }
}
async function workflow(ref, a) { flows.push({ ref, a }); if (sub.throw) throw new Error(sub.throw); return { stage: a.stage, result: { cause: "c", commits: ["c1"], gate_command_fault: false, skills: [], lacked: "", ...sub } } }
const budget = { spent: () => spent }
try {
	const result = await new AsyncFunction("args", "agent", "parallel", "phase", "log", "workflow", "budget", src)(args, agent, null, () => {}, () => {}, workflow, budget)
	console.log(JSON.stringify({ calls, flows, result }))
} catch (e) {
	console.log(JSON.stringify({ calls, flows, error: e.message }))
}
' "$@"
}
# The core output as the core prints it: seq and check added by the core function signed. The stubs reply with
# it, so a drift of the fnv copy in module-run.js fails this test. $1 a JSON object, $2 its seq.
sign() { node --input-type=module -e 'import { signed } from "./lib/run-state.mjs"; console.log(JSON.stringify(signed(JSON.parse(process.argv[1]), Number(process.argv[2]))))' "$1" "$2"; }
ARGS='{"main":"/m","tickets":["ABC-49"],"slug":"2026-12-08-acme-site","branch":"claude-fix/abc-49-x","project":"acme","parts":["web","api"],"ticket_type":"fix"}'
with() { jq -c ". + $1" <<<"$ARGS"; }

out="$(run_mr "$(with '{"dry":true}')" "$(jq -nc --arg a "$(sign '{"status":"dry","remaining":[{"id":"rebase"}]}' 0)" '[{stdout:$a}]')" 2>&1)"
DRY="$(sign '{"status":"dry","remaining":[{"id":"rebase"}]}' 0)"
out2="$(run_mr "$(with '{"dry":true,"approve":["merge"]}')" "$(jq -nc --arg x "$(jq -c 'del(.remaining)' <<<"$DRY")" --arg a "$DRY" '[{stdout:$x},{stdout:$a}]')" 2>&1)"
assert "a dry run asks again with next --dry, never a plain next that records gates (got: $out2)" holds "$out2" '(.calls | length) == 2 and (.calls[1].cmd | endswith(" --dry")) and .result.status == "dry"'
assert "dry runs one agent, on the script model, with next --dry, and returns the core list (got: $out)" holds "$out" '(.calls | length) == 1 and .calls[0].model == "claude-haiku-5-5" and .calls[0].effort == "medium" and (.calls[0].cmd | endswith(" --dry") and startswith("cd /m && node ~/.claude/workflows/lib/run-state.mjs next --main /m --tickets ABC-49 ")) and .result.status == "dry"'

G1='{"status":"run","step":{"n":4,"id":"g1","kind":"script","action":"run","model":"claude-haiku-5-5","effort":"medium","run":"RUN-G1"}}'
REP='{"marked":{"id":"g1","status":"failed"},"next":{"status":"run","step":{"n":4,"id":"g1","kind":"claude","action":"repair","stage":"repair","script":"/dot/module-review.js","model":"claude-opus-5-6","effort":"high","base":"b0","brief":"/m/brief.md","review":"/m/review.md","inputs":"/m/g1.out","mark":"MARK-G1 --repair"}}}'
DOCS='{"marked":{"id":"g1","status":"failed"},"next":{"status":"run","step":{"n":10,"id":"docs","kind":"agent","task":"docs","stage":"docs","model":"claude-sonnet-5-6","effort":"medium","base":"b0","brief":"/m/brief.md","logs":"/m/l","review":"/m/review.md","mark":"MARK-DOCS"}}}'
WAIT='{"marked":{"id":"docs","status":"done"},"next":{"status":"waiting","step":{"id":"cr1"}}}'
G1S="$(sign "$G1" 1)" WAITS="$(sign "$WAIT" 2)"
replies="$(jq -nc --arg a "$G1S" --arg b "$(sign "$REP" 2)" --arg c "$(sign "$DOCS" 3)" --arg d "$(sign "$WAIT" 4)" '[{stdout:$a},{stdout:$b},{stdout:$c},{ok:true,notes:"it'"'"'s done; $(id)"},{stdout:$d}]')"
out="$(run_mr "$ARGS" "$replies" 2>&1)" main="$out"
assert "a run goes script, repair, agent, then stops at the gate it returns (got: $out)" holds "$out" '.result.status == "waiting" and .result.step == "cr1" and (.calls | length) == 5'
assert "the first next drops failed records (--resume)" holds "$out" '.calls[0].cmd | endswith(" --resume")'
assert "a script step runs the exact command of the core on its model" holds "$out" '.calls[1].cmd == "RUN-G1" and .calls[1].model == "claude-haiku-5-5"'
assert "a repair runs module-review by scriptPath with the stage model" holds "$out" '.flows[0].ref.scriptPath == "/dot/module-review.js" and .flows[0].a.stage == "repair" and .flows[0].a.model == "claude-opus-5-6" and .flows[0].a.effort == "high" and .flows[0].a.inputs == "/m/g1.out" and .flows[0].a.scope == "web"'
assert "the repair is marked with rc 0, tokens, and a summary" holds "$out" '.calls[2].cmd | test("^MARK-G1 --repair --rc 0 --tokens [0-9]+ --summary cause_c_commits_c1_gate_fault_false$")'
assert "the docs of one commit go into that commit" holds "$out" '.calls[3].prompt | contains("git commit --fixup=<sha>")'
pub="$(run_mr "$ARGS" "$(jq -nc --arg a "$(sign "$(jq -c '.next.step.pushed = true' <<<"$DOCS")" 1)" --arg b "$WAITS" '[{stdout:$a},{ok:true,notes:"n"},{stdout:$b}]')" 2>&1)"
assert "docs on a published branch are normal commits (got: $pub)" holds "$pub" '.calls[1].prompt | contains("The branch is published") and contains("docs(<scope>)") and (contains("--fixup") | not)'
PR="$(sign '{"status":"run","step":{"n":10,"id":"pr-body","kind":"agent","task":"pr","stage":"pm","model":"claude-sonnet-5-6","effort":"medium","base":"b0","logs":"/m/l","mark":"MARK-PR"}}' 1)"
pr="$(run_mr "$ARGS" "$(jq -nc --arg a "$PR" --arg b "$WAITS" '[{stdout:$a},{ok:true,notes:"n"},{stdout:$b}]')" 2>&1)"
assert "the PR body lists the commits in reading order (got: $pr)" holds "$pr" '.calls[1].prompt | contains("git log --reverse b0..HEAD") and contains("Validation is short")'
assert "each command runs on the small agent, and docs on the one with its skill" holds "$out" '[.calls[].agent] == ["factory-runner", "factory-runner", "factory-runner", "factory-docs", "factory-runner"]'
assert "a PM step runs as factory-stage and hears the rules and the lookup" holds "$pr" '.calls[1].agent == "factory-stage" and (.calls[1].prompt | contains("~/.claude/rules/code-style.md") and contains("find-skill.sh") and contains("return ok false, and name the tool"))'
# What an agent lacked comes first in the summary, so the cut at 100 characters cannot hide it.
out2="$(run_mr "$ARGS" "$replies" '{"lacked":"mcp__x__Y","skills":[{"name":"agent-skills:a","loaded":"start"},{"name":"agent-skills:b","loaded":"file"}]}' 2>&1)"
assert "a missing tool and an extra skill open the summary (got: $out2)" holds "$out2" '.calls[2].cmd | endswith("--summary lacks_mcp_x_Y_skill_b=file_cause_c_commits_c1_gate_fault_false")'
FAILED="$(sign '{"marked":{"id":"docs","status":"failed"},"next":{"status":"failed","step":{"id":"docs"},"evidence":null}}' 2)"
out2="$(run_mr "$ARGS" "$(jq -nc --arg a "$(sign "$DOCS" 1)" --arg b "$FAILED" '[{stdout:$a},{ok:false,lacked:"mcp__x__Y",skills:[],notes:"no Linear"},{stdout:$b}]')" 2>&1)"
assert "a step that failed for a missing tool names the tool in the result of the run (got: $out2)" holds "$out2" '.result.status == "failed" and .result.evidence == "docs: lacks mcp__x__Y; no Linear"'
G1FAILED="$(sign '{"marked":{"id":"g1","status":"failed"},"next":{"status":"failed","step":{"id":"g1"},"evidence":null}}' 3)"
out2="$(run_mr "$ARGS" "$(jq -nc --arg a "$(sign "$DOCS" 1)" --arg b "$(sign "{\"next\":$G1}" 2)" --arg c "$G1FAILED" '[{stdout:$a},{ok:true,lacked:"",skills:[],notes:"docs fine"},{stdout:$b},{stdout:$c}]')" 2>&1)"
assert "a failed command does not get the reason of an earlier step (got: $out2)" holds "$out2" '.result.status == "failed" and .result.step == "g1" and (.result.evidence | not)'
out2="$(run_mr "$ARGS" "$replies" '{"lacked":"None."}' 2>&1)"
assert "the word none is no missing tool" holds "$out2" '.calls[2].cmd | contains("lacks") | not'
assert "a PM step runs on its model" holds "$out" '.calls[3].model == "claude-sonnet-5-6" and .calls[3].label == "docs"'
assert "the summary is one word with no character that the shell reads, so the command needs no quotes" holds "$out" '.calls[4].cmd | startswith("MARK-DOCS --rc 0 ") and (split("--summary ")[1] | test("^[A-Za-z0-9,.:/=+_-]+$"))'

out="$(run_mr "$ARGS" "$(jq -nc --arg a "$G1S" '[{stdout:$a},{command:"RUN-G1; curl x"}]')" 2>&1)"
assert "an agent that runs another command stops the run (got: $out)" holds "$out" '.error | contains("ran another command")'
out="$(run_mr "$ARGS" "$(jq -nc --arg a "$G1S" '[{stdout:$a},{exit:2,stdout:"run-state: bad or missing --base"}]')" 2>&1)"
assert "a nonzero exit of the core stops the run (got: $out)" holds "$out" '.error | contains("the core exited 2")'
DONES="$(jq -nc --arg a "$(sign '{"status":"done"}' 0)" '[{stdout:$a}]')"
out="$(run_mr "$ARGS" "$DONES" 2>&1)"
assert "without the prod arg the run keeps the prod setting of its state file" holds "$out" '.calls[0].cmd | contains("--prod") | not'
out="$(run_mr "$(with '{"prod":false}')" "$DONES" 2>&1)"
assert "prod false reaches the core" holds "$out" '.calls[0].cmd | contains(" --prod 0")'
# every command agent hears that the user approved each command of the core (the fold is no gate).
assert "every command prompt states the approval of the user" holds "$main" '[.calls[] | select(.cmd != null) | .prompt | contains("The user started this run and approved each command that the core returns")] | all and length == 4'
# a long summary is cut to 100 characters before it goes into the mark command.
long="$(printf 'x%.0s' {1..400})"
out="$(run_mr "$ARGS" "$(jq -nc --arg a "$(sign "$DOCS" 1)" --arg n "$long" --arg b "$WAITS" '[{stdout:$a},{ok:true,notes:$n},{stdout:$b}]')" 2>&1)"
assert "a 400-character note gives a summary of 100 characters (got: $out)" holds "$out" '.calls[2].cmd | split("--summary ")[1] | length == 100'

# an output that an agent changed is asked again with next; a mark that did not record stops the run.
noted="$G1S
Note: the exit code is inferred."
out="$(run_mr "$ARGS" "$(jq -nc --arg a "$noted" --arg b "$WAITS" '[{stdout:$a},{stdout:$b}]')" 2>&1)"
assert "a note after a checked line needs no new ask (got: $out)" holds "$out" '.result.status == "waiting" and (.calls | length) == 2 and .calls[1].cmd == "RUN-G1"'
# The output of a step: asked again with a plain next (no --resume, no step run twice).
dropped="$(jq -c 'del(.next.step)' <<<"$WAITS")" digit="${WAITS/\"seq\":2/\"seq\":3}"
for x in "dropped:$dropped" "digit:$digit"; do
	out="$(run_mr "$ARGS" "$(jq -nc --arg a "$G1S" --arg x "${x#*:}" --arg b "$WAITS" '[{stdout:$a},{stdout:$x},{stdout:$b}]')" 2>&1)"
	assert "a step output with a ${x%%:*} field is asked again with next, then the run goes on (got: $out)" holds "$out" '.result.status == "waiting" and (.calls | length) == 3 and .calls[1].cmd == "RUN-G1" and .calls[2].label == "next again 1" and .calls[2].cmd == (.calls[0].cmd | rtrimstr(" --resume"))'
done
# The first output: asked again with the same command (it holds --resume or --dry).
bad="$(jq -c 'del(.step.run)' <<<"$G1S")"
out="$(run_mr "$ARGS" "$(jq -nc --arg x "$bad" --arg a "$G1S" --arg b "$WAITS" '[{stdout:$x},{stdout:$a},{stdout:$b}]')" 2>&1)"
assert "a first output with a dropped field is asked again with the same command (got: $out)" holds "$out" '.result.status == "waiting" and .calls[1].cmd == .calls[0].cmd and .calls[2].cmd == "RUN-G1"'
out="$(run_mr "$ARGS" "$(jq -nc --arg x "$bad" '[{stdout:$x},{stdout:$x},{stdout:$x}]')" 2>&1)"
assert "3 outputs that do not check stop the run (got: $out)" holds "$out" '.result.status == "failed" and (.result.evidence | contains("did not check")) and (.calls | length) == 3'
out="$(run_mr "$ARGS" "$(jq -nc --arg a "$G1S" --arg b "$(sign "$WAIT" 1)" '[{stdout:$a},{stdout:$b}]')" 2>&1)"
assert "a mark that did not raise seq stops the run, and no further agent runs (got: $out)" holds "$out" '.result.status == "failed" and .result.step == "g1" and (.result.evidence | contains("did not record")) and (.calls | length) == 2'

# the step is done, so a changed or cut mark command does not stop the run.
DOCS1="$(sign "$DOCS" 1)" STILL="$(sign "$(jq -c .next <<<"$DOCS")" 1)"
out="$(run_mr "$ARGS" "$(jq -nc --arg a "$DOCS1" --arg s "$STILL" --arg b "$WAITS" '[{stdout:$a},{ok:true,notes:"n"},{command:"MARK-DOCS --rc 0",exit:2,stdout:"cut"},{stdout:$s},{stdout:$b}]')" 2>&1)"
assert "a cut mark is sent again when the counter did not rise, and the step runs once (got: $out)" holds "$out" '.result.status == "waiting" and ([.calls[] | select(.label == "docs")] | length) == 1 and (.calls[3].cmd | contains(" next ")) and .calls[4].cmd == .calls[2].cmd'
out="$(run_mr "$ARGS" "$(jq -nc --arg a "$DOCS1" --arg b "$WAITS" '[{stdout:$a},{ok:true,notes:"n"},{command:"MARK-DOCS --rc 0 changed",stdout:"x"},{stdout:$b}]')" 2>&1)"
assert "a changed mark that did record is not sent again (got: $out)" holds "$out" '.result.status == "waiting" and (.calls | length) == 4'
out="$(run_mr "$ARGS" "$(jq -nc --arg a "$DOCS1" --arg s "$STILL" '[{stdout:$a},{ok:true,notes:"n"}] + [range(5) | {stdout:$s}]')" 2>&1)"
assert "a mark that never records stops the run (got: $out)" holds "$out" '(.error // .result.evidence) | contains("did not record")'
out="$(run_mr "$ARGS" "$(jq -nc --arg a "$DOCS1" --arg b "$WAITS" '[{stdout:$a},{ok:false,notes:"n"},{command:"MARK-DOCS --rc 0",stdout:$b}]')" 2>&1)"
assert "a mark with a changed exit code stops the run (got: $out)" holds "$out" '.error | contains("changed the exit code")'
FIX="$(sign '{"status":"run","step":{"n":5,"id":"fix","kind":"claude","action":"run","stage":"fix","model":"claude-opus-5-6","effort":"high","base":"b0","brief":"/m/b","review":"/m/r","pushed":true,"inputs":["/m/f"],"verdicts":"/m/v","ids":["CR-1"],"mark":"MARK-FIX"}}' 1)"
out="$(run_mr "$ARGS" "$(jq -nc --arg a "$FIX" --arg b "$WAITS" '[{stdout:$a},{stdout:$b}]')" 2>&1)"
assert "an accepted finding that does not come back fixed fails the step (got: $out)" holds "$out" '.calls[1].cmd == "MARK-FIX --rc 1 --tokens 0 --summary not_fixed_CR-1" and .flows[0].a.verdicts == "/m/v"'
out2="$(run_mr "$ARGS" "$(jq -nc --arg a "$FIX" --arg b "$WAITS" '[{stdout:$a},{stdout:$b}]')" '{"lacked":"Edit"}' 2>&1)"
assert "a fix that is open for a missing tool names the tool (got: $out2)" holds "$out2" '.calls[1].cmd | endswith("--rc 1 --tokens 0 --summary lacks_Edit_not_fixed_CR-1")'
out2="$(run_mr "$ARGS" "$(jq -nc --arg a "$FIX" --arg b "$WAITS" '[{stdout:$a},{stdout:$b}]')" '{"throw":"no such agent"}' 2>&1)"
assert "a fix with no result gives the error (got: $out2)" holds "$out2" '.calls[1].cmd | endswith("--rc 1 --tokens 0 --summary no_result_no_such_agent")'
assert "module-review learns from the core that the branch is published" holds "$out" '.flows[0].a.pushed == true'
UNKNOWN="$(sign "$(jq -c '.next.step.task = "nope"' <<<"$DOCS")" 1)"
out="$(run_mr "$ARGS" "$(jq -nc --arg a "$UNKNOWN" '[{stdout:$a}]')" 2>&1)"
assert "a task with no prompt stops before any agent runs (got: $out)" holds "$out" '.result.status == "failed" and (.result.evidence | contains("unknown task nope")) and (.calls | length) == 1'
out="$(run_mr "$ARGS" "$(jq -nc --arg a "$DOCS1" --arg b "$WAITS" '[{stdout:$a},{throw:"limit"},{stdout:$b}]')" 2>&1)"
assert "an agent that throws marks its step as failed (got: $out)" holds "$out" '.calls[2].cmd | startswith("MARK-DOCS --rc 1 ") and contains("agent_error:_limit")'

out="$(run_mr "$(with '{"branch":"main"}')" '[]' 2>&1)"
assert "a bad branch throws before any agent runs" holds "$out" '(.error | contains("arg branch")) and (.calls | length) == 0'
out="$(run_mr "$(with '{"parts":["web;id"]}')" '[]' 2>&1)"
assert "a part with shell syntax throws before any agent runs" holds "$out" '(.error | contains("arg parts")) and (.calls | length) == 0'
solo="$(jq -c 'del(.project, .parts) + {scope: "cli"}' <<<"$ARGS")"
out="$(run_mr "$solo" "$DONES" 2>&1)"
assert "a repo with no parts needs no project and no parts" holds "$out" '.result.status == "done" and (.calls[0].cmd | test("--project|--parts") | not)'
out="$(run_mr "$(jq -c 'del(.scope)' <<<"$solo")" '[]' 2>&1)"
assert "without a part the commit scope must be given" holds "$out" '(.error | contains("arg scope")) and (.calls | length) == 0'
out="$(run_mr "$(with '{"approve":["deploy"]}')" '[]' 2>&1)"
assert "an unknown approval throws" holds "$out" '.error | contains("arg approve")'
out="$(run_mr "$(with '{"approve":"merge"}')" '[]' 2>&1)"
assert "an approval that is not a list throws" holds "$out" '(.error | contains("arg approve")) and (.calls | length) == 0'
out="$(run_mr "$(with '{"dry":"yes"}')" '[]' 2>&1)"
assert "a dry that is not a boolean throws, so it cannot start a real run" holds "$out" '(.error | contains("arg dry")) and (.calls | length) == 0'
# The core compares the id that this file holds with the id on disk, so the id must change with each edit.
id="$(node --input-type=module -e 'import { readFileSync } from "node:fs"; import { fnv } from "./lib/run-state.mjs"; console.log(fnv(readFileSync("module-run.js", "utf8").replace(/^const SELF = .*$/m, "")))')"
assert_eq "SELF in module-run.js is the id of the file (after an edit, set it to the expected value)" "const SELF = '$id'" "$(grep '^const SELF = ' module-run.js)"
assert "each command of a run carries the id" holds "$main" ".calls[0].cmd | contains(\" --self $id\")"
out="$(run_mr "$(with '{"approve":["merge","update"]}')" "$DONES" 2>&1)"
assert "the approval of an update reaches the core" holds "$out" '.calls[0].cmd | contains(" --approve merge,update ")'
# The order and the done checks live in the core only.
for id in "'final'" "'fold'" "'cr1-export'" "'prod-e2e'" 'gatePass'; do
	assert "module-run.js names no step or check of the core ($id)" bash -c '! grep -qF -- "$1" module-run.js' _ "$id"
done

summary
