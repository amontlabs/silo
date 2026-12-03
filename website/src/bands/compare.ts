// Band 2: today and with Silo, on one canvas, split by a slider. Both scenes share the computer's place;
// the left of the divider shows today (everything inside the machine the agent controls), the right
// shows Silo (only the agents inside; rules, record, vault, opinions and holds outside).

import { clamp, eIO, lerp, seg } from '../trilogy/sculpture/math';
import { NP } from '../trilogy/sculpture/swarm';
import { Agents, boundary, control, cycle, dots, factNode, field, hold, label, link, opinion, plate, type Geo } from './marks';
import type { BandFrame, BandHandle, BandScene } from './runtime';
import { mountBand } from './runtime';

const agents = new Agents(11);

interface Layout {
  g: Geo;
  narrow: boolean;
}

const layout = (w: number, h: number): Layout => {
  const narrow = w < 600;
  if (narrow) return { narrow, g: { x: w / 2, y: 150, R: Math.min(125, w * 0.32) } };
  return { narrow, g: { x: w / 2, y: h * 0.52, R: Math.min(h * 0.36, w * 0.14) } };
};

/** Where today's plates sit inside the machine, in units of its radius. */
const TODAY = [
  { text: 'classifier (live)', short: 'classifier', kind: 'opinion' as const, side: -1, dy: -0.5 },
  { text: 'hooks', short: 'hooks', kind: 'dashed' as const, side: -1, dy: 0 },
  { text: 'logs', short: 'logs', kind: 'dashed' as const, side: -1, dy: 0.5 },
  { text: 'sk_live_••94a', short: 'sk_live_••94a', kind: 'warn' as const, side: 1, dy: -0.42 },
  { text: 'host files', short: 'host files', kind: 'warn' as const, side: 1, dy: 0.42 },
];

function drawToday(f: BandFrame, L: Layout) {
  const { P, pal, t } = f;
  const { g, narrow } = L;
  agents.flex.reset(t);
  // the agents press on what sits inside with them
  const att = TODAY.map((it) => ({ x: it.side * 0.45, y: narrow && it.side > 0 ? it.dy * 0.6 : it.dy, w: 0.08 }));
  agents.place(g, t, 0, NP, { att });
  dots(P, agents.x, agents.y, agents.seeds.sn, null, 0.42);
  boundary(P, g, agents.flex, 0.9, { dash: 1 });
  label(P, 'your machine · the agent has full access', g.x, g.y + g.R + 18, narrow ? 0 : 0.9, { align: 'center' });
  TODAY.forEach((it, k) => {
    const dy = narrow && it.side > 0 ? (k === 3 ? 0 : 0.45) : it.dy;
    const y = g.y + dy * g.R;
    const x = g.x + it.side * (narrow ? 6 : 14);
    const box = plate(P, narrow ? it.short : it.text, x, y, 1, it.kind, it.side < 0 ? 'right' : 'left');
    if (k === 0) {
      // guessing live: tricked now and then, a red tick at its edge
      const c = cycle(t, 2.6);
      const a = seg(c, 0.1, 0.18) * (1 - seg(c, 0.55, 0.75));
      P.stroke(pal.bad, a, 1.8);
      P.line(box.x0 - 12, y - 6, box.x0 - 6, y + 6);
      P.line(box.x0 - 18, y - 6, box.x0 - 12, y + 6);
      P.ctx.globalAlpha = 1;
    }
  });
  label(P, 'today · inside the environment', 16, 18, 1, { color: pal.ink });
}

function drawSilo(f: BandFrame, L: Layout) {
  const { P, pal, t, w, h } = f;
  const { g, narrow } = L;
  field(P, 0, 0, w, h, 1, [g]);
  agents.flex.reset(t);
  agents.place(g, t, 0, NP);
  dots(P, agents.x, agents.y, agents.seeds.sn, null, 1);
  boundary(P, g, agents.flex, 1, { dbl: 1 });
  label(P, 'full access · sudo', g.x, g.y - g.R + 20, 1, { align: 'center' });
  plate(P, 'silo_ref_9f2a', g.x + (narrow ? 6 : 14), g.y + (narrow ? 0 : 0.42) * g.R, 1, 'plain', 'left');
  label(P, 'with silo · outside the computer', w - 16, 18, 1, { align: 'right', color: pal.accentInk });

  const swap = cycle(t, 3.2);
  if (!narrow) {
    const x1 = g.x + g.R + 64;
    const xEnd = w - 40;
    const yTop = g.y - 0.78 * g.R;
    const yBot = g.y + 0.8 * g.R;
    // the vault, outside; the real key goes down to the rules on the wire
    P.stroke(pal.ink, 0.85, 1.2);
    P.ctx.strokeRect(x1 - 11, yTop - 11, 22, 22);
    P.fill(pal.accent, 1);
    P.disc(x1, yTop, 3.5);
    P.ctx.globalAlpha = 1;
    plate(P, 'vault · sk_live_••94a', x1 + 22, yTop, 1, 'accent', 'left');
    link(P, x1, yTop + 12, x1, g.y - 12, 0.9, 'report');
    const tu = eIO(seg(swap, 0.1, 0.5));
    if (swap < 0.55) {
      P.fill(pal.accent, seg(swap, 0.05, 0.12) * (1 - seg(swap, 0.48, 0.55)));
      P.disc(x1, lerp(yTop + 12, g.y - 8, tu), 3);
      P.ctx.globalAlpha = 1;
    }
    // the rules, on their rail at the boundary; the deploy lane holds for you; an opinion can only add a hold
    link(P, g.x + g.R + 6, g.y, x1 - 22, g.y, 0.8, 'fact');
    const hx = lerp(x1, xEnd, 0.5);
    link(P, x1 + 22, g.y, hx - 10, g.y, 0.9, 'fact');
    P.stroke(pal.wire, 0.7, 1.2);
    P.ctx.setLineDash([3, 4]);
    P.line(hx + 10, g.y, xEnd - 8, g.y);
    P.ctx.setLineDash([]);
    P.stroke(pal.ink, 0.85, 1.2);
    P.circle(xEnd, g.y, 7);
    P.ctx.globalAlpha = 1;
    control(P, x1, g.y, 1);
    label(P, 'rules', x1 - 20, g.y + 22, 1, { color: pal.accentInk });
    label(P, 'allow · hold · deny', x1 - 20, g.y + 38, 1);
    hold(P, hx, g.y, 1, t);
    label(P, 'hold', hx, g.y - 20, 1, { align: 'center', color: pal.warnInk });
    label(P, 'prod deploy', xEnd + 7, g.y + 22, 1, { align: 'right', color: pal.ink });
    const oy = g.y - 0.4 * g.R;
    const op = plate(P, 'opinion', xEnd + 7, oy, 1, 'opinion', 'right');
    link(P, op.x0 - 2, oy + 4, hx + 7, g.y - 7, 0.9, 'opinion');
    // the outside record: facts the agents cannot edit, in a chain
    const r0 = x1 - 30;
    const fx = g.x + Math.cos(0.55) * (g.R + 6);
    const fy = g.y + Math.sin(0.55) * (g.R + 6);
    link(P, fx, fy, r0 - 6, yBot, 0.8, 'fact');
    label(P, 'outside record', r0, yBot - 18, 1, { color: pal.ink });
    const n = Math.max(3, Math.floor((xEnd - r0) / 34));
    const pitch = (xEnd - r0) / n;
    const shift = cycle(t, 1.6) * pitch;
    for (let k = 0; k <= n; k++) {
      const x = r0 + k * pitch - shift + pitch;
      if (x < r0 || x > xEnd) continue;
      if (k > 0) {
        P.stroke(pal.ink, 0.5, 1);
        P.line(x - pitch + 6, yBot, x - 6, yBot);
      }
      factNode(P, x, yBot, seg(x, r0, r0 + pitch));
    }
    P.ctx.globalAlpha = 1;
    return;
  }
  // narrow: the outside sits under the computer, in the right half
  const y1 = g.y + g.R + 36;
  const y2 = y1 + 46;
  const y3 = y2 + 52;
  const xa = w * 0.6;
  const xb = w * 0.84;
  control(P, xa, y1, 1);
  label(P, 'rules', xa, y1 + 20, 1, { align: 'center', color: pal.accentInk });
  P.stroke(pal.ink, 0.85, 1.2);
  P.ctx.strokeRect(xb - 10, y1 - 10, 20, 20);
  P.fill(pal.accent, 1);
  P.disc(xb, y1, 3);
  P.ctx.globalAlpha = 1;
  label(P, 'vault', xb, y1 + 22, 1, { align: 'center' });
  opinion(P, xa, y2 + 6, 7, 1);
  label(P, 'opinion', xa, y2 + 24, 1, { align: 'center', color: pal.opinionInk });
  hold(P, xb, y2 + 6, 1, t);
  label(P, 'hold', xb, y2 + 26, 1, { align: 'center', color: pal.warnInk });
  label(P, 'outside record', w / 2 + 12, y3, 1, { color: pal.ink });
  for (let k = 0; k < 5; k++) factNode(P, w / 2 + 18 + k * ((w / 2 - 36) / 4), y3 + 18, 1);
}

export interface CompareBand {
  /** Moves the divider to share s of the width (0 is all Silo, 1 is all today), animated unless immediate. */
  setSplit(s: number, immediate?: boolean): void;
  split(): number;
  handle: BandHandle;
}

export function mountCompare(host: HTMLElement, onSplit: (s: number) => void): CompareBand | null {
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
      onSplit(shown);
      const L = layout(f.w, f.h);
      const xd = shown * f.w;
      const c = f.P.ctx;
      c.save();
      c.beginPath();
      c.rect(0, 0, xd, f.h);
      c.clip();
      drawToday(f, L);
      c.restore();
      c.save();
      c.beginPath();
      c.rect(xd, 0, f.w - xd, f.h);
      c.clip();
      drawSilo(f, L);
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
