import { TAU, hash01, lerp } from './math';
import type { Painter } from './paint';
import type { RGB } from './tokens';

// =====================================================================================
// The Collimator, Silo's mark: two chamfered brackets (the computer, in two halves) with a
// diamond core between them (the control, outside both halves). Coordinates are in the mark's
// own 64-unit box, centred on (32, 32); the mark spans 8..56, so its half-width is 24 units.
// =====================================================================================

export const COL_HALF = 24;

type Poly = readonly (readonly [number, number])[];

export const COL_LEFT: Poly = [[18, 8], [29, 8], [29, 19], [16, 32], [29, 45], [29, 56], [18, 56], [8, 46], [8, 18]];
export const COL_RIGHT: Poly = [[35, 8], [46, 8], [56, 18], [56, 46], [46, 56], [35, 56], [35, 45], [48, 32], [35, 19]];
/** Half-diagonal of the core diamond, in units. */
export const COL_CORE = 8;
/** The octagonal hull both brackets sit in, centred on the origin. */
const HULL: Poly = [[-14, -24], [14, -24], [24, -14], [24, 14], [14, 24], [-14, 24], [-24, 14], [-24, -14]];

const HULL_STEPS = 720;
const HULL_R = new Float32Array(HULL_STEPS + 1);
for (let k = 0; k <= HULL_STEPS; k++) {
  const a = (k / HULL_STEPS) * TAU;
  const dx = Math.cos(a);
  const dy = Math.sin(a);
  let best = 1e9;
  for (let i = 0; i < HULL.length; i++) {
    const [x1, y1] = HULL[i];
    const [x2, y2] = HULL[(i + 1) % HULL.length];
    const ex = x2 - x1;
    const ey = y2 - y1;
    const den = -dx * ey + ex * dy;
    if (Math.abs(den) < 1e-9) continue;
    const t = (-x1 * ey + ex * y1) / den;
    const u = (dx * y1 - dy * x1) / den;
    if (t > 0 && u >= -1e-6 && u <= 1 + 1e-6 && t < best) best = t;
  }
  HULL_R[k] = best;
}

/** Distance from the centre to the octagonal hull along angle a, as a share of the half-width (1 on the axes). */
export function hullK(a: number) {
  const u = ((((a % TAU) + TAU) % TAU) / TAU) * HULL_STEPS;
  const k = Math.floor(u);
  return lerp(HULL_R[k], HULL_R[Math.min(HULL_STEPS, k + 1)], u - k) / COL_HALF;
}

const inPoly = (x: number, y: number, P: Poly) => {
  let c = false;
  for (let i = 0, j = P.length - 1; i < P.length; j = i++) {
    const [xi, yi] = P[i];
    const [xj, yj] = P[j];
    if (yi > y !== yj > y && x < ((xj - xi) * (y - yi)) / (yj - yi) + xi) c = !c;
  }
  return c;
};

/** n points spread evenly over one bracket, in units relative to the mark's centre. */
function fillPoly(P: Poly, n: number): [number, number][] {
  const grid = (d: number) => {
    const out: [number, number][] = [];
    for (let y = 8 + d / 2; y < 56; y += d) for (let x = 8 + d / 2; x < 56; x += d) if (inPoly(x, y, P)) out.push([x - 32, y - 32]);
    return out;
  };
  let lo = 0.4;
  let hi = 6;
  for (let k = 0; k < 28; k++) {
    const d = (lo + hi) / 2;
    if (grid(d).length >= n) lo = d;
    else hi = d;
  }
  const pts = grid(lo);
  let h = 1;
  while (pts.length > n) pts.splice(Math.floor(hash01(h++ * 7919) * pts.length), 1);
  return pts;
}

const targetCache = new Map<number, { left: [number, number][]; right: [number, number][] }>();

/**
 * Where each agent lands when a swarm folds into the mark. The left half of the crowd takes the left
 * bracket and the right half the right one, each sorted top to bottom, so no two paths cross far.
 * x and y are the agents' positions at the moment the fold starts; the result is in mark units.
 */
export function bracketSlots(x: Float32Array, y: Float32Array, n: number) {
  let cache = targetCache.get(n);
  if (!cache) {
    const half = Math.floor(n / 2);
    cache = { left: fillPoly(COL_LEFT, half), right: fillPoly(COL_RIGHT, n - half) };
    targetCache.set(n, cache);
  }
  const tx = new Float32Array(x.length);
  const ty = new Float32Array(x.length);
  const idx = Array.from({ length: n }, (_, i) => i).sort((a, b) => x[a] - x[b]);
  const halves = [idx.slice(0, cache.left.length), idx.slice(cache.left.length)];
  [cache.left, cache.right].forEach((T, h) => {
    const pts = halves[h].sort((a, b) => y[a] - y[b]);
    const tg = T.slice().sort((a, b) => a[1] - b[1] || a[0] - b[0]);
    pts.forEach((i, k) => {
      tx[i] = tg[k][0];
      ty[i] = tg[k][1];
    });
  });
  return { tx, ty };
}

/** The two brackets, filled, centred on (cx, cy) at s pixels per unit. */
export function paintBrackets(P: Painter, cx: number, cy: number, s: number, color: RGB, alpha: number) {
  if (alpha <= 0.003 || s <= 0) return;
  const c = P.ctx;
  P.fill(color, alpha);
  c.beginPath();
  for (const poly of [COL_LEFT, COL_RIGHT]) {
    poly.forEach(([ux, uy], k) => {
      const px = cx + (ux - 32) * s;
      const py = cy + (uy - 32) * s;
      if (k) c.lineTo(px, py);
      else c.moveTo(px, py);
    });
    c.closePath();
  }
  c.fill();
  c.globalAlpha = 1;
}

/**
 * A filled shape between a disc of radius r (morph 0) and a diamond of half-diagonal h (morph 1):
 * how the control seats as the core of the mark.
 */
export function paintCore(P: Painter, x: number, y: number, r: number, h: number, morph: number, color: RGB, alpha: number) {
  if (alpha <= 0.003) return;
  const c = P.ctx;
  P.fill(color, alpha);
  c.beginPath();
  if (morph <= 0.001) c.arc(x, y, Math.max(0.01, r), 0, TAU);
  else {
    for (let j = 0; j <= 64; j++) {
      const a = (TAU * j) / 64;
      const rd = h / (Math.abs(Math.cos(a)) + Math.abs(Math.sin(a)));
      const rr = lerp(r, rd, morph);
      const px = x + Math.cos(a) * rr;
      const py = y + Math.sin(a) * rr;
      if (j) c.lineTo(px, py);
      else c.moveTo(px, py);
    }
    c.closePath();
  }
  c.fill();
  c.globalAlpha = 1;
}

/** The whole mark at rest: brackets in ink, core in the given colour. r is the half-width in pixels. */
export function paintCollimator(P: Painter, cx: number, cy: number, r: number, ink: RGB, core: RGB, alpha: number) {
  const s = r / COL_HALF;
  paintBrackets(P, cx, cy, s, ink, alpha);
  paintCore(P, cx, cy, 0, COL_CORE * s, 1, core, alpha);
}
