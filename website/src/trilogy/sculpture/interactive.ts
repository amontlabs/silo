import type { StagePointer } from '../types';
import type { Flex } from './membrane';
import { clamp, seg, TAU, type Pt } from './math';
import { Painter, STAGE_H, STAGE_W } from './paint';
import { NP, type SwarmSeeds } from './swarm';
import { css, mix } from './tokens';

export interface MembraneZone {
  x: number;
  y: number;
  R: number;
  flex?: Flex | null;
}

export interface PointerReaction {
  /** 0..1 proximity lock when hovering near the outside amber control point. */
  controlFocus: number;
  /** 0..1 pressure of the swarm leaning toward an outside cursor. */
  outsidePull: number;
  /** Contact angle on the membrane facing the cursor (radians). */
  contactAngle: number;
}

/**
 * Reacts a living idle swarm and its flexing membrane to the user's cursor before playback launches:
 * - Cursor INSIDE the membrane: particles organically part and swirl around the cursor with a subtle
 *   velocity wake, like living micro-agents in fluid — staying strictly inside the wall.
 * - Cursor OUTSIDE the membrane: nearby agents sense the cursor and press curiously against the
 *   nearest point of the membrane wall, bulging the boundary gently while never crossing it.
 * - Cursor near the outside control bead (`rules`): tautens the membrane and locks a quiet ring.
 */
export function reactSwarmToPointer(
  cx: number,
  cy: number,
  R: number,
  xs: Float32Array,
  ys: Float32Array,
  seeds: SwarmSeeds,
  flex: Flex,
  ptr: StagePointer | null | undefined,
  controlPt?: Pt | null,
  n = NP,
): PointerReaction {
  const res: PointerReaction = { controlFocus: 0, outsidePull: 0, contactAngle: 0 };
  if (!ptr || ptr.presence <= 0.002) return res;

  const p = ptr.presence;
  const dxC = ptr.x - cx;
  const dyC = ptr.y - cy;
  const distC = Math.hypot(dxC, dyC);
  const angle = Math.atan2(dyC, dxC);
  res.contactAngle = angle;

  // Hovering near the outside amber control core steadies and tautens the boundary.
  let controlFocus = 0;
  if (controlPt) {
    const dc = Math.hypot(ptr.x - controlPt.x, ptr.y - controlPt.y);
    controlFocus = (1 - seg(dc, 28, 135)) * p;
  }
  res.controlFocus = controlFocus;

  const insideMargin = R * 0.98;
  const speed = Math.min(1800, Math.hypot(ptr.vx, ptr.vy));
  const speedNorm = clamp(speed / 900);

  if (distC < insideMargin) {
    // Cursor is INSIDE the computer: gentle biological parting + swirling vortex + motion wake.
    const inflR = Math.max(155, R * 0.58);
    const vNorm = speed > 1 ? 1 / speed : 0;
    const wakeX = ptr.vx * vNorm * speedNorm;
    const wakeY = ptr.vy * vNorm * speedNorm;

    // Subtle outward breath on the closest wall segment if cursor sweeps near the inner rim.
    const rimProx = seg(distC, R * 0.52, insideMargin);
    if (rimProx > 0.01) {
      flex.bulges.push({ a: angle, w: 0.28, amp: (4.5 + 3.5 * speedNorm) * rimProx * p * (1 - controlFocus * 0.7) });
    }

    for (let i = 0; i < n; i++) {
      const px = xs[i];
      const py = ys[i];
      const ddx = px - ptr.x;
      const ddy = py - ptr.y;
      const d = Math.hypot(ddx, ddy);
      if (d < inflR && d > 0.001) {
        const u = 1 - d / inflR;
        const u2 = u * u;
        const keen = 0.65 + 0.55 * seeds.sus[i];
        const nx = ddx / d;
        const ny = ddy / d;
        // Soft parting core + tangential eddy swirl + gentle drag in cursor movement direction.
        const push = (38 + 26 * speedNorm) * u2 * u * p * keen;
        const spinDir = seeds.rank[i] > 0.5 ? 1 : -1;
        const swirl = (24 + 28 * speedNorm) * u2 * (1 - u * 0.35) * p * keen * spinDir;
        const wake = 28 * u2 * p * keen;
        let tx = px + nx * push - ny * swirl + wakeX * wake;
        let ty = py + ny * push + nx * swirl + wakeY * wake;

        // Hard containment inside the flexing boundary wall — zero particles ever cross outside.
        const rx = tx - cx;
        const ry = ty - cy;
        const rr = Math.hypot(rx, ry);
        const maxR = R * 0.968 + flex.at(Math.atan2(ry, rx));
        const soft0 = maxR - R * 0.075;
        if (rr > soft0 && rr > 1e-4) {
          const clamped = soft0 + (maxR - soft0) * Math.tanh((rr - soft0) / Math.max(4, maxR - soft0));
          tx = cx + (rx / rr) * clamped;
          ty = cy + (ry / rr) * clamped;
        }
        xs[i] = tx;
        ys[i] = ty;
      }
    }
  } else {
    // Cursor is OUTSIDE the computer: swarm senses it across the wall and leans curiously against
    // the membrane, flexing the boundary slightly — while never crossing outside.
    const gap = Math.max(0, distC - R);
    const pull = Math.exp(-gap / 360) * p * (1 - controlFocus * 0.65);
    res.outsidePull = pull;

    if (pull > 0.01) {
      const bulgeAmp = (8.5 + 4.0 * speedNorm) * pull;
      flex.bulges.push({ a: angle, w: 0.24, amp: bulgeAmp });

      const contactX = cx + Math.cos(angle) * R;
      const contactY = cy + Math.sin(angle) * R;
      const reachR = R * 1.45;

      for (let i = 0; i < n; i++) {
        const px = xs[i];
        const py = ys[i];
        const ddx = contactX - px;
        const ddy = contactY - py;
        const d = Math.hypot(ddx, ddy);
        if (d < reachR && d > 1) {
          const u = 1 - d / reachR;
          const keen = seeds.sus[i] * seeds.sus[i];
          const w = clamp(pull * (0.14 + 0.42 * keen) * u * u);
          let tx = px + ddx * w;
          let ty = py + ddy * w;

          // Keep every particle strictly inside the flexing boundary.
          const rx = tx - cx;
          const ry = ty - cy;
          const rr = Math.hypot(rx, ry);
          const maxR = R * 0.968 + flex.at(Math.atan2(ry, rx));
          const soft0 = maxR - R * 0.07;
          if (rr > soft0 && rr > 1e-4) {
            const clamped = soft0 + (maxR - soft0) * Math.tanh((rr - soft0) / Math.max(4, maxR - soft0));
            tx = cx + (rx / rr) * clamped;
            ty = cy + (ry / rr) * clamped;
          }
          xs[i] = tx;
          ys[i] = ty;
        }
      }
    }
  }

  return res;
}

/**
 * Quiet optical response on the fixed 30px outside dot-field directly under the user's cursor.
 * Drawn strictly outside the membrane moats so the outside space feels calm, tactile, and yours.
 */
export function paintPointerField(
  P: Painter,
  ptr: StagePointer | null | undefined,
  zones: readonly MembraneZone[],
  controlFocus = 0,
) {
  if (!ptr || ptr.presence <= 0.005) return;
  const pitch = 30;
  const cx = STAGE_W / 2;
  const cy = 470;
  const radius = 195;
  const minX = Math.max(0, ptr.x - radius);
  const maxX = Math.min(STAGE_W, ptr.x + radius);
  const minY = Math.max(0, ptr.y - radius);
  const maxY = Math.min(STAGE_H, ptr.y + radius);

  const x0 = cx + Math.floor((minX - cx) / pitch) * pitch;
  const y0 = cy + Math.floor((minY - cy) / pitch) * pitch;
  const c = P.ctx;
  const tint = mix(P.pal.ink, P.pal.accentInk, clamp(controlFocus * 0.85));
  c.fillStyle = css(tint);

  for (let y = y0; y <= maxY; y += pitch) {
    for (let x = x0; x <= maxX; x += pitch) {
      const dp = Math.hypot(x - ptr.x, y - ptr.y);
      if (dp >= radius) continue;

      // Skip points inside any computer membrane + its quiet moat.
      let inside = false;
      for (let z = 0; z < zones.length; z++) {
        const m = zones[z];
        const md = Math.hypot(x - m.x, y - m.y);
        if (md < m.R + 28) {
          inside = true;
          break;
        }
      }
      if (inside) continue;

      // Match the outer edge vignette of buildField so dots never pop out near frame margins.
      const ex = (x - cx) / (STAGE_W * 0.5);
      const ey = (y - cy) / (STAGE_H * 0.54);
      const edge = 1 - seg(Math.hypot(ex, ey), 0.36, 0.98);
      if (edge <= 0.02) continue;

      const u = 1 - dp / radius;
      const glow = u * u * ptr.presence * edge;
      const r = 1.05 + 1.35 * glow;
      c.globalAlpha = clamp(glow * (P.pal.mode === 'dark' ? 0.55 : 0.48));
      c.beginPath();
      c.arc(x, y, r, 0, TAU);
      c.fill();
    }
  }
  c.globalAlpha = 1;
}
