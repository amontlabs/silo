// The four primitives on one instrument that holds still while the list scrolls past it. The progress
// is the place of the reading line among the four items (0 to 3), so each item lights its own state
// and the picture blends between neighbours.

import { DEG, clamp, eIO, lerp, seg, smooth } from '../trilogy/sculpture/math';
import {
  computer,
  label,
  paintBoundary,
  paintChain,
  paintControl,
  paintDeny,
  paintField,
  paintHold,
  paintLink,
  paintOpinion,
  paintSwarm,
  travel,
} from './draw';
import type { InstrumentFrame, InstrumentScene } from './runtime';

const A = computer(23);
const B = computer(47);

/** Weight of state k when the progress is s: 1 near it, crossing to its neighbour around the midpoint. */
const near = (s: number, k: number) => smooth(clamp(1.6 - Math.abs(s - k) * 2.4));

export const primitivesScene: InstrumentScene = {
  progress(band, vh) {
    const items = [...band.querySelectorAll<HTMLElement>('.prim')];
    if (!items.length) return 0;
    const narrow = window.innerWidth <= 900;
    const line = narrow ? Math.min(vh, vh * 0.5 + 170) : vh * 0.5;
    const mids = items.map((el) => {
      const r = el.getBoundingClientRect();
      return r.top + r.height / 2;
    });
    if (line <= mids[0]) return 0;
    for (let k = 1; k < mids.length; k++) {
      if (line < mids[k]) return k - 1 + (line - mids[k - 1]) / Math.max(1, mids[k] - mids[k - 1]);
    }
    return mids.length - 1;
  },
  axis: (p) => p / 3,
  state: (p) => ({ step: String(Math.round(clamp(p, 0, 3))) }),
  draw(f: InstrumentFrame) {
    const { P, pal, w, h, p: s, t } = f;
    const compact = w < 560;
    const w0 = near(s, 0);
    const w1 = near(s, 1);
    const w2 = near(s, 2);
    const w3 = near(s, 3);

    // the computer: two peers side by side for "computers", then one, moved left, for the rest
    const R = compact ? Math.min(h * 0.3, w * 0.2) : Math.min(h * 0.27, w * 0.16);
    const leftX = compact ? R + 22 : Math.max(R + 48, w * 0.2);
    const ax = lerp(leftX, compact ? w * 0.27 : w * 0.26, w0);
    const ay = h * (compact ? 0.48 : 0.5);
    const edge = ax + R;
    const room = w - edge;

    A.flex.reset(t);
    B.flex.reset(t);
    // a request knocks the gate on its way out in "boundary"
    if (w2 > 0.05) {
      const k = travel(t, 3.2);
      const knock = Math.sin(Math.PI * seg(k.u, 0.18, 0.32));
      if (knock > 0) A.flex.bulges.push({ a: 0, w: 0.16, amp: 5 * knock * w2 });
    }

    paintField(P, edge + 8, 0, w, h, 0.4 + 0.6 * (1 - w0), [{ x: ax, y: ay, r: R }]);
    paintSwarm(P, A, ax, ay, R, t, { n: compact ? 170 : 240 });
    paintBoundary(P, A, ax, ay, R, 1, 1);

    // ---- 0 · computers: peers on your machines, from base images, recipes or checkpoints
    if (w0 > 0.01) {
      const bx = lerp(ax + R * 2.6, compact ? w * 0.73 : w * 0.62, w0);
      const ba = w0;
      paintSwarm(P, B, bx, ay, R, t + 7, { n: compact ? 170 : 240, alpha: ba, phase: 1.7 });
      paintBoundary(P, B, bx, ay, R, ba, 1);
      label(P, 'macOS', ax, ay + R + 22, w0, { align: 'center' });
      label(P, 'Linux', bx, ay + R + 22, w0, { align: 'center' });
      label(P, 'sudo', ax, ay - R + 16, w0, { align: 'center' });
      label(P, 'sudo', bx, ay - R + 16, w0, { align: 'center' });
      const ry = Math.min(h - 18, ay + R + 50);
      const rx = (ax + bx) / 2;
      label(P, compact ? 'recipe' : 'recipe · image · packages · hosts · secrets · holds', rx, ry, w0, { align: 'center', color: pal.ink });
    }

    // ---- 1 · outside record: facts on solid lines into the chain, reports dotted and unverified,
    // opinions on a lane of their own
    if (w1 > 0.01) {
      const spineX = edge + Math.min(compact ? 70 : 150, room * 0.36);
      const repX = spineX + Math.min(compact ? 46 : 110, room * 0.24);
      const opX = repX + Math.min(compact ? 40 : 110, room * 0.24);
      const top = ay - R * 1.05;
      const bottom = ay + R * 1.05;
      paintChain(P, spineX, top, bottom, t, w1);
      for (const a of [-0.55, -0.1, 0.4]) {
        const by = ay + Math.sin(a) * (R + 4);
        paintLink(P, ax + Math.cos(a) * (R + 4), by, spineX - 8, by, w1, 'fact');
      }
      // a probe inside tells Silo things: a report, never joined to a fact
      const px = ax + R * 0.45;
      const py = ay + R * 0.55;
      P.stroke(pal.ink, w1 * 0.8, P.HW);
      P.circle(px, py, 4);
      paintLink(P, px + 5, py, repX - 6, py, w1, 'report');
      for (const dy of [-R * 0.55, 0, R * 0.55]) {
        P.stroke(pal.ink, w1 * 0.55, P.HW);
        P.ctx.setLineDash([1.5, 2.5]);
        P.circle(repX, py + dy - R * 0.3, 3.6);
        P.ctx.setLineDash([]);
      }
      for (const dy of [-R * 0.5, 0, R * 0.5]) paintOpinion(P, opX, ay + dy, 5.5, w1 * 0.85);
      P.ctx.globalAlpha = 1;
      label(P, 'fact', spineX, top - 16, w1, { align: 'center', color: pal.ink });
      label(P, compact ? 'report' : 'report · unverified', repX, top - 16, w1, { align: 'center' });
      label(P, 'opinion', opX, top - 16, w1, { align: 'center', color: pal.opinion });
    }

    // ---- 2 · boundary: rules on facts at the gate; the key swaps outside for an allowed host, a
    // deploy holds for you, a call to the cloud metadata address is denied
    if (w2 > 0.01) {
      const gx = edge;
      const ctrlX = gx + 26;
      paintControl(P, ctrlX, ay - 30, w2, 5);
      label(P, 'rules', ctrlX, ay - 54, w2, { align: 'center', color: pal.accentInk });
      const far = Math.min(w - (compact ? 16 : 150), gx + room * 0.62);
      const lanes = [
        { dy: -R * 0.85, name: 'api.github.com' },
        { dy: 0, name: 'prod deploy' },
        { dy: R * 0.85, name: '169.254.169.254' },
      ];
      lanes.forEach((ln, k) => {
        const ty = ay + ln.dy;
        P.stroke(pal.wire, 0.55 * w2, P.HW);
        P.line(gx + 6, ay, far - 9, ty);
        P.stroke(pal.ink, 0.8 * w2, P.HW);
        P.circle(far, ty, 7);
        if (!compact) label(P, ln.name, far + 16, ty, w2);
        const tr = travel(t, 3.2, k * 1.05);
        if (k === 0) {
          // the placeholder leaves the computer and is swapped for the real key at the boundary
          const x = lerp(ax + R * 0.4, far - 10, tr.u);
          const y = x < gx ? ay : lerp(ay, ty, (x - gx) / (far - 10 - gx));
          const out = x >= gx;
          if (out) {
            P.fill(pal.accent, tr.a * w2);
            P.disc(x, y, 4);
          } else {
            P.stroke(pal.ink, tr.a * w2, P.HW);
            P.circle(x, y, 4);
          }
          P.ctx.globalAlpha = 1;
          if (!compact) {
            label(P, 'silo_ref_9f2a', ax + R * 0.1, ay - R * 0.22, w2, { align: 'center' });
            label(P, 'sk_live_••94a', lerp(gx, far, 0.55), lerp(ay, ty, 0.55) - 16, w2, { align: 'center', color: pal.accentInk });
          }
        } else if (k === 1) {
          const hx = lerp(gx, far, 0.48);
          const hy = lerp(ay, ty, 0.48);
          const u = seg(tr.u, 0, 0.35);
          const x = lerp(gx, hx, eIO(u));
          if (tr.u < 0.36) {
            P.fill(pal.ink, tr.a * w2);
            P.disc(x, lerp(ay, hy, eIO(u)), 3);
            P.ctx.globalAlpha = 1;
          }
          paintHold(P, hx, hy, w2, t);
          label(P, 'hold', hx, hy + (compact ? 22 : -20), w2, { align: 'center', color: pal.warnInk });
        } else {
          const u = seg(tr.u, 0, 0.3);
          const back = seg(tr.u, 0.3, 0.55);
          const x = lerp(ax + R * 0.3, gx - 2, eIO(u)) - (gx - 2 - (ax + R * 0.3)) * eIO(back) * 0.5;
          if (tr.u < 0.55) {
            P.fill(pal.ink, tr.a * w2);
            P.disc(x, ay + R * 0.3 * (1 - eIO(u)) + R * 0.3 * eIO(back), 3);
            P.ctx.globalAlpha = 1;
          }
          const dx = gx + 16;
          const dy = lerp(ay, ty, 0.22);
          paintDeny(P, dx, dy, w2 * (0.6 + 0.4 * seg(tr.u, 0.25, 0.32) * (1 - seg(tr.u, 0.6, 0.9))));
          label(P, 'deny', dx + 14, dy + 14, w2, { color: pal.bad });
        }
      });
    }

    // ---- 3 · rewind and forks: checkpoints outside, a rewind back to one, a fork from another
    if (w3 > 0.01) {
      const ckR = R + 18;
      const angs = [-150, -118, -86, -54].map((d) => d * DEG);
      const sel = 1;
      angs.forEach((a, k) => {
        const x0 = ax + Math.cos(a) * (R + 10);
        const y0 = ay + Math.sin(a) * (R + 10);
        const x1 = ax + Math.cos(a) * (ckR + 6);
        const y1 = ay + Math.sin(a) * (ckR + 6);
        P.stroke(k === sel ? pal.accent : pal.ink, w3, P.BW);
        P.line(x0, y0, x1, y1);
        if (!compact || k === sel) {
          label(P, `ck-0${k + 1}`, ax + Math.cos(a) * (ckR + 24), ay + Math.sin(a) * (ckR + 24), w3, {
            align: 'center',
            color: k === sel ? pal.accentInk : pal.muted,
          });
        }
      });
      // the rewind sweeps back along the outside, in petrol, from now to the chosen checkpoint
      const now = -26 * DEG;
      const cyc = travel(t, 4.4);
      const sweep = eIO(seg(cyc.u, 0.1, 0.5));
      const back = lerp(now, angs[sel], sweep);
      P.stroke(pal.accent, w3 * (1 - seg(cyc.u, 0.75, 0.95)), P.BW * 1.3);
      P.ctx.lineCap = 'round';
      P.ctx.beginPath();
      P.ctx.arc(ax, ay, ckR, back, now);
      P.ctx.stroke();
      P.ctx.lineCap = 'butt';
      P.ctx.globalAlpha = 1;
      P.fill(pal.ink, w3);
      P.disc(ax + Math.cos(now) * ckR, ay + Math.sin(now) * ckR, 3.2);
      P.ctx.globalAlpha = 1;

      // a fork from a checkpoint: its own computer, with no secrets copied
      const fR = R * 0.62;
      const fx = Math.min(w - fR - (compact ? 14 : 40), edge + room * 0.48);
      const fy = ay + R * 0.42;
      const from = angs[2];
      const sx = ax + Math.cos(from) * (ckR + 6);
      const sy = ay + Math.sin(from) * (ckR + 6);
      P.stroke(pal.ink, 0.6 * w3, P.HW);
      P.ctx.beginPath();
      P.ctx.moveTo(sx, sy);
      P.ctx.quadraticCurveTo(fx, sy - 10, fx, fy - fR - 6);
      P.ctx.stroke();
      P.ctx.globalAlpha = 1;
      paintSwarm(P, B, fx, fy, fR, t + 3, { n: compact ? 90 : 140, alpha: w3, phase: 2.4 });
      paintBoundary(P, B, fx, fy, fR, w3, 1);
      label(P, compact ? 'fork' : 'fork · 0 copied secrets', fx, fy + fR + 20, w3, { align: 'center', color: pal.ink });
      if (!compact) {
        const bx = Math.min(w - 40, fx + fR + 90);
        const by = fy + fR * 0.4;
        P.stroke(pal.wire, 0.7 * w3, P.HW);
        P.ctx.setLineDash([3, 3]);
        P.circle(bx, by, 14);
        P.ctx.setLineDash([]);
        P.ctx.globalAlpha = 1;
        label(P, 'bin', bx, by + 28, w3, { align: 'center' });
      }
      label(P, 'rewind', ax + Math.cos(now) * (ckR + 14) + 8, ay + Math.sin(now) * (ckR + 14) - 10, w3 * (1 - seg(cyc.u, 0.75, 0.95)), {
        color: pal.accentInk,
      });
    }
  },
};
