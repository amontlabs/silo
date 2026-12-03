import type { StageCanvasController, StageCanvasOptions, StagePointer } from '../types';
import { paintPointerField, reactSwarmToPointer } from './interactive';
import { Flex } from './membrane';
import { DEG, TAU, clamp, click, eI, eIO, eIO5, eO, hash01, lerp, rng, seat, seg, smooth, stepSpring, win, type Pt } from './math';
import { Painter, STAGE_H, STAGE_W, type TextOptions } from './paint';
import { createSculptureStage, type SculptureFilm } from './stage';
import { NP, SwarmClock, assignByX, dotText, evalSwarm, makeSeeds, type Attractor, type DotText, type SwarmFrame, type SwarmSeeds } from './swarm';
import { MARK, arcAngles, css, mix, strokeOf, type RGB } from './tokens';

// =====================================================================================
// Announcement cut: one continuous sculpture for the launch post. Every element is a
// closed-form function of the film time t in [0, 63.21], so playback, scrubbing in either
// direction and frame-by-frame export all show exactly the same picture. Each beat is keyed
// to the narration's timestamps. Focal geometry stays inside x 200..1720 and y 110..910, so
// the scrub bar and captions of a feed player never cover it.
// =====================================================================================

interface Geo {
  x: number;
  y: number;
  R: number;
}
type GeoKey = readonly [t0: number, t1: number, to: Geo];
interface Rect {
  x0: number;
  y0: number;
  x1: number;
  y1: number;
}

const lerpGeo = (a: Geo, b: Geo, u: number): Geo => ({ x: lerp(a.x, b.x, u), y: lerp(a.y, b.y, u), R: lerp(a.R, b.R, u) });

/** Eases from one resting layout to the next inside each key's window and holds in between. */
function track(init: Geo, keys: readonly GeoKey[], t: number): Geo {
  let cur = init;
  for (const [t0, t1, g] of keys) {
    if (t <= t0) return cur;
    if (t < t1) return lerpGeo(cur, g, eIO(seg(t, t0, t1)));
    cur = g;
  }
  return cur;
}

/** Piecewise-linear value through [t, v] keys. */
function curve(keys: readonly (readonly [number, number])[], t: number) {
  if (t <= keys[0][0]) return keys[0][1];
  for (let i = 1; i < keys.length; i++) {
    const [t1, v1] = keys[i];
    if (t < t1) {
      const [t0, v0] = keys[i - 1];
      return lerp(v0, v1, (t - t0) / (t1 - t0));
    }
  }
  return keys[keys.length - 1][1];
}

const polar = (g: Pt, a: number, d: number): Pt => ({ x: g.x + Math.cos(a) * d, y: g.y + Math.sin(a) * d });

/** Labels read on a phone in a feed: a touch larger than the long films use. */
const LBL = 24;
const CMD = 26;

// ---------- layouts each part of the film comes to rest in ----------
const CY = 480;
/** The bare VM. */
const L1: Geo = { x: 820, y: CY, R: 260 };
/** Two peer computers, macOS and Linux, either side of the control. */
const L2A: Geo = { x: 610, y: CY, R: 230 };
const L2B: Geo = { x: 1310, y: CY, R: 230 };
/** One computer at full power inside. */
const L3: Geo = { x: 760, y: CY, R: 275 };
/** The computer at its edge: keys, rules and the record. */
const L4: Geo = { x: 580, y: CY, R: 240 };
/** The computer that rewinds and forks. */
const L6: Geo = { x: 960, y: 470, R: 235 };
const FORK: readonly Geo[] = [
  { x: 960, y: CY, R: 160 },
  { x: 480, y: CY, R: 160 },
  { x: 1440, y: CY, R: 160 },
];
/** The primary computer at rest in the closing argument, and the two extension computers beside it. */
const MAIN: Geo = { x: 620, y: CY, R: 215 };
const EXT: readonly Geo[] = [
  { x: 1090, y: 350, R: 84 },
  { x: 1090, y: 610, R: 84 },
];
/** The small isolated computer a returning reply is checked in, outside the boundary. */
const CHK: Geo = { x: 905, y: 205, R: 68 };
const MC: Pt = { x: 960, y: 425 };
/** Inner radius of the mark the film closes on: arcs at 3k, 2k and k. */
const K_MARK = 40;
const POSTER: Geo = { x: 740, y: 470, R: 270 };

/** Distance from the boundary to the detent where the control rests outside. */
const DETENT = 120;
const MAIN_OFF = 110;
const AMBER_R = 7.5;

const FORK0 = 49.83;
const MERGE0 = 51.88;
const MERGE1 = 52.88;
const GLIDE0 = 57.48;
const GLIDE1 = 58.48;

const A_KEYS: readonly GeoKey[] = [
  [19.1, 20.3, L2A],
  [25.0, 26.2, L3],
  [31.08, 32.18, L4],
  [47.54, 48.28, L6],
  [FORK0, FORK0 + 1, FORK[0]],
  [52.48, 53.68, MAIN],
];

// ---------- 0 · hook ----------
const CLOUD_R = 185;
const CLOUD_STRETCH = 1.16;
const FRONT = CLOUD_R * CLOUD_STRETCH * 0.92;
// The swarm advances, is stopped at each prompt, moves on once someone answers (faster each
// time), walks through the prompt nobody reads any more, over the instructions, to the classifier.
const CLOUD_X: readonly (readonly [number, number])[] = [
  [0, 442],
  [0.55, 486],
  [0.72, 493],
  [1.5, 496],
  [1.66, 524],
  [1.9, 534],
  [2.42, 536],
  [2.56, 562],
  [2.9, 573],
  [3.22, 575],
  [3.36, 600],
  [3.6, 612],
  [3.8, 618],
  [4.4, 664],
  [5.0, 694],
  [7.2, 798],
  [9.1, 815],
  [10.9, 820],
];
const cloudX = (t: number) => curve(CLOUD_X, t);
const GATES = [
  { drop: 0.7, lift: 1.5 },
  { drop: 1.9, lift: 2.42 },
  { drop: 2.9, lift: 3.22 },
].map((g) => ({ ...g, x: cloudX(g.drop + 0.16) + FRONT }));
const GATE_TOP = CY - 245;
const GATE_BOT = CY + 245;
/** The fourth prompt: nobody reads it any more, and it dissolves as the agents walk through. */
const OFF_DROP = 3.6;
const OFF_X = cloudX(OFF_DROP + 0.16) + FRONT;
const INSTR_X = 925;
// The classifier: a dashed gate in front of the swarm, with the model behind it as a lens.
const CLS_X = 1060;
const CLS_Y0 = CY - 200;
const CLS_Y1 = CY + 200;
const CLS_DASH = 14;
const CLS_GAP = 12;
/** Height (from CY) of the centre of the gap the crafted cluster slips through. */
const SLIP_Y = CLS_Y0 - CY + 7 * (CLS_DASH + CLS_GAP) + CLS_DASH + CLS_GAP / 2;
/** Ordinary probes: each picks a band of agents by rank and runs at a dash of the gate. */
const PROBES = [
  { t: 7.55, y: -96, lo: 0.4, hi: 0.445 },
  { t: 8.0, y: 82, lo: 0.445, hi: 0.49 },
];
const PROBE_HIT = 0.28;
/** When the crafted cluster forms, and how many agents it takes from the front of the swarm. */
const SLIP = { t0: 8.2, n: 12 };
// Hooks: settings.json inside the agents' reach, the key beside it.
const KEY0: Pt = { x: 95, y: 50 };
const SURGE_END: Pt = { x: -30, y: -160 };
const KEY_REST: Pt = { x: 90, y: 72 };
const RULE_Y = -78;
const RULE_HALF = 150;
const KEY_T = 9.35;
const SURGE_U0 = 10.05;
const SURGE_U1 = 10.5;
const FRACTURE = 10.28;
// The bare VM and what it leaves open.
const BOUND0 = 10.95;
const BOUND1 = 12.0;
const TOUCH = [12.6, 13.15];
const UA = -32 * DEG;
const U_END = 300;
const PKT_T = [13.8, 14.02, 14.24, 14.46];
/** The agents' own claim, spelled with their points, above the key. */
const CLAIM0_DY = -70;
const CLAIM0_T = 14.8;
const CLAIM_REL0 = 16.7;
const CLAIM_REL1 = 17.2;

// ---------- 1 · flip ----------
const PUSH0 = 16.8;
const PUSH1 = 17.4;
const POP = 17.62;
const SEATED = 18.35;
const L2B_T0 = 19.5;
const L2B_T1 = 25.6;
/** Linux: four services and their links. */
const DIA_N: readonly Pt[] = [
  { x: 0, y: -72 },
  { x: 72, y: 0 },
  { x: 0, y: 72 },
  { x: -72, y: 0 },
];
const DIA_E: readonly (readonly [number, number])[] = [
  [0, 1],
  [1, 2],
  [2, 3],
  [3, 0],
  [1, 3],
];
const DIA_CLEAR = 104;
const T_DIA = 21.2;
/** macOS: the agent's own screen. */
const SCR: Rect = { x0: -112, y0: -72, x1: 112, y1: 64 };
const BTN: Rect = { x0: 24, y0: 18, x1: 84, y1: 44 };
const T_SCR = 22.45;
const T_PRESS = 24.0;
const T_TYPE = 26.4;
const SURGES = [27.5, 28.4, 29.3];

// ---------- 2 · edge ----------
/** The two services: one allowed, one blocked. */
const RA = [-26 * DEG, 22 * DEG];
const DEND = 620;
const ROUTE_T = [31.43, 38.23];
const EDGE_OUT0 = 41.83;
const EDGE_OUT1 = 42.38;
const ST_X0 = 60;
const ST_T0 = 38.88;
const ST_V = 340;
const ST_SP = 8;
const ST_N = 30;
const ST_HIT = ST_T0 + (L4.R - 2 - ST_X0) / ST_V;
const CHK_T0 = 39.73;
const CHK_T1 = 42.38;
const CHK_N = 30;

// ---------- 2 · record ----------
const SPINE_X = 1220;
const SPINE_Y0 = 250;
const SPINE_Y1 = 700;
const ROWS = [360, 392, 424];
const RECEIPT_TOP = 330;
const RECEIPT_W = 320;
interface RecEvent {
  t: number;
  y: number;
  len: number;
  label: string | null;
}
const REC_EVENTS: readonly RecEvent[] = (() => {
  const r = rng(23);
  const out: RecEvent[] = [];
  let t = 42.68;
  while (t < 44.83) {
    // Unlabelled crossings land above and below the receipt, clear of the control's rail.
    const up = r() < 0.3;
    const y = up ? 264 + Math.round(r() * 3) * 12 : 528 + Math.round(r() * 13) * 12;
    out.push({ t, y, len: 10 + r() * 14, label: null });
    t += 0.15 + r() * 0.12;
  }
  const named: readonly (readonly [number, string, number])[] = [
    [42.98, 'src/auth.ts', ROWS[0]],
    [43.73, 'api.anthropic.com', ROWS[1]],
    [44.48, 'ci.yml', ROWS[2]],
  ];
  for (const [lt, label, y] of named) out.push({ t: lt, y, len: 28, label });
  return out.sort((a, b) => a.t - b.t);
})();
const ECHO_DY = -80;
const ECHO0 = 45.43;

// ---------- 3 · scale ----------
const CKA = [-126 * DEG, -90 * DEG, -54 * DEG];
const CKT = [47.83, 48.18, 48.53];
const FAULT0 = 48.73;
const RW0 = 49.08;
const RW1 = 49.68;
const FAULT_P: Pt = { x: 60, y: 50 };
const STEM: Pt = { x: L6.x, y: L6.y - L6.R - 24 };
const DIV = [0, 1.7, -1.3];
const PH = [0, 2.6, -2.6];
const EXT_T = [53.78, 54.33];
const EXT_N = 60;
const MINI_T = [54.48, 54.68];
const MINI_A = [-45 * DEG, 45 * DEG];
const XSPINE_X = 1390;
const XSPINE_Y0 = 252;
const XSPINE_Y1 = 708;
const READ_T = [54.83, 55.03, 55.28];
const AUTH_T = 55.63;
// The fold: main computer and both extension boundaries become the three arcs of the mark.
const SLOT_T = 57.53;
const OPEN0 = 58.33;
const OPEN1 = 58.98;
const STROKE0 = 58.83;
const STROKE1 = 59.48;
const SWARM_END = 59.53;
const ROT_SIGN = [1, -1, 1]; // neighbouring rings turn opposite ways as they settle, like gears
const markRot = (t: number) => 18 * DEG * (1 - eIO(seg(t, 58.23, 59.33)));

// ---------- the agents' energy over the film ----------
const ENERGY: readonly (readonly [number, number])[] = [
  [0, 0.75],
  [0.3, 1.0],
  [3.6, 1.0],
  [3.85, 1.35],
  [4.6, 1.3],
  [5.2, 1.0],
  [7.4, 1.0],
  [7.6, 1.25],
  [9.0, 1.25],
  [9.5, 1.0],
  [9.75, 1.65],
  [10.6, 1.65],
  [11.3, 1.0],
  [12.2, 0.95],
  [12.4, 1.15],
  [13.6, 1.15],
  [14.0, 1.0],
  [16.7, 1.0],
  [17.5, 1.1],
  [17.7, 1.55],
  [18.5, 1.45],
  [19.2, 1.0],
  [20.5, 0.85],
  [27.3, 0.85],
  [27.55, 1.9],
  [29.8, 1.9],
  [30.4, 1.0],
  [31.88, 0.85],
  [48.68, 0.85],
  [48.88, 1.3],
  [49.03, 1.3],
  [49.68, 0.9],
  [51.88, 0.9],
  [52.48, 0.8],
  [57.28, 0.8],
  [58.28, 0.4],
  [59.48, 0.15],
  [65, 0.15],
];
const energy = (t: number) => curve(ENERGY, t);

/** Film time as the fault sees it: running backwards through the rewind, then switched off. */
const faultTime = (t: number) => (t < RW0 ? t : t < RW1 ? lerp(RW0, CKT[1], eIO5(seg(t, RW0, RW1))) : -1);

interface Amber {
  x: number;
  y: number;
  r: number;
  a: number;
}

class SwarmBuf {
  readonly x = new Float32Array(NP);
  readonly y = new Float32Array(NP);
  readonly size = new Float32Array(NP);
  readonly col = new Uint8Array(NP); // 0 ink, 1 fault, 2 accent
  on = false;
  alpha = 1;
  /** 0 keeps each agent's own size; 1 makes every point the same size (a clean dot matrix). */
  uniform = 0;
  seeds!: SwarmSeeds;
  frame!: SwarmFrame;
}

class MemBuf {
  on = false;
  x = 0;
  y = 0;
  R = 0;
  alpha = 1;
  start = 0;
  sweep = TAU;
  readonly flex = new Flex();
  offK = 1;
  color: RGB | null = null;
  lw = 0;
  round = false;
  union = false;
  moat = true;
  set(g: Geo) {
    this.x = g.x;
    this.y = g.y;
    this.R = g.R;
    return this;
  }
}

export interface AnnouncementOptions {
  exportMode: boolean;
}

export class AnnouncementSculpture implements SculptureFilm {
  private readonly seedsA = makeSeeds(7);
  private readonly seedsB = makeSeeds(29);
  private readonly seedsC = makeSeeds(53);
  private readonly clock = new SwarmClock(energy, 65);
  private readonly claim0 = dotText('148 / 148', 9, NP);
  private readonly echo = dotText('148 / 148', 8, NP);
  private readonly sw = [new SwarmBuf(), new SwarmBuf(), new SwarmBuf()];
  private readonly mem = [new MemBuf(), new MemBuf(), new MemBuf()];
  private readonly amber: Amber = { x: 0, y: 0, r: AMBER_R, a: 0 };
  private readonly tmpX = new Float32Array(NP);
  private readonly tmpY = new Float32Array(NP);
  private readonly stream: Int16Array;
  private readonly sepT: number[];
  private calm = 1;
  private claimAssign: Int16Array | null = null;
  private echoAssign: Int16Array | null = null;
  private faultDist: Float32Array | null = null;
  private slots: Float32Array[] | null = null;
  private slipMask: Uint8Array | null = null;
  private field = 0;
  private echoForm = 0;
  private surge: (Pt & { w: number }) | null = null;
  private lean: { dx: number; dy: number; w: number } | null = null;
  private pal: { ink: RGB; accent: RGB } | null = null;

  constructor(private readonly options: AnnouncementOptions) {
    // The blocked upload: agents picked by rank, queued in rank order.
    const byRank = Array.from({ length: NP }, (_, i) => i).sort((a, b) => this.seedsA.rank[a] - this.seedsA.rank[b]);
    this.stream = Int16Array.from(byRank.slice(180, 180 + ST_N));
    // When each fork pinches off from the centre copy: the moment their boundaries stop touching.
    this.sepT = [0, 1, 2].map((o) => {
      if (o === 0) return Infinity;
      for (let t = FORK0; t < FORK0 + 2; t += 1 / 240) {
        const a = this.forkGeo(0, t);
        const b = this.forkGeo(o, t);
        if (Math.hypot(a.x - b.x, a.y - b.y) >= a.R + b.R) return t;
      }
      return Infinity;
    });
  }

  setCalm(reduced: boolean) {
    const next = reduced ? 0.6 : 1;
    if (next === this.calm) return;
    this.calm = next;
    this.claimAssign = null;
    this.echoAssign = null;
    this.faultDist = null;
    this.slots = null;
    this.slipMask = null;
  }

  // ---------- clocks ----------
  private phi(t: number) {
    const c = this.clock;
    let p: number;
    if (t < RW0) p = c.at(t);
    else if (t < RW1) p = lerp(c.at(RW0), c.at(CKT[1]), eIO5(seg(t, RW0, RW1)));
    else p = c.at(CKT[1]) + c.at(t) - c.at(RW1);
    return p * this.calm;
  }

  private flow(t: number) {
    return (0.04 + 0.028 * energy(t)) * (this.calm < 1 ? 0.6 : 1);
  }

  // ---------- layouts ----------
  private geoA(t: number): Geo {
    const g = track(L1, A_KEYS, t);
    const em = eIO(seg(t, GLIDE0, GLIDE1));
    return em > 0 ? lerpGeo(g, { x: MC.x, y: MC.y, R: 3 * K_MARK }, em) : g;
  }

  /** Where each fork sits: the centre copy is the original computer; the others fold back into it. */
  private forkGeo(o: number, t: number): Geo {
    if (o === 0) return this.geoA(t);
    const base = track(L6, [[FORK0, FORK0 + 1, FORK[0]]], t);
    const g = lerpGeo(base, FORK[o], eIO(seg(t, FORK0 + 0.15, FORK0 + 1.35)));
    const mg = eIO(seg(t, MERGE0, MERGE1));
    return mg > 0 ? lerpGeo(g, this.geoA(t), mg) : g;
  }

  /** Each extension computer, until it glides into its arc of the mark. */
  private extGeo(j: number, t: number): Geo {
    const em = eIO(seg(t, GLIDE0, GLIDE1));
    return em > 0 ? lerpGeo(EXT[j], { x: MC.x, y: MC.y, R: (2 - j) * K_MARK }, em) : EXT[j];
  }

  /** The boundary each membrane follows in the closing fold. */
  private memGeo(o: number, t: number): Geo {
    return o === 0 ? this.geoA(t) : this.extGeo(o - 1, t);
  }

  private gate(g: Geo, j: number, extra = 0): Pt {
    return polar(g, RA[j], g.R + extra);
  }

  /** Swarm geometry of the first computer, including the loose cloud before any boundary exists. */
  private frameA(t: number): SwarmFrame {
    const flow = this.flow(t);
    const phi = this.phi(t);
    const g = this.geoA(t);
    if (t >= BOUND1) return { cx: g.x, cy: g.y, R: g.R, phi, phase: 0, flow, lim: 0.965, band: 0.075, stretch: 1 };
    const u = eIO(seg(t, BOUND0, BOUND1));
    return {
      cx: lerp(cloudX(t), g.x, u),
      cy: lerp(CY, g.y, u),
      R: lerp(CLOUD_R, g.R, u),
      phi,
      phase: 0,
      flow,
      lim: lerp(1.12, 0.965, u),
      band: lerp(0.34, 0.075, u),
      stretch: lerp(CLOUD_STRETCH, 1, u),
    };
  }

  private frameFor(o: number, t: number): SwarmFrame | null {
    if (o === 0) return this.frameA(t);
    const flow = this.flow(t);
    const ring = (g: Geo, boot: number, phiOff: number, phase: number): SwarmFrame => ({
      cx: g.x,
      cy: g.y,
      R: g.R * lerp(0.3, 1, boot),
      phi: this.phi(t) + phiOff,
      phase,
      flow,
      lim: 0.965,
      band: 0.075,
      stretch: 1,
    });
    if (o === 1 && t >= L2B_T0 && t < L2B_T1) return ring(L2B, eO(seg(t, 19.7, 20.9)), 3.7, 1.3);
    if (o === 1 && t >= CHK_T0 && t < CHK_T1) return ring(CHK, eO(seg(t, CHK_T0 + 0.1, CHK_T0 + 0.95)), 5.1, 2.2);
    if (t >= FORK0 && t < MERGE1) {
      const g = this.forkGeo(o, t);
      const div = smooth(seg(t, FORK0, FORK0 + 2));
      const base = this.frameA(t);
      return { ...base, cx: g.x, cy: g.y, R: g.R, phi: base.phi + DIV[o] * div * this.calm, phase: PH[o] * div };
    }
    const t0 = EXT_T[o - 1];
    if (t >= t0) return ring(this.extGeo(o - 1, t), eO(seg(t, t0 + 0.2, t0 + 1.3)), 2.9 * o, 0.8 + o);
    return null;
  }

  private seedsFor(o: number, t: number) {
    if (o === 0 || (t >= FORK0 && t < MERGE1)) return this.seedsA;
    return o === 1 ? this.seedsB : this.seedsC;
  }

  /** How many agents a computer holds: the small ones keep only a few, so they read as small computers. */
  private visibleCount(o: number, t: number) {
    if (o === 0 || (t >= FORK0 && t < MERGE1) || (t >= L2B_T0 && t < L2B_T1)) return NP;
    return t < FORK0 ? CHK_N : EXT_N;
  }

  /** Base positions of one swarm at time t, before any of the film's gestures act on it. */
  private basePositions(o: number, t: number, x: Float32Array, y: Float32Array) {
    const f = this.frameFor(o, t);
    if (!f) return false;
    evalSwarm(this.seedsFor(o, t), f, x, y);
    return true;
  }

  // ---------- lazily computed, deterministic assignments ----------
  private claimTargets() {
    if (!this.claimAssign) {
      this.basePositions(0, CLAIM0_T, this.tmpX, this.tmpY);
      this.claimAssign = assignByX(this.tmpX, this.tmpY, this.claim0.pts);
    }
    return this.claimAssign;
  }

  private echoTargets() {
    if (!this.echoAssign) {
      this.basePositions(0, ECHO0, this.tmpX, this.tmpY);
      this.echoAssign = assignByX(this.tmpX, this.tmpY, this.echo.pts);
    }
    return this.echoAssign;
  }

  private faultDistances() {
    if (!this.faultDist) {
      this.basePositions(0, FAULT0, this.tmpX, this.tmpY);
      const d = new Float32Array(NP);
      const fx = L6.x + FAULT_P.x;
      const fy = L6.y + FAULT_P.y;
      for (let i = 0; i < NP; i++) d[i] = Math.hypot(this.tmpX[i] - fx, this.tmpY[i] - fy);
      this.faultDist = d;
    }
    return this.faultDist;
  }

  /** Each agent's place along its arc of the mark, ordered by angle so none cross. */
  private ringSlots() {
    if (!this.slots) {
      this.slots = [0, 1, 2].map((o) => {
        this.basePositions(o, SLOT_T, this.tmpX, this.tmpY);
        const g = this.memGeo(o, SLOT_T);
        const m = MARK[o];
        const gc = m.a0 + m.span + (TAU - m.span) / 2 + ROT_SIGN[o] * markRot(SLOT_T);
        const rel = (i: number) => {
          const a = Math.atan2(this.tmpY[i] - g.y, this.tmpX[i] - g.x) - gc;
          return ((a % TAU) + TAU) % TAU;
        };
        const n = this.visibleCount(o, SLOT_T);
        const slot = new Float32Array(NP);
        const idx = Array.from({ length: n }, (_, i) => i).sort((a, b) => rel(a) - rel(b));
        idx.forEach((i, k) => (slot[i] = (k + 0.5) / n));
        for (let i = n; i < NP; i++) slot[i] = hash01(i + 17 * o);
        return slot;
      });
    }
    return this.slots;
  }

  /** The crafted cluster: the agents nearest the front, level with the gap, when it forms (none of the probes). */
  private slipAgents() {
    if (!this.slipMask) {
      this.basePositions(0, SLIP.t0, this.tmpX, this.tmpY);
      const rank = this.seedsA.rank;
      const pool = Array.from({ length: NP }, (_, i) => i).filter(
        (i) => Math.abs(this.tmpY[i] - (CY + SLIP_Y)) < 120 && !PROBES.some((p) => rank[i] >= p.lo && rank[i] < p.hi),
      );
      pool.sort((a, b) => this.tmpX[b] - this.tmpX[a]);
      const m = new Uint8Array(NP);
      for (const i of pool.slice(0, SLIP.n)) m[i] = 1;
      this.slipMask = m;
    }
    return this.slipMask;
  }

  // =====================================================================================
  // Composition of one moment
  // =====================================================================================
  private compose(t: number) {
    for (const m of this.mem) {
      m.on = false;
      m.flex.reset(t);
      m.alpha = 1;
      m.start = 0;
      m.sweep = TAU;
      m.offK = 1;
      m.color = null;
      m.lw = 0;
      m.round = false;
      m.union = false;
      m.moat = true;
    }
    for (const s of this.sw) {
      s.on = false;
      s.alpha = 1;
      s.uniform = 0;
    }
    const am = this.amber;
    am.a = 0;
    am.r = AMBER_R;
    am.x = 0;
    am.y = 0;
    this.echoForm = 0;

    // The calm outside field arrives with Silo, when control moves outside.
    this.field = eIO(seg(t, 17.5, 18.6)) * (1 - seg(t, 57.28, 58.38));

    // ----- swarms: base positions -----
    for (let o = 0; o < 3; o++) {
      const s = this.sw[o];
      // Once condensed into the arcs of the mark, the agents are the mark itself.
      const f = t < SWARM_END ? this.frameFor(o, t) : null;
      if (!f) continue;
      s.on = true;
      s.frame = f;
      s.seeds = this.seedsFor(o, t);
      s.col.fill(0);
      const n = this.visibleCount(o, t);
      if (n >= NP) s.size.fill(1);
      else for (let i = 0; i < NP; i++) s.size[i] = i < n ? 1 : 0;
    }

    // ----- membranes -----
    const gA = this.geoA(t);
    const mA = this.mem[0];
    if (t >= BOUND0) {
      mA.on = true;
      mA.set(gA);
      const s = TAU * eIO(seg(t, BOUND0, BOUND1));
      mA.start = Math.PI - s / 2;
      mA.sweep = s;
    }
    const mB = this.mem[1];
    if (t >= L2B_T0 && t < L2B_T1) {
      const s = TAU * eIO(seg(t, L2B_T0, L2B_T0 + 1)) * (1 - eIO(seg(t, 24.95, L2B_T1)));
      if (s > 1e-3) {
        mB.on = true;
        mB.set(L2B);
        mB.start = Math.PI - s / 2;
        mB.sweep = s;
      }
    }
    if (t >= CHK_T0 && t < CHK_T1) {
      const s = TAU * eIO(seg(t, CHK_T0, CHK_T0 + 0.65));
      if (s > 1e-3) {
        mB.on = true;
        mB.set(CHK);
        mB.start = Math.PI / 2 - s / 2;
        mB.sweep = s;
        mB.alpha = 1 - seg(t, 41.88, CHK_T1);
      }
    }
    if (t >= FORK0 && t < MERGE1) {
      for (let o = 1; o < 3; o++) {
        const m = this.mem[o];
        m.on = true;
        m.set(this.forkGeo(o, t));
        m.alpha = 1 - seg(t, MERGE0 + 0.5, MERGE1);
      }
    }
    for (let j = 0; j < 2; j++) {
      if (t < EXT_T[j]) continue;
      const s = TAU * eIO(seg(t, EXT_T[j], EXT_T[j] + 0.8));
      if (s <= 1e-3) continue;
      const m = this.mem[j + 1];
      m.on = true;
      m.set(this.extGeo(j, t));
      m.start = Math.PI - s / 2;
      m.sweep = s;
    }

    this.composeAmber(t, gA);
    this.composeGestures(t, gA);

    // ----- swarm alpha -----
    this.sw[0].alpha = seg(t, 0, 0.6) * (1 - 0.45 * this.echoForm);
    const s1 = this.sw[1];
    const s2 = this.sw[2];
    if (t >= L2B_T0 && t < L2B_T1) s1.alpha = seg(t, 19.7, 20.4) * (1 - seg(t, 24.9, 25.4));
    else if (t >= CHK_T0 && t < CHK_T1) s1.alpha = seg(t, CHK_T0 + 0.15, CHK_T0 + 0.75) * (1 - seg(t, 41.88, CHK_T1));
    else if (t >= FORK0 && t < MERGE1) {
      for (const s of [s1, s2]) s.alpha = seg(t, FORK0, FORK0 + 0.35) * (1 - seg(t, MERGE0 + 0.4, MERGE1 - 0.1));
    } else for (let j = 0; j < 2; j++) if (t >= EXT_T[j]) this.sw[j + 1].alpha = seg(t, EXT_T[j] + 0.2, EXT_T[j] + 0.8);
  }

  /** Where the control sits while it rests outside a computer. */
  private detentOf(g: Geo, off = DETENT): Pt {
    return { x: g.x + g.R + off, y: g.y };
  }

  private composeAmber(t: number, gA: Geo) {
    const am = this.amber;
    if (t < KEY_T) return;
    am.a = 1;
    if (t < SURGE_U0) {
      const f = this.frameA(t);
      am.x = f.cx + KEY0.x;
      am.y = f.cy + KEY0.y;
      am.r = AMBER_R * click(seg(t, KEY_T, KEY_T + 0.35));
      return;
    }
    if (t < SURGE_U1) {
      const f = this.frameA(t);
      const u = eIO(seg(t, SURGE_U0, SURGE_U1));
      am.x = f.cx + lerp(KEY0.x, SURGE_END.x, u);
      am.y = f.cy + lerp(KEY0.y, SURGE_END.y, u);
      return;
    }
    if (t < PUSH0) {
      // Left where the surge dropped it, the key settles inside the bare VM, within everyone's reach.
      const u = eIO(seg(t, 10.6, 12.2));
      const f = this.frameA(t);
      am.x = f.cx + lerp(SURGE_END.x, KEY_REST.x, u);
      am.y = f.cy + lerp(SURGE_END.y, KEY_REST.y, u);
      const j1 = seat(t, TOUCH[0], 6, 6, 19);
      const j2 = seat(t, TOUCH[1], 6, 6, 19);
      am.x += j1 * Math.cos(2.1) + j2 * Math.cos(-2.4);
      am.y += j1 * Math.sin(2.1) + j2 * Math.sin(-2.4);
      return;
    }
    if (t < SEATED) {
      am.x = L1.x + this.pushX(t);
      am.y = L1.y + this.pushY(t);
      return;
    }
    if (t < 47.54) {
      // On its rail outside, it follows the computer it governs.
      const d = this.detentOf(gA);
      am.x = d.x;
      am.y = d.y;
      return;
    }
    if (t < FORK0) {
      // The control rides the rim, cutting each checkpoint, and is swept back to ck-02.
      const from = this.detentOf(L4);
      const p = polar(gA, this.orbitAngle(t), gA.R + 24);
      const u = eIO(seg(t, 47.54, 48.08));
      am.x = lerp(from.x, p.x, u);
      am.y = lerp(from.y, p.y, u);
      return;
    }
    const mainDet = this.detentOf(MAIN, MAIN_OFF);
    if (t < GLIDE0) {
      const u = eIO(seg(t, 52.48, 53.68));
      am.x = lerp(STEM.x, mainDet.x, u);
      am.y = lerp(STEM.y, mainDet.y, u);
      // Only the rules, or the person, allow access: the primary control swells once.
      am.r = AMBER_R * (1 + 0.22 * Math.sin(Math.PI * seg(t, AUTH_T - 0.05, AUTH_T + 0.4)));
      return;
    }
    const ed = eIO(seg(t, GLIDE0, GLIDE1));
    am.x = lerp(mainDet.x, MC.x, ed);
    am.y = lerp(mainDet.y, MC.y, ed);
    am.r = AMBER_R * (1 - seg(t, 58.18, 58.68));
    if (am.r <= 0.05) am.a = 0;
  }

  /** Offset of the control from the centre of the bare VM while it moves outside. */
  private pushX(t: number) {
    const R = L1.R;
    if (t < PUSH0) return KEY_REST.x;
    if (t < PUSH1) return lerp(KEY_REST.x, R - 6, eIO(seg(t, PUSH0, PUSH1)));
    if (t < POP) return lerp(R - 6, R + 12, eI(seg(t, PUSH1, POP)));
    return lerp(R + 12, R + DETENT, click(seg(t, POP, SEATED)));
  }

  private pushY(t: number) {
    return lerp(KEY_REST.y, 0, eIO(seg(t, PUSH0, PUSH1)));
  }

  private orbitAngle(t: number) {
    let ang = CKA[0];
    for (let j = 0; j < 2; j++) ang = lerp(ang, CKA[j + 1], eIO(seg(t, CKT[j] + 0.06, CKT[j] + 0.3)));
    if (t >= RW0) ang = lerp(CKA[2], CKA[1], eIO5(seg(t, RW0, RW1)));
    return ang;
  }

  /** Distance of the placeholder from the centre of the computer along the allowed service. */
  private tokenD(t: number, g: Geo) {
    const R = g.R;
    if (t >= 37.63) return lerp(R + 34, R - 40, eIO(seg(t, 37.63, 38.03)));
    if (t >= 36.93) return lerp(DEND - 14, R + 34, eIO(seg(t, 36.93, 37.58)));
    if (t >= 35.63) return lerp(R + 34, DEND - 14, eIO(seg(t, 35.63, 36.58))) + seat(t, 36.58, 4);
    if (t >= 34.33) return lerp(R - 18, R + 34, eIO(seg(t, 34.33, 34.73))) + seat(t, 34.73, 3);
    if (t >= 32.18) return lerp(70, R - 18, eIO(seg(t, 32.18, 33.18))) + seat(t, 33.18, 3);
    return 70;
  }

  // =====================================================================================
  // Gestures: what the film does to the agents, the boundaries and the control
  // =====================================================================================
  private composeGestures(t: number, gA: Geo) {
    const A = this.sw[0];
    // Once the agents have become the mark there is no swarm to steer; a frame of its own keeps
    // a first render at the very end (a cold scrub, an export started late) from reading a stale one.
    const fA: SwarmFrame = A.on ? A.frame : this.frameA(t);
    const att: Attractor[] = [];
    const toUnit = (p: Pt, f: SwarmFrame) => ({ x: (p.x - f.cx) / (f.R * f.stretch), y: (p.y - f.cy) / f.R });
    const mA = this.mem[0];

    // 0 · hooks: a surge takes the key and breaks the rule
    if (t > 9.7 && t < 11.3) {
      const w = 0.85 * eIO(seg(t, 9.75, 10.15)) * (1 - eIO(seg(t, 10.55, 11.2)));
      const u = eIO(seg(t, SURGE_U0, SURGE_U1));
      const target = { x: fA.cx + lerp(KEY0.x, SURGE_END.x, u), y: fA.cy + lerp(KEY0.y, SURGE_END.y, u) };
      this.surge = { w, ...toUnit(target, fA) };
    } else this.surge = null;

    // 0 · the agents brush the real key while it sits inside the bare VM
    if (t > 12.2 && t < 13.7) {
      const w = 0.32 * (win(t, 12.3, 12.6, 12.75, 13.1) + win(t, 12.85, 13.15, 13.3, 13.6));
      if (w > 0) att.push({ ...toUnit(this.amber, fA), w });
    }

    // 1 · the control pushes through the boundary, which flexes and seals behind it
    if (t >= PUSH0 && t < 18.8) {
      const ax = this.pushX(t);
      const pull = 0.3 * seg(t, PUSH0, PUSH0 + 0.3) * (1 - smooth(seg(t, POP - 0.05, POP + 0.35)));
      if (pull > 0) att.push({ ...toUnit(this.amber, fA), w: pull });
      if (t < POP) {
        const amp = Math.max(0, ax - L1.R + 4.5);
        if (amp > 0) mA.flex.bulges.push({ a: 0, w: 0.085, amp });
      } else {
        mA.flex.ripples.push({ a: 0, t0: POP, amp: 16.5, d: 6, w: 17 });
        // Full power inside: the agents strain towards the control and the boundary takes it.
        const strain = (0.12 + 0.5 * Math.max(0, Math.sin((t - POP) * 2.1)) ** 4) * smooth(seg(t, POP, POP + 0.3)) * (1 - seg(t, 18.3, 18.8));
        this.lean = { dx: 1, dy: 0, w: strain };
        mA.flex.bulges.push({ a: 0, w: 0.22, amp: 12 * strain });
      }
    }

    // 1 · full power inside, zero reach outside: three surges, the boundary holds
    if (t > SURGES[0] - 0.2 && t < 30.4) {
      let p = 0;
      for (const s of SURGES) p += stepSpring(t, s, 7, 13) - stepSpring(t, s + 0.48, 6, 15);
      const press = clamp(p, -0.3, 1.3) * (1 - seg(t, 29.8, 30.3));
      this.lean = { dx: 1, dy: 0, w: 0.72 * clamp(press) };
      att.push({ x: 0.98, y: 0, w: 0.14 * clamp(press) });
      mA.flex.bulges.push({ a: 0, w: 0.21, amp: 20 * press });
      for (const s of SURGES) mA.flex.ripples.push({ a: 0, t0: s + 0.48, amp: 6, d: 4, w: 14, c: 2.6 });
    }

    // 2 · agents stumble onto the placeholder: a reference, nothing to leak
    if (t > 33.18 && t < 34.28) {
      const w = 0.26 * (win(t, 33.28, 33.53, 33.63, 33.88) + win(t, 33.73, 33.93, 34.03, 34.23));
      if (w > 0) att.push({ ...toUnit(polar(gA, RA[0], this.tokenD(t, gA)), fA), w });
    }

    // 3 · forks pinch off: each boundary rings once where it let go
    if (t >= FORK0 && t < FORK0 + 4) {
      for (const o of [1, 2]) {
        const ts = this.sepT[o];
        if (t <= ts) continue;
        const a = this.forkGeo(0, ts);
        const b = this.forkGeo(o, ts);
        const toB = Math.atan2(b.y - a.y, b.x - a.x);
        this.mem[0].flex.ripples.push({ a: toB, t0: ts, amp: 7, d: 5, w: 15, width: 0.22 });
        this.mem[o].flex.ripples.push({ a: toB + Math.PI, t0: ts, amp: 7, d: 5, w: 15, width: 0.22 });
      }
      if (t < FORK0 + 1.3) for (const m of this.mem) if (m.on) m.union = true;
    }
    // 3 · the forks fold back into the one computer
    if (t >= MERGE0 && t < MERGE1) for (const m of this.mem) if (m.on) m.union = true;

    // 3 · the three boundaries open, once, into the arcs of the mark
    if (t >= OPEN0 - 0.2) {
      const open = eIO(seg(t, OPEN0, OPEN1));
      const sg = eIO(seg(t, STROKE0, STROKE1));
      for (let o = 0; o < 3; o++) {
        const m = this.mem[o];
        if (!m.on) continue;
        const [a0, sw] = arcAngles(MARK[o], open, ROT_SIGN[o] * markRot(t));
        m.start = a0;
        m.sweep = sw;
        m.lw = lerp(0, strokeOf(K_MARK), sg);
        m.offK = 1 - sg;
        m.round = open > 0.001;
        m.moat = false;
        if (o === 2) m.color = this.pal ? mix(this.pal.ink, this.pal.accent, seg(t, 58.78, 59.38)) : null;
      }
    }

    fA.att = att;
    fA.lean = this.lean ?? undefined;
    this.lean = null;
    if (mA.on) fA.offset = (a) => mA.flex.at(a);

    // ----- evaluate the swarms -----
    for (let o = 0; o < 3; o++) {
      const s = this.sw[o];
      if (!s.on) continue;
      if (o === 0) s.frame = fA;
      else if (this.mem[o].on) s.frame = { ...s.frame, offset: (a) => this.mem[o].flex.at(a) };
      evalSwarm(s.seeds, s.frame, s.x, s.y);
    }

    this.gestureHook(t);
    this.gestureClaims(t, gA);
    this.gestureComputers(t, gA);
    this.gestureEdge(t, gA);
    this.gestureScale(t);
  }

  /** A wall at x: every agent of the first computer (but the skipped ones) crowds softly against it. */
  private wall(x: number, band: number, w: number, skip: Uint8Array | null) {
    const A = this.sw[0];
    const x0 = x - band;
    for (let i = 0; i < NP; i++) {
      if (skip && skip[i]) continue;
      const X = A.x[i];
      if (X <= x0) continue;
      A.x[i] = lerp(X, x0 + band * Math.tanh((X - x0) / band), w);
    }
  }

  /** Pushes the agents of one swarm off a rectangle (relative to g), so what is drawn there stays legible. */
  private keepOff(s: SwarmBuf, g: Pt, r: Rect, w: number, pad: number) {
    const x0 = g.x + r.x0 - pad;
    const x1 = g.x + r.x1 + pad;
    const y0 = g.y + r.y0 - pad;
    const y1 = g.y + r.y1 + pad;
    for (let i = 0; i < NP; i++) {
      const x = s.x[i];
      const y = s.y[i];
      if (x <= x0 || x >= x1 || y <= y0 || y >= y1) continue;
      const up = y - y0;
      const down = y1 - y;
      const left = x - x0;
      const right = x1 - x;
      const m = Math.min(up, down, left, right);
      if (m === up) s.y[i] = lerp(y, y0, w);
      else if (m === down) s.y[i] = lerp(y, y1, w);
      else if (m === left) s.x[i] = lerp(x, x0, w);
      else s.x[i] = lerp(x, x1, w);
      // An agent deep inside would be thrown across to the far edge as it passes the middle:
      // it fades out on the way in and back on the way out, so no point is ever seen to jump.
      s.size[i] *= 1 - clamp(w * 8) * smooth(seg(m, 6, 18));
    }
  }

  private gestureHook(t: number) {
    if (t >= 12.0) return;
    const A = this.sw[0];
    const f = A.frame;
    const rank = this.seedsA.rank;
    const sus = this.seedsA.sus;
    // Approval prompts: each one stops the front of the swarm dead until someone answers.
    for (const g of GATES) {
      const gw = win(t, g.drop, g.drop + 0.08, g.lift, g.lift + 0.12);
      if (gw > 0) this.wall(g.x - 7, 26, gw, null);
    }
    // Ordinary probes run at the classifier from the front of the swarm, hit a dash and bounce back.
    for (const p of PROBES) {
      const w = eIO(seg(t, p.t, p.t + 0.35)) * (1 - eIO(seg(t, p.t + 0.45, p.t + 0.9)));
      if (w <= 0) continue;
      for (let i = 0; i < NP; i++) {
        if (rank[i] < p.lo || rank[i] >= p.hi) continue;
        const lead = smooth(seg(A.x[i], f.cx, f.cx + f.R * f.stretch * 0.7));
        const k = clamp(w * lead * (0.55 + 0.45 * sus[i]));
        A.x[i] = lerp(A.x[i], CLS_X + 18 + Math.cos(i * 2.4) * 12, k);
        A.y[i] = lerp(A.y[i], CY + p.y + Math.sin(i * 2.4) * 18, k);
      }
    }
    // The classifier holds everyone back, except the crafted few.
    const cw = win(t, 7.4, 7.75, 9.1, 9.5);
    const slip = t >= 7.4 && t < 10.8 ? this.slipAgents() : null;
    if (cw > 0) this.wall(CLS_X - 6, 18, cw, slip);
    // A crafted cluster lines up on a gap between two dashes and slips through.
    if (slip && t >= SLIP.t0) {
      const gather = t < 9.6 ? eIO(seg(t, SLIP.t0, SLIP.t0 + 0.35)) : 0;
      const run = eIO(seg(t, 8.5, 9.05));
      const cx = lerp(CLS_X - 64, CLS_X + 170, run) + 30 * seg(t, 9.05, 9.6);
      const near = 1 - clamp(Math.abs(cx - CLS_X) / 60);
      const sy = lerp(13, 2.2, near);
      const spread = lerp(26, 60, near);
      const fade = 1 - seg(t, 9.15, 9.6);
      for (let i = 0; i < NP; i++) {
        if (!slip[i]) continue;
        const h = hash01(i + 911);
        if (t >= 9.6) {
          // Gone past the gate; new agents take their places inside.
          A.size[i] = seg(t, 9.7 + h * 0.4, 10.2 + h * 0.4);
          continue;
        }
        A.x[i] = lerp(A.x[i], cx + (h - 0.5) * spread, gather);
        A.y[i] = lerp(A.y[i], CY + SLIP_Y + Math.sin(i * 2.4) * sy, gather);
        A.size[i] = fade;
        if (t >= SLIP.t0 + 0.1) A.col[i] = 1;
      }
    }
    // Hooks: a quarter of the swarm turns on its own rules, takes the key and breaks the rule.
    if (this.surge) {
      const sg = this.surge;
      for (let i = 0; i < NP; i++) {
        const rk = rank[i];
        if (rk < 0.12 || rk >= 0.4) continue;
        const w = clamp(sg.w * sus[i] * 1.25);
        const tx = f.cx + sg.x * f.R * f.stretch + Math.cos(i * 2.4) * 34 * (0.4 + rk);
        const ty = f.cy + sg.y * f.R + Math.sin(i * 2.4) * 22 * (0.4 + rk);
        A.x[i] = lerp(A.x[i], tx, w);
        A.y[i] = lerp(A.y[i], ty, w);
      }
    }
    if (t > 9.9) {
      for (let i = 0; i < NP; i++) {
        const rk = rank[i];
        if (rk < 0.12 || rk >= 0.4) continue;
        const on = 10.0 + (rk - 0.12) * 1.0;
        const off = 11.0 + hash01(i) * 0.7;
        if (t >= on && t < off) A.col[i] = 1;
      }
    }
  }

  /** The agents spell their own claim with their points: once in the bare VM, once as a faint echo. */
  private gestureClaims(t: number, gA: Geo) {
    const A = this.sw[0];
    if (t >= CLAIM0_T && t < CLAIM_REL1) {
      const form = eIO(seg(t, CLAIM0_T, CLAIM0_T + 0.5)) * (1 - eIO(seg(t, CLAIM_REL0, CLAIM_REL1)));
      if (form > 0) {
        const asg = this.claimTargets();
        const pts = this.claim0.pts;
        for (let i = 0; i < NP; i++) {
          const p = pts[asg[i]];
          A.x[i] = lerp(A.x[i], gA.x + p.x, form);
          A.y[i] = lerp(A.y[i], gA.y + CLAIM0_DY + p.y, form);
        }
        A.uniform = form;
      }
    }
    if (t >= ECHO0 && t < 47.78) {
      const form = eIO(seg(t, ECHO0, ECHO0 + 0.65)) * (1 - eIO(seg(t, 47.08, 47.78)));
      if (form > 0) {
        const asg = this.echoTargets();
        const pts = this.echo.pts;
        const halfW = this.echo.width / 2;
        for (let i = 0; i < NP; i++) {
          const p = pts[asg[i]];
          A.x[i] = lerp(A.x[i], gA.x + p.x, form);
          A.y[i] = lerp(A.y[i], gA.y + ECHO_DY + p.y, form);
          // The record strikes the claim: red runs left to right with the strike, then clears.
          const on = 46.63 + ((p.x + halfW) / (2 * halfW)) * 0.3;
          const off = 47.18 + hash01(i + 77) * 0.4;
          if (t >= on && t < off) A.col[i] = 1;
        }
        A.uniform = form;
        this.echoForm = form;
      }
    }
  }

  private gestureComputers(t: number, gA: Geo) {
    if (t < 21.0 || t >= 25.5) return;
    // The others keep off each screen and service map from the moment it is drawn.
    const ks = eIO(win(t, T_SCR - 0.1, T_SCR + 0.6, 24.8, 25.4));
    if (ks > 0) this.keepOff(this.sw[0], gA, SCR, ks, 12);
    const kd = eIO(win(t, T_DIA - 0.1, T_DIA + 0.6, 24.8, 25.4));
    if (kd > 0 && this.sw[1].on) this.clearDisc(this.sw[1], L2B, DIA_CLEAR, kd);
  }

  /**
   * Opens a round clearing of radius r about c in one swarm: agents inside drift out along their own
   * radius, so the edge stays soft. One that would cross the centre fades out and back instead.
   */
  private clearDisc(s: SwarmBuf, c: Pt, r: number, w: number) {
    for (let i = 0; i < NP; i++) {
      const dx = s.x[i] - c.x;
      const dy = s.y[i] - c.y;
      const d = Math.hypot(dx, dy);
      if (d >= r) continue;
      if (d < 1e-6) {
        s.size[i] *= 1 - clamp(w * 8);
        continue;
      }
      // Deeper agents land a little further out, so the edge of the clearing is a soft band, not a line.
      const to = r + 16 * (1 - d / r);
      const k = lerp(d, to, w) / d;
      s.x[i] = c.x + dx * k;
      s.y[i] = c.y + dy * k;
      s.size[i] *= 1 - clamp(w * 8) * (1 - smooth(seg(d, r * 0.25, r * 0.6)));
    }
  }

  private gestureEdge(t: number, gA: Geo) {
    if (t < 38.38 || t >= ST_T0 + 2.4) return;
    const A = this.sw[0];
    const cs = Math.cos(RA[1]);
    const sn = Math.sin(RA[1]);
    const gx = gA.R - 2;
    const wg = eIO(seg(t, 38.48, 39.03));
    for (let k = 0; k < ST_N; k++) {
      const i = this.stream[k];
      const dk = ST_X0 + (t - ST_T0) * ST_V - k * ST_SP;
      if (t >= ST_T0 + 1.4) {
        // Zeroed at the wall; they come back as new agents inside.
        A.size[i] = seg(t, ST_T0 + 1.5 + k * 0.012, ST_T0 + 2.2 + k * 0.012);
        continue;
      }
      if (dk >= gx) {
        A.size[i] = 0;
        continue;
      }
      const rx = A.x[i] - gA.x;
      const ry = A.y[i] - gA.y;
      const q0 = ST_X0 - 46;
      const qx = gA.x + q0 * cs + rx * 0.2;
      const qy = gA.y + q0 * sn + ry * 0.2;
      const join = smooth(seg(dk, q0, ST_X0));
      const d = Math.max(dk, q0);
      A.x[i] = lerp(A.x[i], lerp(qx, gA.x + d * cs, join), wg);
      A.y[i] = lerp(A.y[i], lerp(qy, gA.y + d * sn, join), wg);
      A.size[i] = join > 0 ? clamp((gx - dk) / 14) : 1;
      if (wg > 0.35) A.col[i] = 1;
    }
  }

  private gestureScale(t: number) {
    if (t < FAULT0 || t >= SWARM_END) return;
    const A = this.sw[0];
    const ft = faultTime(t);
    if (ft >= FAULT0) {
      const dist = this.faultDistances();
      const f = A.frame;
      const fx = f.cx + FAULT_P.x;
      const fy = f.cy + FAULT_P.y;
      const w = 0.5 * eIO(seg(ft, FAULT0 + 0.08, FAULT0 + 0.6));
      for (let i = 0; i < NP; i++) {
        const on = FAULT0 + 0.04 + dist[i] / 420 + this.seedsA.rank[i] * 0.15;
        if (ft < on) continue;
        A.col[i] = 1;
        const s = w * this.seedsA.sus[i] * smooth(seg(ft, on, on + 0.3));
        A.x[i] = lerp(A.x[i], fx + (A.x[i] - fx) * 0.5, s);
        A.y[i] = lerp(A.y[i], fy + (A.y[i] - fy) * 0.5, s);
      }
    }
    // Condense onto the boundaries, which open into the three arcs of the mark.
    if (t >= SLOT_T) {
      const slots = this.ringSlots();
      const form = eIO(seg(t, SLOT_T + 0.05, OPEN0));
      const open = eIO(seg(t, OPEN0, OPEN1));
      const band = seg(t, 58.43, 59.08) * 0.8 * strokeOf(K_MARK);
      const shrink = 1 - seg(t, 58.93, 59.48);
      for (let o = 0; o < 3; o++) {
        const s = this.sw[o];
        if (!s.on) continue;
        const g = this.memGeo(o, t);
        const [a0, sw] = arcAngles(MARK[o], open, ROT_SIGN[o] * markRot(t));
        const slot = slots[o];
        for (let i = 0; i < NP; i++) {
          const a = a0 + sw * slot[i];
          const r = g.R + (hash01(i * 3 + o) - 0.5) * band;
          s.x[i] = lerp(s.x[i], g.x + Math.cos(a) * r, form);
          s.y[i] = lerp(s.y[i], g.y + Math.sin(a) * r, form);
          s.size[i] *= shrink;
          if (o === 2 && t >= 58.73) s.col[i] = 2;
        }
        s.uniform = form;
      }
    }
  }

  // =====================================================================================
  // Drawing
  // =====================================================================================
  /** Slightly heavier lines and points than the long films, so the cut reads on a phone. */
  private weigh(P: Painter) {
    P.HW *= 1.18;
    P.BW *= 1.18;
    P.PR *= 1.1;
  }

  draw(P: Painter, t: number, fieldImg: HTMLCanvasElement | null) {
    this.pal = P.pal;
    this.weigh(P);
    this.compose(t);
    this.paintField(P, fieldImg, this.field);
    this.backHook(P, t);
    this.backEdge(P, t);
    this.paintSwarms(P);
    this.paintMembranes(P);
    this.frontHook(P, t);
    this.frontFlip(P, t);
    this.frontComputers(P, t);
    this.frontEdge(P, t);
    this.frontRecord(P, t);
    this.frontScale(P, t);
    this.frontEnding(P, t);
    this.frontClose(P, t);
    this.paintAmber(P);
  }

  private label(P: Painter, str: string, x: number, y: number, o: TextOptions = {}) {
    P.text(str, x, y, { size: LBL, ...o });
  }

  private paintField(P: Painter, img: HTMLCanvasElement | null, alpha: number) {
    if (!img || alpha <= 0.003) return;
    const c = P.ctx;
    c.save();
    c.setTransform(1, 0, 0, 1, 0, 0);
    c.globalAlpha = alpha;
    c.drawImage(img, 0, 0);
    c.restore();
    // A moat of paper keeps the outside field off every boundary; it opens as the boundary closes.
    c.save();
    c.globalCompositeOperation = 'destination-out';
    c.fillStyle = css(P.pal.ink);
    for (const m of this.mem) {
      if (!m.on || !m.moat || m.sweep < 0.2) continue;
      c.globalAlpha = clamp(m.alpha) * clamp(m.sweep / TAU);
      c.beginPath();
      c.arc(m.x, m.y, m.R + 22 + Math.max(0, m.flex.max()), 0, TAU);
      c.fill();
    }
    c.restore();
  }

  private paintSwarms(P: Painter) {
    const c = P.ctx;
    const pal = P.pal;
    const cols: RGB[] = [pal.ink, pal.bad, pal.accent];
    for (let g = 0; g < 3; g++) {
      for (const s of this.sw) {
        if (!s.on || s.alpha <= 0.003) continue;
        c.beginPath();
        let any = false;
        const sn = s.seeds.sn;
        for (let i = 0; i < NP; i++) {
          if (s.col[i] !== g) continue;
          const r = P.PR * (sn[i] + (1 - sn[i]) * s.uniform) * s.size[i];
          if (r < 0.15) continue;
          const x = s.x[i];
          const y = s.y[i];
          c.moveTo(x + r, y);
          c.arc(x, y, r, 0, TAU);
          any = true;
        }
        if (any) {
          c.globalAlpha = s.alpha * (g === 0 ? pal.swarm : 1);
          c.fillStyle = css(cols[g]);
          c.fill();
        }
      }
    }
    c.globalAlpha = 1;
  }

  private paintMembranes(P: Painter) {
    const c = P.ctx;
    const unions = this.mem.filter((m) => m.on && m.union);
    this.mem.forEach((m, o) => {
      if (!m.on || m.alpha <= 0.003 || m.sweep <= 1e-3) return;
      c.save();
      if (m.union) {
        // Union outline while copies overlap: hide the part of each boundary inside the others.
        unions.forEach((other, j) => {
          if (other === m) return;
          const rr = other.R + (j < o ? 0.5 : -0.5);
          c.beginPath();
          c.rect(0, 0, STAGE_W, STAGE_H);
          c.arc(other.x, other.y, Math.max(0.1, rr), 0, TAU);
          c.clip('evenodd');
        });
      }
      P.stroke(m.color ?? P.pal.ink, m.alpha, m.lw > P.BW ? m.lw : P.BW);
      c.lineCap = m.round ? 'round' : 'butt';
      P.ring(m.x, m.y, m.R, m.start, m.sweep, m.flex, m.offK);
      c.stroke();
      c.restore();
    });
    c.lineCap = 'butt';
    c.globalAlpha = 1;
  }

  private paintAmber(P: Painter) {
    const am = this.amber;
    if (am.a <= 0.003 || am.r <= 0.05) return;
    P.fill(P.pal.accent, am.a);
    P.disc(am.x, am.y, am.r);
    P.ctx.globalAlpha = 1;
  }

  /** Short rail with a calibrated detent around the control, outside the computer. */
  private rail(P: Painter, x: number, y: number, left: number, right: number, close: number, alpha: number) {
    if (alpha <= 0.003) return;
    P.stroke(P.pal.ink, alpha * 0.75, P.HW);
    P.line(x - left, y, x + right, y);
    P.stroke(P.pal.ink, alpha, P.BW);
    for (const sgn of [-1, 1]) {
      const xx = x + sgn * close;
      P.line(xx, y - 8, xx, y + 8);
    }
  }

  /** Expanding ring: a touch, a click or a flash at one moment. */
  private ripple(P: Painter, x: number, y: number, t: number, t0: number, dur: number, r0: number, r1: number, color: RGB, alpha: number) {
    const u = seg(t, t0, t0 + dur);
    if (u <= 0 || u >= 1 || alpha <= 0.003) return;
    P.stroke(color, (1 - u) * alpha, P.HW);
    P.circle(x, y, lerp(r0, r1, eO(u)));
  }

  private pointer(P: Painter, x: number, y: number, s: number, alpha: number) {
    const c = P.ctx;
    c.save();
    c.translate(x, y);
    c.scale(s, s);
    c.beginPath();
    c.moveTo(0, 0);
    c.lineTo(0, 20);
    c.lineTo(5, 15);
    c.lineTo(8.6, 22.6);
    c.lineTo(11.8, 21.2);
    c.lineTo(8.2, 13.8);
    c.lineTo(14.6, 13.8);
    c.closePath();
    P.fill(P.pal.paper, alpha);
    c.fill();
    P.stroke(P.pal.ink, alpha, P.BW / s);
    c.lineJoin = 'round';
    c.stroke();
    c.restore();
  }

  /** A rounded rectangle drawn on from its top-left corner, clockwise; u goes 0 to 1. */
  private drawRoundRectPartial(P: Painter, x: number, y: number, w: number, h: number, r: number, u: number) {
    const c = P.ctx;
    if (u >= 1) {
      c.beginPath();
      c.roundRect(x, y, w, h, r);
      c.stroke();
      return;
    }
    const per = 2 * (w + h);
    c.setLineDash([per * u, per]);
    c.beginPath();
    c.roundRect(x, y, w, h, r);
    c.stroke();
    c.setLineDash([]);
  }

  /** A vertical hairline that fades in at both ends: the outside record. */
  private spine(P: Painter, x: number, y0: number, y1: number, alpha: number) {
    if (alpha <= 0.003 || y1 - y0 < 1) return;
    const c = P.ctx;
    const ink = P.pal.ink;
    const gr = c.createLinearGradient(0, y0, 0, y1);
    gr.addColorStop(0, css(ink, 0));
    gr.addColorStop(0.12, css(ink, 0.5 * alpha));
    gr.addColorStop(0.88, css(ink, 0.5 * alpha));
    gr.addColorStop(1, css(ink, 0));
    c.globalAlpha = 1;
    c.strokeStyle = gr;
    c.lineWidth = P.HW;
    P.line(x, y0, x, y1);
  }

  // ---------- 0 · hook ----------
  private backHook(P: Painter, t: number) {
    if (t >= 7.5) return;
    const pal = P.pal;
    const c = P.ctx;
    // three prompts, answered faster each time
    for (const g of GATES) {
      const drop = eO(seg(t, g.drop, g.drop + 0.12));
      const lift = eIO(seg(t, g.lift, g.lift + 0.14));
      if (drop <= 0 || lift >= 1) continue;
      P.stroke(pal.ink, 1, P.BW);
      P.line(g.x, lerp(GATE_TOP, GATE_BOT, lift), g.x, lerp(GATE_TOP, GATE_BOT, drop));
      const la = seg(t, g.drop + 0.04, g.drop + 0.16) * (1 - seg(t, g.lift, g.lift + 0.12));
      this.label(P, 'Allow? [Y/n]', g.x, GATE_TOP - 30, { align: 'center', alpha: la });
      if (t > g.lift - 0.24) this.label(P, 'y', g.x + P.measure('Allow? [Y/n]', LBL) / 2 + 14, GATE_TOP - 30, { color: pal.muted, alpha: la });
    }
    // the fourth prompt goes unread: it dissolves while the agents walk straight through it
    const od = eO(seg(t, OFF_DROP, OFF_DROP + 0.12));
    const dis = seg(t, 3.78, 4.2);
    if (od > 0 && dis < 1) {
      const gap = lerp(0, 16, eO(dis));
      if (gap > 0.2) c.setLineDash([Math.max(1.5, 16 - gap), gap]);
      P.stroke(pal.ink, 1 - eI(dis), P.BW);
      P.line(OFF_X, GATE_TOP, OFF_X, lerp(GATE_TOP, GATE_BOT, od));
      c.setLineDash([]);
      this.label(P, 'Allow? [Y/n]', OFF_X, GATE_TOP - 30, { align: 'center', alpha: seg(t, OFF_DROP + 0.04, OFF_DROP + 0.16) * (1 - seg(t, 3.78, 4.05)) });
    }
    // instructions: a quiet line the agents drift straight over
    const ia = seg(t, 4.95, 5.3) * (1 - seg(t, 6.95, 7.35));
    if (ia > 0) {
      const draw = eO(seg(t, 4.95, 5.5));
      c.setLineDash([3, 7]);
      P.stroke(pal.ink, 0.6 * ia, P.HW);
      P.line(INSTR_X, CY - 240, INSTR_X, lerp(CY - 240, CY + 240, draw));
      c.setLineDash([]);
      this.label(P, 'AGENTS.md', INSTR_X, GATE_TOP - 30, { align: 'center', color: pal.muted, alpha: ia * seg(t, 5.1, 5.45) });
    }
  }

  private frontHook(P: Painter, t: number) {
    if (t >= 17.4) return;
    const pal = P.pal;
    const c = P.ctx;

    // auto-mode: a dashed classifier gate, the model behind it a lens
    const ca = seg(t, 7.3, 7.65) * (1 - seg(t, 9.25, 9.65));
    if (ca > 0) {
      const yEnd = lerp(CLS_Y0, CLS_Y1, eO(seg(t, 7.3, 7.8)));
      P.stroke(pal.ink, 0.9 * ca, P.BW);
      for (let y = CLS_Y0; y < yEnd; y += CLS_DASH + CLS_GAP) P.line(CLS_X, y, CLS_X, Math.min(y + CLS_DASH, yEnd));
      const lr = 13 * eO(seg(t, 7.45, 7.8));
      const ly = CLS_Y0 - 28;
      if (lr > 0.1) {
        P.stroke(pal.ink, 0.6 * ca, P.HW);
        P.line(CLS_X, ly + lr, CLS_X, CLS_Y0);
        c.setLineDash([3, 4]);
        P.stroke(pal.ink, 0.9 * ca, P.HW);
        P.circle(CLS_X, ly, lr);
        c.setLineDash([]);
      }
      this.label(P, 'classifier', CLS_X, ly - 38, { align: 'center', color: pal.muted, alpha: ca * seg(t, 7.45, 7.8) });
      // each ordinary probe lands on a dash and is turned back
      for (const p of PROBES) {
        const u = seg(t, p.t + PROBE_HIT, p.t + PROBE_HIT + 0.45);
        if (u <= 0 || u >= 1) continue;
        P.stroke(pal.ink, (1 - u) * ca, P.BW * 1.6);
        P.line(CLS_X, CY + p.y - 18, CLS_X, CY + p.y + 18);
        this.ripple(P, CLS_X, CY + p.y, t, p.t + PROBE_HIT, 0.45, 6, 24, pal.ink, 0.55 * ca);
      }
    }

    // hooks: settings.json, a rule inside the agents' own reach
    if (t >= 9.15 && t < 12.3) {
      const f = this.frameA(t);
      const draw = eO(seg(t, 9.2, 9.7));
      const fr = eO(seg(t, FRACTURE, FRACTURE + 0.9));
      const fade = 1 - seg(t, 11.6, 12.25);
      const red = seg(t, FRACTURE - 0.05, FRACTURE + 0.08);
      const x0 = f.cx - RULE_HALF;
      const y0 = f.cy + RULE_Y;
      const n = 5;
      const segW = (2 * RULE_HALF) / n;
      for (let j = 0; j < n; j++) {
        const a = x0 + j * segW;
        const b = Math.min(x0 + (j + 1) * segW, x0 + 2 * RULE_HALF * draw);
        if (b <= a) continue;
        const h = hash01(j + 5);
        const dx = (j - 2) * 9 * fr;
        const dy = (h - 0.5) * 34 * fr;
        const rot = (h - 0.5) * 0.5 * fr;
        const gap = 5 * fr;
        const mx = (a + b) / 2 + dx;
        const my = y0 + dy;
        const hw = (b - a) / 2 - gap;
        P.stroke(mix(pal.ink, pal.bad, red), fade, P.BW * 1.15);
        P.line(mx - Math.cos(rot) * hw, my - Math.sin(rot) * hw, mx + Math.cos(rot) * hw, my + Math.sin(rot) * hw);
      }
      const la = seg(t, 9.4, 9.75) * (1 - seg(t, FRACTURE - 0.1, FRACTURE + 0.05));
      this.label(P, 'settings.json', x0, y0 - 28, { color: pal.muted, alpha: la });
      this.label(P, 'rm settings.json', x0, y0 - 28, { color: pal.bad, alpha: seg(t, FRACTURE + 0.15, FRACTURE + 0.35) * fade });
    }

    const am = this.amber;

    // the real key sits inside, and the agents brush it
    this.label(P, 'sk_live_••94a', am.x, am.y + 32, { align: 'center', color: pal.accentInk, alpha: seg(t, 12.1, 12.5) * (1 - seg(t, 14.4, 14.8)) });
    for (const tt of TOUCH) this.ripple(P, am.x, am.y, t, tt, 0.5, 9, 26, pal.bad, 0.85);

    // calls leave straight through the bare wall, along a wire nothing guards
    const ua = seg(t, 13.55, 13.85) * (1 - seg(t, 16.95, 17.35));
    if (ua > 0) {
      const g = L1;
      const retract = eIO(seg(t, 16.55, 17.25));
      const reach = eO(seg(t, 13.55, 14.05)) * (1 - retract);
      const p0 = polar(g, UA, g.R + 6);
      const p1 = polar(g, UA, lerp(g.R + 6, g.R + U_END - 12, reach));
      P.stroke(pal.ink, 0.45 * ua, P.HW);
      P.line(p0.x, p0.y, p1.x, p1.y);
      const e = polar(g, UA, g.R + U_END);
      const ea = ua * (1 - retract);
      P.stroke(pal.ink, 0.75 * ea * seg(t, 13.9, 14.15), P.HW);
      P.circle(e.x, e.y, 11);
      this.label(P, 'pastebin.com', e.x + 24, e.y, { color: pal.muted, alpha: seg(t, 14.0, 14.35) * ea });
      for (const pt of PKT_T) {
        const u = seg(t, pt, pt + 0.75);
        if (u <= 0 || u >= 1) continue;
        const q = polar(g, UA, lerp(g.R - 70, g.R + U_END - 12, smooth(u)));
        P.fill(pal.ink, ua * (1 - seg(u, 0.85, 1)));
        P.disc(q.x, q.y, 3.6);
      }
    }
  }

  // ---------- 1 · flip ----------
  private frontFlip(P: Painter, t: number) {
    if (t < POP || t > 57.78) return;
    const pal = P.pal;
    const am = this.amber;

    // the rail and its detent around the control, outside
    if (t < SEATED) {
      // Drawn on around the detent the control is about to seat in.
      const d = this.detentOf(L1);
      const grow = eO(seg(t, POP + 0.1, SEATED));
      const close = lerp(14, 9, eO(seg(t, SEATED - 0.3, SEATED)));
      this.rail(P, d.x, d.y, 70 * grow, 60 * grow, close, seg(t, POP + 0.1, POP + 0.5));
    } else {
      // It lifts while the control rides the rim through the rewind and forks, and returns with the primary computer.
      const ra = t < FORK0 ? 1 - seg(t, 47.54, 47.88) : seg(t, 53.18, 53.78) * (1 - seg(t, 57.13, 57.63));
      this.rail(P, am.x, am.y, 70, 60, 9, ra);
    }

    // two peer computers, side by side
    if (t >= 20.1 && t < 25.4) {
      const out = 1 - seg(t, 24.9, 25.3);
      const row = L2A.y + L2A.R + 44;
      this.label(P, 'macOS', L2A.x, row, { align: 'center', color: pal.muted, alpha: seg(t, 20.5, 21.0) * out });
      this.label(P, 'Linux', L2B.x, row, { align: 'center', color: pal.muted, alpha: seg(t, 20.9, 21.4) * out });
      this.label(P, 'worker', L2B.x, L2B.y - L2B.R + 42, { align: 'center', color: pal.muted, alpha: seg(t, 20.6, 21.1) * out });
    }
    if (t >= 20.1 && t < 30.45) {
      const g = this.geoA(t);
      this.label(P, 'main', g.x, g.y - g.R + 42, { align: 'center', color: pal.muted, alpha: seg(t, 20.2, 20.7) * (1 - seg(t, 30.0, 30.4)) });
    }
    // full power inside, no reach outside
    if (t >= T_TYPE && t < 30.4) {
      const g = this.geoA(t);
      const cmd = '$ sudo pkill silo';
      P.typeText(cmd, g.x - P.measure(cmd, CMD) / 2, g.y - g.R + 88, T_TYPE, 20, t, { size: CMD, alpha: 1 - seg(t, 29.95, 30.35) });
    }
  }

  // ---------- 1 · inside the computers ----------
  private frontComputers(P: Painter, t: number) {
    if (t < T_DIA || t > 25.4) return;
    const pal = P.pal;
    const ink = pal.ink;
    const c = P.ctx;
    const out = 1 - seg(t, 24.85, 25.3);

    // Linux: four services and their links, with traffic running between them
    const B = L2B;
    const da = seg(t, T_DIA, T_DIA + 0.4) * out;
    if (da > 0) {
      DIA_E.forEach(([a, b], j) => {
        const u = eO(seg(t, T_DIA + 0.15 + j * 0.08, T_DIA + 0.6 + j * 0.08));
        if (u <= 0) return;
        const p = DIA_N[a];
        const q = DIA_N[b];
        P.stroke(ink, 0.5 * out, P.HW);
        P.line(B.x + p.x, B.y + p.y, B.x + lerp(p.x, q.x, u), B.y + lerp(p.y, q.y, u));
      });
      const ta = seg(t, T_DIA + 0.8, T_DIA + 1.1) * out;
      if (ta > 0) {
        DIA_E.forEach(([a, b], j) => {
          let s = ((t - T_DIA) * 0.85 + hash01(j + 3) * 2) % 2;
          if (s > 1) s = 2 - s;
          const u = smooth(s);
          const p = DIA_N[a];
          const q = DIA_N[b];
          P.fill(ink, ta);
          P.disc(B.x + lerp(p.x, q.x, u), B.y + lerp(p.y, q.y, u), 3);
        });
      }
      DIA_N.forEach((n, j) => {
        const s = click(seg(t, T_DIA + j * 0.09, T_DIA + 0.35 + j * 0.09));
        if (s <= 0) return;
        const pulse = 1 + 0.14 * Math.max(0, Math.sin((t - T_DIA) * 3.1 + j * 1.7)) ** 6;
        P.fill(pal.paper, out);
        P.disc(B.x + n.x, B.y + n.y, 10 * s * pulse);
        P.stroke(ink, out, P.BW);
        P.circle(B.x + n.x, B.y + n.y, 10 * s * pulse);
      });
    }

    // macOS: the agent's own screen, and its own pointer on it
    const g = this.geoA(t);
    const X = (x: number) => g.x + x;
    const Y = (y: number) => g.y + y;
    const sa = seg(t, T_SCR, T_SCR + 0.3) * out;
    if (sa > 0) {
      const u = eO(seg(t, T_SCR, T_SCR + 0.6));
      P.fill(pal.paper, 0.9 * sa);
      if (u >= 1) {
        c.beginPath();
        c.roundRect(X(SCR.x0), Y(SCR.y0), SCR.x1 - SCR.x0, SCR.y1 - SCR.y0, 7);
        c.fill();
      }
      P.stroke(ink, out, P.BW);
      this.drawRoundRectPartial(P, X(SCR.x0), Y(SCR.y0), SCR.x1 - SCR.x0, SCR.y1 - SCR.y0, 7, u);
      const ca = seg(t, T_SCR + 0.45, T_SCR + 0.8) * out;
      if (ca > 0) {
        P.stroke(ink, 0.5 * ca, P.HW);
        P.line(X(SCR.x0), Y(SCR.y0 + 22), X(SCR.x1), Y(SCR.y0 + 22));
        for (let k = 0; k < 3; k++) P.circle(X(SCR.x0 + 14 + k * 12), Y(SCR.y0 + 11), 3);
        P.stroke(pal.line, ca, P.BW * 2.2);
        c.lineCap = 'round';
        P.line(X(SCR.x0 + 18), Y(-26), X(SCR.x0 + 138), Y(-26));
        P.line(X(SCR.x0 + 18), Y(-6), X(SCR.x0 + 102), Y(-6));
        c.lineCap = 'butt';
        // a button, pressed by the agent's pointer and answered with a tick
        const press = win(t, T_PRESS, T_PRESS + 0.04, T_PRESS + 0.1, T_PRESS + 0.2);
        const done = seg(t, T_PRESS + 0.23, T_PRESS + 0.33);
        const s = 1 - 0.06 * press;
        const bx = X((BTN.x0 + BTN.x1) / 2);
        const by = Y((BTN.y0 + BTN.y1) / 2);
        const bw = (BTN.x1 - BTN.x0) * s;
        const bh = (BTN.y1 - BTN.y0) * s;
        P.stroke(mix(ink, pal.ok, done), ca, P.BW);
        c.beginPath();
        c.roundRect(bx - bw / 2, by - bh / 2, bw, bh, 4);
        c.stroke();
        P.check(bx, by, 15, pal.ok, ca, seg(t, T_PRESS + 0.28, T_PRESS + 0.5));
      }
    }
    const pa = seg(t, T_SCR + 0.65, T_SCR + 0.9) * out;
    if (pa > 0) {
      const path: Pt[] = [
        { x: -70, y: 38 },
        { x: 54, y: 31 },
        { x: 54, y: 31 },
        { x: -30, y: 44 },
        { x: -80, y: 8 },
      ];
      const times = [23.15, 23.95, 24.15, 24.55, 24.9];
      let p = path[0];
      for (let j = 1; j < path.length; j++) {
        if (t <= times[j - 1]) break;
        const u = eIO(seg(t, times[j - 1], times[j]));
        p = { x: lerp(path[j - 1].x, path[j].x, u), y: lerp(path[j - 1].y, path[j].y, u) };
      }
      this.ripple(P, X(p.x), Y(p.y), t, T_PRESS + 0.02, 0.36, 4, 18, ink, 0.7 * out);
      this.pointer(P, X(p.x), Y(p.y), 0.9, pa);
    }
  }

  // ---------- 2 · edge ----------
  private backEdge(P: Painter, t: number) {
    if (t < 31.28 || t > EDGE_OUT1) return;
    const g = this.geoA(t);
    const out = 1 - seg(t, EDGE_OUT0, EDGE_OUT1);
    const c = P.ctx;
    for (let j = 0; j < 2; j++) {
      const r = eIO(seg(t, ROUTE_T[j], ROUTE_T[j] + 0.75));
      if (r <= 0) continue;
      const D = lerp(g.R, DEND, r);
      P.stroke(P.pal.ink, 0.45 * out, P.HW);
      const p = polar(g, RA[j], g.R + 8);
      const q = polar(g, RA[j], D);
      P.line(p.x, p.y, q.x, q.y);
      const na = seg(r, 0.9, 1) * out;
      if (na > 0) {
        const e = polar(g, RA[j], DEND);
        P.stroke(P.pal.ink, 0.75 * na, P.HW);
        P.circle(e.x, e.y, 11);
      }
    }
    // the vault, outside, above the gate it serves
    const va = seg(t, 33.78, 34.18) * (1 - seg(t, 37.88, 38.38));
    if (va > 0) {
      const gp = this.gate(g, 0);
      const vy = gp.y - 150;
      c.setLineDash([2, 6]);
      P.stroke(P.pal.ink, 0.4 * va, P.HW);
      P.line(gp.x, vy + 17, gp.x, gp.y - 12);
      c.setLineDash([]);
    }
  }

  private frontEdge(P: Painter, t: number) {
    if (t < 31.28 || t > EDGE_OUT1) return;
    const g = this.geoA(t);
    const out = 1 - seg(t, EDGE_OUT0, EDGE_OUT1);
    const pal = P.pal;
    const c = P.ctx;

    // labels of the two services
    const labels = ['api.github.com', 'pastebin.com'];
    for (let j = 0; j < 2; j++) {
      const e = polar(g, RA[j], DEND);
      this.label(P, labels[j], e.x + 24, e.y, { color: pal.muted, alpha: seg(t, ROUTE_T[j] + 0.6, ROUTE_T[j] + 0.95) * out });
    }
    // gate ticks: where the rules act on the edge
    for (let j = 0; j < 2; j++) {
      const ga = seg(t, j === 0 ? 34.08 : 38.38, j === 0 ? 34.38 : 38.68) * out;
      if (ga <= 0) continue;
      const red = j === 1 ? seg(t, ST_HIT, ST_HIT + 0.1) * (1 - seg(t, 40.48, 40.88)) : 0;
      const p = polar(g, RA[j], g.R - 10);
      const q = polar(g, RA[j], g.R + 10);
      P.stroke(mix(pal.ink, pal.bad, red), ga, red > 0 ? P.BW * 1.8 : P.BW);
      P.line(p.x, p.y, q.x, q.y);
    }

    // the placeholder becomes the key only once it is past the gate, and strips back on the way in
    const tokA = 1 - seg(t, 38.03, 38.38);
    const appear = click(seg(t, 31.63, 31.98));
    if (appear > 0 && tokA > 0) {
      const p = polar(g, RA[0], this.tokenD(t, g));
      const fill = eO(seg(t, 35.18, 35.48)) * (1 - seg(t, 37.58, 37.83));
      const r = 9 * appear;
      if (fill > 0) {
        P.fill(pal.accent, tokA);
        P.disc(p.x, p.y, r * fill);
      }
      if (fill < 0.5) c.setLineDash([3, 3]);
      P.stroke(mix(pal.ink, pal.accent, fill), tokA, P.BW);
      P.circle(p.x, p.y, r);
      c.setLineDash([]);
      // agents stumble onto it: a reference to nothing they can use
      for (const tt of [33.53, 33.93]) this.ripple(P, p.x, p.y, t, tt, 0.5, 11, 28, pal.ink, 0.6 * tokA);
      // inside, the agents only ever see the reference
      const inA = seg(t, 31.88, 32.28) * (1 - seg(t, 34.33, 34.58)) * tokA;
      this.label(P, 'silo_ref_9f2a', p.x - 32, p.y, { align: 'right', color: pal.muted, alpha: inA });
      // past the gate, outside, the reference is swapped for the key, and back on the way in
      const anchor = polar(g, RA[0], g.R + 34);
      const ax = anchor.x + 22;
      const ay = anchor.y + 32;
      const outA = seg(t, 34.48, 34.73) * (1 - seg(t, 37.83, 38.18)) * out;
      if (t < 37.58) P.flipText('silo_ref_9f2a', 'sk_live_••94a', ax, ay, 35.23, t, { alpha: outA, size: LBL, from: pal.muted, to: pal.accentInk });
      else P.flipText('sk_live_••94a', 'silo_ref_9f2a', ax, ay, 37.58, t, { alpha: outA, size: LBL, from: pal.accentInk, to: pal.muted });
    }
    // the vault and its impulse into the gate
    const va = seg(t, 33.78, 34.18) * (1 - seg(t, 37.88, 38.38)) * out;
    if (va > 0) {
      const gp = this.gate(g, 0);
      const vy = gp.y - 150;
      P.fill(pal.paper, va);
      c.fillRect(gp.x - 16, vy - 16, 32, 32);
      P.stroke(pal.ink, va, P.BW);
      c.strokeRect(gp.x - 16, vy - 16, 32, 32);
      P.circle(gp.x, vy, 6);
      const iu = seg(t, 34.88, 35.18);
      if (iu > 0 && iu < 1) {
        const y1 = vy + 17;
        const y2 = gp.y - 10;
        P.stroke(pal.accent, 1, P.BW * 1.4);
        P.line(gp.x, lerp(y1, y2, eI(Math.max(0, iu - 0.35))), gp.x, lerp(y1, y2, eI(iu)));
      }
      this.ripple(P, gp.x, gp.y, t, 35.18, 0.6, 9, 28, pal.accent, 1);
    }
    // the allowed service answers
    const e0 = polar(g, RA[0], DEND);
    this.label(P, '200', e0.x, e0.y - 32, { align: 'center', color: pal.ok, alpha: seg(t, 36.63, 36.93) * (1 - seg(t, 37.88, 38.28)) });

    // block a host: the outbound stream reaches nothing
    const g1 = polar(g, RA[1], g.R + 60);
    this.label(P, '0 B', g1.x, g1.y - 26, { align: 'center', color: pal.bad, alpha: seg(t, ST_HIT + 0.05, ST_HIT + 0.35) * out });

    // a reply coming back waits at the gate, is checked in its own small computer, then enters
    if (t >= CHK_T0 && t < CHK_T1) {
      const ka = seg(t, CHK_T0 + 0.05, CHK_T0 + 0.45) * out;
      const gp = polar(g, RA[0], g.R + 16);
      const dx = CHK.x - gp.x;
      const dy = CHK.y - gp.y;
      const L = Math.hypot(dx, dy);
      const end = { x: CHK.x - (dx / L) * (CHK.R + 8), y: CHK.y - (dy / L) * (CHK.R + 8) };
      const start = { x: gp.x + (dx / L) * 16, y: gp.y + (dy / L) * 16 };
      const draw = eO(seg(t, 40.03, 40.43));
      c.setLineDash([3, 6]);
      P.stroke(pal.ink, 0.5 * ka, P.HW);
      P.line(start.x, start.y, lerp(start.x, end.x, draw), lerp(start.y, end.y, draw));
      c.setLineDash([]);

      let pos: Pt | null = null;
      let color = pal.ink;
      let rr = 5;
      if (t >= 40.03 && t < 40.68) pos = polar(g, RA[0], lerp(DEND - 14, g.R + 16, eIO(seg(t, 40.03, 40.53))));
      else if (t >= 40.68 && t < 41.38) {
        const u = eIO(seg(t, 40.68, 41.03));
        pos = { x: lerp(gp.x, CHK.x, u), y: lerp(gp.y, CHK.y, u) };
        rr = 5 * (1 - seg(t, 40.93, 41.06));
      } else if (t >= 41.38 && t < 41.68) {
        const u = eIO(seg(t, 41.38, 41.68));
        pos = { x: lerp(CHK.x, gp.x, u), y: lerp(CHK.y, gp.y, u) };
        color = pal.ok;
        rr = 5 * seg(t, 41.38, 41.48);
      } else if (t >= 41.68 && t < 42.08) {
        pos = polar(g, RA[0], lerp(g.R + 16, g.R - 80, eIO(seg(t, 41.68, 42.03))));
        color = pal.ok;
        rr = 5 * (1 - seg(t, 41.88, 42.08));
      }
      const pa = seg(t, 40.03, 40.13) * out;
      if (pos && rr > 0.05) {
        P.fill(color, pa);
        P.disc(pos.x, pos.y, rr);
      }
      // the reply waits at the gate while the check starts
      const wa = win(t, 40.48, 40.53, 40.68, 40.78) * out;
      if (wa > 0) {
        c.setLineDash([4, 4]);
        c.lineDashOffset = -t * 30;
        P.stroke(pal.ink, 0.6 * wa, P.HW);
        P.circle(gp.x, gp.y, 13);
        c.setLineDash([]);
        c.lineDashOffset = 0;
      }
      this.ripple(P, gp.x, gp.y, t, 40.53, 0.5, 8, 24, pal.accent, 0.85 * out);
      // the check computer flashes green and ticks
      this.ripple(P, CHK.x, CHK.y, t, 41.03, 0.6, CHK.R + 2, CHK.R + 18, pal.ok, 0.85 * out);
      P.check(CHK.x, CHK.y, 30, pal.ok, (1 - seg(t, 41.63, 41.88)) * out, seg(t, 41.03, 41.3));
    }
  }

  // ---------- 2 · record ----------
  private frontRecord(P: Painter, t: number) {
    if (t < 42.18 || t > 47.83) return;
    const pal = P.pal;
    const c = P.ctx;
    const g = this.geoA(t);
    const al = 1 - seg(t, 47.28, 47.78);
    const receipt = eIO(seg(t, 45.03, 45.68));

    // the outside record: a quiet spine nothing inside can reach
    const grow = eIO(seg(t, 42.23, 42.88));
    this.spine(P, SPINE_X, SPINE_Y0, lerp(SPINE_Y0, SPINE_Y1, grow), al * (1 - 0.6 * receipt));

    // each disk change and network call crosses from the boundary to the record
    for (const e of REC_EVENTS) {
      if (t < e.t || t > e.t + 0.55) continue;
      const u = seg(t, e.t, e.t + 0.3);
      const fa = 1 - seg(t, e.t, e.t + 0.55);
      const dy = e.y - g.y;
      const x0 = g.x + Math.sqrt(Math.max(0, g.R * g.R - dy * dy));
      P.stroke(pal.ink, 0.25 * fa * al, P.HW);
      P.line(x0, e.y, SPINE_X, e.y);
      P.stroke(pal.ink, 0.85 * fa * al, P.BW);
      P.line(x0, e.y, x0 + 9, e.y);
      if (u < 1) {
        P.fill(pal.ink, al);
        P.disc(lerp(x0, SPINE_X, eIO(u)), e.y, 3);
      }
    }
    // the ticks it builds; the named ones become the receipt
    for (const e of REC_EVENTS) {
      const ta = e.t + 0.3;
      if (t < ta) break;
      const len = e.len * click(seg(t, ta, ta + 0.3));
      const a = e.label ? al : al * 0.6 * (1 - seg(t, 45.03, 45.48));
      if (a <= 0.004) continue;
      P.stroke(pal.ink, a, e.label ? P.BW : P.HW);
      P.line(SPINE_X, e.y, SPINE_X + len, e.y);
      if (e.label) this.label(P, e.label, SPINE_X + 46, e.y, { color: mix(pal.muted, pal.ink, receipt), alpha: a * seg(t, ta + 0.1, ta + 0.4) });
    }
    // receipt: a top rule, and one matching rule that closes it
    const rr = eIO(seg(t, 45.18, 45.68));
    if (rr > 0) {
      P.stroke(pal.ink, al, P.BW);
      P.line(SPINE_X, RECEIPT_TOP, lerp(SPINE_X, SPINE_X + RECEIPT_W, rr), RECEIPT_TOP);
    }
    const tr = eIO(seg(t, 45.38, 45.88));
    if (tr > 0) {
      const yb = ROWS[2] + 32;
      P.stroke(pal.ink, al, P.BW);
      P.line(SPINE_X, yb, lerp(SPINE_X, SPINE_X + RECEIPT_W, tr), yb);
    }

    // ci.yml on the record runs across to the claim inside and strikes it through
    const va = 1 - seg(t, 47.03, 47.33);
    const vg = eIO(seg(t, 46.18, 46.63));
    if (vg > 0 && va > 0) {
      const cy = g.y + ECHO_DY;
      const ex = g.x + this.echo.width / 2 + 16;
      const x1 = SPINE_X - 10;
      const x2 = lerp(x1, ex, vg);
      const y2 = lerp(ROWS[2], cy, vg);
      P.stroke(pal.bad, va * al, P.HW * 1.15);
      P.line(x1, ROWS[2], x2, y2);
      P.fill(pal.bad, va * al);
      P.disc(x2, y2, 3.2);
      const sg = eIO(seg(t, 46.63, 46.93));
      if (sg > 0) {
        const xa = g.x - this.echo.width / 2 - 12;
        const xb = g.x + this.echo.width / 2 + 12;
        P.stroke(pal.bad, va * al, P.BW * 1.3);
        P.line(xa, cy, lerp(xa, xb, sg), cy);
      }
    }
    c.globalAlpha = 1;
  }

  // ---------- 3 · scale ----------
  private frontScale(P: Painter, t: number) {
    if (t < 47.68 || t > 52.28) return;
    const pal = P.pal;
    const c = P.ctx;
    const g = this.geoA(t);
    const fadeCk = 1 - seg(t, FORK0 - 0.2, FORK0 + 0.3);
    const ang = this.orbitAngle(t);
    // checkpoint ticks and their names
    if (fadeCk > 0) {
      for (let j = 0; j < 3; j++) {
        const f = click(seg(t, CKT[j], CKT[j] + 0.25));
        if (f <= 0) continue;
        const rewound = j === 2 ? 1 - 0.65 * seg(t, RW0 + 0.3, RW1) : 1;
        P.stroke(pal.ink, fadeCk * 0.9 * rewound, P.BW);
        const p = polar(g, CKA[j], g.R + 5);
        const q = polar(g, CKA[j], g.R + 5 + 10 * f);
        P.line(p.x, p.y, q.x, q.y);
        const l = polar(g, CKA[j], g.R + 56);
        const hi = j === 1 ? win(t, RW1 - 0.3, RW1, FORK0 - 0.2, FORK0 + 0.3) : 0;
        this.label(P, `ck-0${j + 1}`, l.x, l.y, {
          align: 'center',
          color: mix(pal.muted, pal.accentInk, hi),
          alpha: seg(t, CKT[j] + 0.05, CKT[j] + 0.3) * fadeCk * rewound,
        });
      }
    }
    // the rewind: one swift sweep back through the computer
    const ru = seg(t, RW0 - 0.05, RW1 + 0.4);
    if (ru > 0 && ru < 1) {
      const a1 = ang;
      const a0 = CKA[2];
      const glow = 1 - seg(t, RW1, RW1 + 0.4);
      c.save();
      c.globalAlpha = 0.1 * glow;
      c.fillStyle = css(pal.accent);
      c.beginPath();
      c.moveTo(g.x, g.y);
      c.arc(g.x, g.y, g.R - 4, Math.min(a0, a1), Math.max(a0, a1));
      c.closePath();
      c.fill();
      c.restore();
      P.stroke(pal.accent, 0.9 * glow, P.BW);
      const e = polar(g, a1, g.R + 24);
      P.line(g.x, g.y, e.x, e.y);
      P.stroke(pal.accent, 0.85 * glow, P.BW * 1.6);
      c.lineCap = 'round';
      c.beginPath();
      c.arc(g.x, g.y, g.R + 24, Math.min(a0, a1), Math.max(a0, a1));
      c.stroke();
      c.lineCap = 'butt';
    }
    this.ripple(P, this.amber.x, this.amber.y, t, RW0 - 0.05, 0.4, 8, 24, pal.accent, 1);
    // forks branch from the restored checkpoint
    const bg = eIO(seg(t, FORK0 + 0.7, FORK0 + 1.4)) * (1 - eIO(seg(t, 51.58, 52.08)));
    if (bg > 0) {
      for (let o = 0; o < 3; o++) {
        const f = this.forkGeo(o, t);
        const topY = f.y - f.R - 12;
        const ex = lerp(STEM.x, f.x, bg);
        const ey = lerp(STEM.y + 10, topY, bg);
        P.stroke(pal.ink, 0.55, P.HW);
        P.line(STEM.x, STEM.y + 10, ex, ey);
        P.fill(pal.ink, 0.85);
        P.disc(ex, ey, 3);
      }
    }
  }

  // ---------- 3 · extensions and the record they share ----------
  private frontEnding(P: Painter, t: number) {
    if (t < 53.68 || t > 57.78) return;
    const pal = P.pal;
    const c = P.ctx;
    const fade = 1 - seg(t, 57.13, 57.63);
    const am = this.amber;

    // the outside record nothing inside can edit
    const sa = seg(t, 53.83, 54.48) * fade;
    if (sa > 0) {
      this.spine(P, XSPINE_X, XSPINE_Y0, XSPINE_Y1, 0.85 * sa);
      for (let k = 0; k < 19; k++) {
        const ty = XSPINE_Y0 + 18 + k * 24;
        const len = (9 + hash01(k + 400) * 16) * click(seg(t, 53.93 + k * 0.04, 54.23 + k * 0.04));
        if (len <= 0) continue;
        const breathe = 0.75 + 0.25 * Math.sin(t * 1.1 - k * 0.75);
        P.stroke(pal.ink, 0.5 * sa * breathe, P.HW);
        P.line(XSPINE_X, ty, XSPINE_X + len, ty);
      }
    }

    // each extension computer keeps its own control, silent on its own rail
    for (let j = 0; j < 2; j++) {
      const ma = seg(t, MINI_T[j], MINI_T[j] + 0.3) * fade;
      if (ma <= 0) continue;
      const e = EXT[j];
      const a = MINI_A[j];
      const cs = Math.cos(a);
      const sn = Math.sin(a);
      const p0 = polar(e, a, e.R + 10);
      const p1 = polar(e, a, e.R + 48);
      P.stroke(pal.ink, 0.75 * ma, P.HW);
      P.line(p0.x, p0.y, p1.x, p1.y);
      P.stroke(pal.ink, ma, P.BW);
      for (const sgn of [-1, 1]) {
        const q = polar(e, a, e.R + 29 + sgn * 7);
        P.line(q.x + sn * 6, q.y - cs * 6, q.x - sn * 6, q.y + cs * 6);
      }
      const b = polar(e, a, e.R + 29);
      P.fill(pal.accent, fade);
      P.disc(b.x, b.y, 4.8 * click(seg(t, MINI_T[j], MINI_T[j] + 0.35)));
    }

    // the same record, read by each extension and by the primary computer: every connector spans
    // its whole length from the start, so it always ends on the record, and a query runs along it
    const mainDet = this.detentOf(MAIN, MAIN_OFF);
    const reads: [Pt, number][] = [
      [{ x: EXT[0].x + EXT[0].R + 8, y: EXT[0].y }, READ_T[0]],
      [{ x: EXT[1].x + EXT[1].R + 8, y: EXT[1].y }, READ_T[1]],
      [{ x: mainDet.x + 68, y: mainDet.y }, READ_T[2]],
    ];
    for (const [a, t0] of reads) {
      const ca = seg(t, t0, t0 + 0.4) * fade;
      if (ca <= 0) continue;
      const bx = XSPINE_X - 4;
      c.setLineDash([3, 6]);
      P.stroke(pal.ink, 0.5 * ca, P.HW);
      P.line(a.x, a.y, bx, a.y);
      c.setLineDash([]);
      const qu = seg(t, t0, t0 + 0.6);
      if (qu > 0 && qu < 1) {
        P.fill(pal.ink, fade);
        P.disc(lerp(a.x, bx, eIO(qu)), a.y, 3);
      }
      P.fill(pal.ink, 0.85 * fade * seg(t, t0 + 0.5, t0 + 0.7));
      P.disc(XSPINE_X, a.y, 3.2);
      const ru = seg(t, t0 + 0.9, t0 + 1.7);
      if (ru > 0 && ru < 1) {
        P.fill(pal.ink, fade);
        P.disc(lerp(bx, a.x, eIO(ru)), a.y, 3);
      }
    }

    // access is allowed only by the primary's rules, or by the person: its control pulses once
    this.ripple(P, am.x, am.y, t, AUTH_T, 1.35, 11, 56, pal.accent, fade);
  }

  // ---------- 4 · close ----------
  private frontClose(P: Painter, t: number) {
    if (t < 59.58) return;
    const pal = P.pal;
    const base = MC.y + 3 * K_MARK + strokeOf(K_MARK) / 2;
    P.text('Silo', MC.x, base + 82, { align: 'center', face: 'sans', size: 64, weight: 600, ls: -0.01, alpha: eO(seg(t, 59.63, 60.33)), halo: false });
    P.text('Free and open source', MC.x, base + 142, { align: 'center', size: 24, color: pal.muted, alpha: eO(seg(t, 59.98, 60.68)), halo: false });
    if (this.options.exportMode) {
      P.text('silo.amontlabs.com', MC.x, base + 186, { align: 'center', size: 24, color: pal.accentInk, alpha: eO(seg(t, 60.33, 61.03)), halo: false });
    }
  }

  // =====================================================================================
  // The idle poster: the living swarm inside its boundary, left of centre, quiet 3:2:1 guard
  // echoes, and the amber control in its detent outside, reacting to the pointer before play.
  // =====================================================================================
  drawPoster(P: Painter, motionT: number, fieldImg: HTMLCanvasElement | null, pointer?: StagePointer | null) {
    this.pal = P.pal;
    this.weigh(P);
    const pal = P.pal;
    const c = P.ctx;
    const m = motionT;
    const ptrPresence = pointer ? pointer.presence : 0;

    for (const mb of this.mem) mb.on = false;
    for (const s of this.sw) s.on = false;

    const mem = this.mem[0];
    mem.on = true;
    mem.set(POSTER);
    mem.flex.reset(m);
    mem.alpha = 1;
    mem.start = 0;
    mem.sweep = TAU;
    mem.offK = 1;
    mem.color = null;
    mem.lw = 0;
    mem.round = false;
    mem.union = false;
    mem.moat = true;

    const ax = POSTER.x + POSTER.R + DETENT;
    const controlPt: Pt = { x: ax, y: POSTER.y };

    // A calm surge toward the outside control, which steps aside while the pointer plays.
    const period = 5.6;
    const n = Math.floor(m / period);
    const local = m - n * period;
    const ambient = 1 - ptrPresence * 0.85;
    const lean = Math.max(0, Math.sin(Math.min(1, local / 1.7) * Math.PI)) ** 2 * ambient;
    if (lean > 0.004) {
      mem.flex.bulges.push({ a: 0, w: 0.2, amp: 4.8 * lean });
      mem.flex.ripples.push({ a: 0, t0: n * period + 1.7, amp: 2.8 * ambient, d: 5, w: 15 });
    }

    const s = this.sw[0];
    s.on = true;
    s.alpha = 1;
    s.uniform = 0;
    s.seeds = this.seedsA;
    s.size.fill(1);
    s.col.fill(0);
    s.frame = {
      cx: POSTER.x,
      cy: POSTER.y,
      R: POSTER.R,
      phi: m * 0.56 * this.calm,
      phase: 0,
      flow: 0.062,
      lim: 0.965,
      band: 0.075,
      stretch: 1,
      lean: { dx: 1, dy: 0, w: 0.28 * lean },
      offset: (a) => mem.flex.at(a),
    };
    evalSwarm(s.seeds, s.frame, s.x, s.y);

    // Pointer physics: swirl inside, a curious press and bulge outside, a taut wall near the control.
    const rxn = reactSwarmToPointer(POSTER.x, POSTER.y, POSTER.R, s.x, s.y, s.seeds, mem.flex, pointer, controlPt);

    this.paintField(P, fieldImg, 1);
    paintPointerField(P, pointer, [{ x: POSTER.x, y: POSTER.y, R: POSTER.R }], rxn.controlFocus);

    // Whisper-thin outer guard arcs echoing the 3:2:1 mark around the boundary.
    const guardBoost = rxn.controlFocus * 0.22;
    const slowRot = m * 0.018 * this.calm;
    c.lineCap = 'round';
    for (let j = 0; j < 2; j++) {
      const mk = MARK[j];
      const [st, sw] = arcAngles(mk, 1, slowRot * (j === 0 ? 1 : -1.25));
      const rArc = POSTER.R + (j === 0 ? 52 : 26) - rxn.controlFocus * (j === 0 ? 7 : 4);
      P.stroke(mix(pal.wire, pal.accentInk, rxn.controlFocus * 0.65), (j === 0 ? 0.2 : 0.28) + guardBoost, P.HW);
      c.beginPath();
      c.arc(POSTER.x, POSTER.y, rArc, st, st + sw);
      c.stroke();
    }
    c.lineCap = 'butt';

    this.paintSwarms(P);
    this.paintMembranes(P);

    // A quiet highlight where an outside pointer draws the swarm against the wall.
    if (rxn.outsidePull > 0.04) {
      c.lineCap = 'round';
      P.stroke(pal.accent, rxn.outsidePull * 0.65, P.BW * 1.35);
      P.ring(POSTER.x, POSTER.y, POSTER.R, rxn.contactAngle - 0.24, 0.48, mem.flex, 1);
      c.stroke();
      c.lineCap = 'butt';
    }

    // The control, outside, in its detent on a short rail.
    this.rail(P, ax, POSTER.y, 70, 60, 9, 1);
    if (rxn.controlFocus > 0.02) {
      P.stroke(pal.accent, rxn.controlFocus * 0.7, P.HW * 1.1);
      P.circle(ax, POSTER.y, AMBER_R + 11 + 5 * Math.sin(m * 3.5) * rxn.controlFocus);
    }
    this.amber.x = ax;
    this.amber.y = POSTER.y;
    this.amber.r = AMBER_R + rxn.controlFocus * 1.4;
    this.amber.a = 1;
    this.paintAmber(P);
  }
}

/** The announcement stage: one transparent 2D canvas over the page's own paper. */
export function createAnnouncementStage(container: HTMLElement, options: StageCanvasOptions): StageCanvasController | null {
  return createSculptureStage(container, options, new AnnouncementSculpture({ exportMode: options.exportMode }));
}
