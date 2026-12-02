// Forgeries of the owner's verdicts that the check refuses without trusting more than a commit's
// subject: a move with an edit, a decided entry deleted and written again, a revert, an octopus
// merge, and verdicts spelled in JSON the canonical form does not allow.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { canonicalText } from '../model/canonical.js';
import { basePlan, canonicalFile, cleanup, git, initRepo, run, writePlan } from './helpers.js';

Object.assign(process.env, {
  GIT_AUTHOR_NAME: 'Test', GIT_AUTHOR_EMAIL: 'test@example.invalid', GIT_COMMITTER_NAME: 'Test', GIT_COMMITTER_EMAIL: 'test@example.invalid',
  GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_SYSTEM: '/dev/null',
});

const DESIGN = 'decisions/the-design.json';
const LINUX = 'engine/decisions/linux-vm-engine.json';
const readJson = (root, rel) => JSON.parse(readFileSync(join(root, 'plan', rel), 'utf8'));
const writeJson = (root, rel, value) => {
  mkdirSync(join(root, 'plan', rel, '..'), { recursive: true });
  writeFileSync(join(root, 'plan', rel), canonicalText(canonicalFile(rel)(value)));
};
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

async function refused(root, what, field) {
  const result = JSON.parse((await run(root, ['check', '--json'])).out);
  assert.equal(result.ok, false, `${what}: the check accepted it`);
  if (field) assert.ok(result.errors.some((e) => e.field === field), `${what}: no error on ${field}: ${JSON.stringify(result.errors)}`);
}

test('a taken entry moved to another part with git mv and its answer edited in the same commit is refused', async () => {
  await withRepo(async (root) => {
    git(root, 'mv', join('plan', DESIGN), join('plan', 'engine', DESIGN));
    writeJson(root, `engine/${DESIGN}`, { ...readJson(root, `engine/${DESIGN}`), answer: 'Another design.' });
    commit(root, 'Plan: move the-design');
    await refused(root, 'move and edit', 'answer');
  });
});

test('a taken entry deleted and written again under the same id, with the other verdict, is refused', async () => {
  await withRepo(async (root) => {
    const value = readJson(root, DESIGN);
    rmSync(join(root, 'plan', DESIGN));
    commit(root, 'Plan: remove the-design');
    writeJson(root, `record/${DESIGN}`, { ...value, verdict: 'drop', adds: undefined });
    commit(root, 'Plan: write the-design again');
    await refused(root, 'delete and write again', 'verdict');
  });
});

test('a revert of the owner\'s take since the base still keeps an agents\' verdict out', async () => {
  await withRepo(async (root) => {
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    git(root, 'revert', '--no-edit', 'HEAD');
    writeJson(root, LINUX, { ...readJson(root, LINUX), verdict: 'take', by: 'agents' });
    commit(root, 'Agents: take linux-vm-engine');
    await refused(root, 'revert then agents', 'by');
  });
});

test('an answer edited under a verdict the owner wrote, in a commit named as the agents\' verdict, is refused', async () => {
  await withRepo(async (root) => {
    writeJson(root, DESIGN, { ...readJson(root, DESIGN), answer: 'Another design.' });
    commit(root, 'Agents: take the-design');
    await refused(root, 'Agents: subject over the owner\'s verdict', 'answer');
  });
});

test('a statement changed on one branch of an octopus merge is refused', async () => {
  await withRepo(async (root) => {
    git(root, 'checkout', '-q', '-b', 'a');
    assert.equal((await run(root, ['take', 'linux-vm-engine'])).code, 0);
    git(root, 'checkout', '-q', 'main');
    git(root, 'checkout', '-q', '-b', 'b');
    const words = readJson(root, 'words.json');
    words[0] = { ...words[0], means: 'Anything Silo likes.' };
    writeJson(root, 'words.json', words);
    commit(root, 'Plan: reword computer');
    git(root, 'checkout', '-q', 'main');
    git(root, 'merge', '-q', '--no-ff', '-m', 'Merge branches a and b', 'a', 'b');
    await refused(root, 'octopus', 'computer');
  });
});

test('a verdict spelled with a Unicode escape, or hidden behind a repeated key, fails the canonical form', async () => {
  for (const spelled of [
    '{\n  "asks": "Which VM engine runs Linux computers, on a Mac and on a Linux host?",\n  "answer": "libkrun, with Silo\'s own patches on top.",\n  "\\u0076erdict": "take"\n}\n',
    '{\n  "asks": "Which VM engine runs Linux computers, on a Mac and on a Linux host?",\n  "answer": "libkrun, with Silo\'s own patches on top.",\n  "verdict": "take",\n  "by": "agents",\n  "by": null\n}\n',
  ]) {
    await withRepo(async (root) => {
      writeFileSync(join(root, 'plan', LINUX), spelled);
      commit(root, 'Plan: linux-vm-engine');
      await refused(root, spelled, '-');
    });
  }
});
