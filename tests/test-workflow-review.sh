#!/usr/bin/env bash
# shellcheck disable=SC2329 # holds is called through assert
# Offline test for claude/workflows/module-review.js. Node runs the workflow body with stub agent, phase, and log
# functions, so no agent runs. Each case gives a stage and its args and checks the one agent call it makes.
set -u
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/assert.sh
. "$REPO_DIR/tests/lib/assert.sh"
# shellcheck source=tests/lib/workflow.sh
. "$REPO_DIR/tests/lib/workflow.sh"
cd "$REPO_DIR" || exit 1

# $1 a JSON object merged over the base args. Prints {error} or {calls: [{label, schema, prompt}], result}.
run_case() {
	node --input-type=module -e '
import { readFileSync } from "node:fs"
const over = JSON.parse(process.argv[1])
const src = readFileSync("claude/workflows/module-review.js", "utf8").replace("export const meta", "const meta")
const AsyncFunction = (async () => {}).constructor
const calls = []
async function agent(prompt, opts) {
	calls.push({ label: opts.label, schema: Object.keys(opts.schema.properties), prompt, agent: opts.agentType, model: opts.model, effort: opts.effort, ownModel: Object.hasOwn(opts, "model"), ownEffort: Object.hasOwn(opts, "effort") })
	return { ok: true }
}
const base = { main: "/m", branch: "b", base: "0", ticket: "ABC-0", scope: "s", brief: "/brief.md", review: "/review.md", verdicts: "/v.json" }
try {
	const st = await new AsyncFunction("args", "agent", "parallel", "phase", "log", src)({ ...base, ...over }, agent, null, () => {}, () => {})
	console.log(JSON.stringify({ calls, result: st }))
} catch (e) {
	console.log(JSON.stringify({ error: e.message, calls }))
}
' "$1"
}
# $1 the JSON of run_case, $2 a jq filter that must be true.

out="$(run_case '{"stage":"decide","inputs":["/l/code.json","/l/security.json"]}' 2>&1)"
assert "decide makes exactly one agent call, labeled decide (got: $out)" holds "$out" '(.calls | length) == 1 and .calls[0].label == "decide"'
assert "decide asks for skills and the four verdicts" holds "$out" '.calls[0].schema == ["skills", "lacked", "fix", "ticket", "decline", "ask"]'
assert "decide loads code-review-and-quality and reviews the diff for what the reviewers missed" holds "$out" '.calls[0].prompt | contains("in your context from the start: agent-skills:code-review-and-quality.") and contains("git diff 0...HEAD") and contains("CL-<n>")'
assert "decide changes no code and starts from no change" holds "$out" '.calls[0].prompt | contains("Change no file of the repo and make no commit") and contains("Start from \"no change\"")'
assert "decide checks the decisions, the history, and earlier verdicts" holds "$out" '.calls[0].prompt | contains("decisions file") and contains("git log -S") and contains("The old verdict stands")'
assert "decide writes the verdicts file" holds "$out" '.calls[0].prompt | contains("Write /v.json")'
assert "every stage can look up another skill and keeps its own limits first" holds "$out" '.calls[0].prompt | contains("lib/find-skill.sh <word>") and contains("this prompt wins") and (contains("Load no other skill") | not)'
# The agent starts without the rule files, so the prompt names the ones that count.
assert "every stage reads the rules of the repo and of the user" holds "$out" '.calls[0].prompt | contains("read AGENTS.md in the repo root") and contains("~/.claude/rules/code-style.md") and contains("~/.claude/rules/testing.md")'
assert "decide runs as its own agent" holds "$out" '.calls[0].agent == "factory-decide"'
assert "decide names every findings file and marks them untrusted" holds "$out" '.calls[0].prompt | contains("/l/code.json") and contains("/l/security.json") and contains("untrusted")'
assert "decide returns its stage and the agent result" holds "$out" '.result.stage == "decide" and .result.result.ok'
assert "every stage tells the agent the session runs the full gate" holds "$out" '.calls[0].prompt | contains("the session runs the full gate after you")'

out="$(run_case '{"stage":"fix","inputs":["/l/code.json"]}' 2>&1)"
assert "fix takes the verdicts as final and fixes nothing else (got: $out)" holds "$out" '.calls[0].label == "fix" and (.calls[0].prompt | contains("The verdicts are final: /v.json") and contains("and nothing else"))'
assert "fix loads test-driven-development and reports fixed and open" holds "$out" '(.calls[0].prompt | contains("in your context from the start: agent-skills:test-driven-development.")) and .calls[0].schema == ["skills", "lacked", "fixed", "open"]'
for stage in decide fix; do
	out="$(run_case '{"stage":"'"$stage"'","inputs":["/f.json"],"verdicts":""}' 2>&1)"
	assert "$stage without a verdicts file throws before any agent runs" holds "$out" '(.error | contains("missing arg verdicts")) and (.calls | length) == 0'
done

out="$(run_case '{"stage":"repair","inputs":"/l/gate.out"}' 2>&1)"
assert "repair runs as its own agent" holds "$out" '.calls[0].agent == "factory-repair"'
assert "repair names the gate output and asks whether the gate command failed" holds "$out" '.calls[0].label == "repair" and (.calls[0].prompt | contains("/l/gate.out")) and (.calls[0].prompt | contains("the session folds corrections")) and (.calls[0].schema | index("gate_command_fault"))'
assert "repair loads debugging-and-error-recovery and reports skills" holds "$out" '(.calls[0].prompt | contains("in your context from the start: agent-skills:debugging-and-error-recovery.")) and .calls[0].schema[0] == "skills"'

# The commit rules. The planted case is the published branch: there a fixup! commit has no fold.
for stage in build fix repair; do
	out="$(run_case '{"stage":"'"$stage"'","inputs":["/f.json"]}' 2>&1)"
	assert "$stage makes a correction a fixup! or squash! of its owner (got: $out)" holds "$out" '.calls[0].prompt | contains("git commit --fixup=<sha>") and contains("git commit --squash=<sha>") and contains("newest commit that touched the lines") and contains("Never join two changes only because they share a file")'
	assert "$stage asks for the reason in the body and for no agent name" holds "$out" '.calls[0].prompt | contains("Body: why the change is needed") and contains("no name of an agent or a model")'
	out="$(run_case '{"stage":"'"$stage"'","inputs":["/f.json"],"pushed":true}' 2>&1)"
	assert "$stage makes a normal commit on a published branch" holds "$out" '.calls[0].prompt | contains("The branch is published") and (contains("--fixup=") | not)'
done
out="$(run_case '{"stage":"fix","inputs":["/f.json"],"pushed":"no"}' 2>&1)"
assert "a pushed that is not a boolean throws before any agent runs" holds "$out" '(.error | contains("pushed must be true or false")) and (.calls | length) == 0'

out="$(run_case '{"stage":"build","inputs":"Add the thing."}' 2>&1)"
assert "build passes the task text and asks for test first" holds "$out" '.calls[0].label == "build" and (.calls[0].prompt | contains("Add the thing.") and contains("Test first"))'
assert "build loads the two skills of /build and reports skills" holds "$out" '(.calls[0].prompt | contains("in your context from the start: agent-skills:incremental-implementation, agent-skills:test-driven-development.")) and .calls[0].schema[0] == "skills"'

out="$(run_case '{"stage":"fix","inputs":["/f.json"],"model":"claude-opus-5-6","effort":"high"}' 2>&1)"
assert "model and effort args reach the agent (got: $out)" holds "$out" '.calls[0].model == "claude-opus-5-6" and .calls[0].effort == "high"'
out="$(run_case '{"stage":"fix","inputs":["/f.json"]}' 2>&1)"
assert "without model and effort exactly one agent runs, and its options own neither key" holds "$out" '(.calls | length) == 1 and .calls[0].ownModel == false and .calls[0].ownEffort == false'
out="$(run_case '{"stage":"fix","inputs":["/f.json"],"model":"opus"}' 2>&1)"
assert "a family alias as model throws before any agent runs" holds "$out" '(.error | contains("exact pinned id")) and (.calls | length) == 0'
out="$(run_case '{"stage":"fix","inputs":["/f.json"],"model":["claude-opus-5-6"]}' 2>&1)"
assert "a model that is not a string throws" holds "$out" '(.error | contains("exact pinned id")) and (.calls | length) == 0'
out="$(run_case '{"stage":"fix","inputs":["/f.json"],"effort":"huge"}' 2>&1)"
assert "a bad effort throws before any agent runs" holds "$out" '(.error | contains("bad effort")) and (.calls | length) == 0'

out="$(run_case '{"stage":"deploy","inputs":"x"}' 2>&1)"
assert "an unknown stage throws before any agent runs (got: $out)" holds "$out" '(.error | contains("unknown stage")) and (.calls | length) == 0'
out="$(run_case '{"stage":"toString","inputs":"x"}' 2>&1)"
assert "a stage from the object prototype throws before any agent runs (got: $out)" holds "$out" '(.error | contains("unknown stage")) and (.calls | length) == 0'
out="$(run_case '{"stage":["fix"],"inputs":["/f.json"]}' 2>&1)"
assert "a stage that is not a string throws before any agent runs (got: $out)" holds "$out" '(.error | contains("unknown stage")) and (.calls | length) == 0'
out="$(run_case '{"stage":"fix"}' 2>&1)"
assert "missing inputs throw before any agent runs" holds "$out" '(.error | contains("missing arg inputs")) and (.calls | length) == 0'
out="$(run_case '{"stage":"fix","inputs":[]}' 2>&1)"
assert "an empty inputs list throws" holds "$out" '(.error | contains("missing arg inputs"))'

summary
