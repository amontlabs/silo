import type { StageCanvasController, StageCanvasOptions, StagePointer } from '../types';
import { SwarmPointerState, paintPointerField, reactSwarmToPointer } from './interactive';
import { Flex } from './membrane';
import { DEG, TAU, bump, clamp, click, eIO, eO, hash01, lerp, seat, seg, smooth, win, type Pt } from './math';
import { Painter, type TextOptions } from './paint';
import {
  createSculptureStage,
  type CollarSnap,
  type DrawPassOptions,
  type EngineSnap,
  type LaunchTarget,
  type MemSnap,
  type PosterChromeState,
  type PosterMeta,
  type SculptureFilm,
  type SculpturePose,
  type SwarmSnap,
} from './stage';
import { NP, SwarmClock, evalSwarm, makeSeeds, type SwarmFrame, type SwarmSeeds } from './swarm';
import { MARK, arcAngles, css, mix, strokeOf, type RGB } from './tokens';

// =====================================================================================
// Technical overview: one continuous sculpture. Every element is a closed-form function of the
// film time t in [0, END], so playback, scrubbing in either direction and frame-by-frame
// export all show exactly the same picture. Each beat is keyed to the narration's timestamps.
// The register is an engineering instrument: hairlines, vernier ticks, detents and exact keys.
// =====================================================================================

interface Geo {
  x: number;
  y: number;
  R: number;
}
type GeoKey = readonly [t0: number, t1: number, to: Geo];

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

const CY = 470;
const SMALL = 20;
const AMBER_R = 7;
/** A little past the end of the narration audio (261.29 s), so the closing mark holds steady. */
const END = 264;

// ---------- the three processes: where each comes to rest in each part of the film ----------
// The VM (the computer with root inside), the helper that owns it (a rigid collar around it,
// always concentric), and the engine, whose core is the single-threaded Zig core.
const V0: Geo = { x: 660, y: CY, R: 255 };
const V1: Geo = { x: 475, y: CY, R: 185 };
// The computer fills the left edge here; its lowest point stays above the caption band.
const V2: Geo = { x: 240, y: CY, R: 380 };
const V4: Geo = { x: 300, y: CY, R: 155 };
const V5: Geo = { x: 890, y: CY, R: 215 };
const V6: Geo = { x: 1320, y: 295, R: 30 };
const MC: Pt = { x: 960, y: 425 };
/** Inner radius of the mark the film closes on: arcs at 3k, 2k and k. */
const K_MARK = 40;
const VC: Geo = { x: MC.x, y: MC.y, R: 3 * K_MARK };

const H0: Geo = { ...V0, R: 298 };
const H1: Geo = { ...V1, R: 252 };
const H2: Geo = { ...V2, R: 438 };
const H4: Geo = { ...V4, R: 200 };
const H5: Geo = { ...V5, R: 272 };
const H6: Geo = { ...V6, R: 44 };
const HC: Geo = { x: MC.x, y: MC.y, R: 2 * K_MARK };

const E1: Geo = { x: 1410, y: CY, R: 108 };
const Z4: Geo = { x: 685, y: CY, R: 112 };
const E5: Geo = { x: 1485, y: CY, R: 96 };
const Z6: Geo = { x: 680, y: CY, R: 118 };
const EC: Geo = { x: MC.x, y: MC.y, R: K_MARK };

// The fold into the mark follows the last spoken word and finishes, amber arc lit, just before
// the silent close at 256.84. Past GLIDE0 + FOLD the three rings are drawn as the mark's arcs.
const GLIDE0 = 255.68;
const GLIDE1 = 256.48;
const FOLD = 0.5;
const OPEN0 = 256.18;
const OPEN1 = 256.68;
const STROKE0 = 256.33;
const STROKE1 = 256.78;
const ROT_SIGN = [1, -1, 1]; // neighbouring rings turn opposite ways as they settle, like gears
const markRot = (t: number) => 18 * DEG * (1 - eIO(seg(t, 256.13, 256.73)));

const T_S1: readonly [number, number] = [20.6, 22.77];
const T_S2: readonly [number, number] = [53.6, 55.55];
const T_S4: readonly [number, number] = [138.24, 139.1];
const T_S5: readonly [number, number] = [190.06, 191.5];
const T_S6: readonly [number, number] = [216.43, 217.83];
const T_S6E: readonly [number, number] = [217.33, 218.92];

const keysOf = (gs: readonly Geo[]): GeoKey[] =>
  [T_S1, T_S2, T_S4, T_S5, T_S6, [GLIDE0, GLIDE1] as const].map(([a, b], i) => [a, b, gs[i]] as const);
const VM_KEYS = keysOf([V1, V2, V4, V5, V6, VC]);
const H_KEYS = keysOf([H1, H2, H4, H5, H6, HC]);
// The engine is hidden through the network and disk parts; it is moved to the core's place unseen.
const E_KEYS: readonly GeoKey[] = [
  [100, 100.001, Z4],
  [T_S5[0], T_S5[1], E5],
  [T_S6E[0], T_S6E[1], Z6],
  [GLIDE0, GLIDE1, EC],
];

/** Angular gap of the helper while the computer fills the left edge: the arc stays clear of the captions. */
const HGAP_C = 120 * DEG;
const HGAP_W = 120 * DEG;

/** Swarm stops dead while its own helper is broken, then carries on from where it stopped. */
const FREEZES: readonly (readonly [number, number])[] = [
  [42.55, 43.85],
  [246.88, 248.78],
];

// ---------- the agents' energy over the film ----------
const ENERGY: readonly (readonly [number, number])[] = [
  [0, 0.8],
  [0.4, 1.0],
  [0.7, 1.35],
  [5.4, 1.35],
  [6.38, 1.0],
  [13.15, 1.0],
  [13.58, 1.15],
  [16.28, 1.15],
  [16.8, 1.0],
  [20.6, 1.0],
  [22.77, 0.9],
  [53.6, 0.9],
  [55.55, 0.6],
  [138.24, 0.6],
  [139.1, 0.9],
  [216.43, 0.9],
  [217.83, 0.8],
  [GLIDE0, 0.8],
  [GLIDE1, 0.25],
  [END, 0.2],
];
const energy = (t: number) => curve(ENERGY, t);

// ---------- 0 · root at the boundary ----------
const S0_IMPACTS = [
  { t: 1.7, a: 200 * DEG },
  { t: 2.55, a: -40 * DEG },
  { t: 3.4, a: 110 * DEG },
  { t: 4.25, a: 15 * DEG },
];
const PR_ANG = [-38 * DEG, -12 * DEG, 14 * DEG, 40 * DEG];
const ENV_P = polar(V0, PR_ANG[0], 150);
const VAULT = polar(V0, PR_ANG[0], 430);
const STOP_R = H0.R + 12;
const HOST_R = 440;
const PROBE2_T = [10.3, 11.3];
const HOLD_R = 400;
const HOLD_P = polar(V0, PR_ANG[3], HOLD_R);
const SRC_C: Pt = { x: 575, y: 548 };
const CK_A = [140 * DEG, 165 * DEG];
const NOW_A = 250 * DEG;

// ---------- 1 · three processes ----------
const TWIN: Geo = { x: 960, y: CY, R: 185 };
const PAIR: Geo = { x: 1015, y: 725, R: 44 };
const PAIR_H = 58;
const NODE = [
  { a: -28 * DEG, t0: 35.95 },
  { a: 28 * DEG, t0: 37.35 },
  { a: -64 * DEG, t0: 38.4 },
  { a: 50 * DEG, t0: 39.7 },
];
const LOOSE: Pt = { x: 872, y: 212 };
const CRASH = 42.5;
const EPOCH_SEAT = 48.4;

// ---------- 2 · network edge ----------
/** Where a horizontal lane at height y meets the rim of the helper (or the VM) on the right. */
const rimX = (y: number, g: Geo = H2) => g.x + Math.sqrt(Math.max(0, g.R * g.R - (y - g.y) ** 2));
const GATE_X = 850;
const BLOCKED = [
  { y: 235, t0: 61.3, host: '192.168.64.1' },
  { y: 295, t0: 63.3, host: '100.64.0.12' },
  { y: 355, t0: 64.5, host: '169.254.169.254' },
];
const RAIL_Y = 470;
const OPEN_Y = [585, 645, 705];
const DNS_X = 900;
const SNI_X = 1110;
const LANE_A = 330;
const LANE_G = 430;
const LANE_E = 560;
const LANE_U = 660;
const LANE_T = 715;
const LANE_END = 1310;
const PRISM: Geo = { x: 1125, y: 380, R: 95 };
const SWAP_X = 772;
const COMB_X = 722;

// ---------- 3 · disk edge ----------
const W_Y = 520;
const CHAMBER: Geo = { x: 845, y: W_Y, R: 30 };
const RAIL0 = 905;
const BLOCK_X = (k: number) => 935 + k * 42;
const RAW_Y = 640;
const VDA_X = 862;
const KRING: Geo = { x: 440, y: 700, R: 40 };
const TRACK_Y = 700;
const SNAP = [
  { x: BLOCK_X(4), t0: 121.7, key: 'inode 4821' },
  { x: BLOCK_X(9), t0: 122.8, key: 'seq 9a4f' },
];
const NOTCH_X = 1560;
const RIB_Y = 560;
const RIB_X = (k: number) => 860 + k * 30;
const RIB_N = 18;
const CK_Y = 430;
const CK_GROUPS = [
  { x: 975, cells: [2, 4, 7], t: [126.9, 127.47, 128.04], seal: 128.53, name: 'ck-01' },
  { x: 1175, cells: [9, 12, 14], t: [128.69, 129.18, 129.67], seal: 130.0, name: 'ck-02' },
];
const CK3_X = 1375;
const FORK_RING: Geo = { x: 1505, y: 705, R: 36 };

// ---------- 4 · Zig core, trust law, extensions ----------
const IFACE = [
  { a: -120 * DEG, name: 'clock', t0: 145.1 },
  { a: -60 * DEG, name: 'rng', t0: 145.9 },
  { a: 35 * DEG, name: 'drivers', t0: 144.2 },
];
const SPINE_X = 985;
const SPINE_Y0 = 262;
const SPINE_PITCH = 24;
const SPINE_N = 18;
const RULE_N: Pt = { x: 1180, y: 405 };
const PREC_N: Pt = { x: 1180, y: 535 };
const OUT_X = 1290;
/** Verdict labels start a little right of the lane ends, clear of the pulse on the winning verdict. */
const OUT_LBL_X = OUT_X + 6;
const WALL_Y = 470;
const RULE_OUT = [
  { y: 350, name: 'deny' },
  { y: 405, name: 'hold' },
  { y: 450, name: 'allow' },
];
const PREC_OUT = [
  { y: 490, name: 'hold', t0: 160.4 },
  { y: 535, name: 'deny', t0: 163.1 },
  { y: 585, name: 'pause', t0: 161.8 },
];
const RULE_ARC: Geo = { x: 1530, y: 250, R: 50 };
const EXT: Geo = { x: 1530, y: CY, R: 78 };
const FORK: Geo = { x: 1530, y: 702, R: 66 };
/** The extension's three manifest tools light as the narration names reading records, alerts and protective actions. */
const TOOL_T = [178.9, 180.4, 181.4];

// ---------- 5 · access, Git and recipes ----------
const DEV: Pt = { x: 310, y: CY };
const SSH_A = 192 * DEG;
const EDIT_A = 168 * DEG;
const GIT_A = 35 * DEG;
const GH5: Pt = { x: 1312, y: 702 };
const STANZA_X = 1350;
const STANZA_Y = [214, 240, 266, 292];
const STANZA = ['os      = "ubuntu-24.04"', 'nix     = "flake.nix"', 'hosts   = ["api.github.com"]', 'hold    = ["POST /deploy"]'];
/** When each stanza line types itself, as the narration names the image, packages, hosts and holds. */
const STANZA_T = [207.5, 209.2, 210.0, 211.5];

// ---------- 6 · fault simulation and fail-closed gates ----------
const TRAJ_N = 24;
const BURST = 0.42;
const RED_K = 21;
const GX0 = 1240;
const GX1 = 1670;
const GY = [295, 412, 528, 645];
const ADJ: Geo = { x: 1450, y: 295, R: 20 };
const ADJ_H = 29;
const ATTACKS = [
  { name: 'libkrun', t0: 236.88, t1: 240.08 },
  { name: 'Virtualization.framework', t0: 240.28, t1: 241.78 },
  { name: 'gvproxy', t0: 241.93, t1: 243.58 },
];
const T403 = 250.58;
/** Cells of the small disk behind the third gate, spaced so their checkpoint labels never touch. */
const DISK_X = (k: number) => 1560 + k * 36;
const T_ENOSPC = 252.38;
const T_HOLD = 254.28;
const T_DENY = 255.38;

// ---------- the idle poster ----------
const PV: Geo = { x: 680, y: 468, R: 245 };
const PH = 310;
const PZ: Geo = { x: 1475, y: 468, R: 66 };
const P_PRISM: Pt = { x: 1125, y: 315 };
const P_API: Pt = { x: 1310, y: 315 };
const P_SPINE = 1640;

const fmtCount = (n: number) => String(n).replace(/\B(?=(\d{3})+(?!\d))/g, ',');

class SwarmBuf {
  readonly x = new Float32Array(NP);
  readonly y = new Float32Array(NP);
  readonly size = new Float32Array(NP);
  readonly col = new Uint8Array(NP); // 0 base, 1 bad, 2 accent, 3 ok
  on = false;
  alpha = 1;
  base: RGB | null = null;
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
  set(g: Geo) {
    this.x = g.x;
    this.y = g.y;
    this.R = g.R;
    return this;
  }
  reset(t: number) {
    this.on = false;
    this.flex.reset(t);
    this.alpha = 1;
    this.start = 0;
    this.sweep = TAU;
    this.offK = 1;
    this.color = null;
    this.lw = 0;
    this.round = false;
  }
}

interface Moat {
  x: number;
  y: number;
  r: number;
  a: number;
}

export interface ArchitectureOptions {
  exportMode: boolean;
}

export class ArchitectureSculpture implements SculptureFilm {
  private readonly seedsA = makeSeeds(13);
  private readonly seedsB = makeSeeds(41);
  private readonly seedsC = makeSeeds(67);
  private readonly clock = new SwarmClock(energy, END + 2);
  private readonly sw = [new SwarmBuf(), new SwarmBuf(), new SwarmBuf()];
  private readonly mem = [new MemBuf(), new MemBuf(), new MemBuf()];
  private readonly moats: Moat[] = [];
  /** The agents that make up the source folder, with their place in it and where they scatter to. */
  private readonly srcIdx: number[];
  private readonly srcTarget: Pt[];
  private readonly srcScatter: Pt[];
  private calm = 1;
  private launchedFromPoster = false;
  private liveT = 0;
  private livePhiOffset = 0;
  private livePrimaryPhiOffset = 0;
  private lastAmbientDelta = 0;
  private lastMode: 'poster' | 'film' = 'poster';
  private lastT = 0;
  private lastMotionT = 0;
  private readonly ones = new Float32Array(NP).fill(1);

  constructor(private readonly options: ArchitectureOptions) {
    const rank = this.seedsA.rank;
    this.srcIdx = Array.from({ length: NP }, (_, i) => i)
      .filter((i) => rank[i] >= 0.3 && rank[i] < 0.39)
      .sort((a, b) => rank[a] - rank[b])
      .slice(0, 30);
    this.srcTarget = this.srcIdx.map((_, k) => ({ x: SRC_C.x + ((k % 6) - 2.5) * 10, y: SRC_C.y + (Math.floor(k / 6) - 2) * 10 }));
    this.srcScatter = this.srcTarget.map((p, k) => {
      const a = hash01(k + 911) * TAU;
      const d = 55 + 50 * hash01(k + 377);
      return { x: p.x + Math.cos(a) * d, y: p.y + Math.sin(a) * d };
    });
  }

  setCalm(reduced: boolean) {
    this.calm = reduced ? 0.6 : 1;
  }

  setLaunchedFromPoster(live: boolean) {
    this.launchedFromPoster = live;
  }

  private isPrimaryFrozen(t: number) {
    for (const [a, b] of FREEZES) if (t >= a && t <= b) return true;
    return false;
  }

  private stepLiveMotion(t: number, motionT?: number) {
    const m = motionT ?? t;
    this.liveT = m;
    if (this.options.exportMode) {
      this.livePhiOffset = 0;
      this.livePrimaryPhiOffset = 0;
      this.lastAmbientDelta = 0;
      return;
    }
    const amb = Math.max(0, m - t);
    if (amb + 1e-6 < this.lastAmbientDelta) {
      this.livePhiOffset = 0;
      this.livePrimaryPhiOffset = 0;
    } else if (amb > this.lastAmbientDelta) {
      const dAmb = Math.min(0.1, amb - this.lastAmbientDelta);
      const step = dAmb * energy(t) * this.calm;
      this.livePhiOffset += step;
      if (!this.isPrimaryFrozen(t)) this.livePrimaryPhiOffset += step;
    }
    this.lastAmbientDelta = amb;
  }

  // ---------- clocks and layouts ----------
  private phi(t: number) {
    const c = this.clock;
    let p = c.at(t);
    for (const [a, b] of FREEZES) if (t > a) p -= c.at(Math.min(t, b)) - c.at(a);
    return p * this.calm;
  }

  private flow(t: number) {
    return (0.04 + 0.028 * energy(t)) * (this.calm < 1 ? 0.6 : 1);
  }

  private vmGeo(t: number) {
    return track(V0, VM_KEYS, t);
  }

  private helperGeo(t: number) {
    return track(H0, H_KEYS, t);
  }

  private engineGeo(t: number) {
    return track(E1, E_KEYS, t);
  }

  /** Gap of the helper arc: open while the computer fills the left edge of the frame. */
  private helperGap(t: number) {
    return HGAP_W * eIO(seg(t, T_S2[0], T_S2[1])) * (1 - eIO(seg(t, T_S4[0], T_S4[1])));
  }

  /** How far the engine reads as the double ring of the Zig core (0 is the plain engine ring). */
  private engineDouble(t: number) {
    if (t < 100) return 0;
    if (t < T_S6E[0]) return 1 - eIO(seg(t, T_S5[0], T_S5[1]));
    return eIO(seg(t, T_S6E[0], T_S6E[1])) * (1 - eIO(seg(t, GLIDE0, GLIDE0 + FOLD)));
  }

  /** Visibility and draw-on of the engine. */
  private engineState(t: number) {
    if (t < 100) {
      const sweep = TAU * eIO(seg(t, 21.14, 22.5));
      const alpha = (1 - 0.85 * win(t, 50.3, 50.8, 52.3, 52.9)) * (1 - seg(t, 53.4, 54.2));
      return { sweep, alpha };
    }
    return { sweep: TAU * eIO(seg(t, 139.0, 139.94)), alpha: 1 };
  }

  // =====================================================================================
  // Composition of one moment
  // =====================================================================================
  private compose(t: number, pal: { ink: RGB; bad: RGB }) {
    for (const m of this.mem) m.reset(t);
    for (const s of this.sw) {
      s.on = false;
      s.alpha = 1;
      s.base = null;
    }
    this.moats.length = 0;

    const gV = this.vmGeo(t);
    const gH = this.helperGeo(t);

    // ----- the VM -----
    const mV = this.mem[0];
    mV.on = true;
    mV.set(gV);
    const s0 = this.launchedFromPoster ? TAU : TAU * eIO(seg(t, 0, 1.1));
    mV.start = -Math.PI / 2 - s0 / 2;
    mV.sweep = s0;
    // The paper moat reaches out to the helper: nothing of the outside touches either ring.
    this.moats.push({ x: gV.x, y: gV.y, r: Math.max(gV.R + 22, gH.R + 18), a: clamp(s0 / TAU) });

    const A = this.sw[0];
    A.on = t < GLIDE0 + 0.6;
    A.seeds = this.seedsA;
    A.col.fill(0);
    A.size.fill(1);
    // At the gates the computer is small: most agents step out so the few left read as a small computer.
    if (t > T_S6[0]) {
      const rank = this.seedsA.rank;
      for (let i = 0; i < NP; i++) {
        if (rank[i] < 0.1) continue;
        const h = hash01(i + 77);
        A.size[i] = 1 - smooth(seg(t, T_S6[0] + 0.9 * h, T_S6[0] + 0.4 + 0.9 * h));
      }
    }
    const tint = seg(t, 0.5, 1.5) * (1 - 0.55 * seg(t, 5.51, 6.58)) * (1 - seg(t, 20.09, 21.41));
    A.base = tint > 0.001 ? mix(pal.ink, pal.bad, 0.55 * tint) : null;
    A.alpha =
      (this.launchedFromPoster ? 1 : seg(t, 0, 0.8)) *
      (1 - 0.55 * win(t, FREEZES[0][0], FREEZES[0][0] + 0.15, FREEZES[0][1] - 0.05, FREEZES[0][1] + 0.4)) *
      (1 - 0.6 * win(t, FREEZES[1][0], FREEZES[1][0] + 0.15, FREEZES[1][1] - 0.05, FREEZES[1][1] + 0.4)) *
      (1 - seg(t, GLIDE0 + 0.1, GLIDE0 + 0.5));
    const fA: SwarmFrame = {
      cx: gV.x,
      cy: gV.y,
      R: gV.R,
      phi: this.phi(t) + this.livePrimaryPhiOffset,
      phase: 0,
      flow: this.flow(t),
      lim: 0.965,
      band: 0.075,
      stretch: 1,
    };
    A.frame = fA;

    this.gestures(t, gV, fA, mV);
    if (t >= GLIDE0 + FOLD) {
      // the three processes open, once, into the arcs of the mark
      const open = eIO(seg(t, OPEN0, OPEN1));
      const sg = eIO(seg(t, STROKE0, STROKE1));
      const [a0, sw] = arcAngles(MARK[0], open, ROT_SIGN[0] * markRot(t));
      mV.start = a0;
      mV.sweep = sw;
      mV.lw = lerp(0, strokeOf(K_MARK), sg);
      mV.offK = 1 - sg;
      mV.round = open > 0.001;
    }
    fA.offset = (a) => mV.flex.at(a);
    if (A.on) {
      evalSwarm(A.seeds, fA, A.x, A.y);
      this.srcCluster(t, A);
      if (t > 112.49 && t < 126.5) this.keepOffCircle(A, KRING.x, KRING.y - 18, 84, win(t, 112.76, 113.81, 125.68, 126.33));
    }

    // ----- small computers beside the first one -----
    const B = this.sw[1];
    const mB = this.mem[1];
    const small = (g: Geo, t0: number, t1: number, keep: number, seeds: SwarmSeeds, phOff: number, s: SwarmBuf, m: MemBuf) => {
      const sweep = TAU * eIO(seg(t, t0, t0 + 0.8)) * (1 - eIO(seg(t, t1 - 0.6, t1)));
      if (sweep <= 1e-3) return;
      m.on = true;
      m.set(g);
      m.start = -Math.PI / 2 - sweep / 2;
      m.sweep = sweep;
      s.on = true;
      s.seeds = seeds;
      s.col.fill(0);
      for (let i = 0; i < NP; i++) s.size[i] = seeds.rank[i] < keep ? 1 : 0;
      s.alpha = seg(t, t0 + 0.2, t0 + 0.8) * (1 - seg(t, t1 - 0.7, t1 - 0.2));
      s.frame = {
        cx: g.x,
        cy: g.y,
        R: g.R * lerp(0.35, 1, eO(seg(t, t0 + 0.1, t0 + 1.0))),
        phi: this.clock.at(t) * this.calm + this.livePhiOffset + phOff,
        phase: 1.3 + phOff,
        flow: this.flow(t),
        lim: 0.94,
        band: 0.1,
        stretch: 1,
        offset: (a) => m.flex.at(a),
      };
      evalSwarm(seeds, s.frame, s.x, s.y);
      this.moats.push({ x: g.x, y: g.y, r: g.R + 20, a: clamp(sweep / TAU) });
    };
    if (t > 40.84 && t < 45.45) small(PAIR, 41.0, 45.27, 0.14, this.seedsB, 3.1, B, mB);
    if (t > 171.35 && t < 190.32) small(EXT, 171.47, 190.25, 0.22, this.seedsB, 4.7, B, mB);
    if (t > 236.18 && t < GLIDE0 + 0.2) small(ADJ, 236.37, GLIDE0 + 0.1, 0.05, this.seedsB, 2.2, B, mB);
    if (t > 184.81 && t < 189.22) {
      small(FORK, 184.9, 189.12, 0.15, this.seedsC, 1.4, this.sw[2], this.mem[2]);
      // the internal sweep of the test run knocks the fork's boundary as it passes
      for (let k = 0; k < 3; k++) {
        const t0 = 185.89 + k * 0.42;
        if (t > t0) this.mem[2].flex.ripples.push({ a: -Math.PI / 2 + k * 2.1, t0, amp: 3, d: 6, w: 17 });
      }
    }
    if (mB.on) mB.flex.t = t;

    // ----- moats for the engine and the small chambers outside -----
    const es = this.engineState(t);
    if (es.alpha > 0.01 && es.sweep > 0.01 && t < GLIDE0 + FOLD) {
      const gE = this.engineGeo(t);
      this.moats.push({ x: gE.x, y: gE.y, r: gE.R + 20, a: es.alpha * clamp(es.sweep / TAU) * (t < 100 ? 0.9 : 1) });
    }
    const ch = win(t, 103.1, 103.48, 112.9, 113.68);
    if (ch > 0) this.moats.push({ x: CHAMBER.x, y: CHAMBER.y, r: CHAMBER.R + 16, a: ch });
    const fr = win(t, 130.25, 131.0, 138.1, 138.58);
    if (fr > 0) this.moats.push({ x: FORK_RING.x, y: FORK_RING.y, r: FORK_RING.R + 16, a: fr });
    const ra = win(t, 168.35, 169.22, 189.6, 190.25);
    if (ra > 0) this.moats.push({ x: RULE_ARC.x, y: RULE_ARC.y, r: RULE_ARC.R + 16, a: ra });
  }

  /** Every push, knock and ripple the agents and their boundary make, as functions of time. */
  private gestures(t: number, gV: Geo, fA: SwarmFrame, mV: MemBuf) {
    let lean: { dx: number; dy: number; w: number } | undefined;
    const rip = (a: number, t0: number, amp: number) => {
      if (t > t0 && t < t0 + 3.2) mV.flex.ripples.push({ a, t0, amp, d: 6, w: 17 });
    };

    // 0 · root inside throws itself at the wall: four sharp knocks
    if (t < 8) {
      for (const im of S0_IMPACTS) {
        const w = 0.62 * bump(seg(t, im.t - 0.3, im.t + 0.45));
        if (w > 0.001) lean = { dx: Math.cos(im.a), dy: Math.sin(im.a), w };
        rip(im.a, im.t, 13);
      }
    }
    // 0 · the probes cross the wall, are stopped outside, and the wall rings as they fall back
    if (t > 9.65 && t < 15.6) {
      for (let j = 0; j < 2; j++) {
        const t0 = PROBE2_T[j];
        const a = PR_ANG[1 + j];
        const amp = 5 * win(t, t0 + 0.12, t0 + 0.22, t0 + 0.55, t0 + 0.75);
        if (amp > 0) mV.flex.bulges.push({ a, w: 0.09, amp });
        rip(a, t0 + 0.62, 8);
      }
      rip(PR_ANG[3], 13.77, 5);
    }
    // 2 · the placeholder leaves on its lane, the scrubbed reply comes back in
    if (t > 89 && t < 99) {
      const a = Math.asin((LANE_A - CY) / V2.R);
      rip(a, 89.21, 5);
      rip(a, 95.09, 4);
    }
    // 3 · a raw write hits /dev/vda outside and falls back
    if (t > 107 && t < 112.5) rip(Math.asin((RAW_Y - CY) / V2.R), 108.76, 6);
    // 5 · the Git push leaves through the helper
    if (t > 199.5 && t < 204.5) rip(GIT_A, 200.5, 4);

    fA.lean = lean;
  }

  /** The source folder: agents gather, are deleted (scatter in red), and snap back on rewind. */
  private srcCluster(t: number, A: SwarmBuf) {
    if (t < 16.6 || t > 20.31) return;
    const wv = eIO(seg(t, 16.65, 17.2)) * (1 - eIO(seg(t, 19.59, 20.26)));
    if (wv <= 0) return;
    const sc = eO(seg(t, 17.42, 18.2));
    const sb = click(seg(t, 18.87, 19.17));
    const u = sc * (1 - sb);
    for (let k = 0; k < this.srcIdx.length; k++) {
      const i = this.srcIdx[k];
      const tg = this.srcTarget[k];
      const sp = this.srcScatter[k];
      const dx = 3 * Math.sin(t * 2.3 + k) * u;
      const dy = 3 * Math.cos(t * 1.9 + 2 * k) * u;
      A.x[i] = lerp(A.x[i], lerp(tg.x, sp.x, u) + dx, wv);
      A.y[i] = lerp(A.y[i], lerp(tg.y, sp.y, u) + dy, wv);
      if (t >= 17.35 && t < 18.71) A.col[i] = 1;
      else if (t >= 18.92 && t < 19.84) A.col[i] = 3;
    }
  }

  /** Pushes agents off a disc so what is drawn there stays legible; deep ones fade on their way out. */
  private keepOffCircle(s: SwarmBuf, cx: number, cy: number, r: number, w: number) {
    if (w <= 0) return;
    for (let i = 0; i < NP; i++) {
      const dx = s.x[i] - cx;
      const dy = s.y[i] - cy;
      const d = Math.hypot(dx, dy);
      if (d >= r || d < 1e-3) continue;
      const k = lerp(d, r, w) / d;
      s.x[i] = cx + dx * k;
      s.y[i] = cy + dy * k;
      s.size[i] *= 1 - clamp(w * 8) * smooth(seg(r - d, r * 0.3, r * 0.55));
    }
  }

  // =====================================================================================
  // Drawing
  // =====================================================================================
  draw(P: Painter, t: number, fieldImg: HTMLCanvasElement | null, motionT?: number, opts?: DrawPassOptions) {
    t = clamp(t, 0, END + 2);
    this.lastMode = 'film';
    this.lastT = t;
    this.lastMotionT = motionT ?? t;
    this.stepLiveMotion(t, motionT);
    this.compose(t, P.pal);
    if (!opts?.skipHero) {
      this.paintField(P, fieldImg, (this.launchedFromPoster ? 1 : seg(t, 0, 0.8)) * (1 - seg(t, GLIDE0 + 0.15, GLIDE1)));
      this.paintSwarms(P);
      this.paintMembranes(P);
      this.paintHelper(P, t);
      this.paintEngine(P, t);
    }
    this.frontUid(P, t);
    this.frontProofs(P, t);
    this.frontSeparation(P, t);
    this.frontNetwork(P, t);
    this.frontDisk(P, t);
    this.frontSpine(P, t);
    this.frontWorkflow(P, t);
    this.frontVerify(P, t);
    this.frontClose(P, t);
  }

  private paintField(P: Painter, img: HTMLCanvasElement | null, alpha: number) {
    if (!img || alpha <= 0.003) return;
    const c = P.ctx;
    c.save();
    c.setTransform(1, 0, 0, 1, 0, 0);
    c.globalAlpha = alpha;
    c.drawImage(img, 0, 0);
    c.restore();
    // A moat of paper keeps the outside field off every boundary.
    c.save();
    c.globalCompositeOperation = 'destination-out';
    c.fillStyle = css(P.pal.ink);
    for (const m of this.moats) {
      if (m.a <= 0.003) continue;
      c.globalAlpha = clamp(m.a);
      c.beginPath();
      c.arc(m.x, m.y, m.r, 0, TAU);
      c.fill();
    }
    c.restore();
  }

  private paintSwarms(P: Painter) {
    const c = P.ctx;
    const pal = P.pal;
    for (const s of this.sw) {
      if (!s.on || s.alpha <= 0.003) continue;
      const cols: RGB[] = [s.base ?? pal.ink, pal.bad, pal.accent, pal.ok];
      const sn = s.seeds.sn;
      for (let g = 0; g < 4; g++) {
        c.beginPath();
        let any = false;
        for (let i = 0; i < NP; i++) {
          if (s.col[i] !== g) continue;
          const r = P.PR * sn[i] * s.size[i];
          if (r < 0.15) continue;
          c.moveTo(s.x[i] + r, s.y[i]);
          c.arc(s.x[i], s.y[i], r, 0, TAU);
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
    for (const m of this.mem) {
      if (!m.on || m.alpha <= 0.003 || m.sweep <= 1e-3) continue;
      P.stroke(m.color ?? P.pal.ink, m.alpha, m.lw > P.BW ? m.lw : P.BW);
      c.lineCap = m.round ? 'round' : 'butt';
      P.ring(m.x, m.y, m.R, m.start, m.sweep, m.flex, m.offK);
      c.stroke();
    }
    c.lineCap = 'butt';
    c.globalAlpha = 1;
  }

  /**
   * A helper: a rigid hairline collar around its VM, with a vernier of ticks every 5 degrees.
   * fracture breaks it into twelve pieces that spring apart in red, then rejoin.
   */
  private collar(
    P: Painter,
    g: Geo,
    alpha: number,
    o: { start?: number; sweep?: number; ticks?: number; fracture?: number; lw?: number; color?: RGB; round?: boolean } = {},
  ) {
    if (alpha <= 0.003) return;
    const c = P.ctx;
    const pal = P.pal;
    const start = o.start ?? 0;
    const sweep = o.sweep ?? TAU;
    const f = o.fracture ?? 0;
    const color = o.color ?? mix(pal.ink, pal.bad, clamp(f * 1.4));
    if (f > 0.002) {
      P.stroke(color, alpha, P.HW * 1.15);
      for (let j = 0; j < 12; j++) {
        const a0 = start + (sweep * j) / 12 + 0.06 * f;
        const a1 = start + (sweep * (j + 1)) / 12 - 0.06 * f;
        const push = f * (5 + 8 * hash01(j + 31));
        const mid = (a0 + a1) / 2;
        const ox = Math.cos(mid) * push;
        const oy = Math.sin(mid) * push;
        c.beginPath();
        c.arc(g.x + ox, g.y + oy, g.R, a0, a1);
        c.stroke();
      }
    } else {
      P.stroke(color, alpha, o.lw ?? P.HW);
      c.lineCap = o.round ? 'round' : 'butt';
      c.beginPath();
      c.arc(g.x, g.y, g.R, start, start + sweep);
      c.stroke();
      c.lineCap = 'butt';
    }
    const ta = (o.ticks ?? 0) * alpha * (1 - f);
    if (ta > 0.004) {
      P.stroke(pal.ink, ta, P.HW * 0.85);
      c.beginPath();
      const n = 72;
      for (let k = 0; k < n; k++) {
        const a = (k * TAU) / n;
        let rel = (a - start) % TAU;
        if (rel < 0) rel += TAU;
        if (rel > sweep) continue;
        const len = k % 6 === 0 ? 10 : 5;
        c.moveTo(g.x + Math.cos(a) * (g.R + 4), g.y + Math.sin(a) * (g.R + 4));
        c.lineTo(g.x + Math.cos(a) * (g.R + 4 + len), g.y + Math.sin(a) * (g.R + 4 + len));
      }
      c.stroke();
    }
  }

  private paintHelper(P: Painter, t: number) {
    const g = this.helperGeo(t);
    const s = this.launchedFromPoster ? TAU : TAU * eIO(seg(t, 0.3, 1.4));
    if (s <= 1e-3) return;
    const gap = this.helperGap(t);
    let start = gap > 1e-4 ? HGAP_C + gap / 2 : -Math.PI / 2 - s / 2;
    let sweep = gap > 1e-4 ? TAU - gap : s;
    const crash1 = eO(seg(t, CRASH, CRASH + 0.2)) * (1 - eIO(seg(t, 43.8, 44.4)));
    const crash2 = eO(seg(t, 246.48, 246.68)) * (1 - eIO(seg(t, 248.73, 249.28)));
    const fracture = Math.max(crash1, crash2);
    let alpha = 0.62 + 0.3 * fracture;
    let lw: number | undefined;
    let ticks = 0.18 * (1 - seg(t, GLIDE0, GLIDE0 + FOLD)) * (t > T_S6[0] ? 1 - seg(t, T_S6[0], T_S6[0] + 0.8) : 1);
    let round = false;
    if (t >= GLIDE0 + FOLD) {
      const open = eIO(seg(t, OPEN0, OPEN1));
      const sg = eIO(seg(t, STROKE0, STROKE1));
      [start, sweep] = arcAngles(MARK[1], open, ROT_SIGN[1] * markRot(t));
      lw = lerp(P.HW, strokeOf(K_MARK), sg);
      alpha = lerp(0.62, 1, sg);
      ticks = 0;
      round = open > 0.001;
    }
    this.collar(P, g, alpha, { start, sweep, ticks, fracture, lw, round });
    if (gap > 1e-3 && t < GLIDE0) {
      // a clean end stop where the arc opens above the caption band
      const p0 = polar(g, start + sweep, g.R - 7);
      const p1 = polar(g, start + sweep, g.R + 7);
      P.stroke(P.pal.ink, 0.62 * clamp(gap / HGAP_W), P.BW);
      P.line(p0.x, p0.y, p1.x, p1.y);
    }
  }

  private paintEngine(P: Painter, t: number) {
    const st = this.engineState(t);
    if (st.alpha <= 0.003 || st.sweep <= 1e-3) return;
    const g = this.engineGeo(t);
    const pal = P.pal;
    const c = P.ctx;
    const dbl = this.engineDouble(t);
    const start = -Math.PI / 2 - st.sweep / 2;
    if (t >= GLIDE0 + FOLD) {
      // the engine becomes the inner arc of the mark, in amber
      const open = eIO(seg(t, OPEN0, OPEN1));
      const sg = eIO(seg(t, STROKE0, STROKE1));
      const [a0, sw] = arcAngles(MARK[2], open, ROT_SIGN[2] * markRot(t));
      P.stroke(mix(pal.ink, pal.accent, seg(t, 256.38, 256.78)), 1, Math.max(P.HW * 1.2, lerp(P.HW * 1.2, strokeOf(K_MARK), sg)));
      c.lineCap = open > 0.001 ? 'round' : 'butt';
      c.beginPath();
      c.arc(g.x, g.y, g.R, a0, a0 + sw);
      c.stroke();
      c.lineCap = 'butt';
      return;
    }
    P.stroke(pal.ink, 0.86 * st.alpha, P.HW * 1.2);
    c.beginPath();
    c.arc(g.x, g.y, g.R, start, start + st.sweep);
    c.stroke();
    if (dbl > 0.003) {
      // zero I/O: a second hairline just inside the first, and nothing else in its interior
      P.stroke(pal.ink, 0.6 * st.alpha * dbl, P.HW);
      c.beginPath();
      c.arc(g.x, g.y, g.R - 8 * dbl, start, start + st.sweep);
      c.stroke();
      // the single thread turns round at an even pace, always just inside the second hairline,
      // and fades with the square of the double, so it leaves ahead of the hairline (stays alive while paused)
      const ang = -Math.PI / 2 + this.liveT * 52 * DEG * this.calm;
      const sa = st.alpha * dbl * dbl * seg(t, 139.62, 140.25) * (t > GLIDE0 ? 1 - seg(t, GLIDE0, GLIDE0 + FOLD) : 1);
      P.stroke(pal.ink, 0.8 * sa, P.BW);
      const r1 = g.R - 8 * dbl - 9;
      const r0 = r1 - 13;
      P.line(g.x + Math.cos(ang) * r0, g.y + Math.sin(ang) * r0, g.x + Math.cos(ang) * r1, g.y + Math.sin(ang) * r1);
    }
  }

  private lbl(P: Painter, s: string, x: number, y: number, a: number, o: TextOptions = {}) {
    if (a <= 0.004) return;
    P.text(s, x, y, { size: SMALL, color: P.pal.muted, ...o, alpha: a });
  }

  /** A label just outside a ring at an angle, its whole box kept clear of the ring and its ticks. */
  private radialLbl(P: Painter, s: string, g: Pt, ang: number, r: number, a: number, o: TextOptions = {}) {
    if (a <= 0.004) return;
    const size = o.size ?? SMALL;
    const w = P.measure(s, size);
    const d = r + (Math.abs(Math.cos(ang)) * w) / 2 + Math.abs(Math.sin(ang)) * size * 0.6;
    const p = polar(g, ang, d);
    this.lbl(P, s, p.x, p.y, a, { ...o, align: 'center' });
  }

  /** Expanding ring: a touch, a click or a flash at one moment. */
  private ripple(P: Painter, x: number, y: number, t: number, t0: number, dur: number, r0: number, r1: number, color: RGB, alpha: number) {
    const u = seg(t, t0, t0 + dur);
    if (u <= 0 || u >= 1 || alpha <= 0.003) return;
    P.stroke(color, (1 - u) * alpha, P.HW);
    P.circle(x, y, lerp(r0, r1, eO(u)));
  }

  /** A bar across a lane: a refusal (or a hard stop) at one point. */
  private bar(P: Painter, x: number, y: number, ang: number, half: number, color: RGB, alpha: number) {
    if (alpha <= 0.003) return;
    const nx = -Math.sin(ang);
    const ny = Math.cos(ang);
    P.stroke(color, alpha, P.BW * 1.25);
    P.line(x - nx * half, y - ny * half, x + nx * half, y + ny * half);
  }

  private cross(P: Painter, x: number, y: number, s: number, color: RGB, alpha: number) {
    if (alpha <= 0.003) return;
    P.stroke(color, alpha, P.BW);
    P.line(x - s, y - s, x + s, y + s);
    P.line(x - s, y + s, x + s, y - s);
  }

  private node(P: Painter, x: number, y: number, r: number, color: RGB, alpha: number) {
    if (alpha <= 0.003) return;
    P.fill(P.pal.paper, alpha);
    P.disc(x, y, r + 1.5);
    P.stroke(color, alpha, P.HW);
    P.circle(x, y, r);
  }

  private bead(P: Painter, x: number, y: number, r: number, color: RGB, alpha: number) {
    if (alpha <= 0.003) return;
    P.fill(color, alpha);
    P.disc(x, y, r);
  }

  /** Part of a straight segment, from u0 to u1 of its length. */
  private part(P: Painter, a: Pt, b: Pt, u0: number, u1: number) {
    if (u1 <= u0) return;
    P.line(lerp(a.x, b.x, u0), lerp(a.y, b.y, u0), lerp(a.x, b.x, u1), lerp(a.y, b.y, u1));
  }

  private diamond(P: Painter, cx: number, cy: number, hw: number, hh: number, u = 1) {
    if (u <= 0) return;
    const pts: Pt[] = [
      { x: cx, y: cy - hh },
      { x: cx + hw, y: cy },
      { x: cx, y: cy + hh },
      { x: cx - hw, y: cy },
      { x: cx, y: cy - hh },
    ];
    const c = P.ctx;
    c.beginPath();
    c.moveTo(pts[0].x, pts[0].y);
    const n = 4 * clamp(u);
    for (let j = 1; j <= 4; j++) {
      if (n >= j) c.lineTo(pts[j].x, pts[j].y);
      else {
        const f = n - (j - 1);
        if (f > 0) c.lineTo(lerp(pts[j - 1].x, pts[j].x, f), lerp(pts[j - 1].y, pts[j].y, f));
        break;
      }
    }
    c.stroke();
  }

  /** Short detent rail across a point on a boundary: two teeth either side of the seat. */
  private detent(P: Painter, x: number, y: number, ang: number, gap: number, alpha: number) {
    if (alpha <= 0.003) return;
    const tx = -Math.sin(ang);
    const ty = Math.cos(ang);
    P.stroke(P.pal.ink, alpha, P.BW);
    for (const sg of [-1, 1]) {
      const px = x + tx * gap * sg;
      const py = y + ty * gap * sg;
      P.line(px - Math.cos(ang) * 7, py - Math.sin(ang) * 7, px + Math.cos(ang) * 7, py + Math.sin(ang) * 7);
    }
  }

  // ---------- the computer's name at its inner top ----------
  private frontUid(P: Painter, t: number) {
    const a = (this.launchedFromPoster ? 1 : seg(t, 0.5, 1.1)) * (1 - seg(t, 53.0, 53.6));
    if (a <= 0) return;
    const g = this.vmGeo(t);
    this.lbl(P, 'main', g.x, g.y - g.R + 38, a, { align: 'center', color: mix(P.pal.muted, P.pal.bad, 0.5 * win(t, 0.5, 1.5, 5.4, 6.58)) });
  }

  // =====================================================================================
  // 0 · root at the boundary
  // =====================================================================================
  private frontProofs(P: Painter, t: number) {
    if (t < 5.74 || t > 21.14) return;
    const pal = P.pal;
    const c = P.ctx;
    const g = V0;
    const crimson = mix(pal.ink, pal.bad, 0.55);

    // 1 · reading .env returns a placeholder; the key sits outside, untouched
    const a1 = win(t, 6.03, 6.43, 9.65, 10.15);
    if (a1 > 0) {
      const ang = PR_ANG[0];
      const s = polar(g, ang, 46);
      const h = polar(g, ang, lerp(46, 142, eO(seg(t, 6.03, 6.63))));
      P.stroke(crimson, 0.9 * a1, P.HW * 1.15);
      P.line(s.x, s.y, h.x, h.y);
      const fa = a1 * seg(t, 6.38, 6.68);
      this.node(P, ENV_P.x, ENV_P.y, 6, pal.ink, fa);
      this.lbl(P, '.env', ENV_P.x + 16, ENV_P.y, fa, { color: pal.ink });
      // what comes back: a reference, nothing to leak
      const ru = seg(t, 6.72, 7.17);
      if (ru > 0 && ru < 1) this.bead(P, lerp(ENV_P.x, s.x, eIO(ru)), lerp(ENV_P.y, s.y, eIO(ru)), 3.6, crimson, a1);
      this.lbl(P, 'silo_ref_9f2a', ENV_P.x - 14, ENV_P.y - 28, a1 * seg(t, 7.07, 7.47), { align: 'right', color: pal.ink });
      const va = a1 * seg(t, 6.28, 6.77);
      if (va > 0) {
        const rim = polar(g, ang, H0.R + 8);
        c.setLineDash([2.5, 5]);
        P.stroke(pal.wire, 0.55 * va, P.HW);
        P.line(rim.x, rim.y, VAULT.x - 14, VAULT.y + 14);
        c.setLineDash([]);
        P.fill(pal.paper, va);
        c.fillRect(VAULT.x - 12, VAULT.y - 12, 24, 24);
        P.stroke(pal.ink, 0.8 * va, P.HW);
        c.strokeRect(VAULT.x - 12, VAULT.y - 12, 24, 24);
        this.bead(P, VAULT.x, VAULT.y, 3.6, pal.accent, va);
        this.lbl(P, 'sk_live_••94a', VAULT.x + 24, VAULT.y, va, { color: pal.accentInk });
      }
    }

    // 2 · probes at your host and your VPN: refused right outside the moat
    for (let j = 0; j < 2; j++) {
      const t0 = PROBE2_T[j];
      const a = win(t, t0 - 0.1, t0 + 0.15, 12.61, 13.25);
      if (a <= 0) continue;
      const ang = PR_ANG[1 + j];
      const reach = lerp(46, STOP_R - 5, eIO(seg(t, t0, t0 + 0.5)));
      const r = reach - (STOP_R - 5 - 150) * eIO(seg(t, t0 + 0.6, t0 + 1.15));
      const s = polar(g, ang, 46);
      const h = polar(g, ang, r);
      P.stroke(crimson, 0.9 * a, P.HW * 1.15);
      P.line(s.x, s.y, h.x, h.y);
      this.bead(P, h.x, h.y, 3.4, crimson, a);
      const stop = polar(g, ang, STOP_R);
      const sa = a * seg(t, t0 + 0.46, t0 + 0.52);
      this.bar(P, stop.x, stop.y, ang, 13, pal.bad, sa);
      this.ripple(P, stop.x, stop.y, t, t0 + 0.5, 0.6, 6, 26, pal.bad, a);
      const host = polar(g, ang, HOST_R);
      const ha = a * seg(t, t0 - 0.05, t0 + 0.3);
      c.setLineDash([2.5, 6]);
      P.stroke(pal.wire, 0.4 * ha, P.HW);
      const p0 = polar(g, ang, STOP_R + 12);
      const p1 = polar(g, ang, HOST_R - 9);
      P.line(p0.x, p0.y, p1.x, p1.y);
      c.setLineDash([]);
      this.node(P, host.x, host.y, 5, pal.muted, ha);
      this.lbl(P, j === 0 ? '192.168.64.1' : '100.64.0.12', host.x + 14, host.y, ha);
    }

    // 3 · a deploy call holds outside while the computer keeps running inside
    const a3 = win(t, 13.2, 13.58, 16.17, 16.8);
    if (a3 > 0) {
      const ang = PR_ANG[3];
      const s = polar(g, ang, 46);
      const e = polar(g, ang, HOLD_R - 16);
      P.stroke(pal.wire, 0.55 * a3, P.HW);
      this.part(P, s, e, 0, eIO(seg(t, 13.25, 13.79)));
      const cu = click(seg(t, 13.69, 14.06));
      if (cu > 0) {
        P.fill(pal.paper, a3);
        P.disc(HOLD_P.x, HOLD_P.y, 15 * cu);
        P.stroke(pal.accent, a3, P.BW);
        P.circle(HOLD_P.x, HOLD_P.y, 15 * cu);
      }
      const bu = eIO(seg(t, 13.47, 14.28));
      const b = polar(g, ang, lerp(46, HOLD_R, bu) + seat(t, 14.28, 4));
      this.bead(P, b.x, b.y, 4.4, pal.ink, a3 * seg(t, 13.42, 13.58));
      this.ripple(P, HOLD_P.x, HOLD_P.y, t, 14.28, 0.7, 15, 34, pal.accent, a3);
      // the hold keeps counting while the computer runs on
      const hu = seg(t, 14.33, 16.17);
      if (hu > 0) {
        P.stroke(pal.accent, 0.7 * a3, P.HW);
        c.beginPath();
        c.arc(HOLD_P.x, HOLD_P.y, 22, -Math.PI / 2, -Math.PI / 2 + TAU * hu);
        c.stroke();
      }
      this.lbl(P, 'POST /deploy', HOLD_P.x + 32, HOLD_P.y, a3 * seg(t, 13.69, 14.12), { color: pal.ink });
    }

    // 4 · the source folder is deleted, and the rim rewinds to a checkpoint
    const a4 = win(t, 16.6, 17.0, 20.18, 20.6);
    if (a4 > 0) {
      const lc =
        t < 17.35 ? pal.muted : t < 18.92 ? mix(pal.bad, pal.muted, seg(t, 18.24, 18.71)) : mix(pal.ok, pal.muted, seg(t, 19.67, 20.09));
      this.lbl(P, 'src/', SRC_C.x, SRC_C.y - 44, a4 * seg(t, 16.7, 17.1), { align: 'center', color: lc });
      this.ripple(P, SRC_C.x, SRC_C.y, t, 17.35, 0.6, 20, 70, pal.bad, a4);
      this.ripple(P, SRC_C.x, SRC_C.y, t, 18.96, 0.6, 20, 60, pal.ok, a4);
      const H = H0;
      for (let j = 0; j < 2; j++) {
        const ang = CK_A[j];
        const p0 = polar(H, ang, H.R + 3);
        const p1 = polar(H, ang, H.R + 15);
        const hit = j === 1 ? win(t, 18.83, 18.92, 19.25, 19.93) : 0;
        P.stroke(mix(pal.ink, pal.accent, hit), a4 * 0.9, P.BW);
        P.line(p0.x, p0.y, p1.x, p1.y);
        this.radialLbl(P, j === 0 ? 'ck-01' : 'ck-02', H, ang, H.R + 22, a4 * seg(t, 16.8 + 0.2 * j, 17.2 + 0.2 * j), {
          color: j === 1 ? mix(pal.muted, pal.accentInk, hit) : pal.muted,
        });
      }
      const now0 = polar(H, NOW_A, H.R + 3);
      const now1 = polar(H, NOW_A, H.R + 11);
      P.stroke(pal.ink, a4 * 0.6 * seg(t, 17.85, 18.24), P.HW);
      P.line(now0.x, now0.y, now1.x, now1.y);
      const pu = eIO(seg(t, 18.2, 18.87));
      const ra = a4 * (1 - seg(t, 19.17, 19.84));
      if (pu > 0 && ra > 0) {
        const ah = NOW_A - pu * (NOW_A - CK_A[1]);
        c.lineCap = 'round';
        P.stroke(pal.accent, ra, P.BW * 1.2);
        c.beginPath();
        c.arc(H.x, H.y, H.R, ah, NOW_A);
        c.stroke();
        c.lineCap = 'butt';
        const hp = polar(H, ah, H.R);
        this.bead(P, hp.x, hp.y, AMBER_R * click(seg(t, 18.13, 18.41)), pal.accent, ra);
      }
    }
  }

  // =====================================================================================
  // 1 · three isolated processes
  // =====================================================================================
  private frontSeparation(P: Painter, t: number) {
    if (t < 20.74 || t > 54.4) return;
    const pal = P.pal;
    const c = P.ctx;
    const gV = this.vmGeo(t);
    const gH = this.helperGeo(t);
    const gE = this.engineGeo(t);
    const fade = 1 - seg(t, 53.3, 53.9);

    this.lbl(P, 'engine', gE.x, gE.y + gE.R + 32, seg(t, 21.96, 22.64) * fade * (1 - 0.75 * win(t, 50.3, 50.8, 52.3, 52.9)), {
      align: 'center',
    });
    this.lbl(P, 'libkrun', gV.x, gV.y + (gV.R + gH.R) / 2, win(t, 24.4, 24.72, 30.67, 31.26), { align: 'center', color: pal.ink });

    // the same VM on Apple's Virtualization framework: a ghost twin with two slots, its two-VM cap
    const ga = win(t, 27.9, 28.16, 30.55, 30.9);
    if (ga > 0) {
      const u = eIO(seg(t, 27.93, 28.74));
      const tw = { x: lerp(gV.x, TWIN.x, u), y: CY, R: TWIN.R };
      c.setLineDash([4, 7]);
      P.stroke(pal.ink, 0.42 * ga, P.HW);
      P.circle(tw.x, tw.y, tw.R);
      c.setLineDash([]);
      for (let j = 0; j < 2; j++) {
        const cu = click(seg(t, 28.98 + 0.3 * j, 29.18 + 0.3 * j));
        if (cu <= 0) continue;
        P.stroke(pal.ink, 0.75 * ga, P.HW);
        P.circle(TWIN.x - 24 + 48 * j, CY - 8, 15 * cu);
      }
      this.lbl(P, '2 VM max', TWIN.x, CY + 34, ga * seg(t, 29.33, 29.56), { align: 'center', color: pal.ink });
      this.lbl(P, 'Virtualization.framework', TWIN.x, TWIN.y + TWIN.R + 32, ga * seg(t, 28.45, 28.74), { align: 'center' });
    }

    // the helper: what it owns lights up on its collar, one at a time
    this.radialLbl(P, 'helper', gH, 135 * DEG, gH.R + 30, win(t, 30.9, 31.8, 53.2, 53.8));
    const nf = 1 - seg(t, 53.3, 53.9);
    const lf = 1 - seg(t, 44.54, 45.45);
    for (let j = 0; j < NODE.length; j++) {
      const nd = NODE[j];
      const na = seg(t, nd.t0, nd.t0 + 0.4) * nf;
      if (na <= 0) continue;
      const p = polar(gH, nd.a, gH.R);
      const crashed = win(t, CRASH, CRASH + 0.15, 43.8, 44.3);
      const col = mix(pal.ink, pal.bad, crashed);
      this.ripple(P, p.x, p.y, t, nd.t0, 0.7, 9, 30, pal.ink, 0.8);
      if (j === 3) {
        P.fill(pal.paper, na);
        c.fillRect(p.x - 10, p.y - 10, 20, 20);
        P.stroke(col, 0.85 * na, P.HW);
        c.strokeRect(p.x - 10, p.y - 10, 20, 20);
        this.bead(P, p.x, p.y, 3.4, pal.accent, na);
        this.lbl(P, 'sk_live_••94a', p.x + 20, p.y + 14, na * lf, { color: pal.accentInk });
        // a secret that is not attached to this helper stays dark, out of reach
        const la = 0.32 * na;
        P.fill(pal.paper, na);
        c.fillRect(LOOSE.x - 10, LOOSE.y - 10, 20, 20);
        P.stroke(pal.ink, la, P.HW);
        c.strokeRect(LOOSE.x - 10, LOOSE.y - 10, 20, 20);
        this.bead(P, LOOSE.x, LOOSE.y, 3.4, pal.muted, la);
        continue;
      }
      if (j === 2) {
        // the per-VM certificate key: a small seal on the collar
        this.node(P, p.x, p.y, 10, col, na);
        P.seal(p.x, p.y, 6.5, pal.ink, P.HW, 0.8 * na);
        continue;
      }
      this.node(P, p.x, p.y, 8, col, na);
      this.bead(P, p.x, p.y, 2.6, col, na);
      this.lbl(P, j === 0 ? 'gvproxy' : 'virtio-blk', p.x + 18, p.y + (j === 0 ? -16 : 16), na * lf);
      if (j === 0) {
        // Apple's NAT would have bypassed the helper: a faint path, struck out
        const xa = na * lf * seg(t, 36.5, 36.9);
        const q0 = polar(gV, -12 * DEG, gV.R + 4);
        const q1 = polar(gV, -12 * DEG, 330);
        c.setLineDash([3, 6]);
        P.stroke(pal.wire, 0.35 * na * lf, P.HW);
        P.line(q0.x, q0.y, q1.x, q1.y);
        c.setLineDash([]);
        const xm = polar(gV, -12 * DEG, 300);
        this.cross(P, xm.x, xm.y, 7 * click(seg(t, 36.5, 36.85)), pal.bad, 0.85 * xa);
      }
    }

    // a helper crash stops only its VM: a second computer and helper beside it run on
    const pa = win(t, 41.0, 41.56, 44.4, 45.27);
    if (pa > 0) {
      this.collar(P, { x: PAIR.x, y: PAIR.y, R: PAIR_H }, 0.62 * pa, { sweep: TAU * eIO(seg(t, 41.09, 41.84)), start: -Math.PI / 2 });
    }
    this.ripple(P, gH.x, gH.y, t, CRASH, 0.8, gH.R, gH.R + 40, pal.bad, 0.8);

    // the engine pushes a policy epoch; the helper seats it and keeps it through an engine restart
    const ea = win(t, 45.1, 45.97, 53.3, 53.9);
    if (ea > 0) {
      const xr = gH.x + gH.R;
      const xe = gE.x - gE.R;
      const link = 1 - win(t, 50.3, 50.6, 52.4, 52.8);
      P.stroke(pal.wire, 0.55 * ea, P.HW);
      c.setLineDash([3, 6]);
      P.line(xr + 10, CY, xe - 78, CY);
      P.stroke(pal.wire, 0.55 * ea * link, P.HW);
      P.line(xe - 70, CY, xe - 6, CY);
      c.setLineDash([]);
      this.detent(P, xr, CY, 0, 13, 0.9 * ea);
      const pu = seg(t, 46.66, EPOCH_SEAT);
      if (pu > 0 && pu < 1) this.bead(P, lerp(xe - 6, xr, eIO(pu)), CY, 4.4, pal.accent, ea);
      this.ripple(P, gE.x, gE.y, t, 46.4, 0.8, gE.R, gE.R + 30, pal.accent, 0.8 * ea);
      this.ripple(P, gE.x, gE.y, t, 52.45, 0.8, gE.R, gE.R + 30, pal.ink, 0.6 * ea);
      this.ripple(P, xr, CY, t, EPOCH_SEAT, 0.7, AMBER_R, 30, pal.accent, ea);
      this.bead(P, xr + seat(t, EPOCH_SEAT, 3), CY, AMBER_R * click(seg(t, 45.27, 45.88)), pal.accent, ea);
      const lx = xr + 22;
      const ly = CY - 26;
      if (t < EPOCH_SEAT) this.lbl(P, 'epoch 4', lx, ly, ea * seg(t, 45.45, 46.14), { color: pal.accentInk });
      else P.flipText('epoch 4', 'epoch 5', lx, ly, EPOCH_SEAT, t, { alpha: ea, size: SMALL, from: pal.accentInk, to: pal.accentInk });
    }
  }

  // =====================================================================================
  // 2 · network edge and secret swap
  // =====================================================================================
  private frontNetwork(P: Painter, t: number) {
    if (t < 53.8 || t > 96.65) return;
    const pal = P.pal;
    const c = P.ctx;
    const gV = this.vmGeo(t);
    const gH = this.helperGeo(t);

    // the helper's rim, named for what it runs here
    const gl = polar(gH, -47 * DEG, gH.R + 30);
    this.lbl(P, 'gvproxy', gl.x, gl.y, win(t, 54.4, 55.12, 61.52, 62.06) + win(t, 91.88, 92.56, 95.95, 96.34), { color: pal.ink });

    // every packet crosses gvproxy
    for (let i = 0; i < 6; i++) {
      const t0 = 54.4 + i * 0.33;
      const u = seg(t, t0, t0 + 1.5);
      if (u <= 0 || u >= 1) continue;
      const ang = (-26 + i * 10.8) * DEG;
      const r = lerp(220, 640, u);
      const p = polar(gV, ang, r);
      const a = seg(u, 0, 0.08) * (1 - seg(u, 0.82, 1));
      this.bead(P, p.x, p.y, 3.4, pal.ink, a);
      const cr = 1 - clamp(Math.abs(r - gH.R) / 40);
      if (cr > 0) {
        const q0 = polar(gH, ang, gH.R - 9);
        const q1 = polar(gH, ang, gH.R + 9);
        P.stroke(pal.ink, cr, P.BW);
        P.line(q0.x, q0.y, q1.x, q1.y);
      }
    }

    // post-lookup checks: host, LAN and cloud metadata are refused at the gate, even in open mode
    const ba = win(t, 58.0, 58.45, 65.9, 66.5);
    if (ba > 0) {
      P.stroke(pal.ink, 0.7 * ba, P.HW);
      this.part(P, { x: GATE_X, y: 205 }, { x: GATE_X, y: 385 }, 0, eIO(seg(t, 58.0, 58.54)));
      for (const b of BLOCKED) {
        const x0 = rimX(b.y);
        P.stroke(pal.wire, 0.6 * ba, P.HW);
        this.part(P, { x: x0, y: b.y }, { x: GATE_X, y: b.y }, 0, eIO(seg(t, 58.09, 58.63)));
        c.setLineDash([2.5, 6]);
        P.stroke(pal.wire, 0.35 * ba, P.HW);
        P.line(GATE_X + 12, b.y, 1172, b.y);
        c.setLineDash([]);
        const hit = b.t0 + 0.55;
        const u = seg(t, b.t0, hit);
        const back = eIO(seg(t, hit + 0.05, hit + 0.45));
        if (u > 0) {
          const x = lerp(x0, GATE_X - 6, eIO(u)) - 34 * back;
          this.bead(P, x, b.y, 3.6, pal.ink, ba * (1 - seg(t, hit + 0.3, hit + 0.6)));
        }
        const la = ba * seg(t, hit - 0.1, hit + 0.15);
        this.bar(P, GATE_X, b.y, 0, 12, pal.bad, la);
        this.ripple(P, GATE_X, b.y, t, hit, 0.6, 6, 24, pal.bad, ba);
        this.node(P, 1180, b.y, 5, pal.muted, la);
        this.lbl(P, b.host, 1194, b.y, la);
      }
    }

    // the default-interface rail: a split-tunnel branch is severed
    const ra = win(t, 62.6, 63.09, 75.97, 76.69);
    if (ra > 0) {
      const x0 = rimX(RAIL_Y);
      P.stroke(pal.ink, 0.6 * ra, P.HW);
      this.part(P, { x: x0, y: RAIL_Y }, { x: 1720, y: RAIL_Y }, 0, eIO(seg(t, 62.6, 63.17)));
      const bra = ra * (1 - 0.8 * seg(t, 64.07, 64.57)) * (1 - seg(t, 65.57, 66.27));
      if (bra > 0) {
        c.setLineDash([3, 6]);
        P.stroke(pal.wire, 0.6 * bra, P.HW);
        c.beginPath();
        c.moveTo(980, RAIL_Y);
        c.quadraticCurveTo(1020, 560, 1120, 560);
        c.lineTo(1320, 560);
        c.stroke();
        c.setLineDash([]);
      }
      this.cross(P, 1003, 512, 7 * click(seg(t, 63.95, 64.3)), pal.bad, 0.9 * ra * (1 - seg(t, 65.57, 66.27)));
      // traffic keeps flowing out on the default interface
      for (let k = 0; k < 28; k++) {
        const t0 = 63.01 + k * 0.5;
        const u = seg(t, t0, t0 + 2.4);
        if (u <= 0 || u >= 1) continue;
        const x = lerp(x0, 1720, u);
        const dnsBlock = t0 > 73.57 && t0 < 75.5;
        if (dnsBlock) continue;
        this.bead(P, x, RAIL_Y, 2.8, pal.ink, 0.75 * ra * seg(u, 0, 0.05) * (1 - seg(u, 0.9, 1)));
      }
    }

    // narrowing an epoch: an amber wave snips the connections the new epoch disallows
    const da = win(t, 65.9, 66.45, 70.16, 70.9);
    if (da > 0) {
      const wx = lerp(1520, 720, eIO(seg(t, 67.33, 68.8)));
      const waveA = da * seg(t, 66.54, 66.82) * (1 - seg(t, 68.8, 69.54));
      for (let j = 0; j < 3; j++) {
        const y = OPEN_Y[j];
        const x0 = rimX(y);
        const keep = j === 1;
        const x1 = keep ? 1500 : Math.min(1500, Math.max(x0, wx));
        P.stroke(pal.wire, 0.6 * da, P.HW);
        this.part(P, { x: x0, y }, { x: 1500, y }, 0, eIO(seg(t, 65.9, 66.45)) * ((x1 - x0) / (1500 - x0)));
        for (let k = 0; k < 12; k++) {
          const t0 = 65.99 + k * 0.42 + j * 0.13;
          const u = seg(t, t0, t0 + 1.9);
          if (u <= 0 || u >= 1) continue;
          const x = lerp(x0, 1500, u);
          if (!keep && x > wx) continue;
          this.bead(P, x, y, 2.6, pal.ink, 0.7 * da);
        }
        if (!keep && wx < 1500 && wx > x0) this.bar(P, wx, y, 0, 9, pal.bad, waveA);
      }
      if (waveA > 0) {
        c.lineCap = 'round';
        P.stroke(pal.accent, 0.85 * waveA, P.BW);
        P.line(wx, 560, wx, 730);
        c.lineCap = 'butt';
        const lx = wx - P.measure('epoch 4', SMALL) / 2;
        if (t < 67.0) this.lbl(P, 'epoch 4', wx, 538, waveA, { align: 'center', color: pal.accentInk });
        else P.flipText('epoch 4', 'epoch 5', lx, 538, 67.0, t, { alpha: waveA, size: SMALL, from: pal.accentInk, to: pal.accentInk });
      }
    }

    // limited mode: boundary DNS and SNI == Host lock on the lane; a bare IP and ECH are refused
    const la = win(t, 70.65, 71.15, 75.97, 76.69);
    if (la > 0) {
      const gates = [
        { x: DNS_X, t0: 70.9, name: 'DNS' },
        { x: SNI_X, t0: 72.3, name: 'SNI == Host' },
      ];
      for (const gt of gates) {
        const cu = click(seg(t, gt.t0, gt.t0 + 0.35));
        if (cu <= 0) continue;
        const off = lerp(34, 12, cu);
        P.stroke(pal.ink, 0.9 * la, P.BW);
        P.line(gt.x - 6, RAIL_Y - off, gt.x - 6, RAIL_Y - off - 12);
        P.line(gt.x - 6, RAIL_Y + off, gt.x - 6, RAIL_Y + off + 12);
        P.line(gt.x + 6, RAIL_Y - off, gt.x + 6, RAIL_Y - off - 12);
        P.line(gt.x + 6, RAIL_Y + off, gt.x + 6, RAIL_Y + off + 12);
        this.lbl(P, gt.name, gt.x, RAIL_Y - 46, la * seg(t, gt.t0 + 0.1, gt.t0 + 0.45), { align: 'center', color: pal.ink });
      }
      const probes = [
        { t0: 73.8, stop: DNS_X, name: '93.184.216.34' },
        { t0: 74.8, stop: SNI_X, name: 'ECH' },
      ];
      for (const pr of probes) {
        const x0 = rimX(RAIL_Y);
        const hit = pr.t0 + ((pr.stop - x0) / 900) * 1.2;
        const u = seg(t, pr.t0, hit);
        if (u <= 0) continue;
        const d = seg(t, hit, hit + 0.7);
        const fadeP = la * (1 - seg(t, hit + 0.5, hit + 0.9));
        let x = lerp(x0, pr.stop - 14, u);
        let y = RAIL_Y;
        if (d > 0) {
          // deflected off the gate, downward and away
          x = pr.stop - 14 - 30 * Math.sin(d * 1.4) + 10 * d;
          y = RAIL_Y + 70 * eO(d);
        }
        const col = d > 0 ? pal.bad : pal.ink;
        this.bead(P, x, y, 3.6, col, fadeP);
        this.lbl(P, pr.name, x, y + 24, fadeP, { align: 'center', color: d > 0 ? pal.bad : pal.ink });
        this.bar(P, pr.stop - 6, RAIL_Y, 0, 11, pal.bad, la * win(t, hit - 0.05, hit + 0.05, hit + 0.5, hit + 0.9));
      }
    }

    // selective TLS: a prism on the lanes Silo reads, an unread sleeve beside them
    const fa = win(t, 76.1, 77.27, 95.95, 96.5);
    if (fa > 0) {
      const dl = eIO(seg(t, 76.25, 77.42));
      const hosts = [
        { y: LANE_A, name: 'api.anthropic.com', t0: 78.3 },
        { y: LANE_G, name: 'api.github.com', t0: 79.9 },
      ];
      for (const h of hosts) {
        const x0 = rimX(h.y);
        const half = PRISM.R * (1 - Math.abs(h.y - PRISM.y) / PRISM.R);
        const inL = PRISM.x - half;
        const inR = PRISM.x + half;
        P.stroke(pal.ink, 0.62 * fa, P.HW);
        this.part(P, { x: x0, y: h.y }, { x: LANE_END, y: h.y }, 0, dl * ((inL - x0) / (LANE_END - x0)));
        if (dl > (inR - x0) / (LANE_END - x0)) P.line(inR, h.y, lerp(x0, LANE_END, dl), h.y);
        // inside the prism the stream is opened: read, then sealed again on the way out
        c.setLineDash([2, 4]);
        P.stroke(pal.ink, 0.5 * fa * seg(t, 77.42, 78.01), P.HW);
        P.line(inL, h.y, inR, h.y);
        c.setLineDash([]);
        this.node(P, LANE_END + 8, h.y, 5, pal.muted, fa * seg(t, 77.13, 77.57));
        this.lbl(P, h.name, LANE_END + 24, h.y, fa * seg(t, 77.27, 77.86) * (h.y === LANE_G ? 1 - 0.5 * seg(t, 88.7, 89.39) : 1));
        const u = seg(t, h.t0, h.t0 + 1.6);
        if (u > 0 && u < 1) {
          const x = lerp(x0, LANE_END, u);
          const inside = x > inL && x < inR;
          this.bead(P, x, h.y, inside ? 4.2 : 3.4, inside ? pal.accent : pal.ink, fa);
        }
      }
      P.stroke(pal.ink, 0.85 * fa, P.HW * 1.1);
      this.diamond(P, PRISM.x, PRISM.y, PRISM.R, PRISM.R, eIO(seg(t, 76.83, 78.01)));
      this.lbl(P, 'TLS', PRISM.x, PRISM.y - PRISM.R - 22, fa * seg(t, 77.42, 78.01), { align: 'center', color: pal.ink });
      // Silo's own trust store vouches for it
      P.check(PRISM.x + 32, PRISM.y - PRISM.R - 24, 14, pal.ok, fa, eO(seg(t, 83.4, 84.0)));
    }

    // other traffic stays unread; HTTP/3 over UDP is refused and falls back to TCP
    const ga = win(t, 84.5, 85.17, 88.7, 89.39);
    if (ga > 0) {
      const x0 = rimX(LANE_E);
      const dl = eIO(seg(t, 84.6, 85.26));
      P.stroke(pal.wire, 0.7 * ga, P.HW);
      this.part(P, { x: x0, y: LANE_E - 6 }, { x: LANE_END, y: LANE_E - 6 }, 0, dl);
      this.part(P, { x: x0, y: LANE_E + 6 }, { x: LANE_END, y: LANE_E + 6 }, 0, dl);
      const u = seg(t, 85.17, 86.8);
      if (u > 0 && u < 1) this.bead(P, lerp(x0, LANE_END, u), LANE_E, 2.8, pal.muted, ga);
      this.node(P, LANE_END + 8, LANE_E, 5, pal.muted, ga * seg(t, 84.98, 85.26));
      this.lbl(P, 'example.com', LANE_END + 24, LANE_E, ga * seg(t, 84.98, 85.36));
      const u0 = rimX(LANE_U);
      const ctrl = { x: 770, y: 610 };
      const hitP = { x: 890, y: LANE_U };
      const ua = ga * seg(t, 86.6, 87.0);
      if (ua > 0) {
        c.setLineDash([3, 6]);
        P.stroke(pal.ink, 0.6 * ua, P.HW);
        c.beginPath();
        c.moveTo(u0, LANE_U);
        c.quadraticCurveTo(ctrl.x, ctrl.y, hitP.x, hitP.y);
        c.stroke();
        c.setLineDash([]);
        this.lbl(P, 'HTTP/3', ctrl.x, ctrl.y - 12, ua, { align: 'center' });
        this.bar(P, hitP.x + 8, LANE_U, 0, 11, pal.bad, ga * seg(t, 87.6, 87.67));
        // back on TCP: a solid lane below
        const tu = eIO(seg(t, 87.67, 88.01));
        P.stroke(pal.ink, 0.6 * ga * seg(t, 87.6, 87.74), P.HW);
        c.beginPath();
        c.moveTo(hitP.x, hitP.y);
        c.quadraticCurveTo(hitP.x + 20, LANE_T, hitP.x + 70, LANE_T);
        c.stroke();
        this.part(P, { x: hitP.x + 70, y: LANE_T }, { x: LANE_END, y: LANE_T }, 0, tu);
        this.lbl(P, 'TCP', LANE_END + 24, LANE_T, ga * seg(t, 87.88, 88.15));
        this.node(P, LANE_END + 8, LANE_T, 5, pal.muted, ga * seg(t, 87.88, 88.15));
        const bu = seg(t, 86.7, 87.6);
        if (bu > 0 && bu < 1) {
          const q = 1 - bu;
          const x = q * q * u0 + 2 * q * bu * ctrl.x + bu * bu * hitP.x;
          const y = q * q * LANE_U + 2 * q * bu * ctrl.y + bu * bu * hitP.y;
          this.bead(P, x, y, 3.4, pal.ink, ga);
        }
        const tb = seg(t, 87.74, 88.63);
        if (tb > 0 && tb < 1) this.bead(P, lerp(hitP.x + 70, LANE_END, tb), LANE_T, 3.4, pal.ink, ga);
      }
    }

    // secrets swap only in the declared header; the body keeps its placeholder; replies are scrubbed
    const sa = win(t, 88.99, 89.5, 95.79, 96.26);
    if (sa > 0) {
      const y = LANE_A;
      const xm = rimX(y, V2);
      this.detent(P, SWAP_X, y, Math.PI / 2, 11, 0.9 * sa);
      const ou = seg(t, 89.1, 89.79);
      const bx = ou < 1 ? lerp(xm - 30, SWAP_X, eIO(ou)) : lerp(SWAP_X, PRISM.x - 45, eIO(seg(t, 91.26, 92.48)));
      const ba2 = sa * (1 - seg(t, 92.39, 92.56));
      this.bead(P, bx, y, 4.4, seg(t, 89.84, 90.21) > 0 ? pal.accent : pal.ink, ba2);
      this.ripple(P, SWAP_X, y, t, 89.84, 0.6, 6, 26, pal.accent, sa);
      const tx = SWAP_X + 26;
      const ta = sa * seg(t, 89.39, 89.79);
      P.flipText('silo_ref_9f2a', 'sk_live_••94a', tx, y - 28, 89.9, t, { alpha: ta, size: SMALL, from: pal.ink, to: pal.accentInk });
      this.lbl(P, 'silo_ref_9f2a', tx, y + 28, ta, { color: pal.ink });
      P.stroke(pal.wire, 0.5 * ta, P.HW);
      c.setLineDash([2, 4]);
      P.line(SWAP_X + 12, y + 14, tx - 6, y + 28);
      c.setLineDash([]);
      // the reply comes back through an amber comb at the rim and enters clean
      const ca = win(t, 92.3, 92.74, 95.95, 96.34);
      if (ca > 0) {
        P.stroke(pal.accent, 0.85 * ca, P.HW);
        P.line(COMB_X, y - 22, COMB_X, y + 22);
        for (let k = 0; k < 7; k++) P.line(COMB_X, y - 18 + k * 6, COMB_X + 9, y - 18 + k * 6);
      }
      const ru = seg(t, 93.0, 95.4);
      if (ru > 0 && ru < 1) {
        const x = lerp(LANE_END, xm - 40, eIO(ru));
        this.bead(P, x, y, 3.8, pal.ink, sa);
        for (let k = 0; k < 3; k++) {
          const ang = this.liveT * 5 + (k * TAU) / 3;
          const caught = x < COMB_X + 10;
          const sx = caught ? COMB_X + 12 + k * 3 : x + Math.cos(ang) * 9;
          const sy = caught ? y - 6 + k * 6 : y + Math.sin(ang) * 9;
          this.bead(P, sx, sy, 1.9, pal.accent, sa * (caught ? 1 - seg(t, 94.67, 95.3) : 1));
        }
      }
    }
  }

  // =====================================================================================
  // 3 · disk edge, kernel ring and checkpoints
  // =====================================================================================
  private frontDisk(P: Painter, t: number) {
    if (t < 96.42 || t > 138.72) return;
    const pal = P.pal;
    const c = P.ctx;
    const xr = rimX(W_Y);
    const xm = rimX(W_Y, V2);

    // the helper intercepts block writes outside, through a bounce buffer, into journal commits
    const wa = win(t, 96.8, 97.56, 125.6, 126.17);
    if (wa > 0) {
      this.lbl(P, 'virtio-blk', xr + 14, W_Y - 28, wa * (1 - seg(t, 112.9, 113.68)), { color: pal.ink });
      const cha = win(t, 103.1, 103.48, 112.9, 113.68);
      P.stroke(pal.wire, 0.55 * wa, P.HW);
      this.part(P, { x: xm, y: W_Y }, { x: CHAMBER.x - CHAMBER.R - 6, y: W_Y }, 0, eIO(seg(t, 96.93, 97.68)));
      if (cha > 0) {
        P.stroke(pal.ink, 0.8 * cha, P.HW);
        const cs = TAU * eIO(seg(t, 103.1, 103.48));
        c.beginPath();
        c.arc(CHAMBER.x, CHAMBER.y, CHAMBER.R, Math.PI - cs / 2, Math.PI + cs / 2);
        c.stroke();
      }
      const rail = eIO(seg(t, 105.3, 105.8));
      P.stroke(pal.ink, 0.6 * wa, P.HW);
      this.part(P, { x: RAIL0, y: W_Y }, { x: 1650, y: W_Y }, 0, rail);
      this.lbl(P, 'ext4 · jbd2', RAIL0 + 30, W_Y - 34, wa * seg(t, 105.64, 105.97), { color: pal.ink });
      // writes: out to the rim, held in the buffer, then each commit lands as a block on the rail
      for (let k = 0; k < 12; k++) {
        const t0 = k < 3 ? 97.18 + k * 1.1 : 103.37 + (k - 3) * 0.62;
        const tOut = t0 + 0.7;
        const tIn = Math.max(tOut, 103.53 + k * 0.42);
        const tBuf = tIn + 0.45;
        const tGo = Math.max(tBuf + 0.3, 105.64 + k * 0.22);
        const tLand = tGo + 0.6;
        if (t < t0) continue;
        let x: number;
        if (t < tOut) x = lerp(xm - 60, xr - 4 - (k < 3 ? k * 9 : 0), eIO(seg(t, t0, tOut)));
        else if (t < tIn) x = xr - 4 - (k < 3 ? k * 9 : 0);
        else if (t < tBuf) x = lerp(xr - 4, CHAMBER.x - 6 + (k % 3) * 6, eIO(seg(t, tIn, tBuf)));
        else if (t < tGo) x = CHAMBER.x - 6 + (k % 3) * 6;
        else if (t < tLand) x = lerp(CHAMBER.x, BLOCK_X(k), eIO(seg(t, tGo, tLand)));
        else x = BLOCK_X(k);
        if (t < tLand) this.bead(P, x, W_Y, 3.4, pal.ink, wa);
        if (t >= tIn && t < tGo) {
          // the bounce copy the helper parses, kept apart from guest memory
          const bu = seg(t, tIn, tIn + 0.3);
          P.stroke(pal.ink, 0.6 * wa * bu, P.HW);
          P.circle(CHAMBER.x - 6 + (k % 3) * 6, W_Y - 12 * bu, 3.4);
        }
        if (t >= tLand && k !== 11) {
          const cu = click(seg(t, tLand, tLand + 0.3));
          P.fill(pal.ink, 0.9 * wa);
          c.fillRect(x - 3, W_Y - 11 * cu, 6, 22 * cu);
        }
      }
      // unjournaled metadata: a hollow bracket in the rail where a commit would be
      const gu = click(seg(t, 110.6, 111.07));
      if (gu > 0) {
        const gx = BLOCK_X(11);
        P.stroke(pal.accent, wa, P.HW * 1.1);
        c.strokeRect(gx - 7, W_Y - 12 * gu, 14, 24 * gu);
        this.lbl(P, 'gap', gx, W_Y - 34, wa * seg(t, 110.74, 111.28) * (1 - seg(t, 112.9, 113.68)), { align: 'center', color: pal.accentInk });
      }
      // a raw mounted write never reaches /dev/vda
      const va = win(t, 107.9, 108.24, 112.9, 113.68);
      if (va > 0) {
        const x0 = rimX(RAW_Y, V2) - 60;
        P.stroke(pal.wire, 0.45 * va, P.HW);
        c.setLineDash([3, 6]);
        P.line(rimX(RAW_Y, V2), RAW_Y, VDA_X - 8, RAW_Y);
        c.setLineDash([]);
        const hit = 108.7;
        const u = seg(t, 108.03, hit);
        const back = eIO(seg(t, hit + 0.05, hit + 0.5));
        if (u > 0) this.bead(P, lerp(x0, VDA_X - 8, eIO(u)) - 50 * back, RAW_Y, 3.6, pal.ink, va * (1 - seg(t, hit + 0.3, hit + 0.6)));
        this.bar(P, VDA_X, RAW_Y, 0, 14, pal.bad, va * seg(t, hit - 0.1, hit));
        this.ripple(P, VDA_X, RAW_Y, t, hit, 0.6, 6, 26, pal.bad, va);
        this.lbl(P, '/dev/vda', VDA_X + 16, RAW_Y, va, { color: pal.ink });
      }
    }

    // a kernel observer streams unverified reports; only exact keys snap them to facts
    const ka = win(t, 112.9, 113.81, 125.6, 126.17);
    if (ka > 0) {
      c.setLineDash([2, 5]);
      P.stroke(pal.ink, 0.75 * ka, P.HW);
      const ks = TAU * eIO(seg(t, 113.03, 113.94));
      c.beginPath();
      c.arc(KRING.x, KRING.y, KRING.R, -Math.PI / 2, -Math.PI / 2 + ks);
      c.stroke();
      const tx0 = KRING.x + KRING.R + 6;
      this.part(P, { x: tx0, y: TRACK_Y }, { x: NOTCH_X - 12, y: TRACK_Y }, 0, eIO(seg(t, 113.55, 114.56)));
      c.setLineDash([]);
      this.lbl(P, 'Linux 6.12', KRING.x, KRING.y - KRING.R - 22, ka * seg(t, 113.42, 114.07), { color: pal.ink, align: 'center' });
      // the notch where reports drop under flood
      P.stroke(pal.accent, 0.85 * ka * seg(t, 124.0, 124.25), P.HW * 1.1);
      c.beginPath();
      c.arc(NOTCH_X, TRACK_Y, 12, 0, Math.PI);
      c.stroke();
      this.lbl(P, 'gap', NOTCH_X, TRACK_Y + 34, ka * seg(t, 124.17, 124.51), { align: 'center', color: pal.accentInk });
      // a report bead orbits the ring before it is sent
      const orbit = this.liveT * 2.2;
      this.bead(P, KRING.x + Math.cos(orbit) * KRING.R, KRING.y + Math.sin(orbit) * KRING.R, 2.6, pal.ink, ka * seg(t, 113.81, 114.32));
      const speed = 300;
      for (let k = 0; k < 22; k++) {
        const t0 = 114.2 + k * 0.48;
        if (t < t0) continue;
        const x = tx0 + (t - t0) * speed;
        const sn = SNAP.find((s) => Math.abs(t0 + (s.x - tx0) / speed - s.t0) < 0.24);
        if (sn) {
          const tArr = t0 + (sn.x - tx0) / speed;
          const xx = Math.min(x, sn.x);
          const locked = t >= tArr;
          P.stroke(locked ? pal.ok : pal.ink, ka, P.HW * 1.2);
          P.circle(xx, TRACK_Y, 4.6);
          if (locked) this.bead(P, xx, TRACK_Y, 2.4, pal.ok, ka);
          continue;
        }
        if (x > NOTCH_X - 14) continue;
        P.stroke(pal.ink, 0.7 * ka, P.HW * 1.1);
        P.circle(x, TRACK_Y, 4.2);
      }
      // the snap fires when its keyed report arrives right under the matching fact
      for (const sn of SNAP) {
        const su = click(seg(t, sn.t0 + 0.05, sn.t0 + 0.4));
        if (su <= 0) continue;
        P.stroke(pal.ok, 0.9 * ka, P.HW);
        P.line(sn.x, W_Y + 12, sn.x, lerp(W_Y + 12, TRACK_Y - 6, su));
        this.ripple(P, sn.x, TRACK_Y, t, sn.t0 + 0.4, 0.6, 5, 22, pal.ok, ka);
        this.lbl(P, sn.key, sn.x + 14, (W_Y + TRACK_Y) / 2, ka * seg(t, sn.t0 + 0.3, sn.t0 + 0.6), { color: pal.ok });
      }
      // a flood: the ring sends far more than the track carries; the overflow drops into the gap
      for (let k = 0; k < 26; k++) {
        const t0 = 124.13 + k * 0.065;
        if (t < t0) continue;
        const x = tx0 + (t - t0) * 560;
        if (x < NOTCH_X - 12) {
          P.stroke(pal.ink, 0.6 * ka, P.HW);
          P.circle(x, TRACK_Y, 3.6);
        } else {
          const d = seg(x, NOTCH_X - 12, NOTCH_X + 40);
          P.stroke(pal.accent, 0.7 * ka * (1 - d), P.HW);
          P.circle(NOTCH_X - 6 + 12 * d, TRACK_Y + 4 + 10 * d, 3.6 * (1 - 0.5 * d));
        }
      }
    }

    // copy-before-write checkpoints over a ribbon of blocks
    const ca = win(t, 125.77, 126.33, 138.1, 138.58);
    if (ca > 0) {
      const x0 = rimX(RIB_Y);
      P.stroke(pal.wire, 0.5 * ca, P.HW);
      P.line(rimX(RIB_Y, V2), RIB_Y, RIB_X(0) - 18, RIB_Y);
      const writes = CK_GROUPS.flatMap((gp, gi) => gp.cells.map((cell, j) => ({ cell, t0: gp.t[j], gi, j })));
      const restore = click(seg(t, 135.3, 135.7));
      for (let k = 0; k < RIB_N; k++) {
        const x = RIB_X(k);
        const cu = eIO(seg(t, 125.85 + k * 0.035, 126.09 + k * 0.035));
        if (cu <= 0) continue;
        P.stroke(pal.ink, 0.7 * ca, P.HW);
        c.strokeRect(x - 11, RIB_Y - 11 * cu, 22, 22 * cu);
        const w = writes.find((wr) => wr.cell === k);
        const written = w ? seg(t, w.t0 + 0.55, w.t0 + 0.75) : 0;
        const back = w && w.gi === 1 ? restore : 0;
        // the old block, then the new one once the write lands, then the old one again on restore
        const newA = written * (1 - back);
        const oldA = (1 - written) + back;
        if (oldA > 0.01) {
          P.fill(pal.ink, 0.45 * ca * clamp(oldA) * cu);
          c.fillRect(x - 5, RIB_Y - 5, 10, 10);
        }
        if (newA > 0.01) {
          P.fill(pal.ink, 0.9 * ca * newA);
          c.fillRect(x - 6, RIB_Y - 6, 12, 12);
        }
        if (back > 0 && back < 1) this.ripple(P, x, RIB_Y, t, 135.35, 0.6, 10, 26, pal.ok, ca);
      }
      for (const w of writes) {
        // a write arrives; just before it lands, the old block lifts into its checkpoint
        const u = seg(t, w.t0 - 0.6, w.t0 + 0.6);
        const cx = RIB_X(w.cell);
        if (u > 0 && u < 1) this.bead(P, lerp(x0 - 40, cx, eIO(u)), RIB_Y, 3.6, pal.ink, ca);
        const lu = eIO(seg(t, w.t0 - 0.1, w.t0 + 0.45));
        if (lu > 0) {
          const gp = CK_GROUPS[w.gi];
          const tx = gp.x - 18 + w.j * 18;
          const ty = CK_Y + 18;
          const lx = lerp(cx, tx, lu);
          const ly = lerp(RIB_Y, ty, lu);
          P.stroke(pal.ink, 0.85 * ca, P.HW);
          c.strokeRect(lx - 6, ly - 6, 12, 12);
          if (w.gi === 1 && restore > 0) {
            // restored: a copy drops back into its cell
            const dy = lerp(ty, RIB_Y, restore);
            P.stroke(pal.ok, ca * (1 - restore * 0.6), P.HW);
            c.strokeRect(lerp(tx, cx, restore) - 6, dy - 6, 12, 12);
          }
        }
      }
      const groups = [...CK_GROUPS.map((g) => ({ x: g.x, seal: g.seal, name: g.name })), { x: CK3_X, seal: 134.0, name: 'ck-03' }];
      for (let gi = 0; gi < groups.length; gi++) {
        const gp = groups[gi];
        const ga2 = ca * seg(t, gp.seal - (gi === 2 ? 0.5 : 2.2), gp.seal - (gi === 2 ? 0.2 : 1.9));
        if (ga2 <= 0) continue;
        P.stroke(pal.ink, 0.8 * ga2, P.BW);
        P.line(gp.x - 30, CK_Y, gp.x + 30, CK_Y);
        this.lbl(P, gp.name, gp.x, CK_Y - 26, ga2, { align: 'center', color: gi === 1 ? mix(pal.muted, pal.ok, win(t, 135.18, 135.4, 136.5, 137.1)) : pal.muted });
        if (gi === 2) {
          // the restore saves where it stands first: a copy of the current blocks
          for (let j = 0; j < 3; j++) {
            P.stroke(pal.ink, 0.85 * ga2, P.HW);
            c.strokeRect(gp.x - 18 + j * 18 - 6, CK_Y + 18 - 6, 12, 12);
          }
        }
        if (gi > 0) {
          P.stroke(pal.ink, 0.45 * ga2, P.HW);
          P.line(groups[gi - 1].x + 34, CK_Y, gp.x - 34, CK_Y);
        }
        this.ripple(P, gp.x, CK_Y + 18, t, gp.seal, 0.7, 10, 30, pal.accent, ca);
      }
      const crcA = ca * Math.max(win(t, 128.53, 128.65, 129.1, 129.43), win(t, 130.0, 130.19, 130.78, 131.21), win(t, 134.0, 134.19, 134.8, 135.3));
      const crcX = t < 129.67 ? CK_GROUPS[0].x : t < 133.6 ? CK_GROUPS[1].x : CK3_X;
      this.lbl(P, 'CRC32C', crcX, CK_Y + 48, crcA, { align: 'center', color: pal.accentInk });
      // the rewind pulse runs back along the chain from ck-03 to ck-02
      const pu = seg(t, 134.31, 135.24);
      if (pu > 0 && pu < 1) this.bead(P, lerp(CK3_X, CK_GROUPS[1].x, eIO(pu)), CK_Y, AMBER_R, pal.accent, ca);
      // APFS clone on macOS: a fork ring that owns no blocks of its own
      const fa = win(t, 130.25, 131.0, 138.1, 138.58);
      if (fa > 0) {
        const s = { x: RIB_X(RIB_N - 1) + 14, y: RIB_Y + 8 };
        const e = { x: FORK_RING.x - FORK_RING.R * 0.8, y: FORK_RING.y - FORK_RING.R * 0.6 };
        const ctl = { x: s.x + 30, y: FORK_RING.y - 10 };
        P.stroke(pal.ink, 0.6 * fa, P.HW);
        c.beginPath();
        c.moveTo(s.x, s.y);
        c.quadraticCurveTo(ctl.x, ctl.y, e.x, e.y);
        c.stroke();
        this.lbl(P, 'APFS', s.x + 34, s.y + 52, fa * seg(t, 130.68, 131.1));
        P.stroke(pal.ink, 0.85 * fa, P.HW);
        const fs = TAU * eIO(seg(t, 130.78, 131.53));
        c.beginPath();
        c.arc(FORK_RING.x, FORK_RING.y, FORK_RING.R, -Math.PI / 2, -Math.PI / 2 + fs);
        c.stroke();
        this.lbl(P, '0 B', FORK_RING.x, FORK_RING.y, fa * seg(t, 131.21, 131.64), { align: 'center', color: pal.ink });
        // forks share blocks copy-on-write: dotted references back to the cells
        const sh = fa * seg(t, 135.9, 136.4);
        if (sh > 0) {
          c.setLineDash([2, 5]);
          for (const cell of [3, 8, 15]) {
            const pulse = 0.35 + 0.35 * win(t, 136.2 + cell * 0.04, 136.5 + cell * 0.04, 137.2, 137.8);
            P.stroke(pal.ink, sh * pulse, P.HW);
            P.line(FORK_RING.x - FORK_RING.R * 0.95, FORK_RING.y + 8, RIB_X(cell), RIB_Y + 14);
          }
          c.setLineDash([]);
        }
      }
    }
  }

  // =====================================================================================
  // 4 · Zig core, trust law and extensions
  // =====================================================================================
  private frontSpine(P: Painter, t: number) {
    if (t < 138.79 || t > 190.46) return;
    const pal = P.pal;
    const c = P.ctx;
    const out = 1 - seg(t, 189.6, 190.25);
    const z = Z4;
    const ca = seg(t, 139.42, 140.04) * out;

    // facts reach the core from the helper; drivers, clock and rng enter through interfaces
    c.setLineDash([3, 6]);
    P.stroke(pal.wire, 0.45 * ca, P.HW);
    P.line(H4.x + H4.R + 8, CY, z.x - z.R - 8, CY);
    c.setLineDash([]);
    const la = (1 - seg(t, 150.28, 150.8)) * out;
    this.lbl(P, 'Zig core', z.x, z.y + z.R + 30, ca * la, { align: 'center', color: pal.ink });
    for (const f of IFACE) {
      const ia = seg(t, f.t0 - 0.2, f.t0 + 0.2) * out;
      if (ia <= 0) continue;
      const p0 = polar(z, f.a, z.R + 4);
      const p1 = polar(z, f.a, z.R + 40);
      P.stroke(pal.ink, 0.75 * ia, P.HW);
      P.line(p0.x, p0.y, p1.x, p1.y);
      this.node(P, p0.x, p0.y, 5, pal.ink, ia);
      for (let k = 0; k < 6; k++) {
        const t0 = f.t0 + 0.1 + k * 0.9;
        const u = seg(t, t0, t0 + 0.55);
        if (u <= 0 || u >= 1 || t > 189.6) continue;
        const b = polar(z, f.a, lerp(z.R + 40, z.R + 4, eIO(u)));
        this.bead(P, b.x, b.y, 2.8, pal.ink, ia);
      }
      const lp = polar(z, f.a, z.R + 58);
      const align: CanvasTextAlign = f.name === 'drivers' ? 'left' : 'center';
      this.lbl(P, f.name, f.name === 'drivers' ? lp.x - 6 : lp.x, lp.y, ia * la, { align });
    }

    // the hash-chained record, written by the recorder outside the core
    const sa = seg(t, 148.3, 148.7) * out;
    if (sa > 0) {
      P.stroke(pal.ink, 0.6 * sa, P.HW);
      P.line(z.x + z.R + 8, CY, SPINE_X - 4, CY);
      const sp = eIO(seg(t, 148.3, 148.86));
      const top = SPINE_Y0 - 10;
      const bot = SPINE_Y0 + (SPINE_N - 1) * SPINE_PITCH + 10;
      P.stroke(pal.ink, 0.55 * sa, P.HW);
      P.line(SPINE_X, top, SPINE_X, lerp(top, bot, sp));
      let head = -1;
      for (let k = 0; k < SPINE_N; k++) {
        const tk = 148.46 + k * 0.115;
        const cu = click(seg(t, tk, tk + 0.25));
        if (cu <= 0) continue;
        head = k;
        const y = SPINE_Y0 + k * SPINE_PITCH;
        const len = (12 + 14 * hash01(k + 400)) * cu;
        const breathe = 0.75 + 0.25 * Math.sin(this.liveT * 1.1 - k * 0.75);
        P.stroke(pal.ink, 0.6 * sa * breathe, P.HW);
        P.line(SPINE_X, y, SPINE_X + len, y);
        if (k > 0) {
          // each entry carries the hash of the one before it
          P.stroke(pal.ink, 0.2 * sa, P.HW);
          c.beginPath();
          c.arc(SPINE_X - 1, y - SPINE_PITCH / 2, SPINE_PITCH / 2 - 4, Math.PI / 2, (3 * Math.PI) / 2);
          c.stroke();
        }
      }
      if (head >= 0) {
        const hy = SPINE_Y0 + head * SPINE_PITCH;
        this.lbl(P, 'sha256', SPINE_X + 40, hy, sa * la, { color: pal.ink });
      }
      this.lbl(P, 'record', SPINE_X, SPINE_Y0 - 38, sa * la, { align: 'center' });
      for (let k = 0; k < 68; k++) {
        const t0 = 148.38 + k * 0.6;
        const u = seg(t, t0, t0 + 0.5);
        if (u <= 0 || u >= 1 || t0 > 189.12) continue;
        this.bead(P, lerp(z.x + z.R + 8, SPINE_X - 6, u), CY, 2.4, pal.ink, 0.8 * sa);
      }
      // trial past records: a read head runs down the chain
      const rh = seg(t, 188.35, 189.6);
      // it fades as it reaches the last entry rather than vanishing there
      if (rh > 0 && rh < 1) this.bead(P, SPINE_X - 10, lerp(SPINE_Y0, SPINE_Y0 + (SPINE_N - 1) * SPINE_PITCH, rh), 4, pal.accent, out * (1 - seg(rh, 0.8, 1)));
    }

    // trust law: rules read only facts; precautions are walled off from allow
    const ta = seg(t, 150.6, 151.1) * out;
    const tdim = 1 - 0.7 * seg(t, 167.95, 168.59);
    if (ta > 0) {
      const ra = ta * tdim;
      c.lineCap = 'round';
      P.stroke(pal.accent, 0.9 * ra, P.BW);
      this.part(P, { x: SPINE_X + 30, y: RULE_N.y }, { x: RULE_N.x - 8, y: RULE_N.y }, 0, eIO(seg(t, 150.6, 151.2)));
      c.lineCap = 'butt';
      this.node(P, RULE_N.x, RULE_N.y, 7, pal.ink, ra * seg(t, 151.1, 151.43));
      const deny = win(t, 154.3, 154.43, 156.03, 156.57);
      for (let j = 0; j < 3; j++) {
        const o = RULE_OUT[j];
        const oa = ra * seg(t, 151.3 + j * 0.15, 151.81 + j * 0.15);
        if (oa <= 0) continue;
        const lose = j > 0 ? deny : 0;
        const col = j === 0 ? mix(pal.ink, pal.bad, deny) : pal.ink;
        P.stroke(col, 0.75 * oa * (1 - 0.6 * lose), P.HW);
        P.line(RULE_N.x + 8, RULE_N.y + (o.y - RULE_N.y) * 0.1, OUT_X - 10, o.y);
        this.lbl(P, o.name, OUT_LBL_X, o.y, oa * (1 - 0.6 * lose) * (1 - seg(t, 167.95, 168.59)), {
          color: j === 0 ? mix(pal.ink, pal.bad, deny) : pal.ink,
        });
        // three verdicts at once: deny beats hold, hold beats allow
        const bu = seg(t, 153.6, 154.3);
        if (bu > 0 && bu < 1) this.bead(P, lerp(RULE_N.x + 8, OUT_X - 10, eIO(bu)), lerp(RULE_N.y, o.y, eIO(bu)), 3.4, pal.ink, oa);
      }
      this.ripple(P, OUT_X - 10, RULE_OUT[0].y, t, 154.3, 0.6, 4, 10, pal.bad, ra);
      // precautions: reports (dotted) and opinions (dashed) feed only protective outcomes
      const pa = ta * tdim * seg(t, 156.7, 157.59);
      if (pa > 0) {
        const lu = eIO(seg(t, 156.7, 157.94));
        c.setLineDash([2, 5]);
        P.stroke(pal.ink, 0.7 * pa, P.HW);
        this.part(P, { x: SPINE_X + 30, y: PREC_N.y - 14 }, { x: PREC_N.x - 8, y: PREC_N.y - 2 }, 0, lu);
        c.setLineDash([7, 5]);
        this.part(P, { x: SPINE_X + 30, y: PREC_N.y + 14 }, { x: PREC_N.x - 8, y: PREC_N.y + 2 }, 0, lu);
        c.setLineDash([]);
        this.node(P, PREC_N.x, PREC_N.y, 7, pal.ink, pa * seg(t, 157.59, 158.12));
        for (let j = 0; j < 3; j++) {
          const o = PREC_OUT[j];
          const oa = pa * seg(t, 157.94 + j * 0.15, 158.53 + j * 0.15);
          if (oa <= 0) continue;
          const lit = win(t, o.t0 + 0.4, o.t0 + 0.5, o.t0 + 1.0, o.t0 + 1.4);
          P.stroke(pal.ink, (0.6 + 0.4 * lit) * oa, P.HW);
          P.line(PREC_N.x + 8, PREC_N.y + (o.y - PREC_N.y) * 0.1, OUT_X - 10, o.y);
          this.lbl(P, o.name, OUT_LBL_X, o.y, oa * (1 - seg(t, 167.95, 168.59)), { color: pal.ink });
          const bu = seg(t, o.t0, o.t0 + 0.5);
          if (bu > 0 && bu < 1) this.bead(P, lerp(PREC_N.x + 8, OUT_X - 10, eIO(bu)), lerp(PREC_N.y, o.y, eIO(bu)), 3.4, pal.ink, oa);
        }
        // the wall: no path from a precaution to allow
        const wu = eIO(seg(t, 158.3, 159.09));
        P.stroke(pal.ink, 0.95 * pa, P.BW * 1.1);
        this.part(P, { x: RULE_N.x - 60, y: WALL_Y }, { x: 1420, y: WALL_Y }, 0.5 - 0.5 * wu, 0.5 + 0.5 * wu);
        const cap = pa * seg(t, 158.97, 159.2);
        P.stroke(pal.ink, 0.95 * cap, P.BW);
        P.line(RULE_N.x - 60, WALL_Y - 8, RULE_N.x - 60, WALL_Y + 8);
        P.line(1420, WALL_Y - 8, 1420, WALL_Y + 8);
        const pr = seg(t, 165.5, 165.95);
        if (pr > 0) {
          const back = eIO(seg(t, 165.99, 166.4));
          const y = lerp(PREC_N.y, WALL_Y + 5, eIO(pr)) + 40 * back;
          this.bead(P, PREC_N.x + 40, y, 3.4, pal.ink, pa * (1 - seg(t, 166.24, 166.56)));
          this.ripple(P, PREC_N.x + 40, WALL_Y, t, 165.95, 0.6, 5, 24, pal.bad, pa);
        }
      }
    }

    // extensions: a rule-only arc, an executable computer, and a disposable fork with no network
    const xa = out;
    const aa = seg(t, 168.4, 169.09) * xa;
    if (aa > 0) {
      const sw = 240 * DEG * eIO(seg(t, 168.46, 169.34));
      P.stroke(pal.ink, 0.85 * aa, P.HW * 1.1);
      c.beginPath();
      c.arc(RULE_ARC.x, RULE_ARC.y, RULE_ARC.R, -Math.PI / 2 - sw / 2, -Math.PI / 2 + sw / 2);
      c.stroke();
      c.setLineDash([3, 6]);
      P.stroke(pal.wire, 0.4 * aa, P.HW);
      P.line(SPINE_X + 34, RULE_ARC.y, RULE_ARC.x - RULE_ARC.R - 10, RULE_ARC.y);
      c.setLineDash([]);
      this.bead(P, RULE_ARC.x, RULE_ARC.y - RULE_ARC.R, AMBER_R * click(seg(t, 169.59, 170.03)), pal.accent, aa);
    }
    const ea = seg(t, 171.6, 172.17) * xa;
    if (ea > 0) {
      this.lbl(P, 'ext', EXT.x, EXT.y - EXT.R - 24, ea, { align: 'center', color: pal.ink });
      // manifest-enforced tools: three fixed notches on its boundary
      for (let j = 0; j < 3; j++) {
        const a = (125 + j * 20) * DEG;
        const p0 = polar(EXT, a, EXT.R + 4);
        const p1 = polar(EXT, a, EXT.R + 13);
        P.stroke(pal.ink, 0.7 * ea * seg(t, TOOL_T[j], TOOL_T[j] + 0.3), P.BW);
        P.line(p0.x, p0.y, p1.x, p1.y);
      }
      const ca2 = seg(t, 182.4, 182.77) * xa;
      if (ca2 > 0) {
        const yo = EXT.y - 18;
        const yi = EXT.y + 18;
        const x0 = EXT.x + Math.sqrt(EXT.R * EXT.R - 18 * 18) + 8;
        P.stroke(pal.wire, 0.6 * ca2, P.HW);
        P.line(x0, yo, 1760, yo);
        P.line(x0, yi, 1760, yi);
        const ou = seg(t, 182.59, 183.51);
        if (ou > 0 && ou < 1) this.bead(P, lerp(x0, 1760, ou), yo, 3.2, pal.ink, ca2);
        const hx = 1680;
        P.fill(pal.paper, ca2);
        P.disc(hx, yi, 12);
        P.stroke(pal.accent, 0.9 * ca2, P.HW * 1.1);
        P.circle(hx, yi, 12 * click(seg(t, 182.86, 183.19)));
        const iu = seg(t, 183.42, 184.07);
        const ib = iu < 1 ? lerp(1760, hx, eIO(iu)) : hx;
        if (iu > 0) this.bead(P, ib + seat(t, 184.07, 3), yi, 3.6, pal.ink, ca2);
        const ru = seg(t, 187.9, 188.29);
        if (ru > 0 && ru < 1) this.bead(P, lerp(hx, x0, eIO(ru)), yi, 3.6, pal.ink, ca2);
      }
    }
    const fa = win(t, 185.01, 185.58, 188.29, 189.02);
    if (fa > 0) {
      this.lbl(P, 'fork · 0 net', FORK.x, FORK.y + FORK.R + 28, fa, { align: 'center', color: pal.ink });
      // a test run sweeps the fork, then sends its opinion up to the extension
      const su = seg(t, 185.8, 187.1);
      if (su > 0 && su < 1) {
        const ang = -Math.PI / 2 + su * TAU * 2;
        P.stroke(pal.ink, 0.7 * fa, P.HW);
        P.line(FORK.x, FORK.y, FORK.x + Math.cos(ang) * (FORK.R - 8), FORK.y + Math.sin(ang) * (FORK.R - 8));
      }
      c.setLineDash([3, 5]);
      P.stroke(pal.wire, 0.5 * fa * seg(t, 187.1, 187.33), P.HW);
      P.line(FORK.x, FORK.y - FORK.R - 6, EXT.x, EXT.y + EXT.R + 6);
      c.setLineDash([]);
      const ou = seg(t, 187.26, 187.8);
      if (ou > 0 && ou < 1) this.bead(P, FORK.x, lerp(FORK.y - FORK.R - 6, EXT.y + EXT.R + 6, eIO(ou)), 3.6, pal.ink, fa);
    }
  }

  // =====================================================================================
  // 5 · access, Git and recipes
  // =====================================================================================
  private frontWorkflow(P: Painter, t: number) {
    if (t < 190.39 || t > 217.0) return;
    const pal = P.pal;
    const c = P.ctx;
    const out = 1 - seg(t, 216.08, 216.73);
    const gH = this.helperGeo(t);
    const gE = this.engineGeo(t);
    const da = seg(t, 190.8, 191.4) * out;
    this.lbl(P, 'engine', gE.x, gE.y + gE.R + 32, seg(t, 191.4, 193.03) * out, { align: 'center' });
    if (da <= 0) return;

    // your Mac: an anchor on the left
    this.node(P, DEV.x, DEV.y, 22, pal.ink, da);
    this.bead(P, DEV.x, DEV.y, 4, pal.ink, da);

    const p1 = seg(t, 190.6, 191.1) * (1 - seg(t, 205.3, 206.27)) * out;
    if (p1 > 0) {
      // ssh with a per-computer key; agent and port forwarding are cut
      const a = { x: DEV.x + 24, y: DEV.y - 10 };
      const b = polar(gH, SSH_A, gH.R + 4);
      P.stroke(pal.ink, 0.7 * p1, P.HW);
      this.part(P, a, b, 0, eIO(seg(t, 190.7, 191.6)));
      this.lbl(P, 'ssh', lerp(a.x, b.x, 0.22), lerp(a.y, b.y, 0.22) - 22, p1 * seg(t, 191.2, 191.6), { align: 'center', color: pal.ink });
      for (let j = 0; j < 2; j++) {
        const u = 0.48 + j * 0.22;
        const s = { x: lerp(a.x, b.x, u), y: lerp(a.y, b.y, u) };
        const sa = p1 * seg(t, 193.5 + j * 0.3, 193.77 + j * 0.3);
        const cut = click(seg(t, 195.3 + j * 0.6, 195.6 + j * 0.6));
        P.stroke(pal.wire, 0.6 * sa * (1 - 0.5 * cut), P.HW);
        P.line(s.x, s.y - 3, s.x + 8, s.y - 40);
        this.cross(P, s.x + 9, s.y - 46, 6 * cut, pal.bad, sa);
      }
      // editor links back to your Mac register as channels on a bracket outside the rim
      const e0 = polar(gH, EDIT_A, gH.R + 4);
      const ea = p1 * seg(t, 196.5, 197.3);
      c.setLineDash([4, 6]);
      P.stroke(pal.wire, 0.6 * ea, P.HW);
      this.part(P, e0, { x: DEV.x + 24, y: DEV.y + 10 }, 0, eIO(seg(t, 196.5, 198.3)));
      c.setLineDash([]);
      const bk = polar(gH, EDIT_A, gH.R + 22);
      P.stroke(pal.ink, 0.6 * ea, P.HW);
      P.line(bk.x + 4, bk.y - 18, bk.x, bk.y - 18);
      P.line(bk.x, bk.y - 18, bk.x, bk.y + 18);
      P.line(bk.x, bk.y + 18, bk.x + 4, bk.y + 18);
      for (let j = 0; j < 2; j++) {
        const cu = click(seg(t, 198.5 + j * 0.35, 198.77 + j * 0.35));
        P.stroke(pal.ink, 0.8 * ea, P.BW);
        P.line(bk.x - 2, bk.y - 7 + j * 14, bk.x - 2 - 9 * cu, bk.y - 7 + j * 14);
      }
      // a Git push over HTTPS: the token is swapped at the helper on the way out
      const g0 = polar(gH, GIT_A, gH.R - 40);
      const g1 = polar(gH, GIT_A, gH.R + 4);
      const ga = p1 * seg(t, 200.2, 200.67);
      if (ga > 0) {
        P.stroke(pal.ink, 0.65 * ga, P.HW);
        P.line(g1.x, g1.y, GH5.x - 10, GH5.y);
        this.node(P, GH5.x, GH5.y, 5, pal.muted, ga);
        this.lbl(P, 'api.github.com', GH5.x + 16, GH5.y, ga);
        this.lbl(P, 'HTTPS', 1180, 692, ga * seg(t, 200.5, 201.19));
        const u = seg(t, 200.5, 202.21);
        const v = seg(t, 202.66, 203.69);
        const x = v > 0 ? lerp(g1.x, GH5.x - 10, eIO(v)) : lerp(g0.x, g1.x, eIO(u));
        const y = v > 0 ? lerp(g1.y, GH5.y, eIO(v)) : lerp(g0.y, g1.y, eIO(u));
        this.bead(P, x, y, 4, t > 202.3 ? pal.accent : pal.ink, ga * (1 - seg(t, 203.69, 204.0)));
        this.ripple(P, g1.x, g1.y, t, 202.3, 0.6, 6, 26, pal.accent, ga);
        P.flipText('silo_ref_9f2a', 'sk_live_••94a', 1150, 612, 202.35, t, { alpha: ga, size: SMALL, from: pal.ink, to: pal.accentInk });
      }
    }

    // the recipe: a proposal in a dashed bracket, a fail-closed preflight, and your approval
    const ra = seg(t, 205.95, 206.6) * out;
    if (ra > 0) {
      const bx0 = STANZA_X - 18;
      const bx1 = STANZA_X + 312;
      const by0 = STANZA_Y[0] - 22;
      const by1 = STANZA_Y[3] + 22;
      c.setLineDash([4, 5]);
      P.stroke(pal.ink, 0.55 * ra, P.HW);
      P.line(bx0 + 8, by0, bx0, by0);
      P.line(bx0, by0, bx0, by1);
      P.line(bx0, by1, bx0 + 8, by1);
      P.line(bx1 - 8, by0, bx1, by0);
      P.line(bx1, by0, bx1, by1);
      P.line(bx1, by1, bx1 - 8, by1);
      c.setLineDash([]);
      this.lbl(P, 'recipe.toml', bx0, by0 - 26, ra);
      for (let j = 0; j < 4; j++) {
        P.typeText(STANZA[j], STANZA_X, STANZA_Y[j], STANZA_T[j], 60, t, { size: 17, color: pal.ink, alpha: ra * 0.9, blinkT: this.liveT });
      }
      const su = seg(t, 212.2, 213.9);
      if (su > 0 && su < 1) {
        const y = lerp(by0 + 4, by1 - 4, su);
        c.lineCap = 'round';
        P.stroke(pal.accent, ra, P.BW);
        P.line(bx0 + 6, y, bx1 - 6, y);
        c.lineCap = 'butt';
      }
      for (let j = 0; j < 4; j++) {
        const pass = seg(t, 212.2 + ((STANZA_Y[j] - by0) / (by1 - by0)) * 1.7, 212.4 + ((STANZA_Y[j] - by0) / (by1 - by0)) * 1.7);
        this.bead(P, bx0 - 12, STANZA_Y[j], 2.4, pal.accent, ra * pass * (1 - seg(t, 214.5, 215.5)));
      }
      P.check(bx0 + P.measure('recipe.toml', SMALL) + 22, by0 - 26, 15, pal.ok, ra, eO(seg(t, 214.1, 214.7)));
      // the approved policy is copied into the engine; the repo's bracket stays where it was
      const cu = eIO(seg(t, 214.5, 215.7));
      if (cu > 0) {
        const r = lerp(30, gE.R, cu);
        const cy = lerp((by0 + by1) / 2 + 40, gE.y, cu);
        const sw = lerp(70, 110, cu) * DEG;
        c.lineCap = 'round';
        P.stroke(pal.accent, ra, lerp(P.BW, P.BW * 1.6, cu));
        c.beginPath();
        c.arc(gE.x, cy, r, -Math.PI / 2 - sw / 2, -Math.PI / 2 + sw / 2);
        c.stroke();
        c.lineCap = 'butt';
        this.ripple(P, gE.x, gE.y, t, 215.7, 0.8, gE.R, gE.R + 30, pal.accent, ra);
      }
    }
  }

  // =====================================================================================
  // 6 · fault simulation and fail-closed boundaries
  // =====================================================================================
  private frontVerify(P: Painter, t: number) {
    if (t < 218.23 || t > 256.18) return;
    const pal = P.pal;
    const c = P.ctx;
    const z = Z6;
    const out = 1 - seg(t, 255.63, 256.13);

    // a deterministic simulator throws millions of histories at the real core
    const fa = seg(t, 218.63, 219.21) * out;
    const fdim = 1 - 0.7 * seg(t, 236.08, 236.71);
    const focus = win(t, 232.18, 232.54, 235.66, 236.08);
    if (fa > 0) {
      const burst = Math.floor(Math.max(0, t - 218.82) / BURST);
      const local = t - 218.82 - burst * BURST;
      for (let k = 0; k < TRAJ_N; k++) {
        const isRed = k === RED_K && t > 232.28;
        if (isRed) continue;
        const ang = k * 15 * DEG;
        const n = Math.min(8, Math.floor(local / 0.04) + 1);
        const pts: Pt[] = [polar(z, ang, z.R + 12)];
        for (let j = 1; j <= n; j++) {
          const jit = (hash01(k * 977 + burst * 131 + j * 17) - 0.5) * 7 * DEG;
          pts.push(polar(z, ang + jit, z.R + 12 + j * 18));
        }
        const ka = fa * fdim * (1 - 0.65 * focus) * (0.55 + 0.45 * (1 - seg(local, 0.3, BURST)));
        P.stroke(pal.ink, 0.55 * ka, P.HW);
        c.beginPath();
        c.moveTo(pts[0].x, pts[0].y);
        for (let j = 1; j < pts.length; j++) c.lineTo(pts[j].x, pts[j].y);
        c.stroke();
        const tip = pts[pts.length - 1];
        const crash = hash01(k * 131 + burst * 7) < 0.1 && t > 227.38;
        this.bead(P, tip.x, tip.y, 2.4, crash ? pal.bad : pal.ink, ka);
      }
      this.lbl(P, 'fault sim', z.x, z.y - 292, fa * (1 - seg(t, 236.08, 236.62)), { align: 'center' });
      const cu = eIO(seg(t, 219.02, 225.58));
      const n = Math.round(2 ** (20 * cu));
      this.lbl(P, fmtCount(n), z.x, z.y + 300, fa * (1 - seg(t, 236.08, 236.62)), { align: 'center', color: pal.ink, size: 22 });
    }
    // one failing history, jagged and long, shrinks to the minimal sequence that still fails
    const ra = win(t, 232.28, 232.54, 255.63, 256.13);
    if (ra > 0) {
      const ang = RED_K * 15 * DEG;
      const stages = [
        { n: 12, jit: 13, a: 1 - seg(t, 233.28, 233.46) },
        { n: 6, jit: 9, a: win(t, 233.28, 233.46, 234.18, 234.4) },
        { n: 3, jit: 0, a: seg(t, 234.18, 234.4) },
      ];
      const amber = seg(t, 234.68, 234.96);
      for (const st of stages) {
        if (st.a <= 0.003) continue;
        const pts: Pt[] = [];
        const r0 = z.R + 12;
        const r1 = st.n === 3 ? z.R + 120 : z.R + 182;
        for (let j = 0; j <= st.n; j++) {
          const r = lerp(r0, r1, j / st.n);
          const off = j === 0 || j === st.n ? 0 : (j % 2 ? 1 : -1) * st.jit;
          const p = polar(z, ang, r);
          pts.push({ x: p.x - Math.sin(ang) * off, y: p.y + Math.cos(ang) * off });
        }
        const col = st.n === 3 ? mix(pal.bad, pal.accent, amber) : pal.bad;
        const la = ra * st.a * (1 - 0.4 * seg(t, 236.08, 236.71));
        P.stroke(col, 0.95 * la, P.BW);
        c.beginPath();
        c.moveTo(pts[0].x, pts[0].y);
        for (let j = 1; j < pts.length; j++) c.lineTo(pts[j].x, pts[j].y);
        c.stroke();
        for (const p of pts) this.bead(P, p.x, p.y, st.n === 3 ? 4.2 : 2.6, col, la);
      }
    }

    // the gates: four boundaries that fail closed
    const gA = seg(t, 236.28, 236.79) * out;
    if (gA <= 0) return;
    for (let j = 0; j < 4; j++) {
      const y = GY[j];
      const ga = gA * seg(t, 236.28 + j * 0.15, 236.71 + j * 0.15);
      P.stroke(pal.ink, 0.95 * ga, P.BW);
      P.line(GX0, y - 13, GX0, y + 13);
      P.stroke(pal.wire, 0.6 * ga, P.HW);
      if (j === 0) {
        P.line(GX0, y, V6.x - H6.R - 4, y);
        P.line(V6.x + H6.R + 4, y, ADJ.x - ADJ_H - 4, y);
        P.line(ADJ.x + ADJ_H + 4, y, GX1, y);
      } else if (j === 1) {
        P.line(GX0, y, 1452, y);
        const br = click(seg(t, T403, T403 + 0.35));
        P.line(1488, y, 1540 - 22 * br, y);
        P.stroke(pal.wire, 0.6 * ga * (1 - 0.6 * br), P.HW);
        P.line(1540 + 22 * br, y, GX1, y);
      } else if (j === 2) {
        P.line(GX0, y, 1545, y);
      } else {
        P.line(GX0, y, 1456, y);
        c.setLineDash([3, 6]);
        P.line(1484, y, GX1, y);
        c.setLineDash([]);
      }
      // hostile-guest attacks strike every gate and fall back
      for (let v = 0; v < ATTACKS.length; v++) {
        const t0 = ATTACKS[v].t0 + 0.2 + j * 0.07;
        const u = seg(t, t0, t0 + 0.45);
        if (u <= 0) continue;
        const back = eIO(seg(t, t0 + 0.5, t0 + 0.85));
        const x = lerp(1070, GX0 - 6, eIO(u)) - 40 * back;
        this.bead(P, x, y, 3.2, pal.bad, ga * (1 - seg(t, t0 + 0.6, t0 + 0.9)));
        this.ripple(P, GX0, y, t, t0 + 0.45, 0.5, 6, 22, pal.bad, ga);
      }
      this.ripple(P, GX0, y, t, 243.98 + j * 0.15, 0.7, 8, 34, pal.ink, ga);
    }
    for (const at of ATTACKS) {
      this.lbl(P, at.name, 1455, 228, gA * win(t, at.t0, at.t0 + 0.3, at.t1 - 0.3, at.t1), { align: 'center', color: pal.bad });
    }

    // (1) a broken helper stops only its VM; the computer beside it runs on
    const ha = gA * win(t, 246.48, 246.88, 249.58, 250.08);
    const adjA = gA * seg(t, 236.45, 236.97);
    this.collar(P, { x: ADJ.x, y: ADJ.y, R: ADJ_H }, 0.62 * adjA, { start: -Math.PI / 2, sweep: TAU * eIO(seg(t, 236.45, 237.06)) });
    this.lbl(P, 'helper', V6.x, V6.y + H6.R + 22, ha, { align: 'center', color: mix(pal.muted, pal.bad, win(t, 246.48, 246.68, 248.68, 249.28)) });

    // (2) a certificate error cuts the traffic
    const tA = gA * seg(t, 236.79, 237.24);
    const tlsBad = win(t, T403 - 0.05, T403 + 0.05, 255.08, 255.63);
    P.fill(pal.paper, tA);
    P.stroke(mix(pal.ink, pal.bad, tlsBad), 0.9 * tA, P.HW * 1.1);
    this.diamond(P, 1470, GY[1], 18, 18, 1);
    this.lbl(P, 'TLS', 1470, GY[1] - 32, tA * seg(t, 249.08, 249.48), { align: 'center', color: pal.ink });
    this.bar(P, 1540, GY[1], 0, 13, pal.bad, gA * seg(t, T403, T403 + 0.1));
    this.lbl(P, '403', 1540, GY[1] - 30, gA * seg(t, T403 + 0.1, T403 + 0.4), { align: 'center', color: pal.bad });

    // (3) a full disk pauses writes with its checkpoints intact
    const dA = gA;
    for (let k = 0; k < 4; k++) {
      const x = DISK_X(k);
      P.stroke(pal.ink, 0.7 * dA, P.HW);
      c.strokeRect(x - 9, GY[2] - 9, 18, 18);
      P.fill(pal.ink, 0.6 * dA);
      c.fillRect(x - 4, GY[2] - 4, 8, 8);
    }
    for (let k = 0; k < 40; k++) {
      const t0 = 237.15 + k * 0.38;
      if (t < t0 || t0 > T_ENOSPC) continue;
      // writes not yet past the pause point stop where they are; those already past it land
      const xh = 1250 + (T_ENOSPC - t0) * 260;
      const x = xh < 1456 ? 1250 + (Math.min(t, T_ENOSPC) - t0) * 260 : 1250 + (t - t0) * 260;
      if (x > 1545) continue;
      this.bead(P, x, GY[2], 2.6, pal.ink, 0.8 * dA);
    }
    const pb = click(seg(t, T_ENOSPC + 0.3, T_ENOSPC + 0.65));
    if (pb > 0) this.bead(P, 1470, lerp(GY[2] - 40, GY[2], pb), AMBER_R, pal.accent, dA);
    this.lbl(P, 'ENOSPC', 1330, GY[2] - 28, dA * seg(t, T_ENOSPC, T_ENOSPC + 0.3), { color: pal.bad });
    const ckA = dA * seg(t, T_ENOSPC + 0.6, T_ENOSPC + 1.0);
    for (let j = 0; j < 2; j++) {
      const x = DISK_X(2 * j);
      P.stroke(pal.ok, ckA, P.BW);
      P.line(x, GY[2] - 14, x, GY[2] - 22);
      this.lbl(P, j === 0 ? 'ck-01' : 'ck-02', x, GY[2] - 36, ckA, { align: 'center', color: pal.ok });
    }

    // (4) a hold that times out becomes a deny
    const hA = gA * seg(t, T_HOLD - 0.3, T_HOLD);
    if (hA > 0) {
      const den = seg(t, T_DENY, T_DENY + 0.15);
      P.fill(pal.paper, hA);
      P.disc(1470, GY[3], 14);
      P.stroke(mix(pal.accent, pal.bad, den), hA, P.BW);
      P.circle(1470, GY[3], 14);
      this.bead(P, 1470, GY[3], 4, pal.ink, hA * (1 - den));
      const left = 1 - seg(t, T_HOLD + 0.1, T_DENY);
      if (left > 0) {
        P.stroke(pal.accent, 0.8 * hA, P.HW);
        c.beginPath();
        c.arc(1470, GY[3], 22, -Math.PI / 2, -Math.PI / 2 + TAU * left);
        c.stroke();
      }
      this.bar(P, 1500, GY[3], 0, 13, pal.bad, gA * den);
      if (t < T_DENY) this.lbl(P, 'hold', 1496, GY[3] - 28, hA, { color: pal.accentInk });
      else P.flipText('hold', 'deny', 1496, GY[3] - 28, T_DENY, t, { alpha: hA, size: SMALL, from: pal.accentInk, to: pal.bad });
    }
  }

  // ---------- 7 · close ----------
  private frontClose(P: Painter, t: number) {
    if (t < 256.78) return;
    const pal = P.pal;
    const base = MC.y + 3 * K_MARK + strokeOf(K_MARK) / 2;
    P.text('Silo', MC.x, base + 82, { align: 'center', face: 'sans', size: 64, weight: 600, ls: -0.01, alpha: eO(seg(t, 256.88, 257.58)), halo: false });
    P.text('Free and open source', MC.x, base + 142, { align: 'center', size: 24, color: pal.muted, alpha: eO(seg(t, 257.28, 257.98)), halo: false });
    if (this.options.exportMode) {
      P.text('silo.amontlabs.com', MC.x, base + 186, { align: 'center', size: 24, color: pal.accentInk, alpha: eO(seg(t, 257.68, 258.38)), halo: false });
    }
  }

  // =====================================================================================
  // Morph & launch hooks: shared pose capture, parametric poster chrome, and live targets.
  // =====================================================================================
  capturePose(): SculpturePose {
    const snapMem = (m: MemBuf): MemSnap | null =>
      m.on && m.alpha > 0.003 && m.sweep > 1e-3
        ? {
            x: m.x,
            y: m.y,
            R: m.R,
            alpha: m.alpha,
            sweep: m.sweep,
            start: m.start,
            lw: m.lw,
            round: m.round,
            color: m.color,
          }
        : null;
    const snapSwarm = (s: SwarmBuf): SwarmSnap | null =>
      s.on && s.alpha > 0.003
        ? {
            x: s.x,
            y: s.y,
            size: s.size,
            alpha: s.alpha,
            uniform: 0,
            sn: s.seeds.sn,
            baseColor: s.base,
          }
        : null;

    const isPoster = this.lastMode === 'poster';
    const t = this.lastT;
    const sway = 1.6 * Math.sin(this.lastMotionT * 0.8) * this.calm;

    let collar: CollarSnap | null = null;
    if (isPoster) {
      collar = { x: PV.x, y: PV.y, R: PH, alpha: 0.62, sweep: TAU, start: 0, ticks: 1 };
    } else {
      const gH = this.helperGeo(t);
      const s = this.launchedFromPoster ? TAU : TAU * eIO(seg(t, 0.3, 1.4));
      if (s > 1e-3) {
        const gap = this.helperGap(t);
        let start = gap > 1e-4 ? HGAP_C + gap / 2 : -Math.PI / 2 - s / 2;
        let sweep = gap > 1e-4 ? TAU - gap : s;
        let alpha = 0.62;
        let lw = 0;
        let ticks = 0.18 * (1 - seg(t, GLIDE0, GLIDE0 + FOLD)) * (t > T_S6[0] ? 1 - seg(t, T_S6[0], T_S6[0] + 0.8) : 1);
        let round = false;
        if (t >= GLIDE0 + FOLD) {
          const open = eIO(seg(t, OPEN0, OPEN1));
          const sg = eIO(seg(t, STROKE0, STROKE1));
          [start, sweep] = arcAngles(MARK[1], open, ROT_SIGN[1] * markRot(t));
          lw = lerp(0, strokeOf(K_MARK), sg);
          alpha = lerp(0.62, 1, sg);
          ticks = 0;
          round = open > 0.001;
        }
        collar = { x: gH.x, y: gH.y, R: gH.R, alpha, sweep, start, ticks, lw, round };
      }
    }

    let engine: EngineSnap | null = null;
    if (!isPoster) {
      const st = this.engineState(t);
      if (st.alpha > 0.003 && st.sweep > 1e-3) {
        const gE = this.engineGeo(t);
        const dbl = this.engineDouble(t);
        const handAngle = -Math.PI / 2 + this.liveT * 52 * DEG * this.calm;
        if (t >= GLIDE0 + FOLD) {
          const open = eIO(seg(t, OPEN0, OPEN1));
          const sg = eIO(seg(t, STROKE0, STROKE1));
          const [a0, sw] = arcAngles(MARK[2], open, ROT_SIGN[2] * markRot(t));
          engine = {
            x: gE.x,
            y: gE.y,
            R: gE.R,
            alpha: 1,
            sweep: sw,
            start: a0,
            dbl: 0,
            handAlpha: 0,
            handAngle,
            lw: lerp(0, strokeOf(K_MARK), sg),
            round: open > 0.001,
          };
        } else {
          const handAlpha = st.alpha * dbl * dbl * seg(t, 139.62, 140.25) * (t > GLIDE0 ? 1 - seg(t, GLIDE0, GLIDE0 + FOLD) : 1);
          engine = {
            x: gE.x,
            y: gE.y,
            R: gE.R,
            alpha: 0.86 * st.alpha,
            sweep: st.sweep,
            start: -Math.PI / 2 - st.sweep / 2,
            dbl,
            handAlpha,
            handAngle,
          };
        }
      }
    }

    const m0 = this.mem[0];
    return {
      kind: this.lastMode,
      mem: snapMem(m0),
      extraMems: [snapMem(this.mem[1]), snapMem(this.mem[2])],
      collar,
      engine,
      label: isPoster
        ? { text: 'main', x: PV.x, y: PV.y - PV.R + 40, alpha: 1 }
        : t < 53.6
          ? { text: 'main', x: m0.x, y: m0.y - m0.R + 38, alpha: 1 }
          : null,
      swarm: snapSwarm(this.sw[0]),
      extraSwarms: [snapSwarm(this.sw[1]), snapSwarm(this.sw[2])],
      amber: isPoster ? { x: PZ.x + sway, y: PZ.y, r: AMBER_R, alpha: 1 } : null,
      fieldAlpha: isPoster ? 1 : (this.launchedFromPoster ? 1 : seg(t, 0, 0.8)) * (1 - seg(t, GLIDE0 + 0.15, GLIDE1)),
      moats: this.moats.map((m) => ({ ...m })),
    };
  }

  evalPosterPose(motionT: number, outX: Float32Array, outY: Float32Array): PosterMeta {
    const m = motionT;
    const sway = 1.6 * Math.sin(m * 0.8) * this.calm;
    evalSwarm(
      this.seedsA,
      {
        cx: PV.x,
        cy: PV.y,
        R: PV.R,
        phi: m * 0.56 * this.calm,
        phase: 0,
        flow: 0.062,
        lim: 0.965,
        band: 0.075,
        stretch: 1,
      },
      outX,
      outY,
    );
    return {
      mem: { ...PV },
      collar: { R: PH, ticks: 1, alpha: 0.62 },
      amber: { x: PZ.x + sway, y: PZ.y, r: AMBER_R },
      label: { text: 'main', yOff: 40 },
      primaryMoatR: PH + 18,
      extraMoats: [{ x: PZ.x, y: PZ.y, r: PZ.R + 20, a: 1 }],
      seeds: this.seedsA,
      controlPt: { x: PZ.x, y: PZ.y },
    };
  }

  evalLaunchTarget(t: number, motionT: number, outX: Float32Array, outY: Float32Array): LaunchTarget {
    this.stepLiveMotion(t, motionT);
    const gV = this.vmGeo(t);
    const gH = this.helperGeo(t);
    evalSwarm(
      this.seedsA,
      {
        cx: gV.x,
        cy: gV.y,
        R: gV.R,
        phi: this.phi(t) + this.livePrimaryPhiOffset,
        phase: 0,
        flow: this.flow(t),
        lim: 0.965,
        band: 0.075,
        stretch: 1,
      },
      outX,
      outY,
    );
    return {
      mem: { x: gV.x, y: gV.y, R: gV.R, alpha: 1, sweep: TAU, start: 0 },
      collar: { x: gH.x, y: gH.y, R: gH.R, alpha: 0.62, sweep: TAU, start: 0, ticks: 0.18 },
      label: { text: 'main', x: gV.x, y: gV.y - gV.R + 38, alpha: 1 },
      swarmSize: this.ones,
      swarmAlpha: 1,
      seeds: this.seedsA,
      fieldAlpha: 1,
      moats: [{ x: gV.x, y: gV.y, r: Math.max(gV.R + 22, gH.R + 18), a: 1 }],
    };
  }

  drawPosterChrome(P: Painter, motionT: number, st: PosterChromeState) {
    const p = clamp(st.progress);
    if (p <= 0.003) return;
    const pal = P.pal;
    const c = P.ctx;
    const m = motionT;
    const geo = st.geo;
    const collarR = geo.R + (PH - PV.R);
    const focus = st.controlFocus;
    const drift = (1 - p) * (st.dir === 'out' ? 26 : -24);

    // the helper: rigid, with its vernier, whatever the swarm does
    if (!st.skipCollar) {
      const sw = TAU * eIO(seg(p, 0, 0.86));
      this.collar(P, { x: geo.x, y: geo.y, R: collarR }, 0.62 * p, {
        start: -Math.PI / 2 - sw / 2,
        sweep: sw,
        ticks: p,
      });
    }
    this.radialLbl(P, 'helper', geo, 135 * DEG, collarR + 22, 0.85 * p);

    // upper edge: gvproxy, the TLS prism and a key that only exists outside
    const U0 = polar(geo, -26 * DEG, collarR);
    const prismX = P_PRISM.x + drift;
    const apiX = P_API.x + drift;
    const prL = { x: prismX - 40, y: P_PRISM.y };
    const prR = { x: prismX + 40, y: P_PRISM.y };
    P.stroke(pal.ink, 0.5 * p, P.HW);
    P.line(U0.x, U0.y, lerp(U0.x, prL.x, p), lerp(U0.y, prL.y, p));
    P.line(prR.x, prR.y, lerp(prR.x, apiX - 8, p), P_API.y);
    c.setLineDash([2, 4]);
    P.stroke(pal.ink, 0.4 * p, P.HW);
    P.line(prL.x, prL.y, prR.x, prR.y);
    c.setLineDash([]);
    P.stroke(pal.ink, 0.7 * p, P.HW * 1.1);
    this.diamond(P, prismX, P_PRISM.y, 40 * lerp(0.75, 1, p), 34 * lerp(0.75, 1, p), eO(seg(p, 0.08, 0.92)));
    this.node(P, apiX, P_API.y, 5, pal.muted, 0.9 * p);
    this.lbl(P, 'api.anthropic.com', apiX + 16, P_API.y, 0.85 * p);
    this.lbl(P, 'gvproxy', U0.x + 34, U0.y + 26, 0.72 * p, { size: 18 });
    // a probe at the host network, refused
    const stX = 1040 + drift;
    const denom = Math.max(1, prL.x - U0.x);
    const st0 = { x: stX, y: lerp(U0.y, prL.y, clamp((stX - U0.x) / denom, 0, 1)) };
    c.setLineDash([2.5, 5]);
    P.stroke(pal.wire, 0.5 * p, P.HW);
    P.line(st0.x, st0.y - 4, st0.x, 272);
    c.setLineDash([]);
    this.bar(P, st0.x, 266, Math.PI / 2, 9 * p, pal.bad, 0.85 * p);
    this.lbl(P, '192.168.64.1', st0.x, 244, 0.68 * p, { align: 'center', size: 18 });
    // the placeholder leaves the VM, becomes the key at the rim, and is read only in the prism
    const cyc = (m * 0.14) % 1;
    const inner = polar(geo, -26 * DEG, geo.R - 30);
    const tokA = seg(cyc, 0.02, 0.1) * (1 - seg(cyc, 0.86, 0.96)) * p;
    if (tokA > 0.01) {
      let x: number;
      let y: number;
      let swapped = false;
      if (cyc < 0.28) {
        const u = eIO(seg(cyc, 0.02, 0.28));
        x = lerp(inner.x, U0.x, u);
        y = lerp(inner.y, U0.y, u);
      } else if (cyc < 0.84) {
        const u = eIO(seg(cyc, 0.32, 0.84));
        x = lerp(U0.x, apiX - 10, u);
        y = lerp(U0.y, P_API.y, u);
        swapped = cyc > 0.3;
      } else {
        x = apiX - 10;
        y = P_API.y;
        swapped = true;
      }
      if (swapped) this.bead(P, x, y, 4.4, pal.accent, tokA);
      else {
        P.stroke(pal.ink, tokA, P.HW * 1.2);
        P.circle(x, y, 4.2);
      }
      const sw = seg(cyc, 0.28, 0.32) * (1 - seg(cyc, 0.36, 0.5)) * p;
      if (sw > 0.01) {
        P.stroke(pal.accent, 0.7 * sw, P.HW);
        P.circle(U0.x, U0.y, 8 + 16 * (1 - sw));
      }
      const ok = seg(cyc, 0.82, 0.86) * (1 - seg(cyc, 0.9, 0.99)) * p;
      if (ok > 0.01) {
        P.stroke(pal.ok, 0.8 * ok, P.HW);
        P.circle(apiX, P_API.y, 5 + 9 * (1 - ok));
      }
    }

    // lower edge: virtio-blk into the journal, its checkpoints and a 0 B copy-on-write fork
    const L0 = polar(geo, 26 * DEG, collarR);
    const railY = L0.y;
    const railEnd = 1330 + drift;
    P.stroke(pal.ink, 0.5 * p, P.HW);
    P.line(L0.x, railY, lerp(L0.x, railEnd, p), railY);
    this.lbl(P, 'virtio-blk', L0.x + 22, railY + 26, 0.72 * p, { size: 18 });
    for (let k = 0; k < 9; k++) {
      const x = 1060 + k * 30 + drift;
      const breathe = 0.75 + 0.25 * Math.sin(m * 0.9 - k * 0.6);
      const tall = k === 3 || k === 7;
      P.stroke(pal.ink, (tall ? 0.85 : 0.38) * breathe * p, tall ? P.BW : P.HW);
      P.line(x, railY - (tall ? 12 : 6) * p, x, railY + (tall ? 12 : 6) * p);
    }
    this.lbl(P, 'ck-01', 1150 + drift, railY - 30, 0.75 * p, { align: 'center', size: 18 });
    this.lbl(P, 'ck-02', 1270 + drift, railY - 30, 0.75 * p, { align: 'center', size: 18 });
    c.setLineDash([2, 5]);
    P.stroke(pal.ink, 0.3 * p, P.HW);
    c.beginPath();
    c.ellipse(1210 + drift, railY + 14, 60 * lerp(0.7, 1, p), 34 * lerp(0.7, 1, p), 0, 0, Math.PI);
    c.stroke();
    c.setLineDash([]);
    this.lbl(P, '0 B', 1210 + drift, railY + 66, 0.6 * p, { align: 'center', size: 18 });

    // the Zig core: detached, empty inside, linked to the helper only by its epoch
    const zR = PZ.R * lerp(0.58, 1, eO(p));
    const zX = PZ.x + drift * 0.4;
    const ex0 = geo.x + collarR + 6;
    const ex1 = zX - zR - 6;
    if (ex1 > ex0 + 4) {
      if (focus > 0.02) {
        P.stroke(pal.accent, (0.35 + 0.5 * focus) * p, P.HW * (1 + 0.4 * focus));
        P.line(ex0, PZ.y, ex1, PZ.y);
      }
      c.setLineDash([3, 6]);
      P.stroke(pal.wire, 0.6 * (1 - focus) * p, P.HW);
      P.line(ex0, PZ.y, ex1, PZ.y);
      c.setLineDash([]);
      this.lbl(P, 'epoch 4', (ex0 + ex1) / 2, PZ.y - 24, 0.8 * p, {
        align: 'center',
        color: mix(pal.muted, pal.accentInk, 0.4 + 0.6 * focus),
      });
    }
    P.stroke(pal.ink, 0.86 * p, P.HW * 1.2);
    P.circle(zX, PZ.y, zR);
    P.stroke(pal.ink, 0.6 * p, P.HW);
    P.circle(zX, PZ.y, Math.max(4, zR - 8));
    // its own detent: an amber bead seated on a precision rail inside
    P.stroke(pal.ink, 0.5 * p, P.HW);
    P.line(zX - 30 * p, PZ.y, zX + 30 * p, PZ.y);
    this.detent(P, zX, PZ.y, Math.PI / 2, 13 * p, 0.7 * p);
    if (focus > 0.02) {
      P.stroke(pal.accent, 0.55 * focus * p, P.HW * 1.1);
      P.circle(zX, PZ.y, zR + 12 + 3 * Math.sin(m * 3.2) * focus);
    }
    this.lbl(P, 'Zig core', zX, PZ.y + zR + 30, 0.9 * p, { align: 'center', color: pal.ink });

    // the hash-chained record beside it
    const spineX = P_SPINE + drift;
    if (spineX - 4 > zX + zR + 6) {
      P.stroke(pal.ink, 0.45 * p, P.HW);
      P.line(zX + zR + 6, PZ.y, spineX - 4, PZ.y);
    }
    const top = 340;
    const bot = 600;
    const gr = c.createLinearGradient(0, top, 0, bot);
    gr.addColorStop(0, css(pal.ink, 0));
    gr.addColorStop(0.15, css(pal.ink, 0.45 * p));
    gr.addColorStop(0.85, css(pal.ink, 0.45 * p));
    gr.addColorStop(1, css(pal.ink, 0));
    c.globalAlpha = 1;
    c.strokeStyle = gr;
    c.lineWidth = P.HW;
    P.line(spineX, top, spineX, bot);
    for (let k = 0; k < 10; k++) {
      const y = 362 + k * 24;
      const breathe = 0.72 + 0.28 * Math.sin(m * 1.1 - k * 0.75);
      P.stroke(pal.ink, 0.55 * breathe * p, P.HW);
      P.line(spineX, y, spineX + (10 + 14 * hash01(k + 400)) * p, y);
      if (k > 0) {
        P.stroke(pal.ink, 0.18 * p, P.HW);
        c.beginPath();
        c.arc(spineX - 1, y - 12, 8, Math.PI / 2, (3 * Math.PI) / 2);
        c.stroke();
      }
    }
    this.lbl(P, 'record', spineX, top - 18, 0.75 * p, { align: 'center' });
  }

  // =====================================================================================
  // The idle poster: the VM inside its helper collar, its two edges to the right, and the
  // detached Zig core keeping the record, all in gentle motion and answering the pointer.
  // =====================================================================================
  drawPoster(
    P: Painter,
    motionT: number,
    fieldImg: HTMLCanvasElement | null,
    pointer?: StagePointer | null,
    pointerState?: SwarmPointerState | null,
  ) {
    this.lastMode = 'poster';
    this.launchedFromPoster = false;
    this.lastMotionT = motionT;
    const pal = P.pal;
    const c = P.ctx;
    const m = motionT;

    for (const mb of this.mem) mb.reset(m);
    for (const s of this.sw) s.on = false;
    this.moats.length = 0;

    const mem = this.mem[0];
    mem.on = true;
    mem.set(PV);

    // A calm ambient lean toward the upper edge, set aside while the pointer plays.
    const presence = pointer ? pointer.presence : 0;
    const period = 6.4;
    const n = Math.floor(m / period);
    const local = m - n * period;
    const ambient = 1 - presence * 0.85;
    const lean = Math.max(0, Math.sin(Math.min(1, local / 1.9) * Math.PI)) ** 2 * ambient;
    const la = -26 * DEG;
    if (lean > 0.004) {
      mem.flex.bulges.push({ a: la, w: 0.2, amp: 4.4 * lean });
    }

    const s = this.sw[0];
    s.on = true;
    s.alpha = 1;
    s.base = null;
    s.seeds = this.seedsA;
    s.size.fill(1);
    s.col.fill(0);
    s.frame = {
      cx: PV.x,
      cy: PV.y,
      R: PV.R,
      phi: m * 0.56 * this.calm,
      phase: 0,
      flow: 0.062,
      lim: 0.965,
      band: 0.075,
      stretch: 1,
      lean: { dx: Math.cos(la), dy: Math.sin(la), w: 0.26 * lean },
      offset: (a) => mem.flex.at(a),
    };
    evalSwarm(s.seeds, s.frame, s.x, s.y);
    const rxn = reactSwarmToPointer(PV.x, PV.y, PV.R, s.x, s.y, s.seeds, mem.flex, pointer, { x: PZ.x, y: PZ.y }, NP, pointerState);
    const focus = rxn.controlFocus;

    this.moats.push({ x: PV.x, y: PV.y, r: PH + 18, a: 1 });
    this.moats.push({ x: PZ.x, y: PZ.y, r: PZ.R + 20, a: 1 });
    this.paintField(P, fieldImg, 1);
    paintPointerField(
      P,
      pointer,
      [
        { x: PV.x, y: PV.y, R: PH - 10 },
        { x: PZ.x, y: PZ.y, R: PZ.R },
      ],
      focus,
    );

    const sway = 1.6 * Math.sin(m * 0.8) * this.calm;
    this.drawPosterChrome(P, m, {
      progress: 1,
      dir: 'in',
      geo: PV,
      amber: { x: PZ.x + sway, y: PZ.y },
      controlFocus: focus,
    });

    // the living swarm and its flexing membrane
    this.paintSwarms(P);
    this.paintMembranes(P);
    if (rxn.outsidePull > 0.04) {
      c.lineCap = 'round';
      P.stroke(pal.accent, rxn.outsidePull * 0.6, P.BW * 1.3);
      P.ring(PV.x, PV.y, PV.R, rxn.contactAngle - 0.24, 0.48, mem.flex, 1);
      c.stroke();
      c.lineCap = 'butt';
    }
    this.lbl(P, 'main', PV.x, PV.y - PV.R + 40, 1, { align: 'center' });
    this.bead(P, PZ.x + sway, PZ.y, AMBER_R + focus * 1.2, pal.accent, 1);
  }
}

/** Raw sculpture instance for seamless single-canvas switching in TrilogyEngine. */
export function createArchitectureSculpture(options: StageCanvasOptions): SculptureFilm {
  return new ArchitectureSculpture({ exportMode: options.exportMode });
}

/** The Technical overview stage: one transparent 2D canvas over the page's own paper. */
export function createArchitectureStage(container: HTMLElement, options: StageCanvasOptions): StageCanvasController | null {
  return createSculptureStage(container, options, createArchitectureSculpture(options));
}
