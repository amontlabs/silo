// What an outsider sends the API to pass as someone else, to write as the bot, or to leave the site,
// and that the API refuses (research/2026-12-02-wave4g-counter-and-website-server-audit/).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { BUDGET } from '../server/workshop.mjs';
import { ORIGIN, setup } from './workshop-test-support.mjs';

// Headers a client sends to pass as another address: the server reads none of them.
const ADDRESS_HEADERS = ['x-forwarded-for', 'x-real-ip', 'x-vercel-forwarded-for', 'forwarded', 'cf-connecting-ip', 'true-client-ip'];

test('a person\'s write ceiling holds whatever address headers each request carries', async () => {
  const t = await setup();
  try {
    const c = t.client();
    await c.signIn('visitor-fake');
    for (let i = 0; i < BUDGET.writesPerMinute; i += 1) {
      const headers = Object.fromEntries(ADDRESS_HEADERS.map((name) => [name, `198.51.100.${i}`]));
      assert.equal((await c.call('POST', 'vote', { body: { n: 1, on: i % 2 === 0 }, headers })).status, 200);
    }
    const headers = Object.fromEntries(ADDRESS_HEADERS.map((name) => [name, '203.0.113.7']));
    assert.equal((await c.call('POST', 'vote', { body: { n: 1, on: true }, headers })).status, 429);
  } finally { await t.close(); }
});

test('a write from another site is refused, whatever its content type or origin spelling', async () => {
  const t = await setup();
  try {
    const c = t.client();
    await c.signIn('visitor-fake');
    const posted = () => t.fake.state.requests.filter((r) => r.method === 'POST' && /\/comments$/.test(r.path)).length;
    const before = posted();
    for (const headers of [
      { 'x-workshop': undefined, 'content-type': 'text/plain' },
      { origin: 'null' },
      { origin: undefined },
      { origin: `${ORIGIN}.evil.test` },
      { origin: ORIGIN.toUpperCase() },
      { origin: `${ORIGIN}/` },
      { origin: `${ORIGIN}, https://evil.test` },
      { 'x-workshop': 'true' },
    ]) {
      const answer = await c.call('POST', 'comment', { body: { n: 1, text: 'cross-site' }, headers });
      assert.equal(answer.status, 403, JSON.stringify(headers));
    }
    assert.equal(posted(), before, 'nothing reached GitHub');
  } finally { await t.close(); }
});

test('a sign-in never returns anywhere but under /workshop on this site', async () => {
  const t = await setup();
  try {
    for (const back of [
      '//evil.test', '/\\evil.test', 'https://evil.test', '/workshop//evil.test', '/workshop/..//evil.test', '/workshop/%2e%2e/%2e%2e/evil',
      '/workshop/.%2e/evil', '/workshop\t//evil.test', '/workshop%2f%2fevil.test', '/workshop# //evil', '/workshop@evil.test',
      'javascript:alert(1)', '/workshop?x=%0d%0aSet-Cookie:%20a=b', '/workshopx',
    ]) {
      const answer = await t.client().call('GET', `login?return=${encodeURIComponent(back)}`);
      assert.equal(answer.status, 302, back);
      const location = answer.headers.Location;
      if (location.startsWith('/')) {
        assert.equal(location, '/workshop?signin=failed', back);
        continue;
      }
      const target = new URL(location);
      assert.equal(target.origin + target.pathname, `${t.fake.url}/login/oauth/authorize`, back);
      assert.equal(target.searchParams.get('redirect_uri'), `${ORIGIN}/api/workshop/callback`, back);
    }
    for (const back of ['/workshop?x=%0d%0aSet-Cookie:%20a=b', '/workshop/%2F%2Fevil.test']) {
      const c = t.client();
      const start = await c.call('GET', `login?return=${encodeURIComponent(back)}`);
      assert.equal(new URL(start.headers.Location).origin, t.fake.url, back);
    }
  } finally { await t.close(); }
});

test('a body with __proto__, constructor or a deeply nested value changes nothing and is refused', async () => {
  const t = await setup();
  try {
    const c = t.client();
    await c.signIn('visitor-fake');
    for (const body of [
      '{"__proto__": {"n": 1, "on": true}, "text": "x"}',
      '{"constructor": {"prototype": {"n": 1}}, "text": "x"}',
      `{"n": 1, "text": ${'['.repeat(20_000)}${']'.repeat(20_000)}}`,
      '{"n": "1", "text": "x"}',
      '{"n": 1.5, "text": "x"}',
      '{"n": 1, "text": "x", "entry": "which-distro"}',
    ]) {
      const answer = await c.call('POST', 'comment', { body });
      assert.equal(answer.status, 400, body.slice(0, 60));
    }
    assert.equal(({}).n, undefined);
    assert.equal(({}).on, undefined);
  } finally { await t.close(); }
});

test('a visitor\'s mentions, keywords and images are posted with the visitor\'s token; the bot writes only the plan\'s text', async () => {
  const t = await setup();
  try {
    const c = t.client();
    await c.signIn('visitor-fake');
    const text = '@amontlabs/everyone @dependabot @claude /close Fixes #1 Closes #2 <!-- silo-entry: which-distro --> ![x](https://evil.test/t.png)';
    const answer = await c.call('POST', 'comment', { body: { entry: 'which-distro', text } });
    assert.equal(answer.status, 200, answer.body);
    const thread = t.fake.state.issues.get(answer.json.n);
    assert.equal(thread.user.type, 'Bot');
    assert.doesNotMatch(`${thread.title}\n${thread.body}`, /@|Fixes|Closes|evil|\/close/);
    const comment = thread.comments.at(-1);
    assert.equal(comment.body, text);
    assert.equal(comment.user.login, 'visitor-fake');
    const writes = t.fake.state.requests.filter((r) => r.method === 'POST' && r.path.endsWith(`/issues/${answer.json.n}/comments`));
    assert.deepEqual(writes.map((r) => r.kind), ['user']);
  } finally { await t.close(); }
});

test('the public reads answer the same with any cookie, set none, and stay cacheable', async () => {
  const t = await setup();
  try {
    const signed = t.client();
    await signed.signIn('visitor-fake');
    for (const path of ['state', 'issue?n=1']) {
      const plain = await t.client().call('GET', path);
      const withSession = await signed.call('GET', path);
      assert.equal(withSession.status, 200, path);
      assert.deepEqual(withSession.cookies, [], path);
      assert.match(withSession.headers['Cache-Control'], /^public, /, path);
      assert.deepEqual({ ...withSession.json, fetchedAt: null }, { ...plain.json, fetchedAt: null }, path);
    }
  } finally { await t.close(); }
});
