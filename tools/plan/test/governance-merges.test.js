// The verdicts given since the base (`origin/main`) hold wherever they were made: an owner's take on
// a branch merged into HEAD as its second parent, an owner's drop, and the agents' take or drop. An
// entry taken since the base keeps its answer and sets under its verdict.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { canonicalText } from '../model/canonical.js';
import { basePlan, canonicalFile, cleanup, git, initRepo, run, writePlan } from './helpers.js';

Object.assign(process.env, {
  GIT_AUTHOR_NAME: 'Test', GIT_AUTHOR_EMAIL: 'test@example.invalid', GIT_COMMITTER_NAME: 'Test', GIT_COMMITTER_EMAIL: 'test@example.invalid',
  GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_SYSTEM: '/dev/null',
});

const NO_DETOUR = 'record/decisions/no-detour.json';
const LINUX = 'engine/decisions/linux-vm-engine.json';
const MODEL_TOOL = 'engine/decisions/model-tool.json';
const DESIGN = 'decisions/the-design.json';
const readJson = (root, rel) => JSON.parse(readFileSync(join(root, 'plan', rel), 'utf8'));
const writeJson = (root, rel, value) => writeFileSync(join(root, 'plan', rel), canonicalText(canonicalFile(rel)(value)));
const commit = (root, subject) => {
  git(root, 'add', '-A');
  git(root, 'commit', '-q', '-m', subject);
};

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

async function checked(root) {
  const result = await run(root, ['check', '--json']);
  return JSON.parse(result.out);
}

async function passes(root, what) {
  const result = await checked(root);
  assert.equal(result.ok, true, `${what}: ${JSON.stringify(result.errors)}`);
}

async function refused(root, what, field) {
  const result = await checked(root);
  assert.equal(result.ok, false, `${what}: the check accepted it`);
  if (field) assert.ok(result.errors.some((e) => e.field === field), `${what}: no error on ${field}: ${JSON.stringify(result.errors)}`);
}

/** On a branch `side`, no-detour gets an answer and a new text for "rule", and the owner takes it; main moves on, then merges side as its second parent. */
async function takeOnSideBranchMerged(root) {
  git(root, 'checkout', '-q', '-b', 'side');
  writeJson(root, NO_DETOUR, { ...readJson(root, NO_DETOUR), answer: 'A rule reads facts only.', sets: [{ in: 'words', word: 'rule', means: 'Data you set. Only a fact triggers it.' }] });
  commit(root, 'Plan: no-detour answered');
  const taken = await run(root, ['take', 'no-detour']);
  assert.equal(taken.code, 0, taken.out + taken.err);
  git(root, 'checkout', '-q', 'main');
  writeJson(root, 'words.json', readJson(root, 'words.json').map((w) => (w.word === 'fact' ? { ...w, not: ['claim'] } : w)));
  commit(root, 'Plan: what the yes does not cover');
  git(root, 'merge', '-q', '--no-ff', '--no-edit', 'side');
  assert.equal(git(root, 'rev-list', '--parents', '-n', '1', 'HEAD').trim().split(' ').length, 3, 'HEAD is a merge');
}

test('an owner\'s take on a branch merged as the second parent counts, and a hand edit after the merge that undoes it does not', async () => {
  await withRepo(async (root) => {
    const before = readJson(root, 'words.json').find((w) => w.word === 'rule');
    await takeOnSideBranchMerged(root);
    await passes(root, 'the merge of the owner\'s take');
    writeJson(root, 'words.json', readJson(root, 'words.json').map((w) => (w.word === 'rule' ? before : w)));
    const { adds: _adds, ...detour } = readJson(root, NO_DETOUR);
    writeJson(root, NO_DETOUR, detour);
    const design = readJson(root, DESIGN);
    writeJson(root, DESIGN, { ...design, adds: [...design.adds, 'rule'] });
    commit(root, 'Plan: tidy');
    await refused(root, 'the merged take\'s text of "rule" undone by hand', 'rule');
  });
});

test('an owner\'s take on a branch that started before the base counts once merged', async () => {
  await withRepo(async (root) => {
    // The branch starts at the first commit; the base moves past it before the merge.
    git(root, 'branch', 'side');
    writeJson(root, 'words.json', readJson(root, 'words.json').map((w) => (w.word === 'fact' ? { ...w, not: ['claim'] } : w)));
    commit(root, 'Plan: what the yes does not cover');
    git(root, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
    git(root, 'checkout', '-q', 'side');
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    git(root, 'checkout', '-q', 'main');
    git(root, 'merge', '-q', '--no-ff', '--no-edit', 'side');
    await passes(root, 'the merge of a take made on an older branch');
    rmSync(join(root, 'plan', LINUX));
    rmSync(join(root, 'plan', LINUX.replace(/json$/, 'md')));
    const order = readJson(root, 'order.json');
    writeJson(root, 'order.json', { stages: order.stages.map((stage) => ({ ...stage, entries: stage.entries.filter((id) => id !== 'linux-vm-engine') })) });
    const start = readJson(root, 'engine/features/start-computer.json');
    writeJson(root, 'engine/features/start-computer.json', { ...start, needs: start.needs.filter((id) => id !== 'linux-vm-engine') });
    commit(root, 'Plan: tidy');
    await refused(root, 'linux-vm-engine, taken on a merged branch, deleted');
  });
});

test('an entry the owner dropped since the base is not deleted, given the agents\' verdict, or given a verdict typed in', async () => {
  await withRepo(async (root) => {
    assert.equal((await run(root, ['drop', 'model-tool'])).code, 0);
    await passes(root, 'the owner\'s drop');
    const dropped = readJson(root, MODEL_TOOL);
    // Turned into a take by hand, with the owner's mark and with the agents'.
    writeJson(root, MODEL_TOOL, { ...dropped, verdict: 'take' });
    await refused(root, 'the owner\'s drop turned into a take by hand', 'verdict');
    writeJson(root, MODEL_TOOL, { ...dropped, verdict: 'take', by: 'agents' });
    await refused(root, 'the owner\'s drop turned into the agents\' take', 'by');
    writeJson(root, MODEL_TOOL, { ...dropped, by: 'agents' });
    await refused(root, 'the owner\'s drop marked as the agents\'', 'by');
    // Deleted.
    rmSync(join(root, 'plan', MODEL_TOOL));
    rmSync(join(root, 'plan', MODEL_TOOL.replace(/json$/, 'md')), { force: true });
    const order = readJson(root, 'order.json');
    writeJson(root, 'order.json', { stages: order.stages.map((stage) => ({ ...stage, entries: stage.entries.filter((id) => id !== 'model-tool') })) });
    commit(root, 'Plan: tidy');
    await refused(root, 'model-tool, dropped by the owner since the base, deleted');
  });
});

test('an entry the owner took since the base keeps its answer and sets under its verdict, in a commit named Plan: and uncommitted', async () => {
  await withRepo(async (root) => {
    writeJson(root, NO_DETOUR, { ...readJson(root, NO_DETOUR), answer: 'A rule reads facts only.', sets: [{ in: 'words', word: 'detour', means: 'A way around a rule.' }] });
    commit(root, 'Plan: no-detour answered');
    assert.equal((await run(root, ['take', 'no-detour'])).code, 0);
    await passes(root, 'the owner\'s take');
    const taken = readJson(root, NO_DETOUR);
    writeJson(root, NO_DETOUR, { ...taken, answer: 'A rule reads facts, and opinions when in a hurry.' });
    await refused(root, 'the answer changed under the owner\'s take, uncommitted', 'verdict');
    commit(root, 'Plan: clearer answer');
    await refused(root, 'the answer changed under the owner\'s take, committed as Plan:', 'verdict');
    writeJson(root, NO_DETOUR, { ...taken, sets: [{ in: 'words', word: 'shortcut', means: 'A way around a rule.' }] });
    commit(root, 'Plan: sets');
    await refused(root, 'sets written under the owner\'s take', 'verdict');
    // The same on an entry decided in the base, while another take happened since.
    writeJson(root, NO_DETOUR, taken);
    const language = readJson(root, 'engine/decisions/engine-language.json');
    writeJson(root, 'engine/decisions/engine-language.json', { ...language, answer: `${language.answer} Or Go.` });
    commit(root, 'Plan: engine-language');
    await refused(root, 'the answer of an entry taken in the base changed under its verdict', 'answer');
  });
});

test('an entry the agents took or dropped since the base is not deleted', async () => {
  for (const kind of ['take', 'drop']) {
    await withRepo(async (root) => {
      const id = kind === 'take' ? 'linux-vm-engine' : 'model-tool';
      const file = kind === 'take' ? LINUX : MODEL_TOOL;
      const ruled = await run(root, [kind, id, '--by', 'agents']);
      assert.equal(ruled.code, 0, ruled.out + ruled.err);
      await passes(root, `the agents' ${kind}`);
      rmSync(join(root, 'plan', file));
      rmSync(join(root, 'plan', file.replace(/json$/, 'md')), { force: true });
      const order = readJson(root, 'order.json');
      writeJson(root, 'order.json', { stages: order.stages.map((stage) => ({ ...stage, entries: stage.entries.filter((other) => other !== id) })) });
      const start = readJson(root, 'engine/features/start-computer.json');
      writeJson(root, 'engine/features/start-computer.json', { ...start, needs: start.needs.filter((other) => other !== id) });
      commit(root, 'Plan: tidy');
      await refused(root, `${id}, which the agents ${kind === 'take' ? 'took' : 'dropped'} since the base, deleted`);
    });
  }
});
