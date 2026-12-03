import type { StageCanvasController, StageCanvasOptions, StagePointer, ThemeMode } from '../types';
import { SwarmPointerState, paintPointerField, reactSwarmToPointer } from './interactive';
import { angDiff, clamp, eIO, eO, lerp, seg, TAU, type Pt } from './math';
import { JOURNEY_A1, JOURNEY_A2, JOURNEY_LAST, Journey, hiddenMem, lerpMem, type Ctrl, type JourneyFrame, type Mem } from './journey';
import { Flex } from './membrane';
import { Painter, STAGE_H, STAGE_W, buildField } from './paint';
import { NP, assignByX, type SwarmSeeds } from './swarm';
import { MONO, SANS, css, mix, readPalette, type RGB, type SculpturePalette } from './tokens';

// The faces the film draws with; all are bundled with the site.
const FACES = [`400 22px ${MONO}`, `500 22px ${MONO}`, `600 64px ${SANS}`];

export interface DrawPassOptions {
  /** Skip shared hero geometry (dot field, swarms, membranes, helper collar, engine ring, amber bead) to draw chrome only. */
  skipHero?: boolean;
}

export interface MemSnap {
  x: number;
  y: number;
  R: number;
  alpha: number;
  sweep: number;
  start: number;
  lw?: number;
  round?: boolean;
  dash?: number;
  color?: RGB | null;
}

export interface CollarSnap {
  x: number;
  y: number;
  R: number;
  alpha: number;
  sweep: number;
  start: number;
  ticks: number;
  lw?: number;
  round?: boolean;
}

export interface EngineSnap {
  x: number;
  y: number;
  R: number;
  alpha: number;
  sweep: number;
  start: number;
  dbl: number;
  handAlpha: number;
  handAngle: number;
  lw?: number;
  round?: boolean;
  color?: RGB | null;
}

export interface SwarmSnap {
  x: Float32Array;
  y: Float32Array;
  size: Float32Array;
  alpha: number;
  uniform: number;
  sn: Float32Array;
  baseColor?: RGB | null;
}

export interface SculpturePose {
  kind: 'poster' | 'film';
  mem: MemSnap | null;
  extraMems?: Array<MemSnap | null>;
  collar: CollarSnap | null;
  engine?: EngineSnap | null;
  label: { text: string; x: number; y: number; alpha: number } | null;
  swarm: SwarmSnap | null;
  extraSwarms?: Array<SwarmSnap | null>;
  amber: { x: number; y: number; r: number; alpha: number } | null;
  fieldAlpha: number;
  moats: Array<{ x: number; y: number; r: number; a: number }>;
}

export interface PosterChromeState {
  /** 0..1 visibility and choreographed settle progress for this poster's secondary primitives. */
  progress: number;
  /** 'in' when arriving, 'out' when leaving. */
  dir: 'in' | 'out';
  /** Current primary computer geometry during morph (or resting poster geometry). */
  geo: { x: number; y: number; R: number };
  /** Current amber bead coordinates during morph (or resting poster bead). */
  amber: { x: number; y: number };
  /** Pointer focus (0..1) near this poster's outside control anchor. */
  controlFocus: number;
  /** When true, skip drawing the helper collar because the transition composites it smoothly itself. */
  skipCollar?: boolean;
}

export interface PosterMeta {
  mem: { x: number; y: number; R: number };
  collar: { R: number; ticks: number; alpha: number } | null;
  amber: { x: number; y: number; r: number };
  label: { text: string; yOff: number };
  primaryMoatR: number;
  extraMoats: Array<{ x: number; y: number; r: number; a: number }>;
  seeds: SwarmSeeds;
  controlPt: Pt;
}

export interface LaunchTarget {
  mem: MemSnap | null;
  collar: CollarSnap | null;
  label: { text: string; x: number; y: number; alpha: number } | null;
  swarmSize: Float32Array;
  swarmAlpha: number;
  seeds: SwarmSeeds;
  fieldAlpha: number;
  moats: Array<{ x: number; y: number; r: number; a: number }>;
}

export interface SculptureFilm {
  setCalm(reduced: boolean): void;
  draw(P: Painter, t: number, fieldImg: HTMLCanvasElement | null, motionT?: number, opts?: DrawPassOptions): void;
  drawPoster(
    P: Painter,
    motionT: number,
    fieldImg: HTMLCanvasElement | null,
    pointer?: StagePointer | null,
    pointerState?: SwarmPointerState | null,
  ): void;
  capturePose?(): SculpturePose;
  evalPosterPose?(motionT: number, outX: Float32Array, outY: Float32Array): PosterMeta;
  drawPosterChrome?(P: Painter, motionT: number, st: PosterChromeState): void;
  setLaunchedFromPoster?(live: boolean): void;
  evalLaunchTarget?(t: number, motionT: number, outX: Float32Array, outY: Float32Array): LaunchTarget;
}

interface ActiveTransition {
  kind: 'poster-morph' | 'launch' | 'film-dissolve' | 'seek-morph';
  startSec: number;
  dur: number;
  fromFilm: SculptureFilm;
  fromPose: SculpturePose;
  pair: Int16Array | null;
  extraPairs: Array<Int16Array | null>;
  /** Poster base positions at transition start so outgoing poster swarms can keep swimming smoothly. */
  fromBaseX: Float32Array | null;
  fromBaseY: Float32Array | null;
  hasSnap: boolean;
  /** Last composited incoming chrome alpha (used when redirecting a seek-morph mid-flight). */
  lastInChromeA: number;
}

const nowSec = () => (typeof performance !== 'undefined' ? performance.now() / 1000 : Date.now() / 1000);

function cloneSwarm(s: SwarmSnap | null | undefined): SwarmSnap | null {
  if (!s) return null;
  return {
    x: new Float32Array(s.x),
    y: new Float32Array(s.y),
    size: new Float32Array(s.size),
    alpha: s.alpha,
    uniform: s.uniform,
    sn: new Float32Array(s.sn),
    baseColor: s.baseColor ? [...s.baseColor] as RGB : null,
  };
}

function clonePose(p: SculpturePose): SculpturePose {
  return {
    kind: p.kind,
    mem: p.mem ? { ...p.mem, color: p.mem.color ? ([...p.mem.color] as RGB) : null } : null,
    extraMems: p.extraMems?.map((m) => (m ? { ...m, color: m.color ? ([...m.color] as RGB) : null } : null)),
    collar: p.collar ? { ...p.collar } : null,
    engine: p.engine ? { ...p.engine, color: p.engine.color ? ([...p.engine.color] as RGB) : null } : null,
    label: p.label ? { ...p.label } : null,
    swarm: cloneSwarm(p.swarm),
    extraSwarms: p.extraSwarms?.map((s) => cloneSwarm(s)),
    amber: p.amber ? { ...p.amber } : null,
    fieldAlpha: p.fieldAlpha,
    moats: p.moats.map((m) => ({ ...m })),
  };
}

function pairSwarms(from: SwarmSnap, to: SwarmSnap): Int16Array {
  const targets: Pt[] = new Array(NP);
  for (let i = 0; i < NP; i++) targets[i] = { x: to.x[i], y: to.y[i] };
  return assignByX(from.x, from.y, targets);
}

function paintFieldWithMoats(
  P: Painter,
  img: HTMLCanvasElement | null,
  alpha: number,
  moats: ReadonlyArray<{ x: number; y: number; r: number; a: number }>,
) {
  if (!img || alpha <= 0.003) return;
  const c = P.ctx;
  c.save();
  c.setTransform(1, 0, 0, 1, 0, 0);
  c.globalAlpha = clamp(alpha);
  c.drawImage(img, 0, 0);
  c.restore();
  if (!moats.length) return;
  c.save();
  c.globalCompositeOperation = 'destination-out';
  c.fillStyle = css(P.pal.ink);
  for (let i = 0; i < moats.length; i++) {
    const m = moats[i];
    if (m.a <= 0.003 || m.r <= 0.5) continue;
    c.globalAlpha = clamp(m.a);
    c.beginPath();
    c.arc(m.x, m.y, m.r, 0, TAU);
    c.fill();
  }
  c.restore();
}

function paintMemSnap(P: Painter, m: MemSnap) {
  if (m.alpha <= 0.003 || m.sweep <= 1e-3 || m.R <= 0.5) return;
  const c = P.ctx;
  const lw = m.lw && m.lw > P.BW ? m.lw : P.BW;
  P.stroke(m.color ?? P.pal.ink, m.alpha, lw);
  c.lineCap = m.round ? 'round' : 'butt';
  if (m.dash && m.dash > 0.002) c.setLineDash([7, 7 * m.dash]);
  P.ring(m.x, m.y, m.R, m.start, m.sweep, null, 0);
  c.stroke();
  c.setLineDash([]);
  c.lineCap = 'butt';
  c.globalAlpha = 1;
}

function paintCollarSnap(P: Painter, col: CollarSnap) {
  if (col.alpha <= 0.003 || col.sweep <= 1e-3 || col.R <= 1) return;
  const c = P.ctx;
  P.stroke(P.pal.ink, col.alpha, col.lw && col.lw > P.HW ? col.lw : P.HW);
  c.lineCap = col.round ? 'round' : 'butt';
  c.beginPath();
  c.arc(col.x, col.y, col.R, col.start, col.start + col.sweep);
  c.stroke();
  c.lineCap = 'butt';
  const ta = col.ticks * col.alpha;
  if (ta > 0.004) {
    P.stroke(P.pal.ink, ta, P.HW * 0.85);
    c.beginPath();
    const n = 72;
    for (let k = 0; k < n; k++) {
      const a = (k * TAU) / n;
      let rel = (a - col.start) % TAU;
      if (rel < 0) rel += TAU;
      if (rel > col.sweep) continue;
      const len = k % 6 === 0 ? 10 : 5;
      c.moveTo(col.x + Math.cos(a) * (col.R + 4), col.y + Math.sin(a) * (col.R + 4));
      c.lineTo(col.x + Math.cos(a) * (col.R + 4 + len), col.y + Math.sin(a) * (col.R + 4 + len));
    }
    c.stroke();
  }
  c.globalAlpha = 1;
}

function paintEngineSnap(P: Painter, eng: EngineSnap) {
  if (eng.alpha <= 0.003 || eng.sweep <= 1e-3 || eng.R <= 0.5) return;
  const c = P.ctx;
  const baseLw = eng.lw && eng.lw > P.HW * 1.2 ? eng.lw : P.HW * 1.2;
  P.stroke(eng.color ?? P.pal.ink, eng.alpha, baseLw);
  c.lineCap = eng.round ? 'round' : 'butt';
  c.beginPath();
  c.arc(eng.x, eng.y, eng.R, eng.start, eng.start + eng.sweep);
  c.stroke();
  c.lineCap = 'butt';
  if (eng.dbl > 0.003) {
    P.stroke(P.pal.ink, 0.6 * eng.alpha * eng.dbl, P.HW);
    c.beginPath();
    c.arc(eng.x, eng.y, Math.max(1, eng.R - 8 * eng.dbl), eng.start, eng.start + eng.sweep);
    c.stroke();
    if (eng.handAlpha > 0.004) {
      P.stroke(P.pal.ink, 0.8 * eng.handAlpha, P.BW);
      const r1 = eng.R - 8 * eng.dbl - 9;
      const r0 = Math.max(2, r1 - 13);
      if (r1 > r0) {
        P.line(
          eng.x + Math.cos(eng.handAngle) * r0,
          eng.y + Math.sin(eng.handAngle) * r0,
          eng.x + Math.cos(eng.handAngle) * r1,
          eng.y + Math.sin(eng.handAngle) * r1,
        );
      }
    }
  }
  c.globalAlpha = 1;
}

function paintSwarmDots(
  P: Painter,
  xs: Float32Array,
  ys: Float32Array,
  sn: Float32Array,
  sizes: Float32Array | null,
  alpha: number,
  uniform = 0,
  color?: RGB | null,
) {
  if (alpha <= 0.003) return;
  const c = P.ctx;
  c.beginPath();
  let any = false;
  for (let i = 0; i < NP; i++) {
    const sz = sizes ? sizes[i] : 1;
    const r = P.PR * (sn[i] + (1 - sn[i]) * uniform) * sz;
    if (r < 0.15) continue;
    const x = xs[i];
    const y = ys[i];
    c.moveTo(x + r, y);
    c.arc(x, y, r, 0, TAU);
    any = true;
  }
  if (any) {
    c.globalAlpha = clamp(alpha) * P.pal.swarm;
    c.fillStyle = css(color ?? P.pal.ink);
    c.fill();
  }
  c.globalAlpha = 1;
}

function lerpArc(aStart: number, aSweep: number, bStart: number, bSweep: number, u: number): { start: number; sweep: number } {
  const aFull = aSweep >= TAU - 1e-3;
  const bFull = bSweep >= TAU - 1e-3;
  if (aFull && bFull) return { start: 0, sweep: TAU };
  const s0 = aFull ? bStart : aStart;
  const s1 = bFull ? aStart : bStart;
  return {
    start: s0 + angDiff(s1, s0) * u,
    sweep: lerp(aSweep, bSweep, u),
  };
}

function morphMem(a: MemSnap | null | undefined, b: MemSnap | null | undefined, u: number, e: number, pal: SculpturePalette): MemSnap | null {
  if (a && b) {
    const arc = lerpArc(a.start, a.sweep, b.start, b.sweep, e);
    const colA = a.color ?? pal.ink;
    const colB = b.color ?? pal.ink;
    return {
      x: lerp(a.x, b.x, e),
      y: lerp(a.y, b.y, e),
      R: lerp(a.R, b.R, e),
      alpha: lerp(a.alpha, b.alpha, e),
      start: arc.start,
      sweep: arc.sweep,
      lw: lerp(a.lw ?? 0, b.lw ?? 0, e),
      round: Boolean((e < 0.5 ? a.round : b.round) || (a.round && b.round)),
      dash: lerp(a.dash ?? 0, b.dash ?? 0, e),
      color: a.color || b.color ? mix(colA, colB, e) : null,
    };
  }
  if (a) {
    const outU = eIO(seg(u, 0, 0.54));
    const sw = a.sweep * (1 - outU);
    return {
      ...a,
      sweep: sw,
      start: a.start + (a.sweep - sw) * 0.5,
      alpha: a.alpha * (1 - eO(seg(u, 0.1, 0.56))),
    };
  }
  if (b) {
    const inU = eIO(seg(u, 0.16, 0.9));
    const sw = b.sweep * inU;
    return {
      ...b,
      sweep: sw,
      start: b.start + (b.sweep - sw) * 0.5,
      alpha: b.alpha * eO(seg(u, 0.14, 0.8)),
    };
  }
  return null;
}

/**
 * Shared sculpture stage host: one persistent transparent 2D canvas over the page's own paper,
 * sized to exact device pixels. Handles smoothed pointer physics on the idle poster, seamless
 * single-canvas geometric morphing across films, launch, and timeline skips, and continuous
 * ambient motion when paused — while offline export remains 100% deterministic.
 */
export function createSculptureStage(
  container: HTMLElement,
  options: StageCanvasOptions,
  initialFilm: SculptureFilm,
): StageCanvasController | null {
  // No 2D canvas (a test runner without one): the film falls back to its typographic scenes.
  if (typeof document === 'undefined' || typeof CanvasRenderingContext2D === 'undefined') return null;
  const canvas = document.createElement('canvas');
  canvas.className = 'st-canvas';
  const ctx = canvas.getContext('2d', { alpha: true });
  if (!ctx) return null;
  container.replaceChildren(canvas);

  let film = initialFilm;
  const field = document.createElement('canvas');
  const snapCanvas = document.createElement('canvas');
  const snapCtx = snapCanvas.getContext('2d', { alpha: true });
  const outChromeCanvas = document.createElement('canvas');
  const outChromeCtx = outChromeCanvas.getContext('2d', { alpha: true });
  const inChromeCanvas = document.createElement('canvas');
  const inChromeCtx = inChromeCanvas.getContext('2d', { alpha: true });

  const painter = new Painter(ctx);
  const outChromePainter = outChromeCtx ? new Painter(outChromeCtx) : null;
  const inChromePainter = inChromeCtx ? new Painter(inChromeCtx) : null;

  let pal: SculpturePalette = readPalette(options.theme);
  let viewScale = 1;
  let k = 1;
  let fieldDirty = true;
  let disposed = false;
  let reduced = false;
  let last: { poster: boolean; t: number; motionT: number } | null = null;

  // Shared pointer physics carried smoothly across idle poster switches.
  const pointerState = new SwarmPointerState();
  let rawPtr: { x: number; y: number } | null = null;
  let wasRawInside = false;
  let lastPosterT: number | null = null;
  const ptr: StagePointer = { x: STAGE_W / 2, y: 470, vx: 0, vy: 0, presence: 0 };

  // Scratch buffers for zero-allocation morph frames.
  const toX = new Float32Array(NP);
  const toY = new Float32Array(NP);
  const fromLiveX = new Float32Array(NP);
  const fromLiveY = new Float32Array(NP);
  const curX = new Float32Array(NP);
  const curY = new Float32Array(NP);
  const curSize = new Float32Array(NP);
  const curSn = new Float32Array(NP);
  const exX = [new Float32Array(NP), new Float32Array(NP)];
  const exY = [new Float32Array(NP), new Float32Array(NP)];
  const exSize = [new Float32Array(NP), new Float32Array(NP)];
  const exSn = [new Float32Array(NP), new Float32Array(NP)];
  const morphFlex = new Flex();

  let transition: ActiveTransition | null = null;
  let lastMorphedPose: SculpturePose | null = null;

  // The home page's explorer over the idle poster: 0 is the poster, 1..7 the state beside each card.
  // A new target morphs pose to pose from whatever is on screen, then the state holds exactly.
  interface JourneySnap {
    x: Float32Array;
    y: Float32Array;
    size: Float32Array;
    hot: Float32Array;
    mems: Mem[];
    ctrl: Ctrl;
    field: number;
  }
  interface JourneyMorph {
    from: JourneySnap;
    fromState: number;
    /** Alpha the outgoing state's plaques had when this morph began. */
    fromA: number;
    toState: number;
    startSec: number;
    dur: number;
  }
  const journey = new Journey();
  let journeyTarget = 0;
  let journeyScale = 0.5;
  let journeyMorph: JourneyMorph | null = null;
  let journeyDrawn = false;
  const newSnap = (): JourneySnap => ({
    x: new Float32Array(NP),
    y: new Float32Array(NP),
    size: new Float32Array(NP),
    hot: new Float32Array(NP),
    mems: [],
    ctrl: { x: 0, y: 0, r: 0, a: 0 },
    field: 1,
  });
  const shown = newSnap();
  const live = newSnap();
  const resetPointer = () => {
    rawPtr = null;
    wasRawInside = false;
    lastPosterT = null;
    ptr.vx = 0;
    ptr.vy = 0;
    ptr.presence = 0;
    pointerState.reset();
  };

  const stepPointer = (motionT: number): StagePointer | null => {
    if (options.exportMode || reduced) {
      ptr.presence = 0;
      ptr.vx = 0;
      ptr.vy = 0;
      lastPosterT = motionT;
      pointerState.reset();
      return null;
    }
    const rawDt = lastPosterT === null ? 1 / 60 : motionT - lastPosterT;
    const dt = rawDt <= 0 ? 0 : Math.min(0.05, rawDt);
    lastPosterT = motionT;
    if (dt > 0) {
      const targetP = rawPtr ? 1 : 0;
      const kp = 1 - Math.exp(-dt * (targetP > ptr.presence ? 9.5 : 4.5));
      ptr.presence += (targetP - ptr.presence) * kp;
      if (rawPtr) {
        const kpos = 1 - Math.exp(-dt * 19);
        const nx = ptr.x + (rawPtr.x - ptr.x) * kpos;
        const ny = ptr.y + (rawPtr.y - ptr.y) * kpos;
        let ivx = (nx - ptr.x) / dt;
        let ivy = (ny - ptr.y) / dt;
        const mag = Math.hypot(ivx, ivy);
        if (mag > 1200) {
          const s = 1200 / mag;
          ivx *= s;
          ivy *= s;
        }
        const kv = 1 - Math.exp(-dt * 10);
        ptr.vx += (ivx - ptr.vx) * kv;
        ptr.vy += (ivy - ptr.vy) * kv;
        ptr.x = nx;
        ptr.y = ny;
      } else {
        const decay = Math.exp(-dt * 9);
        ptr.vx *= decay;
        ptr.vy *= decay;
      }
    }
    return ptr.presence > 0.002 ? ptr : null;
  };

  const sizeBacking = () => {
    const dpr = typeof window !== 'undefined' ? window.devicePixelRatio || 1 : 1;
    const ratio = Math.min(2, Math.max(0.25, viewScale * dpr));
    const w = Math.round(STAGE_W * ratio);
    const h = Math.round(STAGE_H * ratio);
    if (canvas.width !== w || canvas.height !== h) {
      canvas.width = w;
      canvas.height = h;
      field.width = w;
      field.height = h;
      fieldDirty = true;
    }
    k = w / STAGE_W;
  };

  const ensureChromeBacking = () => {
    sizeBacking();
    if (outChromeCanvas.width !== canvas.width || outChromeCanvas.height !== canvas.height) {
      outChromeCanvas.width = canvas.width;
      outChromeCanvas.height = canvas.height;
    }
    if (inChromeCanvas.width !== canvas.width || inChromeCanvas.height !== canvas.height) {
      inChromeCanvas.width = canvas.width;
      inChromeCanvas.height = canvas.height;
    }
  };

  const captureSnap = (): boolean => {
    if (!snapCtx || canvas.width <= 0 || canvas.height <= 0) return false;
    snapCanvas.width = canvas.width;
    snapCanvas.height = canvas.height;
    snapCtx.setTransform(1, 0, 0, 1, 0, 0);
    snapCtx.clearRect(0, 0, snapCanvas.width, snapCanvas.height);
    snapCtx.drawImage(canvas, 0, 0);
    return true;
  };

  const currentPose = (): SculpturePose | null => {
    if (transition && lastMorphedPose) return clonePose(lastMorphedPose);
    return film.capturePose ? clonePose(film.capturePose()) : null;
  };

  const drawPosterMorph = (tr: ActiveTransition, u: number, motionT: number, activePtr: StagePointer | null) => {
    if (!film.evalPosterPose || !film.drawPosterChrome) return false;
    const e = eIO(u);
    const toMeta = film.evalPosterPose(motionT, toX, toY);
    const fromMem = tr.fromPose.mem ?? {
      x: toMeta.mem.x,
      y: toMeta.mem.y,
      R: toMeta.mem.R * 0.88,
      alpha: 0,
      sweep: TAU,
      start: 0,
    };

    const curGeo = {
      x: lerp(fromMem.x, toMeta.mem.x, e),
      y: lerp(fromMem.y, toMeta.mem.y, e),
      R: lerp(fromMem.R, toMeta.mem.R, e),
    };
    const curMemAlpha = lerp(fromMem.alpha, 1, eO(seg(u, 0, 0.48)));
    const curMemSweep = lerp(fromMem.sweep, TAU, eIO(seg(u, 0, 0.58)));
    const curMemStart = curMemSweep >= TAU - 1e-3 ? 0 : fromMem.start;

    const fromAmber = tr.fromPose.amber;
    const curAmber = fromAmber
      ? {
          x: lerp(fromAmber.x, toMeta.amber.x, e),
          y: lerp(fromAmber.y, toMeta.amber.y, e),
          r: lerp(fromAmber.r, toMeta.amber.r, e),
          alpha: lerp(fromAmber.alpha, 1, eO(seg(u, 0, 0.5))),
        }
      : {
          x: toMeta.amber.x,
          y: toMeta.amber.y,
          r: toMeta.amber.r * eO(seg(u, 0.3, 0.92)),
          alpha: eO(seg(u, 0.3, 0.92)),
        };

    const fromSwarm = tr.fromPose.swarm;
    const pair = tr.pair;
    const hasLiveOutgoing = Boolean(
      fromSwarm && tr.fromPose.kind === 'poster' && tr.fromFilm.evalPosterPose && tr.fromBaseX && tr.fromBaseY,
    );
    if (hasLiveOutgoing && tr.fromFilm.evalPosterPose) {
      tr.fromFilm.evalPosterPose(motionT, fromLiveX, fromLiveY);
    }

    const toSn = toMeta.seeds.sn;
    for (let i = 0; i < NP; i++) {
      const dst = pair ? pair[i] : i;
      const tx = toX[dst];
      const ty = toY[dst];
      if (fromSwarm) {
        const fx =
          hasLiveOutgoing && tr.fromBaseX ? fromSwarm.x[i] + (fromLiveX[i] - tr.fromBaseX[i]) : fromSwarm.x[i];
        const fy =
          hasLiveOutgoing && tr.fromBaseY ? fromSwarm.y[i] + (fromLiveY[i] - tr.fromBaseY[i]) : fromSwarm.y[i];
        curX[i] = lerp(fx, tx, e);
        curY[i] = lerp(fy, ty, e);
        curSize[i] = lerp(fromSwarm.size[i], 1, e);
        curSn[i] = lerp(fromSwarm.sn[i], toSn[dst], e);
      } else {
        curX[i] = tx;
        curY[i] = ty;
        curSize[i] = 1;
        curSn[i] = toSn[dst];
      }
    }

    morphFlex.reset(motionT);
    const rxn = reactSwarmToPointer(
      curGeo.x,
      curGeo.y,
      curGeo.R,
      curX,
      curY,
      toMeta.seeds,
      morphFlex,
      activePtr,
      curAmber,
      NP,
      pointerState,
    );

    const fromPrimaryMoat = tr.fromPose.moats[0]?.r ?? fromMem.R + 22;
    const moats: Array<{ x: number; y: number; r: number; a: number }> = [
      {
        x: curGeo.x,
        y: curGeo.y,
        r: lerp(fromPrimaryMoat, toMeta.primaryMoatR, e),
        a: clamp(curMemAlpha),
      },
    ];
    const outMoatA = 1 - eO(seg(u, 0, 0.5));
    if (outMoatA > 0.01) {
      for (let i = 1; i < tr.fromPose.moats.length; i++) {
        const m = tr.fromPose.moats[i];
        moats.push({ x: m.x, y: m.y, r: m.r * lerp(0.5, 1, outMoatA), a: m.a * outMoatA });
      }
    }
    const inMoatA = eO(seg(u, 0.2, 0.85));
    if (inMoatA > 0.01) {
      for (let i = 0; i < toMeta.extraMoats.length; i++) {
        const m = toMeta.extraMoats[i];
        moats.push({ x: m.x, y: m.y, r: m.r * lerp(0.5, 1, inMoatA), a: m.a * inMoatA });
      }
    }

    const fieldAlpha = lerp(tr.fromPose.fieldAlpha, 1, eO(seg(u, 0, 0.45)));
    paintFieldWithMoats(painter, field, fieldAlpha, moats);

    const ptrZones = [{ x: curGeo.x, y: curGeo.y, R: moats[0].r - 22 }];
    for (let i = 0; i < toMeta.extraMoats.length; i++) {
      if (inMoatA > 0.25) ptrZones.push({ x: toMeta.extraMoats[i].x, y: toMeta.extraMoats[i].y, R: toMeta.extraMoats[i].r - 20 });
    }
    paintPointerField(painter, activePtr, ptrZones, rxn.controlFocus);

    const outP = 1 - eO(seg(u, 0, 0.48));
    if (outP > 0.004) {
      if (tr.fromPose.kind === 'poster' && tr.fromFilm.drawPosterChrome) {
        tr.fromFilm.drawPosterChrome(painter, motionT, {
          progress: outP,
          dir: 'out',
          geo: curGeo,
          amber: curAmber,
          controlFocus: rxn.controlFocus * outP,
        });
      } else if (tr.hasSnap && snapCanvas.width > 0) {
        const c = painter.ctx;
        c.save();
        c.setTransform(1, 0, 0, 1, 0, 0);
        c.globalAlpha = (1 - eO(seg(u, 0, 0.36))) * 0.85;
        c.drawImage(snapCanvas, 0, 0, canvas.width, canvas.height);
        c.restore();
      }
    }

    const inP = eIO(seg(u, 0.14, 0.96));
    if (inP > 0.004) {
      film.drawPosterChrome(painter, motionT, {
        progress: inP,
        dir: 'in',
        geo: curGeo,
        amber: curAmber,
        controlFocus: rxn.controlFocus * inP,
      });
    }

    const swAlpha = fromSwarm ? lerp(fromSwarm.alpha, 1, eO(seg(u, 0, 0.45))) : eO(seg(u, 0.1, 0.6));
    const swUniform = fromSwarm ? lerp(fromSwarm.uniform, 0, e) : 0;
    const swCol = fromSwarm?.baseColor ? mix(fromSwarm.baseColor, pal.ink, e) : null;
    paintSwarmDots(painter, curX, curY, curSn, curSize, swAlpha, swUniform, swCol);

    if (curMemAlpha > 0.003 && curMemSweep > 1e-3) {
      const c = painter.ctx;
      painter.stroke(pal.ink, curMemAlpha, painter.BW);
      painter.ring(curGeo.x, curGeo.y, curGeo.R, curMemStart, curMemSweep, morphFlex, 1);
      c.stroke();
      if (rxn.outsidePull > 0.04) {
        c.lineCap = 'round';
        painter.stroke(pal.accent, rxn.outsidePull * 0.62 * curMemAlpha, painter.BW * 1.32);
        painter.ring(curGeo.x, curGeo.y, curGeo.R, rxn.contactAngle - 0.24, 0.48, morphFlex, 1);
        c.stroke();
        c.lineCap = 'butt';
      }
    }

    const fromLblA = tr.fromPose.label?.alpha ?? 0;
    const lblA = lerp(fromLblA, 1, eO(seg(u, 0, 0.5)));
    if (lblA > 0.004) {
      painter.text(toMeta.label.text, curGeo.x, curGeo.y - curGeo.R + toMeta.label.yOff, {
        align: 'center',
        color: pal.muted,
        alpha: lblA,
      });
    }

    if (curAmber.alpha > 0.003 && curAmber.r > 0.05) {
      painter.fill(pal.accent, curAmber.alpha);
      painter.disc(curAmber.x, curAmber.y, curAmber.r + rxn.controlFocus * 1.3);
      painter.ctx.globalAlpha = 1;
    }

    lastMorphedPose = {
      kind: 'poster',
      mem: { ...curGeo, alpha: curMemAlpha, sweep: curMemSweep, start: curMemStart },
      collar: toMeta.collar
        ? {
            x: curGeo.x,
            y: curGeo.y,
            R: curGeo.R + (toMeta.collar.R - toMeta.mem.R),
            alpha: toMeta.collar.alpha * inP,
            sweep: TAU * eIO(seg(inP, 0, 0.85)),
            start: -Math.PI / 2 - (TAU * eIO(seg(inP, 0, 0.85))) / 2,
            ticks: toMeta.collar.ticks * inP,
          }
        : null,
      label: { text: toMeta.label.text, x: curGeo.x, y: curGeo.y - curGeo.R + toMeta.label.yOff, alpha: lblA },
      swarm: {
        x: new Float32Array(curX),
        y: new Float32Array(curY),
        size: new Float32Array(curSize),
        alpha: swAlpha,
        uniform: swUniform,
        sn: new Float32Array(curSn),
        baseColor: swCol,
      },
      amber: { ...curAmber },
      fieldAlpha,
      moats,
    };

    return true;
  };

  const drawLaunchMorph = (tr: ActiveTransition, u: number, t: number, motionT: number) => {
    if (!film.evalLaunchTarget || !film.drawPosterChrome) return false;
    const e = eIO(u);
    const target = film.evalLaunchTarget(t, motionT, toX, toY);
    const fromMem = tr.fromPose.mem;
    const toMem = target.mem;

    let curGeo: { x: number; y: number; R: number };
    let memAlpha = 0;
    let memSweep = 0;
    let memStart = 0;
    if (fromMem && toMem) {
      curGeo = {
        x: lerp(fromMem.x, toMem.x, e),
        y: lerp(fromMem.y, toMem.y, e),
        R: lerp(fromMem.R, toMem.R, e),
      };
      memAlpha = lerp(fromMem.alpha, toMem.alpha, e);
      memSweep = TAU;
      memStart = 0;
    } else if (fromMem) {
      const openU = eIO(seg(u, 0, 0.62));
      curGeo = {
        x: fromMem.x - 18 * openU,
        y: fromMem.y,
        R: fromMem.R + 12 * openU,
      };
      memSweep = fromMem.sweep * (1 - openU);
      memStart = Math.PI - memSweep / 2;
      memAlpha = fromMem.alpha * (1 - eO(seg(u, 0.14, 0.64)));
    } else if (toMem) {
      curGeo = { x: toMem.x, y: toMem.y, R: toMem.R };
      memSweep = toMem.sweep * e;
      memStart = toMem.start;
      memAlpha = toMem.alpha * e;
    } else {
      curGeo = { x: STAGE_W / 2, y: 470, R: 240 };
    }

    const fieldAlpha = lerp(tr.fromPose.fieldAlpha, target.fieldAlpha, eO(seg(u, 0, 0.52)));
    const moats: Array<{ x: number; y: number; r: number; a: number }> = [];
    if (target.moats.length && tr.fromPose.moats.length) {
      const fm0 = tr.fromPose.moats[0];
      const tm0 = target.moats[0];
      moats.push({
        x: lerp(fm0.x, tm0.x, e),
        y: lerp(fm0.y, tm0.y, e),
        r: lerp(fm0.r, tm0.r, e),
        a: lerp(fm0.a, tm0.a, e),
      });
      const outMoatA = 1 - eO(seg(u, 0, 0.5));
      if (outMoatA > 0.01) {
        for (let i = 1; i < tr.fromPose.moats.length; i++) {
          const m = tr.fromPose.moats[i];
          moats.push({ x: m.x, y: m.y, r: m.r * lerp(0.5, 1, outMoatA), a: m.a * outMoatA });
        }
      }
    } else if (tr.fromPose.moats.length) {
      const outA = 1 - eO(seg(u, 0, 0.52));
      for (let i = 0; i < tr.fromPose.moats.length; i++) {
        const m = tr.fromPose.moats[i];
        moats.push({ x: m.x, y: m.y, r: m.r, a: m.a * outA });
      }
    }
    paintFieldWithMoats(painter, field, fieldAlpha, moats);

    const outP = 1 - eO(seg(u, 0, 0.54));
    const hasContinuousCollar = Boolean(tr.fromPose.collar && target.collar);
    if (outP > 0.004) {
      film.drawPosterChrome(painter, motionT, {
        progress: outP,
        dir: 'out',
        geo: curGeo,
        amber: tr.fromPose.amber ?? { x: curGeo.x + curGeo.R + 140, y: curGeo.y },
        controlFocus: 0,
        skipCollar: hasContinuousCollar,
      });
    }

    let curCollar: CollarSnap | null = null;
    if (hasContinuousCollar && tr.fromPose.collar && target.collar) {
      const fc = tr.fromPose.collar;
      const tc = target.collar;
      curCollar = {
        x: lerp(fc.x, tc.x, e),
        y: lerp(fc.y, tc.y, e),
        R: lerp(fc.R, tc.R, e),
        alpha: lerp(fc.alpha, tc.alpha, e),
        sweep: TAU,
        start: 0,
        ticks: lerp(fc.ticks, tc.ticks, e),
      };
      paintCollarSnap(painter, curCollar);
    }

    const fromSwarm = tr.fromPose.swarm;
    const pair = tr.pair;
    const toSn = target.seeds.sn;
    for (let i = 0; i < NP; i++) {
      const dst = pair ? pair[i] : i;
      if (fromSwarm) {
        curX[i] = lerp(fromSwarm.x[i], toX[dst], e);
        curY[i] = lerp(fromSwarm.y[i], toY[dst], e);
        curSize[i] = lerp(fromSwarm.size[i], target.swarmSize[dst], e);
        curSn[i] = lerp(fromSwarm.sn[i], toSn[dst], e);
      } else {
        curX[i] = toX[dst];
        curY[i] = toY[dst];
        curSize[i] = target.swarmSize[dst];
        curSn[i] = toSn[dst];
      }
    }
    const swAlpha = fromSwarm ? lerp(fromSwarm.alpha, target.swarmAlpha, e) : target.swarmAlpha * e;
    paintSwarmDots(painter, curX, curY, curSn, curSize, swAlpha, 0);

    if (memAlpha > 0.003 && memSweep > 1e-3) {
      painter.stroke(pal.ink, memAlpha, painter.BW);
      painter.ring(curGeo.x, curGeo.y, curGeo.R, memStart, memSweep, null, 0);
      painter.ctx.stroke();
    }

    if (tr.fromPose.label && target.label) {
      painter.text(target.label.text, lerp(tr.fromPose.label.x, target.label.x, e), lerp(tr.fromPose.label.y, target.label.y, e), {
        align: 'center',
        color: pal.muted,
        alpha: lerp(tr.fromPose.label.alpha, target.label.alpha, e),
      });
    } else if (tr.fromPose.label) {
      const a = tr.fromPose.label.alpha * (1 - eO(seg(u, 0, 0.44)));
      if (a > 0.004) {
        painter.text(tr.fromPose.label.text, curGeo.x, curGeo.y - curGeo.R + 40, {
          align: 'center',
          color: pal.muted,
          alpha: a,
        });
      }
    }

    if (tr.fromPose.amber) {
      const shrink = 1 - eO(seg(u, 0, 0.42));
      const r = tr.fromPose.amber.r * shrink;
      if (r > 0.08) {
        painter.fill(pal.accent, tr.fromPose.amber.alpha * shrink);
        painter.disc(tr.fromPose.amber.x, tr.fromPose.amber.y, r);
        painter.ctx.globalAlpha = 1;
      }
    }

    lastMorphedPose = {
      kind: 'film',
      mem: memAlpha > 0.01 ? { ...curGeo, alpha: memAlpha, sweep: memSweep, start: memStart } : null,
      collar: curCollar,
      label: target.label
        ? {
            text: target.label.text,
            x: tr.fromPose.label ? lerp(tr.fromPose.label.x, target.label.x, e) : target.label.x,
            y: tr.fromPose.label ? lerp(tr.fromPose.label.y, target.label.y, e) : target.label.y,
            alpha: tr.fromPose.label ? lerp(tr.fromPose.label.alpha, target.label.alpha, e) : target.label.alpha * e,
          }
        : null,
      swarm: {
        x: new Float32Array(curX),
        y: new Float32Array(curY),
        size: new Float32Array(curSize),
        alpha: swAlpha,
        uniform: 0,
        sn: new Float32Array(curSn),
      },
      amber: null,
      fieldAlpha,
      moats,
    };

    return true;
  };

  const drawSeekMorph = (tr: ActiveTransition, u: number, t: number, motionT: number) => {
    if (!film.capturePose || !inChromePainter || !outChromeCtx) return false;
    ensureChromeBacking();
    const e = eIO(u);

    // Evaluate live target state + paint incoming scene chrome only into inChromeCanvas.
    inChromePainter.begin(pal, k, viewScale);
    film.draw(inChromePainter, t, null, motionT, { skipHero: true });
    const toPose = film.capturePose();
    const fromPose = tr.fromPose;

    // 1. Shared outside dot field + smoothly morphing paper moats.
    const fieldAlpha = lerp(fromPose.fieldAlpha, toPose.fieldAlpha, eO(seg(u, 0, 0.56)));
    const moats: Array<{ x: number; y: number; r: number; a: number }> = [];
    if (fromPose.moats.length && toPose.moats.length) {
      const fm0 = fromPose.moats[0];
      const tm0 = toPose.moats[0];
      moats.push({
        x: lerp(fm0.x, tm0.x, e),
        y: lerp(fm0.y, tm0.y, e),
        r: lerp(fm0.r, tm0.r, e),
        a: lerp(fm0.a, tm0.a, e),
      });
    } else if (fromPose.moats.length) {
      const outA = 1 - eO(seg(u, 0, 0.5));
      const fm0 = fromPose.moats[0];
      moats.push({ x: fm0.x, y: fm0.y, r: fm0.r, a: fm0.a * outA });
    } else if (toPose.moats.length) {
      const inA = eO(seg(u, 0.16, 0.85));
      const tm0 = toPose.moats[0];
      moats.push({ x: tm0.x, y: tm0.y, r: tm0.r, a: tm0.a * inA });
    }
    const outMoatA = 1 - eO(seg(u, 0, 0.48));
    if (outMoatA > 0.01) {
      for (let i = 1; i < fromPose.moats.length; i++) {
        const m = fromPose.moats[i];
        moats.push({ x: m.x, y: m.y, r: m.r * lerp(0.55, 1, outMoatA), a: m.a * outMoatA });
      }
    }
    const inMoatA = eO(seg(u, 0.2, 0.88));
    if (inMoatA > 0.01) {
      for (let i = 1; i < toPose.moats.length; i++) {
        const m = toPose.moats[i];
        moats.push({ x: m.x, y: m.y, r: m.r * lerp(0.55, 1, inMoatA), a: m.a * inMoatA });
      }
    }
    // Keep a moving paper moat around a gliding engine / Zig core ring too.
    if (fromPose.engine && toPose.engine) {
      const fe = fromPose.engine;
      const te = toPose.engine;
      moats.push({
        x: lerp(fe.x, te.x, e),
        y: lerp(fe.y, te.y, e),
        r: lerp(fe.R, te.R, e) + 18,
        a: lerp(fe.alpha, te.alpha, e),
      });
    }
    paintFieldWithMoats(painter, field, fieldAlpha, moats);

    // 2. Outgoing chrome recedes crisply right as the geometry launches (zero ghost membranes/particles).
    const outChromeA = 1 - eO(seg(u, 0, 0.36));
    if (outChromeA > 0.004 && outChromeCanvas.width > 0) {
      const c = painter.ctx;
      c.save();
      c.setTransform(1, 0, 0, 1, 0, 0);
      c.globalAlpha = outChromeA;
      c.drawImage(outChromeCanvas, 0, 0, canvas.width, canvas.height);
      c.restore();
    }

    // 3. Primary swarm + secondary swarms morphing smoothly in place.
    let morphedPrimarySwarm: SwarmSnap | null = null;
    const fSw = fromPose.swarm;
    const tSw = toPose.swarm;
    if (fSw && tSw) {
      const pair = tr.pair;
      for (let i = 0; i < NP; i++) {
        const dst = pair ? pair[i] : i;
        curX[i] = lerp(fSw.x[i], tSw.x[dst], e);
        curY[i] = lerp(fSw.y[i], tSw.y[dst], e);
        curSize[i] = lerp(fSw.size[i], tSw.size[dst], e);
        curSn[i] = lerp(fSw.sn[i], tSw.sn[dst], e);
      }
      const swAlpha = lerp(fSw.alpha, tSw.alpha, e);
      const swUniform = lerp(fSw.uniform, tSw.uniform, e);
      const swCol = fSw.baseColor || tSw.baseColor ? mix(fSw.baseColor ?? pal.ink, tSw.baseColor ?? pal.ink, e) : null;
      paintSwarmDots(painter, curX, curY, curSn, curSize, swAlpha, swUniform, swCol);
      morphedPrimarySwarm = {
        x: new Float32Array(curX),
        y: new Float32Array(curY),
        size: new Float32Array(curSize),
        alpha: swAlpha,
        uniform: swUniform,
        sn: new Float32Array(curSn),
        baseColor: swCol,
      };
    } else if (fSw) {
      const a = fSw.alpha * (1 - eO(seg(u, 0, 0.46)));
      paintSwarmDots(painter, fSw.x, fSw.y, fSw.sn, fSw.size, a, fSw.uniform, fSw.baseColor);
      if (a > 0.01) morphedPrimarySwarm = { ...fSw, alpha: a };
    } else if (tSw) {
      const a = tSw.alpha * eO(seg(u, 0.2, 0.9));
      paintSwarmDots(painter, tSw.x, tSw.y, tSw.sn, tSw.size, a, tSw.uniform, tSw.baseColor);
      if (a > 0.01) morphedPrimarySwarm = { ...tSw, alpha: a };
    }

    const morphedExtraSwarms: Array<SwarmSnap | null> = [];
    for (let j = 0; j < 2; j++) {
      const fa = fromPose.extraSwarms?.[j] ?? null;
      const tb = toPose.extraSwarms?.[j] ?? null;
      if (fa && tb) {
        const ep = tr.extraPairs[j];
        const rx = exX[j];
        const ry = exY[j];
        const rs = exSize[j];
        const rsn = exSn[j];
        for (let i = 0; i < NP; i++) {
          const dst = ep ? ep[i] : i;
          rx[i] = lerp(fa.x[i], tb.x[dst], e);
          ry[i] = lerp(fa.y[i], tb.y[dst], e);
          rs[i] = lerp(fa.size[i], tb.size[dst], e);
          rsn[i] = lerp(fa.sn[i], tb.sn[dst], e);
        }
        const a = lerp(fa.alpha, tb.alpha, e);
        paintSwarmDots(painter, rx, ry, rsn, rs, a, lerp(fa.uniform, tb.uniform, e), null);
        morphedExtraSwarms.push({
          x: new Float32Array(rx),
          y: new Float32Array(ry),
          size: new Float32Array(rs),
          alpha: a,
          uniform: lerp(fa.uniform, tb.uniform, e),
          sn: new Float32Array(rsn),
        });
      } else if (fa) {
        const a = fa.alpha * (1 - eO(seg(u, 0, 0.46)));
        paintSwarmDots(painter, fa.x, fa.y, fa.sn, fa.size, a, fa.uniform, fa.baseColor);
        morphedExtraSwarms.push(a > 0.01 ? { ...fa, alpha: a } : null);
      } else if (tb) {
        const a = tb.alpha * eO(seg(u, 0.22, 0.9));
        paintSwarmDots(painter, tb.x, tb.y, tb.sn, tb.size, a, tb.uniform, tb.baseColor);
        morphedExtraSwarms.push(a > 0.01 ? { ...tb, alpha: a } : null);
      } else {
        morphedExtraSwarms.push(null);
      }
    }

    // 4. Primary + secondary computer membranes morphing cleanly.
    const morphedMem = morphMem(fromPose.mem, toPose.mem, u, e, pal);
    if (morphedMem) paintMemSnap(painter, morphedMem);

    const morphedExtraMems: Array<MemSnap | null> = [];
    for (let j = 0; j < 2; j++) {
      const mm = morphMem(fromPose.extraMems?.[j] ?? null, toPose.extraMems?.[j] ?? null, u, e, pal);
      if (mm) paintMemSnap(painter, mm);
      morphedExtraMems.push(mm);
    }

    // 5. Helper collar (Technical overview) gliding & resizing smoothly.
    let morphedCollar: CollarSnap | null = null;
    if (fromPose.collar && toPose.collar) {
      const fc = fromPose.collar;
      const tc = toPose.collar;
      const arc = lerpArc(fc.start, fc.sweep, tc.start, tc.sweep, e);
      morphedCollar = {
        x: lerp(fc.x, tc.x, e),
        y: lerp(fc.y, tc.y, e),
        R: lerp(fc.R, tc.R, e),
        alpha: lerp(fc.alpha, tc.alpha, e),
        start: arc.start,
        sweep: arc.sweep,
        ticks: lerp(fc.ticks, tc.ticks, e),
        lw: lerp(fc.lw ?? 0, tc.lw ?? 0, e),
        round: Boolean((e < 0.5 ? fc.round : tc.round) || (fc.round && tc.round)),
      };
      paintCollarSnap(painter, morphedCollar);
    } else if (fromPose.collar) {
      const fc = fromPose.collar;
      const outU = eIO(seg(u, 0, 0.52));
      const sw = fc.sweep * (1 - outU);
      morphedCollar = {
        ...fc,
        sweep: sw,
        start: fc.start + (fc.sweep - sw) * 0.5,
        alpha: fc.alpha * (1 - eO(seg(u, 0.1, 0.54))),
      };
      paintCollarSnap(painter, morphedCollar);
    } else if (toPose.collar) {
      const tc = toPose.collar;
      const inU = eIO(seg(u, 0.16, 0.9));
      const sw = tc.sweep * inU;
      morphedCollar = {
        ...tc,
        sweep: sw,
        start: tc.start + (tc.sweep - sw) * 0.5,
        alpha: tc.alpha * eO(seg(u, 0.14, 0.8)),
      };
      paintCollarSnap(painter, morphedCollar);
    }

    // 6. Engine / Zig core ring (Technical overview) gliding & blooming smoothly.
    let morphedEngine: EngineSnap | null = null;
    if (fromPose.engine && toPose.engine) {
      const fe = fromPose.engine;
      const te = toPose.engine;
      const arc = lerpArc(fe.start, fe.sweep, te.start, te.sweep, e);
      morphedEngine = {
        x: lerp(fe.x, te.x, e),
        y: lerp(fe.y, te.y, e),
        R: lerp(fe.R, te.R, e),
        alpha: lerp(fe.alpha, te.alpha, e),
        start: arc.start,
        sweep: arc.sweep,
        dbl: lerp(fe.dbl, te.dbl, e),
        handAlpha: lerp(fe.handAlpha, te.handAlpha, e),
        handAngle: te.handAngle,
        lw: lerp(fe.lw ?? 0, te.lw ?? 0, e),
        round: Boolean((e < 0.5 ? fe.round : te.round) || (fe.round && te.round)),
        color: fe.color || te.color ? mix(fe.color ?? pal.ink, te.color ?? pal.ink, e) : null,
      };
      paintEngineSnap(painter, morphedEngine);
    } else if (fromPose.engine) {
      const fe = fromPose.engine;
      const outA = 1 - eO(seg(u, 0, 0.48));
      morphedEngine = { ...fe, R: fe.R * lerp(0.65, 1, outA), alpha: fe.alpha * outA, handAlpha: fe.handAlpha * outA };
      paintEngineSnap(painter, morphedEngine);
    } else if (toPose.engine) {
      const te = toPose.engine;
      const inA = eO(seg(u, 0.2, 0.92));
      morphedEngine = { ...te, R: te.R * lerp(0.65, 1, inA), alpha: te.alpha * inA, handAlpha: te.handAlpha * inA };
      paintEngineSnap(painter, morphedEngine);
    }

    // 7. Incoming scene chrome blooms cleanly onto the arriving rings once geometry settles in.
    const inChromeA = eO(seg(u, 0.44, 0.96));
    tr.lastInChromeA = inChromeA;
    if (inChromeA > 0.004 && inChromeCanvas.width > 0) {
      const c = painter.ctx;
      c.save();
      c.setTransform(1, 0, 0, 1, 0, 0);
      c.globalAlpha = inChromeA;
      c.drawImage(inChromeCanvas, 0, 0, canvas.width, canvas.height);
      c.restore();
    }

    // 8. Amber control bead glides smoothly on top.
    let morphedAmber: { x: number; y: number; r: number; alpha: number } | null = null;
    if (fromPose.amber && toPose.amber) {
      morphedAmber = {
        x: lerp(fromPose.amber.x, toPose.amber.x, e),
        y: lerp(fromPose.amber.y, toPose.amber.y, e),
        r: lerp(fromPose.amber.r, toPose.amber.r, e),
        alpha: lerp(fromPose.amber.alpha, toPose.amber.alpha, e),
      };
    } else if (fromPose.amber) {
      const s = 1 - eO(seg(u, 0, 0.44));
      morphedAmber = { ...fromPose.amber, r: fromPose.amber.r * s, alpha: fromPose.amber.alpha * s };
    } else if (toPose.amber) {
      const s = eO(seg(u, 0.28, 0.88));
      morphedAmber = { ...toPose.amber, r: toPose.amber.r * s, alpha: toPose.amber.alpha * s };
    }
    if (morphedAmber && morphedAmber.alpha > 0.003 && morphedAmber.r > 0.05) {
      painter.fill(pal.accent, morphedAmber.alpha);
      painter.disc(morphedAmber.x, morphedAmber.y, morphedAmber.r);
      painter.ctx.globalAlpha = 1;
    }

    lastMorphedPose = {
      kind: 'film',
      mem: morphedMem,
      extraMems: morphedExtraMems,
      collar: morphedCollar,
      engine: morphedEngine,
      label: toPose.label,
      swarm: morphedPrimarySwarm,
      extraSwarms: morphedExtraSwarms,
      amber: morphedAmber,
      fieldAlpha,
      moats,
    };

    return true;
  };

  const memFromSnap = (m: MemSnap | { x: number; y: number; R: number }, alpha = 1): Mem => ({
    x: m.x,
    y: m.y,
    R: m.R,
    a: 'alpha' in m ? m.alpha : alpha,
    dash: 0,
    dbl: 0,
    ind: 0,
  });

  /** The poster as a journey pose: its agents, its boundary and its control. */
  const posterSnap = (motionT: number, out: JourneySnap) => {
    if (!film.evalPosterPose) return null;
    const meta = film.evalPosterPose(motionT, out.x, out.y);
    out.size.fill(1);
    out.hot.fill(0);
    const m = memFromSnap(meta.mem);
    out.mems = [m, hiddenMem(m), hiddenMem(m), hiddenMem(m), hiddenMem(m)];
    out.ctrl = { x: meta.amber.x, y: meta.amber.y, r: meta.amber.r, a: 1 };
    out.field = 1;
    return meta;
  };

  /** What is on screen now, as a journey pose: the last journey frame, a morph in flight, a film, or the poster. */
  const snapshotNow = (): JourneySnap => {
    const snap = newSnap();
    if (journeyDrawn) {
      snap.x.set(shown.x);
      snap.y.set(shown.y);
      snap.size.set(shown.size);
      snap.hot.set(shown.hot);
      snap.mems = shown.mems.map((m) => ({ ...m }));
      snap.ctrl = { ...shown.ctrl };
      snap.field = shown.field;
      return snap;
    }
    const pose = transition ? (lastMorphedPose ?? transition.fromPose) : last && !last.poster && film.capturePose ? film.capturePose() : null;
    if (pose?.swarm) {
      snap.x.set(pose.swarm.x);
      snap.y.set(pose.swarm.y);
      snap.size.set(pose.swarm.size);
      const m = pose.mem ? memFromSnap(pose.mem) : memFromSnap({ x: 720, y: 452, R: 278 }, 0);
      snap.mems = [m, hiddenMem(m), hiddenMem(m), hiddenMem(m), hiddenMem(m)];
      snap.ctrl = pose.amber ? { x: pose.amber.x, y: pose.amber.y, r: pose.amber.r, a: pose.amber.alpha } : { x: m.x, y: m.y, r: 0, a: 0 };
      snap.field = pose.fieldAlpha;
      return snap;
    }
    posterSnap(last?.motionT ?? 0, snap);
    return snap;
  };

  const journeyIn = (m: JourneyMorph | null, u: number) => (m ? seg(u, 0.42, 1) : 1);

  /** The poster's own primitives and name, drawn for the poster state at alpha a around the current geometry. */
  const paintPosterLayer = (motionT: number, f: JourneyFrame, a: number, dir: 'in' | 'out', labelText: string, labelYOff: number) => {
    if (a <= 0.004 || !film.drawPosterChrome) return;
    const g = f.mems[0];
    film.drawPosterChrome(painter, motionT, { progress: a, dir, geo: { x: g.x, y: g.y, R: g.R }, amber: f.ctrl, controlFocus: 0 });
    painter.text(labelText, g.x, g.y - g.R + labelYOff, { align: 'center', color: pal.muted, alpha: a });
  };

  /** One frame of the explorer: the target state, or the morph from what was on screen towards it. */
  const drawJourney = (motionT: number): boolean => {
    if (!film.evalPosterPose || !film.drawPosterChrome) return false;
    // Lines and points keep their on-screen weight however small the stage is drawn.
    painter.begin(pal, k, journeyScale);
    journey.setView(motionT, journeyScale, reduced);
    const m = journeyMorph;
    const u = m ? (m.dur <= 0 ? 1 : clamp((nowSec() - m.startSec) / m.dur)) : 1;
    const e = eIO(u);
    const meta = posterSnap(motionT, live)!;

    // the target, live
    const crossing = Boolean(m && ((m.fromState === 1 && m.toState === 2) || (m.fromState === 2 && m.toState === 1)));
    const target = journeyTarget;
    let tf: JourneyFrame;
    if (target === 0) {
      tf = live;
    } else {
      // the shift's items sit inside in state 1 and outside in state 2; crossing between the two, they move with the morph
      const v = crossing && m ? (m.toState === 2 ? e : 1 - e) : target === 2 ? 1 : 0;
      const prim = m && crossing ? lerpMem(m.from.mems[0], m.toState === 2 ? JOURNEY_A2 : JOURNEY_A1, e) : target === 2 ? JOURNEY_A2 : JOURNEY_A1;
      journey.setShift(v, prim);
      tf = journey.compose(target, meta.seeds);
    }

    // the frame on screen: from the snapshot towards the live target
    const cur = shown;
    for (let i = 0; i < NP; i++) {
      cur.x[i] = m ? lerp(m.from.x[i], tf.x[i], e) : tf.x[i];
      cur.y[i] = m ? lerp(m.from.y[i], tf.y[i], e) : tf.y[i];
      cur.size[i] = m ? lerp(m.from.size[i], tf.size[i], e) : tf.size[i];
      cur.hot[i] = tf.hot[i] * (m ? e : 1);
    }
    cur.mems = tf.mems.map((tm, j) => (m && m.from.mems[j] ? lerpMem(m.from.mems[j], tm, e) : { ...tm }));
    cur.ctrl = m
      ? {
          x: lerp(m.from.ctrl.x, tf.ctrl.x, e),
          y: lerp(m.from.ctrl.y, tf.ctrl.y, e),
          r: lerp(m.from.ctrl.r, tf.ctrl.r, e),
          a: lerp(m.from.ctrl.a, tf.ctrl.a, e),
        }
      : { ...tf.ctrl };
    cur.field = m ? lerp(m.from.field, tf.field, e) : tf.field;
    const f: JourneyFrame = cur;

    const moats = f.mems
      .filter((mm) => mm.a > 0.05)
      .map((mm, j) => ({ x: mm.x, y: mm.y, r: j === 0 && target === 0 ? lerp(mm.R + 26, meta.primaryMoatR, e) : mm.R + 26, a: clamp(mm.a) }));
    paintFieldWithMoats(painter, field, cur.field, moats);

    // plaques: the outgoing state's leave first, the target's arrive once the shapes have nearly settled
    const inA = journeyIn(m, u);
    const outA = m ? m.fromA * (1 - seg(u, 0, 0.32)) : 0;
    const labelText = meta.label.text;
    const labelYOff = meta.label.yOff;
    if (crossing) journey.paintUnder(painter, f, 2, 1);
    else {
      if (m && m.fromState > 0) journey.paintUnder(painter, f, m.fromState, outA);
      if (target > 0) journey.paintUnder(painter, f, target, inA);
    }
    if (m && m.fromState === 0) paintPosterLayer(motionT, f, outA, 'out', labelText, labelYOff);
    if (target === 0) paintPosterLayer(motionT, f, inA, 'in', labelText, labelYOff);

    paintSwarmDots(painter, cur.x, cur.y, meta.seeds.sn, cur.size, 1, 0);
    // agents caught in a fault, before the rewind
    const c = painter.ctx;
    c.beginPath();
    let hot = 0;
    for (let i = 0; i < NP; i++) {
      if (cur.hot[i] < 0.05 || cur.size[i] < 0.05) continue;
      const r = painter.PR * meta.seeds.sn[i] * cur.size[i] * 1.15;
      c.moveTo(cur.x[i] + r, cur.y[i]);
      c.arc(cur.x[i], cur.y[i], r, 0, TAU);
      hot = Math.max(hot, cur.hot[i]);
    }
    if (hot > 0) {
      c.globalAlpha = clamp(hot);
      c.fillStyle = css(pal.bad);
      c.fill();
      c.globalAlpha = 1;
    }

    journey.paintMems(painter, f.mems);
    if (crossing) journey.paintOver(painter, f, 2, 1);
    else {
      if (m && m.fromState > 0) journey.paintOver(painter, f, m.fromState, outA);
      if (target > 0) journey.paintOver(painter, f, target, inA);
    }

    if (f.ctrl.a > 0.004 && f.ctrl.r > 0.05) {
      painter.fill(pal.accent, f.ctrl.a);
      painter.disc(f.ctrl.x, f.ctrl.y, f.ctrl.r);
      painter.ctx.globalAlpha = 1;
    }
    journeyDrawn = true;
    if (m && u >= 1) journeyMorph = null;
    return true;
  };

  const trProgress = (tr: ActiveTransition) => (tr.dur <= 0 ? 1 : clamp((nowSec() - tr.startSec) / tr.dur));

  const paint = () => {
    if (!last || disposed) return;
    sizeBacking();
    if (fieldDirty) {
      buildField(field, k, pal);
      fieldDirty = false;
    }
    painter.begin(pal, k, viewScale);

    if (transition && !options.exportMode && !reduced) {
      const u = trProgress(transition);
      if (u < 1) {
        if (transition.kind === 'poster-morph' && last.poster) {
          const activePtr = stepPointer(last.motionT);
          if (drawPosterMorph(transition, u, last.motionT, activePtr)) return;
        } else if (transition.kind === 'launch' && !last.poster) {
          if (drawLaunchMorph(transition, u, last.t, last.motionT)) return;
        } else if (transition.kind === 'seek-morph' && !last.poster) {
          if (drawSeekMorph(transition, u, last.t, last.motionT)) return;
        } else if (transition.kind === 'film-dissolve' && !last.poster) {
          film.draw(painter, last.t, field, last.motionT);
          if (transition.hasSnap && snapCanvas.width > 0) {
            const c = painter.ctx;
            c.save();
            c.setTransform(1, 0, 0, 1, 0, 0);
            c.globalAlpha = 1 - eO(u);
            c.drawImage(snapCanvas, 0, 0, canvas.width, canvas.height);
            c.restore();
          }
          return;
        }
      }
      transition = null;
      lastMorphedPose = null;
    }

    if (last.poster) {
      if (!options.exportMode && (journeyTarget > 0 || journeyMorph) && drawJourney(last.motionT)) return;
      journeyDrawn = false;
      film.drawPoster(painter, last.motionT, field, stepPointer(last.motionT), pointerState);
    } else {
      journeyDrawn = false;
      film.draw(painter, last.t, field, last.motionT);
    }
  };

  // Labels drawn before the faces arrive would use a fallback; draw again once they are in.
  const ready: Promise<void> =
    typeof document.fonts?.load === 'function'
      ? Promise.all(FACES.map((f) => document.fonts.load(f).catch(() => [])))
          .then(() => document.fonts.ready)
          .then(() => {
            paint();
          })
      : Promise.resolve();

  return {
    ready,
    renderAt(t: number, motionT?: number) {
      if (transition && transition.kind === 'poster-morph') {
        transition = null;
        lastMorphedPose = null;
      }
      if (!transition) resetPointer();
      last = { poster: false, t, motionT: motionT ?? t };
      paint();
    },
    renderPoster(motionT: number) {
      if (transition && transition.kind !== 'poster-morph') {
        transition = null;
        lastMorphedPose = null;
      }
      last = { poster: true, t: motionT, motionT };
      paint();
    },
    swapSculpture(next: SculptureFilm, opts: { showPoster: boolean; t: number; motionT: number; transitionDur: number }) {
      const prevFilm = film;
      const prevPose = currentPose();
      const canAnimate = !options.exportMode && !reduced && opts.transitionDur > 0 && Boolean(prevPose);
      const hasSnap = canAnimate && (!opts.showPoster || prevPose?.kind === 'film') ? captureSnap() : false;

      next.setCalm(reduced);
      film = next;
      transition = null;
      lastMorphedPose = null;

      if (canAnimate && prevPose) {
        if (opts.showPoster && next.evalPosterPose && next.drawPosterChrome) {
          let pair: Int16Array | null = null;
          let fromBaseX: Float32Array | null = null;
          let fromBaseY: Float32Array | null = null;
          if (prevPose.swarm) {
            next.evalPosterPose(opts.motionT, toX, toY);
            const targets: Pt[] = new Array(NP);
            for (let i = 0; i < NP; i++) targets[i] = { x: toX[i], y: toY[i] };
            pair = assignByX(prevPose.swarm.x, prevPose.swarm.y, targets);
            // prevPose.swarm already bakes in any live pointer offsets at u = 0; clear offsets so we never double-apply.
            pointerState.clearOffsets();
            if (prevPose.kind === 'poster' && prevFilm.evalPosterPose) {
              fromBaseX = new Float32Array(NP);
              fromBaseY = new Float32Array(NP);
              prevFilm.evalPosterPose(opts.motionT, fromBaseX, fromBaseY);
            }
          } else {
            pointerState.reset();
          }
          transition = {
            kind: 'poster-morph',
            startSec: nowSec(),
            dur: opts.transitionDur,
            fromFilm: prevFilm,
            fromPose: prevPose,
            pair,
            extraPairs: [],
            fromBaseX,
            fromBaseY,
            hasSnap,
            lastInChromeA: 0,
          };
        } else if (!opts.showPoster && hasSnap) {
          resetPointer();
          transition = {
            kind: 'film-dissolve',
            startSec: nowSec(),
            dur: opts.transitionDur,
            fromFilm: prevFilm,
            fromPose: prevPose,
            pair: null,
            extraPairs: [],
            fromBaseX: null,
            fromBaseY: null,
            hasSnap: true,
            lastInChromeA: 0,
          };
        }
      } else {
        if (!opts.showPoster) resetPointer();
      }

      last = { poster: opts.showPoster, t: opts.t, motionT: opts.motionT };
      paint();
    },
    launchFromPoster(t: number, motionT: number, transitionDur: number) {
      const prevPose = currentPose();
      const canAnimate =
        !options.exportMode &&
        !reduced &&
        transitionDur > 0 &&
        Boolean(prevPose) &&
        Boolean(film.evalLaunchTarget) &&
        Boolean(film.drawPosterChrome);

      if (canAnimate && prevPose && film.evalLaunchTarget) {
        film.setLaunchedFromPoster?.(true);
        let pair: Int16Array | null = null;
        if (prevPose.swarm) {
          film.evalLaunchTarget(t, motionT, toX, toY);
          const targets: Pt[] = new Array(NP);
          for (let i = 0; i < NP; i++) targets[i] = { x: toX[i], y: toY[i] };
          pair = assignByX(prevPose.swarm.x, prevPose.swarm.y, targets);
        }
        resetPointer();
        transition = {
          kind: 'launch',
          startSec: nowSec(),
          dur: transitionDur,
          fromFilm: film,
          fromPose: prevPose,
          pair,
          extraPairs: [],
          fromBaseX: null,
          fromBaseY: null,
          hasSnap: false,
          lastInChromeA: 0,
        };
      } else {
        film.setLaunchedFromPoster?.(false);
        resetPointer();
        transition = null;
        lastMorphedPose = null;
      }
      last = { poster: false, t, motionT };
      paint();
    },
    seekTo(t: number, motionT: number, transitionDur: number) {
      const prevPose = currentPose();
      const prevLast = last;
      const prevTr = transition;
      const canAnimate =
        !options.exportMode &&
        !reduced &&
        transitionDur > 0 &&
        Boolean(prevPose) &&
        Boolean(film.capturePose) &&
        Boolean(outChromePainter) &&
        Boolean(inChromePainter) &&
        Boolean(outChromeCtx);

      film.setLaunchedFromPoster?.(false);
      resetPointer();

      if (canAnimate && prevPose && film.capturePose && outChromePainter && inChromePainter && outChromeCtx) {
        ensureChromeBacking();

        // Capture pure outgoing chrome (zero hero membranes/swarms/beads -> zero double-vision).
        if (prevTr && prevTr.kind === 'seek-morph' && inChromeCanvas.width > 0) {
          const prevInA = prevTr.lastInChromeA;
          outChromeCtx.setTransform(1, 0, 0, 1, 0, 0);
          outChromeCtx.clearRect(0, 0, outChromeCanvas.width, outChromeCanvas.height);
          if (prevInA > 0.02) {
            outChromeCtx.globalAlpha = prevInA;
            outChromeCtx.drawImage(inChromeCanvas, 0, 0);
            outChromeCtx.globalAlpha = 1;
          }
        } else if (prevPose.kind === 'poster' && film.drawPosterChrome && prevPose.mem) {
          outChromePainter.begin(pal, k, viewScale);
          film.drawPosterChrome(outChromePainter, prevLast?.motionT ?? motionT, {
            progress: 1,
            dir: 'out',
            geo: prevPose.mem,
            amber: prevPose.amber ?? { x: prevPose.mem.x + prevPose.mem.R + 140, y: prevPose.mem.y },
            controlFocus: 0,
            skipCollar: true,
          });
        } else if (prevLast && !prevLast.poster) {
          outChromePainter.begin(pal, k, viewScale);
          film.draw(outChromePainter, prevLast.t, null, prevLast.motionT, { skipHero: true });
        } else {
          outChromeCtx.setTransform(1, 0, 0, 1, 0, 0);
          outChromeCtx.clearRect(0, 0, outChromeCanvas.width, outChromeCanvas.height);
        }

        // Compose target pose once to compute crisp 1-to-1 particle pairings.
        inChromePainter.begin(pal, k, viewScale);
        film.draw(inChromePainter, t, null, motionT, { skipHero: true });
        const toPose = film.capturePose();

        const pair = prevPose.swarm && toPose.swarm ? pairSwarms(prevPose.swarm, toPose.swarm) : null;
        const extraPairs: Array<Int16Array | null> = [];
        for (let j = 0; j < 2; j++) {
          const fa = prevPose.extraSwarms?.[j] ?? null;
          const tb = toPose.extraSwarms?.[j] ?? null;
          extraPairs.push(fa && tb ? pairSwarms(fa, tb) : null);
        }

        transition = {
          kind: 'seek-morph',
          startSec: nowSec(),
          dur: transitionDur,
          fromFilm: film,
          fromPose: prevPose,
          pair,
          extraPairs,
          fromBaseX: null,
          fromBaseY: null,
          hasSnap: false,
          lastInChromeA: 0,
        };
      } else {
        transition = null;
        lastMorphedPose = null;
      }

      last = { poster: false, t, motionT };
      paint();
    },
    cancelTransition() {
      transition = null;
      lastMorphedPose = null;
    },
    clearLaunchContinuity() {
      film.setLaunchedFromPoster?.(false);
      if (transition && transition.kind === 'launch') {
        transition = null;
        lastMorphedPose = null;
      }
    },
    isTransitioning() {
      if (!transition) return false;
      if (trProgress(transition) >= 1) return false;
      return true;
    },
    setPointer(pt: { x: number; y: number } | null) {
      if (pt) {
        const jumpDist = Math.hypot(pt.x - ptr.x, pt.y - ptr.y);
        if (!wasRawInside && (ptr.presence < 0.14 || jumpDist > 200)) {
          ptr.x = pt.x;
          ptr.y = pt.y;
          ptr.vx = 0;
          ptr.vy = 0;
          ptr.presence = Math.min(ptr.presence, 0.02);
        }
        wasRawInside = true;
        rawPtr = { x: pt.x, y: pt.y };
      } else {
        wasRawInside = false;
        rawPtr = null;
      }
    },
    setTheme(mode: ThemeMode) {
      pal = readPalette(mode);
      fieldDirty = true;
      paint();
    },
    setReducedMotion(nextReduced: boolean) {
      reduced = nextReduced;
      film.setCalm(nextReduced);
      if (nextReduced) {
        transition = null;
        lastMorphedPose = null;
        resetPointer();
      }
      paint();
    },
    setJourney(target: number, scale: number) {
      if (Number.isFinite(scale) && scale > 0) journeyScale = scale;
      const next = Number.isFinite(target) ? clamp(Math.round(target), 0, JOURNEY_LAST) : 0;
      if (next === journeyTarget) return;
      const m = journeyMorph;
      const u = m ? (m.dur <= 0 ? 1 : clamp((nowSec() - m.startSec) / m.dur)) : 1;
      const from = snapshotNow();
      // a film morph in flight hands over to this one, from where it is
      if (transition) {
        transition = null;
        lastMorphedPose = null;
      }
      journeyMorph = {
        from,
        fromState: journeyTarget,
        fromA: journeyIn(m, u),
        toState: next,
        startSec: nowSec(),
        dur: options.exportMode || reduced ? 0 : 0.48,
      };
      journeyTarget = next;
      resetPointer();
    },
    setJourneyExtension(k: number | null) {
      journey.setExtFocus(k);
    },
    setViewScale(scale: number) {
      const next = Number.isFinite(scale) && scale > 0 ? scale : 1;
      if (next === viewScale) return;
      viewScale = next;
      paint();
    },
    dispose() {
      disposed = true;
      transition = null;
      lastMorphedPose = null;
      canvas.width = 0;
      canvas.height = 0;
      field.width = 0;
      field.height = 0;
      snapCanvas.width = 0;
      snapCanvas.height = 0;
      outChromeCanvas.width = 0;
      outChromeCanvas.height = 0;
      inChromeCanvas.width = 0;
      inChromeCanvas.height = 0;
      canvas.remove();
    },
  };
}
