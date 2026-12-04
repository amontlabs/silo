import type { Flex } from './membrane';
import { TAU, clamp, lerp, seg } from './math';
import { hullK, paintCollimator } from './collimator';
import { MONO, SANS, css, type RGB, type SculpturePalette } from './tokens';

/** Logical size of the stage: every coordinate in the film is in these pixels. */
export const STAGE_W = 1920;
export const STAGE_H = 1080;

export interface TextOptions {
  size?: number;
  weight?: number;
  align?: CanvasTextAlign;
  color?: RGB;
  alpha?: number;
  /** Letter spacing in em. */
  ls?: number;
  face?: 'mono' | 'sans';
  /** Paper halo so a label reads over points and lines. */
  halo?: boolean;
  /** Optional continuous ambient clock for caret blink while timeline time `t` is paused. */
  blinkT?: number;
}

/**
 * Draws hairline geometry and small museum-plaque type on a transparent canvas, in logical stage
 * pixels. Line widths never fall under one CSS pixel, whatever the stage is scaled to.
 */
export class Painter {
  pal!: SculpturePalette;
  /** Backing pixels per logical pixel. */
  k = 1;
  /** Hairline, boundary and point radius, in logical pixels. */
  HW = 1.4;
  BW = 1.9;
  PR = 2.3;
  /** CSS pixels per stage pixel, as given to begin(). */
  viewScale = 1;
  /** Text that would render smaller than this many CSS pixels is not drawn (0 draws all). */
  minTextPx = 0;
  private readonly hasLetterSpacing: boolean;

  constructor(readonly ctx: CanvasRenderingContext2D) {
    this.hasLetterSpacing = 'letterSpacing' in ctx;
  }

  begin(pal: SculpturePalette, k: number, viewScale: number) {
    this.pal = pal;
    this.k = k;
    this.viewScale = viewScale;
    // One CSS pixel in stage pixels. On a phone-sized stage the compensation stops growing, so
    // points and lines keep the sculpture's proportions instead of turning into blobs.
    const css1 = Math.min(3.2, 1 / Math.max(0.05, viewScale));
    this.HW = Math.max(1.4, 0.95 * css1);
    this.BW = Math.max(1.9, 1.2 * css1);
    this.PR = Math.max(2.3, 1.15 * css1);
    const c = this.ctx;
    c.setTransform(1, 0, 0, 1, 0, 0);
    c.globalAlpha = 1;
    c.globalCompositeOperation = 'source-over';
    c.clearRect(0, 0, c.canvas.width, c.canvas.height);
    c.setTransform(k, 0, 0, k, 0, 0);
    c.lineCap = 'butt';
    c.lineJoin = 'round';
    c.setLineDash([]);
  }

  stroke(color: RGB, alpha = 1, lw = this.HW) {
    const c = this.ctx;
    c.strokeStyle = css(color);
    c.globalAlpha = clamp(alpha);
    c.lineWidth = lw;
  }

  fill(color: RGB, alpha = 1) {
    this.ctx.fillStyle = css(color);
    this.ctx.globalAlpha = clamp(alpha);
  }

  line(x1: number, y1: number, x2: number, y2: number) {
    const c = this.ctx;
    c.beginPath();
    c.moveTo(x1, y1);
    c.lineTo(x2, y2);
    c.stroke();
  }

  disc(x: number, y: number, r: number) {
    if (r <= 0.01) return;
    const c = this.ctx;
    c.beginPath();
    c.arc(x, y, r, 0, TAU);
    c.fill();
  }

  circle(x: number, y: number, r: number) {
    if (r <= 0.01) return;
    const c = this.ctx;
    c.beginPath();
    c.arc(x, y, r, 0, TAU);
    c.stroke();
  }

  font(size: number, weight = 400, face: 'mono' | 'sans' = 'mono') {
    this.ctx.font = `${weight} ${size}px ${face === 'mono' ? MONO : SANS}`;
  }

  text(str: string, x: number, y: number, o: TextOptions = {}) {
    const a = o.alpha ?? 1;
    if (a <= 0.004 || !str) return;
    if (this.minTextPx > 0 && (o.size ?? 22) * this.viewScale < this.minTextPx) return;
    const c = this.ctx;
    this.font(o.size ?? 22, o.weight ?? 400, o.face ?? 'mono');
    c.textAlign = o.align ?? 'left';
    c.textBaseline = 'middle';
    if (this.hasLetterSpacing) (c as CanvasRenderingContext2D & { letterSpacing: string }).letterSpacing = `${o.ls ?? 0}em`;
    c.globalAlpha = clamp(a);
    if (o.halo !== false) {
      c.lineJoin = 'round';
      c.lineWidth = 7;
      c.strokeStyle = css(this.pal.paper);
      c.strokeText(str, x, y);
    }
    c.fillStyle = css(o.color ?? this.pal.ink);
    c.fillText(str, x, y);
    if (this.hasLetterSpacing) (c as CanvasRenderingContext2D & { letterSpacing: string }).letterSpacing = '0em';
    c.globalAlpha = 1;
  }

  /** Width of a string in the given face, for placing what follows it. */
  measure(str: string, size = 22, weight = 400, face: 'mono' | 'sans' = 'mono') {
    this.font(size, weight, face);
    return this.ctx.measureText(str).width;
  }

  /** Split-flap change from one string to another of the same length, character by character. */
  flipText(from: string, to: string, x: number, y: number, t0: number, t: number, o: { alpha: number; size?: number; from: RGB; to: RGB }) {
    if (o.alpha <= 0.004) return;
    const c = this.ctx;
    const size = o.size ?? 22;
    this.font(size, 400);
    c.textAlign = 'left';
    c.textBaseline = 'middle';
    const adv = c.measureText('0').width;
    c.lineJoin = 'round';
    for (let i = 0; i < from.length; i++) {
      const f = seg(t, t0 + i * 0.034, t0 + i * 0.034 + 0.13);
      const ch = f < 0.5 ? from[i] : to[i];
      const sy = f < 0.5 ? 1 - 2 * f : 2 * f - 1;
      c.save();
      c.translate(x + i * adv, y);
      c.scale(1, Math.max(0.02, sy));
      c.globalAlpha = clamp(o.alpha);
      c.lineWidth = 7;
      c.strokeStyle = css(this.pal.paper);
      c.strokeText(ch, 0, 0);
      c.fillStyle = css(f < 0.5 ? o.from : o.to);
      c.fillText(ch, 0, 0);
      c.restore();
    }
    c.globalAlpha = 1;
  }

  /** Types a string out at a steady rate from t0, with a caret while it types. */
  typeText(str: string, x: number, y: number, t0: number, cps: number, t: number, o: TextOptions = {}) {
    const n = Math.max(0, Math.min(str.length, Math.floor((t - t0) * cps)));
    if (n <= 0 && t < t0) return;
    this.text(str.slice(0, n), x, y, o);
    if (n < str.length) {
      const w = this.measure(str.slice(0, n), o.size ?? 22, o.weight ?? 400);
      const blink = Math.floor(((o.blinkT ?? t) - t0) * 4) % 2 === 0 ? 1 : 0.35;
      this.fill(o.color ?? this.pal.ink, (o.alpha ?? 1) * blink);
      const h = (o.size ?? 22) * 0.62;
      this.ctx.fillRect(x + w + 2, y - h / 2, (o.size ?? 22) * 0.5, h);
    }
  }

  /** A tick mark drawn on as a stroke: p goes 0 to 1. */
  check(x: number, y: number, s: number, color: RGB, alpha: number, p = 1) {
    if (alpha <= 0.004 || p <= 0) return;
    const c = this.ctx;
    const a = { x: x - s * 0.5, y: y + s * 0.02 };
    const b = { x: x - s * 0.12, y: y + s * 0.4 };
    const d = { x: x + s * 0.55, y: y - s * 0.38 };
    const l1 = Math.hypot(b.x - a.x, b.y - a.y);
    const l2 = Math.hypot(d.x - b.x, d.y - b.y);
    const len = (l1 + l2) * clamp(p);
    this.stroke(color, alpha, Math.max(this.BW, 2.4));
    c.lineCap = 'round';
    c.beginPath();
    c.moveTo(a.x, a.y);
    if (len <= l1) c.lineTo(a.x + ((b.x - a.x) * len) / l1, a.y + ((b.y - a.y) * len) / l1);
    else {
      c.lineTo(b.x, b.y);
      const u = (len - l1) / l2;
      c.lineTo(b.x + (d.x - b.x) * u, b.y + (d.y - b.y) * u);
    }
    c.stroke();
    c.lineCap = 'butt';
  }

  /** The mark drawn small: the seal on a receipt. Brackets in the given colour, the core in petrol. */
  seal(x: number, y: number, r: number, color: RGB, _lw: number, alpha: number) {
    if (alpha <= 0.004) return;
    paintCollimator(this, x, y, r, color, this.pal.accent, alpha);
  }

  /**
   * Path of a boundary (or an arc of the mark) through its flex. A boundary at rest is a true arc:
   * thick strokes along many tiny segments crack on their inner edge.
   */
  ring(cx: number, cy: number, R: number, start: number, sweep: number, flex: Flex | null, offK = 1, hull = 0) {
    const c = this.ctx;
    c.beginPath();
    const full = sweep >= TAU - 1e-4;
    if (hull > 0.0005) {
      // Straightening into the octagonal hull of the mark, R being its half-width.
      const steps = Math.max(48, Math.round((sweep / TAU) * 360));
      for (let j = 0; j <= steps; j++) {
        const a = start + (sweep * j) / steps;
        const r = lerp(R + (flex ? flex.at(a) * offK : 0), R * hullK(a), hull);
        const x = cx + Math.cos(a) * r;
        const y = cy + Math.sin(a) * r;
        if (j) c.lineTo(x, y);
        else c.moveTo(x, y);
      }
      if (full) c.closePath();
      return;
    }
    if (!flex || offK <= 0 || flex.max() * offK < 0.05) {
      c.arc(cx, cy, Math.max(0.01, R), start, start + sweep);
      if (full) c.closePath();
      return;
    }
    const steps = Math.max(24, Math.round((sweep / TAU) * 280));
    for (let j = 0; j <= steps; j++) {
      const a = start + (sweep * j) / steps;
      const r = R + flex.at(a) * offK;
      const x = cx + Math.cos(a) * r;
      const y = cy + Math.sin(a) * r;
      if (j) c.lineTo(x, y);
      else c.moveTo(x, y);
    }
    if (full) c.closePath();
  }
}

/**
 * The outside: a fixed field of points that never moves, fading to nothing towards the edges so
 * the stage melts into the page. Drawn once per size and theme into its own canvas.
 */
export function buildField(target: HTMLCanvasElement, k: number, pal: SculpturePalette) {
  const g = target.getContext('2d');
  if (!g) return;
  g.setTransform(1, 0, 0, 1, 0, 0);
  g.clearRect(0, 0, target.width, target.height);
  g.fillStyle = css(pal.ink);
  const pitch = 30;
  const cx = STAGE_W / 2;
  const cy = 470;
  const dot = Math.max(1, Math.round(1.5 * k));
  for (let y = cy - Math.ceil(cy / pitch) * pitch; y < STAGE_H; y += pitch) {
    for (let x = cx - Math.ceil(cx / pitch) * pitch; x < STAGE_W; x += pitch) {
      const dx = (x - cx) / (STAGE_W * 0.5);
      const dy = (y - cy) / (STAGE_H * 0.54);
      const d = Math.sqrt(dx * dx + dy * dy);
      const a = 1 - seg(d, 0.36, 0.98);
      if (a <= 0.01) continue;
      g.globalAlpha = a * a * pal.field;
      g.fillRect(Math.round(x * k - dot / 2), Math.round(y * k - dot / 2), dot, dot);
    }
  }
  g.globalAlpha = 1;
}
