import type { StagePointer } from '../types';
import type { Flex } from './membrane';
import { angDiff, clamp, lerp, seg, smooth, TAU, type Pt } from './math';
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
 * Stateful, critically-damped displacement field for an idle swarm's pointer interaction.
 * Every particle keeps a smooth offset `(ox, oy)` and velocity `(ovx, ovy)` around its base
 * trajectory, eliminating single-frame teleports across the cursor core or membrane rim.
 */
export class SwarmPointerState {
  readonly ox = new Float32Array(NP);
  readonly oy = new Float32Array(NP);
  readonly ovx = new Float32Array(NP);
  readonly ovy = new Float32Array(NP);
  bulgeAmp = 0;
  bulgeAngle = 0;
  bulgeWidth = 0.26;
  outsidePull = 0;
  controlFocus = 0;
  hasBulgeAngle = false;
  lastT: number | null = null;
  active = false;

  reset() {
    this.ox.fill(0);
    this.oy.fill(0);
    this.ovx.fill(0);
    this.ovy.fill(0);
    this.bulgeAmp = 0;
    this.bulgeAngle = 0;
    this.bulgeWidth = 0.26;
    this.outsidePull = 0;
    this.controlFocus = 0;
    this.hasBulgeAngle = false;
    this.lastT = null;
    this.active = false;
  }

  /** Clears per-particle offsets when a transition snapshot already carries their visual positions. */
  clearOffsets() {
    this.ox.fill(0);
    this.oy.fill(0);
    this.ovx.fill(0);
    this.ovy.fill(0);
  }
}

const defaultStates = new WeakMap<SwarmSeeds, SwarmPointerState>();

function stateFor(seeds: SwarmSeeds, provided?: SwarmPointerState | null): SwarmPointerState {
  if (provided) return provided;
  let st = defaultStates.get(seeds);
  if (!st) {
    st = new SwarmPointerState();
    defaultStates.set(seeds, st);
  }
  return st;
}

/**
 * Reacts a living idle swarm and its flexing membrane to the user's cursor before playback launches:
 * - Cursor INSIDE the membrane: particles organically part and swirl around the cursor with a
 *   Plummer-softened fluid kernel and subtle wake — zero singularity at d = 0.
 * - Cursor crossing the boundary: inside repulsion and outside curiosity blend smoothly across
 *   the wall zone instead of switching discontinuously at a hard radius.
 * - Cursor OUTSIDE the membrane: nearby agents sense the cursor and lean curiously against the
 *   nearest wall point, flexing the boundary gently while never crossing it.
 * - Cursor near the outside control bead (`rules` / `Zig core`): steadies and tautens the boundary.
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
  providedState?: SwarmPointerState | null,
): PointerReaction {
  const st = stateFor(seeds, providedState);
  const hasPtr = Boolean(ptr && ptr.presence > 0.001);

  if (!hasPtr && !st.active) {
    st.lastT = flex.t;
    return { controlFocus: 0, outsidePull: 0, contactAngle: st.bulgeAngle };
  }

  const rawDt = st.lastT === null ? 1 / 60 : flex.t - st.lastT;
  const dt = rawDt <= 0 ? 0 : Math.min(0.05, rawDt);
  st.lastT = flex.t;

  let insideW = 0;
  let targetOutsidePull = 0;
  let targetControlFocus = 0;
  let targetBulgeAmp = 0;
  let targetBulgeWidth = 0.26;
  let angle = st.bulgeAngle;
  let speedNorm = 0;
  let wakeX = 0;
  let wakeY = 0;

  if (hasPtr && ptr) {
    const p = ptr.presence;
    const dxC = ptr.x - cx;
    const dyC = ptr.y - cy;
    const distC = Math.hypot(dxC, dyC);
    angle = Math.atan2(dyC, dxC);

    if (controlPt) {
      const dc = Math.hypot(ptr.x - controlPt.x, ptr.y - controlPt.y);
      targetControlFocus = (1 - smooth(seg(dc, 28, 145))) * p;
    }

    const speed = Math.min(1300, Math.hypot(ptr.vx, ptr.vy));
    speedNorm = clamp(speed / 900);
    if (speed > 1) {
      wakeX = (ptr.vx / speed) * speedNorm;
      wakeY = (ptr.vy / speed) * speedNorm;
    }

    // Continuous overlap zone across the boundary so crossing the rim never snaps forces.
    const outBlend = smooth(seg(distC, R * 0.78, R * 1.12));
    insideW = (1 - outBlend) * p;

    const outsideBand = smooth(seg(distC, R * 0.88, R * 1.18));
    const gap = Math.max(0, distC - R);
    targetOutsidePull = outsideBand * Math.exp(-gap / 360) * p * (1 - targetControlFocus * 0.65);

    const rimProx = smooth(seg(distC, R * 0.56, R * 0.94)) * insideW * (1 - targetControlFocus * 0.7);
    targetBulgeAmp = (3.8 + 2.4 * speedNorm) * rimProx + (7.5 + 3.2 * speedNorm) * targetOutsidePull;
    targetBulgeWidth = lerp(0.28, 0.24, outsideBand);
  }

  if (dt > 0) {
    const kScalar = 1 - Math.exp(-dt * 9.5);
    const kBulge = 1 - Math.exp(-dt * 8.5);
    st.controlFocus += (targetControlFocus - st.controlFocus) * kScalar;
    st.outsidePull += (targetOutsidePull - st.outsidePull) * kScalar;
    st.bulgeAmp += (targetBulgeAmp - st.bulgeAmp) * kBulge;
    st.bulgeWidth += (targetBulgeWidth - st.bulgeWidth) * kScalar;

    if (hasPtr && (targetBulgeAmp > 0.04 || targetOutsidePull > 0.02)) {
      if (!st.hasBulgeAngle || st.bulgeAmp < 0.08) {
        st.bulgeAngle = angle;
        st.hasBulgeAngle = true;
      } else {
        st.bulgeAngle += angDiff(angle, st.bulgeAngle) * (1 - Math.exp(-dt * 11));
      }
    }
  }

  if (st.bulgeAmp > 0.02) {
    flex.bulges.push({ a: st.bulgeAngle, w: st.bulgeWidth, amp: st.bulgeAmp });
  }

  // Sub-stepped critically-damped spring integration for buttery motion at any refresh rate.
  const inflR = Math.max(165, R * 0.60);
  const contactX = cx + Math.cos(st.bulgeAngle) * (R * 0.94);
  const contactY = cy + Math.sin(st.bulgeAngle) * (R * 0.94);
  const reachR = R * 1.50;
  const kSpring = 26;
  const cDamp = 10.8;
  const sub = dt > 0.022 ? 2 : dt > 0 ? 1 : 0;
  const h = sub > 0 ? dt / sub : 0;
  const ox = st.ox;
  const oy = st.oy;
  const ovx = st.ovx;
  const ovy = st.ovy;

  let maxEnergy = Math.max(st.bulgeAmp, st.outsidePull * 10, st.controlFocus * 10);

  for (let i = 0; i < n; i++) {
    const bx = xs[i];
    const by = ys[i];
    let dx = ox[i];
    let dy = oy[i];
    let vx = ovx[i];
    let vy = ovy[i];

    for (let s = 0; s < sub; s++) {
      const px = bx + dx;
      const py = by + dy;
      let ax = -kSpring * dx - cDamp * vx;
      let ay = -kSpring * dy - cDamp * vy;

      if (insideW > 0.002 && ptr) {
        const ddx = px - ptr.x;
        const ddy = py - ptr.y;
        const d = Math.hypot(ddx, ddy);
        if (d < inflR) {
          const u = 1 - d / inflR;
          const u2 = u * u;
          const keen = 0.65 + 0.50 * seeds.sus[i];
          // Plummer-softened normal goes smoothly to 0 at d = 0 (zero core teleportation).
          const softD = Math.hypot(d, 28);
          const nx = ddx / softD;
          const ny = ddy / softD;
          const fPush = (960 + 480 * speedNorm) * u2 * insideW * keen;
          const spinDir = seeds.rank[i] > 0.5 ? 1 : -1;
          const fSwirl = (380 + 400 * speedNorm) * u2 * insideW * keen * spinDir;
          const fWake = 540 * u2 * insideW * keen;
          ax += nx * fPush - ny * fSwirl + wakeX * fWake;
          ay += ny * fPush + nx * fSwirl + wakeY * fWake;
        }
      }

      if (st.outsidePull > 0.002) {
        const ddx = contactX - px;
        const ddy = contactY - py;
        const d = Math.hypot(ddx, ddy);
        if (d < reachR) {
          const u = 1 - d / reachR;
          const u2 = u * u;
          const keen = 0.30 + 0.70 * seeds.sus[i] * seeds.sus[i];
          const fPull = 14.0 * st.outsidePull * keen * u2;
          ax += ddx * fPull;
          ay += ddy * fPull;
        }
      }

      vx += ax * h;
      vy += ay * h;
      dx += vx * h;
      dy += vy * h;
    }

    // Hard containment inside the flexing boundary wall — zero particles ever cross outside,
    // without artificially compressing particles that evalSwarm already placed near the rim.
    let tx = bx + dx;
    let ty = by + dy;
    const rx = tx - cx;
    const ry = ty - cy;
    const rr = Math.hypot(rx, ry);
    const maxR = R * 0.968 + flex.at(Math.atan2(ry, rx));
    const baseR = Math.hypot(bx - cx, by - cy);
    const soft0 = Math.min(maxR - 1.5, Math.max(baseR, maxR - R * 0.065));
    if (rr > soft0 && rr > 1e-4) {
      const band = Math.max(2, maxR - soft0);
      const clamped = soft0 + band * Math.tanh((rr - soft0) / band);
      const nxW = rx / rr;
      const nyW = ry / rr;
      tx = cx + nxW * clamped;
      ty = cy + nyW * clamped;
      dx = tx - bx;
      dy = ty - by;
      const vr = vx * nxW + vy * nyW;
      if (vr > 0) {
        vx -= nxW * vr * 0.65;
        vy -= nyW * vr * 0.65;
      }
    }

    ox[i] = dx;
    oy[i] = dy;
    ovx[i] = vx;
    ovy[i] = vy;
    xs[i] = tx;
    ys[i] = ty;

    const e = Math.abs(dx) + Math.abs(dy) + (Math.abs(vx) + Math.abs(vy)) * 0.05;
    if (e > maxEnergy) maxEnergy = e;
  }

  st.active = hasPtr || maxEnergy > 0.04;
  if (!st.active) {
    st.reset();
    st.lastT = flex.t;
  }

  return {
    controlFocus: st.controlFocus,
    outsidePull: st.outsidePull,
    contactAngle: st.bulgeAngle,
  };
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

      // Smoothly feather around each computer membrane moat so morphing rings never pop dots.
      let moatFade = 1;
      for (let z = 0; z < zones.length; z++) {
        const m = zones[z];
        const md = Math.hypot(x - m.x, y - m.y);
        moatFade *= seg(md, m.R + 20, m.R + 40);
        if (moatFade <= 0.01) break;
      }
      if (moatFade <= 0.01) continue;

      // Match the outer edge vignette of buildField so dots never pop out near frame margins.
      const ex = (x - cx) / (STAGE_W * 0.5);
      const ey = (y - cy) / (STAGE_H * 0.54);
      const edge = 1 - seg(Math.hypot(ex, ey), 0.36, 0.98);
      if (edge <= 0.02) continue;

      const u = 1 - dp / radius;
      const glow = u * u * ptr.presence * edge * moatFade;
      const r = 1.05 + 1.35 * glow;
      c.globalAlpha = clamp(glow * (P.pal.mode === 'dark' ? 0.55 : 0.48));
      c.beginPath();
      c.arc(x, y, r, 0, TAU);
      c.fill();
    }
  }
  c.globalAlpha = 1;
}
