#!/usr/bin/env node
// Cross-browser layout, schematic, live trilogy stage and interaction check for the home page.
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
  if (script) {
    await page.evaluate(() => document.fonts.ready);
    await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
  } else {
    await page.waitForTimeout(400);
  }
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

async function checkStagePreviewText(page, label, minPx) {
  const found = await page.evaluate((floorPx) => {
    const issues = [];
    const vp = document.querySelector('[data-stage-viewport]');
    const scene = document.querySelector('.st-scene-layer.is-active');
    if (!vp || !scene) return ['missing active stage scene'];
    const scale = vp.getBoundingClientRect().width / 1920;
    const walker = document.createTreeWalker(scene, NodeFilter.SHOW_TEXT);
    let node;
    while ((node = walker.nextNode())) {
      const txt = node.nodeValue?.trim();
      if (!txt) continue;
      const el = node.parentElement;
      if (!el) continue;
      const style = getComputedStyle(el);
      if (style.display === 'none' || style.visibility === 'hidden' || parseFloat(style.opacity) < 0.05) continue;
      const renderedPx = parseFloat(style.fontSize) * scale;
      if (renderedPx < floorPx) {
        issues.push(`stage text "${txt.slice(0, 32)}" is ${renderedPx.toFixed(1)}px (< ${floorPx}px)`);
      }
    }
    return issues;
  }, minPx);
  for (const issue of found) problems.add(`${label}: ${issue}`);
}

try {
  // 1. Above-the-fold check on desktop screens
  for (const screen of ABOVE_FOLD) {
    const { page, close } = await open(screen);
    // The stage element runs on beside the cards; its hero part (frame, controls, tabs) is what must fit.
    const stageBottom = await page.evaluate(() => document.querySelector('[data-stage-dock]').getBoundingClientRect().bottom);
    if (stageBottom > screen[1] + 2) {
      problems.add(`${screen.join('x')}: stage ends at ${Math.round(stageBottom)}px, below ${screen[1]}px fold`);
    }
    await close();
  }

  // 2. Layout, SVG diagram hygiene and live vector stage checks across screens
  for (const screen of LAYOUT_SCREENS) {
    const name = screen.join('x');
    const { page, close } = await open(screen);
    if (await page.evaluate(() => document.documentElement.scrollWidth > innerWidth)) {
      problems.add(`${name}: horizontal overflow`);
    }
    const stageState = await page.evaluate(() => {
      const root = document.querySelector('.trilogy-root');
      const activeScene = document.querySelector('.st-scene-layer.is-active');
      const vp = document.querySelector('[data-stage-viewport]');
      const rootBg = root ? getComputedStyle(root).backgroundColor : '';
      return {
        hasRoot: Boolean(root),
        hasActiveScene: Boolean(activeScene),
        hasCornerSlop: Boolean(document.querySelector('#corner-mark, #corner-tag')),
        vpWidth: vp?.getBoundingClientRect().width ?? 0,
        rootBg,
      };
    });
    if (!stageState.hasRoot || !stageState.hasActiveScene || stageState.hasCornerSlop || stageState.vpWidth <= 0) {
      problems.add(`${name}: live stage did not mount cleanly (${JSON.stringify(stageState)})`);
    }
    if (stageState.rootBg !== 'rgba(0, 0, 0, 0)' && stageState.rootBg !== 'transparent') {
      problems.add(`${name}: stage root background is opaque (${stageState.rootBg}), expected transparent`);
    }
    await checkDiagrams(page, name, screen[0] >= 390);
    await close();
  }

  // 3. Preview text legibility check across both walkthrough films at 1440x900 and 1280x720
  for (const [screen, floorPx] of [
    [[1440, 900], 9.0],
    [[1280, 720], 7.0],
  ]) {
    const { page, close } = await open(screen);
    for (const id of ['overview', 'architecture']) {
      await page.click(`[data-video-tab="${id}"]`);
      await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
      await checkStagePreviewText(page, `${screen.join('x')}/${id}`, floorPx);
    }
    await close();
  }

  // 4. Width sweep for horizontal overflow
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

  // 5. Walkthrough switcher, playback stability, active-tab guard, speed persistence, chapter menu & transcript
  {
    const { page, close } = await open([1440, 900]);
    for (const [id, expectedSrc, expectedScene] of [
      ['overview', '/audio/silo-overview.m4a', 'poster'],
      ['architecture', '/audio/silo-architecture.m4a', 'poster'],
    ]) {
      await page.click(`[data-video-tab="${id}"]`);
      const state = await page.evaluate(async () => {
        const audio = document.querySelector('[data-stage-audio]');
        const active = document.querySelector('.st-scene-layer.is-active');
        const res = await fetch(audio.getAttribute('src'), { method: 'HEAD' });
        return {
          src: audio.getAttribute('src'),
          scene: active?.getAttribute('data-scene') ?? null,
          status: res.status,
          ticks: document.querySelectorAll('.stage-tick').length,
        };
      });
      if (state.src !== expectedSrc || state.scene !== expectedScene) {
        problems.add(`tab ${id}: unexpected stage state ${JSON.stringify(state)}`);
      }
      if (state.status !== 200) {
        problems.add(`tab ${id}: audio asset returned HTTP ${state.status}`);
      }
      if (state.ticks < 4) {
        problems.add(`tab ${id}: expected chapter ticks, got ${state.ticks}`);
      }
    }

    // Play overview and check layout stability + active tab click does not interrupt playback
    await page.click('#tab-overview');
    const beforeRect = await page.evaluate(() => document.querySelector('[data-stage-viewport]').getBoundingClientRect().toJSON());
    await page.click('[data-video-play]');
    await page.waitForTimeout(220);
    const afterPlay = await page.evaluate(() => ({
      isPlaying: document.querySelector('[data-video-stage]').classList.contains('is-playing'),
      rect: document.querySelector('[data-stage-viewport]').getBoundingClientRect().toJSON(),
    }));
    if (!afterPlay.isPlaying) problems.add('play click did not enter playing state');
    if (Math.abs(beforeRect.height - afterPlay.rect.height) > 1.5 || Math.abs(beforeRect.top - afterPlay.rect.top) > 1.5) {
      problems.add(`stage shifted on play: before=${JSON.stringify(beforeRect)} after=${JSON.stringify(afterPlay.rect)}`);
    }

    // Active tab click preserves playback
    await page.click('#tab-overview');
    if (!(await page.evaluate(() => document.querySelector('[data-video-stage]').classList.contains('is-playing')))) {
      problems.add('clicking active tab interrupted playback');
    }

    // Speed persists across film switch
    await page.click('[data-stage-speed]');
    await page.click('#tab-architecture');
    const persistedRate = await page.evaluate(() => ({
      label: document.querySelector('[data-stage-speed]').textContent,
      rate: document.querySelector('[data-stage-audio]').playbackRate,
      defaultRate: document.querySelector('[data-stage-audio]').defaultPlaybackRate,
    }));
    if (persistedRate.label !== '1.25x' || persistedRate.rate !== 1.25 || persistedRate.defaultRate !== 1.25) {
      problems.add(`speed did not persist across film switch: ${JSON.stringify(persistedRate)}`);
    }

    // Scrubbing updates timeline, renders subtitle, and chapter menu + transcript open cleanly
    await page.click('#tab-overview');
    const scrubBox = await page.locator('[data-stage-scrub]').boundingBox();
    await page.mouse.click(scrubBox.x + scrubBox.width * 0.22, scrubBox.y + scrubBox.height / 2);
    await page.mouse.move(10, 10);
    await page.waitForTimeout(240);
    const scrubState = await page.evaluate(() => ({
      isIdle: document.querySelector('[data-video-stage]').classList.contains('is-idle'),
      subVisible: document.querySelector('[data-stage-subtitle]').classList.contains('is-visible'),
      subText: document.querySelector('[data-stage-subtitle]').textContent,
    }));
    if (scrubState.isIdle || !scrubState.subVisible || !scrubState.subText) {
      problems.add(`scrub check failed: ${JSON.stringify(scrubState)}`);
    }

    await page.click('[data-stage-chapter-btn]');
    const chapterCount = await page.locator('[data-stage-chapter-menu] .stage-chapter-item').count();
    if (chapterCount < 5) problems.add(`chapter menu had only ${chapterCount} items`);
    await page.keyboard.press('Escape');

    await page.click('[data-stage-transcript-btn]');
    const transcriptCount = await page.locator('[data-stage-transcript] .stage-transcript-line').count();
    if (transcriptCount < 6) problems.add(`transcript drawer had only ${transcriptCount} lines`);
    await close();
  }

  // 6. No-JS fallback check
  {
    const { page, close } = await open([1280, 720], { script: false });
    const ok = await page.evaluate(() => {
      const play = document.querySelector('[data-video-play]');
      const controls = document.querySelector('[data-stage-controls]');
      const noscript = document.querySelector('noscript');
      return {
        playDisplay: play ? getComputedStyle(play).display : 'missing',
        controlsDisplay: controls ? getComputedStyle(controls).display : 'missing',
        hasNoscript: Boolean(noscript),
        overflow: document.documentElement.scrollWidth > innerWidth,
      };
    });
    if (ok.playDisplay !== 'none' || ok.controlsDisplay !== 'none' || !ok.hasNoscript || ok.overflow) {
      problems.add(`no-JS check failed: ${JSON.stringify(ok)}`);
    }
    await close();
  }

  // 7. Optional visual captures (desktop light/dark, laptop light/dark, phone light/dark, overview/arch, mid-playback)
  if (values.shots) {
    await mkdir(values.shots, { recursive: true });
    for (const [screen, theme, full, query, suffix] of [
      [[1440, 900], 'light', false, '', 'fold'],
      [[1440, 900], 'light', true, '', 'full'],
      [[1440, 900], 'dark', false, '', 'fold'],
      [[1440, 900], 'dark', true, '', 'full'],
      [[1440, 900], 'light', false, '?watch=overview', 'overview'],
      [[1440, 900], 'dark', false, '?watch=overview', 'overview'],
      [[1440, 900], 'light', false, '?watch=architecture', 'architecture'],
      [[1440, 900], 'dark', false, '?watch=architecture', 'architecture'],
      [[1280, 720], 'light', false, '', 'fold'],
      [[1280, 720], 'dark', false, '', 'fold'],
      [[390, 844], 'light', false, '', 'fold'],
      [[390, 844], 'dark', false, '', 'fold'],
    ]) {
      const { page, close } = await open(screen, { theme, query });
      const tag = `${screen.join('x')}-${theme}-${suffix}.png`;
      await page.screenshot({ path: join(values.shots, tag), fullPage: full });
      await close();
    }

    // Mid-playback frame with fully settled live HTML subtitle (and no stray hover tooltip) in Light and Dark
    for (const theme of ['light', 'dark']) {
      const { page, close } = await open([1440, 900], { theme });
      const scrubBox = await page.locator('[data-stage-scrub]').boundingBox();
      await page.mouse.click(scrubBox.x + scrubBox.width * 0.52, scrubBox.y + scrubBox.height / 2);
      await page.mouse.move(10, 10);
      await page.waitForTimeout(260);
      await page.screenshot({ path: join(values.shots, `1440x900-${theme}-playing.png`), fullPage: false });
      await close();
    }

    // Phone mid-playback frame to verify dedicated caption slot never overlaps the stage
    for (const theme of ['light', 'dark']) {
      const { page, close } = await open([390, 844], { theme });
      const scrubBox = await page.locator('[data-stage-scrub]').boundingBox();
      await page.mouse.click(scrubBox.x + scrubBox.width * 0.22, scrubBox.y + scrubBox.height / 2);
      await page.mouse.move(10, 10);
      await page.waitForTimeout(260);
      await page.screenshot({ path: join(values.shots, `390x844-${theme}-playing.png`), fullPage: false });
      await close();
    }
  }
} finally {
  await browser.close();
}

for (const problem of problems) console.log(`FAIL ${problem}`);
if (problems.size) process.exitCode = 1;
else console.log('home-check passes');
