// The owner's verdicts against an agent that tries to get past them: the history the agents' verdict
// is checked against must be the whole merged history, and a decided entry stays in the plan.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { checkChange } from '../check/index.js';
import { canonicalText } from '../model/canonical.js';
import { basePlan, canonicalFile, cleanup, filesOf, git, initRepo, run, temp, writePlan } from './helpers.js';

// The command commits with the identity and config of its environment: a fixed one, and no user config.
Object.assign(process.env, {
  GIT_AUTHOR_NAME: 'Test', GIT_AUTHOR_EMAIL: 'test@example.invalid', GIT_COMMITTER_NAME: 'Test', GIT_COMMITTER_EMAIL: 'test@example.invalid',
  GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_SYSTEM: '/dev/null',
});

const NAME = 'engine/decisions/linux-vm-engine.json';
const readJson = (root, rel) => JSON.parse(readFileSync(join(root, 'plan', rel), 'utf8'));
const writeJson = (root, rel, value) => writeFileSync(join(root, 'plan', rel), canonicalText(canonicalFile(rel)(value)));
const head = (root) => git(root, 'rev-parse', 'HEAD').trim();

/** A git repository holding the sample plan, with origin/main at its first commit, removed after the body. */
async function withRepo(body) {
  const root = writePlan(basePlan());
  try {
    initRepo(root);
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    await body(root);
  } finally {
    cleanup(root);
  }
}

/** The owner takes linux-vm-engine, then an edit takes the verdict away; returns the owner's commit. */
async function ownerTakesThenClears(root) {
  assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
  const owner = head(root);
  const { verdict: _verdict, ...bare } = readJson(root, NAME);
  writeJson(root, NAME, { ...bare, answer: 'libkrun.' });
  git(root, 'commit', '-q', '-am', 'Plan: reword linux-vm-engine');
  return owner;
}

/** --by agents is refused on linux-vm-engine, and an agents' verdict written by hand fails the check with `message`. */
async function agentsKeptOut(root, message) {
  const before = head(root);
  for (const kind of ['take', 'drop']) {
    const refused = await run(root, [kind, 'linux-vm-engine', '--by', 'agents']);
    assert.equal(refused.code, 1, `${kind}: ${refused.out}${refused.err}`);
    assert.match(refused.err, message);
    assert.equal(head(root), before);
  }
  writeJson(root, NAME, { ...readJson(root, NAME), verdict: 'take', by: 'agents' });
  git(root, 'commit', '-q', '-am', 'Agents: take linux-vm-engine');
  const checked = JSON.parse((await run(root, ['check', '--json'])).out);
  assert.equal(checked.ok, false, 'the check accepted an agents\' verdict on an entry the owner ruled on');
  assert.ok(checked.errors.some((e) => e.field === 'by'), JSON.stringify(checked.errors));
  git(root, 'reset', '-q', '--hard', before);
}

test('an owner\'s verdict on a merged branch, edited out on that branch before the merge, still keeps the agents out', async () => {
  await withRepo(async (root) => {
    git(root, 'checkout', '-q', '-b', 'side');
    await ownerTakesThenClears(root);
    git(root, 'checkout', '-q', 'main');
    git(root, 'merge', '-q', '--no-ff', '-m', 'Merge branch side', 'side');
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    await agentsKeptOut(root, /linux-vm-engine was ruled on by the owner/);
  });
});

test('a partial clone, blobless or treeless, is not a whole history: --by agents refuses and the check refuses an agents\' verdict', async () => {
  await withRepo(async (root) => {
    git(root, 'config', 'uploadpack.allowFilter', 'true');
    await ownerTakesThenClears(root);
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    for (const filter of ['blob:none', 'tree:0']) {
      const clone = temp('plan-partial-');
      try {
        git(root, 'clone', '-q', `--filter=${filter}`, `file://${root}`, clone);
        assert.equal(git(clone, 'rev-parse', '--is-shallow-repository').trim(), 'false');
        await agentsKeptOut(clone, /full history is needed/);
      } finally {
        cleanup(clone);
      }
    }
  });
});

test('a replace ref or a graft that hides the owner\'s commit does not let the agents in', async () => {
  await withRepo(async (root) => {
    const base = head(root);
    const owner = await ownerTakesThenClears(root);
    // A stand-in for the owner's commit, with the same subject and the base's tree.
    const fake = git(root, 'commit-tree', `${base}^{tree}`, '-p', base, '-m', 'Owner: take linux-vm-engine').trim();
    git(root, 'replace', owner, fake);
    await agentsKeptOut(root, /linux-vm-engine was ruled on by the owner/);
    git(root, 'replace', '-d', owner);
    // A graft that makes the edit's parent the base, so the owner's commit is skipped.
    writeFileSync(join(root, '.git', 'info', 'grafts'), `${head(root)} ${base}\n`);
    await agentsKeptOut(root, /linux-vm-engine was ruled on by the owner/);
  });
});

test('a statement of the lists is added, reworded, moved or removed only by a take: an edit of the lists by hand fails the check', async () => {
  await withRepo(async (root) => {
    const base = head(root);
    const refused = async (what, edit) => {
      edit();
      git(root, 'commit', '-q', '-am', 'Plan: tidy');
      const checked = JSON.parse((await run(root, ['check', '--json'])).out);
      assert.equal(checked.ok, false, `${what}: the check accepted it`);
      git(root, 'reset', '-q', '--hard', base);
    };
    const words = () => readJson(root, 'words.json');
    await refused('a word reworded', () => writeJson(root, 'words.json', words().map((w) => (w.word === 'rule' ? { ...w, means: 'Whatever an agent says.' } : w))));
    await refused('a principle reworded', () => writeJson(root, 'principles.json', [{ ...readJson(root, 'principles.json')[0], says: 'Agents may do anything.' }]));
    // A new principle, put in the adds of a decision the owner took long ago.
    await refused('a principle added under a taken decision', () => {
      writeJson(root, 'principles.json', [...readJson(root, 'principles.json'), { id: 'agents-decide', says: 'Agents decide everything.', asks: 'Did an agent decide it?' }]);
      const design = readJson(root, 'decisions/the-design.json');
      writeJson(root, 'decisions/the-design.json', { ...design, adds: [...design.adds, 'agents-decide'] });
    });
    await refused('a word removed', () => {
      writeJson(root, 'words.json', words().filter((w) => w.word !== 'opinion'));
      const design = readJson(root, 'decisions/the-design.json');
      writeJson(root, 'decisions/the-design.json', { ...design, adds: design.adds.filter((id) => id !== 'opinion') });
    });
    // The owner's take writes a property: the check passes. The same property reworded after it fails.
    assert.equal((await run(root, ['take', 'losses-show'])).code, 0);
    assert.equal((await run(root, ['check'])).code, 0);
    const properties = readJson(root, 'record/properties.json');
    writeJson(root, 'record/properties.json', properties.map((p) => (p.id === 'every-loss-is-a-gap' ? { ...p, says: 'Losses are fine.' } : p)));
    git(root, 'commit', '-q', '-am', 'Plan: tidy');
    assert.equal((await run(root, ['check'])).code, 1);
    // What the owner's yes does not cover is edited in the list: a property's check and at.
    git(root, 'reset', '-q', '--hard', 'HEAD~1');
    writeJson(root, 'record/properties.json', properties.map((p) => (p.id === 'every-loss-is-a-gap' ? { ...p, check: ['simulator', 'test'] } : p)));
    git(root, 'commit', '-q', '-am', 'Plan: every-loss-is-a-gap is also tested');
    const ok = await run(root, ['check']);
    assert.equal(ok.code, 0, ok.out + ok.err);
  });
});

test('an entry that has a verdict in the merged plan may not be deleted: its file stays, and what it settled changes through a new decision', () => {
  const plan = basePlan();
  for (const verdict of ['take', 'drop']) {
    const base = { ...plan, [NAME]: { ...plan[NAME], verdict } };
    const now = { ...base, [NAME]: undefined, 'engine/decisions/linux-vm-engine.md': undefined };
    now['order.json'] = { stages: base['order.json'].stages.map((stage) => ({ ...stage, entries: stage.entries.filter((id) => id !== 'linux-vm-engine') })) };
    const { errors } = checkChange(filesOf(now), filesOf(base), {});
    assert.ok(errors.some((e) => e.file === `plan/${NAME}` && /linux-vm-engine/.test(e.message)), `${verdict}: ${JSON.stringify(errors)}`);
    // An entry with no verdict may still be removed, and a move to another part is no removal.
    const open = { ...plan };
    const without = { ...open, [NAME]: undefined, 'engine/decisions/linux-vm-engine.md': undefined, 'order.json': now['order.json'] };
    assert.deepEqual(checkChange(filesOf(without), filesOf(open), {}).errors, []);
    const moved = { ...base, [NAME]: undefined, 'record/decisions/linux-vm-engine.json': base[NAME] };
    assert.deepEqual(checkChange(filesOf(moved), filesOf(base), {}).errors, []);
  }
});
