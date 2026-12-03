#!/usr/bin/env node
// On-demand standalone 1080p MP4 exporter for any Silo sculpture film (zero corner watermarks).
// Usage:
//   node scripts/export-video.mjs <overview|architecture|announcement> [--theme dark|light] [--fps 60] [--browser auto|chromium|webkit|firefox] [--nosubs] [--out <path.mp4>]

import { mkdir } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { spawn } from 'node:child_process';
import { createServer } from 'vite';
import { chromium, firefox, webkit } from 'playwright-core';

const websiteDir = fileURLToPath(new URL('..', import.meta.url));
const VALID_FILMS = ['overview', 'architecture', 'announcement'];
const BROWSERS = { chromium, webkit, firefox };

const { values, positionals } = parseArgs({
  allowPositionals: true,
  options: {
    theme: { type: 'string', default: 'dark' },
    fps: { type: 'string', default: '60' },
    browser: { type: 'string', default: 'auto' },
    nosubs: { type: 'boolean', default: false },
    out: { type: 'string' },
  },
});

const film = positionals[0] ?? 'overview';
if (!VALID_FILMS.includes(film)) {
  console.error(`Unknown film "${film}". Choose one of: ${VALID_FILMS.join(', ')}`);
  process.exit(1);
}
const theme = values.theme === 'light' ? 'light' : 'dark';
const fps = Math.max(24, Math.min(60, Number.parseInt(values.fps, 10) || 60));
const outPath = resolve(values.out ?? join(websiteDir, 'dist', 'exports', `silo-${film}-${theme}.mp4`));
const audioPath = join(websiteDir, 'public', 'audio', `silo-${film}.m4a`);

async function launchBrowser(choice) {
  const order = choice === 'auto' ? ['chromium', 'webkit', 'firefox'] : [choice];
  const errors = [];
  for (const name of order) {
    if (!(name in BROWSERS)) {
      throw new Error(`Unknown browser "${name}". Choose one of: auto, ${Object.keys(BROWSERS).join(', ')}`);
    }
    try {
      const instance = await BROWSERS[name].launch();
      return { name, instance };
    } catch (err) {
      errors.push(`${name}: ${err instanceof Error ? err.message.split('\n')[0] : String(err)}`);
    }
  }
  throw new Error(`Could not launch any Playwright browser:\n  ${errors.join('\n  ')}`);
}

const server = await createServer({
  root: websiteDir,
  server: { host: '127.0.0.1', port: 0, hmr: false, watch: null },
  logLevel: 'silent',
});
await server.listen();

const address = server.httpServer.address();
const port = typeof address === 'object' && address ? address.port : 4173;
const url = `http://127.0.0.1:${port}/export.html?film=${film}&theme=${theme}${values.nosubs ? '&nosubs=1' : ''}`;

const { name: browserName, instance: browser } = await launchBrowser(values.browser);
try {
  const page = await browser.newPage({ viewport: { width: 1920, height: 1080 }, deviceScaleFactor: 1 });
  await page.goto(url, { waitUntil: 'networkidle' });
  await page.evaluate(() => document.fonts.ready);
  await page.waitForFunction(() => window.__exportReady === true);

  const duration = await page.evaluate(() => window.__exportDuration);
  const totalFrames = Math.ceil(duration * fps);
  await mkdir(dirname(outPath), { recursive: true });

  console.log(`Exporting ${film} (${theme}, ${fps}fps, ${totalFrames} frames, ${browserName}) -> ${outPath}`);

  const ffmpeg = spawn(
    'ffmpeg',
    [
      '-y',
      '-v', 'error',
      '-f', 'image2pipe',
      '-vcodec', 'png',
      '-r', String(fps),
      '-i', 'pipe:0',
      '-i', audioPath,
      '-c:v', 'libx264',
      '-preset', 'medium',
      '-crf', '18',
      '-pix_fmt', 'yuv420p',
      '-c:a', 'copy',
      '-movflags', '+faststart',
      outPath,
    ],
    { stdio: ['pipe', 'inherit', 'inherit'] },
  );

  const ffmpegDone = new Promise((res, rej) => {
    ffmpeg.on('exit', (code) => (code === 0 ? res() : rej(new Error(`ffmpeg exited with ${code}`))));
    ffmpeg.on('error', rej);
  });

  for (let frame = 0; frame < totalFrames; frame++) {
    const t = frame / fps;
    await page.evaluate((time) => window.renderAt(time), t);
    const png = await page.screenshot({ type: 'png' });
    if (!ffmpeg.stdin.write(png)) {
      await new Promise((res) => ffmpeg.stdin.once('drain', res));
    }
    if (frame > 0 && frame % (fps * 10) === 0) {
      console.log(`  ${Math.round((frame / totalFrames) * 100)}% (${frame}/${totalFrames})`);
    }
  }
  ffmpeg.stdin.end();
  await ffmpegDone;
  console.log(`Done: ${outPath}`);
} finally {
  await browser.close();
  await server.close();
}
