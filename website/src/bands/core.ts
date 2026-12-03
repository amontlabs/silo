// Band 4: the four primitives feed one small core; extensions run in isolated computers of their own,
// read the record through the core's tools, and send only protective signals back to your computers.
// A path that would grant access or destroy state stops at a crimson bar.

import { lerp, seg } from '../trilogy/sculpture/math';
import { Agents, boundary, cycle, dots, field, label, link, opinion, plate, stopBar, type Geo } from './marks';
import { mountBand, type BandFrame, type BandHandle } from './runtime';

const exts = new Agents(61);

function draw(f: BandFrame) {
  const { P, pal, w, h, t, narrow } = f;
  const inputs = ['computers', 'outside record', 'boundary', 'rewind & forks'];
  const core: Geo = narrow ? { x: w / 2, y: 132, R: 26 } : { x: w * 0.36, y: h * 0.48, R: 34 };
  const extGeo: Geo[] = narrow
    ? [0, 1, 2].map((j) => ({ x: lerp(w * 0.2, w * 0.8, j / 2), y: 232, R: 24 }))
    : [0, 1, 2].map((j) => ({ x: w * 0.56, y: lerp(h * 0.16, h * 0.76, j / 2), R: 30 }));
  // your computers: a rail at the right on wide windows, at the foot on narrow ones
  const railX = w - 34;
  const barY = h - 34;

  field(P, 0, 0, w, h, 1, [core, ...extGeo]);

  // the four primitives, converging on the core
  const inPts = narrow
    ? inputs.map((_, j) => ({ x: j % 2 === 0 ? 20 : w / 2 + 8, y: 22 + Math.floor(j / 2) * 34 }))
    : inputs.map((_, j) => ({ x: 16, y: lerp(h * 0.18, h * 0.78, j / 3) }));
  inPts.forEach((p, j) => {
    const box = plate(P, inputs[j], p.x, p.y, 1, j === 2 ? 'accent' : 'plain', 'left');
    const sx = narrow ? (box.x0 + box.x1) / 2 : box.x1 + 4;
    const sy = narrow ? p.y + 12 : p.y;
    const ang = Math.atan2(sy - core.y, sx - core.x);
    const ex = core.x + Math.cos(ang) * (core.R + 10);
    const ey = core.y + Math.sin(ang) * (core.R + 10);
    P.stroke(pal.ink, 0.55, 1.1);
    P.ctx.beginPath();
    P.ctx.moveTo(sx, sy);
    if (narrow) P.ctx.quadraticCurveTo(sx, ey, ex, ey);
    else P.ctx.bezierCurveTo(lerp(sx, ex, 0.5), sy, lerp(sx, ex, 0.5), ey, ex, ey);
    P.ctx.stroke();
    P.ctx.globalAlpha = 1;
    const c = f.reduced ? 0.5 : cycle(t, 2.4, j * 0.6);
    const u = seg(c, 0.1, 0.9);
    if (u > 0 && u < 1) {
      P.fill(pal.ink, Math.sin(Math.PI * u));
      P.disc(lerp(sx, ex, u), lerp(sy, ey, u * u * (3 - 2 * u)), 2.2);
      P.ctx.globalAlpha = 1;
    }
  });

  // the core: mechanisms only, no policy
  boundary(P, core, null, 1, { dbl: 1 });
  P.fill(pal.accent, 1);
  P.disc(core.x, core.y, 7);
  P.ctx.globalAlpha = 1;
  label(P, 'core', core.x, core.y + core.R + 18, 1, { align: 'center', color: pal.ink });
  if (!narrow) label(P, 'mechanisms, no policy', core.x, core.y + core.R + 34, 1, { align: 'center' });

  // the core's tools, out to each extension
  extGeo.forEach((e) => {
    const ang = Math.atan2(e.y - core.y, e.x - core.x);
    link(P, core.x + Math.cos(ang) * (core.R + 10), core.y + Math.sin(ang) * (core.R + 10), e.x - Math.cos(ang) * (e.R + 10), e.y - Math.sin(ang) * (e.R + 10), 0.9, 'fact');
  });
  if (!narrow) {
    const m = { x: lerp(core.x, extGeo[0].x, 0.5), y: lerp(core.y, extGeo[0].y, 0.5) };
    label(P, 'tools · read record', m.x - 12, m.y - 12, 1, { align: 'right' });
  }

  // the extensions, each an isolated computer of its own
  exts.flex.reset(t);
  extGeo.forEach((e, j) => exts.place(e, t, j * 20, j * 20 + 20, { flexed: false, phase: j }));
  dots(P, exts.x, exts.y, exts.seeds.sn, null, 0.9, pal.ink, 60);
  const names = ['spend budget', 'claim check', 'deploy guard'];
  extGeo.forEach((e, j) => {
    boundary(P, e, null, 1, { dbl: 1, color: pal.opinion });
    opinion(P, e.x + e.R * 0.72, e.y - e.R * 0.72, 5, 1);
    if (!narrow) label(P, names[j], e.x, e.y + e.R + 17, 1, { align: 'center', color: pal.ink });
  });

  // your computers: protective signals reach them; a grant or a delete stops at the crimson bar
  P.stroke(pal.ink, 0.9, 1.6);
  if (narrow) P.line(24, barY, w - 24, barY);
  else P.line(railX, 22, railX, h - 22);
  P.stroke(pal.ink, 0.35, 1);
  if (narrow) P.line(24, barY + 5, w - 24, barY + 5);
  else P.line(railX + 5, 22, railX + 5, h - 22);
  P.ctx.globalAlpha = 1;
  if (narrow) label(P, 'your computers', 24, barY + 20, 1, { color: pal.ink });
  else label(P, 'your computers', railX + 7, 10, 1, { align: 'right', color: pal.ink });
  extGeo.forEach((e, j) => {
    const blocked = j === 1;
    const sx = narrow ? e.x : e.x + e.R + 8;
    const sy = narrow ? e.y + e.R + 8 : e.y;
    const tx = narrow ? e.x : railX - 8;
    const ty = narrow ? barY - 8 : e.y;
    const endX = blocked ? lerp(sx, tx, 0.55) : tx;
    const endY = blocked ? lerp(sy, ty, 0.55) : ty;
    link(P, sx, sy, endX, endY, 0.9, blocked ? 'fact' : 'opinion');
    const c = f.reduced ? 0.5 : cycle(t, 2.8, j * 0.9);
    const u = seg(c, 0.05, 0.85);
    if (u > 0 && u < 1) {
      P.fill(blocked ? pal.ink : pal.opinion, Math.sin(Math.PI * u));
      P.disc(lerp(sx, endX, u), lerp(sy, endY, u), 2.4);
      P.ctx.globalAlpha = 1;
    }
    if (blocked) {
      stopBar(P, endX + (narrow ? 0 : 4), endY + (narrow ? 4 : 0), Math.atan2(endY - sy, endX - sx), 1);
      label(P, 'grant · delete', narrow ? endX + 12 : sx + 4, narrow ? endY + 4 : endY + 15, 1, { color: pal.bad });
    }
  });
  if (!narrow) label(P, 'alert · hold · pause · deny', extGeo[0].x + extGeo[0].R + 12, extGeo[0].y - 14, 1, { color: pal.opinionInk });
}

export function mountCore(host: HTMLElement): BandHandle | null {
  return mountBand(host, { draw });
}
