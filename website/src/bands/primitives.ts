// Band 3: the four primitives on one canvas. Choosing a tab fades the scene on screen out where it is,
// then builds the chosen one (rings drawn on, agents poured in) and plays one calm beat at a time:
// an event, a ripple where it lands, a rest. Agents never leave their rings between scenes.

import { DEG, clamp, click, eIO, eO, lerp, seg } from '../trilogy/sculpture/math';
import type { Painter } from '../trilogy/sculpture/paint';
import { NP } from '../trilogy/sculpture/swarm';
import { css } from '../trilogy/sculpture/tokens';
import { Agents, agentCount, bead, dot, field, hold, label, labelW, link, opinion, rail, ring, ripple, spine, stopBar, type Geo, type Tick } from './marks';
import type { BandFrame, BandHandle } from './runtime';
import { mountBand } from './runtime';

export const PRIMITIVES = ['computers', 'outside record', 'boundary & secrets', 'rewind & forks'] as const;

/** Seconds the scene on screen takes to fade before the next one builds. */
const FADE = 0.3;
/** Each scene's loop after it has built, and the moment held under reduced motion. */
const SCENES = [
  { build: 2.2, period: 6, key: 3.6 },
  { build: 2.6, period: 7, key: 6.4 },
  { build: 1.4, period: 9, key: 2.6 },
  { build: 1.2, period: 9, key: 4.6 },
] as const;

const A = new Agents(23);

interface Ctx {
  P: Painter;
  f: BandFrame;
  /** Seconds since this scene began to build. */
  s: number;
  /** Phase of the loop after building: seconds into the current beat cycle, or -1 while building. */
  loop: number;
  a: number;
  narrow: boolean;
}

const grow = (s: number, t0: number, d = 0.6) => eO(seg(s, t0, t0 + d));

/** The agents of a computer, poured in from start (count scaled to the ring). */
function swarm(c: Ctx, g: Geo, from: number, pour: number, phase = 0, freeze = 0) {
  const n = Math.min(agentCount(g.R), NP - from);
  A.place(g, c.f.t - freeze, from, n, { phase });
  A.draw(c.P, from, n, c.a * clamp(pour), clamp(pour));
  return n;
}

// ---------- 01 · two peer computers from one recipe ----------
function computers(c: Ctx) {
  const { P, f, s, a, narrow } = c;
  const pal = P.pal;
  const { w, h } = f;
  const R = narrow ? Math.min(h * 0.17, w * 0.15) : Math.min(h * 0.27, w * 0.12);
  const As: Geo = narrow ? { x: w * 0.34, y: h * 0.3, R } : { x: w * 0.33, y: h * 0.42, R };
  const Bs: Geo = narrow ? { x: w * 0.66, y: h * 0.62, R } : { x: w * 0.67, y: h * 0.42, R };
  const rc = narrow ? { x: w * 0.3, y: h * 0.84 } : { x: w * 0.5, y: h * 0.82 };
  field(P, w, h, w / 2, h * 0.45, narrow ? w : w * 0.5, a * grow(s, 1.2), [As, Bs]);
  // the recipe: a name and three lines of plain text
  label(P, 'recipe', rc.x, rc.y - 14, a * grow(s, 0, 0.4), { align: 'center', color: pal.ink });
  P.stroke(pal.ink, a * 0.6 * grow(s, 0.1, 0.4), P.HW);
  [28, 20, 24].forEach((len, j) => P.line(rc.x - len / 2, rc.y + 2 + j * 6, rc.x + len / 2, rc.y + 2 + j * 6));
  P.ctx.globalAlpha = 1;
  // a plain line from the recipe up to each computer
  for (const g of [As, Bs]) {
    const ang = Math.atan2(rc.y - g.y, rc.x - g.x);
    link(P, rc.x, rc.y - 26, g.x + Math.cos(ang) * (g.R + 10), g.y + Math.sin(ang) * (g.R + 10), a, 'wire', eIO(seg(s, 0.4, 1.0)));
  }
  const sweep = eIO(seg(s, 0.9, 1.6));
  ring(P, As, a, { dbl: true, sweep });
  ring(P, Bs, a, { dbl: true, sweep });
  const pour = seg(s, 1.3, 2.1);
  swarm(c, As, 0, pour);
  swarm(c, Bs, NP / 2, pour, 1.7);
  label(P, 'macOS', As.x, As.y + As.R + 22, a * grow(s, 1.5), { align: 'center', color: pal.ink });
  label(P, 'Linux', Bs.x, Bs.y + Bs.R + 22, a * grow(s, 1.5), { align: 'center', color: pal.ink });
  // each computer has its own rules on its own rail, outside it
  const ra = a * grow(s, 1.8, 0.4);
  const ra0 = { x: As.x - As.R - 34, y: As.y };
  const rb0 = { x: Bs.x + Bs.R + 34, y: Bs.y };
  for (const r of [ra0, rb0]) {
    rail(P, r.x, r.y, ra);
    bead(P, r.x, r.y, ra);
    label(P, 'rules', r.x, r.y + 18, ra, { align: 'center', color: pal.accentInk });
  }
  // the beat: a call leaves one computer and meets that computer's own rules
  if (c.loop < 0) return;
  const k = Math.floor((c.s - SCENES[0].build) / SCENES[0].period) % 2;
  const u = c.loop / SCENES[0].period;
  const g = k === 0 ? As : Bs;
  const r = k === 0 ? ra0 : rb0;
  const go = eIO(seg(u, 0.05, 0.25));
  if (u > 0.05 && u < 0.28) dot(P, lerp(g.x, r.x, go), g.y, a);
  ripple(P, r.x, r.y, seg(u, 0.25, 0.42), 5, 18, pal.accent, a);
}

// ---------- 02 · claims against facts ----------
function record(c: Ctx) {
  const { P, f, s, a, narrow } = c;
  const pal = P.pal;
  const { w, h } = f;
  const g: Geo = narrow ? { x: w * 0.26, y: h * 0.4, R: Math.min(h * 0.2, w * 0.2) } : { x: w * 0.2, y: h * 0.5, R: h * 0.3 };
  field(P, w, h, narrow ? w * 0.5 : w * 0.55, g.y, narrow ? w : w * 0.5, a * grow(s, 0.4), [g]);
  ring(P, g, a, { dbl: true, sweep: eIO(seg(s, 0, 0.5)) });
  swarm(c, g, 0, seg(s, 0.2, 0.8));
  const rr = { x: g.x - g.R - 34, y: g.y };
  if (!narrow) {
    rail(P, rr.x, rr.y, a * grow(s, 0.4));
    bead(P, rr.x, rr.y, a * grow(s, 0.4));
    label(P, 'rules', rr.x, rr.y + 18, a * grow(s, 0.4), { align: 'center', color: pal.accentInk });
  }
  // the outside record: facts the agent's work wrote, in order; once written, they never move
  const names = narrow ? ['src/auth.ts', 'tests/auth.test.ts', 'api.github.com'] : ['write src/auth.ts', 'write tests/auth.test.ts', 'POST api.github.com'];
  const sp = narrow ? { x0: w * 0.52, y0: 36, x1: w * 0.52, y1: h - 78 } : { x0: g.x + g.R + 70, y0: g.y, x1: w - 50, y1: g.y };
  const us = narrow ? [0.22, 0.42, 0.62] : [0.2, 0.48, 0.76];
  const writeAt = [0.8, 1.5, 2.2];
  const ticks: Tick[] = us.map((u, j) => ({ u, on: seg(s, writeAt[j] + 0.25, writeAt[j] + 0.4), lit: seg(s, writeAt[j] + 0.25, writeAt[j] + 0.4) * (1 - seg(s, writeAt[j] + 0.8, writeAt[j] + 1.4)) }));
  // earlier lines, already there
  for (const u of narrow ? [0.06, 0.12] : [0.05, 0.1]) ticks.push({ u, on: grow(s, 0.3) });
  spine(P, sp.x0, sp.y0, sp.x1, sp.y1, ticks, f.t, a * grow(s, 0.2), { dir: narrow ? 1 : -1 });
  label(P, 'outside record', narrow ? sp.x0 : sp.x0, narrow ? sp.y0 - 16 : sp.y0 + 18, a * grow(s, 0.4), {});
  us.forEach((u, j) => {
    const px = lerp(sp.x0, sp.x1, u);
    const py = lerp(sp.y0, sp.y1, u);
    // each write leaves the computer along a solid line and lands on the spine
    const t0 = writeAt[j];
    const m = eIO(seg(s, t0, t0 + 0.3));
    const from = { x: g.x + g.R * 0.6, y: g.y + (narrow ? (py - g.y) * 0.4 : -g.R * 0.1) };
    if (s > t0 && s < t0 + 0.32) dot(P, lerp(from.x, px, m), lerp(from.y, py, m), a, 2.8);
    ripple(P, px, py, seg(s, t0 + 0.3, t0 + 0.8), 3, 14, pal.ink, a);
    if (narrow) label(P, names[j], px + 22, py, a * grow(s, t0 + 0.3), { color: j === 1 ? pal.ink : pal.muted });
    else label(P, names[j], px, py - 36, a * grow(s, t0 + 0.3), { align: 'center', color: j === 1 ? pal.ink : pal.muted });
  });
  if (c.loop < 0) return;
  // the beat: a report from inside, then an opinion that it does not match the facts; the report goes, the facts stay
  const u = c.loop / SCENES[1].period;
  const probe = { x: g.x + g.R * 0.3, y: g.y + g.R * 0.45 };
  const rp = narrow ? { x: g.x, y: h - 46 } : { x: lerp(sp.x0, sp.x1, 0.3), y: g.y + g.R * 0.75 };
  const tk = { x: lerp(sp.x0, sp.x1, us[1]), y: lerp(sp.y0, sp.y1, us[1]) };
  const dm = narrow ? { x: w * 0.82, y: h - 46 } : { x: lerp(sp.x0, sp.x1, 0.62), y: g.y + g.R * 0.75 };
  const repA = a * seg(u, 0.05, 0.12) * (1 - seg(u, 0.78, 0.9));
  P.stroke(pal.ink, a * 0.8, P.HW);
  P.circle(probe.x, probe.y, 4);
  P.ctx.globalAlpha = 1;
  link(P, probe.x + 5, probe.y, rp.x, rp.y, repA, 'report', eIO(seg(u, 0.05, 0.18)));
  if (repA > 0.01) {
    P.fill(pal.paper, repA);
    P.disc(rp.x, rp.y, 4.5);
    P.stroke(pal.muted, repA, P.HW);
    P.ctx.setLineDash([1.4, 2.6]);
    P.circle(rp.x, rp.y, 4.5);
    P.ctx.setLineDash([]);
    P.ctx.globalAlpha = 1;
  }
  label(P, '"only touched auth.ts"', rp.x, rp.y + 18, repA, { align: 'center' });
  const opA = a * seg(u, 0.3, 0.38) * (1 - seg(u, 0.78, 0.9));
  link(P, dm.x - 7, dm.y, rp.x + 7, rp.y, opA, 'opinion', eIO(seg(u, 0.36, 0.46)));
  link(P, dm.x, dm.y - 7, tk.x, tk.y + (narrow ? 0 : 6), opA, 'opinion', eIO(seg(u, 0.4, 0.5)));
  opinion(P, dm.x, dm.y, 6, opA);
  label(P, 'mismatch', dm.x, dm.y + 18, opA, { align: 'center', color: pal.opinionInk });
}

// ---------- 03 · the boundary, one call at a time ----------
function boundary(c: Ctx) {
  const { P, f, s, a, narrow } = c;
  const pal = P.pal;
  const { w, h } = f;
  const g: Geo = narrow ? { x: w / 2, y: h * 0.2, R: Math.min(h * 0.14, 50) } : { x: w * 0.2, y: h * 0.5, R: h * 0.3 };
  const rb = narrow ? { x: g.x, y: g.y + g.R + 30 } : { x: g.x + g.R + 36, y: g.y };
  const vault = narrow ? { x: rb.x - 74, y: rb.y } : { x: rb.x, y: g.y - 0.62 * g.R };
  const hosts = narrow
    ? [0.16, 0.5, 0.84].map((u) => ({ x: w * u, y: h - 46 }))
    : [-0.62, 0, 0.62].map((d) => ({ x: w - 70, y: g.y + d * g.R }));
  const names = ['api.github.com', 'prod deploy', '169.254.169.254'];
  field(P, w, h, narrow ? w / 2 : w * 0.55, narrow ? h * 0.55 : g.y, narrow ? w : w * 0.55, a * grow(s, 0.4), [g]);
  ring(P, g, a, { dbl: true, sweep: eIO(seg(s, 0, 0.5)) });
  swarm(c, g, 0, seg(s, 0.2, 0.8));
  const la = a * grow(s, 0.5);
  const start = { x: rb.x + (narrow ? 0 : 20), y: rb.y + (narrow ? 20 : 0) };
  hosts.forEach((hp, j) => {
    link(P, start.x, start.y, hp.x - (narrow ? 0 : 8), hp.y - (narrow ? 8 : 0), la, 'wire', eIO(seg(s, 0.6, 1.2)));
    P.stroke(pal.ink, la * 0.85, P.HW);
    P.circle(hp.x, hp.y, 7);
    P.ctx.globalAlpha = 1;
    if (narrow) label(P, names[j], hp.x, hp.y + 20, la, { align: 'center', color: pal.ink });
    else label(P, names[j], hp.x + 7, hp.y - 18, la, { align: 'right', color: pal.ink });
  });
  link(P, narrow ? g.x : g.x + g.R + 8, narrow ? g.y + g.R + 8 : g.y, narrow ? rb.x : rb.x - 20, narrow ? rb.y - 20 : rb.y, la, 'wire');
  rail(P, rb.x, rb.y, la, narrow);
  bead(P, rb.x, rb.y, la);
  label(P, 'rules', narrow ? rb.x + 18 : rb.x, narrow ? rb.y : rb.y + 18, la, { align: narrow ? 'left' : 'center', color: pal.accentInk });
  P.fill(pal.paper, la);
  P.ctx.fillRect(vault.x - 10, vault.y - 10, 20, 20);
  P.stroke(pal.ink, la * 0.9, P.HW);
  P.ctx.strokeRect(vault.x - 10, vault.y - 10, 20, 20);
  P.ctx.globalAlpha = 1;
  label(P, 'vault', narrow ? vault.x : vault.x + 18, narrow ? vault.y + 20 : vault.y, la, { align: narrow ? 'center' : 'left' });
  const lane = (j: number, u: number) => ({ x: lerp(start.x, hosts[j].x, u), y: lerp(start.y, hosts[j].y, u) });
  const inside = { x: narrow ? g.x : g.x + g.R * 0.35, y: narrow ? g.y + g.R * 0.35 : g.y };
  if (c.loop < 0) return;
  const u = c.loop / SCENES[2].period;
  // 1 · the call to the API meets the rules; the vault sends the key as a bead; it is swapped in on the wire
  {
    const toRules = eIO(seg(u, 0.02, 0.1));
    if (u > 0.02 && u < 0.11) dot(P, lerp(inside.x, rb.x, toRules), lerp(inside.y, rb.y, toRules), a);
    ripple(P, rb.x, rb.y, seg(u, 0.1, 0.18), 5, 18, pal.accent, a);
    const drop = eIO(seg(u, 0.1, 0.16));
    if (u > 0.1 && u < 0.165) bead(P, lerp(vault.x, rb.x, drop), lerp(vault.y, rb.y, drop), a, 4);
    const out = eIO(seg(u, 0.2, 0.3));
    if (u > 0.18 && u < 0.31) bead(P, lane(0, out).x, lane(0, out).y, a, 4);
    ripple(P, hosts[0].x, hosts[0].y, seg(u, 0.3, 0.38), 7, 22, pal.accent, a);
    const fa = a * seg(u, 0.12, 0.15) * (1 - seg(u, 0.32, 0.36));
    const mid = lane(0, narrow ? 0.42 : 0.35);
    const fx = narrow ? mid.x - 12 - labelW(P, 'silo_ref_9f2a') : mid.x - labelW(P, 'silo_ref_9f2a') / 2;
    if (fa > 0.01) P.flipText('silo_ref_9f2a', 'sk_live_••94a', fx, mid.y - (narrow ? 0 : 26), c.f.t - (u - 0.16) * SCENES[2].period, c.f.t, { alpha: fa, size: 12, from: pal.muted, to: pal.accentInk });
  }
  // 2 · the deploy waits for you; an opinion's line arrives and can only hold it
  {
    const hp = lane(1, narrow ? 0.45 : 0.5);
    const go = eIO(seg(u, 0.4, 0.48));
    if (u > 0.4 && u < 0.49) dot(P, lerp(rb.x, hp.x, go), lerp(rb.y, hp.y, go), a);
    const ha = a * seg(u, 0.48, 0.5) * (1 - seg(u, 0.66, 0.7));
    hold(P, hp.x, hp.y, ha, seg(u, 0.48, 0.54));
    label(P, 'hold', narrow ? hp.x - 18 : hp.x, narrow ? hp.y : hp.y - 22, ha, { align: narrow ? 'right' : 'center', color: pal.warnInk });
    const op = narrow ? { x: hp.x + 46, y: hp.y - 34 } : { x: lane(0, 0.72).x - 30, y: g.y - 0.2 * g.R };
    const oa = ha * seg(u, 0.5, 0.53);
    opinion(P, op.x, op.y, 6, oa);
    label(P, 'opinion', op.x, op.y - 16, oa, { align: 'center', color: pal.opinionInk });
    link(P, op.x - 4, op.y + 4, hp.x + 8, hp.y - 8, oa, 'opinion', eIO(seg(u, 0.52, 0.58)));
  }
  // 3 · a call to the cloud metadata address stops at the rules and goes back in
  {
    const stop = lane(2, narrow ? 0.12 : 0.08);
    const ang = Math.atan2(hosts[2].y - start.y, hosts[2].x - start.x);
    const go = eIO(seg(u, 0.72, 0.8));
    const back = eIO(seg(u, 0.8, 0.88));
    if (u > 0.72 && u < 0.88) {
      const p = { x: lerp(inside.x, stop.x, go), y: lerp(inside.y, stop.y, go) };
      dot(P, lerp(p.x, inside.x, back), lerp(p.y, inside.y, back), a);
    }
    const da = a * seg(u, 0.79, 0.81) * (1 - seg(u, 0.96, 1));
    stopBar(P, stop.x, stop.y, ang, da);
    label(P, 'deny', narrow ? stop.x + 14 : stop.x + 12, narrow ? stop.y - 6 : stop.y + 16, da, { color: pal.bad });
  }
}

// ---------- 04 · a fault, a checkpoint first, the rewind, then a fork from ck-02 ----------
const CK = -125 * DEG;
const NOW = -55 * DEG;
function rewind(c: Ctx) {
  const { P, f, s, a, narrow } = c;
  const pal = P.pal;
  const { w, h } = f;
  const g: Geo = narrow ? { x: w * 0.36, y: h * 0.56, R: Math.min(h * 0.22, w * 0.2) } : { x: w * 0.3, y: h * 0.56, R: h * 0.3 };
  const fork: Geo = narrow ? { x: w * 0.78, y: h * 0.62, R: g.R * 0.62 } : { x: w * 0.66, y: h * 0.52, R: g.R * 0.66 };
  field(P, w, h, w * 0.5, g.y, narrow ? w : w * 0.5, a * grow(s, 0.4), [g, fork]);
  ring(P, g, a, { dbl: true, sweep: eIO(seg(s, 0, 0.5)) });
  const rr = narrow ? { x: g.x, y: g.y + g.R + 26 } : { x: g.x - g.R - 34, y: g.y };
  rail(P, rr.x, rr.y, a * grow(s, 0.4), false);
  bead(P, rr.x, rr.y, a * grow(s, 0.4));
  label(P, 'rules', narrow ? rr.x + 30 : rr.x, narrow ? rr.y : rr.y + 18, a * grow(s, 0.4), { align: narrow ? 'left' : 'center', color: pal.accentInk });
  const rim = (ang: number, d: number) => ({ x: g.x + Math.cos(ang) * (g.R + d), y: g.y + Math.sin(ang) * (g.R + d) });
  const ckA = a * grow(s, 0.6);
  const c0 = rim(CK, 4);
  const c1 = rim(CK, 18);
  P.stroke(pal.ink, ckA, P.BW);
  P.line(c0.x, c0.y, c1.x, c1.y);
  P.ctx.globalAlpha = 1;
  const cl = rim(CK, 34);
  label(P, 'ck-02', cl.x, cl.y, ckA, { align: 'center' });
  const loop = c.loop < 0 ? -1 : c.loop / SCENES[3].period;
  const u = loop < 0 ? 0 : loop;
  // 1 · a fault spreads through part of the swarm
  const n = agentCount(g.R);
  const pour = seg(s, 0.2, 0.8);
  A.place(g, f.t, 0, n);
  A.draw(P, 0, n, a * pour, pour);
  const fault = loop < 0 ? 0 : seg(u, 0.02, 0.16) * (1 - seg(u, 0.34, 0.46));
  if (fault > 0.01) {
    const fx = g.x + g.R * 0.25;
    const fy = g.y + g.R * 0.15;
    const reach = g.R * lerp(0.15, 0.6, eO(seg(u, 0.02, 0.16)));
    const cx = P.ctx;
    cx.beginPath();
    for (let i = 0; i < n; i++) {
      if (Math.hypot(A.x[i] - fx, A.y[i] - fy) > reach) continue;
      const r = 1.35 * A.seeds.sn[i];
      cx.moveTo(A.x[i] + r, A.y[i]);
      cx.arc(A.x[i], A.y[i], r, 0, Math.PI * 2);
    }
    cx.fillStyle = css(pal.bad);
    cx.globalAlpha = clamp(a * fault);
    cx.fill();
    cx.globalAlpha = 1;
  }
  // 2 · every rewind first saves where it is: a new checkpoint at now
  const saved = loop < 0 ? 0 : seg(u, 0.18, 0.22) * (1 - seg(u, 0.92, 0.98));
  if (saved > 0.01) {
    const n0 = rim(NOW, 4);
    const n1 = rim(NOW, 4 + 14 * click(seg(u, 0.18, 0.22)));
    P.stroke(pal.ink, a * saved, P.BW);
    P.line(n0.x, n0.y, n1.x, n1.y);
    P.ctx.globalAlpha = 1;
    const nl = rim(NOW, 32);
    label(P, 'now', nl.x, nl.y, a * saved, { align: 'center' });
    ripple(P, rim(NOW, 11).x, rim(NOW, 11).y, seg(u, 0.2, 0.3), 3, 14, pal.ink, a);
  }
  // 3 · the rewind sweeps back to ck-02, outside, and clears the fault
  const sweep = loop < 0 ? 0 : eIO(seg(u, 0.24, 0.4));
  const sa = a * (1 - seg(u, 0.5, 0.6));
  if (sweep > 0 && sa > 0.01) {
    P.stroke(pal.accent, sa, P.BW);
    P.ctx.lineCap = 'round';
    P.ctx.beginPath();
    P.ctx.arc(g.x, g.y, g.R + 11, lerp(NOW, CK, sweep), NOW);
    P.ctx.stroke();
    P.ctx.lineCap = 'butt';
    P.ctx.globalAlpha = 1;
  }
  ripple(P, rim(CK, 11).x, rim(CK, 11).y, seg(u, 0.4, 0.5), 4, 16, pal.accent, a);
  // 4 · a fork grows from ck-02: a copy of the computer, then its agents swim on their own
  const fg = loop < 0 ? 0 : eIO(seg(u, 0.48, 0.62)) * (1 - seg(u, 0.92, 0.99));
  if (fg > 0.01) {
    const from = rim(CK, 18);
    // a curve over the ring, clear of the now tick, drawn on from ck-02
    const to = { x: fork.x, y: fork.y - fork.R - 10 };
    const cp = { x: (from.x + to.x) / 2, y: Math.min(from.y, to.y) - (narrow ? 78 : 80) };
    const drawn = eIO(seg(u, 0.48, 0.56));
    P.stroke(pal.ink, a * fg * 0.42, P.HW);
    P.ctx.beginPath();
    for (let j = 0; j <= 40 * drawn; j++) {
      const q = j / 40;
      const x = (1 - q) * (1 - q) * from.x + 2 * q * (1 - q) * cp.x + q * q * to.x;
      const y = (1 - q) * (1 - q) * from.y + 2 * q * (1 - q) * cp.y + q * q * to.y;
      if (j === 0) P.ctx.moveTo(x, y);
      else P.ctx.lineTo(x, y);
    }
    P.ctx.stroke();
    P.ctx.globalAlpha = 1;
    const fr: Geo = { x: fork.x, y: fork.y, R: fork.R };
    ring(P, fr, a * fg, { dbl: true, sweep: eIO(seg(u, 0.52, 0.62)) });
    const fn = Math.min(agentCount(fork.R), NP - n);
    // starts as the computer at ck-02, scaled into the fork, then drifts apart
    A.place(fr, f.t, n, fn, { phase: 1.7 });
    const apart = eIO(seg(u, 0.62, 0.86));
    const k = fork.R / g.R;
    for (let i = 0; i < fn; i++) {
      A.x[n + i] = lerp(fork.x + (A.x[i] - g.x) * k, A.x[n + i], apart);
      A.y[n + i] = lerp(fork.y + (A.y[i] - g.y) * k, A.y[n + i], apart);
    }
    A.draw(P, n, fn, a * fg, fg);
    const fb = narrow ? { x: fork.x, y: fork.y + fork.R + 44 } : { x: fork.x + fork.R + 30, y: fork.y };
    rail(P, fb.x, fb.y, a * fg);
    bead(P, fb.x, fb.y, a * fg);
    label(P, 'fork', fork.x, fork.y + fork.R + 22, a * fg, { align: 'center', color: pal.ink });
  }
}

const DRAW = [computers, record, boundary, rewind];

class PrimitivesScene {
  private active = 0;
  private prev = -1;
  private startedAt = Number.NaN;
  private prevStartedAt = Number.NaN;
  private lastNow = 0;

  setState(k: number) {
    const next = clamp(Math.round(k), 0, PRIMITIVES.length - 1);
    if (next === this.active) return;
    this.prev = this.active;
    this.prevStartedAt = this.startedAt;
    this.active = next;
    this.startedAt = this.lastNow;
  }

  busy(now: number) {
    return now - this.startedAt < FADE + SCENES[this.active].build + 0.1;
  }

  draw(f: BandFrame) {
    this.lastNow = f.now;
    if (Number.isNaN(this.startedAt)) this.startedAt = f.now;
    const narrow = f.w < 600;
    const since = f.now - this.startedAt;
    // the scene on screen fades where it is before the next one builds
    if (this.prev >= 0 && since < FADE && !f.reduced) {
      const ps = f.now - this.prevStartedAt;
      this.run(f, this.prev, ps, 1 - since / FADE, narrow);
      return;
    }
    this.prev = -1;
    const k = this.active;
    const s = f.reduced ? SCENES[k].key + 0 : since - (Number.isNaN(this.prevStartedAt) ? 0 : FADE);
    this.run(f, k, f.reduced ? SCENES[k].key : Math.max(0, s), 1, narrow);
  }

  private run(f: BandFrame, k: number, s: number, a: number, narrow: boolean) {
    const sc = SCENES[k];
    const loop = s < sc.build ? -1 : (s - sc.build) % sc.period;
    DRAW[k]({ P: f.P, f, s, loop, a, narrow });
  }
}

export interface PrimitivesBand {
  setState(k: number): void;
  handle: BandHandle;
}

export function mountPrimitives(host: HTMLElement): PrimitivesBand | null {
  const scene = new PrimitivesScene();
  const handle = mountBand(host, { draw: (f) => scene.draw(f), busy: (now) => scene.busy(now) });
  if (!handle) return null;
  return {
    handle,
    setState(k) {
      scene.setState(k);
      handle.invalidate();
    },
  };
}
