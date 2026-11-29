#!/usr/bin/env node
// Cross-browser layout, schematic, media and interaction check for the home page.
//   node scripts/home-check.mjs [url] [--browsers firefox,chromium,webkit] [--shots <dir>]
// The url defaults to the dev server, http://127.0.0.1:4173/. `npm test` does not run it.

import { mkdir } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { spawnSync } from 'node:child_process';
import { chromium, firefox, webkit } from 'playwright-core';

const { values, positionals } = parseArgs({
  allowPositionals: true,
  options: { shots: { type: 'string' }, browsers: { type: 'string' } },
});
const URL_ = positionals[0] ?? 'http://127.0.0.1:4173/';
const ENGINES = { firefox, chromium, webkit };
const BROWSERS = (values.browsers ?? 'firefox,chromium,webkit').split(',');
for (const name of BROWSERS) {
  if (!(name in ENGINES)) throw new Error(`no browser named ${name}: use ${Object.keys(ENGINES).join(', ')}`);
}
if (BROWSERS.length > 1) {
  const failed = [];
  for (const name of BROWSERS) {
    console.log(`== ${name}`);
    const args = [URL_, '--browsers', name];
    if (values.shots) args.push('--shots', join(values.shots, name));
    const run = spawnSync(process.execPath, [fileURLToPath(import.meta.url), ...args], { stdio: 'inherit' });
    if (run.status !== 0) failed.push(name);
  }
  if (failed.length) console.log(`home-check fails in ${failed.join(', ')}`);
  process.exit(failed.length ? 1 : 0);
}

const ABOVE_FOLD = [
  [1440, 900],
  [1280, 720],
  [1024, 768],
];
const LAYOUT_SCREENS = [
  [1440, 900],
  [1280, 720],
  [1024, 768],
  [768, 1024],
  [390, 844],
];
const SWEEP_WIDTHS = [320, 360, 390, 480, 640, 641, 768, 900, 901, 1024, 1220, 1280, 1440];

const browser = await ENGINES[BROWSERS[0]].launch();
const problems = new Set();

async function open([width, height], { theme = 'light', script = true, query = '' } = {}) {
  const phone = width <= 640 && BROWSERS[0] !== 'firefox' ? { isMobile: true, hasTouch: true } : {};
  const context = await browser.newContext({ viewport: { width, height }, colorScheme: theme, javaScriptEnabled: script, ...phone });
  const page = await context.newPage();
  page.on('pageerror', (error) => problems.add(`${width}x${height}: pageerror: ${error.message}`));
  await page.goto(URL_ + query, { waitUntil: 'networkidle' });
  if (script) await page.evaluate(() => document.fonts.ready);
  else await page.waitForTimeout(600);
  return { page, close: () => context.close() };
}

async function checkDiagrams(page, screenName, checkMinSize) {
  const found = await page.evaluate((minSize) => {
    const issues = [];
    for (const svg of document.querySelectorAll('.diagram svg')) {
      const edge = svg.getBoundingClientRect();
      const boxes = [...svg.querySelectorAll('rect.d-box, rect.d-chip, rect.d-sim, rect.d-pill-accent')].map((el) => el.getBoundingClientRect());
      const words = [];
      for (const el of svg.querySelectorAll('text')) {
        if (!el.textContent?.trim()) continue;
        const style = getComputedStyle(el);
        const scale = el.getScreenCTM().a;
        const px = parseFloat(style.fontSize) * scale;
        const { left, right, top, bottom, height } = el.getBoundingClientRect();
        const width = el.getComputedTextLength() * scale;
        const mid = (left + right) / 2;
        const box = { left: mid - width / 2, right: mid + width / 2, top, bottom, height };
        if (minSize && px < 7.5) issues.push(`"${el.textContent.trim()}" is ${px.toFixed(1)}px`);
        if (box.left < edge.left - 1 || box.right > edge.right + 1 || box.top < edge.top - 1 || box.bottom > edge.bottom + 1) {
          issues.push(`"${el.textContent.trim()}" is clipped by its SVG`);
        }
        const midY = (top + bottom) / 2;
        for (const rect of boxes) {
          const startsInside = midY > rect.top && midY < rect.bottom && box.left >= rect.left - 0.5 && box.left < rect.right;
          if (startsInside && box.right > rect.right + 1) {
            issues.push(`"${el.textContent.trim()}" runs past its box`);
          }
        }
        words.push({ text: el.textContent.trim(), box });
      }
      for (let i = 0; i < words.length; i++) {
        for (let j = i + 1; j < words.length; j++) {
          const [a, b] = [words[i], words[j]];
          const padA = a.box.height * 0.2;
          const padB = b.box.height * 0.2;
          const across = Math.min(a.box.right, b.box.right) - Math.max(a.box.left, b.box.left);
          const down = Math.min(a.box.bottom - padA, b.box.bottom - padB) - Math.max(a.box.top + padA, b.box.top + padB);
          if (across > 0.5 && down > 0.5) issues.push(`"${a.text}" overlaps "${b.text}"`);
        }
      }
    }
    return issues;
  }, checkMinSize);
  for (const issue of found) problems.add(`${screenName}: ${issue}`);
}

try {
  // 1. Above-the-fold check on desktop screens
  for (const screen of ABOVE_FOLD) {
    const { page, close } = await open(screen);
    const stageBottom = await page.evaluate(() => document.querySelector('[data-video-stage]').getBoundingClientRect().bottom);
    if (stageBottom > screen[1] + 2) {
      problems.add(`${screen.join('x')}: video stage ends at ${Math.round(stageBottom)}px, below ${screen[1]}px fold`);
    }
    await close();
  }

  // 2. Layout, SVG diagram hygiene, poster loading and no-JS fallback across screens
  for (const screen of LAYOUT_SCREENS) {
    const name = screen.join('x');
    const { page, close } = await open(screen);
    if (await page.evaluate(() => document.documentElement.scrollWidth > innerWidth)) {
      problems.add(`${name}: horizontal overflow`);
    }
    const poster = await page.evaluate(() => {
      const img = document.querySelector('[data-video-poster]');
      return { complete: img?.complete, width: img?.naturalWidth, height: img?.naturalHeight };
    });
    if (!poster.complete || poster.width !== 1600 || poster.height !== 900) {
      problems.add(`${name}: poster image did not load cleanly (${JSON.stringify(poster)})`);
    }
    await checkDiagrams(page, name, screen[0] >= 390);
    await close();
  }

  // 3. Width sweep for horizontal overflow
  {
    const { page, close } = await open([1440, 900]);
    for (const width of SWEEP_WIDTHS) {
      await page.setViewportSize({ width, height: 844 });
      await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
      if (await page.evaluate(() => document.documentElement.scrollWidth > innerWidth)) {
        problems.add(`${width}px wide: horizontal overflow`);
      }
    }
    await close();
  }

  // 4. Trilogy video switcher interaction & asset verification
  {
    const { page, close } = await open([1440, 900]);
    for (const [id, expectedSrc, expectedPoster] of [
      ['teaser', '/videos/silo-teaser.mp4', '/videos/poster-teaser.jpg'],
      ['overview', '/videos/silo-overview.mp4', '/videos/poster-overview.jpg'],
      ['architecture', '/videos/silo-architecture.mp4', '/videos/poster-architecture.jpg'],
    ]) {
      await page.click(`[data-video-tab="${id}"]`);
      const state = await page.evaluate(async () => {
        const video = document.querySelector('[data-video-player]');
        const img = document.querySelector('[data-video-poster]');
        const res = await fetch(video.getAttribute('src'), { method: 'HEAD' });
        return {
          src: video.getAttribute('src'),
          poster: img.getAttribute('src'),
          status: res.status,
          type: res.headers.get('content-type'),
        };
      });
      if (state.src !== expectedSrc || state.poster !== expectedPoster) {
        problems.add(`tab ${id}: unexpected src/poster ${JSON.stringify(state)}`);
      }
      if (state.status !== 200) {
        problems.add(`tab ${id}: video asset returned HTTP ${state.status}`);
      }
    }
    await close();
  }

  // 5. No-JS fallback check
  {
    const { page, close } = await open([1280, 720], { script: false });
    const ok = await page.evaluate(() => {
      const video = document.querySelector('[data-video-player]');
      const cover = document.querySelector('[data-video-cover]');
      return {
        hasControls: video?.hasAttribute('controls'),
        coverDisplay: cover ? getComputedStyle(cover).display : 'missing',
        overflow: document.documentElement.scrollWidth > innerWidth,
      };
    });
    if (!ok.hasControls || ok.coverDisplay !== 'none' || ok.overflow) {
      problems.add(`no-JS check failed: ${JSON.stringify(ok)}`);
    }
    await close();
  }

  // 6. Optional visual captures (desktop light/dark, laptop light, phone light/dark)
  if (values.shots) {
    await mkdir(values.shots, { recursive: true });
    for (const [screen, theme, full] of [
      [[1440, 900], 'light', false],
      [[1440, 900], 'light', true],
      [[1440, 900], 'dark', false],
      [[1440, 900], 'dark', true],
      [[1280, 720], 'light', false],
      [[390, 844], 'light', false],
      [[390, 844], 'light', true],
      [[390, 844], 'dark', false],
    ]) {
      const { page, close } = await open(screen, { theme });
      const tag = `${screen.join('x')}-${theme}-${full ? 'full' : 'fold'}.png`;
      await page.screenshot({ path: join(values.shots, tag), fullPage: full });
      await close();
    }
  }
} finally {
  await browser.close();
}

for (const problem of problems) console.log(`FAIL ${problem}`);
if (problems.size) process.exitCode = 1;
else console.log('home-check passes');
