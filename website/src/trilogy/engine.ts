import type {
  BeatOptions,
  CameraKeyframe,
  FilmModule,
  RevealOptions,
  SceneMeta,
  SceneUpdate,
  StageCanvasController,
  StageEngineApi,
  SubtitleCue,
  ThemeColorToken,
  ThemeMode,
} from './types';

const clamp = (v: number, a = 0, b = 1) => (v < a ? a : v > b ? b : v);
const lerp = (a: number, b: number, u: number) => a + (b - a) * u;
const inv = (t: number, a: number, b: number) => (b === a ? (t >= b ? 1 : 0) : clamp((t - a) / (b - a), 0, 1));

const easeOutCubic = (x: number) => 1 - Math.pow(1 - clamp(x), 3);
const easeInCubic = (x: number) => Math.pow(clamp(x), 3);
const easeInOutCubic = (x: number) => {
  x = clamp(x);
  return x < 0.5 ? 4 * x * x * x : 1 - Math.pow(-2 * x + 2, 3) / 2;
};
const easeOutQuart = (x: number) => 1 - Math.pow(1 - clamp(x), 4);
const easeInOutQuart = (x: number) => {
  x = clamp(x);
  return x < 0.5 ? 8 * x * x * x * x : 1 - Math.pow(-2 * x + 2, 4) / 2;
};
const easeOutQuint = (x: number) => 1 - Math.pow(1 - clamp(x), 5);
const easeInOutQuint = (x: number) => {
  x = clamp(x);
  return x < 0.5 ? 16 * Math.pow(x, 5) : 1 - Math.pow(-2 * x + 2, 5) / 2;
};
const easeOutExpo = (x: number) => (x <= 0 ? 0 : x >= 1 ? 1 : 1 - Math.pow(2, -10 * x));
const easeInOutSine = (x: number) => -(Math.cos(Math.PI * clamp(x)) - 1) / 2;

const spring = (x: number, damp = 0.88, freq = 1.15) => {
  x = clamp(x);
  if (x <= 0) return 0;
  if (x >= 1) return 1;
  const decay = Math.exp(-7.5 * damp * x);
  const s = clamp(1 - decay * Math.cos(Math.PI * 2 * freq * x), 0, 1.035);
  return lerp(s, 1, Math.pow(x, 6));
};

const P = (t: number, s: number, d: number, fn: (x: number) => number = easeOutQuint) => fn(inv(t, s, s + d));
const W = (t: number, iS: number, iD: number, oS: number | null = null, oD = 0.5) => {
  const a = P(t, iS, iD, easeOutQuart);
  const b = oS != null ? 1 - P(t, oS, oD, easeInOutQuart) : 1;
  return clamp(a * b);
};
const pulse = (t: number, center: number, hw: number) => {
  const d = Math.abs(t - center) / hw;
  return d >= 1 ? 0 : Math.pow(Math.cos(d * Math.PI * 0.5), 2);
};

const TOKEN_CSS_VAR: Record<ThemeColorToken, string> = {
  accent: '--st-accent',
  accentHi: '--st-accent-hi',
  ok: '--st-ok',
  okBright: '--st-ok-bright',
  bad: '--st-bad',
  info: '--st-info',
  infoBright: '--st-info-bright',
  violet: '--st-violet',
  line: '--st-line',
  wire: '--st-wire',
  ink: '--st-ink',
  muted: '--st-muted',
};

// Fallback RGB triples used only in non-CSS environments (e.g. jsdom tests).
const FALLBACK_RGB: Record<ThemeMode, Record<ThemeColorToken, [number, number, number]>> = {
  light: {
    accent: [13, 106, 135],
    accentHi: [8, 89, 116],
    ok: [21, 128, 61],
    okBright: [22, 163, 74],
    bad: [197, 48, 48],
    info: [29, 78, 216],
    infoBright: [37, 99, 235],
    violet: [109, 40, 217],
    line: [223, 225, 223],
    wire: [136, 140, 146],
    ink: [40, 42, 47],
    muted: [102, 106, 115],
  },
  dark: {
    accent: [68, 184, 214],
    accentHi: [136, 213, 231],
    ok: [74, 222, 128],
    okBright: [74, 222, 128],
    bad: [242, 107, 107],
    info: [96, 165, 250],
    infoBright: [147, 197, 253],
    violet: [196, 181, 253],
    line: [52, 59, 59],
    wire: [102, 112, 111],
    ink: [229, 231, 228],
    muted: [165, 173, 170],
  },
};

function parseCssColor(raw: string): [number, number, number] | null {
  const s = raw.trim();
  if (!s) return null;
  if (s.startsWith('#')) {
    const hex = s.slice(1);
    if (hex.length === 3) {
      return [parseInt(hex[0] + hex[0], 16), parseInt(hex[1] + hex[1], 16), parseInt(hex[2] + hex[2], 16)];
    }
    if (hex.length === 6) {
      const n = parseInt(hex, 16);
      return [(n >> 16) & 255, (n >> 8) & 255, n & 255];
    }
    return null;
  }
  const m = s.match(/rgba?\(\s*([\d.]+)[\s,]+([\d.]+)[\s,]+([\d.]+)/i);
  if (m) return [Math.round(Number(m[1])), Math.round(Number(m[2])), Math.round(Number(m[3]))];
  return null;
}

const rgbCss = (rgb: readonly [number, number, number]) => `rgb(${rgb[0]},${rgb[1]},${rgb[2]})`;

const lerpRgb = (a: readonly [number, number, number], b: readonly [number, number, number], u: number) => {
  u = clamp(u);
  return `rgb(${Math.round(lerp(a[0], b[0], u))},${Math.round(lerp(a[1], b[1], u))},${Math.round(lerp(a[2], b[2], u))})`;
};

function evalCamera(t: number, keys: readonly CameraKeyframe[]) {
  if (!keys || !keys.length) return { x: 960, y: 540, z: 1 };
  if (t <= keys[0].t) return keys[0];
  const last = keys[keys.length - 1];
  if (t >= last.t) return last;
  for (let i = 0; i < keys.length - 1; i++) {
    const a = keys[i];
    const b = keys[i + 1];
    if (t >= a.t && t <= b.t) {
      const u = easeInOutQuart((t - a.t) / (b.t - a.t));
      return { x: lerp(a.x, b.x, u), y: lerp(a.y, b.y, u), z: lerp(a.z, b.z, u) };
    }
  }
  return last;
}

const ICONS: Record<string, string> = {
  shield: '<path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/>',
  lock: '<rect x="4" y="11" width="16" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/>',
  key: '<circle cx="7.5" cy="15.5" r="4.5"/><path d="m10.8 12.2 8.7-8.7"/><path d="m16 7 3 3"/><path d="m13.5 9.5 2 2"/>',
  globe: '<circle cx="12" cy="12" r="9"/><path d="M3 12h18"/><path d="M12 3a13 13 0 0 1 3.5 9A13 13 0 0 1 12 21a13 13 0 0 1-3.5-9A13 13 0 0 1 12 3z"/>',
  harddrive: '<line x1="22" y1="12" x2="2" y2="12"/><path d="M5.45 5.11 2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11z"/><circle cx="6" cy="16" r="1"/><circle cx="10" cy="16" r="1"/>',
  cpu: '<rect x="5" y="5" width="14" height="14" rx="2"/><rect x="9" y="9" width="6" height="6"/><path d="M9 1v4M15 1v4M9 19v4M15 19v4M19 9h4M19 15h4M1 9h4M1 15h4"/>',
  branch: '<line x1="6" y1="3" x2="6" y2="15"/><circle cx="18" cy="6" r="3"/><circle cx="6" cy="18" r="3"/><path d="M18 9a9 9 0 0 1-9 9"/>',
  alert: '<path d="m12 3 9 16H3L12 3z"/><line x1="12" y1="10" x2="12" y2="14"/><circle cx="12" cy="17" r="0.6" fill="currentColor"/>',
  zap: '<polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/>',
  rotate: '<path d="M3 12a9 9 0 1 0 3-6.7L3 8"/><polyline points="3 3 3 8 8 8"/>',
  pause: '<rect x="6" y="4" width="4" height="16" rx="1"/><rect x="14" y="4" width="4" height="16" rx="1"/>',
  eye: '<path d="M2 12s4-7 10-7 10 7 10 7-4 7-10 7-10-7-10-7z"/><circle cx="12" cy="12" r="3"/>',
  trash: '<polyline points="3 6 5 6 21 6"/><path d="M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6"/><path d="M10 11v6M14 11v6"/>',
  check: '<polyline points="4 12 9 17 20 6"/>',
  x: '<line x1="6" y1="6" x2="18" y2="18"/><line x1="18" y1="6" x2="6" y2="18"/>',
  layers: '<polygon points="12 2 2 7 12 12 22 7 12 2"/><polyline points="2 12 12 17 22 12"/><polyline points="2 17 12 22 22 17"/>',
  monitor: '<rect x="2" y="3" width="20" height="14" rx="2"/><line x1="8" y1="21" x2="16" y2="21"/><line x1="12" y1="17" x2="12" y2="21"/>',
  terminal: '<polyline points="4 17 10 11 4 5"/><line x1="12" y1="19" x2="20" y2="19"/>',
  smartphone: '<rect x="5" y="2" width="14" height="20" rx="2"/><line x1="12" y1="18" x2="12.01" y2="18"/>',
  filetext: '<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><polyline points="14 2 14 8 20 8"/><line x1="16" y1="13" x2="8" y2="13"/><line x1="16" y1="17" x2="8" y2="17"/>',
  pkg: '<path d="m16.5 9.4-9-5.19"/><path d="M21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73l7 4a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16z"/><polyline points="3.27 6.96 12 12.01 20.73 6.96"/><line x1="12" y1="22.08" x2="12" y2="12"/>',
  gitpr: '<circle cx="18" cy="18" r="3"/><circle cx="6" cy="6" r="3"/><path d="M13 6h3a2 2 0 0 1 2 2v7"/><line x1="6" y1="9" x2="6" y2="21"/>',
  clock: '<circle cx="12" cy="12" r="9"/><polyline points="12 7 12 12 15 15"/>',
};

const svgIcon = (name: string, size = 20, color = 'currentColor', sw = 1.85) =>
  `<svg width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="${color}" stroke-width="${sw}" stroke-linecap="round" stroke-linejoin="round" style="flex-shrink:0;display:block" aria-hidden="true">${ICONS[name] || ''}</svg>`;

// The Collimator: two chamfered brackets around a diamond core, with real slits between them.
const SILO_MARK = (size = 48, ids: readonly string[] = []) => `
  <svg width="${size}" height="${size}" viewBox="8 8 48 48" aria-hidden="true">
    <path ${ids[0] ? `id="${ids[0]}"` : ''} d="M18 8H29V19L16 32L29 45V56H18L8 46V18Z" fill="currentColor" />
    <path ${ids[1] ? `id="${ids[1]}"` : ''} d="M35 8H46L56 18V46L46 56H35V45L48 32L35 19Z" fill="currentColor" />
    <polygon ${ids[2] ? `id="${ids[2]}"` : ''} points="32,24 40,32 32,40 24,32" fill="var(--accent)" />
  </svg>`;

interface BuiltScene {
  meta: SceneMeta;
  layer: HTMLDivElement;
  camEl: HTMLDivElement;
  update: SceneUpdate | null;
  visible: boolean;
}

interface CircleGeom {
  cx0: number;
  cy0: number;
  r0: number;
  cx: number;
  cy: number;
  r: number;
  scaled: boolean;
}

export function activeTheme(): ThemeMode {
  return typeof document !== 'undefined' && document.documentElement.dataset.theme === 'dark' ? 'dark' : 'light';
}

export function activeSubtitleAt(cues: readonly SubtitleCue[], t: number): SubtitleCue | null {
  for (let i = 0; i < cues.length; i++) {
    const c = cues[i];
    if (t >= c.start && t <= c.end) return c;
  }
  return null;
}

export class TrilogyEngine {
  readonly root: HTMLDivElement;
  private readonly stageEl: HTMLDivElement;
  private readonly exportSubEl: HTMLDivElement;

  private film: FilmModule | null = null;
  private built: BuiltScene[] = [];
  private stage: StageCanvasController | null = null;
  private stageLayer: HTMLDivElement | null = null;
  private viewScale = 1;
  private posterLayer: HTMLDivElement | null = null;
  private showingPoster = false;
  private prewarmHandle = 0;
  private prewarmIsIdle = false;
  private currentCam = { x: 960, y: 540, z: 1 };
  private theme: ThemeMode = activeTheme();
  private palette: Record<ThemeColorToken, [number, number, number]>;
  private reducedMotion = false;
  private lastT = 0;
  private lastMotionT = 0;
  private exportMode = false;
  private showExportSubs = true;

  // Per-element dirty caches to avoid redundant DOM writes at 60/120fps
  private opCache = new WeakMap<Element, string>();
  private tfCache = new WeakMap<Element, string>();
  private visCache = new WeakMap<Element, string>();
  private textCache = new WeakMap<Element, string>();
  private classCache = new WeakMap<Element, string>();
  private attrCache = new WeakMap<Element, Map<string, string>>();
  private styleCache = new WeakMap<Element, Map<string, string>>();
  private circleCache = new WeakMap<Element, CircleGeom>();

  readonly api: StageEngineApi;

  constructor(container: HTMLElement, options: { exportMode?: boolean; showExportSubs?: boolean } = {}) {
    this.exportMode = Boolean(options.exportMode);
    this.showExportSubs = options.showExportSubs ?? true;

    this.root = document.createElement('div');
    this.root.className = this.exportMode ? 'trilogy-root is-export' : 'trilogy-root';
    // Glow gradients already fade to transparent; keep them outside the masked grid so the mask never re-composites.
    this.root.innerHTML = `
      <div class="st-atmosphere" aria-hidden="true">
        <div class="st-bg-grid"></div>
      </div>
      <div class="st-bg-glow-a" aria-hidden="true"></div>
      <div class="st-bg-glow-b" aria-hidden="true"></div>
      <div class="st-stage"></div>
      <div class="st-export-sub" aria-hidden="true"></div>
    `;

    this.stageEl = this.root.querySelector<HTMLDivElement>('.st-stage')!;
    this.exportSubEl = this.root.querySelector<HTMLDivElement>('.st-export-sub')!;

    container.replaceChildren(this.root);
    this.palette = this.readComputedPalette(this.theme);

    this.api = {
      clamp,
      lerp,
      inv,
      P,
      W,
      pulse,
      lerpToken: (a, b, u) => lerpRgb(this.palette[a], this.palette[b], u),
      tokenHex: (name) => rgbCss(this.palette[name]),
      easeOutCubic,
      easeInCubic,
      easeInOutCubic,
      easeOutQuart,
      easeInOutQuart,
      easeOutQuint,
      easeInOutQuint,
      easeOutExpo,
      easeInOutSine,
      spring,
      evalCamera,
      setCamera: (x, y, z) => {
        this.currentCam = { x, y, z };
      },
      setOp: (el, v) => this.setOp(el, v),
      setTf: (el, s) => this.setTf(el, s),
      setAttr: (el, k, v) => this.setAttr(el, k, v),
      setStrokeDraw: (el, len, u) => this.setStrokeDraw(el, len, u),
      setText: (el, text) => this.setText(el, text),
      setClass: (el, className) => this.setClass(el, className),
      setStyle: (el, prop, val) => this.setStyle(el, prop, val),
      reveal: (el, lt, at, opts) => this.reveal(el, lt, at, opts),
      beat: (el, lt, inAt, outAt, opts) => this.beat(el, lt, inAt, outAt, opts),
      svgIcon,
      SILO_MARK,
    };
  }

  private readComputedPalette(mode: ThemeMode): Record<ThemeColorToken, [number, number, number]> {
    const fallback = FALLBACK_RGB[mode];
    const resolved = { ...fallback };
    if (typeof window === 'undefined' || typeof getComputedStyle !== 'function') return resolved;
    const style = getComputedStyle(this.root);
    for (const key of Object.keys(TOKEN_CSS_VAR) as ThemeColorToken[]) {
      const parsed = parseCssColor(style.getPropertyValue(TOKEN_CSS_VAR[key]));
      if (parsed) resolved[key] = parsed;
    }
    return resolved;
  }

  private setOp(el: Element | null, v: number) {
    if (!el) return;
    const s = clamp(v).toFixed(4);
    if (this.opCache.get(el) === s) return;
    this.opCache.set(el, s);
    (el as HTMLElement | SVGElement).style.opacity = s;
  }

  private setTf(el: HTMLElement | SVGElement | null, s: string) {
    if (!el) return;
    if (this.tfCache.get(el) === s) return;
    this.tfCache.set(el, s);
    el.style.transform = s;
  }

  private setVis(el: HTMLElement | SVGElement | null, v: 'visible' | 'hidden') {
    if (!el) return;
    if (this.visCache.get(el) === v) return;
    this.visCache.set(el, v);
    el.style.visibility = v;
  }

  private setAttr(el: Element | null, k: string, v: string) {
    if (!el) return;
    // GPU-composite animated SVG circles via transform instead of mutating cx/cy/r attributes,
    // preventing SVG repaint jitter and device-pixel snapping at 60/120Hz.
    if (el.tagName.toLowerCase() === 'circle' && (k === 'cx' || k === 'cy' || k === 'r')) {
      const num = Number(v);
      if (Number.isFinite(num)) {
        let geom = this.circleCache.get(el);
        if (!geom) {
          const cx0 = Number(el.getAttribute('cx')) || 0;
          const cy0 = Number(el.getAttribute('cy')) || 0;
          const r0 = Number(el.getAttribute('r')) || 1;
          geom = { cx0, cy0, r0, cx: cx0, cy: cy0, r: r0, scaled: false };
          this.circleCache.set(el, geom);
          (el as SVGElement).style.transformOrigin = `${cx0}px ${cy0}px`;
        }
        if (k === 'cx') geom.cx = num;
        else if (k === 'cy') geom.cy = num;
        else {
          geom.r = num;
          if (!geom.scaled) {
            geom.scaled = true;
            el.setAttribute('vector-effect', 'non-scaling-stroke');
          }
        }
        const dx = geom.cx - geom.cx0;
        const dy = geom.cy - geom.cy0;
        const sc = geom.r0 > 0 ? geom.r / geom.r0 : 1;
        const tf = geom.scaled
          ? `translate3d(${dx.toFixed(3)}px, ${dy.toFixed(3)}px, 0) scale(${sc.toFixed(4)})`
          : `translate3d(${dx.toFixed(3)}px, ${dy.toFixed(3)}px, 0)`;
        this.setTf(el as SVGElement, tf);
        return;
      }
    }

    let map = this.attrCache.get(el);
    if (!map) {
      map = new Map();
      this.attrCache.set(el, map);
    }
    if (map.get(k) === v) return;
    map.set(k, v);
    el.setAttribute(k, v);
  }

  private setStrokeDraw(el: Element | null, len: number, u: number) {
    if (!el) return;
    this.setAttr(el, 'stroke-dasharray', `${len}`);
    this.setAttr(el, 'stroke-dashoffset', `${(len * (1 - clamp(u))).toFixed(3)}`);
  }

  private setText(el: Element | null, text: string) {
    if (!el) return;
    if (this.textCache.get(el) === text) return;
    this.textCache.set(el, text);
    el.textContent = text;
  }

  private setClass(el: Element | null, className: string) {
    if (!el) return;
    if (this.classCache.get(el) === className) return;
    this.classCache.set(el, className);
    el.className = className;
  }

  private setStyle(el: HTMLElement | null, prop: 'width' | 'borderColor' | 'background' | 'color', val: string) {
    if (!el) return;
    let map = this.styleCache.get(el);
    if (!map) {
      map = new Map();
      this.styleCache.set(el, map);
    }
    if (map.get(prop) === val) return;
    map.set(prop, val);
    el.style[prop] = val;
  }

  private reveal(el: HTMLElement | SVGElement | null, lt: number, at: number, opts: RevealOptions = {}) {
    if (!el) return 0;
    const dur = opts.dur ?? 0.64;
    const x = opts.x ?? 0;
    const y = opts.y ?? 22;
    // In live web mode, avoid subtle default 0.982->1 scale on translating text cards (prevents 1px text snap).
    const s = opts.scale ?? (this.exportMode ? 0.982 : 1);
    const u = P(lt, at, dur, easeOutQuint);
    const op = P(lt, at, dur * 0.72, easeOutQuart);
    this.setOp(el, op * (opts.maxOp ?? 1));
    if (this.reducedMotion) {
      this.setTf(el, 'translate3d(0, 0, 0)');
    } else if (u >= 0.9999) {
      this.setTf(el, 'translate3d(0, 0, 0)');
    } else if (s !== 1) {
      this.setTf(el, `translate3d(${lerp(x, 0, u).toFixed(3)}px, ${lerp(y, 0, u).toFixed(3)}px, 0) scale(${lerp(s, 1, u).toFixed(4)})`);
    } else {
      this.setTf(el, `translate3d(${lerp(x, 0, u).toFixed(3)}px, ${lerp(y, 0, u).toFixed(3)}px, 0)`);
    }
    return u;
  }

  private beat(el: HTMLElement | SVGElement | null, lt: number, inAt: number | null, outAt: number | null, opts: BeatOptions = {}) {
    if (!el) return 0;
    const inDur = opts.inDur ?? 0.62;
    const outDur = opts.outDur ?? 0.52;
    const yIn = opts.yIn ?? 24;
    const yOut = opts.yOut ?? -16;
    const sIn = opts.sIn ?? (this.exportMode ? 0.974 : 1);
    const sOut = opts.sOut ?? (this.exportMode ? 1.022 : 1);

    const uIn = inAt == null ? 1 : P(lt, inAt, inDur, easeOutQuint);
    const opIn = inAt == null ? 1 : P(lt, inAt, inDur * 0.75, easeOutQuart);
    const uOut = outAt == null ? 0 : P(lt, outAt, outDur, easeInOutQuart);

    const op = clamp(opIn * (1 - uOut));
    const ty = this.reducedMotion ? 0 : lerp(yIn, 0, uIn) + lerp(0, yOut, uOut);
    const sc = this.reducedMotion ? 1 : lerp(sIn, 1, uIn) * lerp(1, sOut, uOut);

    this.setOp(el, op);
    this.setVis(el, op > 0.002 ? 'visible' : 'hidden');
    if (sc !== 1) {
      this.setTf(el, `translate3d(0, ${ty.toFixed(3)}px, 0) scale(${sc.toFixed(4)})`);
    } else {
      this.setTf(el, `translate3d(0, ${ty.toFixed(3)}px, 0)`);
    }
    return op;
  }

  private cancelPrewarm() {
    if (!this.prewarmHandle) return;
    if (this.prewarmIsIdle && typeof cancelIdleCallback === 'function') {
      cancelIdleCallback(this.prewarmHandle);
    } else {
      clearTimeout(this.prewarmHandle);
    }
    this.prewarmHandle = 0;
    this.prewarmIsIdle = false;
  }

  private ensureBuilt(b: BuiltScene): SceneUpdate {
    if (b.update) return b.update;
    const builder = this.film?.scenes[b.meta.id];
    b.update = builder ? builder(b.camEl, b.meta, this.api) : () => {};
    return b.update;
  }

  private disposeStage() {
    if (this.stage) {
      this.stage.dispose();
      this.stage = null;
    }
    if (this.stageLayer) {
      this.stageLayer.remove();
      this.stageLayer = null;
    }
    this.root.classList.remove('is-canvas');
  }

  private schedulePrewarm() {
    if (this.exportMode || this.prewarmHandle || this.stage) return;
    const nextUnbuilt = this.built.find((b) => !b.update);
    if (!nextUnbuilt) return;
    const run = () => {
      this.prewarmHandle = 0;
      this.prewarmIsIdle = false;
      const target = this.built.find((b) => !b.update);
      if (!target || !this.film) return;
      this.ensureBuilt(target);
      this.schedulePrewarm();
    };
    if (typeof requestIdleCallback === 'function') {
      this.prewarmIsIdle = true;
      this.prewarmHandle = requestIdleCallback(run);
    } else {
      this.prewarmIsIdle = false;
      this.prewarmHandle = window.setTimeout(run, 150);
    }
  }

  load(
    film: FilmModule,
    initialTime = film.previewTime,
    options: { showPoster?: boolean; motionT?: number; transitionDur?: number } = {},
  ) {
    this.cancelPrewarm();
    const canSwap = Boolean(!this.exportMode && this.stage?.swapSculpture && this.stageLayer && film.createSculpture);
    if (!canSwap) {
      this.disposeStage();
    }
    this.film = film;
    this.theme = activeTheme();
    this.palette = this.readComputedPalette(this.theme);
    this.root.classList.toggle('is-blueprint', film.blueprint);

    if (canSwap) {
      for (const b of this.built) b.layer.remove();
      this.posterLayer?.remove();
    } else {
      this.stageEl.innerHTML = '';
    }
    this.posterLayer = null;
    this.showingPoster = false;

    this.opCache = new WeakMap();
    this.tfCache = new WeakMap();
    this.visCache = new WeakMap();
    this.textCache = new WeakMap();
    this.classCache = new WeakMap();
    this.attrCache = new WeakMap();
    this.styleCache = new WeakMap();
    this.circleCache = new WeakMap();

    if (!canSwap && film.createStage) {
      const layer = document.createElement('div');
      layer.className = 'st-canvas-layer';
      this.stageEl.appendChild(layer);
      const ctrl = film.createStage(layer, { theme: this.theme, exportMode: this.exportMode });
      if (ctrl) {
        this.stage = ctrl;
        this.stageLayer = layer;
        this.root.classList.add('is-canvas');
        ctrl.setReducedMotion(this.reducedMotion);
        ctrl.setViewScale(this.viewScale);
      } else {
        layer.remove();
      }
    }

    this.built = film.timeline.scenes.map((meta) => {
      const layer = document.createElement('div');
      layer.className = 'st-scene-layer';
      layer.dataset.scene = meta.id;
      const camEl = document.createElement('div');
      camEl.className = 'st-scene-cam';
      layer.appendChild(camEl);
      this.stageEl.appendChild(layer);
      return { meta, layer, camEl, update: null, visible: false };
    });

    const showPoster = Boolean(!this.exportMode && options.showPoster && (film.poster || this.stage));
    const motionT = options.motionT ?? initialTime;
    const transitionDur = this.reducedMotion ? 0 : options.transitionDur ?? 0.62;

    if (showPoster) {
      const layer = document.createElement('div');
      layer.className = 'st-scene-layer is-active';
      layer.dataset.scene = 'poster';
      const camEl = document.createElement('div');
      camEl.className = 'st-scene-cam';
      layer.appendChild(camEl);
      this.stageEl.appendChild(layer);
      if (canSwap && this.stage?.swapSculpture && film.createSculpture) {
        this.stage.swapSculpture(film.createSculpture({ theme: this.theme, exportMode: false }), {
          showPoster: true,
          t: initialTime,
          motionT,
          transitionDur,
        });
      } else if (this.stage) {
        this.stage.renderPoster(motionT);
      } else if (film.poster) {
        film.poster(camEl, this.api);
      }
      this.setOp(layer, 1);
      this.setTf(layer, 'translate3d(0, 0, 0)');
      this.posterLayer = layer;
      this.showingPoster = true;
      this.lastT = initialTime;
      this.lastMotionT = motionT;
    } else if (canSwap && this.stage?.swapSculpture && film.createSculpture) {
      const t = clamp(initialTime, 0, film.timeline.totalDuration);
      this.stage.swapSculpture(film.createSculpture({ theme: this.theme, exportMode: false }), {
        showPoster: false,
        t,
        motionT,
        transitionDur: this.reducedMotion ? 0 : options.transitionDur ?? 0.4,
      });
      this.syncCanvasSceneLayer(t);
      this.lastT = t;
      this.lastMotionT = motionT;
    } else {
      // Build only the initial active scene synchronously so film switching stays under 16ms;
      // remaining scenes pre-warm one-by-one during idle time (or right before they enter).
      this.renderAt(initialTime, motionT);
    }
    this.schedulePrewarm();
  }

  private syncCanvasSceneLayer(t: number) {
    const activeMeta = this.sceneAt(t);
    for (let i = 0; i < this.built.length; i++) {
      const b = this.built[i];
      const isCurrent = activeMeta ? b.meta.id === activeMeta.id : i === 0;
      if (isCurrent && !b.visible) {
        b.layer.classList.add('is-active');
        this.setOp(b.layer, 1);
        b.visible = true;
      } else if (!isCurrent && b.visible) {
        b.layer.classList.remove('is-active');
        this.setOp(b.layer, 0);
        b.visible = false;
      }
    }
  }

  hasCanvasStage(): boolean {
    return Boolean(this.stage);
  }

  isTransitioning(): boolean {
    return Boolean(this.stage?.isTransitioning?.());
  }

  /** Smoothly launches playback from the live idle poster into `t` with a quick geometric settle. */
  launchFromPoster(rawT: number, rawMotionT?: number, transitionDur = 0.38) {
    const film = this.film;
    if (!film) return;
    if (!this.showingPoster || !this.stage?.launchFromPoster || this.exportMode) {
      this.renderAt(rawT, rawMotionT);
      return;
    }
    if (this.posterLayer) {
      this.posterLayer.classList.remove('is-active');
      this.setOp(this.posterLayer, 0);
    }
    this.showingPoster = false;
    const t = clamp(rawT, 0, film.timeline.totalDuration);
    const motionT = rawMotionT ?? t;
    this.lastT = t;
    this.lastMotionT = motionT;
    this.stage.launchFromPoster(t, motionT, this.reducedMotion ? 0 : transitionDur);
    this.syncCanvasSceneLayer(t);
  }

  /** Smoothly morphs the live canvas from the current frame to a new timestamp `rawT`. */
  seekSmooth(rawT: number, rawMotionT?: number, transitionDur = 0.36) {
    const film = this.film;
    if (!film) return;
    if (!this.stage?.seekTo || this.exportMode) {
      this.renderAt(rawT, rawMotionT);
      return;
    }
    if (this.showingPoster && this.posterLayer) {
      this.posterLayer.classList.remove('is-active');
      this.setOp(this.posterLayer, 0);
      this.showingPoster = false;
    }
    const t = clamp(rawT, 0, film.timeline.totalDuration);
    const motionT = rawMotionT ?? t;
    this.lastT = t;
    this.lastMotionT = motionT;
    this.stage.seekTo(t, motionT, this.reducedMotion ? 0 : transitionDur);
    this.syncCanvasSceneLayer(t);
  }

  cancelTransition() {
    this.stage?.cancelTransition?.();
  }

  clearLaunchContinuity() {
    this.stage?.clearLaunchContinuity?.();
  }

  destroy() {
    this.cancelPrewarm();
    this.disposeStage();
  }

  /** Resolves when the active film's canvas stage, if any, has its typefaces and draws final frames. */
  whenReady(): Promise<void> {
    return this.stage ? this.stage.ready : Promise.resolve();
  }

  /** Idle frame before playback: keeps a canvas poster breathing, or animates the preview scene. */
  renderIdle(motionT: number) {
    const film = this.film;
    if (!film) return;
    if (this.showingPoster) {
      if (this.stage) this.stage.renderPoster(motionT);
      this.lastMotionT = motionT;
      return;
    }
    this.renderAt(film.previewTime, motionT);
  }

  /** Streams pointer position over the idle hero stage so idle particles can respond to the mouse. */
  /** Sets the home page's explorer state over the idle poster (see StageCanvasController.setJourney). */
  setJourney(target: number, scale: number) {
    if (this.exportMode) return;
    this.stage?.setJourney?.(target, scale);
  }

  setJourneyExtension(k: number | null) {
    this.stage?.setJourneyExtension?.(k);
  }

  setIdlePointer(pt: { x: number; y: number } | null) {
    if (!this.showingPoster || this.exportMode) {
      this.stage?.setPointer?.(null);
      return;
    }
    this.stage?.setPointer?.(pt);
  }

  setTheme(mode: ThemeMode) {
    if (this.theme === mode) return;
    this.theme = mode;
    this.palette = this.readComputedPalette(mode);
    if (this.stage) {
      this.stage.setTheme(mode);
      return;
    }
    if (this.film && !this.showingPoster) this.renderAt(this.lastT, this.lastMotionT);
  }

  setReducedMotion(reduced: boolean) {
    if (this.reducedMotion === reduced) return;
    this.reducedMotion = reduced;
    if (this.stage) {
      this.stage.setReducedMotion(reduced);
      return;
    }
    if (this.film && !this.showingPoster) this.renderAt(this.lastT, this.lastMotionT);
  }

  setScale(scale: number) {
    const safe = Number.isFinite(scale) && scale > 0 ? scale : 1;
    this.setTf(this.root, `scale(${safe.toFixed(6)})`);
    this.viewScale = safe;
    this.stage?.setViewScale(safe);
  }

  currentFilm(): FilmModule | null {
    return this.film;
  }

  sceneAt(t: number): SceneMeta | null {
    if (!this.film) return null;
    const scenes = this.film.timeline.scenes;
    for (let i = scenes.length - 1; i >= 0; i--) {
      if (t >= scenes[i].start) return scenes[i];
    }
    return scenes[0] ?? null;
  }

  renderAt(rawT: number, rawMotionT?: number) {
    const film = this.film;
    if (!film) return;
    if (this.showingPoster && this.posterLayer) {
      this.posterLayer.classList.remove('is-active');
      this.setOp(this.posterLayer, 0);
      this.showingPoster = false;
    }
    const t = clamp(rawT, 0, film.timeline.totalDuration);
    const motionT = rawMotionT ?? t;
    this.lastT = t;
    this.lastMotionT = motionT;

    // Export-only burned-in subtitle bar (for offline MP4 renders)
    if (this.exportMode) {
      const cue = this.showExportSubs ? activeSubtitleAt(film.subtitles, t) : null;
      if (cue) {
        this.setText(this.exportSubEl, cue.text);
        const fIn = P(t, cue.start, 0.085, easeOutQuart);
        const fOut = 1 - P(t, cue.end - 0.085, 0.085, easeInOutQuart);
        this.setOp(this.exportSubEl, clamp(fIn * fOut));
      } else {
        this.setOp(this.exportSubEl, 0);
      }
    }

    if (this.stage) {
      this.stage.renderAt(t, motionT);
      this.syncCanvasSceneLayer(t);
      return;
    }

    const XF = film.xfade;
    const preIn = XF * 0.34;
    const postOut = XF * 0.30;

    for (let i = 0; i < this.built.length; i++) {
      const b = this.built[i];
      const { start, end } = b.meta;

      const uIn = i === 0 ? 1 : P(t, start - preIn, XF, easeOutQuint);
      const opIn = i === 0 ? 1 : P(t, start - preIn, XF * 0.72, easeOutQuart);
      const uOut = i === this.built.length - 1 ? 0 : P(t, end - XF * 0.68, XF, easeInOutQuart);
      const alpha = clamp(opIn * (1 - uOut));

      const vis = alpha > 0.001 && t >= start - preIn - 0.05 && t <= end + postOut + 0.08;
      if (vis) {
        const update = this.ensureBuilt(b);
        if (!b.visible) {
          b.layer.classList.add('is-active');
          b.visible = true;
        }
        this.setOp(b.layer, alpha);

        if (this.reducedMotion) {
          this.setTf(b.layer, 'translate3d(0, 0, 0)');
        } else if (this.exportMode) {
          const ty = (i === 0 ? 0 : lerp(24, 0, uIn)) + lerp(0, -18, uOut);
          const sc = (i === 0 ? 1 : lerp(0.968, 1.0, uIn)) * lerp(1.0, 1.028, uOut);
          this.setTf(b.layer, `translate3d(0, ${ty.toFixed(3)}px, 0) scale(${sc.toFixed(4)})`);
        } else {
          // Pure GPU translate crossfade without scale so live text and 1px borders never pixel-snap.
          const ty = (i === 0 ? 0 : lerp(18, 0, uIn)) + lerp(0, -14, uOut);
          this.setTf(b.layer, Math.abs(ty) < 0.01 ? 'translate3d(0, 0, 0)' : `translate3d(0, ${ty.toFixed(3)}px, 0)`);
        }

        this.currentCam = { x: 960, y: 540, z: 1 };
        update(t - start, t, motionT - start);
        if (this.exportMode && !this.reducedMotion) {
          const tx = (960 - this.currentCam.x) * this.currentCam.z;
          const cty = (540 - this.currentCam.y) * this.currentCam.z;
          this.setTf(b.camEl, `translate3d(${tx.toFixed(3)}px, ${cty.toFixed(3)}px, 0) scale(${this.currentCam.z.toFixed(4)})`);
        } else {
          // Keep live DOM scenes un-zoomed so continuous slow Ken-Burns scale never snaps typography by 1px.
          this.setTf(b.camEl, 'none');
        }
      } else if (b.visible) {
        b.layer.classList.remove('is-active');
        this.setOp(b.layer, 0);
        b.visible = false;
      }
    }
  }
}
