// Pure helpers shared by the sculpture stage. Every value the film draws is a function of time
// built from these, so any frame can be rendered on its own, in any order.

export const TAU = Math.PI * 2;
export const DEG = Math.PI / 180;

export const clamp = (v: number, a = 0, b = 1) => (v < a ? a : v > b ? b : v);
export const lerp = (a: number, b: number, u: number) => a + (b - a) * u;
/** Progress of t through [a, b], clamped to [0, 1]. */
export const seg = (t: number, a: number, b: number) => (b === a ? (t >= b ? 1 : 0) : clamp((t - a) / (b - a)));
/** Rises over [a, b], holds, falls over [c, d]. */
export const win = (t: number, a: number, b: number, c: number, d: number) => Math.min(seg(t, a, b), 1 - seg(t, c, d));

export const eO = (u: number) => 1 - (1 - u) ** 3;
export const eI = (u: number) => u * u * u;
export const eIO = (u: number) => (u < 0.5 ? 4 * u * u * u : 1 - (-2 * u + 2) ** 3 / 2);
export const eIO5 = (u: number) => (u < 0.5 ? 16 * u ** 5 : 1 - (-2 * u + 2) ** 5 / 2);
export const smooth = (u: number) => u * u * (3 - 2 * u);

/** Accelerates into a tooth, overshoots a hair and settles: the feel of a detent. */
export const click = (u: number) => {
  if (u <= 0) return 0;
  if (u >= 1) return 1;
  const a = 0.38;
  if (u < a) return eI(u / a);
  const v = (u - a) / (1 - a);
  return 1 + 0.075 * Math.exp(-6 * v) * Math.sin(v * 3 * Math.PI) * (1 - v);
};

/** Damped wobble left after something seats in a notch: exp(-d·dt)·sin(w·dt). */
export const seat = (t: number, t0: number, amp: number, d = 7, w = 17) =>
  t <= t0 ? 0 : amp * Math.exp(-d * (t - t0)) * Math.sin(w * (t - t0));

/** Pushes out, meets a hard stop, falls back: a ratchet refusing to loosen. */
export const bump = (u: number) => (u <= 0 || u >= 1 ? 0 : u < 0.3 ? eO(u / 0.3) : u < 0.5 ? 1 : 1 - eIO((u - 0.5) / 0.5));

/**
 * Response of a damped spring to a unit step at t0: rises to 1, overshoots and rings out.
 * 1 - exp(-d·dt)·(cos(w·dt) + d/w·sin(w·dt)).
 */
export const stepSpring = (t: number, t0: number, d = 6, w = 15) => {
  if (t <= t0) return 0;
  const x = t - t0;
  return 1 - Math.exp(-d * x) * (Math.cos(w * x) + (d / w) * Math.sin(w * x));
};

/** Smallest signed angle between two directions, in [-PI, PI]. */
export const angDiff = (a: number, b: number) => {
  let d = (a - b) % TAU;
  if (d > Math.PI) d -= TAU;
  else if (d < -Math.PI) d += TAU;
  return d;
};

/** Deterministic generator (mulberry32): the same seed always gives the same sequence. */
export const rng = (seed: number) => () => {
  seed = (seed + 0x6d2b79f5) | 0;
  let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
};

/** Stable pseudo-random value in [0, 1) for an integer key. */
export const hash01 = (n: number) => {
  let x = Math.imul(n ^ 0x9e3779b9, 0x85ebca6b);
  x ^= x >>> 13;
  x = Math.imul(x, 0xc2b2ae35);
  x ^= x >>> 16;
  return (x >>> 0) / 4294967296;
};

export interface Pt {
  x: number;
  y: number;
}

export const lerpPt = (a: Pt, b: Pt, u: number): Pt => ({ x: lerp(a.x, b.x, u), y: lerp(a.y, b.y, u) });
