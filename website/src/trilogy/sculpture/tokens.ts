import type { ThemeMode } from '../types';
import { TAU } from './math';

export type RGB = readonly [number, number, number];

export interface SculpturePalette {
  mode: ThemeMode;
  paper: RGB;
  surface: RGB;
  ink: RGB;
  muted: RGB;
  line: RGB;
  wire: RGB;
  accent: RGB;
  accentInk: RGB;
  bad: RGB;
  ok: RGB;
  /** Opacity of the fixed outside field of points: lighter on dark paper so it stays quiet. */
  field: number;
  /** Opacity of the points of a swarm. */
  swarm: number;
}

type ColorKey = Exclude<keyof SculpturePalette, 'mode' | 'field' | 'swarm'>;

// Each colour is read live from the page's own custom properties, so the stage follows the
// theme picker exactly and never introduces a colour of its own.
const CSS_VARS: Record<ColorKey, string> = {
  paper: '--paper',
  surface: '--surface',
  ink: '--ink',
  muted: '--muted',
  line: '--line',
  wire: '--wire',
  accent: '--accent',
  accentInk: '--accent-ink',
  bad: '--st-bad',
  ok: '--st-ok',
};

// Used only where no stylesheet is attached (a detached document, a test runner).
const FALLBACK: Record<ThemeMode, Record<ColorKey, RGB>> = {
  light: {
    paper: [247, 247, 244],
    surface: [250, 250, 248],
    ink: [40, 42, 47],
    muted: [102, 106, 115],
    line: [223, 225, 223],
    wire: [136, 140, 146],
    accent: [255, 159, 10],
    accentInk: [153, 87, 0],
    bad: [197, 48, 48],
    ok: [21, 128, 61],
  },
  dark: {
    paper: [23, 26, 27],
    surface: [32, 36, 37],
    ink: [229, 231, 228],
    muted: [165, 173, 170],
    line: [52, 59, 59],
    wire: [102, 112, 111],
    accent: [255, 159, 10],
    accentInk: [232, 182, 110],
    bad: [242, 107, 107],
    ok: [74, 222, 128],
  },
};

function parseColor(raw: string): RGB | null {
  const s = raw.trim();
  if (s.startsWith('#')) {
    const h = s.slice(1);
    if (h.length === 3) return [parseInt(h[0] + h[0], 16), parseInt(h[1] + h[1], 16), parseInt(h[2] + h[2], 16)];
    if (h.length === 6 || h.length === 8) {
      const n = parseInt(h.slice(0, 6), 16);
      return [(n >> 16) & 255, (n >> 8) & 255, n & 255];
    }
    return null;
  }
  const m = s.match(/rgba?\(\s*([\d.]+)[\s,]+([\d.]+)[\s,]+([\d.]+)/i);
  return m ? [Math.round(+m[1]), Math.round(+m[2]), Math.round(+m[3])] : null;
}

export function readPalette(mode: ThemeMode): SculpturePalette {
  const style = typeof document !== 'undefined' ? getComputedStyle(document.documentElement) : null;
  const out = { mode, field: mode === 'dark' ? 0.36 : 0.5, swarm: mode === 'dark' ? 0.9 : 0.84 } as SculpturePalette;
  for (const key of Object.keys(CSS_VARS) as ColorKey[]) {
    const parsed = style ? parseColor(style.getPropertyValue(CSS_VARS[key])) : null;
    (out as unknown as Record<ColorKey, RGB>)[key] = parsed ?? FALLBACK[mode][key];
  }
  return out;
}

export const css = (c: RGB, a = 1) => (a >= 1 ? `rgb(${c[0]},${c[1]},${c[2]})` : `rgba(${c[0]},${c[1]},${c[2]},${a < 0 ? 0 : a})`);

export const mix = (a: RGB, b: RGB, u: number): RGB => [
  Math.round(a[0] + (b[0] - a[0]) * u),
  Math.round(a[1] + (b[1] - a[1]) * u),
  Math.round(a[2] + (b[2] - a[2]) * u),
];

// ---------- the mark: the three arcs of #silo, read from its path data (centre 64,64; radii 39, 26, 13) ----------
export interface MarkArc {
  a0: number;
  span: number;
}

export const MARK: readonly MarkArc[] = (
  [
    [60.386, 102.832, 98.435, 82.309],
    [88.625, 72.344, 75.804, 40.834],
    [72.591, 54.243, 52.316, 58.301],
  ] as const
).map(([x0, y0, x1, y1]) => {
  const a0 = Math.atan2(y0 - 64, x0 - 64);
  const a1 = Math.atan2(y1 - 64, x1 - 64);
  let span = a1 - a0;
  while (span <= 0) span += TAU;
  return { a0, span };
});

/** open = 0 is a closed circle, open = 1 the arc of the mark; the gap opens about its own centre. */
export const arcAngles = (m: MarkArc, open: number, rot: number): [number, number] => {
  const gap = (TAU - m.span) * open;
  const g = m.a0 + m.span + (TAU - m.span) / 2 + rot;
  return [g + gap / 2, TAU - gap];
};

/** Stroke of the mark when its inner radius is k (7 units of stroke for a 13-unit inner radius). */
export const strokeOf = (k: number) => (7 / 13) * k;

export const MONO = '"IBM Plex Mono", ui-monospace, monospace';
export const SANS = '"IBM Plex Sans", Arial, sans-serif';
