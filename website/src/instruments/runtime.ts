// The live instruments of the home page: small Sculpture canvases outside the reading column.
// Each one draws a closed-form picture of (scroll progress, ambient time), so scrolling either way,
// pausing or reduced motion all show a well-defined frame.

import { activeTheme } from '../trilogy/engine';
import { clamp } from '../trilogy/sculpture/math';
import { Painter } from '../trilogy/sculpture/paint';
import { readPalette, type SculpturePalette } from '../trilogy/sculpture/tokens';

export interface InstrumentFrame {
  P: Painter;
  pal: SculpturePalette;
  /** Size in CSS pixels: every coordinate of a scene is in these. */
  w: number;
  h: number;
  /** Scroll progress through the band, smoothed: 0 as it enters, 1 as it leaves. */
  p: number;
  /** Ambient time in seconds; frozen under reduced motion. */
  t: number;
  /** Where the host's band lies, for scenes that align with the text beside them. */
  host: HTMLElement;
  reduced: boolean;
}

export interface InstrumentScene {
  draw(f: InstrumentFrame): void;
  /** Raw progress for this band, in the scene's own range; bandProgress when absent. */
  progress?(band: HTMLElement, viewportH: number): number;
  /** Where the axis bead sits for a progress, 0 to 1; the progress itself when absent. */
  axis?(p: number): number;
  /** The band's state the copy follows (which row is lit); written to the band as data attributes. */
  state?(p: number): Record<string, string>;
}

/**
 * How far an instrument has been scrolled through: 0 when its top reaches the lower edge of the window,
 * 1 when its top reaches the upper part, so every change happens while it is in full view.
 */
export function bandProgress(host: HTMLElement, viewportH: number) {
  const r = host.getBoundingClientRect();
  const start = viewportH * 0.9;
  const end = Math.min(viewportH * 0.12, viewportH - r.height);
  return clamp((start - r.top) / Math.max(1, start - end));
}

interface Mounted {
  host: HTMLElement;
  band: HTMLElement;
  scene: InstrumentScene;
  canvas: HTMLCanvasElement;
  ctx: CanvasRenderingContext2D;
  P: Painter;
  w: number;
  h: number;
  dpr: number;
  visible: boolean;
  target: number;
  shown: number;
  dirty: boolean;
  bead: HTMLElement | null;
  lastState: string;
}

export function mountInstruments(root: ParentNode, scenes: Record<string, InstrumentScene>) {
  const motion = window.matchMedia?.('(prefers-reduced-motion: reduce)') ?? null;
  let reduced = Boolean(motion?.matches);
  let pal = readPalette(activeTheme());
  const items: Mounted[] = [];

  for (const host of root.querySelectorAll<HTMLElement>('[data-instrument]')) {
    const scene = scenes[host.dataset.instrument ?? ''];
    const band = host.closest<HTMLElement>('[data-scroll]');
    if (!scene || !band) continue;
    const canvas = document.createElement('canvas');
    const ctx = canvas.getContext('2d');
    if (!ctx) continue;
    host.appendChild(canvas);
    items.push({
      host,
      band,
      scene,
      canvas,
      ctx,
      P: new Painter(ctx),
      w: 0,
      h: 0,
      dpr: 1,
      visible: false,
      target: 0,
      shown: 0,
      dirty: true,
      bead: band.querySelector<HTMLElement>(':scope > .axis'),
      lastState: '',
    });
  }
  if (!items.length) return null;

  const size = (m: Mounted) => {
    const r = m.host.getBoundingClientRect();
    const dpr = Math.min(2, window.devicePixelRatio || 1);
    const w = Math.max(1, Math.round(r.width));
    const h = Math.max(1, Math.round(r.height));
    if (w === m.w && h === m.h && dpr === m.dpr) return;
    m.w = w;
    m.h = h;
    m.dpr = dpr;
    m.canvas.width = Math.round(w * dpr);
    m.canvas.height = Math.round(h * dpr);
    if (m.bead) m.bead.style.setProperty('--axis-h', `${m.band.getBoundingClientRect().height}px`);
    m.dirty = true;
  };

  const origin = performance.now();
  let frozenT = 12;
  let raf = 0;
  let last = performance.now();

  const render = (m: Mounted, t: number) => {
    m.P.begin(pal, m.dpr, 1);
    m.scene.draw({ P: m.P, pal, w: m.w, h: m.h, p: m.shown, t, host: m.host, reduced });
    m.dirty = false;
  };

  const syncState = (m: Mounted) => {
    m.band.style.setProperty('--p', clamp(m.scene.axis ? m.scene.axis(m.shown) : m.shown).toFixed(4));
    const st = m.scene.state?.(m.shown);
    if (!st) return;
    const key = JSON.stringify(st);
    if (key === m.lastState) return;
    m.lastState = key;
    for (const [k, v] of Object.entries(st)) m.band.dataset[k] = v;
  };

  const frame = (now: number) => {
    raf = 0;
    const dt = Math.min(0.1, (now - last) / 1000);
    last = now;
    const vh = window.innerHeight;
    const t = reduced ? frozenT : (now - origin) / 1000;
    let again = false;
    for (const m of items) {
      m.target = m.scene.progress ? m.scene.progress(m.band, vh) : bandProgress(m.host, vh);
      // Scrubbed, not jumped: the shown progress closes on the scroll position like a damped spring.
      const k = reduced ? 1 : 1 - Math.exp(-dt * 9);
      const before = m.shown;
      m.shown += (m.target - m.shown) * k;
      if (Math.abs(m.target - m.shown) < 0.001) m.shown = m.target;
      if (m.shown !== before) m.dirty = true;
      syncState(m);
      if (!m.visible) continue;
      if (!reduced || m.dirty) render(m, t);
      if (!reduced || m.shown !== m.target) again = true;
    }
    if (again && !document.hidden) raf = requestAnimationFrame(frame);
  };
  const wake = () => {
    if (!raf && !document.hidden) {
      last = performance.now();
      raf = requestAnimationFrame(frame);
    }
  };

  const io =
    typeof IntersectionObserver !== 'undefined'
      ? new IntersectionObserver(
          (entries) => {
            for (const e of entries) {
              const m = items.find((x) => x.host === e.target);
              if (!m) continue;
              m.visible = e.isIntersecting;
              if (m.visible) {
                m.dirty = true;
                wake();
              }
            }
          },
          { rootMargin: '80px 0px' },
        )
      : null;
  for (const m of items) {
    size(m);
    if (io) io.observe(m.host);
    else m.visible = true;
  }
  const ro =
    typeof ResizeObserver !== 'undefined'
      ? new ResizeObserver(() => {
          for (const m of items) size(m);
          wake();
        })
      : null;
  for (const m of items) ro?.observe(m.host);

  const onScroll = () => wake();
  window.addEventListener('scroll', onScroll, { passive: true });
  window.addEventListener('resize', onScroll);
  const onVisibility = () => {
    if (document.hidden && raf) {
      cancelAnimationFrame(raf);
      raf = 0;
    } else wake();
  };
  document.addEventListener('visibilitychange', onVisibility);
  const onMotion = (event: MediaQueryListEvent) => {
    reduced = event.matches;
    frozenT = (performance.now() - origin) / 1000;
    for (const m of items) m.dirty = true;
    wake();
  };
  motion?.addEventListener?.('change', onMotion);
  const themeObserver = new MutationObserver(() => {
    pal = readPalette(activeTheme());
    for (const m of items) m.dirty = true;
    wake();
  });
  themeObserver.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });
  // Canvas text is drawn in Plex once it is in; until then the fallback face stands in.
  document.fonts?.ready.then(() => {
    for (const m of items) m.dirty = true;
    wake();
  });
  wake();

  return {
    destroy() {
      if (raf) cancelAnimationFrame(raf);
      io?.disconnect();
      ro?.disconnect();
      themeObserver.disconnect();
      window.removeEventListener('scroll', onScroll);
      window.removeEventListener('resize', onScroll);
      document.removeEventListener('visibilitychange', onVisibility);
      motion?.removeEventListener?.('change', onMotion);
      for (const m of items) m.canvas.remove();
    },
  };
}
