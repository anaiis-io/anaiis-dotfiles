// The deterministic core of the workflow module-run: the step order, the state file, and the done checks.
// module-run.js holds no order and no completion logic; it runs what `next` returns and records it with `mark`.
//
// CLI (run from the main checkout; every command takes the run flags, see parseArgs):
//   next [--dry] [--resume]   print the next step; auto-marks open gates and skipped steps. --dry lists the
//                             remaining steps and writes nothing. --resume drops failed records first (a new run).
//   mark --step <id> --rc <n> [--repair] [--tokens <n>] [--summary <text>]   record a step, then print the next step
//   seed --step <id> [--skip] --evidence <path>   record a step of a manual run as done (or skipped), no check
//   reset --step <id>          drop the record of one step
//   show                       print the state
//   export-cr --round <1|2>    write the open CodeRabbit threads as findings (the Codex shape) for the decide stage
//   wait-cr --round <1|2>      wait up to 9 minutes for the CodeRabbit review of HEAD; exit 1 when none came
// Every output is one JSON line that ends with seq (the state counter) and check (fnv of the line without check), so
// module-run.js can tell an output that an agent changed.
// Exit 0 ok, 1 a failed command, 2 a bad argument or a state file that does not parse or is newer.
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, realpathSync, renameSync, writeFileSync, appendFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

// A state file of an earlier version belongs to a run of an older step list.
export const STATE_VERSION = 5
// ~/.claude/workflows links to the dotfiles. The shell of each command expands the ~.
export const LIB = '~/.claude/workflows/lib'
export const CORE = 'node ' + LIB + '/run-state.mjs'
const DIR = dirname(dirname(realpathSync(fileURLToPath(import.meta.url))))
export const REVIEW = join(DIR, 'module-review.js')
// The agents that the workflow starts. Their definitions change a run like its code does.
export const AGENTS = ['runner', 'stage', 'build', 'decide', 'fix', 'repair', 'docs'].map((x) => '../agents/factory-' + x + '.md')
// The version of the workflow in <dir>: a hash of each file that runs, so an edit with no commit counts too, and the
// commit for a reader of the log. self: the id that module-run.js holds, see SELF there.
export function versionOf(dir = DIR) {
  const files = ['module-run.js', 'module-review.js', ...readdirSync(join(dir, 'lib')).filter((x) => /^[^.].*\.(mjs|sh|json)$/.test(x)).sort().map((x) => 'lib/' + x), ...AGENTS]
  const h = createHash('sha256')
  // A file that an update removed is a change like any other: the step that just ended must still be recorded.
  const text = (f) => { try { return readFileSync(join(dir, f), 'utf8') } catch { return null } }
  for (const f of files) h.update(f + '\0').update(text(f) ?? 'missing').update('\0')
  // A git hook sets GIT_DIR, and git prefers it to the folder.
  const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('GIT_')))
  const git = (...x) => { try { return execFileSync('git', ['-C', dir, ...x], { env, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim() } catch { return null } }
  const commit = git('log', '-1', '--format=%h', '--', '.', ...AGENTS) || 'no commit'
  return { hash: h.digest('hex').slice(0, 12), commit: commit + (git('status', '--porcelain', '--', '.', ...AGENTS) ? ' with uncommitted changes' : ''), missing: files.find((f) => text(f) === null), self: text('module-run.js')?.match(/^const SELF = '([0-9a-f]{8})'$/m)?.[1] }
}
// Why this run must not go on, or null. started: the version in the state file. now: the version on disk.
export function drift(started, now, self) {
  if (now.missing) return 'the workflow file ' + now.missing + ' is missing in ~/.claude/workflows'
  if (self && self !== now.self) return 'this session holds another version of module-run.js than ~/.claude/workflows; start the run again in a new session'
  if (started && started.hash !== now.hash) return `the workflow changed since this run started (${started.commit}, ${started.hash}; now ${now.commit}, ${now.hash}); put the old version back, or go on with the new one: approve ["update"]`
  return null
}
export const CONFIG = '.claude/factory.json'
// Each script step runs with the allow list of clean-env.sh: no token of the caller reaches git,
// gh, their hooks, or make. direnv exec loads .envrc again for the commands that need a token.
export const CLEAN = '/usr/bin/env -i PATH="$PATH" HOME="$HOME" TERM="${TERM:-dumb}" LANG="${LANG:-C}" TMPDIR="${TMPDIR:-/tmp}" ${CODEX_HOME:+CODEX_HOME="$CODEX_HOME"}'

// The Claude model and effort of each stage. Exact pinned IDs only, no family alias.
export const STAGE_MODELS = {
  script: { model: 'claude-haiku-5-5', effort: 'medium' },
  pm: { model: 'claude-sonnet-5-6', effort: 'medium' },
  brief: { model: 'claude-sonnet-5-6', effort: 'medium' },
  build: { model: 'claude-opus-5-6', effort: 'high' },
  repair: { model: 'claude-opus-5-6', effort: 'high' },
  decide: { model: 'claude-opus-5-6', effort: 'high' },
  fix: { model: 'claude-opus-5-6', effort: 'high' },
  docs: { model: 'claude-sonnet-5-6', effort: 'medium' },
}

const RE = {
  ticket: /^[A-Z]+-[1-9][0-9]*$/,
  slug: /^[0-9]{4}-[0-9]{2}-[0-9]{2}-[a-z0-9]+(-[a-z0-9]+)*$/,
  branch: /^claude-(feat|fix|refactor|chore|docs|test|hotfix|wip)\/[a-z0-9]+(-[a-z0-9]+)*$/,
  name: /^[a-z0-9]+(-[a-z0-9]+)*$/,
  sha: /^[0-9a-f]{7,40}$/,
  self: /^[0-9a-f]{8}$/,
  scope: /^[a-z0-9][a-z0-9._/-]*$/,
  type: /^(feat|fix|perf|build|chore|ci|docs|style|refactor|test|revert)$/,
  main: /^\/[A-Za-z0-9._/-]+$/,
}
// pr@<commit>: the approval of the PR names the commit that the owner read, so it cannot be given in advance.
const GATE = /^(merge|update|pr@[0-9a-f]{7,40})$/
const KEYS = ['main', 'tickets', 'slug', 'branch', 'project', 'parts', 'type', 'scope', 'prod', 'base', 'approve', 'dry', 'resume', 'repair', 'skip', 'step', 'rc', 'tokens', 'summary', 'evidence', 'round', 'self']

// The run flags, in the one form that every command line uses. Values hold only safe characters (checked below),
// so a command line needs no quoting.
export function flags(a) {
  return [
    '--main', a.main, '--tickets', a.tickets.join(','), '--slug', a.slug, '--branch', a.branch,
    ...(a.project ? ['--project', a.project] : []), ...(a.parts.length ? ['--parts', a.parts.join(',')] : []), '--type', a.type, '--scope', a.scope, '--prod', a.prod ? '1' : '0',
    ...(a.base ? ['--base', a.base] : []), ...(a.approve.length ? ['--approve', a.approve.join(',')] : []), ...(a.self ? ['--self', a.self] : []),
  ].join(' ')
}

export class UsageError extends Error {}

// The commands of one repo (.claude/factory.json, see README.md). Throws UsageError. The CLI reads the file from the base
// commit, so no commit of the run changes the commands that check, merge, or release it.
const PLACE = /<(project|part|parts|name|out)>/g
export function loadConfig(text, where = CONFIG) {
  const bad = (why) => { throw new UsageError(where + ': ' + why) }
  const c = json(text)
  if (!c || typeof c !== 'object' || Array.isArray(c)) bad(text == null ? 'no such file at the base commit; commit it to main first' : 'it is not a JSON object')
  const only = (o, keys, at) => { for (const k of Object.keys(o)) if (!keys.includes(k)) bad('unknown key ' + at + k) }
  only(c, ['build', 'test', 'preview', 'release', 'merge', 'ci', 'private', 'test_commits'], '')
  const r = c.release
  if (r !== undefined && (!r || typeof r !== 'object' || Array.isArray(r))) bad('release must be an object')
  if (r) only(r, ['before', 'deploy', 'check'], 'release.')
  const cmds = { build: c.build, test: c.test, preview: c.preview, 'release.before': r?.before, 'release.deploy': r?.deploy, 'release.check': r?.check }
  if (c.test === undefined) bad('test is missing')
  if (r && r.deploy === undefined) bad('release.deploy is missing')
  for (const [k, v] of Object.entries(cmds)) {
    if (v === undefined) continue
    if (typeof v !== 'string' || !v.trim() || /[\n']/.test(v)) bad(k + ' must be one line of shell with no single quote')
    // Only a live command gets <name> and <out>: gate.sh knows no ticket, and it writes the logs itself.
    const known = ['project', 'part', 'parts', ...(k === 'preview' || k === 'release.check' ? ['name', 'out'] : [])]
    const left = [...v.matchAll(/<([a-z]+)>/g)].find((m) => !known.includes(m[1]))
    if (left) bad(k + ' cannot use the placeholder ' + left[0])
  }
  if (c.merge !== undefined && !['merge', 'squash'].includes(c.merge)) bad('merge must be merge or squash')
  if (c.ci !== undefined && typeof c.ci !== 'boolean') bad('ci must be true or false')
  if (c.test_commits !== undefined && !['each', 'last'].includes(c.test_commits)) bad('test_commits must be each or last')
  if (c.private !== undefined && !(Array.isArray(c.private) && c.private.every((p) => typeof p === 'string' && /^[A-Za-z0-9._-]+(\/[A-Za-z0-9._-]+)*$/.test(p) && !p.split('/').some((x) => x === '.' || x === '..')))) bad('private must be a list of paths in the repo, with no . or ..')
  // A repo with one part needs no project and no part: no command asks for them.
  const all = Object.values(cmds).filter(Boolean).join(' ')
  return { merge: 'merge', ci: false, private: [], test_commits: 'each', ...c, project: all.includes('<project>'), parts: /<parts?>/.test(all) }
}

// argv: the words after the command. Returns the run args and the command options. Throws UsageError.
export function parseArgs(argv) {
  const o = {}
  for (let i = 0; i < argv.length; i++) {
    const k = argv[i]
    if (!/^--[a-z]+$/.test(k)) throw new UsageError('unknown argument ' + k)
    const key = k.slice(2)
    if (!KEYS.includes(key)) throw new UsageError('unknown argument ' + k)
    if (['dry', 'resume', 'repair', 'skip'].includes(key)) o[key] = true
    else if (i + 1 < argv.length) o[key] = argv[++i]
    else throw new UsageError(k + ' needs a value')
  }
  const list = (v) => (v ? v.split(',') : [])
  const a = {
    main: o.main, tickets: list(o.tickets), slug: o.slug, branch: o.branch, project: o.project, parts: list(o.parts),
    type: o.type, scope: o.scope, prod: o.prod === undefined ? undefined : o.prod !== '0', base: o.base, approve: list(o.approve), self: o.self,
  }
  const bad = (what) => { throw new UsageError('bad or missing --' + what) }
  if (!RE.main.test(a.main ?? '')) bad('main')
  if (!a.tickets.length || !a.tickets.every((t) => RE.ticket.test(t))) bad('tickets')
  if (!RE.slug.test(a.slug ?? '')) bad('slug')
  if (!RE.branch.test(a.branch ?? '')) bad('branch')
  if (a.project !== undefined && !RE.name.test(a.project)) bad('project')
  if (!a.parts.every((w) => RE.name.test(w))) bad('parts')
  if (!RE.type.test(a.type ?? '')) bad('type')
  if (!RE.scope.test(a.scope ?? '')) bad('scope')
  if (!['0', '1', undefined].includes(o.prod)) bad('prod')
  if (a.base !== undefined && !RE.sha.test(a.base)) bad('base')
  if (!a.approve.every((g) => GATE.test(g))) bad('approve')
  if (a.self !== undefined && !RE.self.test(a.self)) bad('self')
  const opts = { cmd: undefined, dry: !!o.dry, resume: !!o.resume, repair: !!o.repair, skip: !!o.skip, step: o.step, evidence: o.evidence, summary: o.summary }
  if (o.rc !== undefined) { if (!/^[0-9]+$/.test(o.rc)) bad('rc'); opts.rc = Number(o.rc) }
  if (o.tokens !== undefined) { if (!/^[0-9]+$/.test(o.tokens)) bad('tokens'); opts.tokens = Number(o.tokens) }
  if (o.round !== undefined) { if (!['1', '2'].includes(o.round)) bad('round'); opts.round = Number(o.round) }
  if (o.evidence !== undefined && !/^[A-Za-z0-9._/-]+$/.test(o.evidence)) bad('evidence')
  return { a, opts }
}

// The paths of a run, relative to the main checkout.
export function paths(a) {
  const t = a.tickets[0], l = t.toLowerCase(), task = 'tasks/' + a.slug, logs = task + '/logs/' + t
  return {
    logs, state: task + '/runs/' + a.branch + '/state.json', brief: task + '/brief-' + l + '.md',
    review: task + '/review-' + l + '.md', crReview: (r) => task + '/review-' + l + '-cr' + r + '.md',
    findings: (r) => logs + '/cr' + r + '/findings.json', verdicts: (r) => logs + (r ? '/cr' + r : '/review') + '/verdicts.json', out: (n) => logs + '/' + n + '.out',
    local: logs + '/local/findings.json', localVerdicts: logs + '/local/verdicts.json', runlog: logs + '/run.md', stages: logs + '/stages.md', prTitle: logs + '/pr-title.txt', prBody: logs + '/pr-body.md',
  }
}

// $1 gate output text; want {head} (the last commit line is HEAD) or {commits} (one line per commit, in order).
export function gatePass(text, want) {
  if (!text) return false
  const lines = text.trim().split('\n')
  if (lines.at(-1) !== 'PASS') return false
  const shas = lines.filter((x) => /^[0-9a-f]{7,40} /.test(x)).map((x) => x.split(' ')[0])
  if (want.commits) return shas.length === want.commits.length && shas.every((s, i) => want.commits[i].startsWith(s))
  return shas.length > 0 && !!want.head && want.head.startsWith(shas.at(-1))
}

// A shell test: the checkout is main, has no change, and holds the merge commit of the PR of branch B.
export const onMergedMain = (B) => `[ "$(git branch --show-current)" = main ] && [ -z "$(git status --porcelain)" ] && git merge-base --is-ancestor "$(gh pr view ${B} --json mergeCommit --jq .mergeCommit.oid)" HEAD`
// The exact bot login: GraphQL gives "coderabbitai", REST "coderabbitai[bot]". A prefix match would accept a lookalike.
const isCr = (login) => /^coderabbitai(\[bot\])?$/.test(login ?? '')
const json = (text) => { try { return JSON.parse(text) } catch { return null } }
// FNV-1a 32-bit over the UTF-16 code units, as 8 hex digits. module-run.js holds a copy; its test signs with this one.
export const fnv = (text) => { let h = 0x811c9dc5; for (let i = 0; i < text.length; i++) h = Math.imul(h ^ text.charCodeAt(i), 16777619) >>> 0; return h.toString(16).padStart(8, '0') }
export const signed = (result, seq) => { const o = { ...result, seq }; return { ...o, check: fnv(JSON.stringify(o)) } }

const LENSES = ['code', 'security', 'reuse', 'simplify', 'efficiency', 'altitude']
const VERDICTS = ['fix', 'ticket', 'decline', 'ask']
const listOf = (text, key) => { const x = json(text)?.[key]; return Array.isArray(x) ? x : null }
// The decision on a round of findings holds only when each finding has exactly one verdict with a reason. An
// extra id is allowed only for an issue that the decider found itself (CL-<n>). texts: the findings files.
export function decided(texts, verdicts) {
  const lists = texts.map((t) => listOf(t, 'findings')), v = listOf(verdicts, 'verdicts')
  if (!v || lists.some((x) => !x)) return false
  const want = lists.flat().map((x) => x.id), got = v.map((x) => x?.id)
  return new Set(want).size === want.length && new Set(got).size === got.length && want.every((id) => got.includes(id))
    && v.every((x) => (want.includes(x.id) || /^CL-[1-9][0-9]*$/.test(x.id ?? '')) && VERDICTS.includes(x.verdict) && typeof x.reason === 'string' && x.reason.trim() !== '')
}
// Nothing to fix: the verdicts parse and none is "fix". A missing or broken file is not "nothing".
const toFix = (text) => (listOf(text, 'verdicts') ?? []).filter((x) => x?.verdict === 'fix').map((x) => x.id)
const noFix = (text) => { const v = listOf(text, 'verdicts'); return !!v && v.every((x) => x?.verdict !== 'fix') }
// No finding: only a findings file that parses and is empty means nothing to fix or reply to.
const empty = (text) => listOf(text, 'findings')?.length === 0
// The commits that wait for the fold: each one corrects another commit of the branch.
const corrections = (f) => f.commits.filter((c) => /^(fixup|squash|amend)! /.test(c.subject))
const UNFOLDED = 'a correction waits for the fold'

// The ordered steps. The list is the same for one ticket or several; only the args differ.
// Kinds: script (one exact command), claude (module-review stage), agent (a prompt of module-run.js), gate (human).
// done(f, st): the fact that proves the step. skip(f, st): the step has nothing to do. headBound: a gate
// command whose PASS holds only for the tree it ran on (the stale rule of next). repair: a FAIL gets a repair stage.
// gated: a push or the merge. <head> in its command is the commit that next checked (view), so a commit that another
// writer adds meanwhile does not leave with it. It sends only the tree of the last gate command that passed, and no unfolded correction
// (the gated rules of next). <tested> is the tree of that gate (view).
// perCommit: the gate before the PR. It tests each commit, or HEAD only (test_commits). Its PASS holds only for the commits
// it saw, so a new HEAD reruns it.
// recheck: a commit after the last gate sends the run back to the step `local`, so every check before the PR sees it.
// The same tree (only messages changed) goes back to the fold: CodeRabbit has read that code, and its reviews are few.
// live: a check of the preview; it is no suite run, so it proves no tree for a push. retry: how often a step that
// failed runs again with no repair. adopt: a step whose fact holds already (the session did it by hand) does not run.
export function steps(a) {
  const P = paths(a), B = a.branch, F = flags(a), c = a.cfg, W = [a.project, ...a.parts].filter(Boolean).map((x) => ' ' + x).join('')
  // Fills the placeholders. A command with <part> runs once for each part, in the order of --parts. Each one is a group
  // of its own, so an || in the command ends there; the braces put the whole chain under one redirect.
  const fill = (cmd, out = '') => {
    const one = (p) => cmd.replace(PLACE, (_, k) => ({ project: a.project, part: p, parts: a.parts.join(' '), name: a.tickets[0].toLowerCase(), out }[k]))
    return '{ ' + (cmd.includes('<part>') ? a.parts : ['']).map((p) => '( ' + one(p) + ' )').join(' && ') + '; }'
  }
  const gate = (n, head) => `bash ${LIB}/gate.sh ${head ? '--head ' : ''}${a.base} ${P.logs}/${n}${W} > ${P.out(n)} 2>&1`
  const atHead = (n) => (f) => gatePass(f.files[P.out(n)], { head: f.head })
  const has = (...ps) => (f) => ps.every((p) => f.files[p] != null)
  const lenses = LENSES.map((x) => `${P.logs}/review/${x}.json`)
  // Round 2 has nothing to review when round 1 pushed nothing: CodeRabbit makes no new review.
  // The push record decides, not HEAD: HEAD can match the cr1 record after a push of an unreviewed commit.
  const round = (r, n) => {
    const idle = (f, st) => r === 2 && st.steps['cr1-push']?.skipped === true
    const or = (g) => (f, st) => idle(f, st) || g(f, st)
    const none = (f) => empty(f.files[P.findings(r)])
    const quiet = (f) => noFix(f.files[P.verdicts(r)])
    return [
      // The run waits by itself: the PR is ready for review, and CodeRabbit starts on each push. Only the
      // summary comment that names HEAD counts: CodeRabbit posts it for a clean review and for one with findings. A
      // review object proves nothing, because its answer to a reply is an empty review too.
      { n, id: `cr${r}`, kind: 'script', cmd: `${CORE} wait-cr ${F} --round ${r}`, retry: 3, skip: idle, done: (f) => f.crCovered.includes(f.head) },
      { n: n + 1, id: `cr${r}-export`, kind: 'script', cmd: `${CORE} export-cr ${F} --round ${r}`, log: P.findings(r), skip: idle, done: has(P.findings(r)) },
      { n: n + 1, id: `cr${r}-decide`, kind: 'claude', stage: 'decide', inputs: [P.findings(r)], verdicts: P.verdicts(r), review: P.crReview(r), skip: or(none), done: (f) => decided([f.files[P.findings(r)]], f.files[P.verdicts(r)]) },
      { n: n + 1, id: `cr${r}-fix`, kind: 'claude', stage: 'fix', inputs: [P.findings(r)], verdicts: P.verdicts(r), ids: (f) => toFix(f.files[P.verdicts(r)]), review: P.crReview(r), skip: (f, st) => or(none)(f, st) || quiet(f) },
      { n: n + 1, id: `cr${r}-gate`, kind: 'script', cmd: gate(`cr${r}-gate`, true), log: P.out(`cr${r}-gate`), repair: true, headBound: true, skip: or((f) => f.head === f.upstream), done: atHead(`cr${r}-gate`) },
      { n: n + 1, id: `cr${r}-push`, kind: 'script', cmd: `git push origin <head>:refs/heads/${B}`, gated: true, skip: or((f) => f.head === f.upstream), done: (f) => f.upstream === f.head },
      { n: n + 1, id: `cr${r}-reply`, kind: 'agent', stage: 'pm', task: 'reply', round: r, inputs: [P.findings(r)], verdicts: P.verdicts(r), review: P.crReview(r), skip: or(none), done: (f) => !!f.unreplied && !(listOf(f.files[P.findings(r)], 'findings') ?? []).some((x) => f.unreplied.includes(x.comment_id)) },
    ]
  }
  return [
    // The branch can exist already: the session may have made it.
    { n: 1, id: 'setup', kind: 'script', cmd: `if git rev-parse --verify -q refs/heads/${B} > /dev/null; then git switch ${B}; else git switch --no-track -c ${B} ${a.base}; fi`, done: (f) => !!f.head && f.onBase },
    { n: 2, id: 'brief', kind: 'agent', stage: 'brief', task: 'brief', adopt: true, done: (f) => (f.files[P.brief] ?? '').split('\n').includes('Base: ' + a.base) },
    { n: 3, id: 'build', kind: 'claude', stage: 'build', done: (f) => f.commits.length > 0 },
    // One round: every lens, one decision, one fix. No gate before it: the build stage ran its tests, and the gate of
    // every commit comes after the last change.
    { n: 4, id: 'review', kind: 'script', cmd: `bash ${LIB}/codex-review.sh ${P.logs}/review ${P.brief} ${LENSES.join(' ')} > ${P.out('review')} 2>&1`, log: P.out('review'), done: has(...lenses) },
    { n: 5, id: 'decide', kind: 'claude', stage: 'decide', inputs: lenses, verdicts: P.verdicts(0), review: P.review, done: (f) => decided(lenses.map((p) => f.files[p]), f.files[P.verdicts(0)]) },
    { n: 5, id: 'fix', kind: 'claude', stage: 'fix', inputs: lenses, verdicts: P.verdicts(0), ids: (f) => toFix(f.files[P.verdicts(0)]), review: P.review, skip: (f) => noFix(f.files[P.verdicts(0)]) },
    // CodeRabbit reads the code before the PR too, after the fixes of the first round, so its findings make no commit on the PR.
    { n: 6, id: 'local', kind: 'script', cmd: `bash ${LIB}/coderabbit-review.sh ${a.base} ${P.local} > ${P.out('local')} 2>&1`, log: P.out('local'), retry: 2, done: has(P.local) },
    { n: 6, id: 'local-decide', kind: 'claude', stage: 'decide', inputs: [P.local], verdicts: P.localVerdicts, review: P.review, skip: (f) => empty(f.files[P.local]), done: (f) => decided([f.files[P.local]], f.files[P.localVerdicts]) },
    { n: 6, id: 'local-fix', kind: 'claude', stage: 'fix', inputs: [P.local], verdicts: P.localVerdicts, ids: (f) => toFix(f.files[P.localVerdicts]), review: P.review, skip: (f) => empty(f.files[P.local]) || noFix(f.files[P.localVerdicts]) },
    // Before the fold, so the docs commits pass the same gate as the code.
    { n: 7, id: 'docs', kind: 'agent', stage: 'docs', task: 'docs' },
    // The commits of the build stage stay; only a correction goes into its owner.
    { n: 8, id: 'fold', kind: 'script', cmd: `bash ${LIB}/fold.sh ${a.base} > ${P.out('fold')} 2>&1`, log: P.out('fold'), skip: (f) => !corrections(f).length, done: (f) => !corrections(f).length },
    // A repair is a correction too, so the fold runs again.
    { n: 9, id: 'final', kind: 'script', cmd: gate('final', c.test_commits === 'last'), log: P.out('final'), repair: true, headBound: true, perCommit: true, onRepair: ['fold'], done: (f) => gatePass(f.files[P.out('final')], c.test_commits === 'last' ? { head: f.head } : { commits: f.commits.map((x) => x.sha) }) },
    // After the gate, so a preview needs no second test run. Its output ends like the output of the gate (README.md).
    ...(c.preview ? [{ n: 10, id: 'e2e', kind: 'script', cmd: `${fill(c.preview, P.logs + '/e2e')} > ${P.out('e2e')} 2>&1`, log: P.out('e2e'), headBound: true, live: true, done: atHead('e2e') }] : []),
    { n: 11, id: 'pr-body', kind: 'agent', stage: 'pm', task: 'pr', done: has(P.prTitle, P.prBody) },
    // The owner reads the finished branch here, while a correction can still go into the commit that it corrects.
    { n: 12, id: 'owner', kind: 'gate', recheck: true, satisfied: (f) => !!f.head && a.approve.some((x) => x.startsWith('pr@') && f.head.startsWith(x.slice(3))),
      waits: (f) => `read git diff ${a.base}...${f.head.slice(0, 7)}, ${P.review}, ${P.out(c.preview ? 'e2e' : 'final')}, and ${P.prBody}; then approve ["pr@${f.head.slice(0, 7)}"], or commit the changes and start the run again` },
    // A plain push only: module-run never rewrites a pushed branch. The PR opens ready, so CodeRabbit starts.
    { n: 13, id: 'pr', kind: 'script', gated: true, recheck: true, cmd: `git push origin <head>:refs/heads/${B} && { gh pr view ${B} --json number > /dev/null 2>&1 || gh pr create --base main --head ${B} --title "$(head -1 ${P.prTitle})" --body-file ${P.prBody}; }`, done: (f) => f.pr?.state === 'OPEN' && f.upstream === f.head },
    ...round(1, 14),
    ...round(2, 16),
    { n: 18, id: 'merge', kind: 'gate', satisfied: () => a.approve.includes('merge') },
    // The post-merge test is gate.sh on main: clean_env keeps the tokens of .envrc away from the tests. ci: GitHub merges a
    // private repo of a free plan with red checks, so the step itself refuses unless each check of the PR passed.
    // The merge cannot be undone, and it deletes the branch. When a later part of the step fails, the next run sees the
    // merged PR and does only the rest.
    // The test is left out only when main holds the very tree that the last gate tested. A person can push and merge without
    // the run, so the head of the PR proves nothing.
    { n: 19, id: 'land', kind: 'script', gated: true, cmd: `{ { [ "$(gh pr view ${B} --json state --jq .state)" = MERGED ] || { ${c.ci ? `gh pr checks ${B} && ` : ''}gh pr merge ${B} --${c.merge} --match-head-commit <head> --delete-branch; }; } && git switch main && git pull --ff-only && if [ "$(git log -1 --format=%T)" = "<tested>" ]; then echo "land: main holds the files that the last gate tested, so no test runs"; else bash ${LIB}/gate.sh --head ${a.base} ${P.logs}/land-gate${W}; fi; } > ${P.out('land')} 2>&1`, log: P.out('land'), done: (f) => f.pr?.state === 'MERGED' },
    ...(a.prod && c.release ? [
      ...(c.release.before ? [{ n: 20, id: 'rollback', kind: 'script', cmd: `${fill(c.release.before)} > ${P.out('rollback')} 2>&1`, log: P.out('rollback'), done: has(P.out('rollback')) }] : []),
      // Production gets only a clean main that holds the merge of this PR, whatever the checkout is at resume.
      { n: 20, id: 'deploy', kind: 'script', cmd: `{ if ${onMergedMain(B)}; then ${fill(c.release.deploy)}; else echo "deploy: refused, the checkout is not a clean main that holds the merge of ${B}"; false; fi; } > ${P.out('deploy')} 2>&1`, log: P.out('deploy') },
      ...(c.release.check ? [{ n: 20, id: 'prod-e2e', kind: 'script', cmd: `${fill(c.release.check, P.logs + '/prod')} > ${P.out('prod')} 2>&1`, log: P.out('prod'), done: (f) => gatePass(f.files[P.out('prod')], { head: f.mainHead }) }] : []),
    ] : []),
    // Last, so the ticket closes on the live checks and not on the merge.
    { n: 21, id: 'close', kind: 'agent', stage: 'pm', task: 'close' },
  ]
}

const lastMarked = (st) => Object.entries(st.steps).reduce((m, [id, r]) => (r.seq > (m?.seq ?? -1) ? { id, seq: r.seq } : m), null)?.id
// The headBound step that passed last: its tree is the one that may leave the machine.
// A skipped gate ran nothing, so it proves no tree.
const lastGate = (st, a) => steps(a).filter((s) => s.headBound && !s.live && st.steps[s.id]?.status === 'done' && !st.steps[s.id].skipped).reduce((m, s) => (!m || st.steps[s.id].seq > st.steps[m.id].seq ? s : m), null)

// The next step. Returns {status: run|auto|waiting|failed|done, step, action}. run: action run or repair.
// auto: a gate that is open or a step with nothing to do; the CLI records it and asks again.
// again: the branch changed after its checks; the CLI drops the records from the step `from` on and asks again.
export function next(st, f, a) {
  const last = lastMarked(st)
  for (const s of steps(a)) {
    const r = st.steps[s.id]
    // A correction of the session after a failed step: the gate tests each commit, and a repo can refuse the title of a
    // correction. So the fold comes first. CodeRabbit does not read it here: it reads the PR.
    const unfolded = s.perCommit && st.steps.fold && corrections(f).length > 0
    if (r?.status === 'done') {
      // Stale: the last recorded step is a gate command, and the tree changed since (a commit outside the run).
      if (s.headBound && last === s.id && f.tree && r.tree && r.tree !== f.tree) return unfolded ? { status: 'again', step: s, from: 'fold', evidence: UNFOLDED } : { status: 'run', step: s, action: 'run', stale: true }
      continue
    }
    if (unfolded && !r?.stop) return { status: 'again', step: s, from: 'fold', evidence: UNFOLDED }
    // Skip first, so a gate with nothing to review (round 2 after a round 1 without a push) does not wait.
    if (!r && s.skip?.(f, st)) return { status: 'auto', step: s, evidence: 'skipped: nothing to do', skipped: true }
    if (!r && s.adopt && s.done(f, st)) return { status: 'auto', step: s, evidence: 'already there' }
    // Before the PR, a new commit (a change that the owner asked for) goes through each check and back to the owner.
    if (s.recheck && !f.head) return { status: 'failed', step: s, evidence: 'the branch ' + a.branch + ' does not exist' }
    // The owner too: a reset can run the checks again and leave the older approval.
    if (s.recheck && (corrections(f).length || [st.steps.final, st.steps.owner].some((x) => x && x.head !== f.head))) return { status: 'again', step: s, from: st.steps.final.tree === f.tree ? 'fold' : 'local', evidence: 'the branch changed after its checks' }
    if (s.kind === 'gate') return s.satisfied(f, st) ? { status: 'auto', step: s, evidence: 'gate open' } : { status: 'waiting', step: s, evidence: s.waits?.(f) }
    // Gated: a commit after the last gate reruns that gate before a push; before the merge it stops the run, since the
    // approval and the reviews were for the gated tree.
    const merged = s.id === 'land' && f.pr?.state === 'MERGED'
    if (s.gated && !merged && !f.head) return { status: 'failed', step: s, evidence: 'the branch ' + a.branch + ' does not exist' }
    if (s.gated && !merged && corrections(f).length) return { status: 'failed', step: s, evidence: 'a correction is not folded: ' + corrections(f)[0].subject }
    const g = s.gated && !merged && lastGate(st, a)
    // A per-commit gate also counts as moved when HEAD moved: commits that restore the tree were never gated.
    const moved = g && ((f.tree && st.steps[g.id].tree && st.steps[g.id].tree !== f.tree) || (g.perCommit && st.steps[g.id].head !== f.head))
    if (moved) {
      if (s.id === 'land') return { status: 'failed', step: s, evidence: 'the tree changed after the gate ' + g.id + '; review and approve it again' }
      return { status: 'run', step: g, action: 'run', stale: true }
    }
    if (r?.status === 'failed') {
      if (!r.stop && r.tries < (s.retry ?? 0)) return { status: 'run', step: s, action: 'run' }
      if (r.stop || !s.repair || r.tries >= 3) return { status: 'failed', step: s, evidence: r.evidence }
      return { status: 'run', step: s, action: (r.repaired ?? 0) < r.tries ? 'repair' : 'run' }
    }
    return { status: 'run', step: s, action: 'run' }
  }
  return { status: 'done' }
}

// Record a step. A done step marked again at the same HEAD does not change. Returns {state, changed}.
// res: {rc, at, evidence, repair, skipped, model, effort, tokens, summary}.
export function mark(st, id, f, a, res) {
  const s = steps(a).find((x) => x.id === id)
  if (!s) throw new UsageError('unknown step ' + id)
  const r = st.steps[id]
  if (res.repair) {
    if (r?.status !== 'failed' || !s.repair) throw new UsageError('no failed gate to repair at ' + id)
    st.steps[id] = { ...r, repaired: r.tries, ...(res.rc !== 0 ? { stop: true, evidence: res.evidence ?? r.evidence } : {}) }
    // A repair is a recorded change: the counter rises, so the orchestrator can see that the mark took.
    st.seq = (st.seq ?? 0) + 1
    // Only a repair that worked needs the fold again; a failed one stops at this gate.
    if (res.rc === 0) for (const x of s.onRepair ?? []) delete st.steps[x]
    return { state: st, changed: true }
  }
  // A human gate opens only on its own fact (an approval, a review); seed is the explicit manual record.
  if (s.kind === 'gate' && !res.seeded && !s.satisfied(f, st)) throw new UsageError('the gate ' + id + ' is not open')
  if (r?.status === 'done' && r.head === f.head) return { state: st, changed: false }
  const ok = res.rc === 0 && (res.seeded || !s.done || !!s.done(f, st))
  st.seq = (st.seq ?? 0) + 1
  st.steps[id] = {
    status: ok ? 'done' : 'failed', head: f.head, tree: f.tree, evidence: res.evidence ?? s.log ?? null, at: res.at, seq: st.seq,
    tries: (r?.tries ?? 0) + (ok ? 0 : 1), repaired: r?.repaired ?? 0,
    ...(res.skipped ? { skipped: true } : {}), ...(res.seeded ? { seeded: true } : {}),
    ...(res.model ? { model: res.model, effort: res.effort } : {}), ...(res.tokens !== undefined ? { tokens: res.tokens } : {}),
    ...(id === 'pr' && f.pr ? { pr: f.pr.number } : {}),
  }
  // The gate ran again on another tree, so the preview of the old one proves nothing. The rounds after the PR change the
  // tree too, but they make no new preview.
  if (ok && s.perCommit) for (const x of steps(a)) if (x.live && st.steps[x.id] && st.steps[x.id].tree !== f.tree) delete st.steps[x.id]
  return { state: st, changed: true }
}

// Parse a state file. Throws UsageError when it does not parse or has a newer schema.
export function loadState(text) {
  if (text == null) return { version: STATE_VERSION, seq: 0, args: null, steps: {} }
  const st = json(text)
  if (!st || typeof st !== 'object' || !Number.isInteger(st.version) || typeof st.steps !== 'object' || st.steps === null) throw new UsageError('the state file does not parse')
  if (st.version < STATE_VERSION) throw new UsageError('the state file has schema ' + st.version + ', from an older step list; finish that run with the core that started it')
  if (st.version > STATE_VERSION) throw new UsageError('the state file has schema ' + st.version + '; this core reads ' + STATE_VERSION)
  return st
}

// The step as the orchestrator sees it: the exact command lines and the model of its stage.
// f: the facts, for the ids that a fix stage must return.
export function view(s, action, a, f) {
  const base = `cd ${a.main} && ${CORE} mark ${flags(a)} --step ${s.id}`
  const stage = action === 'repair' ? 'repair' : s.kind === 'script' ? 'script' : s.stage
  const v = { n: s.n, id: s.id, kind: action === 'repair' ? 'claude' : s.kind, action, stage, ...STAGE_MODELS[stage] }
  if (s.kind === 'script' && action !== 'repair') {
    // A value that is not known stays a placeholder: no commit and no tree has that name.
    const cmd = [['<head>', f?.head], ['<tested>', f?.tested]].reduce((c, [k, v]) => (v ? c.replaceAll(k, v) : c), s.cmd)
    if (cmd.includes("'")) throw new Error('step ' + s.id + ': a command must hold no single quote (it runs inside bash -c \'...\')')
    return { ...v, cmd, run: `cd ${a.main} && ( ${CLEAN} bash -c '${cmd}' ); ${CORE} mark ${flags(a)} --step ${s.id} --rc $?` }
  }
  if (s.kind === 'gate') return v
  const P = paths(a), abs = (p) => a.main + '/' + p
  // What a Claude stage needs: module-review takes the brief, the review file, and its inputs as absolute paths.
  // pushed: a published commit is never rewritten, so a correction is then a normal commit.
  const ctx = { script: REVIEW, base: a.base, brief: abs(P.brief), logs: abs(P.logs), review: abs(s.review ?? P.review), pushed: !!f?.pushed, mark: base }
  if (action === 'repair') return { ...v, ...ctx, inputs: abs(P.out(s.id)), mark: base + ' --repair' }
  if (s.stage === 'build') return { ...v, ...ctx, inputs: `Build ${a.tickets.join(', ')} as the brief ${ctx.brief} says.` }
  return { ...v, ...ctx, task: s.task, round: s.round, inputs: s.inputs?.map(abs), verdicts: s.verdicts && abs(s.verdicts), ids: f && s.ids?.(f) }
}

// Facts from read-only checks. ex(cmd, args) returns stdout or null; read(path) returns text or null.
export function gatherFacts(a, st, ex, read) {
  const P = paths(a), B = a.branch
  const git = (...x) => ex('git', x)?.trim() || null
  const head = git('rev-parse', '--verify', '-q', 'refs/heads/' + B)
  const f = {
    head, tree: head && git('rev-parse', head + '^{tree}'), mainHead: git('rev-parse', '--verify', '-q', 'refs/heads/main'),
    commits: [], files: {}, onBase: false, pushed: false, upstream: null, pr: null, crCovered: [], unreplied: null,
    tested: st.steps[lastGate(st, a)?.id]?.tree,
  }
  // git keeps this ref after each push and fetch of this machine. It needs no network, so a stage before the fold knows
  // it too, and a lookup that fails cannot make a published branch look unpublished.
  f.pushed = !!git('rev-parse', '--verify', '-q', 'refs/remotes/origin/' + B)
  const base = st.args?.base ?? a.base
  if (head && base) {
    f.onBase = ex('git', ['merge-base', '--is-ancestor', base, head]) !== null
    const log = ex('git', ['log', '--reverse', '--format=%H %s', base + '..' + head]) ?? ''
    f.commits = log.split('\n').filter(Boolean).map((x) => ({ sha: x.slice(0, 40), subject: x.slice(41) }))
  }
  const watch = [P.brief, P.review, P.prTitle, P.prBody, P.findings(1), P.findings(2), P.local, P.localVerdicts, ...[0, 1, 2].map(P.verdicts),
    ...['e2e', 'final', 'cr1-gate', 'cr2-gate', 'rollback', 'prod'].map(P.out),
    ...LENSES.map((x) => `${P.logs}/review/${x}.json`)]
  for (const p of watch) f.files[p] = read(p)
  // The network facts only matter from the push on.
  if (st.steps.fold?.status === 'done' || st.steps.pr) {
    f.upstream = ex('git', ['ls-remote', 'origin', 'refs/heads/' + B])?.split('\t')[0] || null
    const pr = json(ex('gh', ['pr', 'view', String(st.steps.pr?.pr ?? B), '--json', 'number,state,isDraft,url,comments']))
    if (pr) {
      f.pr = { number: pr.number, state: pr.state, isDraft: pr.isDraft, url: pr.url }
      // The commit that the CodeRabbit summary comment says it reviewed. The JSON holds no nested braces.
      f.crCovered = (pr.comments ?? []).filter((c) => isCr(c.author?.login))
        .map((c) => json(c.body?.match(/final_review_risk_coverage:(\{[^}]*\})/)?.[1]))
        .filter((x) => x?.kind === 'reviewed' && typeof x.coveredCommitId === 'string').map((x) => x.coveredCommitId)
      const t = threads(ex, pr.number)
      // The comments with no reply. A reply step checks only the ones of its round: CodeRabbit can add new ones meanwhile.
      f.unreplied = t && t.filter((x) => x.open).map((x) => x.first.databaseId)
    }
  }
  return f
}

const THREADS = 'query($owner:String!,$name:String!,$n:Int!){repository(owner:$owner,name:$name){pullRequest(number:$n){reviewThreads(first:100){nodes{isResolved path line originalLine comments(first:50){nodes{databaseId author{login} body url}}}}}}}'
// The CodeRabbit review threads of a PR; open: no comment from anyone else yet (shortcut: the first 100 threads
// and 50 comments each; raise the limits with pagination if a PR ever has more).
export function threads(ex, n) {
  const out = json(ex('gh', ['api', 'graphql', '-f', 'query=' + THREADS, '-F', 'owner={owner}', '-F', 'name={repo}', '-F', 'n=' + n]))
  const nodes = out?.data?.repository?.pullRequest?.reviewThreads?.nodes
  if (!Array.isArray(nodes)) return null
  return nodes.filter((t) => isCr(t.comments.nodes[0]?.author?.login)).map((t) => {
    const c = t.comments.nodes
    return { path: t.path, line: t.line ?? t.originalLine, first: c[0], open: !c.some((x) => !isCr(x.author?.login)) }
  })
}

// Map CodeRabbit labels to the severity of the Codex schema.
// The label of the comment header (`</picture> Minor**`), not a word of the text: a Minor finding can name "critical".
export function severity(body) {
  const label = body.match(/<\/picture>\s*(Critical|Major|Minor|Trivial|Nitpick)\*\*/i)?.[1].toLowerCase()
  return { critical: 'critical', major: 'high', trivial: 'low', nitpick: 'low' }[label] ?? 'medium'
}

export function crFindings(list, round) {
  return {
    findings: list.filter((t) => t.open).map((t, i) => ({
      id: `CRR${round}-${i + 1}`, severity: severity(t.first.body), file: t.path, line: t.line ?? 0,
      scenario: t.first.body, suggested_fix: 'see the thread', comment_id: t.first.databaseId, url: t.first.url,
    })),
  }
}

// ---- CLI ----
// held.st: the state that the command loaded, for the seq of the output.
function cli(argv, held = {}) {
  const [cmd, ...rest] = argv
  if (!['next', 'mark', 'seed', 'reset', 'show', 'export-cr', 'wait-cr'].includes(cmd)) throw new UsageError('usage: run-state.mjs next|mark|seed|reset|show|export-cr|wait-cr <run flags>')
  const { a, opts } = parseArgs(rest)
  const root = a.main
  const P = paths(a)
  const abs = (p) => join(root, p)
  const read = (p) => (existsSync(abs(p)) ? readFileSync(abs(p), 'utf8') : null)
  const ex = (c, x) => { try { return execFileSync(c, x, { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], maxBuffer: 1 << 26 }) } catch { return null } }
  const st = loadState(read(P.state))
  held.st = st
  // A guard on the args: a run keeps its tickets, branch, and base; a later run may add approvals.
  if (st.args) {
    for (const k of ['tickets', 'project', 'parts']) if (JSON.stringify(st.args[k]) !== JSON.stringify(a[k])) throw new UsageError(`--${k} differs from the state file`)
    if (a.base && a.base !== st.args.base) throw new UsageError('--base differs from the state file (' + st.args.base + ')')
  }
  a.base = st.args?.base ?? a.base ?? ex('git', ['rev-parse', 'refs/heads/main'])?.trim()
  // The prod setting of the first run holds until a run gives --prod again.
  a.prod = a.prod ?? st.args?.prod ?? true
  if (!a.base) throw new UsageError('no base: give --base')
  // The base from the state file goes into command lines too, so it gets the same check as --base.
  if (!RE.sha.test(a.base)) throw new UsageError('bad base ' + JSON.stringify(a.base) + ' in the state file')
  a.cfg = loadConfig(ex('git', ['show', a.base + ':' + CONFIG]))
  for (const [k, given] of [['project', !!a.project], ['parts', a.parts.length > 0]]) if (a.cfg[k] !== given) throw new UsageError(`--${k} ${given ? 'is given, but no command of ' + CONFIG + ' uses it' : 'is missing; ' + CONFIG + ' uses it'}`)
  const now = () => new Date().toISOString()
  const version = versionOf()
  const save = () => {
    st.workflow ??= version
    st.args = { tickets: a.tickets, slug: a.slug, branch: a.branch, project: a.project, parts: a.parts, base: a.base, prod: a.prod }
    mkdirSync(dirname(abs(P.state)), { recursive: true })
    const tmp = abs(P.state) + '.tmp-' + process.pid
    writeFileSync(tmp, JSON.stringify(st, null, 4) + '\n')
    renameSync(tmp, abs(P.state))
  }
  const log = (id, r, extra = {}) => {
    mkdirSync(abs(P.logs), { recursive: true })
    if (!existsSync(abs(P.runlog))) writeFileSync(abs(P.runlog), '# module-run log\n\n| At | Step | Status | Head | Evidence |\n|---|---|---|---|---|\n')
    appendFileSync(abs(P.runlog), `| ${r.at} | ${id} | ${r.status}${r.skipped ? ' (skipped)' : ''}${extra.repair ? ' (repair)' : ''} | ${(r.head ?? '').slice(0, 7)} | ${r.evidence ?? ''} |\n`)
    if (!extra.model) return
    // One stages.md row per stage, with the model and effort that ran (Codex from its run header).
    const H = '| Step | Model | Effort | Codex | Output tokens | Seconds | Status | Summary |'
    if (!(read(P.stages) ?? '').includes(H)) appendFileSync(abs(P.stages), `\n## module-run stages\n\n${H}\n|---|---|---|---|---|---|---|---|\n`)
    const codexLog = { review: 'review/code.log' }[id]
    const hdr = codexLog ? read(P.logs + '/' + codexLog) ?? '' : ''
    const codex = codexLog ? `${hdr.match(/^model: (.+)$/m)?.[1] ?? '?'}/${hdr.match(/^reasoning effort: (.+)$/m)?.[1] ?? '?'}` : ''
    const prev = Object.entries(st.steps).filter(([k, x]) => k !== id && x.at).map(([, x]) => Date.parse(x.at)).sort().at(-1)
    const secs = prev ? Math.round((Date.parse(r.at) - prev) / 1000) : ''
    appendFileSync(abs(P.stages), `| ${id} | ${extra.model} | ${extra.effort} | ${codex} | ${extra.tokens ?? ''} | ${secs} | ${r.status} | ${(extra.summary ?? '').replace(/[|\n_]/g, ' ')} |\n`)
  }
  // Records open gates and skipped steps, then returns the first step that needs work.
  const advance = (dry) => {
    // The step that just ended is recorded; no further step starts on another version. The files are read again here, after
    // the facts: they can change while the core waits for the network.
    const stop = () => { const evidence = drift(st.workflow, versionOf(), a.self); return evidence && { status: 'failed', evidence } }
    if (dry) {
      const out = []
      const f = gatherFacts(a, st, ex, read), stopped = stop()
      if (stopped) return stopped
      for (const s of steps(a)) if (st.steps[s.id]?.status !== 'done') out.push(view(s, 'run', a))
      return { status: 'dry', base: a.base, head: f.head, remaining: out }
    }
    for (;;) {
      const f = gatherFacts(a, st, ex, read)
      const n = next(st, f, a), stopped = stop()
      if (stopped) return stopped
      if (n.status === 'again') {
        // The preview stays: when the gate passes on another tree, mark drops it.
        const all = steps(a), at = (id) => all.findIndex((s) => s.id === id)
        for (const s of all.slice(at(n.from), at(n.step.id) + 1)) if (!s.live) delete st.steps[s.id]
        save()
        log(n.from, { at: now(), status: 'again', head: f.head, evidence: n.evidence })
        continue
      }
      if (n.status !== 'auto') return { ...n, step: n.step && view(n.step, n.action, a, f) }
      mark(st, n.step.id, f, a, { rc: 0, at: now(), evidence: n.evidence, skipped: n.skipped, seeded: true })
      save()
      log(n.step.id, st.steps[n.step.id])
    }
  }
  if (cmd === 'show') return { state: st }
  if (cmd === 'next') {
    if (opts.dry) return advance(true)
    // The state holds the version from the first call on. Only the call that starts a run can take a new one: the flag stays in
    // the later commands of the run, and there it must not accept the next change.
    const fresh = !st.workflow, taken = opts.resume && a.approve.includes('update') && !fresh && st.workflow.hash !== version.hash && !drift(null, version, a.self)
    if (!taken && drift(st.workflow, version, a.self)) return advance(false)
    if (taken) st.workflow = version
    let dirty = fresh || taken || (!!st.args && st.args.prod !== a.prod)
    if (opts.resume) for (const [id, r] of Object.entries(st.steps)) if (r.status === 'failed') { delete st.steps[id]; dirty = true }
    // An explicit --prod and the dropped records must hold when the run then waits or a later mark reloads.
    if (dirty) save()
    if (fresh || taken) log('workflow', { at: now(), status: taken ? 'new version accepted' : 'version', head: version.commit, evidence: version.commit + ', ' + version.hash })
    return advance(false)
  }
  if (cmd === 'reset') {
    if (!opts.step) throw new UsageError('reset needs --step')
    delete st.steps[opts.step]
    save()
    return { reset: opts.step }
  }
  if (cmd === 'export-cr') {
    if (!opts.round) throw new UsageError('export-cr needs --round')
    const n = st.steps.pr?.pr
    const t = n && threads(ex, n)
    if (!t) { process.exitCode = 1; return { error: 'could not read the review threads of PR ' + n } }
    mkdirSync(dirname(abs(P.findings(opts.round))), { recursive: true })
    const out = crFindings(t, opts.round)
    writeFileSync(abs(P.findings(opts.round)), JSON.stringify(out, null, 4) + '\n')
    return { findings: out.findings.length, file: P.findings(opts.round) }
  }
  if (cmd === 'wait-cr') {
    if (!opts.round) throw new UsageError('wait-cr needs --round')
    const s = steps(a).find((x) => x.id === 'cr' + opts.round), end = Date.now() + 9 * 60e3
    // Under the 10-minute limit of one agent command; the step runs again up to its retry count.
    for (;;) {
      if (s.done(gatherFacts(a, st, ex, read), st)) return { reviewed: true }
      if (Date.now() >= end) { process.exitCode = 1; return { reviewed: false } }
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 20e3)
    }
  }
  // mark and seed
  if (!opts.step) throw new UsageError(cmd + ' needs --step')
  if (cmd === 'mark' && opts.rc === undefined) throw new UsageError('mark needs --rc')
  const f = gatherFacts(a, st, ex, read)
  const s = steps(a).find((x) => x.id === opts.step)
  const stage = opts.repair ? 'repair' : s?.kind === 'script' ? 'script' : s?.stage
  const res = cmd === 'seed'
    ? { rc: 0, at: now(), evidence: opts.evidence, seeded: true, skipped: opts.skip }
    : { rc: opts.rc, at: now(), evidence: opts.evidence, repair: opts.repair, ...STAGE_MODELS[stage], tokens: opts.tokens }
  // An agent copies the mark command. A wrong step name must not record a step that did not run.
  if (cmd === 'mark' && !opts.repair) {
    const all = steps(a), early = all.slice(0, all.findIndex((x) => x.id === opts.step)).find((x) => st.steps[x.id]?.status !== 'done')
    if (early) throw new UsageError(opts.step + ' cannot be recorded before ' + early.id)
  }
  const { changed } = mark(st, opts.step, f, a, res)
  if (changed) {
    save()
    // A repair row reports the repair: its exit and the head it left, not the failed gate record.
    const row = opts.repair ? { ...st.steps[opts.step], status: opts.rc === 0 ? 'repaired' : 'failed', head: f.head } : st.steps[opts.step]
    log(opts.step, { ...row, at: res.at }, { repair: opts.repair, model: res.model, effort: res.effort, tokens: opts.tokens, summary: opts.summary })
  }
  const marked = st.steps[opts.step]
  return { marked: { id: opts.step, ...marked, changed }, next: advance(false) }
}

// realpath: node keeps the link of ~/.claude/workflows in argv[1] and resolves it in import.meta.url.
if (process.argv[1] && existsSync(process.argv[1]) && fileURLToPath(import.meta.url) === realpathSync(process.argv[1])) {
  try {
    const held = {}
    const result = cli(process.argv.slice(2), held)
    console.log(JSON.stringify(signed(result, held.st?.seq ?? 0)))
  } catch (e) {
    if (!(e instanceof UsageError)) throw e
    console.error('run-state: ' + e.message)
    process.exit(2)
  }
}
