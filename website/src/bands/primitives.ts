// Band 3: the four primitives on one canvas. Each tab asks for one exact scene; the canvas morphs pose
// to pose from whatever is on screen (the same agents, boundaries and control) in 0.48 s, the outgoing
// plaques leaving before the incoming ones arrive, then holds the scene.

import { DEG, TAU, clamp, eIO, lerp, seg } from '../trilogy/sculpture/math';
import type { Painter } from '../trilogy/sculpture/paint';
import { NP } from '../trilogy/sculpture/swarm';
import { css } from '../trilogy/sculpture/tokens';
import {
  Agents,
  boundary,
  control,
  cycle,
  dots,
  factNode,
  field,
  hold,
  label,
  link,
  opinion,
  plate,
  reportNode,
  stopBar,
  type Geo,
} from './marks';
import type { BandFrame, BandHandle } from './runtime';
import { mountBand } from './runtime';

export const PRIMITIVES = ['computers', 'outside record', 'boundary & secrets', 'rewind & forks'] as const;

interface Ring extends Geo {
  a: number;
}
interface Pose {
  x: Float32Array;
  y: Float32Array;
  size: Float32Array;
  hot: Float32Array;
  A: Ring;
  B: Ring;
  ctrl: { x: number; y: number; a: number };
}
const newPose = (): Pose => ({
  x: new Float32Array(NP),
  y: new Float32Array(NP),
  size: new Float32Array(NP),
  hot: new Float32Array(NP),
  A: { x: 0, y: 0, R: 0, a: 0 },
  B: { x: 0, y: 0, R: 0, a: 0 },
  ctrl: { x: 0, y: 0, a: 0 },
});
const lerpRing = (a: Ring, b: Ring, u: number): Ring => ({ x: lerp(a.x, b.x, u), y: lerp(a.y, b.y, u), R: lerp(a.R, b.R, u), a: lerp(a.a, b.a, u) });

interface Scene {
  A: Ring;
  B: Ring;
  ctrl: { x: number; y: number; a: number };
  /** Agents in B: [from, NP). NP means none. */
  split: number;
}

const CK = [-145, -110, -75].map((d) => d * DEG);
const CK_SEL = 1;
const NOW = -38 * DEG;

/** Where everything of scene k sits in a w x h canvas. */
function sceneGeo(k: number, w: number, h: number): Scene {
  const narrow = w < 600;
  if (k === 0) {
    const R = narrow ? Math.min(h * 0.25, w * 0.18) : Math.min(h * 0.32, w * 0.14);
    const y = narrow ? h * 0.42 : h * 0.44;
    const A = { x: w * (narrow ? 0.26 : 0.3), y, R, a: 1 };
    const B = { x: w * (narrow ? 0.74 : 0.7), y, R, a: 1 };
    return { A, B, ctrl: { x: w / 2, y, a: 1 }, split: NP / 2 };
  }
  if (k === 1) {
    const A = narrow ? { x: 60, y: 62, R: 42, a: 1 } : { x: w * 0.18, y: h * 0.5, R: Math.min(h * 0.34, w * 0.13), a: 1 };
    const ctrl = narrow ? { x: A.x + A.R + 34, y: A.y, a: 1 } : { x: A.x + A.R + 40, y: A.y - 0.55 * A.R, a: 1 };
    return { A, B: { ...A, R: A.R * 0.4, a: 0 }, ctrl, split: NP };
  }
  if (k === 2) {
    const A = narrow ? { x: 76, y: h * 0.52, R: 60, a: 1 } : { x: w * 0.18, y: h * 0.5, R: Math.min(h * 0.34, w * 0.13), a: 1 };
    return { A, B: { ...A, R: A.R * 0.4, a: 0 }, ctrl: { x: A.x + A.R + (narrow ? 28 : 40), y: A.y, a: 1 }, split: NP };
  }
  const A = narrow ? { x: w * 0.34, y: h * 0.6, R: Math.min(h * 0.24, 76), a: 1 } : { x: w * 0.3, y: h * 0.58, R: Math.min(h * 0.32, w * 0.13), a: 1 };
  const B = narrow ? { x: w * 0.78, y: h * 0.62, R: 46, a: 1 } : { x: w * 0.64, y: h * 0.6, R: A.R * 0.62, a: 1 };
  const c = { x: A.x + Math.cos(CK[CK_SEL]) * (A.R + 30), y: A.y + Math.sin(CK[CK_SEL]) * (A.R + 30), a: 1 };
  return { A, B, ctrl: c, split: 250 };
}

class PrimitivesScene {
  private readonly agents = new Agents(23);
  private target = 0;
  private morph: { from: Pose; fromState: number; fromA: number; start: number; dur: number } | null = null;
  private readonly shown = newPose();
  private readonly live = newPose();
  private drawn = false;
  private lastNow = 0;
  private reduced = false;

  setState(k: number) {
    const next = clamp(Math.round(k), 0, PRIMITIVES.length - 1);
    if (next === this.target) return;
    const m = this.morph;
    const u = m ? (m.dur <= 0 ? 1 : clamp((this.lastNow - m.start) / m.dur)) : 1;
    const from = newPose();
    if (this.drawn) {
      from.x.set(this.shown.x);
      from.y.set(this.shown.y);
      from.size.set(this.shown.size);
      from.A = { ...this.shown.A };
      from.B = { ...this.shown.B };
      from.ctrl = { ...this.shown.ctrl };
    }
    this.morph = this.drawn ? { from, fromState: this.target, fromA: m ? seg(u, 0.42, 1) : 1, start: this.lastNow, dur: this.reduced ? 0 : 0.48 } : null;
    this.target = next;
  }

  busy(now: number) {
    return Boolean(this.morph && now - this.morph.start < this.morph.dur);
  }

  /** The target scene, live, into this.live. */
  private compose(k: number, f: BandFrame) {
    const g = sceneGeo(k, f.w, f.h);
    const p = this.live;
    const ag = this.agents;
    ag.flex.reset(f.t);
    if (k === 2) {
      for (let j = 0; j < 3; j++) {
        const c = cycle(f.t, 3.2, j * 1.07);
        const knock = Math.sin(Math.PI * seg(c, 0.22, 0.34));
        if (knock > 0) ag.flex.bulges.push({ a: (j - 1) * 0.3, w: 0.16, amp: 6 * knock });
      }
    }
    ag.place(g.A, f.t, 0, g.split);
    if (g.split < NP) ag.place(g.B, f.t, g.split, NP, { phase: 1.7, flexed: false });
    p.x.set(ag.x);
    p.y.set(ag.y);
    p.size.fill(1);
    p.hot.fill(0);
    if (k === 3) {
      // before the rewind, agents near a fault turn red; the rewind clears them
      const c = f.reduced ? 0.6 : cycle(f.t, 4.4);
      const on = seg(c, 0.04, 0.2) * (1 - seg(c, 0.4, 0.55));
      const fx = g.A.x + g.A.R * 0.25;
      const fy = g.A.y + g.A.R * 0.2;
      for (let i = 0; i < g.split; i++) p.hot[i] = on * (1 - seg(Math.hypot(p.x[i] - fx, p.y[i] - fy), g.A.R * 0.25, g.A.R * 0.6));
    }
    p.A = { ...g.A };
    p.B = { ...g.B };
    p.ctrl = { ...g.ctrl };
    return g;
  }

  draw(f: BandFrame) {
    const { P, pal } = f;
    this.lastNow = f.now;
    this.reduced = f.reduced;
    const m = this.morph;
    const u = m ? (m.dur <= 0 ? 1 : clamp((f.now - m.start) / m.dur)) : 1;
    const e = eIO(u);
    this.compose(this.target, f);
    const live = this.live;
    const cur = this.shown;
    for (let i = 0; i < NP; i++) {
      cur.x[i] = m ? lerp(m.from.x[i], live.x[i], e) : live.x[i];
      cur.y[i] = m ? lerp(m.from.y[i], live.y[i], e) : live.y[i];
      cur.size[i] = m ? lerp(m.from.size[i], live.size[i], e) : live.size[i];
      cur.hot[i] = live.hot[i] * (m ? e : 1);
    }
    cur.A = m ? lerpRing(m.from.A, live.A, e) : { ...live.A };
    cur.B = m ? lerpRing(m.from.B, live.B, e) : { ...live.B };
    cur.ctrl = m
      ? { x: lerp(m.from.ctrl.x, live.ctrl.x, e), y: lerp(m.from.ctrl.y, live.ctrl.y, e), a: lerp(m.from.ctrl.a, live.ctrl.a, e) }
      : { ...live.ctrl };

    const moats = [cur.A, ...(cur.B.a > 0.05 ? [cur.B] : [])];
    field(P, 0, 0, f.w, f.h, 1, moats);
    const inA = m ? seg(u, 0.42, 1) : 1;
    const outA = m ? m.fromA * (1 - seg(u, 0, 0.32)) : 0;
    if (m) this.layer(P, f, m.fromState, outA, 'under');
    this.layer(P, f, this.target, inA, 'under');
    dots(P, cur.x, cur.y, this.agents.seeds.sn, cur.size, 1);
    // agents caught in a fault, red
    const c = P.ctx;
    c.beginPath();
    let hot = 0;
    for (let i = 0; i < NP; i++) {
      if (cur.hot[i] < 0.05) continue;
      const r = 1.35 * this.agents.seeds.sn[i];
      c.moveTo(cur.x[i] + r, cur.y[i]);
      c.arc(cur.x[i], cur.y[i], r, 0, TAU);
      hot = Math.max(hot, cur.hot[i]);
    }
    if (hot > 0) {
      c.globalAlpha = clamp(hot);
      c.fillStyle = css(pal.bad);
      c.fill();
      c.globalAlpha = 1;
    }
    boundary(P, cur.A, this.agents.flex, cur.A.a, { dbl: 1 });
    boundary(P, cur.B, null, cur.B.a, { dbl: 1 });
    if (m) this.layer(P, f, m.fromState, outA, 'over');
    this.layer(P, f, this.target, inA, 'over');
    if (cur.ctrl.a > 0.004) {
      P.fill(pal.accent, cur.ctrl.a);
      P.disc(cur.ctrl.x, cur.ctrl.y, 5);
      P.ctx.globalAlpha = 1;
    }
    this.drawn = true;
    if (m && u >= 1) this.morph = null;
  }

  /** Plaques and lines of scene k at alpha a, around the boundaries now on screen. */
  private layer(P: Painter, f: BandFrame, k: number, a: number, pass: 'under' | 'over') {
    if (a <= 0.004) return;
    const g = sceneGeo(k, f.w, f.h);
    const A = this.shown.A;
    const B = this.shown.B;
    const narrow = f.w < 600;
    const pal = P.pal;
    const t = f.reduced ? 12.6 : f.t;
    if (k === 0) {
      if (pass === 'under') {
        // one plain-text recipe proposes both: peers, nothing shared from the host
        const ry = Math.min(f.h - 16, A.y + A.R + (narrow ? 44 : 50));
        link(P, A.x + A.R * 0.5, A.y + A.R * 0.87, f.w / 2 - 34, ry, a * 0.9, 'report');
        link(P, B.x - B.R * 0.5, B.y + B.R * 0.87, f.w / 2 + 34, ry, a * 0.9, 'report');
        return;
      }
      control(P, g.ctrl.x, g.ctrl.y, a, true);
      label(P, 'rules', g.ctrl.x, g.ctrl.y + 36, a, { align: 'center', color: pal.accentInk });
      label(P, 'macOS', A.x, A.y + A.R + 20, a, { align: 'center', color: pal.ink });
      label(P, 'Linux', B.x, B.y + B.R + 20, a, { align: 'center', color: pal.ink });
      label(P, 'sudo', A.x, A.y - A.R + 18, a, { align: 'center' });
      label(P, 'sudo', B.x, B.y - B.R + 18, a, { align: 'center' });
      const ry = Math.min(f.h - 16, A.y + A.R + (narrow ? 44 : 50));
      plate(P, 'recipe', f.w / 2, ry, a, 'plain', 'center');
      // a desktop and a simulator in one, Docker and a shell in the other
      const cy = A.y - A.R * (narrow ? 0.08 : 0.42);
      P.fill(pal.paper, a);
      P.ctx.fillRect(A.x - 30, cy - 12, 38, 26);
      P.stroke(pal.ink, a * 0.85, 1.2);
      P.ctx.strokeRect(A.x - 30, cy - 12, 38, 26);
      P.line(A.x - 30, cy - 5, A.x + 8, cy - 5);
      P.fill(pal.paper, a);
      P.ctx.fillRect(A.x + 14, cy - 12, 14, 26);
      P.ctx.strokeRect(A.x + 14, cy - 12, 14, 26);
      P.ctx.globalAlpha = 1;
      for (let j = 0; j < 3; j++) {
        P.fill(pal.paper, a);
        P.ctx.fillRect(B.x - 30 + j * 13, cy - 6, 11, 11);
        P.stroke(pal.ink, a * 0.85, 1.2);
        P.ctx.strokeRect(B.x - 30 + j * 13, cy - 6, 11, 11);
      }
      P.ctx.globalAlpha = 1;
      label(P, '$_', B.x + 18, cy, a, { color: pal.ink });
      return;
    }
    if (k === 1) {
      const rows = narrow ? [f.h * 0.48, f.h * 0.68, f.h * 0.88] : [g.ctrl.y, A.y + 0.15 * A.R, A.y + 0.75 * A.R];
      const x0 = narrow ? 16 : g.ctrl.x + 40;
      const xs0 = narrow ? 92 : x0 + 90;
      const xEnd = f.w - (narrow ? 16 : 30);
      const nodeX = (j: number) => lerp(xs0, xEnd, narrow ? [0.06, 0.5, 0.94][j] : [0.12, 0.45, 0.82][j]);
      if (pass === 'under') {
        // facts: from the boundary, through the control, into a chain
        const bx = A.x + Math.cos(-0.55) * A.R;
        const by = A.y + Math.sin(-0.55) * A.R;
        if (narrow) {
          link(P, A.x + A.R, A.y, g.ctrl.x - 20, g.ctrl.y, a, 'fact');
          link(P, g.ctrl.x + 20, g.ctrl.y, g.ctrl.x + 20, rows[0] - 8, a, 'fact');
          link(P, g.ctrl.x + 20, rows[0], xs0 - 8, rows[0], a, 'fact');
        } else {
          link(P, bx, by, g.ctrl.x - 22, rows[0], a, 'fact');
          link(P, g.ctrl.x + 22, rows[0], xs0 - 8, rows[0], a, 'fact');
        }
        P.stroke(pal.ink, a * 0.5, 1);
        P.line(nodeX(0), rows[0], nodeX(2), rows[0]);
        // a report: told from inside, dotted, on a lane of its own
        const px = A.x + A.R * 0.4;
        const py = A.y + A.R * 0.2;
        link(P, px + 6, py, nodeX(0) - 8, rows[1], a, 'report');
        P.ctx.globalAlpha = 1;
        return;
      }
      control(P, g.ctrl.x, g.ctrl.y, a);
      const tags: Array<[string, typeof pal.ink]> = [
        ['facts', pal.ink],
        ['reports', pal.muted],
        ['opinions', pal.opinionInk],
      ];
      tags.forEach(([s, col], j) => label(P, s, x0, rows[j] + (narrow ? -18 : 0), a, { color: col }));
      const facts = ['POST api.github.com', 'write src/auth.ts', 'write tests/auth.test.ts'];
      facts.forEach((s, j) => {
        factNode(P, nodeX(j), rows[0], a);
        if (!narrow || j === 2) label(P, s, narrow ? xEnd : nodeX(j), rows[0] - 16, a, { align: narrow ? 'right' : 'center', color: pal.ink });
      });
      P.stroke(pal.ink, a * 0.8, 1.2);
      P.circle(A.x + A.R * 0.4, A.y + A.R * 0.2, 5);
      P.ctx.globalAlpha = 1;
      reportNode(P, nodeX(0), rows[1], a);
      label(P, '"only touched auth.ts"', narrow ? xEnd : nodeX(0) + 14, rows[1] + (narrow ? -18 : 0), a, { align: narrow ? 'right' : 'left' });
      if (!narrow) label(P, 'unverified', nodeX(1), rows[1], a);
      opinion(P, nodeX(0), rows[2], 6, a);
      opinion(P, nodeX(1), rows[2], 6, a);
      label(P, 'kept apart from the facts', narrow ? xEnd : nodeX(1) + 16, rows[2] + (narrow ? -18 : 0), a, {
        align: narrow ? 'right' : 'left',
        color: pal.opinionInk,
      });
      return;
    }
    if (k === 2) {
      const cx = g.ctrl.x;
      const gy = A.y;
      const xEnd = f.w - (narrow ? 22 : 48);
      const off = narrow ? Math.min(84, f.h * 0.27) : 0.72 * A.R;
      const ys = [gy - off, gy, gy + off];
      const pos = (j: number, u: number) => ({ x: lerp(cx + 22, xEnd - 9, u), y: lerp(gy, ys[j], u) });
      const vy = narrow ? gy - A.R - 26 : gy - 0.78 * A.R;
      if (pass === 'under') {
        ys.forEach((y) => {
          P.stroke(pal.wire, a * 0.75, 1.1);
          P.line(cx + 22, gy, xEnd - 9, y);
          P.stroke(pal.ink, a * 0.85, 1.2);
          P.circle(xEnd, y, 7);
        });
        link(P, cx, vy + 12, cx, gy - 12, a, 'report');
        P.ctx.globalAlpha = 1;
        return;
      }
      control(P, cx, gy, a);
      label(P, 'rules', cx, gy + 22, a, { align: 'center', color: pal.accentInk });
      // the vault, outside; the real key comes down to the rules
      P.fill(pal.paper, a);
      P.ctx.fillRect(cx - 11, vy - 11, 22, 22);
      P.stroke(pal.ink, a * 0.85, 1.2);
      P.ctx.strokeRect(cx - 11, vy - 11, 22, 22);
      P.fill(pal.accent, a);
      P.disc(cx, vy, 3.5);
      P.ctx.globalAlpha = 1;
      label(P, 'vault', cx + 20, vy, a);
      const hosts = ['api.github.com', 'prod deploy', '169.254.169.254'];
      // on narrow windows the lower two names sit under their hosts, clear of the hold
      hosts.forEach((s, j) => label(P, s, xEnd + 9, ys[j] + (narrow && j > 0 ? 18 : -17), a, { align: 'right', color: pal.ink }));
      if (!narrow) plate(P, 'silo_ref_9f2a', A.x - A.R * 0.55, A.y - A.R * 0.36, a, 'plain', 'left');
      // 1 · the placeholder leaves; at the rules the real key is swapped in for the allowed host
      {
        const c = f.reduced ? 0.62 : cycle(t, 3.2);
        const fade = a * seg(c, 0, 0.05) * (1 - seg(c, 0.88, 0.97));
        if (c < 0.3) {
          const u = eIO(seg(c, 0.02, 0.28));
          P.stroke(pal.ink, fade, 1.2);
          P.circle(lerp(A.x + A.R * 0.2, cx - 14, u), lerp(gy - A.R * 0.2, gy, u), 4.5);
        } else {
          const p = pos(0, eIO(seg(c, 0.32, 0.86)));
          P.fill(pal.accent, fade);
          P.disc(p.x, p.y, 4.5);
        }
        P.ctx.globalAlpha = 1;
        const mid = pos(0, 0.5);
        label(P, 'sk_live_••94a', mid.x, mid.y - 16, a * seg(c, 0.32, 0.4) * (1 - seg(c, 0.88, 0.97)), { align: 'center', color: pal.accentInk });
      }
      // 2 · a deploy holds for you; an opinion can only add a hold
      {
        const h = pos(1, narrow ? 0.36 : 0.45);
        hold(P, h.x, h.y, a, t);
        label(P, 'hold', h.x, h.y - 20, a, { align: 'center', color: pal.warnInk });
        const ox = h.x + (narrow ? 34 : -44);
        const oy = h.y + (narrow ? 34 : 54);
        opinion(P, ox, oy, 6, a);
        link(P, ox + 4, oy - 6, h.x - 5, h.y + 8, a, 'opinion');
        if (!narrow) label(P, 'opinion', ox - 12, oy, a, { align: 'right', color: pal.opinionInk });
      }
      // 3 · a call to the cloud metadata address stops at the boundary and goes back
      {
        const c = f.reduced ? 0.3 : cycle(t, 3.2, 1.6);
        const stop = pos(2, 0.22);
        const ang = Math.atan2(ys[2] - gy, xEnd - cx);
        stopBar(P, stop.x, stop.y, ang, a);
        label(P, 'deny', stop.x + 14, stop.y + 14, a, { color: pal.bad });
        const go = eIO(seg(c, 0.05, 0.3));
        const back = eIO(seg(c, 0.34, 0.62));
        const start = { x: cx + 26, y: gy + 4 };
        const hit = pos(2, 0.17);
        if (c < 0.64) {
          P.fill(pal.ink, a);
          P.disc(lerp(lerp(start.x, hit.x, go), start.x, back), lerp(lerp(start.y, hit.y, go), start.y, back), 3.5);
          P.ctx.globalAlpha = 1;
        }
      }
      return;
    }
    // 3 · rewind and forks
    const ck = (j: number, d: number) => ({ x: A.x + Math.cos(CK[j]) * (A.R + d), y: A.y + Math.sin(CK[j]) * (A.R + d) });
    if (pass === 'under') {
      const from = ck(2, 26);
      P.stroke(pal.ink, a * 0.6, 1.1);
      P.ctx.beginPath();
      P.ctx.moveTo(from.x, from.y);
      P.ctx.quadraticCurveTo(B.x, from.y - 6, B.x, B.y - B.R - 10);
      P.ctx.stroke();
      if (!narrow) {
        const bx = Math.min(f.w - 50, B.x + B.R + 150);
        const by = B.y + B.R * 0.6;
        P.stroke(pal.wire, a * 0.8, 1.1);
        P.ctx.setLineDash([4, 4]);
        P.ctx.beginPath();
        P.ctx.moveTo(B.x + B.R + 8, B.y);
        P.ctx.quadraticCurveTo(bx, B.y - 10, bx, by - 22);
        P.ctx.stroke();
        P.circle(bx, by, 20);
        P.ctx.setLineDash([]);
      }
      P.ctx.globalAlpha = 1;
      return;
    }
    CK.forEach((_, j) => {
      const p0 = ck(j, 8);
      const p1 = ck(j, 24);
      P.stroke(j === CK_SEL ? pal.accent : pal.ink, a, j === CK_SEL ? 2.2 : 1.6);
      P.line(p0.x, p0.y, p1.x, p1.y);
      if (!narrow || j === CK_SEL) {
        const lp = ck(j, 44);
        label(P, `ck-0${j + 1}`, lp.x, lp.y, a, { align: 'center', color: j === CK_SEL ? pal.accentInk : pal.muted });
      }
    });
    const c = f.reduced ? 0.6 : cycle(t, 4.4);
    const sweep = eIO(seg(c, 0.22, 0.48));
    const fade = a * (1 - seg(c, 0.8, 0.98));
    if (sweep > 0) {
      P.stroke(pal.accent, fade, 2.4);
      P.ctx.lineCap = 'round';
      P.ctx.beginPath();
      P.ctx.arc(A.x, A.y, A.R + 16, lerp(NOW, CK[CK_SEL], sweep), NOW);
      P.ctx.stroke();
      P.ctx.lineCap = 'butt';
      P.ctx.globalAlpha = 1;
    }
    const nowP = { x: A.x + Math.cos(NOW) * (A.R + 16), y: A.y + Math.sin(NOW) * (A.R + 16) };
    P.fill(pal.ink, a);
    P.disc(nowP.x, nowP.y, 3.5);
    P.ctx.globalAlpha = 1;
    label(P, 'rewind', nowP.x + 10, nowP.y - 10, fade * seg(c, 0.22, 0.3), { color: pal.accentInk });
    label(P, narrow ? 'fork' : 'fork · 0 copied secrets', B.x, B.y + B.R + 20, a, { align: 'center', color: pal.ink });
    if (!narrow) {
      const bx = Math.min(f.w - 50, B.x + B.R + 150);
      label(P, 'bin', bx, B.y + B.R * 0.6 + 34, a, { align: 'center' });
    }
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
