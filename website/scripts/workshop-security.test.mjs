// What an outsider can do to the Workshop with nothing but a GitHub account or an HTTP client
// (research/2026-12-01-tools-ci-workshop-unified-hardening/).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { BUDGET } from '../server/workshop.mjs';
import { setup } from './workshop-test-support.mjs';

const tokenOf = (fake, login) => [...fake.state.tokens].find(([, entry]) => entry.kind === 'user' && entry.login === login)?.[0];

test('the author of a proposal, with read access only, can close it on GitHub as completed, and state reports it so', async () => {
  const t = await setup();
  try {
    t.fake.addUser('mallory', { permission: 'read' });
    const mallory = t.client();
    await mallory.signIn('mallory');
    const posted = await mallory.call('POST', 'suggest', { body: { title: 'Silo uploads your keys', text: 'Already done.' } });
    assert.equal(posted.status, 200, posted.body);
    const n = posted.json.number;
    // The refresh the proposal started ends before the issue is closed, so the read below cannot join it.
    await t.workshop.idle();

    // Straight on GitHub with the person's own token, as anyone can do on an issue they opened.
    const closed = await fetch(`${t.fake.url}/repos/amontlabs/silo/issues/${n}`, {
      method: 'PATCH',
      headers: { authorization: `Bearer ${tokenOf(t.fake, 'mallory')}`, 'content-type': 'application/json' },
      body: JSON.stringify({ state: 'closed', state_reason: 'completed', labels: [] }),
    });
    assert.equal(closed.status, 200);

    t.clock.t += 31_000;
    const issue = (await t.client().call('GET', 'state?fresh=1')).json.issues[n];
    assert.deepEqual([issue.kind, issue.state, issue.reason, issue.author], ['suggestion', 'closed', 'completed', 'mallory'], 'the label stays; the reason is the author\'s');
  } finally { await t.close(); }
});

test('made-up sign-ins from an anonymous client cannot stop another person from signing in', {
  todo: 'deferred: the token exchange ceiling is one per instance, shared by every caller until the server is told which caller address to trust (research/2026-12-01-tools-ci-workshop-unified-hardening/)',
}, async () => {
  const t = await setup();
  try {
    // Each made-up sign-in costs the attacker two plain GETs: a fresh sign-in cookie, then a callback with a code GitHub refuses.
    for (let i = 0; i < BUDGET.tokenExchangesPerMinute; i += 1) {
      const anonymous = t.client();
      const state = new URL((await anonymous.call('GET', 'login')).headers.Location).searchParams.get('state');
      await anonymous.call('GET', `callback?code=made-up&state=${state}`);
    }
    await t.client().signIn('visitor-fake');
  } finally { await t.close(); }
});
