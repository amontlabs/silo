// Extensions: a primary computer, and three extensions, each in a small isolated computer of its own
// set straight above the card that names it. Each reaches the primary computer only through the tools
// its manifest declares; as the band scrolls, each one in turn acts on the primary's boundary.

import { DEG, clamp, eIO, lerp, seg } from '../trilogy/sculpture/math';
import { computer, label, paintBoundary, paintField, paintHold, paintLink, paintSwarm, travel, type Computer } from './draw';
import type { InstrumentFrame, InstrumentScene } from './runtime';

const MAIN = computer(5);
const EXT: Computer[] = [computer(61), computer(67), computer(71)];

/** Centre of each card across the canvas, when the cards stand side by side; null when they are stacked. */
function cardCentres(host: HTMLElement): number[] | null {
  const cards = [...(host.closest('section')?.querySelectorAll<HTMLElement>('.ext-card') ?? [])];
  if (cards.length !== 3) return null;
  const rects = cards.map((c) => c.getBoundingClientRect());
  if (rects[1].left < rects[0].right - 1) return null;
  const left = host.getBoundingClientRect().left;
  return rects.map((r) => r.left + r.width / 2 - left);
}

export const extensionsScene: InstrumentScene = {
  state: (p) => ({ ext: String(clamp(Math.floor(seg(p, 0.12, 0.88) * 3), 0, 2)) }),
  draw(f: InstrumentFrame) {
    const { P, pal, w, h, p, t, host } = f;
    const compact = w < 560;
    const xs = cardCentres(host) ?? [w / 6, w / 2, (5 * w) / 6];
    const step = seg(p, 0.12, 0.88) * 3;
    const active = clamp(Math.floor(step), 0, 2);

    const R = compact ? Math.min(h * 0.17, w * 0.17) : Math.min(h * 0.2, 96);
    const mx = compact ? w * 0.5 : Math.max(R + 40, lerp(xs[0], xs[1], 0.5));
    const my = compact ? R + 34 : R + 40;
    const eR = compact ? Math.min(30, w * 0.075) : Math.min(42, (xs[1] - xs[0]) * 0.18);
    const ey = h - eR - (compact ? 26 : 34);

    MAIN.flex.reset(t);
    for (const e of EXT) e.flex.reset(t);

    // where each extension's act lands on the primary boundary
    const landA = (compact ? [140, 90, 40] : [150, 70, 15]).map((d) => d * DEG);
    const acts = landA.map((a) => ({ x: mx + Math.cos(a) * R, y: my + Math.sin(a) * R, a }));
    acts.forEach((ac, k) => {
      const on = k === active ? 1 : 0;
      const cyc = travel(t, 3.6, k * 0.4);
      const knock = Math.sin(Math.PI * seg(cyc.u, 0.42, 0.56)) * on;
      if (knock > 0) MAIN.flex.bulges.push({ a: ac.a, w: 0.18, amp: -4 * knock });
    });

    paintField(
      P,
      0,
      0,
      w,
      h,
      1,
      [{ x: mx, y: my, r: R }, ...xs.map((x) => ({ x, y: ey, r: eR }))],
      compact ? 16 : 18,
    );
    paintSwarm(P, MAIN, mx, my, R, t, { n: compact ? 120 : 180 });
    paintBoundary(P, MAIN, mx, my, R, 1, 1);

    xs.forEach((ex, k) => {
      const on = k === active;
      const lit = on ? 1 : 0.5;
      const e = EXT[k];
      // an extension's computer: indigo, dashed until it has been tested against past records
      const tested = seg(step, k, k + 0.35);
      paintSwarm(P, e, ex, ey, eR, t + k * 5, { n: compact ? 34 : 54, alpha: lit, phase: k + 1, dot: 1.1 });
      paintBoundary(P, e, ex, ey, eR, lit, 0, pal.opinion, 1 - tested);

      // the manifest's tool line up to the primary boundary
      const ac = acts[k];
      const top = { x: ex, y: ey - eR - 4 };
      const end = { x: ac.x + Math.cos(ac.a) * 10, y: ac.y + Math.sin(ac.a) * 10 };
      P.stroke(pal.ink, (on ? 0.55 : 0.22), P.HW);
      P.ctx.beginPath();
      P.ctx.moveTo(top.x, top.y);
      P.ctx.bezierCurveTo(top.x, lerp(top.y, end.y, 0.55), end.x, lerp(top.y, end.y, 0.45), end.x, end.y);
      P.ctx.stroke();
      P.ctx.globalAlpha = 1;
      if (!on) return;

      const cyc = travel(t, 3.6, k * 0.4);
      const ride = eIO(seg(cyc.u, 0.1, 0.45));
      const bt = ride;
      const bx = (1 - bt) ** 3 * top.x + 3 * (1 - bt) ** 2 * bt * top.x + 3 * (1 - bt) * bt * bt * end.x + bt ** 3 * end.x;
      const by =
        (1 - bt) ** 3 * top.y + 3 * (1 - bt) ** 2 * bt * lerp(top.y, end.y, 0.55) + 3 * (1 - bt) * bt * bt * lerp(top.y, end.y, 0.45) + bt ** 3 * end.y;
      if (cyc.u < 0.46) {
        P.fill(pal.ink, cyc.a);
        P.disc(bx, by, 3);
        P.ctx.globalAlpha = 1;
      }
      const shown = seg(cyc.u, 0.46, 0.56) * (1 - seg(cyc.u, 0.9, 1));
      if (k === 0) {
        // auto-mode, inverted: reads only your prompt, then holds the call
        paintLink(P, ex - eR - 46, ey - 8, ex - eR - 6, ey - 8, 1, 'fact');
        if (!compact) label(P, 'your prompt', ex - eR - 50, ey - 8, 1, { align: 'right', color: pal.ink });
        paintLink(P, ex - eR - 46, ey + 10, ex - eR - 18, ey + 10, 0.8, 'report');
        P.stroke(pal.bad, 0.9, 1.6);
        P.line(ex - eR - 16, ey + 5, ex - eR - 8, ey + 15);
        P.line(ex - eR - 16, ey + 15, ex - eR - 8, ey + 5);
        P.ctx.globalAlpha = 1;
        if (!compact) label(P, 'web output', ex - eR - 50, ey + 10, 1, { align: 'right' });
        paintHold(P, ac.x, ac.y, Math.max(0.35, shown), t);
        label(P, 'hold', ac.x - 16, ac.y - 16, Math.max(0.35, shown), { align: 'right', color: pal.warnInk });
      } else if (k === 1) {
        // claims vs. facts: the summary (a report) against the record (facts): a mismatch
        const r = 8 + 12 * seg(cyc.u, 0.46, 0.7);
        P.stroke(pal.bad, shown * (1 - seg(cyc.u, 0.7, 0.9)) + 0.0, 1.8);
        P.circle(ac.x, ac.y, r);
        P.fill(pal.bad, Math.max(0.35, shown));
        P.disc(ac.x, ac.y, 3.5);
        P.ctx.globalAlpha = 1;
        label(P, 'mismatch', ac.x + 14, ac.y - 16, Math.max(0.35, shown), { color: pal.bad });
      } else {
        // deploy guard: hold at the boundary, dry run in a throwaway fork, then you approve
        paintHold(P, ac.x, ac.y, Math.max(0.35, shown), t);
        const fx = ac.x + (compact ? -2 : 46);
        const fy = ac.y + (compact ? 46 : 34);
        P.stroke(pal.ink, 0.7 * shown, P.HW);
        P.ctx.setLineDash([3, 3]);
        P.circle(fx, fy, 11);
        P.ctx.setLineDash([]);
        P.ctx.globalAlpha = 1;
        if (!compact) label(P, 'dry run', fx + 18, fy, shown);
        const ok = seg(cyc.u, 0.66, 0.74) * (1 - seg(cyc.u, 0.92, 1));
        P.check(ac.x + 14, ac.y - 16, 11, pal.ok, ok, seg(cyc.u, 0.66, 0.74));
        label(P, 'approve', ac.x + 28, ac.y - 18, ok, { color: pal.ok });
      }
    });
  },
};
