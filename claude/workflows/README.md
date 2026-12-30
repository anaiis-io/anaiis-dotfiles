# module-run: one ticket, one branch, one PR

`module-run` takes one or more tickets through every step: brief, build, review by Codex, fixes, review by CodeRabbit on this machine, fixes, docs, a test of the commits, the preview, the PR, two CodeRabbit rounds on GitHub, and the merge.

It stops twice and waits for you:

1. **Before the PR.** Every check passed, and no PR exists yet. This is the place for your review and your changes.
2. **Before the merge.**

It works in each repo that has `.claude/factory.json` on `main`. `install.sh` links this folder to `~/.claude/workflows`.

## Start a run

Ask Claude: "Run module-run for ABC-12". Claude starts the workflow with these arguments:

| Argument | Meaning |
|---|---|
| `main` | The absolute path of the main checkout. The run switches its branch, so the checkout must be clean. |
| `tickets` | The Linear ids. The first one names the logs and the footer of the commits. |
| `slug` | The folder of the work: `tasks/<slug>/` |
| `branch` | `claude-<type>/<ticket>-<description>` |
| `ticket_type` | `feat`, `fix`, and so on, for the PR title |
| `scope` | The commit scope. Needed when the repo has no parts. |
| `project`, `parts` | Only when a command of the repo uses them |
| `dry` | `true` lists the steps and their commands, and runs nothing |
| `prod` | `false` leaves the release out |
| `approve` | `"pr@<commit>"` opens the PR for the commit that you read. `"merge"` opens the stop before the merge. `"update"` lets a stopped run go on with a new version of the workflow. |

- **Resume:** start the run again with the same arguments. The state file `tasks/<slug>/runs/<branch>/state.json` holds what is done.
- **Your review:** the first stop names the commit, the diff, the review file, and the PR text. To go on, start the run again with `approve: ["pr@<commit>"]`.
- **Your changes:** commit them on the branch, as `fixup!` commits when they correct a commit, and start the run again with the same arguments. The run sends the branch through CodeRabbit, the fold, the tests, and the preview again, and stops again. An approval of the older commit does not count. When only the messages of commits changed, no new review runs.
- **Merge:** read the PR, then start the run again with `approve: ["merge"]`.
- **Logs:** `tasks/<slug>/logs/<ticket>/run.md` lists the steps, and `stages.md` lists the models and tokens.

## CodeRabbit reviews are few

The plan sets how many reviews are included in an hour (`coderabbit usage` shows them). A run uses:

| When | Reviews |
|---|---|
| The review on this machine | 1 |
| Each time that you change code at the stop before the PR | 1 |
| The PR opens | 1 |
| Each push with fixes to the PR (two rounds at most) | 1 |

So collect your changes, and start the run once for all of them. When no included review is left, the step `local` stops the run and says when they are back. Start it again then.

## One version for each run

A run keeps the version of the workflow that it started with. The version is a hash of the files that run and of the agent definitions, so an edit with no commit counts too.

- When a file changes or goes away during a run, the step in progress ends and is recorded. Then the run stops, before the next step.
- To go on with the new version, start the run again with `approve: ["update"]`, or `["merge", "update"]` at the merge. To go on with the old version, put the old files back and start the run again.
- A Claude session keeps `module-run.js` in memory. After an update, start a new session; an old one is refused.
- The first line of `run.md` names the commit and the hash. Each accepted update adds a line.

## Settings of a repo: `.claude/factory.json`

```json
{
    "build": "make build",
    "test": "make test"
}
```

| Key | Needed | Meaning |
|---|---|---|
| `test` | yes | The checks of one commit. They run with no secrets and no `.envrc`. |
| `build` | no | Runs before `test` |
| `test_commits` | no | Which commits are tested before the PR. `each` (default): every commit, each one in a fresh copy of the repo. `last`: only the newest one, in the main checkout, where ignored files are present. |
| `preview` | no | Makes a preview and tests it. The last lines of its output must be `<short sha of HEAD> ...` and `PASS`. |
| `release.deploy` | no | Puts `main` live after the merge. Without `release`, the run ends after the merge. |
| `release.before` | no | Runs before the deploy, for example to print the version to go back to |
| `release.check` | no | Tests the live result. Same output as `preview`. |
| `merge` | no | `merge` (default) or `squash` |
| `ci` | no | `true`: merge only when each GitHub check of the PR passed |
| `private` | no | Paths that Codex may not read, for example `["exports"]`. `exports`, `.envrc.local`, `.dev.vars*`, `.neon`, and `.mcp.json` are always closed. |

Each command is one line of shell with no single quote. These words are filled in: `<project>`, `<part>` (the command runs once for each part), and `<parts>` (all parts). `preview` and `release.check` also get `<name>` (the ticket in lowercase) and `<out>` (a folder for the output).

Use `last` when the repo merges with `squash`, because then only the newest state of the branch reaches `main`. Keep `each` when each commit stays on `main` and must work by itself.

After the merge, the run tests `main` in the main checkout. It leaves this test out when `main` holds exactly the files that the last test of the run passed on. If another change reached `main` meanwhile, the test runs.

The run reads the file from the commit where the branch starts. A change of the file counts from the next run on.

## Agents

Each agent starts with only what its step needs. The definitions are `claude/agents/factory-*.md`, which `install.sh` links to `~/.claude/agents`. First call, measured on 2026-12-26 with Claude Code 2.1.356:

| Agent | Steps | Skills from the start | Tokens |
|---|---|---|---|
| Default agent | none (every step used it before) | none | 87,000 to 108,000 |
| `factory-runner` | each command | none | 6,000 |
| `factory-stage` | brief, PR text, replies, close | none | 11,000 |
| `factory-docs` | docs | `documentation-and-adrs` | 14,000 |
| `factory-repair` | repair | `debugging-and-error-recovery` | 14,000 |
| `factory-fix` | fix | `test-driven-development` | 17,000 |
| `factory-decide` | decide | `code-review-and-quality` | 18,000 |
| `factory-build` | build | `incremental-implementation`, `test-driven-development` | 20,000 |

The prompt of a build, fix, repair, or decide stage adds up to 3,000 tokens.

- **Rules:** `omitClaudeMd` leaves out the global rules and each `AGENTS.md`. The prompt names the rule files that the stage must read. The hooks still run in every agent.
- **Skills:** `skills:` loads the text of a skill before the first step. No stage has the Skill tool, because it brings the description of every installed skill (22,000 tokens). When the work needs another skill, the agent finds its file with `lib/find-skill.sh <word>`. A new or removed skill needs no edit here.
- **Linear:** `mcp__claude_ai_Linear__*` with `ToolSearch` gives the names of all Linear tools (4,000 tokens), and the agent loads the one it needs. Without `ToolSearch`, all of them load in full (244,000 tokens). No tool is named, so a renamed tool breaks nothing.
- **What was missing:** Claude Code drops an unknown tool or skill of a definition with no warning. Therefore each agent reports what it lacked and each skill that it looked up. Both open the column Summary of `stages.md`. When one name returns over several runs, add it to the definition. A brief, docs, PR, reply, or close step that lacks a tool fails, and the run names the tool.

## When a step fails

- The run returns `failed` with the step and its log. Fix the cause, commit the fix, then start the run again with the same arguments.
  - Before the first push, use a `fixup!` commit when the fix corrects a commit of the branch. The run folds it before it tests the commits. CodeRabbit does not read this fix before the PR.
  - After the first push, use a normal commit. The run never rewrites a published commit, so it stops at a `fixup!` commit.
- When `release.deploy` failed, look which parts are live before you start again. The step runs again for every part, from the first one.
- When a command in `.claude/factory.json` is wrong, commit the fix to `main` first. The run keeps its old base, so it also needs a new one: bring `main` into the branch (rebase before the first push, merge after it), delete the `state.json` of the run, and start again. The commits stay, and the run checks them from the start.
- A failed test run gets a repair agent first, at most two times.
- `coderabbit: FAIL` in `local.out`: the reason follows, and `local/findings.json.raw` holds the output. A failed review runs once more by itself. `coderabbit auth login` signs in. The run never passes `--use-credits`.
- "access token could not be refreshed" in a review log: run `codex logout`, then `codex login`.
- To look at or change the state by hand, read the header of `lib/run-state.mjs` (`show`, `reset`, `seed`).

## Files

| File | Content |
|---|---|
| `module-run.js` | Runs the step that the core returns |
| `module-review.js` | The prompts of the build, decide, fix, and repair agents |
| `lib/run-state.mjs` | The core: the order, the check of each step, the state file, and the model of each stage |
| `lib/gate.sh` | Tests each commit, two at a time, or only the newest one |
| `lib/fold.sh` | Puts each correction into the commit that it corrects, before the first push |
| `lib/codex-review.sh`, `lib/codex-exec.sh` | The review by Codex, which can only read |
| `lib/coderabbit-review.sh` | The review by CodeRabbit before the PR, in a temporary clone without the ignored files |
| `lib/clean-env.sh` | Keeps tokens away from the scripts |
| `lib/find-skill.sh` | Finds an installed skill by a word |
| `../agents/factory-*.md` | The tools and the skills of each agent |
