// What the App may do on the repository: Issues write and Metadata read, nothing more. The token the
// command asks for is scoped to that, and doctor reports an installation that holds more.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { startFake } from './fake-github.js';
import { run, sandbox } from './setup-helpers.js';

const LABELS = [{ name: 'workshop:entry' }, { name: 'workshop:suggestion' }, { name: 'workshop:technical' }];

test('the installation token is asked for the one repository, with Issues write and Metadata read only', async (t) => {
  const fake = await startFake();
  t.after(fake.stop);
  fake.labels.push(...LABELS);
  fake.installationPermissions = { issues: 'write', metadata: 'read' };
  const result = await run(['doctor', '--json'], { fake, box: sandbox(t) });
  assert.equal(result.code, 0, result.stdout + result.stderr);
  assert.deepEqual(fake.tokenRequests, [{ repositories: ['silo'], permissions: { issues: 'write', metadata: 'read' } }]);
});

test('doctor reports an installation that holds more than Issues write and Metadata read, such as Contents write', async (t) => {
  const fake = await startFake();
  t.after(fake.stop);
  fake.labels.push(...LABELS);
  const box = sandbox(t);
  for (const extra of [{ contents: 'write' }, { pull_requests: 'write' }, { administration: 'read' }]) {
    fake.installationPermissions = { issues: 'write', metadata: 'read', ...extra };
    const result = await run(['doctor', '--json'], { fake, box });
    const report = JSON.parse(result.stdout);
    const [name] = Object.keys(extra);
    assert.equal(result.code, 1, `${name}: ${result.stdout}`);
    assert.match(report.problems.join('\n'), new RegExp(`${name}`), JSON.stringify(report.problems));
  }
});
