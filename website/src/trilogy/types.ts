export type FilmId = 'overview' | 'architecture';

export type ExportFilmId = FilmId | 'announcement';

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

export interface StageCanvasOptions {
  theme: ThemeMode;
  exportMode: boolean;
}

/** Smoothed pointer state over the idle poster, in logical 1920 x 1080 stage coordinates. */
export interface StagePointer {
  x: number;
  y: number;
  /** Pointer velocity in logical stage pixels per second. */
  vx: number;
  vy: number;
  /** Smooth 0..1 presence envelope (0 when pointer is away or playback is running). */
  presence: number;
}

/** A film drawn as one continuous picture on a transparent canvas, as a pure function of time. */
export interface StageCanvasController {
  /** Resolves once the typefaces the stage draws with are loaded; frames drawn after it are final. */
  readonly ready: Promise<void>;
  renderAt(t: number, motionT?: number): void;
  /** The idle hero frame shown before playback; motionT keeps it breathing. */
  renderPoster(motionT: number): void;
  /** Updates pointer coordinates over the idle poster (ignored during playback/export). */
  setPointer?(pt: { x: number; y: number } | null): void;
  /** Smoothly morphs to a new sculpture film on the same persistent canvas. */
  swapSculpture?(
    next: import('./sculpture/stage').SculptureFilm,
    opts: { showPoster: boolean; t: number; motionT: number; transitionDur: number },
  ): void;
  /** Smoothly animates from the live idle poster into playback at `t`. */
  launchFromPoster?(t: number, motionT: number, transitionDur: number): void;
  /** Smoothly morphs hero geometry and chrome from the current frame to a new timestamp `t`. */
  seekTo?(t: number, motionT: number, transitionDur: number): void;
  /** Cancels an active transition (e.g., switching from click-morph into live drag-scrubbing). */
  cancelTransition?(): void;
  /** Clears poster-launch opening continuity when seeking directly. */
  clearLaunchContinuity?(): void;
  /** True while a tab-switch, play-launch, or seek-morph animation is in progress. */
  isTransitioning?(): boolean;
  setTheme(mode: ThemeMode): void;
  setReducedMotion(reduced: boolean): void;
  /** On-screen size of the 1920 x 1080 stage, as a fraction of it, so the canvas matches real pixels. */
  setViewScale(scale: number): void;
  /**
   * The home page's explorer over the idle poster: 0 is the poster, 1..7 the state beside each card. A new
   * target morphs from what is on screen. scale is the stage's on-screen size, for line and type sizes.
   */
  setJourney?(target: number, scale: number): void;
  /** Holds one example extension's act in the extensions state, or lets each act in turn (null). */
  setJourneyExtension?(k: number | null): void;
  dispose(): void;
}

export interface FilmModule {
  id: ExportFilmId;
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
  /** Optional continuous canvas stage; when the browser supports it, it draws the whole film instead of the scenes. */
  createStage?: (container: HTMLElement, options: StageCanvasOptions) => StageCanvasController | null;
  /** Optional sculpture instance factory enabling seamless single-canvas morphing across films. */
  createSculpture?: (options: StageCanvasOptions) => import('./sculpture/stage').SculptureFilm;
  scenes: Record<string, SceneBuilder>;
}
