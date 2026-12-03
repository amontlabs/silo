import { TAU, clamp, rng, type Pt } from './math';

/** Points per computer. 360 fills the 2 x 2 dot matrix of "148 / 148" exactly, with four to spare. */
export const NP = 360;

/**
 * The fixed traits of each agent in a swarm. Positions are never integrated: every point is
 * evaluated from these traits and a clock value, so any moment of the film can be drawn on its own.
 */
export interface SwarmSeeds {
  /** Phases and speeds of the two folded oscillators that carry a point across its computer. */
  pu: Float32Array;
  pv: Float32Array;
  vu: Float32Array;
  vv: Float32Array;
  /** Slow personal wander: frequencies and phases. */
  w1: Float32Array;
  w2: Float32Array;
  p1: Float32Array;
  p2: Float32Array;
  /** Size of the point. */
  sn: Float32Array;
  /** How strongly the point answers a pull (some agents are keener than others). */
  sus: Float32Array;
  /** A stable random rank in [0, 1), used to pick subsets and stagger cascades. */
  rank: Float32Array;
}

export function makeSeeds(seed: number): SwarmSeeds {
  const r = rng(seed);
  const f = () => new Float32Array(NP);
  const s: SwarmSeeds = { pu: f(), pv: f(), vu: f(), vv: f(), w1: f(), w2: f(), p1: f(), p2: f(), sn: f(), sus: f(), rank: f() };
  for (let i = 0; i < NP; i++) {
    s.pu[i] = r();
    s.pv[i] = r();
    // Each agent keeps its own heading and pace: speeds differ by up to three times.
    const sp = 0.034 + r() * 0.07;
    const hd = r() * TAU;
    s.vu[i] = Math.cos(hd) * sp;
    s.vv[i] = Math.sin(hd) * sp;
    s.w1[i] = 0.9 + r() * 1.9;
    s.w2[i] = 0.9 + r() * 1.9;
    s.p1[i] = r() * TAU;
    s.p2[i] = r() * TAU;
    s.sn[i] = 0.74 + r() * 0.58;
    s.sus[i] = 0.45 + r() * 0.55;
    s.rank[i] = r();
  }
  return s;
}

const TRI_K = 0.9992;
const TRI_N = 1 / Math.asin(TRI_K);
/** A triangle wave in [-1, 1] with rounded turns: a point that crosses its space and bounces back. */
const tri = (x: number) => Math.asin(TRI_K * Math.sin(TAU * x)) * TRI_N;
/** Radius the agents roam within, in units of R; currents carry them the rest of the way to the wall. */
const BASE = 0.9;

export interface Attractor {
  /** Target in the unit disc of the computer. */
  x: number;
  y: number;
  /** 0 leaves points alone, 1 takes the keenest all the way. */
  w: number;
}

export interface SwarmFrame {
  cx: number;
  cy: number;
  R: number;
  /** Clock value: how far the agents have travelled, in seconds at calm pace. */
  phi: number;
  /** Phase of the shared flow field: two computers with different phases drift apart. */
  phase: number;
  /** Strength of the shared currents. */
  flow: number;
  /** Wall of the computer, in units of R, and the depth of the soft layer where points crowd. */
  lim: number;
  band: number;
  /** Horizontal stretch of the cloud (1 for a round computer). */
  stretch: number;
  /** Outward flex of the boundary at an angle, in pixels. */
  offset?: (theta: number) => number;
  att?: readonly Attractor[];
  /**
   * The whole crowd leaning one way (unit direction in the disc): each agent closes the distance to
   * the far wall by w, keeping its place across, so the swarm presses on the wall instead of balling up.
   */
  lean?: { dx: number; dy: number; w: number };
}

/** Evaluates every point of a swarm at one moment into absolute stage coordinates. */
export function evalSwarm(s: SwarmSeeds, f: SwarmFrame, outX: Float32Array, outY: Float32Array, n = NP) {
  const { phi, phase: ph, flow } = f;
  const att = f.att;
  for (let i = 0; i < n; i++) {
    const u = tri(s.pu[i] + s.vu[i] * phi);
    const v = tri(s.pv[i] + s.vv[i] * phi);
    // Square to disc with equal areas (Shirley-Chiu), so the agents spread evenly instead of
    // crowding the wall; a point bouncing in the square glides along curves in the disc.
    let x = 0;
    let y = 0;
    if (u !== 0 || v !== 0) {
      let r: number;
      let th: number;
      if (Math.abs(u) > Math.abs(v)) {
        r = u;
        th = (Math.PI / 4) * (v / u);
      } else {
        r = v;
        th = Math.PI / 2 - (Math.PI / 4) * (u / v);
      }
      x = BASE * r * Math.cos(th);
      y = BASE * r * Math.sin(th);
    }
    // Shared currents: nearby agents are carried the same way, so streams and eddies appear.
    const an =
      2.1 * Math.sin(3.4 * x + 0.85 * phi + ph) +
      1.9 * Math.cos(3.9 * y - 0.63 * phi + 1.7 * ph) +
      1.4 * Math.sin(2.3 * (x - y) + 0.41 * phi + 0.6 * ph);
    x += flow * Math.cos(an) + 0.024 * Math.sin(s.w1[i] * phi + s.p1[i]) + 0.0055 * Math.sin(19.3 * phi + 7 * s.p1[i]);
    y += flow * Math.sin(an) + 0.024 * Math.cos(s.w2[i] * phi + s.p2[i]) + 0.0055 * Math.cos(23.1 * phi + 5 * s.p2[i]);
    if (att) {
      for (let k = 0; k < att.length; k++) {
        const a = att[k];
        if (a.w <= 0) continue;
        const w = clamp(a.w * s.sus[i]);
        x += (a.x - x) * w;
        y += (a.y - y) * w;
      }
    }
    const ln = f.lean;
    if (ln && ln.w > 0) {
      const sAlong = x * ln.dx + y * ln.dy;
      const keen = s.sus[i] * s.sus[i];
      const s2 = 1 - (1 - sAlong) * (1 - clamp(ln.w * (0.25 + 0.75 * keen) * 1.15));
      x += (s2 - sAlong) * ln.dx;
      y += (s2 - sAlong) * ln.dy;
    }
    // The wall: points crowd softly against it and never cross.
    const r = Math.sqrt(x * x + y * y);
    let lim = f.lim;
    if (f.offset && r > 0.5) lim += f.offset(Math.atan2(y, x)) / f.R;
    const r0 = lim - f.band;
    if (r > r0 && r > 1e-6) {
      const rr = r0 + f.band * Math.tanh((r - r0) / f.band);
      x *= rr / r;
      y *= rr / r;
    }
    outX[i] = f.cx + x * f.R * f.stretch;
    outY[i] = f.cy + y * f.R;
  }
}

/**
 * Distance travelled by the agents as a function of film time: the integral of their energy,
 * tabulated once so a frame anywhere in the film reads it in constant time.
 */
export class SwarmClock {
  private readonly table: Float64Array;
  private readonly step: number;

  constructor(energy: (t: number) => number, end: number, hz = 240) {
    this.step = 1 / hz;
    const n = Math.ceil(end * hz) + 2;
    this.table = new Float64Array(n);
    let acc = 0;
    for (let i = 1; i < n; i++) {
      const t = (i - 0.5) * this.step;
      acc += energy(t) * this.step;
      this.table[i] = acc;
    }
  }

  at(t: number) {
    if (t <= 0) return 0;
    const f = t / this.step;
    const i = Math.floor(f);
    if (i >= this.table.length - 1) return this.table[this.table.length - 1];
    return this.table[i] + (this.table[i + 1] - this.table[i]) * (f - i);
  }
}

// ---------- the claim, written with the agents' own points ----------
// A 5 x 7 dot-matrix face: deterministic, crisp at any size, and independent of font loading.
const GLYPHS: Record<string, readonly string[]> = {
  '1': ['..#..', '.##..', '..#..', '..#..', '..#..', '..#..', '.###.'],
  '4': ['...#.', '..##.', '.#.#.', '#..#.', '#####', '...#.', '...#.'],
  '8': ['.###.', '#...#', '#...#', '.###.', '#...#', '#...#', '.###.'],
  '/': ['....#', '....#', '...#.', '..#..', '.#...', '#....', '#....'],
};

export interface DotText {
  pts: Pt[];
  width: number;
  height: number;
}

/**
 * Lays a string out as a dot matrix centred on (0, 0): each lit cell holds a 2 x 2 block of points,
 * so the numerals read as solid strokes with a fine grain. Spare agents settle on top of others.
 */
export function dotText(str: string, cell: number, n: number): DotText {
  const cols: number[] = [];
  const lit: Pt[] = [];
  let col = 0;
  for (const ch of str) {
    if (ch === ' ') {
      col += 2;
      continue;
    }
    const g = GLYPHS[ch];
    if (!g) continue;
    for (let row = 0; row < 7; row++) for (let c = 0; c < 5; c++) if (g[row][c] === '#') lit.push({ x: col + c, y: row });
    cols.push(col);
    col += 6;
  }
  const wCols = col - 1;
  const pts: Pt[] = [];
  const q = cell / 4;
  for (const p of lit) {
    const x0 = (p.x - wCols / 2 + 0.5) * cell;
    const y0 = (p.y - 3) * cell;
    pts.push({ x: x0 - q, y: y0 - q }, { x: x0 + q, y: y0 - q }, { x: x0 - q, y: y0 + q }, { x: x0 + q, y: y0 + q });
  }
  const base = pts.length;
  for (let j = 0; pts.length < n && base > 0; j++) pts.push(pts[j % base]);
  return { pts: pts.slice(0, n), width: wCols * cell, height: 7 * cell };
}

/** Pairs each point with a target so paths barely cross: both sorted left to right. */
export function assignByX(xs: Float32Array, ys: Float32Array, targets: readonly Pt[], n = NP): Int16Array {
  const idx = Array.from({ length: n }, (_, i) => i).sort((a, b) => xs[a] - xs[b] || ys[a] - ys[b]);
  const tg = targets.map((p, i) => ({ p, i })).sort((a, b) => a.p.x - b.p.x || a.p.y - b.p.y);
  const out = new Int16Array(n);
  for (let k = 0; k < n; k++) out[idx[k]] = tg[k % tg.length].i;
  return out;
}
