import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { VIDEO_ORDER, VIDEOS, formatClock, mountStage, videoFromQuery } from './home';

const read = (file: string) => readFileSync(join(process.cwd(), file), 'utf8');
const html = read('index.html');
const css = read('src/style.css');
const script = ['src/home.ts', 'src/bands/index.ts', 'src/bands/runtime.ts', 'src/bands/marks.ts', 'src/bands/compare.ts', 'src/bands/primitives.ts', 'src/bands/core.ts']
  .map(read)
  .join('\n');
const theme = read('public/theme.js');
const workshop = read('workshop/index.html');
const filmSources = [
  read('src/trilogy/films/overview.ts'),
  read('src/trilogy/films/architecture.ts'),
  read('src/trilogy/films/announcement.ts'),
];

const HEADLINE = 'Computers for agents, built on deterministic primitives.';
const DESCRIPTION =
  'Silo runs your usual agents and tools in isolated macOS and Linux computers, sitting outside their reach as a composable base.';

const parse = (source: string) => new DOMParser().parseFromString(source, 'text/html');
const doc = parse(html);
const text = (selector: string, from: Document = doc) =>
  [...from.querySelectorAll(selector)].map((node) => node.textContent?.replace(/\s+/g, ' ').trim());

afterEach(() => {
  vi.restoreAllMocks();
  window.localStorage.clear();
  document.body.innerHTML = '';
  window.history.replaceState(null, '', '/');
});

describe('the home page', () => {
  it('leads with the headline, pitch and metadata, and is titled Silo', () => {
    expect(text('h1')).toEqual([HEADLINE]);
    expect(text('.pitch span')).toEqual([
      'Silo runs your usual agents and tools in isolated macOS and Linux computers, sitting outside their reach as a composable base.',
    ]);
    expect(doc.querySelector('meta[name="description"]')?.getAttribute('content')).toBe(DESCRIPTION);
    expect(doc.querySelector('meta[property="og:description"]')?.getAttribute('content')).toBe(DESCRIPTION);
    expect(doc.title).toBe('Silo');
    expect(doc.querySelector('meta[property="og:title"]')?.getAttribute('content')).toBe('Silo');
  });

  it('sits in the hairline frame: hero, compare, primitives, core, closing and notice, each a joint row', () => {
    expect(doc.querySelector('body > .page-shell > header.site-header.joint')).not.toBeNull();
    expect(doc.querySelector('body > .page-shell > footer.site-footer.joint')).not.toBeNull();
    const blocks = [...doc.querySelectorAll('main > *')].map((node) => `${node.tagName}.${node.className}`);
    expect(blocks).toEqual(['SECTION.hero joint', 'SECTION.compare joint', 'SECTION.primitives joint', 'SECTION.core joint', 'SECTION.closing joint', 'DIV.notice joint']);
    expect(doc.querySelector('.strip, .band, .spec-strip, .explorer, [data-instrument], .axis, .steps')).toBeNull();
    expect(html).not.toMatch(/zero lock-in/);
    // the hero's stage keeps its own canvas; nothing below docks it
    expect(doc.querySelectorAll('[data-stage-canvas]')).toHaveLength(1);
    expect(doc.querySelector('[data-video-stage] [data-stage-viewport] [data-stage-canvas]')).not.toBeNull();
    expect([...doc.querySelectorAll('script[type="module"]')].map((node) => node.getAttribute('src'))).toEqual(['/src/home.ts']);
  });

  it('ships all walkthrough audio tracks in public/audio/ with no legacy MP4 embeds', () => {
    for (const id of VIDEO_ORDER) {
      const entry = VIDEOS[id];
      expect(existsSync(join(process.cwd(), 'public', entry.audioSrc)), entry.audioSrc).toBe(true);
    }
    expect(existsSync(join(process.cwd(), 'public/audio/silo-announcement.m4a'))).toBe(true);
    expect(doc.querySelector('video')).toBeNull();
    const audio = doc.querySelector<HTMLAudioElement>('[data-stage-audio]')!;
    expect(audio.getAttribute('src')).toBe(VIDEOS.overview.audioSrc);
    expect(text('[data-video-tab] .reel-name')).toEqual(['Product overview', 'Technical overview']);
    expect(text('[data-video-tab] .reel-time')).toEqual(['2:41', '4:21']);
  });

  it('keeps domain policy like spend budgets and package age in the extensions band, not the core rules card', () => {
    const rulesCardText = doc.querySelector('[data-prim="2"]')?.textContent ?? '';
    expect(rulesCardText).not.toMatch(/spend|package age|\$25/i);
    const extLead = doc.querySelector('#extensions .band-lead')?.textContent ?? '';
    expect(extLead).toMatch(/budgets/i);
    expect(extLead).toMatch(/deploy guards/i);
    expect(doc.querySelector('main')?.textContent ?? '').not.toMatch(/\bjbd2\b|boundary TLS/i);
  });

  it('compares today and with Silo on one slider that starts halfway, moved by pointer, keys or two one-sided modes', () => {
    expect(text('#compare-title')).toEqual(['Control the agent cannot reach']);
    const grip = doc.querySelector('[data-compare] [role="slider"]')!;
    expect(grip.getAttribute('tabindex')).toBe('0');
    expect([grip.getAttribute('aria-valuemin'), grip.getAttribute('aria-valuemax'), grip.getAttribute('aria-valuenow')]).toEqual(['0', '100', '50']);
    expect(grip.getAttribute('aria-label')).toBe('Today and with Silo');
    expect(text('[data-compare-modes] button')).toEqual(['Today', 'With Silo']);
    expect([...doc.querySelectorAll('[data-compare-modes] button')].map((b) => [b.getAttribute('data-split'), b.getAttribute('aria-pressed')])).toEqual([
      ['0.92', 'false'],
      ['0.08', 'false'],
    ]);
    // the comparison lives in the scene; no caption strip explains it
    expect(doc.querySelector('.compare-captions, .caption')).toBeNull();
  });

  it('shows four primitives as tabs over one canvas, each one or two plain sentences, with no bar under it', () => {
    const tabs = [...doc.querySelectorAll('.prim-deck [role="tab"]')];
    expect(tabs.map((t) => t.querySelector('.prim-name')?.textContent)).toEqual(['Computers', 'Outside record', 'Boundary & secrets', 'Rewind & forks']);
    expect(tabs.map((t) => t.getAttribute('aria-selected'))).toEqual(['true', 'false', 'false', 'false']);
    for (const t of tabs) expect(t.getAttribute('aria-controls')).toBe('prim-panel');
    for (const body of text('.prim-body')) expect((body ?? '').split(/(?<=\.)\s/).length).toBeLessThanOrEqual(2);
    expect(text('#prim-body-1')).toEqual(['Disk and network facts, append-only and hash-chained. Reports told from inside are kept apart.']);
    expect(doc.querySelector('#prim-panel[role="tabpanel"] [data-prim-canvas]')).not.toBeNull();
    expect(doc.querySelector('.prim-bar, [data-prim-prev], [data-prim-next], .key')).toBeNull();
  });

  it('ends on extensions over a small core, then one plain closing action with no mark beside it', () => {
    expect(text('#core-title')).toEqual(['Extensions on a small core']);
    expect(doc.querySelector('#extensions .band-head .band-lead')).not.toBeNull();
    expect(doc.querySelector('.core-tag, .core-contract, .core-eg')).toBeNull();
    expect(doc.querySelector('[data-core-canvas]')).not.toBeNull();
    expect(text('#deeper .closing-body')).toEqual(['See the architecture map, the guarantees checked in code and the open decisions in the Workshop.']);
    expect(text('#deeper .button span')).toEqual(['Open Workshop']);
    expect(doc.querySelector('#deeper svg:not(.go)')).toBeNull();
    expect(doc.querySelector('.notice .notice-dot')).not.toBeNull();
    expect(css).not.toMatch(/warn-wash/);
    // shadows come from tokens that stay dark in both themes, never from the ink colour
    expect(css).not.toMatch(/box-shadow:[^;]*var\(--ink\)/);
  });

  it('draws canvas labels as text on a halo, never as boxes', () => {
    expect(script).not.toMatch(/\bplate\(/);
    expect(script).not.toMatch(/factNode|roundRect\([^)]*\)[^;]*;\s*P\.fill\(pal\.paper/);
  });

  it('has the shared header and footer navigation', () => {
    const links = [...doc.querySelectorAll('.site-header nav a')];
    expect(links.map((link) => link.textContent?.trim())).toEqual(['Workshop', 'GitHub']);
    expect(links.map((link) => link.getAttribute('href'))).toEqual(['/workshop', 'https://github.com/amontlabs/silo']);
    expect(text('.site-footer nav a')).toEqual(['Workshop', 'GitHub', 'Report an issue']);
  });

  it('uses only bundled glyphs and respects the writing guide vocabulary', () => {
    expect(html).not.toMatch(/[↗↑→✓≥]/);
    const bodyText = doc.querySelector('main')?.textContent ?? '';
    expect(bodyText).not.toMatch(/sandbox|\bsafe\b|\bsecure\b|\bproven\b|dashboard|monitor|observab|operating system for agents|\broot\b/i);
  });

  it('takes every colour in main, style.css, home.ts and trilogy films from theme CSS variables', () => {
    const mainMarkup = html.slice(html.indexOf('<main'));
    expect(mainMarkup).not.toMatch(/(?:fill|stroke|style)="[^"]*#[0-9a-f]{3,8}/i);
    expect(script).not.toMatch(/#[0-9a-f]{3,8}\b|rgba?\(/i);
    expect(css.replace(/\/\*[\s\S]*?\*\//g, '')).not.toMatch(/#[0-9a-f]{3,8}\b|rgba?\(|hsla?\(/i);
    for (const src of filmSources) {
      expect(src).not.toMatch(/(?:fill|stroke|color|background|stop-color|border[^:]*)\s*[:=]\s*["']?[^"']*#[0-9a-f]{3,8}\b|rgba?\(/i);
      expect(src).not.toMatch(/corner-mark|corner-tag/i);
    }
  });

  it('keeps no unused class or id selectors in src/style.css', () => {
    const usedClasses = new Set([
      ...[...html.matchAll(/class="([^"]*)"/g)].flatMap((match) => match[1].split(/\s+/)),
      ...[...script.matchAll(/['"`.]([a-z][\w-]*)/g)].map((match) => match[1]),
      'has-js',
    ]);
    const usedIds = new Set([...html.matchAll(/id="([^"]*)"/g)].map((match) => match[1]));
    const selectors = css.replace(/\/\*[\s\S]*?\*\//g, '').match(/[^{}]+(?=\{)/g) ?? [];
    const unused = selectors
      .filter((selector) => !selector.trim().startsWith('@'))
      .flatMap((selector) => [...selector.matchAll(/([.#])([A-Za-z][\w-]*)/g)])
      .filter(([, kind, name]) => (kind === '.' ? !usedClasses.has(name) : !usedIds.has(name)))
      .map(([whole]) => whole);
    expect([...new Set(unused)]).toEqual([]);
  });

  it('gives a shared link a valid 1200 x 630 PNG share image', () => {
    const content = (selector: string) => doc.querySelector(selector)?.getAttribute('content');
    expect(content('meta[property="og:image"]')).toBe('https://silo.amontlabs.com/og.png');
    expect(content('meta[name="twitter:card"]')).toBe('summary_large_image');
    const image = readFileSync(join(process.cwd(), 'public/og.png'));
    expect(image.subarray(1, 4).toString('latin1')).toBe('PNG');
    expect([image.readUInt32BE(16), image.readUInt32BE(20)]).toEqual([1200, 630]);
    expect([content('meta[property="og:image:width"]'), content('meta[property="og:image:height"]')]).toEqual(['1200', '630']);
  });

  it('never hides the page while fonts load, and preloads only the serif italic, sans and mono it shows first', () => {
    for (const page of [html, workshop]) {
      expect(page).not.toMatch(/fonts-pending|visibility:\s*hidden/);
      const preloaded = [...parse(page).querySelectorAll('link[rel="preload"][as="font"]')].map((link) => link.getAttribute('href') as string);
      expect([...preloaded].sort()).toEqual([
        '/fonts/ibm-plex-mono-400-normal.woff2',
        '/fonts/ibm-plex-sans-400-normal.woff2',
        '/fonts/ibm-plex-serif-400-italic.woff2',
      ]);
      for (const href of preloaded) expect(existsSync(join(process.cwd(), 'public', href))).toBe(true);
    }
    const faces = read('public/fonts/fonts.css');
    expect(faces).toMatch(/font-display: swap/);
    expect(faces).toMatch(/Plex Serif Fallback/);
    // display titles are the serif italic, in ink
    expect(css).toMatch(/\.hero h1 \{\s*font: italic 400 38px\/1\.14 var\(--serif\);/);
  });

  it('draws the Collimator mark, with its core in the theme accent, on both pages and as the icon', () => {
    for (const page of [html, workshop]) {
      const symbol = parse(page).querySelector('symbol#silo');
      expect(symbol?.getAttribute('viewBox')).toBe('8 8 48 48');
      expect(symbol?.querySelectorAll('path')).toHaveLength(2);
      expect(symbol?.querySelector('polygon')?.getAttribute('points')).toBe('32,24 40,32 32,40 24,32');
      expect(symbol?.innerHTML ?? '').not.toMatch(/#[0-9a-f]{3,8}/i);
    }
    const icon = read('public/favicon.svg');
    expect(icon).toContain('M18 8H29V19L16 32L29 45V56H18L8 46V18Z');
    expect(icon).toContain('prefers-color-scheme: dark');
  });

  it('keeps the theme picker consistent with the Workshop page', () => {
    expect(theme).not.toMatch(/iframe|postMessage|data-dark-source/);
    expect(html).toContain('data-theme-picker');
    expect(workshop).toContain('data-theme-picker');
  });
});

describe('live trilogy stage', () => {
  const setup = (search = '') => {
    window.history.replaceState(null, '', `/${search}`);
    document.body.innerHTML = parse(html).body.innerHTML;
    const audio = document.querySelector<HTMLAudioElement>('[data-stage-audio]')!;
    const playSpy = vi.spyOn(audio, 'play').mockImplementation(() => Promise.resolve());
    const pauseSpy = vi.spyOn(audio, 'pause').mockImplementation(() => {});
    const loadSpy = vi.spyOn(audio, 'load').mockImplementation(() => {});
    const scrollSpy = vi.fn();
    document.querySelector<HTMLElement>('[data-video-stage]')!.scrollIntoView = scrollSpy;
    const controller = mountStage(document.body)!;
    return { controller, audio, playSpy, pauseSpy, loadSpy, scrollSpy };
  };

  it('formats playback timestamps and parses ?watch= safely', () => {
    expect(formatClock(0)).toBe('0:00');
    expect(formatClock(59.8)).toBe('0:59');
    expect(formatClock(308)).toBe('5:08');
    expect(videoFromQuery('')).toBe('overview');
    expect(videoFromQuery('?watch=overview')).toBe('overview');
    expect(videoFromQuery('?watch=architecture')).toBe('architecture');
    expect(videoFromQuery('?watch=unknown')).toBe('overview');
  });

  it('mounts the live vector stage with zero corner watermarks and opens on ?watch=', () => {
    const { controller, audio } = setup('?watch=architecture');
    expect(controller.active()).toBe('architecture');
    expect(audio.getAttribute('src')).toBe(VIDEOS.architecture.audioSrc);
    expect(document.querySelector('.trilogy-root.is-blueprint')).toBeNull();
    expect(document.querySelector('.st-scene-layer.is-active')).not.toBeNull();
    expect(document.querySelector('#corner-mark, #corner-tag')).toBeNull();
    expect(document.querySelector('#tab-architecture')?.getAttribute('aria-selected')).toBe('true');
    expect(document.querySelector('#tab-overview')?.getAttribute('aria-selected')).toBe('false');
    controller.destroy();
  });

  it('switches films on tab click and keyboard arrows and keeps the URL in sync', () => {
    const { controller, audio } = setup();
    document.querySelector<HTMLButtonElement>('#tab-architecture')!.click();
    expect(controller.active()).toBe('architecture');
    expect(audio.getAttribute('src')).toBe(VIDEOS.architecture.audioSrc);
    expect(window.location.search).toBe('?watch=architecture');
    expect(document.querySelectorAll('.stage-tick').length).toBeGreaterThan(5);

    document.querySelector<HTMLButtonElement>('#tab-architecture')!.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }));
    expect(controller.active()).toBe('overview');
    expect(window.location.search).toBe('');

    document.querySelector<HTMLButtonElement>('#tab-overview')!.dispatchEvent(new KeyboardEvent('keydown', { key: 'End', bubbles: true }));
    expect(controller.active()).toBe('architecture');
    expect(window.location.search).toBe('?watch=architecture');

    document.querySelector<HTMLButtonElement>('#tab-architecture')!.dispatchEvent(new KeyboardEvent('keydown', { key: 'Home', bubbles: true }));
    expect(controller.active()).toBe('overview');
    expect(window.location.search).toBe('');
    controller.destroy();
  });

  it('drives play, seek, subtitles, speed, mute and end-card advance cleanly', () => {
    const { controller, audio, playSpy } = setup();
    const stage = document.querySelector<HTMLElement>('[data-video-stage]')!;
    const ended = document.querySelector<HTMLElement>('[data-video-ended]')!;
    const nextBtn = document.querySelector<HTMLButtonElement>('[data-video-next]')!;
    const workshopLink = document.querySelector<HTMLAnchorElement>('[data-video-workshop]')!;
    const sub = document.querySelector<HTMLElement>('[data-stage-subtitle]')!;
    const ccBtn = document.querySelector<HTMLButtonElement>('[data-stage-cc]')!;
    const speedBtn = document.querySelector<HTMLButtonElement>('[data-stage-speed]')!;
    const muteBtn = document.querySelector<HTMLButtonElement>('[data-stage-mute]')!;

    document.querySelector<HTMLButtonElement>('[data-video-play]')!.click();
    expect(stage.classList.contains('is-playing')).toBe(true);
    expect(playSpy).toHaveBeenCalledTimes(1);

    controller.seek(7.0);
    expect(sub.textContent).toBe('Instructions get silently ignored.');
    expect(sub.classList.contains('is-visible')).toBe(true);

    ccBtn.click();
    expect(ccBtn.getAttribute('aria-pressed')).toBe('false');
    expect(sub.classList.contains('is-visible')).toBe(false);

    speedBtn.click();
    expect(speedBtn.textContent).toBe('1.25x');
    expect(audio.playbackRate).toBe(1.25);
    expect(audio.defaultPlaybackRate).toBe(1.25);

    // Clicking the already-active tab does not interrupt playback or reset position
    document.querySelector<HTMLButtonElement>('#tab-overview')!.click();
    expect(stage.classList.contains('is-playing')).toBe(true);

    // Chapter menu opens and jumps to a chosen chapter
    const chapterBtn = document.querySelector<HTMLButtonElement>('[data-stage-chapter-btn]')!;
    const chapterMenu = document.querySelector<HTMLElement>('[data-stage-chapter-menu]')!;
    chapterBtn.click();
    expect(chapterMenu.hidden).toBe(false);
    const items = [...chapterMenu.querySelectorAll<HTMLButtonElement>('.stage-chapter-item')];
    expect(items.length).toBe(6);
    items[2].click();
    expect(chapterMenu.hidden).toBe(true);
    expect(document.querySelector('[data-stage-scrub]')?.getAttribute('aria-valuetext')).toContain('Keys and the boundary');

    // Slider PageDown/PageUp jumps chapters cleanly
    const scrub = document.querySelector<HTMLElement>('[data-stage-scrub]')!;
    scrub.dispatchEvent(new KeyboardEvent('keydown', { key: 'PageUp', bubbles: true }));
    expect(scrub.getAttribute('aria-valuetext')).toContain('Outside record');

    // Transcript drawer opens and lets clicking a line jump straight there
    ccBtn.click(); // re-enable subtitles before verifying caption cue on transcript jump
    const transcriptBtn = document.querySelector<HTMLButtonElement>('[data-stage-transcript-btn]')!;
    const transcriptEl = document.querySelector<HTMLElement>('[data-stage-transcript]')!;
    transcriptBtn.click();
    expect(transcriptEl.hidden).toBe(false);
    const lines = [...transcriptEl.querySelectorAll<HTMLButtonElement>('.stage-transcript-line')];
    expect(lines.length).toBeGreaterThan(6);
    lines[2].click();
    expect(sub.textContent).toBe('Silo moves control outside.');

    muteBtn.click();
    expect(audio.muted).toBe(true);
    expect(muteBtn.getAttribute('aria-pressed')).toBe('true');

    audio.dispatchEvent(new Event('ended'));
    expect(stage.classList.contains('is-ended')).toBe(true);
    expect(ended.hidden).toBe(false);
    expect(nextBtn.hidden).toBe(false);
    expect(workshopLink.hidden).toBe(true);

    nextBtn.click();
    expect(controller.active()).toBe('architecture');
    expect(stage.classList.contains('is-playing')).toBe(true);
    // Speed persists across film switch (both playbackRate and defaultPlaybackRate)
    expect(audio.playbackRate).toBe(1.25);
    expect(audio.defaultPlaybackRate).toBe(1.25);
    expect(playSpy).toHaveBeenCalledTimes(2);

    audio.dispatchEvent(new Event('ended'));
    expect(nextBtn.hidden).toBe(true);
    expect(workshopLink.hidden).toBe(false);
    controller.destroy();
  });

  it('falls back to visual clock with captions forced on if audio fails', async () => {
    window.history.replaceState(null, '', '/');
    document.body.innerHTML = parse(html).body.innerHTML;
    const audio = document.querySelector<HTMLAudioElement>('[data-stage-audio]')!;
    vi.spyOn(audio, 'play').mockImplementation(() => Promise.reject(new Error('decode failed')));
    vi.spyOn(audio, 'pause').mockImplementation(() => {});
    const controller = mountStage(document.body)!;

    const ccBtn = document.querySelector<HTMLButtonElement>('[data-stage-cc]')!;
    const muteBtn = document.querySelector<HTMLButtonElement>('[data-stage-mute]')!;
    const stage = document.querySelector<HTMLElement>('[data-video-stage]')!;

    // Turn captions off first, then trigger audio error + play
    ccBtn.click();
    expect(ccBtn.getAttribute('aria-pressed')).toBe('false');
    audio.dispatchEvent(new Event('error'));
    document.querySelector<HTMLButtonElement>('[data-video-play]')!.click();
    await Promise.resolve();

    expect(stage.classList.contains('is-playing')).toBe(true);
    expect(ccBtn.getAttribute('aria-pressed')).toBe('true');
    expect(muteBtn.disabled).toBe(true);
    controller.destroy();
  });
});
