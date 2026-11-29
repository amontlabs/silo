import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { VIDEO_ORDER, VIDEOS, mountStage, videoFromQuery } from './home';

const read = (file: string) => readFileSync(join(process.cwd(), file), 'utf8');
const html = read('index.html');
const css = read('src/style.css');
const script = read('src/home.ts');
const theme = read('public/theme.js');
const workshop = read('workshop/index.html');

const HEADLINE = 'Your agents work at full speed in computers of their own.';
const DESCRIPTION =
  'Run agents unmodified in isolated macOS and Linux computers on your Mac, with rules, secrets, records and rewind enforced from outside.';

const parse = (source: string) => new DOMParser().parseFromString(source, 'text/html');
const doc = parse(html);
const text = (selector: string, from: Document = doc) =>
  [...from.querySelectorAll(selector)].map((node) => node.textContent?.replace(/\s+/g, ' ').trim());

afterEach(() => {
  vi.restoreAllMocks();
  document.body.innerHTML = '';
  window.history.replaceState(null, '', '/');
});

describe('the home page', () => {
  it('leads with the headline, pitch and metadata, and is titled Silo', () => {
    expect(text('h1')).toEqual([HEADLINE]);
    expect(text('.pitch span')).toEqual([
      'Run agents unmodified in isolated macOS and Linux computers on your Mac, with zero prompts inside.',
      'Your rules, secrets, records and rewind are enforced from outside, where nothing inside can reach.',
    ]);
    expect(doc.querySelector('meta[name="description"]')?.getAttribute('content')).toBe(DESCRIPTION);
    expect(doc.querySelector('meta[property="og:description"]')?.getAttribute('content')).toBe(DESCRIPTION);
    expect(doc.title).toBe('Silo');
    expect(doc.querySelector('meta[property="og:title"]')?.getAttribute('content')).toBe('Silo');
  });

  it('orders the Workshop strip, hero video stage, shift, features, extensions, deeper links and notice', () => {
    const blocks = [...doc.querySelectorAll('main > *')].map((node) => `${node.tagName}.${node.className.split(' ')[0]}`);
    expect(blocks).toEqual([
      'A.strip',
      'SECTION.hero',
      'SECTION.band',
      'SECTION.band',
      'SECTION.band',
      'SECTION.band',
      'DIV.notice',
    ]);
    expect([...doc.querySelectorAll('main > section[id]')].map((el) => el.id)).toEqual([
      'model',
      'features',
      'extensions',
      'deeper',
    ]);
    expect(doc.querySelector('main > a.strip')?.getAttribute('href')).toBe('/workshop');
    expect([...doc.querySelectorAll('script[type="module"]')].map((node) => node.getAttribute('src'))).toEqual(['/src/home.ts']);
  });

  it('ships all three trilogy videos and poster images in public/videos/', () => {
    for (const id of VIDEO_ORDER) {
      const entry = VIDEOS[id];
      expect(existsSync(join(process.cwd(), 'public', entry.src)), entry.src).toBe(true);
      expect(existsSync(join(process.cwd(), 'public', entry.poster)), entry.poster).toBe(true);
    }
    const video = doc.querySelector<HTMLVideoElement>('[data-video-player]')!;
    expect(video.getAttribute('src')).toBe(VIDEOS.teaser.src);
    expect(video.getAttribute('poster')).toBe(VIDEOS.teaser.poster);
    expect(video.hasAttribute('controls')).toBe(true);
    expect(text('[data-video-tab] .reel-name')).toEqual(['First sight', 'Product overview', 'Technical overview']);
    expect(text('[data-video-tab] .reel-time')).toEqual(['0:59', '5:20', '4:13']);
  });

  it('keeps domain policy like spend budgets and package age in the extensions band, not the core rules card', () => {
    const featCards = [...doc.querySelectorAll('.feat-grid > li.feat-card')];
    const rulesCardText = featCards[2]?.textContent ?? '';
    expect(rulesCardText).not.toMatch(/spend|package age|\$25/i);
    const extLead = doc.querySelector('#extensions .band-lead')?.textContent ?? '';
    expect(extLead).toMatch(/spend budgets/i);
    expect(extLead).toMatch(/package-age/i);
    expect(doc.querySelector('main')?.textContent ?? '').not.toMatch(/\bjbd2\b|boundary TLS/i);
  });

  it('presents the auto-mode shift, six feature cards, three explicit example extensions and deeper actions', () => {
    expect(text('.cmp-label')).toEqual(['auto-mode on your laptop', 'silo on your Mac']);
    expect(text('.feat-grid .card-tag')).toEqual([
      'native & desktops',
      'outside record',
      'rules & precautions',
      'secrets',
      'rewind & forks',
      'recipes & sharing',
    ]);
    expect(doc.querySelectorAll('.feat-grid > li.feat-card')).toHaveLength(6);
    expect(doc.querySelectorAll('.feat-grid .diagram svg[aria-hidden="true"]')).toHaveLength(6);

    expect(text('.ext-subhead')).toEqual(['Example extensions you can build on Silo']);
    expect(text('.ext-grid .ext-badge')).toEqual(['example 01', 'example 02', 'example 03']);
    expect(text('.ext-grid h3')).toEqual(['Auto-mode, inverted', 'Said vs. done', 'Deploy & transaction guard']);
    expect(doc.querySelectorAll('.ext-grid .diagram svg[aria-hidden="true"]')).toHaveLength(3);

    expect(text('.deeper-grid h3')).toEqual(['Product overview', 'Technical overview', 'The Silo Workshop']);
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

  it('takes every colour in main, style.css and home.ts from theme CSS variables', () => {
    const mainMarkup = html.slice(html.indexOf('<main'));
    expect(mainMarkup).not.toMatch(/(?:fill|stroke|style)="[^"]*#[0-9a-f]{3,8}/i);
    expect(script).not.toMatch(/#[0-9a-f]{3,8}\b/i);
    expect(css.replace(/\/\*[\s\S]*?\*\//g, '')).not.toMatch(/#[0-9a-f]{3,8}\b|rgba?\(|hsla?\(/i);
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

  it('waits only for fonts it preloads', () => {
    const waited = [...(html.match(/const faces = \[(.*?)\];/)?.[1].matchAll(/'((?:italic )?)\d+px "IBM Plex (\w+)"'/g) ?? [])].map(
      ([, italic, family]) => `/fonts/ibm-plex-${family.toLowerCase()}-400-${italic ? 'italic' : 'normal'}.woff2`,
    );
    const preloaded = [...doc.querySelectorAll('link[rel="preload"][as="font"]')].map((link) => link.getAttribute('href') as string);
    expect(waited).toHaveLength(4);
    expect([...preloaded].sort()).toEqual([...waited].sort());
    for (const href of preloaded) expect(existsSync(join(process.cwd(), 'public', href))).toBe(true);
  });

  it('keeps the theme picker consistent with the Workshop page', () => {
    expect(theme).not.toMatch(/iframe|postMessage|data-dark-source/);
    expect(html).toContain('data-theme-picker');
    expect(workshop).toContain('data-theme-picker');
  });
});

describe('trilogy video stage', () => {
  const setup = (search = '') => {
    window.history.replaceState(null, '', `/${search}`);
    document.body.innerHTML = parse(html).body.innerHTML;
    const player = document.querySelector<HTMLVideoElement>('[data-video-player]')!;
    const playSpy = vi.spyOn(player, 'play').mockImplementation(() => Promise.resolve());
    const pauseSpy = vi.spyOn(player, 'pause').mockImplementation(() => {});
    const loadSpy = vi.spyOn(player, 'load').mockImplementation(() => {});
    const scrollSpy = vi.fn();
    document.querySelector<HTMLElement>('[data-video-stage]')!.scrollIntoView = scrollSpy;
    const controller = mountStage(document.body)!;
    return { controller, player, playSpy, pauseSpy, loadSpy, scrollSpy };
  };

  it('parses the initial video from the query string safely', () => {
    expect(videoFromQuery('')).toBe('teaser');
    expect(videoFromQuery('?watch=overview')).toBe('overview');
    expect(videoFromQuery('?watch=architecture')).toBe('architecture');
    expect(videoFromQuery('?watch=unknown')).toBe('teaser');
  });

  it('opens on the video named by ?watch=', () => {
    const { controller, player } = setup('?watch=architecture');
    expect(controller.active()).toBe('architecture');
    expect(player.getAttribute('src')).toBe(VIDEOS.architecture.src);
    expect(player.getAttribute('poster')).toBe(VIDEOS.architecture.poster);
    expect(document.querySelector('#tab-architecture')?.getAttribute('aria-selected')).toBe('true');
    expect(document.querySelector('#tab-teaser')?.getAttribute('aria-selected')).toBe('false');
  });

  it('switches videos on tab click and keyboard arrows and keeps the URL in sync', () => {
    const { controller, player } = setup();
    document.querySelector<HTMLButtonElement>('#tab-overview')!.click();
    expect(controller.active()).toBe('overview');
    expect(player.getAttribute('src')).toBe(VIDEOS.overview.src);
    expect(window.location.search).toBe('?watch=overview');

    document.querySelector<HTMLButtonElement>('#tab-overview')!.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }));
    expect(controller.active()).toBe('architecture');
    expect(window.location.search).toBe('?watch=architecture');

    document.querySelector<HTMLButtonElement>('#tab-architecture')!.dispatchEvent(new KeyboardEvent('keydown', { key: 'Home', bubbles: true }));
    expect(controller.active()).toBe('teaser');
    expect(window.location.search).toBe('');
  });

  it('starts playback, shows the next-film end card when finished, and advances cleanly', () => {
    const { controller, player, playSpy } = setup();
    const stage = document.querySelector<HTMLElement>('[data-video-stage]')!;
    const ended = document.querySelector<HTMLElement>('[data-video-ended]')!;
    const nextBtn = document.querySelector<HTMLButtonElement>('[data-video-next]')!;
    const workshopLink = document.querySelector<HTMLAnchorElement>('[data-video-workshop]')!;

    document.querySelector<HTMLButtonElement>('[data-video-play]')!.click();
    expect(stage.classList.contains('is-playing')).toBe(true);
    expect(playSpy).toHaveBeenCalledTimes(1);

    player.dispatchEvent(new Event('ended'));
    expect(stage.classList.contains('is-ended')).toBe(true);
    expect(ended.hidden).toBe(false);
    expect(nextBtn.hidden).toBe(false);
    expect(workshopLink.hidden).toBe(true);

    nextBtn.click();
    expect(controller.active()).toBe('overview');
    expect(stage.classList.contains('is-playing')).toBe(true);
    expect(playSpy).toHaveBeenCalledTimes(2);

    controller.select('architecture', { autoplay: false });
    player.dispatchEvent(new Event('ended'));
    expect(nextBtn.hidden).toBe(true);
    expect(workshopLink.hidden).toBe(false);
  });

  it('jumps from the deeper section to the requested video and starts playing', () => {
    const { controller, playSpy, scrollSpy } = setup();
    document.querySelector<HTMLButtonElement>('[data-jump-video="architecture"]')!.click();
    expect(controller.active()).toBe('architecture');
    expect(scrollSpy).toHaveBeenCalledTimes(1);
    expect(playSpy).toHaveBeenCalledTimes(1);
  });
});
