// The marks the bands draw with, in the films' own language and in CSS pixels. Two stroke weights only:
// P.HW for hairlines, P.BW for boundaries and emphasis (petrol is never thinner). Labels are text on a
// paper halo, never boxes; one word or one real token each.

import { TAU, clamp, click, eO, hash01, lerp, seg } from '../trilogy/sculpture/math';
import { Flex } from '../trilogy/sculpture/membrane';
import type { Painter } from '../trilogy/sculpture/paint';
import { NP, evalSwarm, makeSeeds, type Attractor, type SwarmSeeds } from '../trilogy/sculpture/swarm';
import { css, type RGB } from '../trilogy/sculpture/tokens';

export const LABEL_PX = 12;

export interface Geo {
  x: number;
  y: number;
  R: number;
}

/** The ring size a full swarm of NP agents is drawn for; smaller rings get fewer agents. */
const R_FULL = 150;
export const agentCount = (R: number) => Math.round(clamp(NP * (R / R_FULL) ** 2, 24, NP));

export class Agents {
  readonly seeds: SwarmSeeds;
  readonly x = new Float32Array(NP);
  readonly y = new Float32Array(NP);
  readonly flex = new Flex();
  private readonly sx = new Float32Array(NP);
  private readonly sy = new Float32Array(NP);
  constructor(seed: number) {
    this.seeds = makeSeeds(seed);
  }
  /** Places agents [from, from + n) inside g at time t, each with its own traits. */
  place(g: Geo, t: number, from: number, n: number, o: { phase?: number; att?: readonly Attractor[]; flexed?: boolean } = {}) {
    evalSwarm(
      this.seeds,
      {
        cx: g.x,
        cy: g.y,
        R: g.R,
        phi: t * 0.9,
        phase: o.phase ?? 0,
        flow: 0.05,
        lim: 0.94,
        band: 0.08,
        stretch: 1,
        offset: o.flexed ? (a) => this.flex.at(a) : undefined,
        att: o.att,
      },
      this.sx,
      this.sy,
      Math.min(NP, from + n),
    );
    for (let i = from; i < from + n && i < NP; i++) {
      this.x[i] = this.sx[i];
      this.y[i] = this.sy[i];
    }
  }
  /** Draws agents [from, from + n) at alpha a, each scaled by grow (0 nothing, 1 full). */
  draw(P: Painter, from: number, n: number, a: number, grow = 1, color?: RGB) {
    if (a <= 0.003 || grow <= 0.01) return;
    const c = P.ctx;
    c.beginPath();
    for (let i = from; i < from + n && i < NP; i++) {
      const r = 1.2 * this.seeds.sn[i] * grow;
      c.moveTo(this.x[i] + r, this.y[i]);
      c.arc(this.x[i], this.y[i], r, 0, TAU);
    }
    c.fillStyle = css(color ?? P.pal.ink);
    c.globalAlpha = clamp(a * P.pal.swarm);
    c.fill();
    c.globalAlpha = 1;
  }
}

/**
 * A computer's boundary: a flexing ring drawn on from its top over sweep (0 to 1), dashed when the agent
 * can reach through it, doubled with a hairline once Silo holds it.
 */
export function ring(P: Painter, g: Geo, a: number, o: { flex?: Flex | null; dash?: boolean; dbl?: boolean; color?: RGB; sweep?: number } = {}) {
  const sweep = clamp(o.sweep ?? 1);
  if (a <= 0.004 || g.R <= 1 || sweep <= 0.002) return;
  const c = P.ctx;
  const color = o.color ?? P.pal.ink;
  const start = -Math.PI / 2;
  P.stroke(color, a, P.BW);
  if (o.dash) c.setLineDash([7, 7]);
  P.ring(g.x, g.y, g.R, start, TAU * sweep, o.flex ?? null, 1);
  c.stroke();
  c.setLineDash([]);
  if (o.dbl) {
    P.stroke(color, a * 0.4, P.HW);
    P.ring(g.x, g.y, g.R + 6, start, TAU * sweep, o.flex ?? null, 1);
    c.stroke();
  }
  c.globalAlpha = 1;
}

/**
 * The outside: a quiet field of points that falls off from the centre of a composition and melts into
 * the paper, with a moat around each computer and nothing within 30 px of the canvas edge.
 */
export function field(P: Painter, w: number, h: number, cx: number, cy: number, reach: number, a: number, moats: readonly Geo[], clip?: { x0: number; x1: number }) {
  if (a <= 0.004) return;
  const pitch = 26;
  const c = P.ctx;
  c.fillStyle = css(P.pal.ink);
  const x0 = Math.max(30, clip?.x0 ?? 30);
  const x1 = Math.min(w - 30, clip?.x1 ?? w - 30);
  for (let y = 30 + ((h - 60) % pitch) / 2; y <= h - 30; y += pitch) {
    for (let x = 30 + ((w - 60) % pitch) / 2; x <= w - 30; x += pitch) {
      if (x < x0 || x > x1) continue;
      const d = Math.hypot((x - cx) / reach, ((y - cy) / reach) * 1.4);
      const fall = 1 - seg(d, 0.35, 1);
      if (fall <= 0.01) continue;
      let m = 1;
      for (const g of moats) m = Math.min(m, seg(Math.hypot(x - g.x, y - g.y), g.R + 10, g.R + 34));
      if (m <= 0.01) continue;
      c.globalAlpha = a * fall * fall * m * P.pal.field;
      c.fillRect(x - 0.75, y - 0.75, 1.5, 1.5);
    }
  }
  c.globalAlpha = 1;
}

/** A short ink rail with its detent, outside a boundary; the petrol bead is drawn with bead(). */
export function rail(P: Painter, x: number, y: number, a: number, vertical = false) {
  if (a <= 0.004) return;
  P.stroke(P.pal.ink, a * 0.6, P.HW);
  if (vertical) P.line(x, y - 20, x, y + 20);
  else P.line(x - 20, y, x + 20, y);
  P.stroke(P.pal.ink, a, P.BW);
  for (const s of [-1, 1]) {
    if (vertical) P.line(x - 5, y + s * 9, x + 5, y + s * 9);
    else P.line(x + s * 9, y - 5, x + s * 9, y + 5);
  }
  P.ctx.globalAlpha = 1;
}

/** Silo's control: a petrol bead. */
export function bead(P: Painter, x: number, y: number, a: number, r = 5) {
  if (a <= 0.004 || r <= 0.05) return;
  P.fill(P.pal.accent, a);
  P.disc(x, y, r);
  P.ctx.globalAlpha = 1;
}

/** A point in motion: ink by default. */
export function dot(P: Painter, x: number, y: number, a: number, r = 3.2, color?: RGB) {
  if (a <= 0.004) return;
  P.fill(color ?? P.pal.ink, a);
  P.disc(x, y, r);
  P.ctx.globalAlpha = 1;
}

/** A knock that rings out from where something landed. Petrol rings use the boundary weight. */
export function ripple(P: Painter, x: number, y: number, u: number, r0: number, r1: number, color: RGB, a: number) {
  if (u <= 0 || u >= 1 || a <= 0.004) return;
  P.stroke(color, (1 - u) * a, color === P.pal.accent ? P.BW : P.HW);
  P.circle(x, y, lerp(r0, r1, eO(u)));
  P.ctx.globalAlpha = 1;
}

/** A hollow diamond: an opinion. Never filled: a filled diamond is only the core of Silo's mark. */
export function opinion(P: Painter, x: number, y: number, s: number, a: number) {
  if (a <= 0.004) return;
  const c = P.ctx;
  P.fill(P.pal.paper, a);
  c.beginPath();
  c.moveTo(x, y - s);
  c.lineTo(x + s, y);
  c.lineTo(x, y + s);
  c.lineTo(x - s, y);
  c.closePath();
  c.fill();
  P.stroke(P.pal.opinion, a, P.HW);
  c.stroke();
  c.globalAlpha = 1;
}

/** An amber collar around a call that waits for you; close (0 to 1) draws it in around the call. */
export function hold(P: Painter, x: number, y: number, a: number, close = 1) {
  if (a <= 0.004) return;
  const r = lerp(16, 10, click(clamp(close)));
  P.fill(P.pal.paper, a);
  P.disc(x, y, r);
  P.stroke(P.pal.warn, a, P.BW);
  P.circle(x, y, r);
  P.fill(P.pal.ink, a);
  P.disc(x, y, 3.2);
  P.ctx.globalAlpha = 1;
}

/** A crimson bar across a path, at angle ang of the path. */
export function stopBar(P: Painter, x: number, y: number, ang: number, a: number) {
  if (a <= 0.004) return;
  const dx = Math.cos(ang + Math.PI / 2) * 9;
  const dy = Math.sin(ang + Math.PI / 2) * 9;
  P.stroke(P.pal.bad, a, P.BW);
  P.line(x - dx, y - dy, x + dx, y + dy);
  P.ctx.globalAlpha = 1;
}

export type LinkKind = 'fact' | 'report' | 'opinion' | 'read' | 'wire';

/**
 * A line between two points: a fact solid ink, a report dotted (unverified), an opinion dashed indigo,
 * a read dashed ink, a plain wire quiet ink. u (0 to 1) draws it on from its start.
 */
export function link(P: Painter, x0: number, y0: number, x1: number, y1: number, a: number, kind: LinkKind = 'wire', u = 1) {
  if (a <= 0.004 || u <= 0.002) return;
  const c = P.ctx;
  const color = kind === 'report' ? P.pal.muted : kind === 'opinion' ? P.pal.opinion : P.pal.ink;
  const alpha = kind === 'fact' ? 0.75 : kind === 'wire' ? 0.42 : kind === 'read' ? 0.5 : 0.9;
  P.stroke(color, a * alpha, P.HW);
  if (kind === 'report') {
    c.setLineDash([1.4, 4]);
    c.lineCap = 'round';
  } else if (kind === 'opinion') c.setLineDash([5, 4]);
  else if (kind === 'read') c.setLineDash([3, 6]);
  P.line(x0, y0, lerp(x0, x1, clamp(u)), lerp(y0, y1, clamp(u)));
  c.setLineDash([]);
  c.lineCap = 'butt';
  c.globalAlpha = 1;
}

export interface Tick {
  /** Position along the spine, 0 to 1. */
  u: number;
  /** 0 to 1: how far it has clicked in. */
  on: number;
  /** Heavier while it is the one just written. */
  lit?: number;
  label?: string;
}

/**
 * The outside record, as in the films: a hairline that fades at both ends, with a breathing hash tick for
 * each line written. Ticks never move once written. dir is the side the ticks hang on (+1 down or right).
 */
export function spine(
  P: Painter,
  x0: number,
  y0: number,
  x1: number,
  y1: number,
  ticks: readonly Tick[],
  t: number,
  a: number,
  o: { dir?: number; labelSide?: number } = {},
) {
  if (a <= 0.004) return;
  const c = P.ctx;
  const dir = o.dir ?? 1;
  const gr = c.createLinearGradient(x0, y0, x1, y1);
  gr.addColorStop(0, css(P.pal.ink, 0));
  gr.addColorStop(0.1, css(P.pal.ink, 0.45 * a));
  gr.addColorStop(0.9, css(P.pal.ink, 0.45 * a));
  gr.addColorStop(1, css(P.pal.ink, 0));
  c.globalAlpha = 1;
  c.strokeStyle = gr;
  c.lineWidth = P.HW;
  P.line(x0, y0, x1, y1);
  const len = Math.hypot(x1 - x0, y1 - y0) || 1;
  // ticks hang perpendicular to the spine
  const nx = (-(y1 - y0) / len) * dir;
  const ny = ((x1 - x0) / len) * dir;
  ticks.forEach((tk, k) => {
    if (tk.on <= 0.01) return;
    const px = lerp(x0, x1, tk.u);
    const py = lerp(y0, y1, tk.u);
    const breathe = 0.75 + 0.25 * Math.sin(t * 1.1 - k * 0.75);
    const l = (9 + hash01(k + 400) * 14) * click(clamp(tk.on));
    const lit = tk.lit ?? 0;
    P.stroke(P.pal.ink, a * Math.min(1, 0.55 * breathe + 0.45 * lit), lit > 0.05 ? P.BW : P.HW);
    P.line(px, py, px + nx * l, py + ny * l);
  });
  P.ctx.globalAlpha = 1;
}

/** Plaque text: 12 px mono on a paper halo. Muted unless a colour is the meaning. */
export function label(P: Painter, s: string, x: number, y: number, a: number, o: { color?: RGB; align?: CanvasTextAlign } = {}) {
  if (a <= 0.004 || !s) return;
  P.text(s, x, y, { size: LABEL_PX, color: o.color ?? P.pal.muted, align: o.align ?? 'left', alpha: a });
}

/** Width of a label, for keeping it clear of strokes. */
export const labelW = (P: Painter, s: string) => P.measure(s, LABEL_PX, 400, 'mono');

/** Phase in [0, 1) of a beat that repeats every period seconds. */
export const cycle = (t: number, period: number, offset = 0) => ((((t + offset) % period) + period) % period) / period;
