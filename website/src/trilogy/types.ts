export type FilmId = 'teaser' | 'overview' | 'architecture';

export type ThemeMode = 'light' | 'dark';

export interface SceneLine {
  index: number;
  text: string;
  start: number;
  end: number;
  localStart: number;
  localEnd: number;
  duration: number;
}

export interface SceneMeta {
  index: number;
  id: string;
  title: string;
  start: number;
  end: number;
  duration: number;
  lines: SceneLine[];
}

export interface TimelineData {
  title: string;
  scenes: SceneMeta[];
  totalDuration: number;
  audioDuration: number;
}

export interface SubtitleCue {
  index: number;
  start: number;
  end: number;
  text: string;
}

export interface CameraKeyframe {
  t: number;
  x: number;
  y: number;
  z: number;
}

export interface RevealOptions {
  dur?: number;
  x?: number;
  y?: number;
  scale?: number;
  maxOp?: number;
}

export interface BeatOptions {
  inDur?: number;
  outDur?: number;
  yIn?: number;
  yOut?: number;
  sIn?: number;
  sOut?: number;
}

export type ThemeColorToken =
  | 'accent'
  | 'accentHi'
  | 'ok'
  | 'okBright'
  | 'bad'
  | 'info'
  | 'infoBright'
  | 'violet'
  | 'line'
  | 'wire'
  | 'ink'
  | 'muted';

export interface StageEngineApi {
  clamp(v: number, a?: number, b?: number): number;
  lerp(a: number, b: number, u: number): number;
  inv(t: number, a: number, b: number): number;
  P(t: number, s: number, d: number, fn?: (x: number) => number): number;
  W(t: number, iS: number, iD: number, oS?: number | null, oD?: number): number;
  pulse(t: number, center: number, hw: number): number;
  lerpToken(a: ThemeColorToken, b: ThemeColorToken, u: number): string;
  tokenHex(name: ThemeColorToken): string;
  easeOutCubic(x: number): number;
  easeInCubic(x: number): number;
  easeInOutCubic(x: number): number;
  easeOutQuart(x: number): number;
  easeInOutQuart(x: number): number;
  easeOutQuint(x: number): number;
  easeInOutQuint(x: number): number;
  easeOutExpo(x: number): number;
  easeInOutSine(x: number): number;
  spring(x: number, damp?: number, freq?: number): number;
  evalCamera(t: number, keys: readonly CameraKeyframe[]): { x: number; y: number; z: number };
  setCamera(x: number, y: number, z: number): void;
  setOp(el: Element | null, v: number): void;
  setTf(el: HTMLElement | SVGElement | null, s: string): void;
  setAttr(el: Element | null, k: string, v: string): void;
  setStrokeDraw(el: Element | null, len: number, u: number): void;
  setText(el: Element | null, text: string): void;
  setClass(el: Element | null, className: string): void;
  setStyle(el: HTMLElement | null, prop: 'width' | 'borderColor' | 'background' | 'color', val: string): void;
  reveal(el: HTMLElement | SVGElement | null, lt: number, at: number, opts?: RevealOptions): number;
  beat(el: HTMLElement | SVGElement | null, lt: number, inAt: number | null, outAt: number | null, opts?: BeatOptions): number;
  svgIcon(name: string, size?: number, color?: string, sw?: number): string;
  SILO_MARK(size?: number, ids?: readonly string[]): string;
}

/** Update callback invoked at each frame. `motionT` continues advancing during idle ambient preview. */
export type SceneUpdate = (localTime: number, globalTime: number, motionTime: number) => void;

export type SceneBuilder = (root: HTMLElement, meta: SceneMeta, E: StageEngineApi) => SceneUpdate;

export interface FilmModule {
  id: FilmId;
  timeline: TimelineData;
  subtitles: SubtitleCue[];
  blueprint: boolean;
  xfade: number;
  /** Timestamp shown as the live idle hero frame before playback starts (when no dedicated poster is provided). */
  previewTime: number;
  /** True only when the preview frame has continuous ambient motion (avoids pointless idle rAF loops). */
  idleAnimated: boolean;
  /** Optional dedicated idle hero poster shown before playback starts (omitted in offline video exports). */
  poster?: (root: HTMLElement, E: StageEngineApi) => void;
  scenes: Record<string, SceneBuilder>;
}
