import { COL_CORE, COL_HALF, bracketSlots, paintBrackets } from './collimator';
import { DEG, TAU, clamp, eIO, lerp, seg, smooth } from './math';
import { Flex } from './membrane';
import type { Painter } from './paint';
import { NP, evalSwarm, type SwarmSeeds } from './swarm';
import { mix, type RGB } from './tokens';

// =====================================================================================
// The home page's scroll journey: what the hero's own sculpture becomes beside each card.
// Every state is a closed-form function of (s, motionT): s runs from 1 (the first card) to
// JOURNEY_LAST (the close); between two states the agents, boundaries and the control move
// continuously from one to the next. The stage blends state 1 with the live poster for s < 1.
//   1 today: inside the environment        5 boundary and secrets
//   2 silo: control moves outside          6 rewind and forks
//   3 two peer computers                   7 isolated extensions
//   4 the outside record                   8 the close: the Collimator
// =====================================================================================

export const JOURNEY_LAST = 8;

/** Which example extension acts at a moment of ambient time: the page lights its line in step. */
export const EXT_PERIOD = 3.6;
export const extensionActAt = (motionT: number) => Math.floor(Math.max(0, motionT) / EXT_PERIOD) % 3;

interface Mem {
  x: number;
  y: number;
  R: number;
  a: number;
  /** Gap of a dashed (permeable) boundary, 0 solid. */
  dash: number;
  /** Second hairline once Silo holds the boundary. */
  dbl: number;
  /** 0 ink, 1 indigo (an extension). */
  ind: number;
  /** 0 a circle, 1 the octagonal hull of the mark. */
  hull: number;
}
interface Ctrl {
  x: number;
  y: number;
  r: number;
  a: number;
  /** 0 a disc, 1 the diamond core of the mark. */
  morph: number;
}
interface State {
  mems: Mem[];
  ctrl: Ctrl;
  field: number;
  /** Slot each agent belongs to: 0 primary, 1 peer or fork, 2..4 extensions, -1 the mark. */
  slot: (i: number) => number;
}

const M = (x: number, y: number, R: number, o: Partial<Mem> = {}): Mem => ({ x, y, R, a: 1, dash: 0, dbl: 1, ind: 0, hull: 0, ...o });
const hidden = (g: Mem): Mem => ({ ...g, a: 0, R: g.R * 0.4 });

const COL_S = 5.4;
const MARK: { x: number; y: number } = { x: 960, y: 520 };
const EXT_GEO = [M(1330, 300, 100, { ind: 1 }), M(1470, 560, 100, { ind: 1 }), M(1330, 820, 100, { ind: 1 })];

const A1 = M(900, 540, 330, { dash: 1, dbl: 0 });
const A2 = M(700, 540, 300);
const A3 = M(640, 520, 255);
const B3 = M(1280, 520, 255);
const A4 = M(560, 540, 270);
const A5 = M(600, 560, 280);
const A6 = M(640, 610, 255);
const B6 = M(1330, 650, 165);
const A7 = M(700, 560, 270);
const A8 = M(MARK.x, MARK.y, COL_HALF * COL_S, { hull: 1, a: 0, dbl: 0 });

const extHidden = (g: Mem) => EXT_GEO.map(() => hidden(g));

const STATES: State[] = [
  // 0 is never read: the stage draws the poster for s < 1.
  { mems: [A1, hidden(A1), ...extHidden(A1)], ctrl: { x: A1.x, y: A1.y, r: 0, a: 0, morph: 0 }, field: 0.3, slot: () => 0 },
  { mems: [A1, hidden(A1), ...extHidden(A1)], ctrl: { x: A1.x + 0.38 * A1.R, y: A1.y - 0.42 * A1.R, r: 0, a: 0, morph: 0 }, field: 0.3, slot: () => 0 },
  { mems: [A2, hidden(A2), ...extHidden(A2)], ctrl: { x: A2.x + A2.R + 150, y: A2.y, r: 9, a: 1, morph: 0 }, field: 1, slot: () => 0 },
  { mems: [A3, B3, ...extHidden(A3)], ctrl: { x: 960, y: 520, r: 9, a: 1, morph: 0 }, field: 1, slot: (i) => (i < NP / 2 ? 0 : 1) },
  { mems: [A4, hidden(A4), ...extHidden(A4)], ctrl: { x: A4.x + A4.R + 80, y: A4.y, r: 9, a: 1, morph: 0 }, field: 1, slot: () => 0 },
  { mems: [A5, hidden(A5), ...extHidden(A5)], ctrl: { x: A5.x + A5.R + 74, y: A5.y, r: 9, a: 1, morph: 0 }, field: 1, slot: () => 0 },
  { mems: [A6, B6, ...extHidden(A6)], ctrl: { x: 0, y: 0, r: 9, a: 1, morph: 0 }, field: 1, slot: (i) => (i < 250 ? 0 : 1) },
  {
    mems: [A7, hidden(A7), ...EXT_GEO],
    ctrl: { x: A7.x - A7.R - 74, y: A7.y, r: 9, a: 1, morph: 0 },
    field: 1,
    slot: (i) => (i < 300 ? 0 : 2 + Math.floor((i - 300) / 20)),
  },
  {
    mems: [A8, hidden(A8), ...extHidden(A8)],
    ctrl: { x: MARK.x, y: MARK.y, r: COL_CORE * COL_S * 0.7, a: 1, morph: 1 },
    field: 0,
    slot: () => -1,
  },
];

// The rewind's checkpoints sit on an outside arc of the computer; the control rests on ck-02.
const CK_A = [-150, -122, -94, -66].map((d) => d * DEG);
const CK_SEL = 1;
const ckPoint = (g: Mem, k: number, extra = 26) => ({ x: g.x + Math.cos(CK_A[k]) * (g.R + extra), y: g.y + Math.sin(CK_A[k]) * (g.R + extra) });
STATES[6].ctrl = { ...STATES[6].ctrl, ...ckPoint(A6, CK_SEL, 40) };

/** Weight of state k at s: 1 near it, 0 from two thirds of a step away. */
const near = (s: number, k: number) => smooth(clamp(1.6 - Math.abs(s - k) * 2.4));

const lerpMem = (a: Mem, b: Mem, u: number): Mem => ({
  x: lerp(a.x, b.x, u),
  y: lerp(a.y, b.y, u),
  R: lerp(a.R, b.R, u),
  a: lerp(a.a, b.a, u),
  dash: lerp(a.dash, b.dash, u),
  dbl: lerp(a.dbl, b.dbl, u),
  ind: lerp(a.ind, b.ind, u),
  hull: lerp(a.hull, b.hull, u),
});

export interface JourneyFrame {
  /** Positions and sizes of every agent. */
  x: Float32Array;
  y: Float32Array;
  size: Float32Array;
  /** 0..1: how red each agent is (the fault before a rewind). */
  hot: Float32Array;
  mems: Mem[];
  ctrl: Ctrl;
  field: number;
  moats: Array<{ x: number; y: number; r: number; a: number }>;
}

export class Journey {
  readonly flex = new Flex();
  private readonly bx = [new Float32Array(NP), new Float32Array(NP)];
  private readonly by = [new Float32Array(NP), new Float32Array(NP)];
  private readonly sx = new Float32Array(NP);
  private readonly sy = new Float32Array(NP);
  private readonly frame: JourneyFrame = {
    x: new Float32Array(NP),
    y: new Float32Array(NP),
    size: new Float32Array(NP),
    hot: new Float32Array(NP),
    mems: [],
    ctrl: { x: 0, y: 0, r: 0, a: 0, morph: 0 },
    field: 0,
    moats: [],
  };
  private marks: { seeds: SwarmSeeds; tx: Float32Array; ty: Float32Array } | null = null;
  private s = 1;
  private t = 0;
  /** Label size in stage pixels, so plaques stay legible however small the stage is drawn. */
  private L = 22;
  private compact = false;
  /** Under reduced motion every looping beat holds its clearest moment instead of moving. */
  private calm = false;

  /** Where the agents of state k are at time t, written into (ox, oy). */
  private statePositions(k: number, t: number, seeds: SwarmSeeds, ox: Float32Array, oy: Float32Array) {
    const st = STATES[k];
    if (k === JOURNEY_LAST) {
      const { tx, ty } = this.bracketTargets(seeds);
      for (let i = 0; i < NP; i++) {
        ox[i] = MARK.x + tx[i] * COL_S;
        oy[i] = MARK.y + ty[i] * COL_S;
      }
      return;
    }
    const slots = new Set<number>();
    for (let i = 0; i < NP; i++) slots.add(st.slot(i));
    for (const sl of slots) {
      const g = st.mems[sl];
      evalSwarm(
        seeds,
        {
          cx: g.x,
          cy: g.y,
          R: g.R,
          phi: t * (sl >= 2 ? 0.7 : 0.9),
          phase: sl * 1.3,
          flow: 0.05,
          lim: 0.955,
          band: 0.08,
          stretch: 1,
          offset: sl === 0 ? (a) => this.flex.at(a) : undefined,
          att: k === 1 && sl === 0 ? REACH : undefined,
        },
        this.sx,
        this.sy,
      );
      for (let i = 0; i < NP; i++) {
        if (st.slot(i) !== sl) continue;
        ox[i] = this.sx[i];
        oy[i] = this.sy[i];
      }
    }
  }

  private bracketTargets(seeds: SwarmSeeds) {
    if (!this.marks || this.marks.seeds !== seeds) {
      const x = new Float32Array(NP);
      const y = new Float32Array(NP);
      this.flex.reset(0);
      this.statePositions(7, 0, seeds, x, y);
      const { tx, ty } = bracketSlots(x, y, NP);
      this.marks = { seeds, tx, ty };
    }
    return this.marks;
  }

  /**
   * The frame at s (clamped to [1, JOURNEY_LAST]) and ambient time t. scale is how many CSS pixels one
   * stage pixel takes on screen, for the size of the plaques.
   */
  compose(sIn: number, t: number, seeds: SwarmSeeds, scale: number, calm = false): JourneyFrame {
    const s = clamp(sIn, 1, JOURNEY_LAST);
    this.s = s;
    this.t = t;
    this.L = clamp(12.5 / Math.max(0.05, scale), 22, 66);
    // Long plaques only where they fit: once a label must be drawn large to stay legible, keep the short ones.
    this.compact = scale < 0.32 || this.L > 30;
    this.calm = calm;
    const f = this.frame;
    const k0 = Math.min(JOURNEY_LAST - 1, Math.floor(s));
    const u = eIO(s - k0);
    const a = STATES[k0];
    const b = STATES[k0 + 1];

    // the boundary's flex: items pushing through it in the shift, calls knocking at the gate
    this.flex.reset(t);
    for (const it of this.shiftItems()) {
      const press = Math.sin(Math.PI * seg(it.c, 0.12, 0.7));
      if (press > 0.01) this.flex.bulges.push({ a: Math.atan2(it.y - it.gy, it.x - it.gx), w: 0.22, amp: 14 * press });
    }
    const w5 = near(s, 5);
    if (w5 > 0.02) {
      for (let j = 0; j < 3; j++) {
        const c = this.cyc(3.4, j * 1.13, 0.26);
        const knock = Math.sin(Math.PI * seg(c, 0.2, 0.32)) * w5;
        if (knock > 0) this.flex.bulges.push({ a: (j - 1) * 0.16, w: 0.14, amp: 9 * knock });
      }
    }

    f.mems = a.mems.map((m, j) => lerpMem(m, b.mems[j], u));
    f.field = lerp(a.field, b.field, u);
    f.ctrl = this.controlAt(s, u, a.ctrl, b.ctrl);

    this.statePositions(k0, t, seeds, this.bx[0], this.by[0]);
    this.statePositions(k0 + 1, t, seeds, this.bx[1], this.by[1]);
    const fuse = seg(s, 7.75, 8);
    for (let i = 0; i < NP; i++) {
      f.x[i] = lerp(this.bx[0][i], this.bx[1][i], u);
      f.y[i] = lerp(this.by[0][i], this.by[1][i], u);
      const small = (sl: number) => (sl >= 2 ? 0.8 : 1);
      f.size[i] = lerp(small(a.slot(i)), small(b.slot(i)), u) * (1 - fuse);
      f.hot[i] = 0;
    }
    this.fault(f);

    f.moats = f.mems.filter((m) => m.a > 0.05).map((m) => ({ x: m.x, y: m.y, r: m.R + 26, a: clamp(m.a) }));
    return f;
  }

  /** The control: invisible in "today", carried out through the wall in the shift, then state to state. */
  private controlAt(s: number, u: number, a: Ctrl, b: Ctrl): Ctrl {
    if (s >= 1 && s < 2) {
      const hk = this.shiftItems()[0];
      return { x: hk.x, y: hk.y, r: 9 * seg(hk.c, 0.4, 1), a: seg(hk.c, 0.4, 0.9), morph: 0 };
    }
    return {
      x: lerp(a.x, b.x, u),
      y: lerp(a.y, b.y, u),
      r: lerp(a.r, b.r, u),
      a: lerp(a.a, b.a, u),
      morph: lerp(a.morph, b.morph, u),
    };
  }

  /** Before the rewind, agents near a fault turn red; the rewind clears them. */
  private fault(f: JourneyFrame) {
    const w = near(this.s, 6);
    if (w <= 0.02) return;
    const c = this.cyc(4.6, 0, 0.6);
    const on = seg(c, 0.05, 0.22) * (1 - seg(c, 0.42, 0.58)) * w;
    if (on <= 0.01) return;
    const g = f.mems[0];
    const fx = g.x + g.R * 0.25;
    const fy = g.y + g.R * 0.2;
    for (let i = 0; i < NP; i++) {
      const d = Math.hypot(f.x[i] - fx, f.y[i] - fy);
      f.hot[i] = on * (1 - seg(d, g.R * 0.25, g.R * 0.55));
    }
  }

  /** The four things the shift carries out: where they start inside and where they land outside. */
  private shiftItems() {
    const s = this.s;
    const v = clamp(s - 1);
    // inside positions follow the primary computer as it moves from state 1 to 2
    const g = s < 2 ? lerpMem(A1, A2, eIO(v)) : A2;
    return SHIFT_ITEMS.map((it, k) => {
      const c = s >= 2 ? 1 : eIO(seg(v, k * 0.13, k * 0.13 + 0.5));
      const ix = g.x + it.ix * g.R;
      const iy = g.y + it.iy * g.R;
      const out = it.out(A2);
      return { ix, iy, gx: g.x, gy: g.y, c, x: lerp(ix, out.x, c), y: lerp(iy, out.y, c) };
    });
  }

  // =====================================================================================
  // Drawing. Under the agents: lanes and links. Over them: plaques, holds and marks.
  // =====================================================================================
  paintUnder(P: Painter, f: JourneyFrame, w: number) {
    const s = this.s;
    this.paintShiftUnder(P, w * shiftAlpha(s));
    this.paintRecord(P, f, w * near(s, 4));
    this.paintBoundaryLanes(P, f, w * near(s, 5));
    this.paintExtensionLines(P, f, w * near(s, 7));
  }

  paintOver(P: Painter, f: JourneyFrame, w: number) {
    const s = this.s;
    this.paintShiftOver(P, w * shiftAlpha(s));
    this.paintComputers(P, f, w * near(s, 3));
    this.paintBoundaryOver(P, f, w * near(s, 5));
    this.paintRewind(P, f, w * near(s, 6));
    this.paintExtensionActs(P, f, w * near(s, 7));
    const fuse = eIO(seg(s, 7.7, 8)) * w;
    if (fuse > 0) paintBrackets(P, MARK.x, MARK.y, COL_S, P.pal.ink, fuse);
  }

  /** The boundaries: primary (with its flex), peer or fork, and the three extensions. */
  paintMems(P: Painter, f: JourneyFrame, w: number) {
    const c = P.ctx;
    f.mems.forEach((m, j) => {
      const a = m.a * (j === 0 ? 1 : w);
      if (a <= 0.004 || m.R <= 1) return;
      const color = m.ind > 0.01 ? mix(P.pal.ink, P.pal.opinion, m.ind) : P.pal.ink;
      P.stroke(color, a, P.BW);
      if (m.dash > 0.01) c.setLineDash([16, 16 * m.dash]);
      P.ring(m.x, m.y, m.R, 0, TAU, j === 0 ? this.flex : null, 1, m.hull);
      c.stroke();
      c.setLineDash([]);
      if (m.dbl > 0.01 && m.hull < 0.5) {
        P.stroke(color, a * m.dbl * 0.4, P.HW);
        P.ring(m.x, m.y, m.R + 10, 0, TAU, j === 0 ? this.flex : null, 1);
        c.stroke();
      }
      c.globalAlpha = 1;
    });
  }

  // ---------- 1 → 2 · the shift ----------
  private paintShiftUnder(P: Painter, a: number) {
    if (a <= 0.004) return;
    const [, lg] = this.shiftItems();
    const rec = seg(lg.c, 0.55, 1) * a;
    if (rec > 0) {
      const x = SPINE(A2);
      chain(P, x, A2.y - A2.R * 0.92, A2.y + A2.R * 0.92, this.t, rec);
      for (const ang of [-0.62, -0.32, 0.36]) {
        const bx = A2.x + Math.cos(ang) * (A2.R + 12);
        const by = A2.y + Math.sin(ang) * (A2.R + 12);
        link(P, bx, by, x - 12, by, rec * 0.85, 'fact');
      }
    }
  }

  private paintShiftOver(P: Painter, a: number) {
    if (a <= 0.004) return;
    const pal = P.pal;
    const L = this.L;
    const [hk, lg, cl, ky] = this.shiftItems();
    const inside = (it: { c: number }) => a * (1 - seg(it.c, 0.15, 0.45));
    const outside = (it: { c: number }) => a * seg(it.c, 0.7, 1);

    // hooks: a dashed square inside; outside, the control (drawn by the stage) on its rail
    const sq = 13;
    if (hk.c < 0.98) {
      P.stroke(pal.ink, a * (1 - hk.c) * 0.9, P.HW);
      P.ctx.setLineDash([5, 6]);
      P.ctx.strokeRect(hk.x - sq, hk.y - sq, sq * 2, sq * 2);
      P.ctx.setLineDash([]);
      P.ctx.globalAlpha = 1;
    }
    rail(P, hk.x, hk.y, outside(hk));
    this.label(P, 'hooks', hk.x, hk.y + L * 1.6, inside(hk), { align: 'center' });
    this.label(P, 'rules', hk.x, hk.y + L * 1.6, outside(hk), { align: 'center', color: pal.accentInk });

    // logs: dotted lines inside; outside, the record
    if (lg.c < 0.98) for (let j = 0; j < 3; j++) link(P, lg.x - 30, lg.y - 14 + j * 14, lg.x + 30, lg.y - 14 + j * 14, a * (1 - lg.c), 'report');
    this.label(P, 'logs', lg.x, lg.y + L * 1.7, inside(lg), { align: 'center' });
    this.label(P, 'record', SPINE(A2), A2.y - A2.R * 0.92 - L * 1.3, outside(lg), { align: 'center', color: pal.ink });

    // the classifier stays an opinion: outside, on a lane of its own, never joined to the record
    opinion(P, cl.x, cl.y, 13, a);
    this.label(P, 'classifier', cl.x, cl.y - L * 1.3, inside(cl), { align: 'center' });
    const op = outside(cl);
    if (op > 0) {
      for (const dy of [A2.R * 0.42, A2.R * 0.84]) opinion(P, cl.x, cl.y + dy, 11, op * 0.7);
      this.label(P, 'opinion', cl.x, cl.y - L * 1.3, op, { align: 'center', color: pal.opinion });
    }

    // the real key leaves for the vault, outside; a placeholder stays where it was
    const keyCol = mix(pal.warn, pal.accent, seg(ky.c, 0.5, 1));
    P.fill(keyCol, a);
    P.disc(ky.x, ky.y, 10);
    P.ctx.globalAlpha = 1;
    this.label(P, 'sk_live_••94a', ky.ix, ky.iy + L * 1.4, inside(ky), { align: 'center', color: pal.warnInk });
    const vk = outside(ky);
    if (vk > 0) {
      const v = VAULT(A2);
      P.stroke(pal.ink, vk * 0.85, P.HW);
      P.ctx.strokeRect(v.x - 22, v.y - 22, 44, 44);
      P.ctx.globalAlpha = 1;
      this.label(P, 'vault', v.x + 40, v.y, vk);
      P.stroke(pal.ink, vk * 0.75, P.HW);
      P.circle(ky.ix, ky.iy, 10);
      if (!this.compact) this.label(P, 'silo_ref_9f2a', ky.ix, ky.iy + L * 1.4, vk, { align: 'center' });
    }
  }

  // ---------- 3 · two peer computers ----------
  private paintComputers(P: Painter, f: JourneyFrame, a: number) {
    if (a <= 0.004) return;
    const L = this.L;
    const [A, B] = f.mems;
    this.label(P, 'macOS', A.x, A.y + A.R + L * 1.5, a, { align: 'center', color: P.pal.ink });
    this.label(P, 'Linux', B.x, B.y + B.R + L * 1.5, a, { align: 'center', color: P.pal.ink });
    if (!this.compact) {
      this.label(P, 'sudo', A.x, A.y - A.R + L * 1.3, a, { align: 'center' });
      this.label(P, 'sudo', B.x, B.y - B.R + L * 1.3, a, { align: 'center' });
    }
    // one plain-text recipe proposes each computer
    const ry = Math.min(1050 - L, A.y + A.R + L * 3.6);
    this.label(P, this.compact ? 'recipe' : 'recipe · image · packages · hosts · secrets · holds', 960, ry, a, { align: 'center' });
    rail(P, f.ctrl.x, f.ctrl.y, a, true);
  }

  // ---------- 4 · the outside record ----------
  private paintRecord(P: Painter, f: JourneyFrame, a: number) {
    if (a <= 0.004) return;
    const pal = P.pal;
    const L = this.L;
    const A = f.mems[0];
    const xs = this.compact ? [1010, 1340, 1680] : [1060, 1340, 1610];
    const top = 250;
    const bottom = 830;
    chain(P, xs[0], top + L, bottom, this.t, a);
    for (const ang of [-0.5, 0.42]) {
      const bx = A.x + Math.cos(ang) * (A.R + 12);
      const by = A.y + Math.sin(ang) * (A.R + 12);
      link(P, bx, by, xs[0] - 12, by, a * 0.85, 'fact');
    }
    // a probe inside tells Silo things: reports, dotted and unverified, on a lane of their own
    const px = A.x + A.R * 0.45;
    const py = A.y + A.R * 0.5;
    P.stroke(pal.ink, a * 0.8, P.HW);
    P.circle(px, py, 9);
    link(P, px + 12, py, xs[1] - 14, py, a, 'report');
    const shift = ((this.t / 2.1) % 1) * 84;
    for (let k = 0; k < 7; k++) {
      const y = bottom - k * 84 - shift;
      if (y < top + L || y > bottom) continue;
      P.stroke(pal.muted, a * 0.8 * seg(y, top + L, top + L + 60), 1.6 * Math.max(1, P.HW / 1.4));
      P.ctx.setLineDash([3, 6]);
      P.circle(xs[1], y, 10);
      P.ctx.setLineDash([]);
    }
    for (let k = 0; k < 4; k++) opinion(P, xs[2], 380 + k * 130, 13, a * 0.85);
    P.ctx.globalAlpha = 1;
    this.label(P, 'facts', xs[0], top, a, { align: 'center', color: pal.ink });
    this.label(P, this.compact ? 'reports' : 'reports · unverified', xs[1], top, a, { align: 'center' });
    this.label(P, 'opinions', xs[2], top, a, { align: 'center', color: pal.opinion });
  }

  // ---------- 5 · boundary and secrets ----------
  private lanes(f: JourneyFrame) {
    const A = f.mems[0];
    const gx = A.x + A.R;
    const hx = this.compact ? 1640 : 1560;
    return { A, gx, gy: A.y, hx, ys: [A.y - 250, A.y, A.y + 250] };
  }

  private paintBoundaryLanes(P: Painter, f: JourneyFrame, a: number) {
    if (a <= 0.004) return;
    const pal = P.pal;
    const { gx, gy, hx, ys } = this.lanes(f);
    ys.forEach((y) => {
      P.stroke(pal.wire, a * 0.6, P.HW);
      P.line(gx + 8, gy, hx - 22, y);
      P.stroke(pal.ink, a * 0.85, P.HW);
      P.circle(hx, y, 18);
    });
    // the vault outside, and its line down to the control where the swap happens
    const vx = f.ctrl.x;
    const vy = gy - 210;
    P.stroke(pal.ink, a * 0.85, P.HW);
    P.ctx.strokeRect(vx - 22, vy - 22, 44, 44);
    P.ctx.setLineDash([4, 6]);
    P.line(vx, vy + 24, vx, gy - 20);
    P.ctx.setLineDash([]);
    P.ctx.globalAlpha = 1;
  }

  private paintBoundaryOver(P: Painter, f: JourneyFrame, a: number) {
    if (a <= 0.004) return;
    const pal = P.pal;
    const L = this.L;
    const { A, gx, gy, hx, ys } = this.lanes(f);
    rail(P, f.ctrl.x, f.ctrl.y, a);
    this.label(P, 'vault', f.ctrl.x + 40, gy - 210, a);
    if (!this.compact) {
      this.label(P, 'api.github.com', hx + 34, ys[0], a);
      this.label(P, 'prod deploy', hx + 34, ys[1], a);
      this.label(P, '169.254.169.254', hx + 34, ys[2], a);
    }
    const pos = (j: number, u: number) => ({ x: lerp(gx, hx - 22, u), y: lerp(gy, ys[j], u) });

    // 1 · the placeholder leaves; at the boundary the real key is swapped in for the allowed host
    {
      const c = this.cyc(3.4, 0, 0.6);
      const inside = seg(c, 0, 0.22);
      const out = seg(c, 0.28, 0.85);
      const fade = seg(c, 0, 0.05) * (1 - seg(c, 0.85, 0.95)) * a;
      if (c < 0.27) {
        P.stroke(pal.ink, fade, P.HW);
        P.circle(lerp(A.x + A.R * 0.3, gx - 12, eIO(inside)), lerp(gy - A.R * 0.3, gy, eIO(inside)), 10);
      } else {
        const p = pos(0, eIO(out));
        P.fill(pal.accent, fade);
        P.disc(p.x, p.y, 10);
      }
      P.ctx.globalAlpha = 1;
      const mid = pos(0, 0.5);
      this.label(P, 'sk_live_••94a', mid.x, mid.y - L * 1.3, a * seg(c, 0.3, 0.42) * (1 - seg(c, 0.85, 0.95)), {
        align: 'center',
        color: pal.accentInk,
      });
      if (!this.compact) this.label(P, 'silo_ref_9f2a', A.x + A.R * 0.3, gy - A.R * 0.3 - L * 1.2, a * (1 - seg(c, 0.2, 0.3)), { align: 'center' });
    }

    // 2 · a deploy holds for you; an opinion can only add a hold, never let it through
    {
      const h = pos(1, 0.46);
      const c = this.cyc(3.4, 1.13, 0.5);
      const u = eIO(seg(c, 0.05, 0.4));
      if (c < 0.42) {
        const p = pos(1, 0.46 * u);
        P.fill(pal.ink, a);
        P.disc(p.x, p.y, 7);
        P.ctx.globalAlpha = 1;
      }
      hold(P, h.x, h.y, a, this.t);
      this.label(P, 'hold', h.x, h.y - L * 1.5, a, { align: 'center', color: pal.warnInk });
      const ox = h.x - 30;
      const oy = h.y + 150;
      opinion(P, ox, oy, 12, a * 0.9);
      P.stroke(pal.opinion, a * 0.8, 1.6 * Math.max(1, P.HW / 1.4));
      P.ctx.setLineDash([8, 7]);
      P.line(ox + 4, oy - 14, h.x - 6, h.y + 24);
      P.ctx.setLineDash([]);
      P.ctx.globalAlpha = 1;
    }

    // 3 · a call to the cloud metadata address is denied at the boundary and bounces back
    {
      const c = this.cyc(3.4, 2.26, 0.3);
      const go = eIO(seg(c, 0.05, 0.3));
      const back = eIO(seg(c, 0.32, 0.6));
      const start = { x: A.x + A.R * 0.4, y: gy + A.R * 0.35 };
      const hit = pos(2, 0.08);
      const x = lerp(lerp(start.x, hit.x, go), start.x, back);
      const y = lerp(lerp(start.y, hit.y, go), start.y, back);
      if (c < 0.62) {
        P.fill(pal.ink, a);
        P.disc(x, y, 7);
        P.ctx.globalAlpha = 1;
      }
      const d = pos(2, 0.2);
      deny(P, d.x, d.y, a * (0.65 + 0.35 * seg(c, 0.28, 0.32) * (1 - seg(c, 0.6, 0.9))));
      this.label(P, 'deny', d.x + 30, d.y + L * 1.1, a, { color: pal.bad });
    }
  }

  // ---------- 6 · rewind and forks ----------
  private paintRewind(P: Painter, f: JourneyFrame, a: number) {
    if (a <= 0.004) return;
    const pal = P.pal;
    const L = this.L;
    const [A, B] = f.mems;
    CK_A.forEach((ang, k) => {
      const p0 = { x: A.x + Math.cos(ang) * (A.R + 16), y: A.y + Math.sin(ang) * (A.R + 16) };
      const p1 = ckPoint(A, k, 36);
      P.stroke(k === CK_SEL ? pal.accent : pal.ink, a, P.BW);
      P.line(p0.x, p0.y, p1.x, p1.y);
      if (!this.compact || k === CK_SEL) {
        const lp = ckPoint(A, k, 36 + L * 1.6);
        this.label(P, `ck-0${k + 1}`, lp.x, lp.y, a, { align: 'center', color: k === CK_SEL ? pal.accentInk : pal.muted });
      }
    });
    // the rewind sweeps back along the outside, from now to ck-02, once the fault shows
    const now = -34 * DEG;
    const c = this.cyc(4.6, 0, 0.6);
    const sweep = eIO(seg(c, 0.24, 0.5));
    const fade = a * (1 - seg(c, 0.78, 0.98));
    if (sweep > 0) {
      const back = lerp(now, CK_A[CK_SEL], sweep);
      P.stroke(pal.accent, fade, P.BW * 1.4);
      P.ctx.lineCap = 'round';
      P.ctx.beginPath();
      P.ctx.arc(A.x, A.y, A.R + 26, back, now);
      P.ctx.stroke();
      P.ctx.lineCap = 'butt';
      P.ctx.globalAlpha = 1;
    }
    P.fill(pal.ink, a);
    P.disc(A.x + Math.cos(now) * (A.R + 26), A.y + Math.sin(now) * (A.R + 26), 6);
    P.ctx.globalAlpha = 1;
    const nl = { x: A.x + Math.cos(now) * (A.R + 26 + L * 1.4), y: A.y + Math.sin(now) * (A.R + 26 + L * 1.4) };
    this.label(P, 'rewind', nl.x + L * 0.6, nl.y, fade * seg(c, 0.24, 0.32), { color: pal.accentInk });

    // the fork, from ck-03: its own computer, no secrets copied
    const from = ckPoint(A, 2, 36);
    P.stroke(pal.ink, a * 0.6, P.HW);
    P.ctx.beginPath();
    P.ctx.moveTo(from.x, from.y);
    P.ctx.quadraticCurveTo(B.x, from.y - 10, B.x, B.y - B.R - 14);
    P.ctx.stroke();
    P.ctx.globalAlpha = 1;
    this.label(P, this.compact ? 'fork' : 'fork · 0 copied secrets', B.x, B.y + B.R + L * 1.5, a, { align: 'center', color: pal.ink });
    if (!this.compact) {
      const bx = 1720;
      const by = 900;
      P.stroke(pal.wire, a * 0.8, P.HW);
      P.ctx.setLineDash([6, 6]);
      P.circle(bx, by, 34);
      P.ctx.beginPath();
      P.ctx.arc(bx - 34 - 140, by - 34, 140, 0.2, 1.3);
      P.ctx.setLineDash([]);
      P.ctx.globalAlpha = 1;
      this.label(P, 'bin', bx, by + 34 + L * 1.2, a, { align: 'center' });
    }
  }

  // ---------- 7 · isolated extensions ----------
  private actPoints(f: JourneyFrame) {
    const A = f.mems[0];
    return f.mems.slice(2).map((e) => {
      const ang = Math.atan2(e.y - A.y, e.x - A.x);
      return { e, ang, x: A.x + Math.cos(ang) * A.R, y: A.y + Math.sin(ang) * A.R };
    });
  }

  private paintExtensionLines(P: Painter, f: JourneyFrame, a: number) {
    if (a <= 0.004) return;
    const active = extensionActAt(this.t);
    this.actPoints(f).forEach(({ e, ang, x, y }, k) => {
      const from = { x: e.x - Math.cos(ang) * (e.R + 10), y: e.y - Math.sin(ang) * (e.R + 10) };
      P.stroke(P.pal.ink, a * (k === active ? 0.6 : 0.25), P.HW);
      P.line(from.x, from.y, x + Math.cos(ang) * 24, y + Math.sin(ang) * 24);
    });
    P.ctx.globalAlpha = 1;
  }

  private paintExtensionActs(P: Painter, f: JourneyFrame, a: number) {
    if (a <= 0.004) return;
    const pal = P.pal;
    const L = this.L;
    const names = ['auto-mode, inverted', 'claims vs. facts', 'deploy guard'];
    const active = extensionActAt(this.t);
    const c = this.calm ? 0.68 : (this.t % EXT_PERIOD) / EXT_PERIOD;
    const shown = seg(c, 0.3, 0.42) * (1 - seg(c, 0.9, 1)) * a;
    rail(P, f.ctrl.x, f.ctrl.y, a);
    this.actPoints(f).forEach(({ e, ang, x, y }, k) => {
      if (!this.compact) this.label(P, names[k], e.x + e.R + 26, e.y, a * (k === active ? 1 : 0.55), { color: k === active ? pal.ink : pal.muted });
      if (k !== active) return;
      // the act travels from the extension to the boundary, and stays outside it
      const from = { x: e.x - Math.cos(ang) * (e.R + 10), y: e.y - Math.sin(ang) * (e.R + 10) };
      const to = { x: x + Math.cos(ang) * 24, y: y + Math.sin(ang) * 24 };
      if (c < 0.32) {
        const u = eIO(seg(c, 0.04, 0.3));
        P.fill(pal.ink, a);
        P.disc(lerp(from.x, to.x, u), lerp(from.y, to.y, u), 7);
        P.ctx.globalAlpha = 1;
      }
      const hx = x + Math.cos(ang) * 4;
      const hy = y + Math.sin(ang) * 4;
      if (k === 0) {
        hold(P, hx, hy, shown, this.t);
        this.label(P, 'hold', hx, hy - L * 1.5, shown, { align: 'center', color: pal.warnInk });
      } else if (k === 1) {
        P.stroke(pal.bad, shown * (1 - seg(c, 0.55, 0.9)), 3);
        P.circle(hx, hy, 18 + 26 * seg(c, 0.4, 0.7));
        P.fill(pal.bad, shown);
        P.disc(hx, hy, 8);
        P.ctx.globalAlpha = 1;
        this.label(P, 'mismatch', hx, hy - L * 1.5, shown, { align: 'center', color: pal.bad });
      } else {
        hold(P, hx, hy, shown, this.t);
        const fx = hx + 60;
        const fy = hy + 70;
        P.stroke(pal.ink, shown * 0.7, P.HW);
        P.ctx.setLineDash([6, 6]);
        P.circle(fx, fy, 24);
        P.ctx.setLineDash([]);
        P.ctx.globalAlpha = 1;
        const ok = seg(c, 0.6, 0.7) * (1 - seg(c, 0.92, 1)) * a;
        P.check(hx + 6, hy - 50, 26, pal.ok, ok, seg(c, 0.6, 0.7));
        this.label(P, 'approve', hx + 34, hy - 52, ok, { color: pal.ok });
      }
    });
  }

  /** Phase of a looping beat, or its key moment under reduced motion. */
  private cyc(period: number, offset: number, key: number) {
    return this.calm ? key : cycle(this.t, period, offset);
  }

  private label(P: Painter, s: string, x: number, y: number, a: number, o: { align?: CanvasTextAlign; color?: RGB } = {}) {
    if (a <= 0.004) return;
    P.text(s, x, y, { size: this.L, color: o.color ?? P.pal.muted, align: o.align ?? 'left', alpha: a });
  }
}

// ---------- the shift's items: inside (in units of the primary radius) and where each lands ----------
const SPINE = (g: Mem) => g.x + g.R + 410;
const VAULT = (g: Mem) => ({ x: g.x + g.R + 150, y: g.y + g.R * 0.8 });
const SHIFT_ITEMS: ReadonlyArray<{ ix: number; iy: number; out: (g: Mem) => { x: number; y: number } }> = [
  { ix: 0.38, iy: -0.42, out: (g) => ({ x: g.x + g.R + 150, y: g.y }) },
  { ix: 0.46, iy: 0.06, out: (g) => ({ x: SPINE(g), y: g.y }) },
  { ix: -0.22, iy: -0.52, out: (g) => ({ x: SPINE(g) + 200, y: g.y - g.R * 0.42 }) },
  { ix: 0.1, iy: 0.5, out: (g) => VAULT(g) },
];

/** In "today", the agents reach for what sits inside with them. */
const REACH = SHIFT_ITEMS.map((it) => ({ x: it.ix, y: it.iy, w: 0.1 }));

const shiftAlpha = (s: number) => seg(s, 0.45, 0.95) * (1 - seg(s, 2.3, 2.75));

const cycle = (t: number, period: number, offset = 0) => ((((t + offset) % period) + period) % period) / period;

function rail(P: Painter, x: number, y: number, a: number, vertical = false) {
  if (a <= 0.004) return;
  P.stroke(P.pal.ink, a * 0.6, P.HW);
  if (vertical) P.line(x, y - 56, x, y + 46);
  else P.line(x - 56, y, x + 46, y);
  P.stroke(P.pal.ink, a, P.BW);
  for (const sg of [-1, 1]) {
    if (vertical) P.line(x - 12, y + sg * 20, x + 12, y + sg * 20);
    else P.line(x + sg * 20, y - 12, x + sg * 20, y + 12);
  }
  P.ctx.globalAlpha = 1;
}

/** The record: an append-only chain, each line joined to the one before; new lines arrive at the foot. */
function chain(P: Painter, x: number, top: number, bottom: number, t: number, a: number) {
  if (a <= 0.004) return;
  const pitch = 60;
  const shift = ((t / 1.6) % 1) * pitch;
  let prev: number | null = null;
  for (let k = 0; k <= Math.ceil((bottom - top) / pitch) + 1; k++) {
    const y = bottom - k * pitch + shift - pitch;
    if (y > bottom + 0.5) continue;
    const fade = seg(y, top - 4, top + pitch * 1.5) * (1 - seg(y, bottom - pitch * 0.6, bottom + 0.5) * (1 - ((t / 1.6) % 1)));
    if (fade > 0.01) {
      if (prev !== null) {
        P.stroke(P.pal.ink, a * fade * 0.55, P.HW);
        P.line(x, y + 10, x, prev - 10);
      }
      P.stroke(P.pal.ink, a * fade, P.HW);
      P.circle(x, y, 8.5);
      P.fill(P.pal.ink, a * fade);
      P.disc(x, y, 3.6);
    }
    prev = y;
  }
  P.ctx.globalAlpha = 1;
}

/** A fact: a solid line from where Silo saw it. A report: a dotted one, unverified. */
function link(P: Painter, x0: number, y0: number, x1: number, y1: number, a: number, kind: 'fact' | 'report') {
  if (a <= 0.004) return;
  const c = P.ctx;
  P.stroke(kind === 'fact' ? P.pal.ink : P.pal.muted, a * (kind === 'fact' ? 0.7 : 0.8), kind === 'fact' ? P.HW : P.HW * 1.3);
  if (kind === 'report') {
    c.setLineDash([3, 9]);
    c.lineCap = 'round';
  }
  P.line(x0, y0, x1, y1);
  c.setLineDash([]);
  c.lineCap = 'butt';
  c.globalAlpha = 1;
}

/** A hollow diamond: an opinion. Never filled: a filled diamond is only the core of Silo's mark. */
function opinion(P: Painter, x: number, y: number, s: number, a: number) {
  if (a <= 0.004) return;
  const c = P.ctx;
  P.fill(P.pal.paper, a);
  c.beginPath();
  c.moveTo(x, y - s);
  c.lineTo(x + s, y);
  c.lineTo(x, y + s);
  c.lineTo(x - s, y);
  c.closePath();
  c.fill();
  P.stroke(P.pal.opinion, a, Math.max(2, P.HW * 1.2));
  c.stroke();
  c.globalAlpha = 1;
}

/** An amber hold collar: a call that waits for you. */
function hold(P: Painter, x: number, y: number, a: number, t: number) {
  if (a <= 0.004) return;
  P.fill(P.pal.paper, a);
  P.disc(x, y, 20);
  P.stroke(P.pal.warn, a * (0.75 + 0.25 * Math.cos(t * 4)), Math.max(3, P.BW));
  P.circle(x, y, 20);
  P.fill(P.pal.ink, a);
  P.disc(x, y, 6.5);
  P.ctx.globalAlpha = 1;
}

/** A crimson cross: denied. */
function deny(P: Painter, x: number, y: number, a: number) {
  if (a <= 0.004) return;
  P.stroke(P.pal.bad, a, Math.max(3.2, P.BW));
  P.line(x - 12, y - 12, x + 12, y + 12);
  P.line(x - 12, y + 12, x + 12, y - 12);
  P.ctx.globalAlpha = 1;
}
