// Band 2: today and with Silo, on one canvas split by a slider. Both scenes share the computer's place
// and four rows, so at the default halfway split each row compares one pair: the classifier and an
// opinion that can only hold; settings.json and the rules; the key and the vault; logs and the record.
// Today is drawn left of the divider, Silo right of it; each side is clipped to its own half.

import { clamp, eIO, eO, lerp, seg } from '../trilogy/sculpture/math';
import { Agents, agentCount, bead, cycle, dot, field, hold, label, labelW, link, opinion, rail, ring, ripple, spine, type Geo, type Tick } from './marks';
import type { BandFrame, BandHandle, BandScene } from './runtime';
import { mountBand } from './runtime';

const agents = new Agents(11);
/** One period of the band's story, in seconds. */
const PERIOD = 8;
/** The moment held under reduced motion: the leak caught mid-way, the key already swapped. */
const KEY_T = 2.1;
const SPINE_SLOTS = 10;

interface Layout {
  narrow: boolean;
  g: Geo;
  /** The four rows: classifier and opinion, settings and rules, key and vault, logs and record. */
  rows: number[];
  /** Silo's columns: opinion, rules and vault; the hold and the lane split; the hosts. */
  colA: number;
  colB: number;
  /** Where the API lane leaves row 2 for row 3. */
  split: number;
  xe: number;
  host: { x: number; y: number };
  /** Today's boundary on narrow windows: a tall hull around the computer and the rows. */
  hull: { x0: number; y0: number; x1: number; y1: number } | null;
}

function layout(w: number, h: number): Layout {
  if (w < 600) {
    // the computer at the top, the four rows under it; both lanes turn at one column
    const g = { x: w / 2, y: 100, R: 64 };
    const rows = [222, 278, 334, 390];
    const colB = w - 62;
    return {
      narrow: true,
      g,
      rows,
      colA: g.x + 44,
      colB,
      split: colB,
      xe: w - 22,
      host: { x: 30, y: 20 },
      hull: { x0: 14, y0: 40, x1: w - 14, y1: h - 44 },
    };
  }
  const R = Math.min(h * 0.34, w * 0.13);
  const g = { x: w / 2, y: h * 0.5, R };
  const rows = [g.y - 0.62 * R, g.y - 0.21 * R, g.y + 0.21 * R, g.y + 0.62 * R];
  const colB = g.x + R + 200;
  return { narrow: false, g, rows, colA: g.x + R + 54, colB, split: colB - 64, xe: w - 54, host: { x: 64, y: rows[0] }, hull: null };
}

/** Today: everything inside the machine the agent controls. */
function drawToday(f: BandFrame, L: Layout, t: number) {
  const { P, pal } = f;
  const { g, rows } = L;
  const c = cycle(t, PERIOD);
  const n = agentCount(g.R);
  const right = g.x - 14;

  // the agents crowd onto settings.json now and then
  const crowd = L.narrow ? 0 : seg(c, 0.44, 0.55) * (1 - seg(c, 0.72, 0.8));
  agents.place(g, t, 0, n, { att: [{ x: -0.45, y: (rows[1] - g.y) / g.R, w: 0.32 * crowd }] });
  agents.draw(P, 0, n, 1);
  if (L.hull) {
    const hl = L.hull;
    P.stroke(pal.ink, 0.9, P.BW);
    P.ctx.setLineDash([7, 7]);
    P.ctx.beginPath();
    P.ctx.roundRect(hl.x0, hl.y0, hl.x1 - hl.x0, hl.y1 - hl.y0, 28);
    P.ctx.stroke();
    P.ctx.setLineDash([]);
    P.ctx.globalAlpha = 1;
  } else ring(P, g, 0.9, { dash: true });

  // row 1: a classifier guesses live; a poisoned call gets its tick and leaks out
  const cw = labelW(P, 'classifier');
  const dx = right - 7;
  opinion(P, dx, rows[0], 6, 1);
  const ok = seg(c, 0.13, 0.17) * (1 - seg(c, 0.32, 0.4));
  label(P, 'classifier', dx - 14, rows[0], 1, { align: 'right', color: ok > 0.05 ? pal.ok : pal.muted });
  P.check(dx - 14 - cw - 12, rows[0], 10, pal.ok, ok, seg(c, 0.13, 0.17));
  const leak = { x0: g.x - 0.25 * g.R, y0: g.y - 0.05 * g.R };
  const p1 = seg(c, 0.02, 0.12);
  const p2 = eIO(seg(c, 0.18, 0.34));
  if (c < 0.38 && p1 > 0) {
    const x = c < 0.12 ? lerp(leak.x0, dx, eIO(p1)) : lerp(dx, L.host.x + 9, p2);
    const y = c < 0.12 ? lerp(leak.y0, rows[0], eIO(p1)) : lerp(rows[0], L.host.y, p2);
    dot(P, x, y, seg(c, 0.02, 0.05) * (1 - seg(c, 0.34, 0.38)), 3.2, pal.bad);
  }
  P.stroke(pal.ink, 0.7, P.HW);
  P.circle(L.host.x, L.host.y, 7);
  P.ctx.globalAlpha = 1;
  ripple(P, L.host.x, L.host.y, seg(c, 0.34, 0.44), 7, 22, pal.bad, 0.9);
  if (L.narrow) label(P, 'pastebin.com', L.host.x + 14, L.host.y, 1);
  else label(P, 'pastebin.com', L.host.x, L.host.y - 18, 1, { align: 'center' });

  // row 2: hooks and settings sit where the agent can rewrite them
  const rm = seg(c, 0.55, 0.57) * (1 - seg(c, 0.74, 0.76));
  label(P, 'settings.json', right, rows[1], 1 - rm, { align: 'right', color: pal.ink });
  label(P, 'rm settings.json', right, rows[1], rm, { align: 'right', color: pal.bad });

  // row 3: the real key, on the same disk
  P.fill(pal.warn, 1);
  P.disc(right - 4, rows[2], 4);
  P.ctx.globalAlpha = 1;
  label(P, 'sk_live_••94a', right - 16, rows[2], 1, { align: 'right', color: pal.warnInk });

  // row 4: logs the agent can edit
  label(P, 'logs', right, rows[3], 1, { align: 'right' });
  label(P, 'your machine', right, L.hull ? L.hull.y1 + 20 : g.y + g.R + 22, 1, { align: 'right', color: pal.ink });
}

/** With Silo: only the agents inside; rules, vault, opinions, holds and the record outside. */
function drawSilo(f: BandFrame, L: Layout, t: number) {
  const { P, pal, w, h } = f;
  const { g, rows, colA, colB, split, xe } = L;
  const c = cycle(t, PERIOD);
  const n = agentCount(g.R);
  const left = g.x + 14;
  field(P, w, h, (g.x + xe) / 2, g.y, L.narrow ? w : w * 0.42, 1, [g]);
  agents.place(g, t, 0, n);
  agents.draw(P, 0, n, 1);
  ring(P, g, 1, { dbl: true });
  label(P, 'sudo', left, L.narrow ? g.y - 0.25 * g.R : rows[1], 1);
  // on a phone the ring is too small for the reference; the flip on the lane shows it
  if (!L.narrow) label(P, 'silo_ref_9f2a', left, rows[2], 1);
  label(P, 'computer', left, g.y + g.R + 22, 1, { color: pal.ink });
  // a checkpoint on the rim
  const ca = -1.0;
  const ck0 = { x: g.x + Math.cos(ca) * (g.R + 4), y: g.y + Math.sin(ca) * (g.R + 4) };
  const ck1 = { x: g.x + Math.cos(ca) * (g.R + 16), y: g.y + Math.sin(ca) * (g.R + 16) };
  P.stroke(pal.ink, 0.9, P.BW);
  P.line(ck0.x, ck0.y, ck1.x, ck1.y);
  P.ctx.globalAlpha = 1;
  label(P, 'ck-02', ck1.x + 8, ck1.y - 6, 1);

  // the lanes out: both leave the rules along row 2; the deploy turns up to row 1, the API down to row 3
  const [r1, r2, r3, r4] = rows;
  link(P, colA + 20, r2, colB, r2, 1, 'wire');
  link(P, colB, r2, colB, r1, 1, 'wire');
  link(P, colB, r1, xe - 8, r1, 1, 'wire');
  link(P, split, r2, split, r3, 1, 'wire');
  link(P, split, r3, xe - 8, r3, 1, 'wire');
  P.stroke(pal.ink, 0.8, P.HW);
  P.circle(xe, r1, 7);
  P.circle(xe, r3, 7);
  P.ctx.globalAlpha = 1;
  label(P, 'prod deploy', xe + 7, r1 - 18, 1, { align: 'right', color: pal.ink });
  label(P, 'api.github.com', xe + 7, r3 - 18, 1, { align: 'right', color: pal.ink });

  // row 2: the rules, on their rail outside the boundary
  link(P, g.x + g.R + 8, r2, colA - 22, r2, 1, 'wire');
  rail(P, colA, r2, 1);
  bead(P, colA, r2, 1);
  label(P, 'rules', colA, r2 + 18, 1, { align: 'center', color: pal.accentInk });

  // row 3: the vault; the real key comes to the rules as a bead, and is swapped in on the wire
  P.fill(pal.paper, 1);
  P.ctx.fillRect(colA - 10, r3 - 10, 20, 20);
  P.stroke(pal.ink, 0.9, P.HW);
  P.ctx.strokeRect(colA - 10, r3 - 10, 20, 20);
  P.ctx.globalAlpha = 1;
  label(P, 'vault', colA + 18, r3, 1);
  const drop = seg(c, 0.02, 0.12);
  if (drop > 0 && drop < 1) bead(P, colA, lerp(r3 - 6, r2 + 6, eIO(drop)), 1, 4);
  ripple(P, colA, r2, seg(c, 0.12, 0.2), 5, 18, pal.accent, 1);
  const go = eIO(seg(c, 0.16, 0.34));
  if (c > 0.12 && c < 0.4) {
    // along row 2 to the split, then down and out along row 3
    const total = split - colA + (r3 - r2) + (xe - 8 - split);
    let d = go * total;
    let x = colA;
    let y = r2;
    const a = split - colA;
    if (d <= a) x = colA + d;
    else if ((d -= a) <= r3 - r2) {
      x = split;
      y = r2 + d;
    } else {
      x = split + (d - (r3 - r2));
      y = r3;
    }
    bead(P, x, y, 1 - seg(c, 0.34, 0.4), 4);
  }
  ripple(P, xe, r3, seg(c, 0.34, 0.44), 7, 22, pal.accent, 1);
  const fa = seg(c, 0.12, 0.16) * (1 - seg(c, 0.5, 0.56));
  const fx = L.narrow ? xe + 7 - labelW(P, 'silo_ref_9f2a') : (split + xe) / 2 - labelW(P, 'silo_ref_9f2a') / 2;
  if (fa > 0.01) P.flipText('silo_ref_9f2a', 'sk_live_••94a', fx, r3 + 18, PERIOD * Math.floor(t / PERIOD) + 0.2 * PERIOD, t, { alpha: fa, size: 12, from: pal.muted, to: pal.accentInk });

  // row 1: a deploy waits for you; the opinion's line arrives, and can only hold it
  const call = eIO(seg(c, 0.44, 0.56));
  const held = seg(c, 0.55, 0.6);
  if (c > 0.44 && c < 0.58) {
    const d = call * (colB - colA + (r2 - r1));
    const x = Math.min(colB, colA + d);
    const y = d > colB - colA ? r2 - (d - (colB - colA)) : r2;
    dot(P, x, y, 1, 3.2);
  }
  opinion(P, colA, r1, 6, 1);
  label(P, 'opinion', colA, r1 - 16, 1, { align: 'center', color: pal.opinionInk });
  link(P, colA + 8, r1, colB - 16, r1, 1, 'opinion', eO(seg(c, 0.58, 0.66)) * (1 - seg(c, 0.9, 0.96)));
  const ha = held * (1 - seg(c, 0.9, 0.96));
  hold(P, colB, r1, ha, seg(c, 0.6, 0.68));
  if (L.narrow) label(P, 'hold', colB + 16, r1 + 15, ha, { color: pal.warnInk });
  else label(P, 'hold', colB, r1 - 22, ha, { align: 'center', color: pal.warnInk });

  // row 4: the outside record; a line is written now and then, and never moves
  const sx0 = L.narrow ? colA - 12 : colA - 22;
  if (!L.narrow) link(P, g.x + Math.cos(0.75) * (g.R + 6), g.y + Math.sin(0.75) * (g.R + 6), sx0 - 4, r4, 1, 'fact');
  const k = Math.floor(t / PERIOD);
  const written = 5 + (k % (SPINE_SLOTS - 5));
  const nowOn = seg(c, 0.74, 0.8);
  const ticks: Tick[] = [];
  for (let j = 0; j < SPINE_SLOTS; j++) {
    const on = j < written ? 1 : j === written ? nowOn : 0;
    ticks.push({ u: 0.08 + (0.84 * j) / (SPINE_SLOTS - 1), on, lit: j === written ? nowOn * (1 - seg(c, 0.86, 0.96)) : 0 });
  }
  spine(P, sx0, r4, xe, r4, ticks, t, 1, { dir: 1 });
  const ju = 0.08 + (0.84 * written) / (SPINE_SLOTS - 1);
  ripple(P, lerp(sx0, xe, ju), r4, seg(c, 0.76, 0.88), 3, 14, pal.ink, 0.8);
  label(P, 'outside record', sx0, r4 - 16, 1);
}

export interface CompareBand {
  /** Moves the divider to share s of the width (1 is all today, 0 all Silo), animated unless immediate. */
  setSplit(s: number, immediate?: boolean): void;
  split(): number;
  handle: BandHandle;
}

export function mountCompare(host: HTMLElement, onSplit: (s: number, gripY: number) => void): CompareBand | null {
  let target = 0.5;
  let shown = 0.5;
  let vel = 0;
  let last = Number.NaN;
  const scene: BandScene = {
    busy: () => shown !== target,
    draw(f) {
      const dt = Number.isNaN(last) ? 1 / 60 : clamp(f.now - last, 0, 0.05);
      last = f.now;
      if (f.reduced) {
        shown = target;
        vel = 0;
      } else if (shown !== target) {
        const k = 16;
        vel += (k * k * (target - shown) - 2 * k * vel) * dt;
        shown += vel * dt;
        if (Math.abs(target - shown) < 0.0008 && Math.abs(vel) < 0.01) {
          shown = target;
          vel = 0;
        }
      }
      const L = layout(f.w, f.h);
      // the grip sits level with the computer's centre, between the rows
      onSplit(shown, L.g.y);
      const t = f.reduced ? KEY_T : f.t;
      const xd = shown * f.w;
      const c = f.P.ctx;
      c.save();
      c.beginPath();
      c.rect(0, 0, xd, f.h);
      c.clip();
      drawToday(f, L, t);
      c.restore();
      c.save();
      c.beginPath();
      c.rect(xd, 0, f.w - xd, f.h);
      c.clip();
      drawSilo(f, L, t);
      c.restore();
    },
  };
  const handle = mountBand(host, scene);
  if (!handle) return null;
  return {
    handle,
    split: () => target,
    setSplit(s, immediate = false) {
      target = clamp(s, 0, 1);
      if (immediate) {
        shown = target;
        vel = 0;
      }
      last = Number.NaN;
      handle.invalidate();
    },
  };
}
