import type { StageCanvasController, StageCanvasOptions, StagePointer, ThemeMode } from '../types';
import { clamp } from './math';
import { Painter, STAGE_H, STAGE_W, buildField } from './paint';
import { MONO, SANS, readPalette } from './tokens';

// The faces the film draws with; all are bundled with the site.
const FACES = [`400 22px ${MONO}`, `500 22px ${MONO}`, `600 64px ${SANS}`];

export interface SculptureFilm {
  setCalm(reduced: boolean): void;
  draw(P: Painter, t: number, fieldImg: HTMLCanvasElement | null): void;
  drawPoster(P: Painter, motionT: number, fieldImg: HTMLCanvasElement | null, pointer?: StagePointer | null): void;
}

/**
 * Shared sculpture stage host: one transparent 2D canvas over the page's own paper, sized
 * to the exact device pixels the stage covers on screen. Handles smoothed pointer physics
 * exclusively on the idle poster so playback and offline export remain 100% deterministic.
 */
export function createSculptureStage(
  container: HTMLElement,
  options: StageCanvasOptions,
  film: SculptureFilm,
): StageCanvasController | null {
  // No 2D canvas (a test runner without one): the film falls back to its typographic scenes.
  if (typeof document === 'undefined' || typeof CanvasRenderingContext2D === 'undefined') return null;
  const canvas = document.createElement('canvas');
  canvas.className = 'st-canvas';
  const ctx = canvas.getContext('2d', { alpha: true });
  if (!ctx) return null;
  container.replaceChildren(canvas);

  const field = document.createElement('canvas');
  const painter = new Painter(ctx);
  let pal = readPalette(options.theme);
  let viewScale = 1;
  let k = 1;
  let fieldDirty = true;
  let disposed = false;
  let reduced = false;
  let last: { poster: boolean; t: number } | null = null;

  // Idle-only smoothed pointer state (never affects renderAt or export).
  let rawPtr: { x: number; y: number } | null = null;
  let lastPosterT: number | null = null;
  const ptr: StagePointer = { x: STAGE_W / 2, y: 470, vx: 0, vy: 0, presence: 0 };

  const resetPointer = () => {
    rawPtr = null;
    lastPosterT = null;
    ptr.vx = 0;
    ptr.vy = 0;
    ptr.presence = 0;
  };

  const stepPointer = (motionT: number): StagePointer | null => {
    if (options.exportMode || reduced) {
      ptr.presence = 0;
      ptr.vx = 0;
      ptr.vy = 0;
      lastPosterT = motionT;
      return null;
    }
    const dt = lastPosterT === null ? 1 / 60 : clamp(motionT - lastPosterT, 0, 0.08);
    lastPosterT = motionT;
    const targetP = rawPtr ? 1 : 0;
    const kp = 1 - Math.exp(-dt * (targetP > ptr.presence ? 11 : 4.2));
    ptr.presence += (targetP - ptr.presence) * kp;
    if (rawPtr) {
      const kpos = 1 - Math.exp(-dt * 18);
      const nx = ptr.x + (rawPtr.x - ptr.x) * kpos;
      const ny = ptr.y + (rawPtr.y - ptr.y) * kpos;
      const ivx = dt > 1e-4 ? (nx - ptr.x) / dt : 0;
      const ivy = dt > 1e-4 ? (ny - ptr.y) / dt : 0;
      const kv = 1 - Math.exp(-dt * 12);
      ptr.vx += (ivx - ptr.vx) * kv;
      ptr.vy += (ivy - ptr.vy) * kv;
      ptr.x = nx;
      ptr.y = ny;
    } else {
      const decay = Math.exp(-dt * 9);
      ptr.vx *= decay;
      ptr.vy *= decay;
    }
    return ptr.presence > 0.002 ? ptr : null;
  };

  const sizeBacking = () => {
    const dpr = typeof window !== 'undefined' ? window.devicePixelRatio || 1 : 1;
    const ratio = Math.min(2, Math.max(0.25, viewScale * dpr));
    const w = Math.round(STAGE_W * ratio);
    const h = Math.round(STAGE_H * ratio);
    if (canvas.width !== w || canvas.height !== h) {
      canvas.width = w;
      canvas.height = h;
      field.width = w;
      field.height = h;
      fieldDirty = true;
    }
    k = w / STAGE_W;
  };

  const paint = () => {
    if (!last || disposed) return;
    sizeBacking();
    if (fieldDirty) {
      buildField(field, k, pal);
      fieldDirty = false;
    }
    painter.begin(pal, k, viewScale);
    if (last.poster) film.drawPoster(painter, last.t, field, stepPointer(last.t));
    else film.draw(painter, last.t, field);
  };

  // Labels drawn before the faces arrive would use a fallback; draw again once they are in.
  const ready: Promise<void> =
    typeof document.fonts?.load === 'function'
      ? Promise.all(FACES.map((f) => document.fonts.load(f).catch(() => [])))
          .then(() => document.fonts.ready)
          .then(() => {
            paint();
          })
      : Promise.resolve();

  return {
    ready,
    renderAt(t: number) {
      resetPointer();
      last = { poster: false, t };
      paint();
    },
    renderPoster(motionT: number) {
      last = { poster: true, t: motionT };
      paint();
    },
    setPointer(pt: { x: number; y: number } | null) {
      if (pt) {
        if (ptr.presence < 0.01) {
          ptr.x = pt.x;
          ptr.y = pt.y;
          ptr.vx = 0;
          ptr.vy = 0;
        }
        rawPtr = { x: pt.x, y: pt.y };
      } else {
        rawPtr = null;
      }
    },
    setTheme(mode: ThemeMode) {
      pal = readPalette(mode);
      fieldDirty = true;
      paint();
    },
    setReducedMotion(nextReduced: boolean) {
      reduced = nextReduced;
      film.setCalm(nextReduced);
      if (nextReduced) resetPointer();
      paint();
    },
    setViewScale(scale: number) {
      const next = Number.isFinite(scale) && scale > 0 ? scale : 1;
      if (next === viewScale) return;
      viewScale = next;
      paint();
    },
    dispose() {
      disposed = true;
      canvas.width = 0;
      canvas.height = 0;
      field.width = 0;
      field.height = 0;
      canvas.remove();
    },
  };
}
