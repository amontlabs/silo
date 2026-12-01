// What an owner's take wrote since the base (`origin/main`) holds like what the merged plan holds:
// an edit by hand after it, which brings the merged plan's text back, is no take.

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
const DESIGN = 'decisions/the-design.json';
const readJson = (root, rel) => JSON.parse(readFileSync(join(root, 'plan', rel), 'utf8'));
const writeJson = (root, rel, value) => writeFileSync(join(root, 'plan', rel), canonicalText(canonicalFile(rel)(value)));
const commit = (root, subject) => {
  git(root, 'add', '-A');
  git(root, 'commit', '-q', '-m', subject);
};

/** The sample plan with origin/main at its first commit; the owner's takes that follow are since the base. */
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

/** Gives no-detour an answer and `extra`, commits it, and has the owner take it. */
async function ownerTakesNoDetour(root, extra) {
  writeJson(root, NO_DETOUR, { ...readJson(root, NO_DETOUR), answer: 'A rule reads facts only.', ...extra });
  commit(root, 'Plan: no-detour answered');
  const taken = await run(root, ['take', 'no-detour']);
  assert.equal(taken.code, 0, taken.out + taken.err);
  const ok = await run(root, ['check']);
  assert.equal(ok.code, 0, ok.out + ok.err);
}

async function refused(root, what) {
  const checked = JSON.parse((await run(root, ['check', '--json'])).out);
  assert.equal(checked.ok, false, `${what}: the check accepted it`);
}

test('a statement an owner\'s take reworded since the base is not reworded back by hand', async () => {
  await withRepo(async (root) => {
    const before = readJson(root, 'words.json').find((w) => w.word === 'rule');
    await ownerTakesNoDetour(root, { sets: [{ in: 'words', word: 'rule', means: 'Data you set. Only a fact triggers it.' }] });
    // The base's text comes back, and the word goes back to the entry that held it in the base.
    writeJson(root, 'words.json', readJson(root, 'words.json').map((w) => (w.word === 'rule' ? before : w)));
    const { adds: _adds, ...detour } = readJson(root, NO_DETOUR);
    writeJson(root, NO_DETOUR, detour);
    const design = readJson(root, DESIGN);
    writeJson(root, DESIGN, { ...design, adds: [...design.adds, 'rule'] });
    commit(root, 'Plan: tidy');
    await refused(root, 'the owner\'s new text of "rule" undone by hand');
  });
});

test('a statement an owner\'s take removed since the base is not put back by hand', async () => {
  await withRepo(async (root) => {
    const property = readJson(root, 'record/properties.json').find((p) => p.id === 'classifier-never-acts');
    const design = readJson(root, DESIGN);
    await ownerTakesNoDetour(root, { removes: ['classifier-never-acts'] });
    writeJson(root, 'record/properties.json', [...readJson(root, 'record/properties.json'), property]);
    writeJson(root, DESIGN, design);
    commit(root, 'Plan: tidy');
    await refused(root, '"classifier-never-acts", removed by the owner\'s take, put back by hand');
  });
});

test('a statement an owner\'s take added since the base is not removed by hand', async () => {
  await withRepo(async (root) => {
    assert.equal((await run(root, ['take', 'losses-show'])).code, 0);
    writeJson(root, 'record/properties.json', readJson(root, 'record/properties.json').filter((p) => p.id !== 'every-loss-is-a-gap'));
    const { adds: _adds, ...shown } = readJson(root, 'record/decisions/losses-show.json');
    writeJson(root, 'record/decisions/losses-show.json', shown);
    commit(root, 'Plan: tidy');
    await refused(root, '"every-loss-is-a-gap", added by the owner\'s take, removed by hand');
  });
});

test('an entry the owner took since the base is not deleted', async () => {
  await withRepo(async (root) => {
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    rmSync(join(root, 'plan', 'engine/decisions/linux-vm-engine.json'));
    rmSync(join(root, 'plan', 'engine/decisions/linux-vm-engine.md'));
    const order = readJson(root, 'order.json');
    writeJson(root, 'order.json', { stages: order.stages.map((stage) => ({ ...stage, entries: stage.entries.filter((id) => id !== 'linux-vm-engine') })) });
    const start = readJson(root, 'engine/features/start-computer.json');
    writeJson(root, 'engine/features/start-computer.json', { ...start, needs: start.needs.filter((id) => id !== 'linux-vm-engine') });
    commit(root, 'Plan: tidy');
    await refused(root, 'linux-vm-engine, taken by the owner since the base, deleted');
  });
});

test('the owner\'s takes since the base, a replace among them, and edits of what the yes does not cover pass; a hand edit after them does not', async () => {
  await withRepo(async (root) => {
    assert.equal((await run(root, ['take', 'nothing-without-a-reason'])).code, 0);
    // A new decision replaces it and sets its principle again: the take moves the id to the new entry's adds.
    writeJson(root, 'decisions/fewer-grants.json', {
      asks: 'What may a piece of Silo be given, once more?',
      answer: 'Only what a reason names.',
      replaces: ['nothing-without-a-reason'],
      sets: [{ in: 'principles', id: 'least-privilege', says: 'Nothing is given without a reason it names.', asks: 'Which reason names it?', known_as: 'least privilege' }],
    });
    const order = readJson(root, 'order.json');
    writeJson(root, 'order.json', { stages: order.stages.map((stage, i) => (i === 0 ? { ...stage, entries: [...stage.entries, 'fewer-grants'] } : stage)) });
    commit(root, 'Plan: fewer-grants');
    const taken = await run(root, ['take', 'fewer-grants']);
    assert.equal(taken.code, 0, taken.out + taken.err);
    assert.deepEqual(readJson(root, 'decisions/fewer-grants.json').adds, ['least-privilege']);
    // What the owner's yes does not cover: a word's not, a principle's known_as and why, a property's kind, from and check.
    writeJson(root, 'words.json', readJson(root, 'words.json').map((w) => (w.word === 'rule' ? { ...w, not: ['law'] } : w)));
    writeJson(root, 'principles.json', readJson(root, 'principles.json').map((p) => (p.id === 'least-privilege' ? { ...p, known_as: 'POLA', why: 'Less to leak.' } : p)));
    writeJson(root, 'record/properties.json', readJson(root, 'record/properties.json').map((p) => (p.id === 'classifier-never-acts' ? { ...p, kind: 'safety', from: 'least-privilege', check: ['types'] } : p)));
    commit(root, 'Plan: what the yes does not cover');
    const ok = await run(root, ['check']);
    assert.equal(ok.code, 0, ok.out + ok.err);
    // The principle given back by hand to the entry the take moved it from.
    writeJson(root, 'decisions/fewer-grants.json', (({ adds: _adds, ...rest }) => rest)(readJson(root, 'decisions/fewer-grants.json')));
    writeJson(root, 'decisions/nothing-without-a-reason.json', { ...readJson(root, 'decisions/nothing-without-a-reason.json'), adds: ['least-privilege'] });
    commit(root, 'Plan: tidy');
    await refused(root, 'least-privilege given back by hand');
  });
});
