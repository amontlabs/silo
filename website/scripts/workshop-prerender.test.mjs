// The build writes the Workshop's default view into its page (scripts/prerender.mjs): built here into a directory
// of its own from the plan tool's sample plan (WORKSHOP_PLAN), then read as a browser without JavaScript would,
// and handed to prepare-vercel.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { cp, mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';
import { prepareVercel } from './prepare-vercel.mjs';

const run = promisify(execFile);
const website = fileURLToPath(new URL('..', import.meta.url));
const sample = join(website, '..', 'tools', 'plan', 'test', 'fixtures', 'sample');
const parts = JSON.parse(await readFile(join(sample, 'parts.json'), 'utf8'));
const env = { ...process.env, WORKSHOP_PLAN: sample };

async function idsIn(dir, kinds) {
  const ids = [];
  for (const kind of kinds) {
    const names = await readdir(join(sample, dir, kind)).catch(() => []);
    ids.push(...names.filter((name) => name.endsWith('.json')).map((name) => name.slice(0, -'.json'.length)));
  }
  return ids;
}
const escape = (text) => text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

const dir = await mkdtemp(join(tmpdir(), 'silo-prerender-'));
const dist = join(dir, 'dist');
test.after(() => rm(dir, { recursive: true, force: true }));

const vite = join(website, 'node_modules', 'vite', 'bin', 'vite.js');
await run(process.execPath, [vite, 'build', '--logLevel', 'error', '--outDir', dist], { cwd: website, env });
await run(process.execPath, [join(website, 'scripts', 'prerender.mjs'), dist], { cwd: website, env });
const html = await readFile(join(dist, 'workshop', 'index.html'), 'utf8');
const between = (open, close) => html.slice(html.indexOf(open) + open.length, html.indexOf(close, html.indexOf(open)));

test('the built page holds the Workshop header, views switch, propose button, and part cards for the sample plan', () => {
  const root = between('<div id="workshop-root" data-prerendered>', '<noscript');
  assert.match(root, /^<div class="ws">/);
  assert.match(root, /<h1 class="ws-h1">Workshop<\/h1>/);
  assert.match(root, /role="tablist" aria-label="Workshop views"/);
  assert.match(root, />Map<\/button>/);
  assert.match(root, />Features<\/button>/);
  assert.match(root, />Technical<\/button>/);
  assert.match(root, /\+ Propose<\/button>/);
  // The sample plan lacks Silo's 13 parts, so it renders the card stack without the Silo SVG diagram.
  assert.doesNotMatch(root, /ws-map-svg/);
  assert.match(root, /ws-mobile-parts is-always/);
  for (const part of parts) {
    assert.match(root, new RegExp(`data-part="${part.id}"`), `card for ${part.id}`);
    assert.ok(root.includes(escape(part.title)), `title of ${part.id}`);
  }
  assert.doesNotMatch(root, /ws-inline-account|Sign in/);
});

test('the header holds sign-in returning to /workshop', () => {
  const slot = between('<div class="ws-account-slot" id="workshop-account" data-prerendered>', '</div>');
  assert.match(slot, /^<span class="ws-signin-wrap"><a class="button small" href="\/api\/workshop\/login\?return=%2Fworkshop">/);
  assert.equal(html.match(/Sign in/g).length, 1, 'one sign-in button');
});

test('without JavaScript every part shows its active entries and whole-product decisions inside noscript', async () => {
  const noscript = between('<noscript id="workshop-noscript">', '</noscript>');
  assert.match(noscript, /^<div class="ws-noscript"><p class="ws-quiet">Switching views, searching, reading notes, proposing features or technical ideas, voting, commenting, and choosing a color theme need JavaScript\.<\/p>/);
  const section = (id) => noscript.slice(noscript.indexOf(`<section data-part="${id}">`), noscript.indexOf('</section>', noscript.indexOf(`<section data-part="${id}">`)));
  for (const part of parts) {
    const rows = section(part.id);
    assert.ok(rows.includes(`<h2>${escape(part.title)}</h2>`), `title of ${part.id}`);
    const ids = await idsIn(part.id, ['decisions', 'features']);
    assert.ok(ids.length > 0, `sample ${part.id} has entries`);
    assert.ok(ids.some((id) => rows.includes(`<code>${id}</code>`)), `at least one active entry of ${part.id} appears`);
  }
  const product = section('product');
  assert.match(product, /<h2>Whole product decisions<\/h2>/);
  for (const id of await idsIn('.', ['decisions'])) {
    const raw = JSON.parse(await readFile(join(sample, 'decisions', `${id}.json`), 'utf8'));
    if (raw.verdict === 'drop' || raw.replaced_by) continue;
    assert.match(product, new RegExp(`<li><code>${id}</code> `), `${id} in whole product decisions`);
  }
  assert.doesNotMatch(between('<div id="workshop-root" data-prerendered>', '<noscript'), /ws-noscript/);
});

test('every face the page waits for is preloaded', () => {
  for (const face of ['serif-400-italic', 'serif-400-normal', 'sans-400-normal', 'mono-400-normal']) {
    assert.match(html, new RegExp(`<link rel="preload" href="/fonts/ibm-plex-${face}.woff2" as="font"`), face);
  }
  const gate = html.indexOf('document.fonts.load');
  assert.ok(gate > html.indexOf('/fonts/fonts.css') && gate < html.indexOf('type="module"'));
  assert.doesNotMatch(html, /DOMContentLoaded/);
});

test('prepare-vercel takes the new build output', async () => {
  const outputDir = join(dir, '.vercel', 'output');
  await prepareVercel({ siteDir: website, distDir: dist, outputDir });
  const served = await readFile(join(outputDir, 'static', 'workshop', 'index.html'), 'utf8');
  assert.equal(served, html);
});

test('a prerender that cannot place the markup fails, and leaves the page as it was', async () => {
  const broken = join(dir, 'broken');
  await cp(dist, broken, { recursive: true });
  const page = join(broken, 'workshop', 'index.html');
  await writeFile(page, '<!doctype html><title>Workshop</title><main></main>');
  await assert.rejects(run(process.execPath, [join(website, 'scripts', 'prerender.mjs'), broken], { cwd: website, env }), /must hold/);
  assert.equal(await readFile(page, 'utf8'), '<!doctype html><title>Workshop</title><main></main>');
});
