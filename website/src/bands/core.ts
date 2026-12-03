// Band 4: extensions on a small core. The four primitives, each drawn as its own mark, converge on the
// core: Silo's mark, with one notch on its rim for each tool it lends (read, alert, hold, pause, deny).
// Two extensions run in computers of their own, each with its own rules. One beat at a time, an
// extension's call lights a notch and lands on your computer as a protective act. A call for a tool
// that does not exist (grant, delete ck-02) reaches the rim where there is no notch, and comes apart.

import { paintBrackets, paintCore } from '../trilogy/sculpture/collimator';
import { DEG, clamp, eIO, eO, hash01, lerp, seg } from '../trilogy/sculpture/math';
import type { Painter } from '../trilogy/sculpture/paint';
import { NP } from '../trilogy/sculpture/swarm';
import { Agents, agentCount, bead, dot, field, hold, label, link, rail, ring, ripple, spine, stopBar, type Geo } from './marks';
import { mountBand, type BandFrame, type BandHandle } from './runtime';

const yours = new Agents(5);
const exts = new Agents(61);
const minis = new Agents(83);

const BEAT = 1.9;
const BEATS = 6;
const PERIOD = BEAT * BEATS;
const TOOLS = ['read', 'alert', 'hold', 'pause', 'deny'] as const;
/** The landings, in order: [tool index, extension]. The fifth beat is the call for a tool that does not exist. */
const ACTS: ReadonlyArray<[number, number]> = [
  [1, 0],
  [2, 1],
  [3, 0],
  [4, 1],
];
const PAUSE_FROM = 2 * BEAT + 0.85;
const PAUSE_LEN = 0.6;
/** Held under reduced motion: the hold just closed. */
const KEY_T = BEAT + 1.2;

/** How far your computer's agents lag behind while they were paused, so they freeze and pick up again. */
function pauseLag(t: number) {
  const k = Math.floor(t / PERIOD);
  return k * PAUSE_LEN + clamp((t % PERIOD) - PAUSE_FROM, 0, PAUSE_LEN);
}

interface Layout {
  marks: { x: number; y: number }[];
  core: { x: number; y: number; s: number };
  notch: (j: number) => { x: number; y: number; lx: number; ly: number; ang: number };
  ext: Geo[];
  extRail: { x: number; y: number }[];
  extLabel: { x: number; y: number; align: CanvasTextAlign }[];
  you: Geo;
  youRail: { x: number; y: number };
  landing: (j: number) => number;
  youLabel: { x: number; y: number };
  narrow: boolean;
}

function layout(w: number, h: number): Layout {
  if (w < 600) {
    const core = { x: w / 2, y: 236, s: 1 };
    const ext = [
      { x: w * 0.25, y: 362, R: 30 },
      { x: w * 0.75, y: 362, R: 30 },
    ];
    const you = { x: w / 2, y: h + 30, R: 160 };
    return {
      narrow: true,
      marks: [0, 1, 2, 3].map((j) => ({ x: w * (j % 2 === 0 ? 0.25 : 0.75), y: j < 2 ? 44 : 120 })),
      core,
      notch: (j) => {
        const ang = (-34 + j * 17) * DEG;
        return { x: core.x + Math.cos(ang) * 30, y: core.y + Math.sin(ang) * 30, lx: core.x + 48, ly: core.y + (j - 2) * 17, ang };
      },
      ext,
      extRail: [
        { x: ext[0].x - ext[0].R - 30, y: ext[0].y },
        { x: ext[1].x + ext[1].R + 30, y: ext[1].y },
      ],
      extLabel: ext.map((e) => ({ x: e.x, y: e.y + e.R + 20, align: 'center' as CanvasTextAlign })),
      you,
      youRail: { x: you.x - Math.cos(50 * DEG) * (you.R + 30), y: you.y - Math.sin(50 * DEG) * (you.R + 30) },
      landing: (j) => (-90 + (j - 1.5) * 16) * DEG,
      youLabel: { x: w / 2, y: you.y - you.R - 24 },
    };
  }
  const core = { x: w * 0.4, y: h * 0.5, s: 1.2 };
  const ext = [
    { x: w * 0.63, y: h * 0.27, R: 34 },
    { x: w * 0.63, y: h * 0.73, R: 34 },
  ];
  const you = { x: w * 0.86, y: h * 0.5, R: Math.min(h * 0.26, w * 0.1) };
  return {
    narrow: false,
    marks: [
      { x: w * 0.13, y: h * 0.16 },
      { x: w * 0.08, y: h * 0.39 },
      { x: w * 0.08, y: h * 0.62 },
      { x: w * 0.13, y: h * 0.85 },
    ],
    core,
    notch: (j) => {
      const ang = (-40 + j * 20) * DEG;
      const r = 24 * core.s + 6;
      return { x: core.x + Math.cos(ang) * r, y: core.y + Math.sin(ang) * r, lx: core.x + Math.cos(ang) * (r + 22) + 4, ly: core.y + Math.sin(ang) * (r + 22), ang };
    },
    ext,
    extRail: [
      { x: ext[0].x, y: ext[0].y - ext[0].R - 22 },
      { x: ext[1].x, y: ext[1].y + ext[1].R + 22 },
    ],
    extLabel: ext.map((e) => ({ x: e.x + e.R + 16, y: e.y, align: 'left' as CanvasTextAlign })),
    you,
    youRail: { x: you.x + Math.cos(-100 * DEG) * (you.R + 28), y: you.y + Math.sin(-100 * DEG) * (you.R + 28) },
    landing: (j) => (180 + (j - 1.5) * 14) * DEG,
    youLabel: { x: you.x, y: you.y + you.R + 22 },
  };
}

/** The four primitives as their own marks. */
function primitiveMarks(P: Painter, L: Layout, t: number) {
  const pal = P.pal;
  const names = ['computers', 'outside record', 'boundary', 'rewind & forks'];
  L.marks.forEach((m, j) => {
    const ly = m.y + (L.narrow ? 30 : 34);
    label(P, names[j], m.x, ly, 1, { align: 'center' });
    if (j === 0) {
      const g = { x: m.x, y: m.y, R: 17 };
      minis.place(g, t, 0, 24);
      minis.draw(P, 0, 24, 1, 0.9);
      ring(P, g, 1, {});
    } else if (j === 1) {
      spine(P, m.x, m.y - 20, m.x, m.y + 20, [0.25, 0.45, 0.65, 0.85].map((u) => ({ u, on: 1 })), t, 1, { dir: 1 });
    } else if (j === 2) {
      rail(P, m.x, m.y, 1);
      bead(P, m.x, m.y, 1);
    } else {
      P.stroke(pal.ink, 0.8, P.HW);
      P.ctx.beginPath();
      P.ctx.arc(m.x, m.y + 14, 18, -160 * DEG, -20 * DEG);
      P.ctx.stroke();
      P.stroke(pal.accent, 1, P.BW);
      P.ctx.beginPath();
      P.ctx.arc(m.x, m.y + 14, 18, -130 * DEG, -70 * DEG);
      P.ctx.stroke();
      P.ctx.globalAlpha = 1;
      for (const a of [-130, -70]) {
        const c = Math.cos(a * DEG);
        const s = Math.sin(a * DEG);
        P.stroke(pal.ink, 1, P.BW);
        P.line(m.x + c * 20, m.y + 14 + s * 20, m.x + c * 27, m.y + 14 + s * 27);
      }
      P.ctx.globalAlpha = 1;
    }
  });
}

function draw(f: BandFrame) {
  const { P, pal, w, h, narrow } = f;
  const t = f.reduced ? KEY_T : f.t;
  const L = layout(w, h);
  const core = L.core;
  const coreR = 24 * core.s;
  field(P, w, h, w / 2, h / 2, narrow ? w : w * 0.55, 1, [{ x: core.x, y: core.y, R: coreR + 8 }, ...L.ext, L.you]);

  // the primitives converge on the core
  L.marks.forEach((m) => {
    const ang = Math.atan2(m.y - core.y, m.x - core.x);
    const ex = core.x + Math.cos(ang) * (coreR + 10);
    const ey = core.y + Math.sin(ang) * (coreR + 10);
    const sx = narrow ? m.x + (m.x < core.x ? 28 : -28) : m.x + 30;
    const sy = m.y;
    P.stroke(pal.ink, 0.35, P.HW);
    P.ctx.beginPath();
    P.ctx.moveTo(sx, sy);
    P.ctx.quadraticCurveTo(lerp(sx, ex, 0.6), sy, ex, ey);
    P.ctx.stroke();
    P.ctx.globalAlpha = 1;
  });
  primitiveMarks(P, L, t);

  const ph = ((t % PERIOD) + PERIOD) % PERIOD;
  const beat = Math.floor(ph / BEAT);
  const u = (ph - beat * BEAT) / BEAT;
  const cycleN = Math.floor(t / PERIOD);

  // the core: the mark, with one notch for each tool it lends
  paintBrackets(P, core.x, core.y, core.s, pal.ink, 1);
  paintCore(P, core.x, core.y, 0, 8 * core.s, 1, pal.accent, 1);
  label(P, 'core', narrow ? core.x - coreR - 14 : core.x, narrow ? core.y : core.y + coreR + 20, 1, { align: narrow ? 'right' : 'center', color: pal.ink });
  TOOLS.forEach((name, j) => {
    const n = L.notch(j);
    const act = beat < ACTS.length ? ACTS[beat] : null;
    const lit = act && act[0] === j ? seg(u, 0.3, 0.36) * (1 - seg(u, 0.75, 0.9)) : 0;
    P.stroke(lit > 0.05 ? pal.accent : pal.ink, lit > 0.05 ? 1 : 0.7, lit > 0.05 ? P.BW : P.HW);
    P.line(n.x, n.y, n.x + Math.cos(n.ang) * 8, n.y + Math.sin(n.ang) * 8);
    P.ctx.globalAlpha = 1;
    label(P, name, n.lx, n.ly, 1, { color: lit > 0.05 ? pal.ink : pal.muted });
  });

  // the extensions: computers of their own, each with its own rules; they read the record, and call the core
  exts.flex.reset(t);
  L.ext.forEach((e, j) => {
    const n = agentCount(e.R);
    exts.place(e, t, j * 60, n, { phase: j * 1.3 });
    exts.draw(P, j * 60, n, 1);
    ring(P, e, 1, { dbl: true, color: pal.opinion });
    const r = L.extRail[j];
    rail(P, r.x, r.y, 1, false);
    bead(P, r.x, r.y, 1);
    const lb = L.extLabel[j];
    label(P, j === 0 ? 'spend budget' : 'deploy guard', lb.x, lb.y, 1, { align: lb.align, color: pal.ink });
    // its line to the core
    const ang = Math.atan2(core.y - e.y, core.x - e.x);
    link(P, e.x + Math.cos(ang) * (e.R + 8), e.y + Math.sin(ang) * (e.R + 8), core.x + Math.cos(ang + Math.PI) * (coreR + (narrow ? 16 : 74)), core.y + Math.sin(ang + Math.PI) * (coreR + (narrow ? 16 : 74)), 1, 'wire');
    // it reads the record
    if (!narrow) {
      const rec = L.marks[1];
      P.stroke(pal.ink, 0.28, P.HW);
      P.ctx.setLineDash([3, 6]);
      P.ctx.beginPath();
      P.ctx.moveTo(e.x - e.R - 6, e.y);
      P.ctx.quadraticCurveTo(core.x, j === 0 ? core.y - coreR - 90 : core.y + coreR + 110, rec.x + 14, rec.y);
      P.ctx.stroke();
      P.ctx.setLineDash([]);
      P.ctx.globalAlpha = 1;
    }
  });

  // your computer: a computer like any other, its own rules and checkpoints; protective acts land on it
  const you = L.you;
  const yn = Math.min(agentCount(you.R), NP);
  yours.place(you, t - pauseLag(t), 0, yn);
  yours.draw(P, 0, yn, 1);
  ring(P, you, 1, { dbl: true });
  rail(P, L.youRail.x, L.youRail.y, 1);
  bead(P, L.youRail.x, L.youRail.y, 1);
  for (const a of narrow ? [-58, -40] : [-62, -44]) {
    const c = Math.cos(a * DEG);
    const s = Math.sin(a * DEG);
    P.stroke(pal.ink, 0.9, P.BW);
    P.line(you.x + c * (you.R + 4), you.y + s * (you.R + 4), you.x + c * (you.R + 16), you.y + s * (you.R + 16));
  }
  P.ctx.globalAlpha = 1;
  label(P, 'your computer', L.youLabel.x, L.youLabel.y, 1, { align: 'center', color: pal.ink });

  if (beat < ACTS.length) {
    // one protective act: from the extension to its notch, then on to your computer
    const [tool, ei] = ACTS[beat];
    const e = L.ext[ei];
    const n = L.notch(tool);
    const ang = L.landing(beat);
    const land = { x: you.x + Math.cos(ang) * you.R, y: you.y + Math.sin(ang) * you.R };
    const a1 = eIO(seg(u, 0.02, 0.3));
    const a2 = eIO(seg(u, 0.36, 0.6));
    if (u < 0.31) dot(P, lerp(e.x, n.x, a1), lerp(e.y, n.y, a1), seg(u, 0.02, 0.06), 3, pal.opinion);
    else if (u < 0.61) dot(P, lerp(n.x, land.x, a2), lerp(n.y, land.y, a2), 1, 3, pal.opinion);
    ripple(P, n.x, n.y, seg(u, 0.3, 0.42), 3, 12, pal.accent, 1);
    const on = seg(u, 0.6, 0.66) * (1 - seg(u, 0.9, 1));
    const out = { x: you.x + Math.cos(ang) * (you.R + 20), y: you.y + Math.sin(ang) * (you.R + 20) };
    if (tool === 1) {
      // alert: a small card with an amber dot, outside the boundary
      const cx = out.x + Math.cos(ang) * 6;
      const cy = out.y + Math.sin(ang) * 6;
      P.fill(pal.paper, on);
      P.ctx.beginPath();
      P.ctx.roundRect(cx - 14, cy - 7, 28, 14, 7);
      P.ctx.fill();
      P.stroke(pal.ink, on * 0.8, P.HW);
      P.ctx.stroke();
      P.fill(pal.warn, on);
      P.disc(cx - 6, cy, 2.6);
      P.ctx.globalAlpha = 1;
    } else if (tool === 2) {
      // hold: a call on its way out waits in an amber collar at the boundary
      const go = eIO(seg(u, 0.5, 0.64));
      const call = { x: lerp(you.x + Math.cos(ang) * you.R * 0.5, land.x, go), y: lerp(you.y + Math.sin(ang) * you.R * 0.5, land.y, go) };
      if (u < 0.66) dot(P, call.x, call.y, seg(u, 0.5, 0.54));
      hold(P, land.x, land.y, on, seg(u, 0.64, 0.72));
    } else if (tool === 3) {
      // pause: a pause mark on the rim; the agents stand still for a moment
      const nx = Math.cos(ang + Math.PI / 2);
      const ny = Math.sin(ang + Math.PI / 2);
      P.stroke(pal.ink, on, P.BW);
      for (const sg of [-1, 1]) {
        const bx = out.x + nx * sg * 4;
        const by = out.y + ny * sg * 4;
        P.line(bx - Math.cos(ang) * 6, by - Math.sin(ang) * 6, bx + Math.cos(ang) * 6, by + Math.sin(ang) * 6);
      }
      P.ctx.globalAlpha = 1;
    } else {
      // deny: a call on its way out stops at a red bar on the boundary
      const go = eIO(seg(u, 0.5, 0.64));
      const back = eIO(seg(u, 0.66, 0.8));
      const inner = { x: you.x + Math.cos(ang) * you.R * 0.5, y: you.y + Math.sin(ang) * you.R * 0.5 };
      if (u > 0.5 && u < 0.8) {
        const p = { x: lerp(inner.x, land.x, go), y: lerp(inner.y, land.y, go) };
        dot(P, lerp(p.x, inner.x, back), lerp(p.y, inner.y, back), 1);
      }
      stopBar(P, land.x, land.y, ang, on);
    }
  } else if (beat === ACTS.length) {
    // a call for a tool that does not exist: it reaches the rim where there is no notch, and comes apart
    const grant = cycleN % 2 === 0;
    const e = L.ext[grant ? 0 : 1];
    const hitAng = (grant ? 118 : -118) * DEG;
    const hit = { x: core.x + Math.cos(hitAng) * (coreR + 6), y: core.y + Math.sin(hitAng) * (coreR + 6) };
    const go = eIO(seg(u, 0.05, 0.42));
    const name = grant ? 'grant' : 'delete ck-02';
    const la = seg(u, 0.05, 0.12) * (1 - seg(u, 0.5, 0.62));
    label(P, name, narrow ? e.x : e.x - e.R - 12, narrow ? e.y - e.R - 16 : e.y + (grant ? -22 : 22), la * 0.85, { align: narrow ? 'center' : 'right', color: pal.bad });
    if (u < 0.43) dot(P, lerp(e.x, hit.x, go), lerp(e.y, hit.y, go), 0.85 * seg(u, 0.05, 0.1), 3, pal.bad);
    const br = seg(u, 0.42, 0.8);
    if (br > 0 && br < 1) {
      for (let k = 0; k < 5; k++) {
        const ka = (hash01(k + 7) - 0.5) * 2.4 + Math.atan2(hit.y - e.y, hit.x - e.x) + Math.PI;
        const d = 4 + 22 * eO(br) * (0.6 + 0.4 * hash01(k + 11));
        dot(P, hit.x + Math.cos(ka) * d, hit.y + Math.sin(ka) * d, 0.7 * (1 - br), 1.6, pal.bad);
      }
    }
  }
}

export function mountCore(host: HTMLElement): BandHandle | null {
  return mountBand(host, { draw });
}
