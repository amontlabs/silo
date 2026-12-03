import { angDiff } from './math';

/** A steady push on the boundary, centred at angle a (radians), w wide, amp pixels outward. */
export interface Bulge {
  a: number;
  w: number;
  amp: number;
}

/**
 * One knock on the boundary at time t0: the spot rings out like a damped spring
 * (exp(-d·dt)·cos(w·dt)) while two smaller waves run away from it along the boundary.
 */
export interface Ripple {
  a: number;
  t0: number;
  amp: number;
  /** Damping and angular frequency of the ringing. */
  d?: number;
  w?: number;
  /** Speed of the running waves, radians per second. */
  c?: number;
  /** Angular width of the disturbance. */
  width?: number;
}

const gauss = (x: number, w: number) => Math.exp((-x * x) / (2 * w * w));

/**
 * The flex of one boundary at one moment. Every term is a closed-form function of time,
 * so scrubbing backwards or rendering a single frame gives exactly the shape playback shows.
 */
export class Flex {
  bulges: Bulge[] = [];
  ripples: Ripple[] = [];
  t = 0;

  reset(t: number) {
    this.t = t;
    this.bulges.length = 0;
    this.ripples.length = 0;
    return this;
  }

  at(theta: number): number {
    let off = 0;
    for (const b of this.bulges) {
      if (b.amp === 0) continue;
      off += b.amp * gauss(angDiff(theta, b.a), b.w);
    }
    for (const r of this.ripples) {
      const dt = this.t - r.t0;
      if (dt <= 0 || dt > 3.2) continue;
      const d = r.d ?? 5.5;
      const w = r.w ?? 16;
      const c = r.c ?? 2.4;
      const width = r.width ?? 0.16;
      const ring = Math.exp(-d * dt) * Math.cos(w * dt) * gauss(angDiff(theta, r.a), width + 0.18 * dt);
      const run =
        0.38 *
        Math.exp(-1.7 * dt) *
        Math.sin(Math.min(dt * 9, Math.PI / 2)) *
        (gauss(angDiff(theta, r.a + c * dt), width * 0.8) + gauss(angDiff(theta, r.a - c * dt), width * 0.8)) *
        Math.cos(dt * 11);
      off += r.amp * (ring + run);
    }
    return off;
  }

  /** An upper bound of the flex, to draw a boundary at rest as a true arc. */
  max(): number {
    let m = 0;
    for (const b of this.bulges) m += Math.abs(b.amp);
    for (const r of this.ripples) {
      const dt = this.t - r.t0;
      if (dt > 0 && dt <= 3.2) m += Math.abs(r.amp) * 1.4 * Math.exp(-Math.min(r.d ?? 5.5, 1.7) * dt);
    }
    return m;
  }
}
