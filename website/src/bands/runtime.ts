// The live sculptures of the home page's bands below the hero. Each band has one canvas, drawn in CSS
// pixels so plaques keep one legible size at every width. A frame is a closed-form function of ambient
// time and of the band's own state (a slider, a chosen primitive), so pausing, reduced motion and every
// width show a well-defined picture.

import { activeTheme } from '../trilogy/engine';
import { Painter } from '../trilogy/sculpture/paint';
import { readPalette, type SculpturePalette } from '../trilogy/sculpture/tokens';

export interface BandFrame {
  P: Painter;
  pal: SculpturePalette;
  /** Size in CSS pixels: every coordinate of a scene is in these. */
  w: number;
  h: number;
  /** Ambient time in seconds; frozen under reduced motion. */
  t: number;
  /** Wall-clock seconds, for morphs between states. */
  now: number;
  reduced: boolean;
  /** Narrow layout (phones). */
  narrow: boolean;
}

export interface BandScene {
  draw(f: BandFrame): void;
  /** True while the scene is between two states and needs frames even under reduced motion. */
  busy?(now: number): boolean;
}

export interface BandHandle {
  /** Draws again soon: after the scene's state changed. */
  invalidate(): void;
  destroy(): void;
}

const motionQuery = () => (typeof window !== 'undefined' ? (window.matchMedia?.('(prefers-reduced-motion: reduce)') ?? null) : null);

export function mountBand(host: HTMLElement, scene: BandScene): BandHandle | null {
  const canvas = document.createElement('canvas');
  const ctx = canvas.getContext('2d');
  if (!ctx) return null;
  canvas.setAttribute('aria-hidden', 'true');
  host.appendChild(canvas);
  const P = new Painter(ctx);
  const motion = motionQuery();
  let reduced = Boolean(motion?.matches);
  let pal: SculpturePalette = readPalette(activeTheme());
  let w = 0;
  let h = 0;
  let dpr = 1;
  let visible = false;
  let dirty = true;
  let raf = 0;
  let destroyed = false;
  const origin = performance.now();
  let frozenT = 14;

  const size = () => {
    const r = host.getBoundingClientRect();
    const nextDpr = Math.min(2, window.devicePixelRatio || 1);
    const nw = Math.max(1, Math.round(r.width));
    const nh = Math.max(1, Math.round(r.height));
    if (nw === w && nh === h && nextDpr === dpr) return;
    w = nw;
    h = nh;
    dpr = nextDpr;
    canvas.width = Math.round(w * dpr);
    canvas.height = Math.round(h * dpr);
    dirty = true;
  };

  const frame = (ms: number) => {
    raf = 0;
    if (destroyed || !visible || document.hidden) return;
    const now = ms / 1000;
    const t = reduced ? frozenT : (ms - origin) / 1000;
    const busy = scene.busy?.(now) ?? false;
    if (!reduced || dirty || busy) {
      P.begin(pal, dpr, 1);
      scene.draw({ P, pal, w, h, t, now, reduced, narrow: w < 600 });
      dirty = false;
    }
    if (!reduced || busy) raf = requestAnimationFrame(frame);
  };
  const wake = () => {
    if (!raf && visible && !document.hidden && !destroyed) raf = requestAnimationFrame(frame);
  };

  const io =
    typeof IntersectionObserver !== 'undefined'
      ? new IntersectionObserver(
          (entries) => {
            visible = entries.some((e) => e.isIntersecting);
            if (visible) {
              dirty = true;
              wake();
            }
          },
          { rootMargin: '120px 0px' },
        )
      : null;
  if (io) io.observe(host);
  else visible = true;
  const ro =
    typeof ResizeObserver !== 'undefined'
      ? new ResizeObserver(() => {
          size();
          wake();
        })
      : null;
  ro?.observe(host);
  size();

  const onVisibility = () => {
    dirty = true;
    wake();
  };
  document.addEventListener('visibilitychange', onVisibility);
  const onMotion = (event: MediaQueryListEvent) => {
    reduced = event.matches;
    frozenT = (performance.now() - origin) / 1000;
    dirty = true;
    wake();
  };
  motion?.addEventListener?.('change', onMotion);
  const themeObserver = new MutationObserver(() => {
    pal = readPalette(activeTheme());
    dirty = true;
    wake();
  });
  themeObserver.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });
  // Plaques are drawn in Plex once it is in; until then the fallback face stands in.
  document.fonts?.ready.then(() => {
    dirty = true;
    wake();
  });
  wake();

  return {
    invalidate() {
      dirty = true;
      wake();
    },
    destroy() {
      destroyed = true;
      if (raf) cancelAnimationFrame(raf);
      io?.disconnect();
      ro?.disconnect();
      themeObserver.disconnect();
      document.removeEventListener('visibilitychange', onVisibility);
      motion?.removeEventListener?.('change', onMotion);
      canvas.remove();
    },
  };
}
