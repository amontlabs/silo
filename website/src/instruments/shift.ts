// Inside vs outside. At the top of the band the hooks, logs, classifier and a real key all sit inside
// the computer, within the agents' reach. Scrolling down carries each of them across the boundary:
// hooks become Silo's rules on their rail, logs become the outside record, the classifier stays an
// opinion kept apart, and the key leaves for the vault, leaving a placeholder behind.

import { eIO, lerp, seg } from '../trilogy/sculpture/math';
import { mix } from '../trilogy/sculpture/tokens';
import { computer, label, paintBoundary, paintChain, paintControl, paintField, paintLink, paintOpinion, paintSwarm } from './draw';
import type { InstrumentFrame, InstrumentScene } from './runtime';

const A = computer(11);

export const shiftScene: InstrumentScene = {
  state: (p) => ({ state: p < 0.6 ? '0' : '1' }),
  draw(f: InstrumentFrame) {
    const { P, pal, w, h, p, t } = f;
    const compact = w < 560;
    const R = compact ? Math.min(h * 0.3, w * 0.26) : Math.min(h * 0.34, w * 0.19);
    const cx = compact ? R + 20 : Math.max(R + 56, w * 0.24);
    const cy = h * 0.5;
    const u = eIO(seg(p, 0.4, 0.82));
    const edge = cx + R;
    const room = w - edge;

    // where each item goes once outside
    const rules = compact ? { x: edge + 30, y: cy - R * 0.78 } : { x: edge + Math.min(110, room * 0.18), y: cy };
    const spineX = compact ? edge + room * 0.6 : edge + Math.min(250, room * 0.42);
    const opinX = compact ? edge + room * 0.88 : spineX + Math.min(130, room * 0.2);
    const vault = compact ? { x: edge + 30, y: cy + R * 0.78 } : { x: edge + Math.min(110, room * 0.18), y: cy + R * 0.86 };

    // where each item sits inside, and how far it has crossed
    const items = [
      { ix: cx + R * 0.38, iy: cy - R * 0.42, ox: rules.x, oy: rules.y },
      { ix: cx + R * 0.46, iy: cy + R * 0.06, ox: spineX, oy: cy },
      { ix: cx - R * 0.2, iy: cy - R * 0.52, ox: opinX, oy: cy - R * 0.2 },
      { ix: cx + R * 0.12, iy: cy + R * 0.5, ox: vault.x, oy: vault.y },
    ].map((it, k) => {
      const c = eIO(seg(u, k * 0.14, k * 0.14 + 0.46));
      return { ...it, c, x: lerp(it.ix, it.ox, c), y: lerp(it.iy, it.oy, c) };
    });

    // the boundary gives where each item pushes through it
    A.flex.reset(t);
    for (const it of items) {
      const press = Math.sin(Math.PI * seg(it.c, 0.12, 0.7));
      if (press > 0.01) A.flex.bulges.push({ a: Math.atan2(it.y - cy, it.x - cx), w: 0.22, amp: 8 * press });
    }

    // the outside field arrives with Silo
    paintField(P, edge + 8, 0, w, h, u, [{ x: cx, y: cy, r: R }]);

    // agents reach for what sits inside with them; once it has left, they just work
    const reach = 1 - u;
    const att = items.map((it) => ({ x: (it.ix - cx) / R, y: (it.iy - cy) / R, w: 0.12 * reach }));
    paintSwarm(P, A, cx, cy, R, t, { n: compact ? 200 : 280, att });
    paintBoundary(P, A, cx, cy, R, 1, seg(u, 0.7, 1));
    label(P, 'sudo', cx, cy - R + 16, 0.9, { align: 'center' });

    // 1 · hooks -> rules on their rail, outside
    const [hk, lg, cl, ky] = items;
    const sq = 5.5;
    if (hk.c < 0.98) {
      P.stroke(pal.ink, (1 - hk.c) * 0.9, P.HW);
      P.ctx.setLineDash([2, 2.5]);
      P.ctx.strokeRect(hk.x - sq, hk.y - sq, sq * 2, sq * 2);
      P.ctx.setLineDash([]);
      P.ctx.globalAlpha = 1;
    }
    paintControl(P, hk.x, hk.y, seg(hk.c, 0.55, 1), 5, compact);
    label(P, 'hooks', hk.x, hk.y + 18, 1 - seg(hk.c, 0.2, 0.5), { align: 'center' });
    label(P, 'rules', hk.x, hk.y + (compact ? -32 : 24), seg(hk.c, 0.7, 1), { align: 'center', color: pal.accentInk });

    // 2 · logs -> the outside record, a hash-chained spine; facts reach it on solid lines
    if (lg.c < 0.98) {
      for (let j = 0; j < 3; j++) paintLink(P, lg.x - 12, lg.y - 6 + j * 6, lg.x + 12, lg.y - 6 + j * 6, 1 - lg.c, 'report');
    }
    label(P, 'logs', lg.x, lg.y + 20, 1 - seg(lg.c, 0.2, 0.5), { align: 'center' });
    const rec = seg(lg.c, 0.6, 1);
    if (rec > 0) {
      const top = cy - R * 0.92;
      const bottom = cy + R * 0.92;
      paintChain(P, spineX, top, bottom, t, rec);
      for (const a of [-0.52, -0.2, 0.32]) {
        const bx = cx + Math.cos(a) * (R + 4);
        const by = cy + Math.sin(a) * (R + 4);
        paintLink(P, bx, by, spineX - 8, by, rec * 0.8, 'fact');
      }
      label(P, 'record', spineX, top - 16, rec, { align: 'center' });
    }

    // 3 · the classifier stays an opinion: outside, on its own lane, never joined to the record
    paintOpinion(P, cl.x, cl.y, 6, 1);
    label(P, 'classifier', cl.x, cl.y - 16, 1 - seg(cl.c, 0.2, 0.5), { align: 'center' });
    const op = seg(cl.c, 0.6, 1);
    if (op > 0) {
      for (const dy of [R * 0.38, R * 0.76]) paintOpinion(P, opinX, cl.y + dy, 5, op * 0.7);
      label(P, 'opinion', opinX, cl.y - 18, op, { align: 'center', color: pal.opinion });
    }

    // 4 · the real key leaves for the vault; a placeholder stays where it was
    const keyColor = mix(pal.warn, pal.accent, seg(ky.c, 0.5, 1));
    P.fill(keyColor, 1);
    P.disc(ky.x, ky.y, 4.5);
    P.ctx.globalAlpha = 1;
    label(P, 'sk_live_••94a', ky.ix, ky.iy + 18, 1 - seg(ky.c, 0.15, 0.4), { align: 'center', color: pal.warnInk });
    const vk = seg(ky.c, 0.6, 1);
    if (vk > 0) {
      P.stroke(pal.ink, vk * 0.85, P.HW);
      P.ctx.strokeRect(vault.x - 10, vault.y - 10, 20, 20);
      P.ctx.globalAlpha = 1;
      label(P, 'vault', compact ? vault.x : vault.x + 18, compact ? vault.y + 22 : vault.y, vk, { align: compact ? 'center' : 'left' });
      P.stroke(pal.ink, vk * 0.75, P.HW);
      P.circle(ky.ix, ky.iy, 4.5);
      label(P, 'silo_ref_9f2a', ky.ix, ky.iy + 18, vk, { align: 'center' });
    }
  },
};
