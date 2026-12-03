// Drawing pieces the home page's instruments share with the films: swarms in flexing boundaries,
// the outside field, the control on its rail, the record's chain and the marks of the record.

import { TAU, clamp, lerp, seg } from '../trilogy/sculpture/math';
import { Flex } from '../trilogy/sculpture/membrane';
import type { Painter } from '../trilogy/sculpture/paint';
import { NP, evalSwarm, makeSeeds, type Attractor, type SwarmSeeds } from '../trilogy/sculpture/swarm';
import { css, type RGB } from '../trilogy/sculpture/tokens';

export interface Computer {
  seeds: SwarmSeeds;
  x: Float32Array;
  y: Float32Array;
  flex: Flex;
}

export function computer(seed: number): Computer {
  return { seeds: makeSeeds(seed), x: new Float32Array(NP), y: new Float32Array(NP), flex: new Flex() };
}

export interface SwarmOptions {
  n: number;
  alpha?: number;
  att?: readonly Attractor[];
  /** Phase of the shared currents, so two computers never move alike. */
  phase?: number;
  dot?: number;
  color?: RGB;
}

/** The agents of one computer at time t, drawn as one path of points. */
export function paintSwarm(P: Painter, c: Computer, cx: number, cy: number, R: number, t: number, o: SwarmOptions) {
  const n = Math.min(NP, o.n);
  evalSwarm(
    c.seeds,
    { cx, cy, R, phi: t * 0.9, phase: o.phase ?? 0, flow: 0.05, lim: 0.955, band: 0.08, stretch: 1, offset: (a) => c.flex.at(a), att: o.att },
    c.x,
    c.y,
    n,
  );
  const ctx = P.ctx;
  const dot = o.dot ?? 1.25;
  ctx.beginPath();
  for (let i = 0; i < n; i++) {
    const r = dot * c.seeds.sn[i];
    ctx.moveTo(c.x[i] + r, c.y[i]);
    ctx.arc(c.x[i], c.y[i], r, 0, TAU);
  }
  ctx.fillStyle = css(o.color ?? P.pal.ink);
  ctx.globalAlpha = clamp((o.alpha ?? 1) * P.pal.swarm);
  ctx.fill();
  ctx.globalAlpha = 1;
}

/** A computer's boundary: a flexing hairline circle, optionally doubled once Silo holds it. */
export function paintBoundary(P: Painter, c: Computer, cx: number, cy: number, R: number, alpha: number, double = 0, color?: RGB, dash = 0) {
  if (alpha <= 0.003) return;
  const ctx = P.ctx;
  P.stroke(color ?? P.pal.ink, alpha, P.BW * 0.8);
  if (dash > 0.002) ctx.setLineDash([5, 5 * dash]);
  P.ring(cx, cy, R, 0, TAU, c.flex, 1);
  ctx.stroke();
  ctx.setLineDash([]);
  if (double > 0.003) {
    P.stroke(color ?? P.pal.ink, alpha * double * 0.42, P.HW * 0.8);
    P.ring(cx, cy, R + 6, 0, TAU, c.flex, 1);
    ctx.stroke();
  }
  ctx.globalAlpha = 1;
}

/**
 * The outside: a fixed field of points, faint, that fades towards the edges of its region and keeps a
 * quiet moat of paper around each computer.
 */
export function paintField(
  P: Painter,
  x0: number,
  y0: number,
  x1: number,
  y1: number,
  alpha: number,
  moats: readonly { x: number; y: number; r: number }[],
  pitch = 18,
) {
  if (alpha <= 0.003) return;
  const ctx = P.ctx;
  ctx.fillStyle = css(P.pal.ink);
  const mx = (x0 + x1) / 2;
  const my = (y0 + y1) / 2;
  const hw = Math.max(1, (x1 - x0) / 2);
  const hh = Math.max(1, (y1 - y0) / 2);
  const startX = Math.ceil(x0 / pitch) * pitch;
  const startY = Math.ceil(y0 / pitch) * pitch;
  for (let y = startY; y < y1; y += pitch) {
    for (let x = startX; x < x1; x += pitch) {
      const dx = (x - mx) / hw;
      const dy = (y - my) / hh;
      const edge = 1 - seg(Math.sqrt(dx * dx * 0.7 + dy * dy), 0.55, 1.05);
      if (edge <= 0.01) continue;
      let moat = 1;
      for (const m of moats) moat = Math.min(moat, seg(Math.hypot(x - m.x, y - m.y), m.r + 6, m.r + 26));
      if (moat <= 0.01) continue;
      ctx.globalAlpha = alpha * edge * edge * moat * P.pal.field * 0.8;
      ctx.fillRect(x - 0.75, y - 0.75, 1.5, 1.5);
    }
  }
  ctx.globalAlpha = 1;
}

/** Silo's control: a petrol bead in its detent on a short ink rail, outside the boundary. */
export function paintControl(P: Painter, x: number, y: number, alpha: number, r = 5, vertical = false) {
  if (alpha <= 0.003) return;
  const ctx = P.ctx;
  P.stroke(P.pal.ink, 0.6 * alpha, P.HW);
  if (vertical) P.line(x, y - 22, x, y + 18);
  else P.line(x - 22, y, x + 18, y);
  P.stroke(P.pal.ink, alpha, P.BW);
  for (const s of [-1, 1]) {
    if (vertical) P.line(x - 5, y + s * 8, x + 5, y + s * 8);
    else P.line(x + s * 8, y - 5, x + s * 8, y + 5);
  }
  P.fill(P.pal.accent, alpha);
  P.disc(x, y, r);
  ctx.globalAlpha = 1;
}

/** A hollow diamond: an opinion. Never filled: a filled diamond is only the core of Silo's mark. */
export function paintOpinion(P: Painter, x: number, y: number, s: number, alpha: number) {
  if (alpha <= 0.003) return;
  const ctx = P.ctx;
  P.fill(P.pal.paper, alpha);
  ctx.beginPath();
  ctx.moveTo(x, y - s);
  ctx.lineTo(x + s, y);
  ctx.lineTo(x, y + s);
  ctx.lineTo(x - s, y);
  ctx.closePath();
  ctx.fill();
  P.stroke(P.pal.opinion, alpha, 1.5);
  ctx.stroke();
  ctx.globalAlpha = 1;
}

/** A fact: a solid line from where Silo saw it. A report: a dotted one, unverified. */
export function paintLink(P: Painter, x0: number, y0: number, x1: number, y1: number, alpha: number, kind: 'fact' | 'report', color?: RGB) {
  if (alpha <= 0.003) return;
  const ctx = P.ctx;
  P.stroke(color ?? P.pal.ink, alpha * (kind === 'fact' ? 0.7 : 0.6), kind === 'fact' ? P.HW : 1.3);
  if (kind === 'report') {
    ctx.setLineDash([1.5, 4]);
    ctx.lineCap = 'round';
  }
  P.line(x0, y0, x1, y1);
  ctx.setLineDash([]);
  ctx.lineCap = 'butt';
  ctx.globalAlpha = 1;
}

/**
 * The record: an append-only chain of lines, each joined to the one before. New lines arrive at the
 * foot every `every` seconds and the chain moves up; what passes the top fades.
 */
export function paintChain(P: Painter, x: number, top: number, bottom: number, t: number, alpha: number, every = 1.6, pitch = 26) {
  if (alpha <= 0.003) return;
  const ctx = P.ctx;
  const shift = ((t / every) % 1) * pitch;
  const n = Math.ceil((bottom - top) / pitch) + 1;
  let prev: number | null = null;
  for (let k = 0; k <= n; k++) {
    const y = bottom - k * pitch + shift - pitch;
    if (y > bottom + 0.5) continue;
    const fade = seg(y, top - 4, top + pitch * 1.5) * (1 - seg(y, bottom - pitch * 0.6, bottom + 0.5) * (1 - ((t / every) % 1)));
    if (fade <= 0.01) {
      prev = y;
      continue;
    }
    if (prev !== null) {
      P.stroke(P.pal.ink, alpha * fade * 0.55, P.HW);
      P.line(x, y + 4.5, x, prev - 4.5);
    }
    P.stroke(P.pal.ink, alpha * fade, P.HW);
    P.circle(x, y, 3.6);
    P.fill(P.pal.ink, alpha * fade);
    P.disc(x, y, 1.6);
    prev = y;
  }
  ctx.globalAlpha = 1;
}

/** A small label in the instruments' plaque type: mono, on a halo of paper. */
export function label(P: Painter, s: string, x: number, y: number, alpha: number, o: { color?: RGB; align?: CanvasTextAlign; size?: number } = {}) {
  if (alpha <= 0.004) return;
  P.text(s, x, y, { size: o.size ?? 12, color: o.color ?? P.pal.muted, align: o.align ?? 'left', alpha });
}

/** An amber hold collar: a call that waits for you. */
export function paintHold(P: Painter, x: number, y: number, alpha: number, t: number) {
  if (alpha <= 0.003) return;
  P.fill(P.pal.paper, alpha);
  P.disc(x, y, 9);
  P.stroke(P.pal.warn, alpha * (0.75 + 0.25 * Math.cos(t * 4)), 1.6);
  P.circle(x, y, 9);
  P.fill(P.pal.ink, alpha);
  P.disc(x, y, 3);
  P.ctx.globalAlpha = 1;
}

/** A crimson cross: denied. */
export function paintDeny(P: Painter, x: number, y: number, alpha: number, s = 5) {
  if (alpha <= 0.003) return;
  P.stroke(P.pal.bad, alpha, 1.8);
  P.line(x - s, y - s, x + s, y + s);
  P.line(x - s, y + s, x + s, y - s);
  P.ctx.globalAlpha = 1;
}

/** Position along a straight path for a bead that loops every `period` seconds, with its alpha. */
export function travel(t: number, period: number, offset = 0) {
  const u = (((t + offset) % period) + period) % period / period;
  return { u, a: seg(u, 0, 0.08) * (1 - seg(u, 0.86, 1)) };
}

export const mixPt = (ax: number, ay: number, bx: number, by: number, u: number) => ({ x: lerp(ax, bx, u), y: lerp(ay, by, u) });
