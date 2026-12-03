// The marks the bands draw with, in the films' own language, in CSS pixels: agents in a flexing
// boundary, the outside field, Silo's control on its rail, the record's chain, and plates that keep a
// label legible over anything.

import { TAU, clamp, seg } from '../trilogy/sculpture/math';
import { Flex } from '../trilogy/sculpture/membrane';
import type { Painter } from '../trilogy/sculpture/paint';
import { NP, evalSwarm, makeSeeds, type Attractor, type SwarmSeeds } from '../trilogy/sculpture/swarm';
import { css, type RGB } from '../trilogy/sculpture/tokens';

export const MONO_PX = 12;

export interface Geo {
  x: number;
  y: number;
  R: number;
}

export class Agents {
  readonly seeds: SwarmSeeds;
  readonly x = new Float32Array(NP);
  readonly y = new Float32Array(NP);
  readonly flex = new Flex();
  constructor(seed: number) {
    this.seeds = makeSeeds(seed);
  }
  /** Places agents [from, to) in computer g at time t. */
  place(g: Geo, t: number, from = 0, to = NP, o: { phase?: number; att?: readonly Attractor[]; flexed?: boolean } = {}) {
    const sx = new Float32Array(NP);
    const sy = new Float32Array(NP);
    evalSwarm(
      this.seeds,
      {
        cx: g.x,
        cy: g.y,
        R: g.R,
        phi: t * 0.9,
        phase: o.phase ?? 0,
        flow: 0.05,
        lim: 0.955,
        band: 0.08,
        stretch: 1,
        offset: o.flexed === false ? undefined : (a) => this.flex.at(a),
        att: o.att,
      },
      sx,
      sy,
      to,
    );
    for (let i = from; i < to; i++) {
      this.x[i] = sx[i];
      this.y[i] = sy[i];
    }
  }
}

/** Agents as one path of points. */
export function dots(P: Painter, xs: Float32Array, ys: Float32Array, sn: Float32Array, sizes: Float32Array | null, alpha: number, color?: RGB, n = NP) {
  if (alpha <= 0.003) return;
  const c = P.ctx;
  c.beginPath();
  for (let i = 0; i < n; i++) {
    const r = 1.2 * sn[i] * (sizes ? sizes[i] : 1);
    if (r < 0.1) continue;
    c.moveTo(xs[i] + r, ys[i]);
    c.arc(xs[i], ys[i], r, 0, TAU);
  }
  c.fillStyle = css(color ?? P.pal.ink);
  c.globalAlpha = clamp(alpha * P.pal.swarm);
  c.fill();
  c.globalAlpha = 1;
}

/** A computer's boundary: a flexing ring, dashed when the agent can reach through it, doubled once Silo holds it. */
export function boundary(P: Painter, g: Geo, flex: Flex | null, a: number, o: { dash?: number; dbl?: number; color?: RGB } = {}) {
  if (a <= 0.004 || g.R <= 1) return;
  const c = P.ctx;
  const color = o.color ?? P.pal.ink;
  P.stroke(color, a, 1.6);
  if ((o.dash ?? 0) > 0.01) c.setLineDash([6, 6 * (o.dash ?? 0)]);
  P.ring(g.x, g.y, g.R, 0, TAU, flex, 1);
  c.stroke();
  c.setLineDash([]);
  if ((o.dbl ?? 0) > 0.01) {
    P.stroke(color, a * (o.dbl ?? 0) * 0.4, 1);
    P.ring(g.x, g.y, g.R + 5, 0, TAU, flex, 1);
    c.stroke();
  }
  c.globalAlpha = 1;
}

/** The outside: a quiet field of points over a region, kept off each computer by a moat of paper. */
export function field(P: Painter, x0: number, y0: number, x1: number, y1: number, a: number, moats: readonly Geo[], pitch = 16) {
  if (a <= 0.004) return;
  const c = P.ctx;
  c.fillStyle = css(P.pal.ink);
  for (let y = Math.ceil(y0 / pitch) * pitch; y < y1; y += pitch) {
    for (let x = Math.ceil(x0 / pitch) * pitch; x < x1; x += pitch) {
      let m = 1;
      for (const g of moats) m = Math.min(m, seg(Math.hypot(x - g.x, y - g.y), g.R + 8, g.R + 26));
      if (m <= 0.01) continue;
      c.globalAlpha = a * m * P.pal.field * 0.7;
      c.fillRect(x - 0.7, y - 0.7, 1.4, 1.4);
    }
  }
  c.globalAlpha = 1;
}

/** Silo's control: a petrol bead in its detent on a short ink rail, outside the boundary. */
export function control(P: Painter, x: number, y: number, a: number, vertical = false) {
  if (a <= 0.004) return;
  P.stroke(P.pal.ink, a * 0.55, 1.2);
  if (vertical) P.line(x, y - 22, x, y + 22);
  else P.line(x - 22, y, x + 22, y);
  P.stroke(P.pal.ink, a, 1.9);
  for (const s of [-1, 1]) {
    if (vertical) P.line(x - 5, y + s * 9, x + 5, y + s * 9);
    else P.line(x + s * 9, y - 5, x + s * 9, y + 5);
  }
  P.fill(P.pal.accent, a);
  P.disc(x, y, 5);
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
  P.stroke(P.pal.opinion, a, 1.6);
  c.stroke();
  c.globalAlpha = 1;
}

/** An amber hold collar: a call that waits for you. */
export function hold(P: Painter, x: number, y: number, a: number, t: number) {
  if (a <= 0.004) return;
  P.fill(P.pal.paper, a);
  P.disc(x, y, 9);
  P.stroke(P.pal.warn, a * (0.8 + 0.2 * Math.cos(t * 4)), 2);
  P.circle(x, y, 9);
  P.fill(P.pal.ink, a);
  P.disc(x, y, 3);
  P.ctx.globalAlpha = 1;
}

/** A crimson stop: a short bar across a path, or a cross. */
export function stopBar(P: Painter, x: number, y: number, angle: number, a: number) {
  if (a <= 0.004) return;
  const dx = Math.cos(angle + Math.PI / 2) * 9;
  const dy = Math.sin(angle + Math.PI / 2) * 9;
  P.stroke(P.pal.bad, a, 2.4);
  P.line(x - dx, y - dy, x + dx, y + dy);
  P.ctx.globalAlpha = 1;
}

/** A fact: a solid line from where Silo saw it. A report: a dotted one, unverified. */
export function link(P: Painter, x0: number, y0: number, x1: number, y1: number, a: number, kind: 'fact' | 'report' | 'opinion' = 'fact') {
  if (a <= 0.004) return;
  const c = P.ctx;
  const color = kind === 'fact' ? P.pal.ink : kind === 'report' ? P.pal.muted : P.pal.opinion;
  P.stroke(color, a * (kind === 'fact' ? 0.7 : 0.85), kind === 'fact' ? 1.2 : 1.4);
  if (kind === 'report') {
    c.setLineDash([1.5, 4]);
    c.lineCap = 'round';
  } else if (kind === 'opinion') c.setLineDash([5, 4]);
  P.line(x0, y0, x1, y1);
  c.setLineDash([]);
  c.lineCap = 'butt';
  c.globalAlpha = 1;
}

/** A chain node of the record: a solid point in a ring. */
export function factNode(P: Painter, x: number, y: number, a: number) {
  if (a <= 0.004) return;
  P.fill(P.pal.paper, a);
  P.disc(x, y, 5);
  P.stroke(P.pal.ink, a, 1.2);
  P.circle(x, y, 5);
  P.fill(P.pal.ink, a);
  P.disc(x, y, 2.2);
  P.ctx.globalAlpha = 1;
}

/** A report node: a dotted ring, unverified. */
export function reportNode(P: Painter, x: number, y: number, a: number) {
  if (a <= 0.004) return;
  P.fill(P.pal.paper, a);
  P.disc(x, y, 5.5);
  P.stroke(P.pal.muted, a, 1.4);
  P.ctx.setLineDash([2, 2.5]);
  P.circle(x, y, 5.5);
  P.ctx.setLineDash([]);
  P.ctx.globalAlpha = 1;
}

/** Plaque text. */
export function label(P: Painter, s: string, x: number, y: number, a: number, o: { color?: RGB; align?: CanvasTextAlign; size?: number; face?: 'mono' | 'sans'; weight?: number } = {}) {
  if (a <= 0.004 || !s) return;
  P.text(s, x, y, { size: o.size ?? MONO_PX, color: o.color ?? P.pal.muted, align: o.align ?? 'left', alpha: a, face: o.face, weight: o.weight });
}

export type PlateKind = 'plain' | 'dashed' | 'warn' | 'opinion' | 'accent' | 'bad';

/**
 * A plate: a label on paper, with a hairline edge and a mark at its start, so it reads over agents and
 * lines. align says which edge sits at x. Returns its box.
 */
export function plate(P: Painter, s: string, x: number, y: number, a: number, kind: PlateKind = 'plain', align: 'left' | 'right' | 'center' = 'left') {
  if (a <= 0.004) return { x0: x, x1: x };
  const c = P.ctx;
  const tw = P.measure(s, MONO_PX, 400, 'mono');
  const mark = kind === 'plain' ? 0 : 14;
  const wdt = tw + 14 + mark;
  const hgt = 22;
  const x0 = align === 'left' ? x : align === 'right' ? x - wdt : x - wdt / 2;
  const y0 = y - hgt / 2;
  const pal = P.pal;
  P.fill(pal.paper, a);
  c.beginPath();
  c.roundRect(x0, y0, wdt, hgt, 3);
  c.fill();
  const edge = kind === 'warn' ? pal.warn : kind === 'opinion' ? pal.opinion : kind === 'accent' ? pal.accent : kind === 'bad' ? pal.bad : pal.wire;
  P.stroke(edge, a * (kind === 'plain' || kind === 'dashed' ? 0.9 : 1), kind === 'accent' ? 1.9 : 1.2);
  if (kind === 'dashed') c.setLineDash([3, 3]);
  c.stroke();
  c.setLineDash([]);
  const mx = x0 + 7 + 5;
  if (kind === 'warn') {
    P.fill(pal.warn, a);
    P.disc(mx, y, 3.5);
  } else if (kind === 'opinion') opinion(P, mx, y, 4.5, a);
  else if (kind === 'accent') {
    P.fill(pal.accent, a);
    P.disc(mx, y, 3.5);
  } else if (kind === 'dashed') {
    P.stroke(pal.ink, a * 0.8, 1);
    c.setLineDash([2, 2]);
    c.strokeRect(mx - 4, y - 4, 8, 8);
    c.setLineDash([]);
  } else if (kind === 'bad') {
    P.stroke(pal.bad, a, 1.6);
    P.line(mx - 3.5, y - 3.5, mx + 3.5, y + 3.5);
    P.line(mx - 3.5, y + 3.5, mx + 3.5, y - 3.5);
  }
  const color = kind === 'warn' ? pal.warnInk : kind === 'opinion' ? pal.opinionInk : kind === 'accent' ? pal.accentInk : kind === 'bad' ? pal.bad : pal.ink;
  P.text(s, x0 + 7 + mark, y, { size: MONO_PX, color, alpha: a, halo: false });
  c.globalAlpha = 1;
  return { x0, x1: x0 + wdt };
}

/** Position of a loop: phase in [0, 1) of a beat that repeats every `period` seconds. */
export const cycle = (t: number, period: number, offset = 0) => ((((t + offset) % period) + period) % period) / period;
