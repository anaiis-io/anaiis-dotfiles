// Unit tests of the module-run core. Each check has a planted failure: a case that must fail it.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, writeFileSync, existsSync, readdirSync, mkdirSync, rmSync, symlinkSync, cpSync, appendFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  STAGE_MODELS, steps, next, mark, loadState, parseArgs, gatePass, gatherFacts, crFindings, severity, view, decided, flags, paths, UsageError, STATE_VERSION, fnv, loadConfig, REVIEW, versionOf, drift, AGENTS,
} from '../claude/workflows/lib/run-state.mjs'

// A scratch directory that the test removes when it ends.
const scratch = (t, prefix) => {
  const dir = mkdtempSync(join(tmpdir(), prefix))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  return dir
}
const CORE = join(dirname(fileURLToPath(import.meta.url)), '../claude/workflows/lib/run-state.mjs')
const CFG = {
  build: 'make build SITE=<project> WORKER=<part>', test: 'make test SITE=<project> WORKER=<part>',
  preview: 'bash scripts/e2e.sh dev <project> <name> <out> <parts>',
  release: { before: 'direnv exec . cf <project>/<part> list', deploy: 'direnv exec . make deploy SITE=<project> WORKER=<part>', check: 'bash scripts/e2e.sh prod <project> - <out> <parts>' },
}
const load = (c) => loadConfig(JSON.stringify(c))
// A repo with one commit on main that holds the settings file.
const repoAt = (dir, cfg = CFG) => {
  const git = (...x) => execFileSync('git', ['-C', dir, '-c', 'user.name=t', '-c', 'user.email=t@example.com', ...x], { encoding: 'utf8', stdio: 'pipe' }).trim()
  git('init', '-q', '-b', 'main')
  mkdirSync(join(dir, '.claude'))
  writeFileSync(join(dir, '.claude/factory.json'), JSON.stringify(cfg))
  git('add', '.claude'); git('commit', '-q', '-m', 'base')
  return git
}
const A = (over = {}) => ({
  main: '/m', tickets: ['ABC-49'], slug: '2026-12-08-acme-site', branch: 'claude-fix/abc-49-x', project: 'acme',
  parts: ['web', 'api'], type: 'fix', scope: 'verify-live', prod: true, base: 'a351d2a', approve: [], cfg: load(CFG), ...over,
})
const F = (over = {}) => ({ head: 'abc1234'.padEnd(40, '0'), tree: 't1', mainHead: 'm1'.padEnd(40, '0'), commits: [], files: {}, onBase: true, upstream: null, pr: null, crCovered: [], unreplied: null, ...over })
const S = (steps = {}) => ({ version: STATE_VERSION, seq: Object.keys(steps).length, args: null, steps })
const done = (id, seq, over = {}) => ({ [id]: { status: 'done', head: F().head, tree: 't1', at: '2026-12-17T10:00:00.000Z', seq, tries: 0, repaired: 0, ...over } })
// Every step before `id` marked done, in order.
const upTo = (a, id) => { const st = S(); let i = 0; for (const s of steps(a)) { if (s.id === id) break; Object.assign(st.steps, done(s.id, ++i)) } st.seq = i; return st }

const ORDER = ['setup', 'brief', 'build', 'review', 'decide', 'fix', 'local', 'local-decide', 'local-fix', 'docs', 'fold', 'final', 'e2e', 'pr-body', 'owner', 'pr',
  ...[1, 2].flatMap((r) => ['', '-export', '-decide', '-fix', '-gate', '-push', '-reply'].map((x) => 'cr' + r + x)),
  'merge', 'land', 'rollback', 'deploy', 'prod-e2e', 'close']

test('the step order is the same for 1 and 3 tickets; prod false drops the production steps', () => {
  assert.deepEqual(steps(A()).map((s) => s.id), ORDER)
  const three = steps(A({ tickets: ['ABC-66', 'ABC-46', 'ABC-51'] }))
  assert.deepEqual(three.map((s) => s.id), ORDER)
  assert.deepEqual(three.map((s) => s.n), steps(A()).map((s) => s.n))
  assert.match(three.find((s) => s.id === 'review').cmd, /ABC-66/)
  assert.deepEqual(steps(A({ prod: false })).map((s) => s.id), ORDER.filter((x) => !['rollback', 'deploy', 'prod-e2e'].includes(x)))
  // Every step number of R-3 appears, in order.
  const ns = steps(A()).map((s) => s.n)
  assert.deepEqual([...new Set(ns)], Array.from({ length: 21 }, (_, i) => i + 1))
  assert.deepEqual(ns, [...ns].sort((x, y) => x - y))
  // Planted: a swapped order fails the check above.
  assert.notDeepEqual(['setup', 'build', 'brief'], ORDER.slice(0, 3))
})

test('next returns the first step that is not done', () => {
  assert.equal(next(S(), F({ head: null }), A()).step.id, 'setup')
  assert.equal(next(upTo(A(), 'final'), F(), A()).step.id, 'final')
  const all = S(); steps(A()).forEach((s, i) => Object.assign(all.steps, done(s.id, i + 1)))
  assert.equal(next(all, F(), A()).status, 'done')
})

test('a CodeRabbit round goes on only with a review of HEAD; merge needs the approval', () => {
  const a = A(), h = F().head
  for (const id of ['cr1', 'cr2']) {
    const marked = (f) => { const st = upTo(a, id); mark(st, id, f, a, { rc: 0, at: 'x' }); return st.steps[id].status }
    assert.equal(marked(F({ crCovered: [h] })), 'done', id)
    assert.equal(marked(F({ crCovered: ['e'.repeat(40)] })), 'failed', 'planted: a review of an older commit')
    assert.equal(marked(F()), 'failed', 'planted: no review')
  }
  const m = upTo(A(), 'merge')
  assert.equal(next(m, F(), A()).status, 'waiting')
  assert.equal(next(m, F(), A({ approve: ['merge'] })).status, 'auto')
})

test('the wait for CodeRabbit runs again up to 3 times, with no repair stage, then fails', () => {
  const st = upTo(A(), 'cr1'), at = (tries) => { st.steps.cr1 = { status: 'failed', tries, repaired: 0, seq: 50 }; const n = next(st, F(), A()); return [n.status, n.action] }
  assert.deepEqual([at(1), at(2)], [['run', 'run'], ['run', 'run']])
  assert.equal(at(3)[0], 'failed', 'planted: a wait with no end')
})

test('decided: one verdict with a reason for each finding, and no unknown id', () => {
  const found = (...ids) => JSON.stringify({ findings: ids.map((id) => ({ id })) })
  const v = (...xs) => JSON.stringify({ verdicts: xs.map(([id, verdict, reason = 'because']) => ({ id, verdict, reason })) })
  const texts = [found('CR-1'), found('SA-1')]
  assert.ok(decided(texts, v(['CR-1', 'decline'], ['SA-1', 'fix'], ['CL-1', 'fix'])))
  assert.ok(decided([found()], v()), 'no finding needs no verdict')
  for (const [why, x] of Object.entries({
    'a finding with no verdict': v(['CR-1', 'fix']),
    'two verdicts for one finding': v(['CR-1', 'fix'], ['CR-1', 'decline'], ['SA-1', 'fix']),
    'a verdict that does not exist': v(['CR-1', 'maybe'], ['SA-1', 'fix']),
    'an empty reason': v(['CR-1', 'decline', ' '], ['SA-1', 'fix']),
    'an id that no reviewer gave': v(['CR-1', 'fix'], ['SA-1', 'fix'], ['XX-9', 'fix']),
    'a broken file': '{"verdicts":',
  })) assert.ok(!decided(texts, x), 'planted: ' + why)
  assert.ok(!decided([found('CR-1', 'CR-1')], v(['CR-1', 'fix'])), 'planted: two findings with one id share a verdict')
  assert.ok(!decided([found('CR-1'), null], v(['CR-1', 'fix'])), 'planted: a findings file is missing')
})

test('the fixer runs only when a verdict is "fix"', () => {
  const a = A(), P = paths(a)
  for (const [id, round] of [['fix', 0], ['cr1-fix', 1], ['cr2-fix', 2]]) {
    const at = (text) => next(upTo(a, id), F({ files: { [P.findings(1)]: '{"findings":[{"id":"x"}]}', [P.findings(2)]: '{"findings":[{"id":"x"}]}', [P.verdicts(round)]: text } }), a)
    assert.equal(at('{"verdicts":[{"id":"x","verdict":"decline","reason":"r"}]}').status, 'auto', id)
    assert.equal(at('{"verdicts":[{"id":"x","verdict":"fix","reason":"r"}]}').status, 'run', 'planted: an accepted finding is not skipped')
    assert.deepEqual(view(steps(a).find((s) => s.id === id), 'run', a, F({ files: { [P.verdicts(round)]: '{"verdicts":[{"id":"x","verdict":"fix"},{"id":"y","verdict":"ask"}]}' } })).ids, ['x'], id + ' names the ids to fix')
    assert.equal(at('{"verdicts":').status, 'run', 'planted: a broken verdicts file is not "nothing to fix"')
    assert.equal(at(undefined).status, 'run', 'planted: a missing verdicts file')
  }
})

test('the mark of a decide step fails while a finding has no verdict', () => {
  const a = A(), P = paths(a), files = Object.fromEntries(steps(a).find((s) => s.id === 'decide').inputs.map((p, i) => [p, JSON.stringify({ findings: i ? [] : [{ id: 'CR-1' }] })]))
  const marked = (verdicts) => { const st = upTo(a, 'decide'); mark(st, 'decide', F({ files: { ...files, [P.verdicts(0)]: verdicts } }), a, { rc: 0, at: 'x' }); return st.steps.decide.status }
  assert.equal(marked('{"verdicts":[{"id":"CR-1","verdict":"ticket","reason":"r"}]}'), 'done')
  assert.equal(marked('{"verdicts":[]}'), 'failed', 'planted: a finding is passed over in silence')
})

test('a reply step checks the comments of its own round only', () => {
  const a = A(), P = paths(a), s = steps(a).find((x) => x.id === 'cr1-reply'), files = { [P.findings(1)]: '{"findings":[{"id":"CRR1-1","comment_id":5}]}' }
  assert.ok(s.done(F({ files, unreplied: [9] })), 'a new finding of the next round does not count')
  assert.ok(!s.done(F({ files, unreplied: [5, 9] })), 'planted: a finding of this round with no reply')
  assert.ok(!s.done(F({ files, unreplied: null })), 'planted: the threads could not be read')
})

test('a brief that is there already is not written again', () => {
  const a = A(), P = paths(a), st = upTo(a, 'brief')
  const n = next(st, F({ files: { [P.brief]: 'x\nBase: a351d2a\ny' } }), a)
  assert.deepEqual([n.status, n.step.id, n.evidence], ['auto', 'brief', 'already there'])
  assert.equal(next(st, F({ files: { [P.brief]: 'x\nBase: 0000000\n' } }), a).status, 'run', 'planted: the brief of another base')
  assert.equal(next(upTo(a, 'build'), F({ commits: [{ sha: 'c', subject: 's' }] }), a).status, 'run', 'planted: a build is never taken as done')
})

test('stale rule: only the last recorded gate step reruns when the tree changed', () => {
  const st = upTo(A(), 'e2e') // final is the last marked
  assert.equal(next(st, F({ tree: 't2' }), A()).step.id, 'final')
  assert.equal(next(st, F({ tree: 't2' }), A()).stale, true)
  assert.equal(next(st, F(), A()).step.id, 'e2e', 'same tree: no rerun')
  assert.equal(next(upTo(A(), 'final'), F({ tree: 't2' }), A()).step.id, 'final', 'fold last, not a gate step')
})

test('gated rule: a push or the merge sends only the tree of the last gate that passed', () => {
  const a = A()
  const pr = upTo(a, 'pr') // pr-body is the last marked, after final and the preview check
  assert.deepEqual([next(pr, F({ tree: 't2' }), a).step.id, next(pr, F({ tree: 't2' }), a).stale], ['final', true], 'planted: a commit after the gate; the preview check proves no tree')
  assert.equal(next(pr, F(), a).step.id, 'pr', 'same tree: push')
  const push = upTo(a, 'cr1-push')
  push.steps['cr1-gate'].tree = 't3'
  assert.equal(next(push, F({ tree: 't3', upstream: 'old' }), a).step.id, 'cr1-push', 'the tree of the CodeRabbit gate is pushed')
  assert.equal(next(push, F({ tree: 't2', upstream: 'old' }), a).step.id, 'cr1-gate')
  const land = upTo(a, 'land')
  assert.equal(next(land, F(), A({ approve: ['merge'] })).step.id, 'land')
  const changed = next(land, F({ tree: 't2' }), A({ approve: ['merge'] }))
  assert.deepEqual([changed.status, changed.step.id], ['failed', 'land'], 'planted: a commit after the approval')
  // An outside push that local and upstream share skips cr2-gate; the skip proves no tree.
  const skipped = upTo(a, 'land')
  skipped.steps['cr2-gate'] = { ...skipped.steps['cr2-gate'], tree: 't9', skipped: true }
  const outside = next(skipped, F({ tree: 't9' }), A({ approve: ['merge'] }))
  assert.deepEqual([outside.status, outside.step.id], ['failed', 'land'], 'planted: a skipped gate counted as a pass')
  assert.match(steps(a).find((s) => s.id === 'land').cmd, /gh pr merge claude-fix\/abc-49-x --merge --match-head-commit <head> /, 'the merge is bound to the head that next checked')
  // The post-merge test runs through gate.sh (clean_env), never make under direnv exec.
  const landCmd = steps(a).find((s) => s.id === 'land').cmd
  assert.match(landCmd, / git pull --ff-only && if .+; else bash ~\/\.claude\/workflows\/lib\/gate\.sh --head a351d2a tasks\/\S+\/land-gate acme web api; fi; \}/, 'the post-merge test is the clean-env gate on main')
  assert.doesNotMatch(landCmd, /direnv|make test/, 'planted: make test with the .envrc token')
})

test('a push after the per-commit gate reruns it when HEAD moved, even on the same tree', () => {
  const a = A(), pr = upTo(a, 'pr') // the gate ran at F().head
  const push = next(upTo(a, 'cr1-push'), F({ head: 'd3'.padEnd(40, '0'), upstream: 'old' }), a) // D2 and D3 restore the gated tree t1
  assert.equal(push.step.id, 'cr1-push', 'the gate of a round tests HEAD only, so the same tree is enough')
  const moved = next(pr, F({ head: 'd3'.padEnd(40, '0') }), a)
  assert.deepEqual([moved.status, moved.from], ['again', 'fold'], 'planted: commits that restore the tree pass ungated, or cost a review')
  assert.equal(next(pr, F(), a).step.id, 'pr', 'same head: push')
})

test('a failed gate gets a repair, at most two, then fails; other failed steps stop', () => {
  const st = upTo(A(), 'final')
  st.steps.final = { status: 'failed', tries: 1, repaired: 0, seq: 90 }
  assert.deepEqual([next(st, F(), A()).step.id, next(st, F(), A()).action], ['final', 'repair'])
  st.steps.final.repaired = 1
  assert.equal(next(st, F(), A()).action, 'run')
  st.steps.final = { status: 'failed', tries: 3, repaired: 2, seq: 90 }
  assert.equal(next(st, F(), A()).status, 'failed')
  const r = upTo(A(), 'fold')
  r.steps.fold = { status: 'failed', tries: 1, seq: 20 }
  assert.equal(next(r, F(), A()).status, 'failed')
})

test('skips: no CodeRabbit findings, nothing unpushed', () => {
  const a = A(), P = paths(a)
  const st = upTo(a, 'cr1-decide')
  assert.equal(next(st, F({ files: { [P.findings(1)]: '{"findings":[]}' } }), a).status, 'auto')
  assert.equal(next(st, F({ files: { [P.findings(1)]: '{"findings":[{"id":"x"}]}' } }), a).status, 'run', 'planted: a finding is not skipped')
  // Only a findings file that parses and is empty skips the decision; a missing or broken file does not.
  assert.equal(next(st, F(), a).status, 'run', 'planted: a missing findings file')
  assert.equal(next(st, F({ files: { [P.findings(1)]: '{"findings":' } }), a).status, 'run', 'planted: a broken findings file')
  assert.equal(next(st, F({ files: { [P.findings(1)]: '{"other":[]}' } }), a).status, 'run', 'planted: no findings array')
  // An empty findings file also skips the reply; no agent runs to reply to nothing.
  const reply = upTo(a, 'cr1-reply')
  assert.equal(next(reply, F({ files: { [P.findings(1)]: '{"findings":[]}' } }), a).status, 'auto')
  assert.equal(next(reply, F({ files: { [P.findings(1)]: '{"findings":[{"id":"x"}]}' } }), a).status, 'run', 'planted: a finding gets its reply')
  const g = upTo(a, 'cr1-gate')
  assert.equal(next(g, F({ upstream: F().head }), a).status, 'auto')
  assert.equal(next(g, F({ upstream: 'other' }), a).status, 'run')
})

test('mark records status, head, evidence, at; a second mark at the same head changes nothing', () => {
  const a = A(), P = paths(a)
  const st = upTo(a, 'cr1-gate')
  const f = F({ files: { [P.out('cr1-gate')]: 'abc1234 web=0 api=0 secs=9\nPASS\n' } })
  const r1 = mark(st, 'cr1-gate', f, a, { rc: 0, at: '2026-12-17T13:00:00.000Z' })
  assert.equal(r1.changed, true)
  assert.deepEqual([st.steps['cr1-gate'].status, st.steps['cr1-gate'].head, st.steps['cr1-gate'].evidence, st.steps['cr1-gate'].at], ['done', f.head, P.out('cr1-gate'), '2026-12-17T13:00:00.000Z'])
  const seq = st.seq
  assert.equal(mark(st, 'cr1-gate', f, a, { rc: 0, at: 'later' }).changed, false)
  assert.equal(st.seq, seq)
  assert.equal(st.steps['cr1-gate'].at, '2026-12-17T13:00:00.000Z')
  assert.equal(mark(st, 'cr1-gate', F({ head: 'h2'.padEnd(40, '0'), files: f.files }), a, { rc: 0, at: 'x' }).changed, true, 'planted: another head is a change')
})

test('a plain mark does not record the closed merge gate', () => {
  for (const id of ['merge']) assert.throws(() => mark(upTo(A(), id), id, F(), A(), { rc: 0, at: 'x' }), /not open/, 'planted: mark --step ' + id + ' --rc 0')
  const m = upTo(A(), 'merge')
  mark(m, 'merge', F(), A({ approve: ['merge'] }), { rc: 0, at: 'x' })
  assert.equal(m.steps.merge.status, 'done')
  const s = upTo(A(), 'merge')
  mark(s, 'merge', F(), A(), { rc: 0, at: 'x', seeded: true })
  assert.equal(s.steps.merge.status, 'done', 'seed stays the manual record')
})

test('mark checks the fact; a step whose fact is false fails', () => {
  const a = A(), P = paths(a)
  const st = upTo(a, 'cr1-gate')
  mark(st, 'cr1-gate', F({ files: { [P.out('cr1-gate')]: 'abc1234 web=1 api=0\nFAIL\n' } }), a, { rc: 0, at: 'x' })
  assert.equal(st.steps['cr1-gate'].status, 'failed')
  assert.equal(st.steps['cr1-gate'].tries, 1)
  mark(st, 'cr1-gate', F(), a, { rc: 0, at: 'x', repair: true })
  assert.equal(st.steps['cr1-gate'].repaired, 1)
  assert.throws(() => mark(st, 'nope', F(), a, { rc: 0 }), UsageError)
})

test('the fold runs only for a correction, and no push or merge sends one', () => {
  const a = A(), c = (...subjects) => ({ commits: subjects.map((subject, i) => ({ sha: String(i).repeat(40), subject })) })
  const plain = F(c('feat(a): fixup! is a word here', 'fix(b): b')), open = F(c('feat(a): a', 'fixup! feat(a): a'))
  const st = upTo(a, 'fold')
  assert.deepEqual([next(st, plain, a).status, next(st, plain, a).skipped], ['auto', true], 'nothing to fold')
  for (const kind of ['fixup', 'squash', 'amend']) assert.equal(next(st, F(c('feat(a): a', kind + '! feat(a): a')), a).step.id, 'fold')
  assert.equal(next(st, open, a).status, 'run')
  mark(st, 'fold', open, a, { rc: 0, at: 'x' })
  assert.equal(st.steps.fold.status, 'failed', 'planted: exit 0 with a correction left')
  assert.equal(next(st, open, a).status, 'failed', 'no repair stage and no second try')
  const ok = upTo(a, 'fold')
  mark(ok, 'fold', plain, a, { rc: 0, at: 'x' })
  assert.equal(ok.steps.fold.status, 'done')
  assert.equal(next(upTo(a, 'pr'), open, a).status, 'again', 'planted: the PR sends a correction')
  for (const id of ['cr1-push', 'land']) {
    const ap = A({ approve: ['merge'] }), at = upTo(ap, id), more = { upstream: 'e'.repeat(40) }
    assert.match(next(at, { ...open, ...more }, ap).evidence, /not folded: fixup! feat\(a\): a/, 'planted: ' + id + ' sends a correction')
    assert.equal(next(at, { ...plain, ...more }, ap).status, 'run', id)
  }
})

test('a correction after a failed step is folded before the gate of every commit', () => {
  const a = A(), open = { commits: [{ sha: 'a'.repeat(40), subject: 'feat(a): a' }, { sha: 'b'.repeat(40), subject: 'fixup! feat(a): a' }] }
  const to = (st, x) => { const n = next(st, F(x), a); return [n.status, n.step.id, n.from] }
  // The preview failed, its record is dropped at the resume, and the session committed a correction.
  assert.deepEqual(to(upTo(a, 'e2e'), { ...open, tree: 't2' }), ['again', 'final', 'fold'], 'planted: the gate tests a fixup! commit, and a repo that checks its titles refuses it')
  // The gate itself failed, and its record is dropped at the resume.
  assert.deepEqual(to(upTo(a, 'final'), open), ['again', 'final', 'fold'], 'planted: the same after a failed gate')
  assert.deepEqual(to(upTo(a, 'e2e'), { tree: 't2' }), ['run', 'final', undefined], 'a normal commit needs no fold')
  const stopped = upTo(a, 'final')
  stopped.steps.final = { status: 'failed', stop: true, tries: 1, repaired: 1, seq: 40 }
  assert.equal(to(stopped, open)[0], 'failed', 'planted: a failed repair starts the fold again')
  assert.equal(to(upTo(a, 'fold'), open)[0], 'run', 'the fold itself runs once')
})

test('a Claude stage learns whether the branch is published', () => {
  const a = A(), step = (id) => steps(a).find((s) => s.id === id), up = F({ pushed: true })
  assert.deepEqual([view(step('fix'), 'run', a, F()).pushed, view(step('final'), 'repair', a, F()).pushed], [false, false])
  assert.deepEqual([view(step('cr1-fix'), 'run', a, up).pushed, view(step('cr1-gate'), 'repair', a, up).pushed], [true, true], 'planted: a fixup! commit on a published branch')
  // No step has run and the network is down: only the ref of git answers. The stage before the fold gets the same fact.
  const facts = (ref) => gatherFacts(a, S(), (c, x) => (c === 'git' && x[0] === 'rev-parse' && (x.at(-1) !== 'refs/remotes/origin/' + a.branch || ref) ? 'a'.repeat(40) + '\n' : null), () => null)
  assert.deepEqual([facts(true).pushed, facts(false).pushed], [true, false], 'planted: a published branch with no answer from origin')
  assert.equal(view(step('fix'), 'run', a, facts(true)).pushed, true)
})

test('a repair of the final gate drops the fold record; a failed repair stops', () => {
  const a = A()
  const st = upTo(a, 'final')
  st.steps.final = { status: 'failed', tries: 1, repaired: 0, seq: 40 }
  mark(st, 'final', F(), a, { rc: 0, repair: true })
  assert.equal(st.steps.fold, undefined)
  assert.equal(next(st, F({ commits: [{ sha: 'a'.repeat(40), subject: 'fixup! feat(a): a' }] }), a).step.id, 'fold')
  const g = upTo(a, 'cr1-gate')
  g.steps['cr1-gate'] = { status: 'failed', tries: 1, repaired: 0, seq: 9 }
  mark(g, 'cr1-gate', F(), a, { rc: 1, repair: true })
  assert.equal(next(g, F(), a).status, 'failed')
  const fin = upTo(a, 'final')
  fin.steps.final = { status: 'failed', tries: 1, repaired: 0, seq: 40 }
  mark(fin, 'final', F(), a, { rc: 1, repair: true })
  assert.deepEqual([next(fin, F(), a).status, next(fin, F(), a).step.id], ['failed', 'final'], 'planted: a failed repair of final')
  assert.ok(fin.steps.fold, 'a failed repair keeps the fold record')
})

test('a repair raises the state counter, not the seq of the record', () => {
  const a = A(), st = upTo(a, 'cr1-gate')
  st.steps['cr1-gate'] = { status: 'failed', tries: 1, repaired: 0, seq: 9 }
  const before = st.seq
  mark(st, 'cr1-gate', F(), a, { rc: 0, repair: true })
  assert.equal(st.seq, before + 1, 'planted: a repair that does not raise seq')
  assert.equal(st.steps['cr1-gate'].seq, 9)
})

test('every CLI output ends with seq and an FNV-1a check of the rest', (t) => {
  assert.deepEqual(['', 'a', 'foobar'].map(fnv), ['811c9dc5', 'e40c292c', 'bf9cf968'])
  const dir = scratch(t, 'run-state-check-')
  const git = repoAt(dir)
  const a = A({ main: dir, base: undefined })
  const seqs = {}
  for (const cmd of [['next', '--dry'], ['next'], ['show'], ['seed', '--step', 'brief', '--evidence', 'x.md'], ['reset', '--step', 'brief']]) {
    const r = spawnSync('node', [CORE, ...cmd, ...flags(a).split(' ')], { encoding: 'utf8' })
    assert.equal(r.status, 0, r.stderr)
    const o = JSON.parse(r.stdout)
    seqs[cmd[0]] = o.seq
    assert.deepEqual(Object.keys(o).slice(-2), ['seq', 'check'], cmd[0])
    const { check, ...rest } = o
    assert.equal(check, fnv(JSON.stringify(rest)), cmd.join(' '))
    assert.ok(Number.isInteger(o.seq), cmd[0])
  }
  // Seq is the state counter, so the seed raises it.
  assert.deepEqual([seqs.show, seqs.seed], [0, 1], 'planted: a constant seq')
})

test('gate logs pass only at HEAD or for every commit', () => {
  const h = 'abc1234'.padEnd(40, 'f')
  assert.ok(gatePass('abc1234 web=0 api=0 secs=3\nPASS\n', { head: h }))
  assert.ok(!gatePass('abc1234 web=0\nPASS', { head: 'ffff'.padEnd(40, '0') }), 'planted: another head')
  assert.ok(!gatePass('abc1234 web=0\nshell: FAIL x.sh\nFAIL', { head: h }), 'planted: FAIL')
  assert.ok(!gatePass(null, { head: h }))
  const c = ['aaaaaaa'.padEnd(40, '1'), 'bbbbbbb'.padEnd(40, '2')]
  assert.ok(gatePass('aaaaaaa web=0\nbbbbbbb web=0\nPASS', { commits: c }))
  assert.ok(!gatePass('bbbbbbb web=0\nPASS', { commits: c }), 'planted: a commit without a gate line')
})

test('facts: commits, PR, CodeRabbit reviews and open threads; no network before the fold', () => {
  const a = A(), calls = []
  const thr = { data: { repository: { pullRequest: { reviewThreads: { nodes: [
    { path: 'a.sh', line: 3, comments: { nodes: [{ databaseId: 1, author: { login: 'coderabbitai' }, body: '_🟠 Major_ x', url: 'u1' }] } },
    { path: 'b.sh', line: 4, comments: { nodes: [{ databaseId: 2, author: { login: 'coderabbitai' }, body: 'y', url: 'u2' }, { author: { login: 'octo' } }] } },
    { path: 'c.sh', line: 5, comments: { nodes: [{ databaseId: 3, author: { login: 'someone' }, body: 'z' }] } },
    { path: 'd.sh', line: 6, comments: { nodes: [{ databaseId: 4, author: { login: 'coderabbitai-lookalike' }, body: 'planted' }] } },
  ] } } } } }
  const ex = (c, x) => {
    calls.push(c + ' ' + x[0])
    if (c === 'git' && x[0] === 'rev-parse') return x[1] === '--verify' ? 'h'.padEnd(40, '1') + '\n' : 'tree\n'
    if (c === 'git' && x[0] === 'log') return 'a'.repeat(40) + ' fix(x): y\n' + 'b'.repeat(40) + ' docs(x): z\n'
    if (c === 'git' && x[0] === 'ls-remote') return 'u'.repeat(40) + '\trefs/heads/x\n'
    if (c === 'gh' && x[0] === 'pr') return JSON.stringify({ number: 7, state: 'OPEN', isDraft: true, url: 'u', reviews: [{ author: { login: 'coderabbitai' }, submittedAt: 't1', body: '' }] })
    if (c === 'gh' && x[0] === 'api') return JSON.stringify(thr)
    return ''
  }
  const before = gatherFacts(a, S(), ex, () => null)
  assert.deepEqual(before.commits.map((x) => x.subject), ['fix(x): y', 'docs(x): z'])
  assert.ok(!calls.some((x) => x.startsWith('gh') || x === 'git ls-remote'), 'no network before the fold')
  const f = gatherFacts(a, upTo(a, 'pr'), ex, () => null)
  assert.equal(f.upstream, 'u'.repeat(40))
  assert.deepEqual([f.pr.number, f.pr.isDraft, f.crCovered, f.unreplied], [7, true, [], [1]], 'planted: an empty review of CodeRabbit, its answer to a reply, counts as a review')
})

test('a clean CodeRabbit summary comment that covers HEAD opens the gate', () => {
  const a = A(), h = F().head, old = 'e'.repeat(40)
  const cov = (id, kind = 'reviewed') => `<!-- final_review_risk_coverage:{"sourceCommitId":"${id}","coveredCommitId":"${id}","kind":"${kind}"} -->`
  const c = (login, body) => ({ author: { login }, body })
  const facts = (comments) => gatherFacts(a, upTo(a, 'pr'), (cmd, x) => {
    if (cmd === 'git' && x[0] === 'rev-parse') return x[1] === '--verify' ? h + '\n' : 'tree\n'
    // Like gh, the stub returns comments only when the call asks for them.
    if (cmd === 'gh' && x[0] === 'pr') return JSON.stringify({ number: 13, state: 'OPEN', isDraft: true, url: 'u', ...(x.at(-1).split(',').includes('comments') ? { comments } : {}) })
    return ''
  }, () => null).crCovered
  assert.deepEqual(facts([c('coderabbitai', 'summary\n' + cov(h) + '\nmore')]), [h])
  assert.deepEqual(facts([c('coderabbitai', cov(h, 'skipped'))]), [], 'planted: a kind other than reviewed')
  assert.deepEqual(facts([c('coderabbitai-x', cov(h))]), [], 'planted: a lookalike login')
  assert.deepEqual(facts([c('coderabbitai', '<!-- final_review_risk_coverage:{"coveredCommitId": -->')]), [], 'JSON that does not parse')
  assert.deepEqual(facts(undefined), [], 'a PR without comments')
  const st = upTo(a, 'cr1')
  st.steps.pr.at = '2026-12-17T12:00:00.000Z'
  const waited = (f) => steps(a).find((s) => s.id === 'cr1').done(f, st)
  assert.ok(waited(F({ crCovered: [h] })))
  assert.ok(!waited(F({ crCovered: [old] })), 'planted: a comment that covers an older head')
})

test('round 2 skips when round 1 pushed nothing', () => {
  const a = A(), st = upTo(a, 'cr2')
  st.steps['cr1-reply'].at = '2026-12-17T12:00:00.000Z'
  st.steps['cr1-push'].skipped = true
  const n = next(st, F(), a)
  assert.deepEqual([n.status, n.step.id, n.skipped], ['auto', 'cr2', true])
  for (const id of ['cr2-export', 'cr2-decide', 'cr2-fix', 'cr2-gate', 'cr2-push', 'cr2-reply']) assert.ok(steps(a).find((s) => s.id === id).skip(F({ upstream: 'other' }), st), id)
  // HEAD can equal the cr1 head after a push of a commit that CodeRabbit did not review; the push decides.
  st.steps['cr1-push'].skipped = false
  assert.deepEqual([next(st, F(), a).status, next(st, F(), a).step.id], ['run', 'cr2'], 'planted: round 1 pushed, so round 2 waits for the review')
  assert.ok(!steps(a).find((s) => s.id === 'cr1-export').skip?.(F(), st), 'round 1 never skips this way')
})

test('CodeRabbit export: open threads only, with a severity of the Codex schema', () => {
  const list = [{ open: true, path: 'a', line: 1, first: { body: '**<picture><img alt=""></picture> Major** · Security', databaseId: 5, url: 'u' } }, { open: false, path: 'b', line: 2, first: { body: 'x' } }]
  const out = crFindings(list, 2)
  assert.equal(out.findings.length, 1)
  assert.deepEqual([out.findings[0].id, out.findings[0].severity, out.findings[0].comment_id], ['CRR2-1', 'high', 5])
  const hdr = (label, text = '') => `**<picture><img alt=""></picture> ${label}** · ${text}`
  assert.deepEqual([hdr('Critical'), hdr('Nitpick'), hdr('Trivial'), hdr('Minor'), 'no header'].map(severity), ['critical', 'low', 'low', 'medium', 'medium'])
  assert.equal(severity(hdr('Minor', 'a critical path')), 'medium', 'planted: a Minor finding whose text names critical')
})

test('a state file that does not parse or is newer is refused', () => {
  assert.deepEqual(loadState(null).steps, {})
  assert.throws(() => loadState('{"version":1'), UsageError)
  assert.throws(() => loadState('{"version":1,"steps":null}'), UsageError)
  assert.throws(() => loadState(JSON.stringify({ version: STATE_VERSION + 1, steps: {} })), /schema/)
  assert.throws(() => loadState(JSON.stringify({ version: STATE_VERSION - 1, steps: {} })), /older step list/, 'planted: a run of the older step list starts again from decide')
  assert.equal(loadState(JSON.stringify({ version: STATE_VERSION, steps: {} })).version, STATE_VERSION)
})

test('the run flags refuse unsafe or unknown values', () => {
  const ok = flags(A()).split(' ')
  assert.equal(parseArgs(ok).a.branch, 'claude-fix/abc-49-x')
  const bad = (k, v) => { const x = [...ok]; x[x.indexOf('--' + k) + 1] = v; return () => parseArgs(x) }
  assert.throws(bad('tickets', 'ABC-049'), UsageError)
  assert.throws(bad('branch', 'claude-fix/x;id'), UsageError)
  assert.throws(bad('main', 'relative/path'), UsageError)
  assert.throws(() => parseArgs([...ok, '--approve', 'deploy']), UsageError)
  assert.throws(() => parseArgs([...ok, '--evil', '1']), /unknown argument/)
  assert.throws(() => parseArgs([...ok, '--rc', '1;id']), UsageError)
})

test('view gives the exact command lines and the model of the stage', () => {
  const a = A()
  const g1 = steps(a).find((s) => s.id === 'cr1-gate')
  const v = view(g1, 'run', a)
  assert.equal(v.model, 'claude-haiku-5-5')
  assert.ok(v.run.startsWith('cd /m && ( /usr/bin/env -i PATH="$PATH" HOME="$HOME" '), v.run)
  assert.ok(v.run.includes(" bash -c 'bash ~/.claude/workflows/lib/gate.sh --head a351d2a "), v.run)
  // Every script step fits in bash -c '...': none holds a single quote, for one ticket or several, with prod.
  for (const x of [a, A({ tickets: ['ABC-66', 'ABC-46'] })]) for (const s of steps(x)) if (s.kind === 'script') assert.doesNotThrow(() => view(s, 'run', x), s.id)
  assert.throws(() => view({ ...g1, cmd: "echo 'x'" }, 'run', a), /single quote/, 'planted: a quote in a command')
  assert.ok(v.run.endsWith('--step cr1-gate --rc $?'))
  const rep = view(g1, 'repair', a)
  assert.deepEqual([rep.kind, rep.stage, rep.model, rep.effort, rep.inputs], ['claude', 'repair', 'claude-opus-5-6', 'high', '/m/' + paths(a).out('cr1-gate')])
  assert.ok(rep.mark.endsWith('--step cr1-gate --repair'))
  const d = view(steps(a).find((s) => s.id === 'cr1-decide'), 'run', a)
  assert.deepEqual([d.model, d.effort, d.verdicts], ['claude-opus-5-6', 'high', '/m/' + paths(a).verdicts(1)])
})

// The model table. problems() is the check; the planted tables prove it can fail.
const problems = (table) => {
  const want = new Set(['script', ...steps(A()).filter((s) => s.stage).map((s) => s.stage), 'repair'])
  const out = []
  for (const k of want) if (!table[k]) out.push('missing ' + k)
  for (const [k, v] of Object.entries(table)) {
    if (!/^claude-(haiku|sonnet|opus|fable)-[0-9]+-[0-9]+$/.test(v.model)) out.push(k + ' model ' + v.model)
    if (!['low', 'medium', 'high', 'xhigh', 'max'].includes(v.effort)) out.push(k + ' effort ' + v.effort)
  }
  return out
}
test('every stage has an exact pinned model and an effort', () => {
  assert.deepEqual(problems(STAGE_MODELS), [])
  assert.deepEqual(STAGE_MODELS.script, { model: 'claude-haiku-5-5', effort: 'medium' })
  assert.deepEqual(['build', 'repair', 'decide', 'fix'].map((k) => STAGE_MODELS[k].model), Array(4).fill('claude-opus-5-6'))
  assert.deepEqual(['pm', 'brief', 'docs'].map((k) => STAGE_MODELS[k].model), Array(3).fill('claude-sonnet-5-6'))
  const { build, ...noBuild } = STAGE_MODELS
  assert.ok(build)
  assert.deepEqual(problems(noBuild), ['missing build'], 'planted: a missing entry')
  assert.ok(problems({ ...STAGE_MODELS, pm: { model: 'sonnet', effort: 'medium' } }).length, 'planted: a family alias')
  assert.ok(problems({ ...STAGE_MODELS, pm: { model: 'claude-sonnet-5-6', effort: 'huge' } }).length, 'planted: a bad effort')
})

// Through the CLI, in a scratch repo.
test('CLI: next writes the state atomically with an at stamp; a bad or newer state exits 2 and changes nothing', (t) => {
  const dir = scratch(t, 'run-state-')
  const git = repoAt(dir)
  const a = A({ main: dir, base: undefined })
  const run = (...x) => spawnSync('node', [CORE, ...x, ...flags(a).split(' ')], { encoding: 'utf8' })
  const P = paths(a), st = join(dir, P.state)
  const dry = run('next', '--dry')
  assert.equal(dry.status, 0, dry.stderr)
  assert.equal(JSON.parse(dry.stdout).remaining[0].id, 'setup')
  assert.ok(!existsSync(st), 'dry writes nothing')
  // seed the setup step by hand: the branch exists, then next records nothing more and returns brief.
  git('branch', a.branch)
  const s1 = run('seed', '--step', 'setup', '--evidence', 'manual')
  assert.equal(s1.status, 0, s1.stderr)
  const saved = JSON.parse(readFileSync(st, 'utf8'))
  assert.match(saved.steps.setup.at, /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/)
  assert.equal(saved.args.base.length, 40)
  assert.equal(JSON.parse(s1.stdout).next.step.id, 'brief')
  assert.deepEqual(readdirSync(dirname(st)), ['state.json'], 'no temporary file is left')
  assert.ok(existsSync(join(dir, P.runlog)))
  // A rerun returns the same step and changes nothing.
  const before = readFileSync(st, 'utf8')
  assert.equal(JSON.parse(run('next').stdout).step.id, 'brief')
  assert.equal(readFileSync(st, 'utf8'), before)
  // A marked stage writes a stages.md row with its model and effort, and the seconds since the step before.
  const hourAgo = JSON.parse(before)
  hourAgo.steps.setup.at = new Date(Date.now() - 3600e3).toISOString()
  writeFileSync(st, JSON.stringify(hourAgo))
  // The brief step checks its file.
  writeFileSync(join(dir, P.brief), 'Base: ' + saved.args.base + '\n')
  const pm = run('mark', '--step', 'brief', '--rc', '0', '--tokens', '42', '--summary', 'tickets_set')
  assert.equal(pm.status, 0, pm.stderr)
  const row = readFileSync(join(dir, P.stages), 'utf8').match(/^\| brief \| claude-sonnet-5-6 \| medium \|  \| 42 \| (\d+) \| done \| tickets set \|$/m)
  assert.ok(row, 'the stages row')
  assert.ok(Number(row[1]) >= 3599 && Number(row[1]) < 3700, 'planted: the seconds since setup, not 0 (got ' + row[1] + ')')
  assert.equal(JSON.parse(pm.stdout).next.step.id, 'build')
  // A repair row reports the repair, not the failed gate record.
  const failed = JSON.parse(readFileSync(st, 'utf8'))
  failed.steps['cr1-gate'] = { status: 'failed', head: 'old', tries: 1, repaired: 0, seq: 99, at: failed.steps.setup.at }
  writeFileSync(st, JSON.stringify(failed))
  assert.equal(run('mark', '--step', 'cr1-gate', '--repair', '--rc', '0').status, 0)
  assert.match(readFileSync(join(dir, P.runlog), 'utf8').trim().split('\n').at(-1), /^\| \S+ \| cr1-gate \| repaired \(repair\) \| [0-9a-f]{7} \|/, 'planted: the failed gate record logged as the repair')
  // A changed base, a broken file, and a newer schema exit 2 and leave the file as it was.
  assert.equal(spawnSync('node', [CORE, 'next', ...flags({ ...a, base: 'abcdef0' }).split(' ')]).status, 2)
  writeFileSync(st, '{"version":1')
  assert.equal(run('next').status, 2)
  assert.equal(readFileSync(st, 'utf8'), '{"version":1')
  writeFileSync(st, JSON.stringify({ version: STATE_VERSION + 1, steps: {} }))
  const newer = run('mark', '--step', 'setup', '--rc', '0')
  assert.equal(newer.status, 2)
  assert.match(newer.stderr, /schema/)
  assert.equal(JSON.parse(readFileSync(st, 'utf8')).version, STATE_VERSION + 1)
  writeFileSync(st, before)
  const noRc = run('mark', '--step', 'setup')
  assert.equal(noRc.status, 2)
  assert.match(noRc.stderr, /mark needs --rc/)
})

test('CLI: a base with shell syntax in the state file exits 2 before any command line is built', (t) => {
  const dir = scratch(t, 'run-state-base-'), git = repoAt(dir)
  const a = A({ main: dir, base: undefined }), st = join(dir, paths(a).state)
  mkdirSync(dirname(st), { recursive: true })
  const save = (base) => writeFileSync(st, JSON.stringify({ version: STATE_VERSION, seq: 0, args: { tickets: a.tickets, project: a.project, parts: a.parts, base }, steps: {} }))
  const next = () => spawnSync('node', [CORE, 'next', '--dry', ...flags(a).split(' ')], { encoding: 'utf8' })
  save('abcdef0; echo planted')
  const r = next()
  assert.equal(r.status, 2, 'planted: shell syntax in the saved base')
  assert.match(r.stderr, /bad base/)
  assert.doesNotMatch(r.stdout, /planted/)
  save(git('rev-parse', 'HEAD'))
  const valid = next()
  assert.equal(valid.status, 0, valid.stderr)
})

test('CLI: the prod setting of the first run holds when a rerun omits --prod', (t) => {
  const dir = scratch(t, 'run-state-prod-')
  const git = repoAt(dir)
  git('branch', 'claude-fix/abc-49-x')
  const a = A({ main: dir, base: undefined, prod: false })
  const noProd = flags(a).replace(' --prod 0', '')
  const cli = (f, ...x) => spawnSync('node', [CORE, ...x, ...f.split(' ')], { encoding: 'utf8' })
  assert.equal(cli(flags(a), 'seed', '--step', 'setup', '--evidence', 'manual').status, 0)
  assert.equal(JSON.parse(readFileSync(join(dir, paths(a).state), 'utf8')).args.prod, false)
  const ids = (f) => JSON.parse(cli(f, 'next', '--dry').stdout).remaining.map((s) => s.id)
  assert.ok(!ids(noProd).includes('deploy'), 'planted: a rerun without --prod deploys')
  assert.ok(ids(noProd + ' --prod 1').includes('deploy'), 'an explicit --prod 1 turns production on')
})

test('a script step runs git and its hooks with no variable of the caller', (t) => {
  const repo = scratch(t, 'run-state-env-')
  const git = (...x) => execFileSync('git', ['-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@example.com', ...x], { encoding: 'utf8', stdio: 'pipe' }).trim()
  git('init', '-q', '-b', 'main')
  git('commit', '-q', '--allow-empty', '-m', 'base')
  // The hook records the canary it sees; E2E_CANARY stands for a token of the caller's shell.
  writeFileSync(join(repo, '.git', 'hooks', 'post-checkout'), '#!/bin/sh\necho "${E2E_CANARY:-none}" > "$(git rev-parse --git-dir)/canary"\n', { mode: 0o755 })
  const a = A({ main: repo, base: git('rev-parse', 'HEAD') })
  const run = view(steps(a).find((s) => s.id === 'setup'), 'run', a).run
  spawnSync('bash', ['-c', run], { env: { ...process.env, E2E_CANARY: 'leak' }, encoding: 'utf8' })
  assert.equal(git('rev-parse', '--abbrev-ref', 'HEAD'), a.branch, 'the setup command ran')
  assert.equal(readFileSync(join(repo, '.git', 'canary'), 'utf8').trim(), 'none', 'planted: the hook saw the caller variable')
})

test('deploy runs only from a clean main that holds the merge commit of the PR', (t) => {
  const dir = scratch(t, 'run-state-deploy-'), repo = join(dir, 'repo'), bin = join(dir, 'bin')
  mkdirSync(repo); mkdirSync(bin)
  const git = (...x) => execFileSync('git', ['-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@example.com', ...x], { encoding: 'utf8', stdio: 'pipe' }).trim()
  // Fakes: gh prints the merge commit from MERGE; direnv records the deploy instead of running it.
  writeFileSync(join(bin, 'gh'), '#!/bin/sh\necho "$MERGE"\n', { mode: 0o755 })
  writeFileSync(join(bin, 'direnv'), '#!/bin/sh\necho "$*" >> "$REC"\n', { mode: 0o755 })
  git('init', '-q', '-b', 'main')
  writeFileSync(join(repo, '.gitignore'), 'tasks/\n')
  git('add', '.gitignore'); git('commit', '-q', '-m', 'base')
  const merge = git('rev-parse', 'HEAD')
  const a = A()
  mkdirSync(join(repo, paths(a).logs), { recursive: true })
  const cmd = steps(a).find((s) => s.id === 'deploy').cmd
  const rec = join(dir, 'rec')
  const deploy = (m) => {
    writeFileSync(rec, '')
    const r = spawnSync('bash', ['-c', cmd], { cwd: repo, env: { PATH: bin + ':' + process.env.PATH, HOME: dir, MERGE: m, REC: rec } })
    return [r.status, readFileSync(rec, 'utf8').split('\n').filter(Boolean).length]
  }
  assert.deepEqual(deploy(merge), [0, 2], 'a clean main with the merge deploys each part')
  assert.deepEqual(deploy('f'.repeat(40)), [1, 0], 'planted: main without the merge commit')
  assert.deepEqual(deploy(''), [1, 0], 'planted: the PR has no merge commit')
  git('switch', '-q', '-c', 'other')
  assert.deepEqual(deploy(merge), [1, 0], 'planted: another branch is checked out')
  git('switch', '-q', 'main')
  writeFileSync(join(repo, 'x.txt'), 'x')
  assert.deepEqual(deploy(merge), [1, 0], 'planted: a change in the checkout')
  assert.match(readFileSync(join(repo, paths(a).out('deploy')), 'utf8'), /deploy: refused/)
})

test('CLI: next saves an explicit --prod and the records that --resume drops before it returns', (t) => {
  const dir = scratch(t, 'run-state-persist-')
  const git = repoAt(dir)
  git('branch', 'claude-fix/abc-49-x')
  const a = A({ main: dir, base: undefined, prod: true }), st = join(dir, paths(a).state)
  const cli = (f, ...x) => spawnSync('node', [CORE, ...x, ...f.split(' ')], { encoding: 'utf8' })
  assert.equal(cli(flags(a), 'seed', '--step', 'setup', '--evidence', 'manual').status, 0)
  // next returns brief (an agent step): no step is recorded, so only the fix saves the state.
  assert.equal(JSON.parse(cli(flags({ ...a, prod: false }), 'next').stdout).step.id, 'brief')
  assert.equal(JSON.parse(readFileSync(st, 'utf8')).args.prod, false, 'planted: an explicit --prod 0 lost at a step that waits')
  const failed = JSON.parse(readFileSync(st, 'utf8'))
  failed.steps['cr1-gate'] = { status: 'failed', head: 'old', tries: 3, repaired: 3, seq: 99, at: failed.steps.setup.at }
  writeFileSync(st, JSON.stringify(failed))
  assert.equal(cli(flags({ ...a, prod: false }), 'next', '--resume').status, 0)
  assert.equal(JSON.parse(readFileSync(st, 'utf8')).steps['cr1-gate'], undefined, 'planted: the resume drop lives in memory only')
})

test('settings: each mistake is refused with its reason', () => {
  assert.deepEqual([load(CFG).merge, load(CFG).ci, load(CFG).project, load(CFG).parts], ['merge', false, true, true])
  assert.deepEqual([load({ test: 'make test' }).project, load({ test: 'make test' }).parts], [false, false])
  assert.throws(() => loadConfig(null), /no such file at the base commit/)
  for (const [c, why] of [
    [{}, /test is missing/], [{ test: 'x', tests: 'y' }, /unknown key tests/], [{ test: 'x', release: {} }, /release.deploy is missing/],
    [{ test: 'x', release: { deploy: 'd', chek: 'c' } }, /unknown key release.chek/], [{ test: "echo 'x'" }, /single quote/], [{ test: 'a\nb' }, /one line/],
    [{ test: 'make <worker>' }, /test cannot use the placeholder <worker>/], [{ test: 'make <out>' }, /test cannot use the placeholder <out>/], [{ test: 'x', release: { deploy: 'd <name>' } }, /release.deploy cannot use/], [{ test: 'x', merge: 'rebase' }, /merge must be/], [{ test: 'x', ci: 'yes' }, /ci must be/], [{ test: 'x', test_commits: 'all' }, /test_commits must be each or last/],
    [{ test: 'x', private: ['a"b'] }, /private must be/], [{ test: 'x', private: 'tasks' }, /private must be/], [{ test: 'x', private: ['.'] }, /private must be/], [{ test: 'x', private: ['a/../b'] }, /private must be/], [[], /not a JSON object/],
  ]) assert.throws(() => load(c), (e) => e instanceof UsageError && why.test(e.message), JSON.stringify(c))
})

test('settings: a repo with only a test command gets a run with no preview and no release', () => {
  const a = A({ project: undefined, parts: [], cfg: load({ test: 'make test', merge: 'squash', ci: true }) })
  assert.deepEqual(steps(a).map((s) => s.id), ORDER.filter((x) => !['e2e', 'rollback', 'deploy', 'prod-e2e'].includes(x)))
  const cmd = (id, x = a) => steps(x).find((s) => s.id === id).cmd
  assert.match(cmd('final'), /gate\.sh a351d2a tasks\/\S+\/final > /, 'no name after the log folder')
  assert.match(cmd('land'), /\|\| \{ gh pr checks claude-fix\/abc-49-x && gh pr merge claude-fix\/abc-49-x --squash --match-head-commit /, 'planted: a merge with red checks')
  assert.doesNotMatch(cmd('land', A()), /gh pr checks|--squash/)
  assert.doesNotMatch(flags(a), /--project|--parts/)
  assert.equal(parseArgs(flags(a).split(' ')).a.parts.length, 0)
})

test('settings: test_commits says which commits the gate before the PR tests', () => {
  const of = (test_commits) => A({ cfg: load({ ...CFG, ...(test_commits ? { test_commits } : {}) }) })
  const final = (a) => steps(a).find((s) => s.id === 'final')
  assert.equal(final(of()).cmd, final(A()).cmd)
  assert.equal(final(of('each')).cmd, final(of()).cmd)
  assert.doesNotMatch(final(of()).cmd, /--head/, 'planted: a repo without the key loses the test of each commit')
  assert.match(final(of('last')).cmd, /gate\.sh --head a351d2a tasks\/\S+\/final acme web api > /)
  // The log of --head names the newest commit only.
  const c = ['a', 'b'].map((x) => ({ sha: x.repeat(40), subject: 'feat(a): ' + x })), at = (a, text) => F({ head: c[1].sha, commits: c, files: { [paths(a).out('final')]: text } })
  const passed = (a, text) => !!final(a).done(at(a, text))
  assert.deepEqual([passed(of('last'), 'bbbbbbb web=0 secs=1\nPASS'), passed(of('last'), 'aaaaaaa web=0 secs=1\nPASS')], [true, false], 'planted: a pass of an older commit')
  assert.equal(passed(of(), 'bbbbbbb web=0 secs=1\nPASS'), false, 'planted: one tested commit passes for each commit')
  // A correction is folded before the gate, and a new commit on the same tree goes back through it.
  const last = of('last'), open = F({ commits: [c[0], { sha: c[1].sha, subject: 'fixup! feat(a): a' }] })
  const n = next(upTo(last, 'final'), open, last)
  assert.deepEqual([n.status, n.from], ['again', 'fold'], 'planted: the gate tests a fixup! commit')
  assert.equal(next(upTo(last, 'pr'), F({ head: 'd'.repeat(40) }), last).status, 'again', 'planted: an untested HEAD opens the PR')
})

test('settings: a command with <part> runs once for each part in order, and a failure stops the chain', () => {
  assert.match(steps(A()).find((s) => s.id === 'deploy').cmd, /then \{ \( direnv exec \. make deploy SITE=acme WORKER=web \) && \( direnv exec \. make deploy SITE=acme WORKER=api \); \}; else/)
  assert.match(steps(A()).find((s) => s.id === 'e2e').cmd, /^\{ \( bash scripts\/e2e\.sh dev acme abc-49 tasks\/\S+\/e2e web api \); \} > /)
})

test('CLI: the settings come from the base commit, and the names must fit them', (t) => {
  const dir = scratch(t, 'run-state-cfg-'), git = repoAt(dir)
  const cli = (a, ...x) => spawnSync('node', [CORE, ...x, ...flags(a).split(' ')], { encoding: 'utf8' })
  const a = A({ main: dir, base: git('rev-parse', 'HEAD') })
  writeFileSync(join(dir, '.claude/factory.json'), JSON.stringify({ test: 'true' }))
  git('commit', '-q', '-am', 'weaker settings')
  const ids = JSON.parse(cli(a, 'next', '--dry').stdout).remaining.map((s) => s.id)
  assert.ok(ids.includes('deploy'), 'planted: a later commit took the release step away')
  const none = cli({ ...a, parts: [] }, 'next', '--dry')
  assert.deepEqual([none.status, /--parts is missing/.test(none.stderr)], [2, true])
  const extra = cli({ ...a, base: git('rev-parse', 'HEAD') }, 'next', '--dry')
  assert.deepEqual([extra.status, /--project is given, but no command/.test(extra.stderr)], [2, true])
})

test('CLI: the core also runs through the link of ~/.claude/workflows, and names the review script beside it', (t) => {
  const dir = scratch(t, 'run-state-link-'), repo = join(dir, 'repo')
  mkdirSync(repo); repoAt(repo)
  symlinkSync(dirname(dirname(CORE)), join(dir, 'workflows'))
  const r = spawnSync('node', [join(dir, 'workflows/lib/run-state.mjs'), 'next', '--dry', ...flags(A({ main: repo, base: undefined })).split(' ')], { encoding: 'utf8' })
  assert.equal(r.status, 0, r.stderr)
  assert.equal(JSON.parse(r.stdout).remaining.find((s) => s.id === 'build').script, REVIEW, 'planted: a link that ends the core in silence')
  assert.ok(existsSync(REVIEW))
})

test('a failure of one part stops the chain, also when the command holds an ||', () => {
  const run = (deploy) => {
    const cmd = steps(A({ cfg: load({ test: 'x', preview: deploy }) })).find((s) => s.id === 'e2e').cmd.replace(/ > tasks.*$/, '')
    const r = spawnSync('bash', ['-c', cmd], { encoding: 'utf8' })
    return [r.status, r.stdout.trim().split('\n').join(' ')]
  }
  assert.deepEqual(run('echo d-<part> && false || { echo r-<part>; false; }'), [1, 'd-web r-web'], 'planted: the second part runs its recovery alone')
  assert.deepEqual(run('false || echo r-<part>'), [0, 'r-web r-api'])
})

test('a push and the merge name the commit that next checked, not the branch', () => {
  const a = A({ approve: ['merge'] }), f = F({ upstream: 'e'.repeat(40) })
  for (const id of ['pr', 'cr1-push', 'land']) {
    const cmd = view(next(upTo(a, id), f, a).step, 'run', a, f).cmd
    assert.ok(cmd.includes(f.head) && !cmd.includes('<head>'), id + ': ' + cmd)
    assert.doesNotMatch(cmd, /git push (-u )?origin claude|git rev-parse/, 'planted: ' + id + ' sends what the branch holds later')
  }
})

test('after the merge, a failed step goes on without the deleted branch, and it does not merge again', (t) => {
  const a = A({ approve: ['merge'] }), gone = { head: null, tree: null, upstream: null }
  assert.deepEqual([next(upTo(a, 'land'), F({ ...gone, pr: { state: 'MERGED' } }), a).status, next(upTo(a, 'land'), F(gone), a).status], ['run', 'failed'], 'planted: a merged PR that no run can finish')
  const dir = scratch(t, 'run-state-land-'), rec = join(dir, 'rec')
  writeFileSync(join(dir, 'gh'), '#!/bin/sh\necho "$2" >> "$REC"\n[ "$2" = view ] && echo "$STATE"\nexit 0\n', { mode: 0o755 })
  writeFileSync(join(dir, 'git'), '#!/bin/sh\necho "git $1" >> "$REC"\nexit 1\n', { mode: 0o755 })
  const cmd = steps(a).find((s) => s.id === 'land').cmd.replace('<head>', 'abc').replace(/ > tasks.*$/, '')
  const calls = (STATE) => { writeFileSync(rec, ''); spawnSync('bash', ['-c', cmd], { env: { PATH: dir + ':' + process.env.PATH, REC: rec, STATE } }); return readFileSync(rec, 'utf8').trim().split('\n') }
  assert.deepEqual(calls('OPEN'), ['view', 'merge', 'git switch'])
  assert.deepEqual(calls('MERGED'), ['view', 'git switch'])
})

test('the test after the merge runs only when main differs from the files that the last gate tested', (t) => {
  const dir = scratch(t, 'run-state-tested-'), repo = join(dir, 'repo'), home = join(dir, 'home'), rec = join(dir, 'rec')
  mkdirSync(repo); mkdirSync(join(home, '.claude/workflows/lib'), { recursive: true })
  const git = repoAt(repo)
  execFileSync('git', ['clone', '-q', '--bare', repo, join(dir, 'origin.git')])
  git('remote', 'add', 'origin', join(dir, 'origin.git')); git('fetch', '-q'); git('branch', '-q', '-u', 'origin/main')
  writeFileSync(join(home, '.claude/workflows/lib/gate.sh'), 'echo "gate $1" >> "$REC"\nexit "$GATE"\n')
  writeFileSync(join(dir, 'gh'), '#!/bin/sh\n[ "$2" = view ] && echo MERGED\nexit 0\n', { mode: 0o755 })
  const a = A({ approve: ['merge'] }), tree = git('rev-parse', 'HEAD^{tree}')
  const land = (tested, GATE = '0') => {
    writeFileSync(rec, '')
    const cmd = view(steps(a).find((s) => s.id === 'land'), 'run', a, F({ tested })).cmd.replace(/ > tasks.*$/, '')
    const r = spawnSync('bash', ['-c', cmd], { cwd: repo, encoding: 'utf8', env: { PATH: dir + ':' + process.env.PATH, HOME: home, REC: rec, GATE } })
    return [r.status, readFileSync(rec, 'utf8').trim(), /no test runs/.test(r.stdout)]
  }
  assert.deepEqual(land(tree), [0, '', true], 'the same files: one line, no test')
  assert.deepEqual(land('f'.repeat(40)), [0, 'gate --head', false], 'planted: another change reached main with the merge')
  assert.deepEqual(land(undefined), [0, 'gate --head', false], 'planted: no gate of the run tested a tree')
  assert.deepEqual(land(undefined, '1'), [1, 'gate --head', false], 'planted: a failed test of main ends with success')
  // The tree is the one that a gate tested, not the head of the PR: a person can push and merge without the run.
  const tested = (st) => gatherFacts(a, st, () => null, () => null).tested
  const st = upTo(a, 'land')
  st.steps['cr1-gate'].tree = 't7'; st.steps['cr2-gate'] = { ...st.steps['cr2-gate'], tree: 't9', skipped: true }
  assert.deepEqual([tested(st), tested(S())], ['t7', undefined], 'planted: a skipped gate counts as a test')
})

test('the gate on a new tree drops the preview of the old one', () => {
  const a = A(), st = upTo(a, 'pr'), c = [{ sha: 'd'.repeat(40), subject: 'feat(a): a' }]
  const f = F({ tree: 't2', head: c[0].sha, commits: c, files: { [paths(a).out('final')]: 'ddddddd web=0 secs=1\nPASS' } })
  assert.equal(next(st, f, a).status, 'again')
  mark(st, 'final', f, a, { rc: 0, at: 'x' })
  assert.equal(next(st, f, a).step.id, 'e2e', 'planted: a preview of the old tree counts for the new one')
  const same = upTo(a, 'pr')
  mark(same, 'final', { ...f, tree: 't1' }, a, { rc: 0, at: 'x' })
  assert.ok(same.steps.e2e, 'the same tree keeps its preview')
})

test('the PR waits for an approval that names the commit the owner read', () => {
  const st = upTo(A(), 'owner'), at = (...approve) => next(st, F(), A({ approve }))
  assert.deepEqual([at().status, at().step.id], ['waiting', 'owner'])
  assert.match(at().evidence, /git diff a351d2a\.\.\.abc1234.*approve \["pr@abc1234"\]/, 'the stop says what to read and how to go on')
  assert.equal(at('pr@abc1234').status, 'auto')
  assert.equal(at('pr@def5678').status, 'waiting', 'planted: the approval of an older commit')
  assert.equal(at('merge', 'update').status, 'waiting', 'planted: the approval of the merge opens the PR')
  assert.throws(() => mark(upTo(A(), 'owner'), 'owner', F(), A(), { rc: 0, at: 'x' }), /not open/)
  const gone = next(st, F({ head: null }), A())
  assert.deepEqual([gone.status, gone.evidence], ['failed', 'the branch claude-fix/abc-49-x does not exist'], 'planted: the branch is gone')
  // The checks ran again by hand (reset --step final), so only the record of the owner still names the older commit.
  const old = upTo(A(), 'pr')
  old.steps.owner.head = 'e'.repeat(40)
  assert.equal(next(old, F(), A()).status, 'again', 'planted: the approval of an older commit opens the PR')
  for (const bad of ['pr', 'pr@', 'pr@abc123', 'pr@abc1234;id']) assert.throws(() => parseArgs([...flags(A()).split(' '), '--approve', bad]), UsageError, 'planted: ' + bad)
  assert.deepEqual(parseArgs(flags(A({ approve: ['pr@abc1234', 'merge'] })).split(' ')).a.approve, ['pr@abc1234', 'merge'])
})

test('CodeRabbit reads the code before the PR; its findings get a decision and a fix', () => {
  const a = A(), P = paths(a), files = (n, verdict) => ({ [P.local]: JSON.stringify({ findings: n ? [{ id: 'LO-1' }] : [] }), ...(verdict ? { [P.localVerdicts]: JSON.stringify({ verdicts: [{ id: 'LO-1', verdict, reason: 'r' }] }) } : {}) })
  const at = (id, x) => next(upTo(a, id), F({ files: x }), a).status
  assert.match(steps(a).find((s) => s.id === 'local').cmd, /^bash ~\/\.claude\/workflows\/lib\/coderabbit-review\.sh a351d2a tasks\/\S+\/local\/findings\.json > /)
  const marked = (x) => { const st = upTo(a, 'local'); mark(st, 'local', F({ files: x }), a, { rc: 0, at: 'x' }); return st.steps.local.status }
  assert.deepEqual([marked(files(0)), marked({})], ['done', 'failed'], 'planted: exit 0 with no findings file')
  assert.deepEqual([at('local-decide', files(0)), at('local-decide', files(1)), at('local-decide', {})], ['auto', 'run', 'run'])
  assert.deepEqual([at('local-fix', files(1, 'decline')), at('local-fix', files(1, 'fix')), at('local-fix', files(1))], ['auto', 'run', 'run'])
  assert.equal(view(steps(a).find((s) => s.id === 'local-fix'), 'run', a, F({ files: files(1, 'fix') })).ids[0], 'LO-1')
})

test('CLI: a change that the owner asked for goes through each check again, and back to the owner', (t) => {
  const dir = scratch(t, 'run-state-again-'), git = repoAt(dir), base = git('rev-parse', 'HEAD')
  const a = A({ main: dir, base }), file = join(dir, paths(a).state)
  git('switch', '-q', '-c', a.branch); writeFileSync(join(dir, 'a'), '1'); git('add', 'a'); git('commit', '-q', '-m', 'feat(a): a')
  const read = git('rev-parse', 'HEAD'), st = upTo(a, 'owner')
  for (const s of Object.values(st.steps)) Object.assign(s, { head: read, tree: git('rev-parse', 'HEAD^{tree}') })
  mkdirSync(dirname(file), { recursive: true })
  writeFileSync(file, JSON.stringify({ ...st, args: { tickets: a.tickets, project: a.project, parts: a.parts, base } }))
  const run = (approve = []) => { const r = spawnSync('node', [CORE, 'next', ...flags({ ...a, approve }).split(' ')], { encoding: 'utf8' }); assert.equal(r.status, 0, r.stderr); return JSON.parse(r.stdout) }
  assert.deepEqual([run().status, run().step.id], ['waiting', 'owner'])
  writeFileSync(join(dir, 'a'), '2'); git('add', 'a'); git('commit', '-q', '-m', 'fixup! feat(a): a')
  assert.equal(next(st, F({ head: 'd3'.padEnd(40, '0'), tree: 't2' }), a).from, 'local', 'planted: new code that CodeRabbit does not read')
  // The approval names the commit that the owner read, not the new one.
  const n = run(['pr@' + read.slice(0, 7)])
  assert.deepEqual([n.status, n.step.id], ['run', 'local'], 'planted: a change after the review leaves with the old approval')
  const left = Object.keys(JSON.parse(readFileSync(file, 'utf8')).steps)
  assert.deepEqual(left, ['setup', 'brief', 'build', 'review', 'decide', 'fix', 'e2e'], 'the preview stays until the gate sees another tree')
  assert.match(readFileSync(join(dir, paths(a).runlog), 'utf8'), /\| local \| again \| [0-9a-f]{7} \| the branch changed after its checks \|/)
})

test('CLI: a mark with the name of a later step is refused and records nothing', (t) => {
  const dir = scratch(t, 'run-state-order-'), git = repoAt(dir), a = A({ main: dir, base: git('rev-parse', 'HEAD') }), file = join(dir, paths(a).state)
  mkdirSync(dirname(file), { recursive: true })
  const text = JSON.stringify({ ...upTo(a, 'decide'), args: { tickets: a.tickets, project: a.project, parts: a.parts, base: a.base } })
  writeFileSync(file, text)
  const r = spawnSync('node', [CORE, 'mark', '--step', 'fix', '--rc', '0', ...flags(a).split(' ')], { encoding: 'utf8' })
  assert.deepEqual([r.status, /fix cannot be recorded before decide/.test(r.stderr)], [2, true], 'planted: the fixer is skipped')
  assert.equal(readFileSync(file, 'utf8'), text)
})

// A copy of the workflow that a test can change, in a git repo, and a project repo beside it.
const copyOf = (t) => {
  const dir = scratch(t, 'run-state-version-'), top = join(dir, 'claude'), wf = join(top, 'workflows'), repo = join(dir, 'repo')
  for (const x of ['workflows', 'agents']) cpSync(join(dirname(dirname(dirname(CORE))), x), join(top, x), { recursive: true })
  const git = (...x) => execFileSync('git', ['-C', top, '-c', 'user.name=t', '-c', 'user.email=t@example.com', '-c', 'core.hooksPath=/dev/null', ...x], { encoding: 'utf8', stdio: 'pipe' }).trim()
  git('init', '-q'); git('add', '.'); git('commit', '-q', '-m', 'one')
  mkdirSync(repo); repoAt(repo)
  return { wf, repo, git }
}

test('version: each file that runs counts, also with no commit; the guide, a hidden file, and a bare commit do not', (t) => {
  const { wf, git } = copyOf(t), one = versionOf(wf)
  assert.match(one.commit, /^[0-9a-f]{7,}$/)
  writeFileSync(join(wf, 'lib/.DS_Store'), 'x'); appendFileSync(join(wf, 'README.md'), 'x')
  appendFileSync(join(wf, '../agents/README.md'), 'x')
  git('add', '.'); git('commit', '-q', '-m', 'guide')
  assert.equal(versionOf(wf).hash, one.hash, 'planted: a run stops for a change that runs nothing')
  for (const f of ['module-run.js', 'module-review.js', 'lib/gate.sh', 'lib/run-state.mjs', 'lib/codex-review.schema.json', ...AGENTS]) {
    const text = readFileSync(join(wf, f), 'utf8')
    appendFileSync(join(wf, f), '\n')
    const now = versionOf(wf)
    assert.deepEqual([now.hash === one.hash, now.commit.endsWith(' with uncommitted changes')], [false, true], 'planted: a change of ' + f + ' goes unseen')
    writeFileSync(join(wf, f), text)
  }
  // A git hook that starts the core must not change the answer.
  process.env.GIT_DIR = '/nowhere'
  try { assert.match(versionOf(wf).commit, /^[0-9a-f]{7,}/, 'planted: the GIT_DIR of a hook') } finally { delete process.env.GIT_DIR }
})

test('version: a change during a run stops it before the next step, and only the user lets it go on', (t) => {
  const { wf, repo } = copyOf(t), gate = join(wf, 'lib/gate.sh'), old = readFileSync(gate, 'utf8')
  const cli = (over, ...x) => { const r = spawnSync('node', [join(wf, 'lib/run-state.mjs'), ...x, ...flags(A({ main: repo, base: undefined, ...over })).split(' ')], { encoding: 'utf8' }); return r.status === 0 ? JSON.parse(r.stdout) : r.stderr }
  const P = paths(A()), state = () => JSON.parse(readFileSync(join(repo, P.state), 'utf8')), log = () => readFileSync(join(repo, P.runlog), 'utf8')
  assert.equal(cli({}, 'next', '--resume').step.id, 'setup')
  const first = state().workflow.hash
  assert.ok(log().includes('| workflow | version | '), 'the log names the version')
  assert.ok(log().includes(first))
  execFileSync('git', ['-C', repo, 'branch', A().branch])
  appendFileSync(gate, '# new\n')
  // The step that was running is recorded, so its work is not lost. No step follows.
  const ended = cli({}, 'mark', '--step', 'setup', '--rc', '0')
  assert.deepEqual([ended.marked.status, ended.next.status, ended.next.step], ['done', 'failed', undefined], 'planted: the next step runs on the new version')
  assert.match(ended.next.evidence, /the workflow changed since this run started .* approve \["update"\]/)
  const kept = readFileSync(join(repo, P.state), 'utf8')
  for (const x of [['next'], ['next', '--resume'], ['next', '--dry']]) assert.equal(cli({}, ...x).status, 'failed', 'planted: ' + x.join(' '))
  assert.equal(cli({ approve: ['merge'] }, 'next', '--resume').status, 'failed', 'planted: the approval of the merge accepts an update')
  assert.equal(cli({ approve: ['update'] }, 'next').status, 'failed', 'planted: a call in the middle of a run accepts an update')
  assert.equal(readFileSync(join(repo, P.state), 'utf8'), kept, 'a refused call changes nothing')
  // The old files are back: the run goes on.
  writeFileSync(gate, old)
  assert.equal(cli({}, 'next').step.id, 'brief')
  // The user accepts the new version. The next change stops the run again, though the approval is still in the flags.
  appendFileSync(gate, '# new\n')
  assert.equal(cli({ approve: ['update'] }, 'next', '--resume').step.id, 'brief')
  assert.notEqual(state().workflow.hash, first)
  assert.ok(log().includes('| workflow | new version accepted | '))
  appendFileSync(gate, '# newer\n')
  assert.equal(cli({ approve: ['update'] }, 'next').status, 'failed', 'planted: one approval accepts every later change')
})

test('version: a session with an old copy of module-run.js is refused, and it writes no state', (t) => {
  const { wf, repo } = copyOf(t), self = versionOf(wf).self
  assert.match(self, /^[0-9a-f]{8}$/)
  const run = (id, approve = []) => JSON.parse(spawnSync('node', [join(wf, 'lib/run-state.mjs'), 'next', '--resume', ...flags(A({ main: repo, base: undefined, approve, self: id })).split(' ')], { encoding: 'utf8' }).stdout)
  for (const approve of [[], ['update']]) assert.match(run('deadbeef', approve).evidence, /another version of module-run\.js .* new session/, 'planted: old steps with new files')
  assert.ok(!existsSync(join(repo, paths(A()).state)))
  assert.equal(run(self).step.id, 'setup')
  const kept = readFileSync(join(repo, paths(A()).state), 'utf8')
  appendFileSync(join(wf, 'lib/gate.sh'), '# new\n')
  assert.match(run('deadbeef', ['update']).evidence, /new session/)
  assert.equal(readFileSync(join(repo, paths(A()).state), 'utf8'), kept, 'planted: an old session accepts an update')
  assert.equal(drift({ hash: 'a' }, { hash: 'a', self }, undefined), null, 'a call by hand gives no id')
})

test('version: a file that an update removes stops the run too, and the step that ended is recorded', (t) => {
  const { wf, repo } = copyOf(t), file = join(repo, paths(A()).state), a = A({ main: repo, base: undefined })
  const cli = (...x) => { const r = spawnSync('node', [join(wf, 'lib/run-state.mjs'), ...x, ...flags(a).split(' ')], { encoding: 'utf8' }); assert.equal(r.status, 0, r.stderr); return JSON.parse(r.stdout) }
  cli('next')
  execFileSync('git', ['-C', repo, 'branch', a.branch])
  rmSync(join(wf, 'module-review.js'))
  const ended = cli('mark', '--step', 'setup', '--rc', '0')
  assert.deepEqual([ended.marked.status, ended.next.status], ['done', 'failed'], 'planted: the core throws and the step is lost')
  assert.match(ended.next.evidence, /module-review\.js is missing/)
  assert.equal(JSON.parse(readFileSync(file, 'utf8')).steps.setup.status, 'done')
  rmSync(file)
  assert.equal(cli('next').status, 'failed')
  assert.ok(!existsSync(file), 'planted: a run starts with a file missing')
})

test('version: a change while the core collects the facts is seen before the next step', (t) => {
  const { wf, repo } = copyOf(t), a = A({ main: repo, base: undefined }), bin = join(dirname(wf), 'bin'), flag = join(dirname(wf), 'flag')
  // A git that changes gate.sh once, in the middle of a call of the core.
  mkdirSync(bin)
  const real = execFileSync('bash', ['-c', 'command -v git'], { encoding: 'utf8' }).trim()
  writeFileSync(join(bin, 'git'), `#!/bin/sh\ncase "$*" in "merge-base --is-ancestor"*) [ -e "${flag}" ] && rm "${flag}" && echo "# new" >> "${wf}/lib/gate.sh" ;; esac\nexec "${real}" "$@"\n`, { mode: 0o755 })
  const cli = (...x) => JSON.parse(spawnSync('node', [join(wf, 'lib/run-state.mjs'), ...x, ...flags(a).split(' ')], { encoding: 'utf8', env: { ...process.env, PATH: bin + ':' + process.env.PATH } }).stdout)
  cli('next')
  execFileSync('git', ['-C', repo, 'branch', a.branch])
  assert.equal(cli('mark', '--step', 'setup', '--rc', '0').next.step.id, 'brief', 'no change, no stop')
  writeFileSync(flag, '')
  const n = cli('next')
  assert.ok(!existsSync(flag), 'the change happened during the call')
  assert.equal(n.status, 'failed', 'planted: the step starts on files that changed after the check')
})
