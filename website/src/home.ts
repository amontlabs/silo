// Home page live walkthrough stage: native vector canvas scenes synced to stereo audio.
// Supports `?watch=architecture` (and `?watch=overview`) for direct sharing.

import './trilogy/trilogy.css';
import { PlaybackClock } from './trilogy/clock';
import { TrilogyEngine, activeSubtitleAt, activeTheme } from './trilogy/engine';
import { FILM_MODULES, FILM_ORDER, FILMS, type FilmCatalogEntry } from './trilogy/registry';
import { extensionActAt } from './trilogy/sculpture/journey';
import type { FilmId, FilmModule } from './trilogy/types';

export type VideoId = FilmId;
export type VideoEntry = FilmCatalogEntry;
export const VIDEOS = FILMS;
export const VIDEO_ORDER = FILM_ORDER;

const SPEEDS = [1, 1.25, 1.5, 2] as const;
const STORAGE_SPEED = 'silo-trilogy-speed';
const STORAGE_CC = 'silo-trilogy-cc';

type FullscreenDocument = Document & {
  webkitFullscreenEnabled?: boolean;
  webkitFullscreenElement?: Element | null;
  webkitExitFullscreen?: () => Promise<void> | void;
};
type FullscreenElement = HTMLElement & {
  webkitRequestFullscreen?: () => Promise<void> | void;
};

export function videoFromQuery(search: string): FilmId {
  const param = new URLSearchParams(search).get('watch');
  return param === 'architecture' ? 'architecture' : 'overview';
}

export function formatClock(seconds: number): string {
  const clamped = Math.max(0, Math.floor(Number.isFinite(seconds) ? seconds : 0));
  const mins = Math.floor(clamped / 60);
  const secs = clamped % 60;
  return `${mins}:${secs < 10 ? '0' : ''}${secs}`;
}

function readStoredString(key: string): string | null {
  try {
    return window.localStorage.getItem(key);
  } catch {
    return null;
  }
}

function writeStoredString(key: string, value: string): void {
  try {
    window.localStorage.setItem(key, value);
  } catch {
    /* Storage is optional in private or restricted environments. */
  }
}

export interface StageController {
  select(id: FilmId, options?: { autoplay?: boolean; syncUrl?: boolean }): void;
  play(): void;
  pause(): void;
  seek(seconds: number): void;
  active(): FilmId;
  destroy(): void;
}

export function mountStage(root: HTMLElement = document.body): StageController | null {
  const stage = root.querySelector<HTMLElement>('[data-video-stage]');
  const hero = stage?.closest<HTMLElement>('.hero') ?? null;
  const stagePanel = stage?.querySelector<HTMLElement>('.stage-frame') ?? null;
  const viewport = stage?.querySelector<HTMLElement>('[data-stage-viewport]');
  const canvasHost = stage?.querySelector<HTMLElement>('[data-stage-canvas]');
  const audio = stage?.querySelector<HTMLAudioElement>('[data-stage-audio]');
  const subtitleEl = stage?.querySelector<HTMLElement>('[data-stage-subtitle]');
  const playBtn = stage?.querySelector<HTMLButtonElement>('[data-video-play]');
  const playTitle = stage?.querySelector<HTMLElement>('[data-video-play-title]');
  const playMeta = stage?.querySelector<HTMLElement>('[data-video-play-meta]');
  const toggleBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-toggle]');
  const toggleLabel = stage?.querySelector<HTMLElement>('[data-stage-toggle-label]');
  const timeNowEl = stage?.querySelector<HTMLElement>('[data-stage-time-now]');
  const timeTotalEl = stage?.querySelector<HTMLElement>('[data-stage-time-total]');
  const chapterWrap = stage?.querySelector<HTMLElement>('[data-stage-chapter-wrap]');
  const chapterBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-chapter-btn]');
  const chapterEl = stage?.querySelector<HTMLElement>('[data-stage-chapter]');
  const chapterMenu = stage?.querySelector<HTMLElement>('[data-stage-chapter-menu]');
  const scrubEl = stage?.querySelector<HTMLElement>('[data-stage-scrub]');
  const scrubFill = stage?.querySelector<HTMLElement>('[data-stage-scrub-fill]');
  const scrubHover = stage?.querySelector<HTMLElement>('[data-stage-scrub-hover]');
  const scrubThumb = stage?.querySelector<HTMLElement>('[data-stage-scrub-thumb]');
  const scrubTicks = stage?.querySelector<HTMLElement>('[data-stage-ticks]');
  const scrubTip = stage?.querySelector<HTMLElement>('[data-stage-tip]');
  const transcriptBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-transcript-btn]');
  const transcriptEl = stage?.querySelector<HTMLElement>('[data-stage-transcript]');
  const ccBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-cc]');
  const speedBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-speed]');
  const muteBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-mute]');
  const fsBtn = stage?.querySelector<HTMLButtonElement>('[data-stage-fullscreen]');
  const endedBox = stage?.querySelector<HTMLElement>('[data-video-ended]');
  const nextBtn = stage?.querySelector<HTMLButtonElement>('[data-video-next]');
  const nextLabel = stage?.querySelector<HTMLElement>('[data-video-next-label]');
  const workshopLink = stage?.querySelector<HTMLAnchorElement>('[data-video-workshop]');
  const replayBtn = stage?.querySelector<HTMLButtonElement>('[data-video-replay]');
  const tabs = [...(stage?.querySelectorAll<HTMLButtonElement>('[data-video-tab]') ?? [])];

  if (!stage || !viewport || !canvasHost || !audio || !playBtn || !endedBox || !tabs.length) {
    return null;
  }

  const engine = new TrilogyEngine(canvasHost);
  let current: FilmId = videoFromQuery(window.location.search);
  let activeModule: FilmModule = FILM_MODULES[current];
  let initialized = false;
  let state: 'idle' | 'playing' | 'paused' | 'ended' = 'idle';

  // Restore saved CC and playback speed preferences
  const storedCc = readStoredString(STORAGE_CC);
  let captionsOn = storedCc === '0' ? false : true;
  const storedSpeed = Number(readStoredString(STORAGE_SPEED));
  let speedIndex = Math.max(0, SPEEDS.indexOf(storedSpeed as (typeof SPEEDS)[number]));
  let muted = false;

  let rafId = 0;
  let seekFlushRaf = 0;
  let pendingAudioSeek: number | null = null;
  let destroyed = false;
  let inView = true;
  // Which watched parts are on screen: the hero's stage and the explorer's cell, where the canvas may be docked.
  const visibleParts = new Set<Element>();
  const explorerCell = root.querySelector<HTMLElement>('[data-explorer-cell]');
  let docked = false;

  // Audio playback resilience state
  let buffering = false;
  let startingFromIdle = false;
  let fallbackClock = false;
  let audioUnavailable = false;

  // Monotonic jitter-free 60/120fps visual clock softly slewed to fresh audio ticks
  const clock = new PlaybackClock();
  let visualTime = 0;
  // Continuous monotonic idle clock preserved across tab switches so poster motion & pointer physics never jump.
  const idleOriginPerf = performance.now();
  const idleClock = (now = performance.now()) => 36 + (now - idleOriginPerf) / 1000;
  // Cumulative ambient time added while paused so living motion continues smoothly across pause/resume.
  let ambientOffset = 0;
  let lastAmbientPerf = Number.NaN;
  const liveMotionT = (t: number) => t + ambientOffset;

  // Cached DOM state to eliminate per-frame attribute/text churn
  let lastSubtitleText = '';
  let lastChapterIndex = -1;
  let lastChapterTitle = '';
  let lastClockText = '';
  let lastAriaNow = '';
  let lastAriaMax = '';
  let lastAriaText = '';
  let lastTranscriptIdx = -1;

  let scrubbing = false;
  let scrubDragged = false;
  let scrubDownX = 0;
  let scrubTargetT = 0;
  let scrubDisplayT = 0;
  let lastScrubPerf = Number.NaN;
  let scrubHovered = false;
  let scrubFocused = false;
  let wasPlayingBeforeScrub = false;
  let chapterMenuOpen = false;
  let transcriptOpen = false;
  let fsQuietTimer = 0;

  let chapterButtons: HTMLButtonElement[] = [];
  let transcriptLineButtons: { btn: HTMLButtonElement; start: number; end: number }[] = [];

  // Cached prefers-reduced-motion query
  const motionQuery = typeof window !== 'undefined' ? window.matchMedia?.('(prefers-reduced-motion: reduce)') ?? null : null;
  let reducedMotion = Boolean(motionQuery?.matches);
  engine.setReducedMotion(reducedMotion);

  const fsDoc = document as FullscreenDocument;
  const fsStage = stage as FullscreenElement;
  const fsSupported = Boolean(
    (fsDoc.fullscreenEnabled || fsDoc.webkitFullscreenEnabled) &&
      (fsStage.requestFullscreen || fsStage.webkitRequestFullscreen),
  );
  if (fsBtn && !fsSupported) fsBtn.hidden = true;

  const duration = () => activeModule.timeline.totalDuration;

  const syncScrubActive = () => {
    const active = scrubHovered || scrubFocused || scrubbing;
    stage.classList.toggle('is-scrub-active', active);
    if (active && scrubThumb) {
      const total = duration();
      const displayT = state === 'idle' ? 0 : Math.max(0, Math.min(total, visualTime));
      const ratio = total > 0 ? displayT / total : 0;
      scrubThumb.style.left = `${(ratio * 100).toFixed(3)}%`;
    }
  };

  const setBuffering = (next: boolean) => {
    if (buffering === next) return;
    buffering = next;
    stage.classList.toggle('is-buffering', next);
  };

  const syncCcUi = () => {
    if (!ccBtn) return;
    ccBtn.setAttribute('aria-pressed', String(captionsOn));
    ccBtn.classList.toggle('is-on', captionsOn);
  };

  const syncSpeedUi = () => {
    const rate = SPEEDS[speedIndex];
    audio.defaultPlaybackRate = rate;
    audio.playbackRate = rate;
    if (speedBtn) {
      speedBtn.textContent = `${rate}x`;
      speedBtn.setAttribute('aria-label', `Playback speed ${rate}x`);
    }
  };

  const syncMuteUi = () => {
    if (!muteBtn) return;
    if (audioUnavailable) {
      muteBtn.disabled = true;
      muteBtn.classList.add('is-muted');
      muteBtn.setAttribute('aria-pressed', 'true');
      muteBtn.title = 'Audio unavailable (showing subtitles)';
      return;
    }
    muteBtn.disabled = false;
    muteBtn.setAttribute('aria-pressed', String(muted));
    muteBtn.classList.toggle('is-muted', muted);
    muteBtn.title = muted ? 'Unmute (M)' : 'Mute (M)';
  };

  const enterFallbackClock = (permanentError: boolean) => {
    fallbackClock = true;
    startingFromIdle = false;
    setBuffering(false);
    if (permanentError) audioUnavailable = true;
    captionsOn = true;
    syncCcUi();
    syncMuteUi();
    syncAnchor(visualTime);
    updateSubtitle(visualTime);
  };

  // The canvas lives in the hero's viewport, or docked in the explorer's cell: it takes the size of where it is.
  const updateScale = () => {
    const width = canvasHost.clientWidth || viewport.clientWidth;
    if (width > 0) engine.setScale(width / 1920);
  };
  /** Set once the explorer is wired: keeps where the canvas is and what it shows in step with playback. */
  let afterStateChange: () => void = () => {};

  const hideSubtitle = () => {
    if (!subtitleEl) return;
    if (lastSubtitleText !== '') {
      lastSubtitleText = '';
      subtitleEl.textContent = '';
    }
    subtitleEl.classList.remove('is-visible');
  };

  const clearFsQuiet = () => {
    if (fsQuietTimer) {
      window.clearTimeout(fsQuietTimer);
      fsQuietTimer = 0;
    }
    stage.classList.remove('is-fs-quiet');
  };

  const scheduleFsQuiet = () => {
    clearFsQuiet();
    const isFs = stage.classList.contains('is-fullscreen');
    if (!isFs || state !== 'playing' || scrubbing || chapterMenuOpen) return;
    fsQuietTimer = window.setTimeout(() => {
      if (
        !destroyed &&
        stage.classList.contains('is-fullscreen') &&
        state === 'playing' &&
        !scrubbing &&
        !chapterMenuOpen &&
        !stage.querySelector('[data-stage-controls]')?.contains(document.activeElement)
      ) {
        stage.classList.add('is-fs-quiet');
      }
    }, 2500);
  };

  const closeChapterMenu = (returnFocus = false) => {
    if (!chapterMenuOpen) return;
    chapterMenuOpen = false;
    if (chapterMenu) chapterMenu.hidden = true;
    if (chapterBtn) {
      chapterBtn.setAttribute('aria-expanded', 'false');
      if (returnFocus) chapterBtn.focus();
    }
    scheduleFsQuiet();
  };

  const openChapterMenu = () => {
    if (!chapterMenu || !chapterBtn || !chapterButtons.length) return;
    chapterMenuOpen = true;
    chapterMenu.hidden = false;
    chapterBtn.setAttribute('aria-expanded', 'true');
    clearFsQuiet();
    const active = chapterButtons[Math.max(0, lastChapterIndex)] ?? chapterButtons[0];
    active?.focus();
  };

  const setState = (next: 'idle' | 'playing' | 'paused' | 'ended') => {
    const focusInsideStage = stage.contains(document.activeElement);
    state = next;
    queueMicrotask(() => afterStateChange());
    stage.classList.toggle('is-idle', next === 'idle');
    stage.classList.toggle('is-playing', next === 'playing');
    stage.classList.toggle('is-paused', next === 'paused');
    stage.classList.toggle('is-ended', next === 'ended');
    hero?.classList.toggle('is-playing', next === 'playing');
    endedBox.hidden = next !== 'ended';
    if (toggleBtn) {
      toggleBtn.setAttribute('aria-label', next === 'playing' ? 'Pause' : 'Play');
      toggleBtn.title = next === 'playing' ? 'Pause (Space)' : 'Play (Space)';
    }
    if (toggleLabel) {
      toggleLabel.textContent = next === 'playing' ? 'Pause' : 'Play';
    }
    if (next !== 'playing') {
      setBuffering(false);
      startingFromIdle = false;
      clearFsQuiet();
    } else {
      scheduleFsQuiet();
    }
    if (next !== 'idle') {
      engine.setIdlePointer(null);
    }
    if (next === 'idle' || next === 'ended') {
      hideSubtitle();
      closeChapterMenu();
    }
    if (next === 'ended' && focusInsideStage) {
      const target = nextBtn && !nextBtn.hidden ? nextBtn : workshopLink;
      target?.focus();
    }
  };

  const updateSubtitle = (t: number) => {
    if (!subtitleEl) return;
    if (!captionsOn || state === 'idle' || state === 'ended' || startingFromIdle) {
      hideSubtitle();
      return;
    }
    const cue = activeSubtitleAt(activeModule.subtitles, t);
    if (cue) {
      if (lastSubtitleText !== cue.text) {
        lastSubtitleText = cue.text;
        subtitleEl.textContent = cue.text;
      }
      subtitleEl.classList.add('is-visible');
    } else {
      subtitleEl.classList.remove('is-visible');
    }
  };

  const highlightTranscript = (t: number) => {
    if (!transcriptOpen || !transcriptLineButtons.length) return;
    let activeIdx = -1;
    if (state !== 'idle') {
      for (let i = 0; i < transcriptLineButtons.length; i++) {
        const item = transcriptLineButtons[i];
        if (t >= item.start && t <= item.end) {
          activeIdx = i;
          break;
        }
      }
    }
    if (activeIdx === lastTranscriptIdx) return;
    if (lastTranscriptIdx >= 0) transcriptLineButtons[lastTranscriptIdx]?.btn.classList.remove('is-current');
    if (activeIdx >= 0) transcriptLineButtons[activeIdx]?.btn.classList.add('is-current');
    lastTranscriptIdx = activeIdx;
  };

  const updateChrome = (t: number) => {
    const total = duration();
    const clamped = Math.max(0, Math.min(total, t));
    const displayT = state === 'idle' ? 0 : clamped;
    const ratio = total > 0 ? displayT / total : 0;

    if (scrubFill) scrubFill.style.transform = `scaleX(${ratio.toFixed(5)})`;
    // Only touch layout property `left` on the thumb while it is actually visible (hovered/focused/scrubbing).
    if (scrubThumb && (scrubHovered || scrubFocused || scrubbing)) {
      scrubThumb.style.left = `${(ratio * 100).toFixed(3)}%`;
    }

    const scene = engine.sceneAt(displayT);
    const chapter = scene?.title ?? '';
    const chapterIdx = scene?.index ?? 0;

    if (scrubEl) {
      const maxStr = String(Math.round(total));
      const nowStr = String(Math.round(displayT));
      const valueText = chapter
        ? `${formatClock(displayT)} of ${FILMS[current].duration}, ${chapter}`
        : `${formatClock(displayT)} of ${FILMS[current].duration}`;
      if (maxStr !== lastAriaMax) {
        lastAriaMax = maxStr;
        scrubEl.setAttribute('aria-valuemax', maxStr);
      }
      if (nowStr !== lastAriaNow) {
        lastAriaNow = nowStr;
        scrubEl.setAttribute('aria-valuenow', nowStr);
      }
      if (valueText !== lastAriaText) {
        lastAriaText = valueText;
        scrubEl.setAttribute('aria-valuetext', valueText);
      }
    }

    const nowText = state === 'idle' ? FILMS[current].duration : formatClock(displayT);
    const totalText = state === 'idle' ? '' : ` / ${FILMS[current].duration}`;
    const clockText = `${nowText}${totalText}`;
    if (clockText !== lastClockText) {
      lastClockText = clockText;
      if (timeNowEl) timeNowEl.textContent = nowText;
      if (timeTotalEl) timeTotalEl.textContent = totalText;
    }

    if (chapterEl && chapter !== lastChapterTitle) {
      lastChapterTitle = chapter;
      chapterEl.textContent = chapter;
    }
    if (chapterIdx !== lastChapterIndex) {
      if (lastChapterIndex >= 0) chapterButtons[lastChapterIndex]?.classList.remove('is-current');
      chapterButtons[chapterIdx]?.classList.add('is-current');
      lastChapterIndex = chapterIdx;
    }

    highlightTranscript(displayT);
  };

  const positionScrubTip = (ratio: number, t: number) => {
    if (!scrubEl || !scrubTip) return;
    const rect = scrubEl.getBoundingClientRect();
    const scene = engine.sceneAt(t);
    scrubTip.textContent = scene ? `${formatClock(t)} · ${scene.title}` : formatClock(t);
    if (rect.width <= 0) {
      scrubTip.style.left = `${(ratio * 100).toFixed(2)}%`;
      return;
    }
    const half = (scrubTip.offsetWidth || 120) / 2;
    const pad = 8;
    const rawX = ratio * rect.width;
    const minX = Math.min(rect.width / 2, half + pad);
    const maxX = Math.max(rect.width / 2, rect.width - half - pad);
    const clampedX = Math.max(minX, Math.min(maxX, rawX));
    scrubTip.style.left = `${clampedX.toFixed(1)}px`;
  };

  const renderChapterControls = (mod: FilmModule) => {
    const total = mod.timeline.totalDuration;
    if (scrubTicks) {
      scrubTicks.innerHTML = mod.timeline.scenes
        .slice(1)
        .map((s) => `<span class="stage-tick" style="left:${((s.start / total) * 100).toFixed(3)}%"></span>`)
        .join('');
    }
    chapterButtons = [];
    lastChapterIndex = -1;
    if (chapterMenu) {
      chapterMenu.replaceChildren();
      for (const s of mod.timeline.scenes) {
        const btn = document.createElement('button');
        btn.type = 'button';
        btn.className = 'stage-chapter-item';
        btn.setAttribute('role', 'menuitem');
        btn.tabIndex = -1;
        const timeSpan = document.createElement('span');
        timeSpan.className = 'stage-chapter-item-time';
        timeSpan.textContent = formatClock(s.start);
        const titleSpan = document.createElement('span');
        titleSpan.textContent = s.title;
        btn.append(timeSpan, titleSpan);
        btn.addEventListener('click', () => {
          closeChapterMenu();
          seek(s.start);
          if (state !== 'playing') play();
        });
        chapterMenu.appendChild(btn);
        chapterButtons.push(btn);
      }
    }
  };

  const renderTranscript = (mod: FilmModule) => {
    transcriptLineButtons = [];
    lastTranscriptIdx = -1;
    if (!transcriptEl) return;
    transcriptEl.replaceChildren();
    for (const scene of mod.timeline.scenes) {
      if (!scene.lines.length) continue;
      const group = document.createElement('div');
      group.className = 'stage-transcript-group';
      const heading = document.createElement('p');
      heading.className = 'stage-transcript-heading';
      heading.textContent = `${formatClock(scene.start)} · ${scene.title}`;
      group.appendChild(heading);

      for (const line of scene.lines) {
        const btn = document.createElement('button');
        btn.type = 'button';
        btn.className = 'stage-transcript-line';
        const timeSpan = document.createElement('span');
        timeSpan.className = 'stage-transcript-time';
        timeSpan.textContent = formatClock(line.start);
        const textSpan = document.createElement('span');
        textSpan.textContent = line.text;
        btn.append(timeSpan, textSpan);
        btn.addEventListener('click', () => {
          seek(line.start);
          if (state !== 'playing') play();
        });
        group.appendChild(btn);
        transcriptLineButtons.push({ btn, start: line.start, end: line.end });
      }
      transcriptEl.appendChild(group);
    }
  };

  const syncQuery = (id: FilmId) => {
    try {
      const url = new URL(window.location.href);
      if (id === 'overview') url.searchParams.delete('watch');
      else url.searchParams.set('watch', id);
      window.history.replaceState(null, '', url.pathname + url.search + url.hash);
    } catch {
      /* History updates are optional in restricted environments. */
    }
  };

  const syncAnchor = (t: number) => {
    visualTime = t;
    clock.reset(t);
  };

  const stopLoop = () => {
    lastAmbientPerf = Number.NaN;
    if (rafId) {
      cancelAnimationFrame(rafId);
      rafId = 0;
    }
  };

  const canAnimateAmbient = () => !reducedMotion && inView && !document.hidden;

  const finishPlayback = () => {
    stopLoop();
    const total = duration();
    syncAnchor(total);
    engine.renderAt(total, liveMotionT(total));
    setState('ended');
    updateChrome(total);
  };

  const tick = (now: number) => {
    rafId = 0;
    if (destroyed) return;

    if (scrubbing && scrubDragged) {
      const dtSec = Number.isNaN(lastScrubPerf) ? 1 / 60 : Math.min(0.05, Math.max(0, (now - lastScrubPerf) / 1000));
      lastScrubPerf = now;
      if (reducedMotion) {
        scrubDisplayT = scrubTargetT;
      } else {
        const k = 1 - Math.exp(-dtSec * 22);
        scrubDisplayT += (scrubTargetT - scrubDisplayT) * k;
        if (Math.abs(scrubTargetT - scrubDisplayT) < 0.004) scrubDisplayT = scrubTargetT;
      }
      engine.renderAt(scrubDisplayT, liveMotionT(scrubDisplayT));
      rafId = requestAnimationFrame(tick);
      return;
    }

    if (state === 'idle') {
      lastAmbientPerf = Number.NaN;
      if (canAnimateAmbient() && (activeModule.idleAnimated || engine.isTransitioning())) {
        engine.renderIdle(idleClock(now));
        rafId = requestAnimationFrame(tick);
      }
      return;
    }

    if (state === 'paused') {
      if (canAnimateAmbient() && (engine.hasCanvasStage() || engine.isTransitioning())) {
        if (!Number.isNaN(lastAmbientPerf)) {
          const dtSec = Math.min(0.05, Math.max(0, (now - lastAmbientPerf) / 1000));
          ambientOffset += dtSec;
        }
        lastAmbientPerf = now;
        engine.renderAt(visualTime, liveMotionT(visualTime));
        rafId = requestAnimationFrame(tick);
      } else {
        lastAmbientPerf = Number.NaN;
      }
      return;
    }

    if (state === 'playing') {
      const rate = SPEEDS[speedIndex];

      if (fallbackClock) {
        lastAmbientPerf = Number.NaN;
        visualTime = clock.step(now, rate, null, true);
        if (visualTime >= duration()) {
          finishPlayback();
          return;
        }
        engine.renderAt(visualTime, liveMotionT(visualTime));
        updateChrome(visualTime);
        updateSubtitle(visualTime);
        rafId = requestAnimationFrame(tick);
        return;
      }

      const audioT = Number.isFinite(audio.currentTime) ? audio.currentTime : visualTime;
      if (startingFromIdle && audio.readyState < 2 && audioT === 0) {
        // Run the launch settle immediately and keep particles alive at t = 0 while initial audio buffers.
        if (!Number.isNaN(lastAmbientPerf)) {
          const dtSec = Math.min(0.05, Math.max(0, (now - lastAmbientPerf) / 1000));
          ambientOffset += dtSec;
        }
        lastAmbientPerf = now;
        engine.renderAt(0, liveMotionT(0));
        rafId = requestAnimationFrame(tick);
        return;
      }

      lastAmbientPerf = Number.NaN;
      if (startingFromIdle) {
        startingFromIdle = false;
        setBuffering(false);
        syncAnchor(audioT);
      }

      const audioAdvancing = !audio.paused && audio.readyState >= 2;
      visualTime = clock.step(now, rate, audioT, audioAdvancing);

      const total = duration();
      if (visualTime >= total) visualTime = total;

      engine.renderAt(visualTime, liveMotionT(visualTime));
      updateChrome(visualTime);
      updateSubtitle(visualTime);
      rafId = requestAnimationFrame(tick);
    }
  };

  const ensureLoop = () => {
    if (destroyed || rafId) return;
    if (
      state === 'playing' ||
      (scrubbing && scrubDragged) ||
      (canAnimateAmbient() &&
        ((state === 'idle' && (activeModule.idleAnimated || engine.isTransitioning())) ||
          (state === 'paused' && (engine.hasCanvasStage() || engine.isTransitioning()))))
    ) {
      rafId = requestAnimationFrame(tick);
    }
  };

  const flushAudioSeek = () => {
    seekFlushRaf = 0;
    if (pendingAudioSeek === null || fallbackClock) return;
    const target = pendingAudioSeek;
    pendingAudioSeek = null;
    try {
      audio.currentTime = target;
    } catch {
      /* Seeking before metadata is optional. */
    }
  };

  const seek = (
    seconds: number,
    { throttleAudio = false, animate = true }: { throttleAudio?: boolean; animate?: boolean } = {},
  ) => {
    const total = duration();
    const target = Math.max(0, Math.min(total, seconds));
    const fromIdleOrEnded = state === 'idle' || state === 'ended';
    const shouldMorph =
      animate && !reducedMotion && engine.hasCanvasStage() && (fromIdleOrEnded || Math.abs(target - visualTime) >= 0.08);
    startingFromIdle = false;
    setBuffering(false);
    engine.clearLaunchContinuity();
    if (fromIdleOrEnded) {
      lastAmbientPerf = performance.now();
      setState('paused');
    }
    if (!fallbackClock) {
      if (throttleAudio) {
        pendingAudioSeek = target;
        if (!seekFlushRaf) seekFlushRaf = requestAnimationFrame(flushAudioSeek);
      } else {
        pendingAudioSeek = null;
        try {
          audio.currentTime = target;
        } catch {
          /* Seeking before metadata is optional. */
        }
      }
    }
    syncAnchor(target);
    if (shouldMorph) {
      engine.seekSmooth(target, liveMotionT(target), 0.36);
    } else {
      engine.renderAt(target, liveMotionT(target));
    }
    updateChrome(target);
    updateSubtitle(target);
    ensureLoop();
  };

  const play = () => {
    const fromIdle = state === 'idle';
    const fromEnded = state === 'ended';
    const fromIdleOrEnded = fromIdle || fromEnded;
    if (fromIdleOrEnded) {
      ambientOffset = 0;
      lastAmbientPerf = Number.NaN;
      if (!fallbackClock) {
        try {
          audio.currentTime = 0;
        } catch {
          /* Seeking before metadata is optional. */
        }
      }
      syncAnchor(0);
    } else {
      lastAmbientPerf = Number.NaN;
      syncAnchor(fallbackClock ? visualTime : Number.isFinite(audio.currentTime) ? audio.currentTime : visualTime);
    }

    const rate = SPEEDS[speedIndex];
    const launchDur = Math.min(0.42, 0.38 / rate);

    if (audioUnavailable) {
      enterFallbackClock(true);
      setState('playing');
      if (fromIdle) engine.launchFromPoster(0, liveMotionT(0), launchDur);
      else if (fromEnded) engine.seekSmooth(0, liveMotionT(0), 0.4);
      else engine.renderAt(visualTime, liveMotionT(visualTime));
      updateChrome(visualTime);
      updateSubtitle(visualTime);
      ensureLoop();
      return;
    }

    const needsInitialBuffer = fromIdleOrEnded && audio.readyState < 2 && !fallbackClock;
    startingFromIdle = needsInitialBuffer;
    setState('playing');
    if (fromIdle) {
      if (needsInitialBuffer) {
        setBuffering(true);
        lastAmbientPerf = performance.now();
      }
      engine.launchFromPoster(0, liveMotionT(0), launchDur);
      updateChrome(visualTime);
      updateSubtitle(visualTime);
    } else if (fromEnded) {
      if (needsInitialBuffer) {
        setBuffering(true);
        lastAmbientPerf = performance.now();
      }
      engine.seekSmooth(0, liveMotionT(0), 0.4);
      updateChrome(visualTime);
      updateSubtitle(visualTime);
    } else if (needsInitialBuffer) {
      setBuffering(true);
      lastAmbientPerf = performance.now();
    } else {
      engine.renderAt(visualTime, liveMotionT(visualTime));
      updateChrome(visualTime);
      updateSubtitle(visualTime);
    }

    const attempt = audio.play?.();
    if (attempt && typeof attempt.catch === 'function') {
      attempt.catch(() => {
        if (!destroyed && state === 'playing') {
          enterFallbackClock(false);
          engine.renderAt(visualTime, liveMotionT(visualTime));
          updateChrome(visualTime);
          updateSubtitle(visualTime);
          ensureLoop();
        }
      });
    }
    ensureLoop();
  };

  const pause = () => {
    audio.pause?.();
    if (state === 'playing') {
      const t = fallbackClock ? visualTime : Number.isFinite(audio.currentTime) ? audio.currentTime : visualTime;
      syncAnchor(t);
      lastAmbientPerf = performance.now();
      setState('paused');
      engine.renderAt(t, liveMotionT(t));
      updateChrome(t);
      updateSubtitle(t);
    }
    if (state === 'paused' && canAnimateAmbient() && (engine.hasCanvasStage() || engine.isTransitioning())) {
      ensureLoop();
    } else {
      stopLoop();
    }
  };

  const togglePlay = () => {
    if (state === 'playing') pause();
    else play();
  };

  const triggerCrossfade = () => {
    if (reducedMotion || !initialized) return;
    canvasHost.classList.add('is-fading');
    requestAnimationFrame(() => {
      if (!destroyed) canvasHost.classList.remove('is-fading');
    });
  };

  const select = (
    id: FilmId,
    { autoplay = false, syncUrl = true, force = false }: { autoplay?: boolean; syncUrl?: boolean; force?: boolean } = {},
  ) => {
    if (initialized && id === current && !autoplay && !force) return;

    const entry = FILMS[id];
    const mod = FILM_MODULES[id];
    const changed = !initialized || current !== id || audio.getAttribute('src') !== entry.audioSrc;
    current = id;
    activeModule = mod;
    stage.dataset.active = id;

    for (const tab of tabs) {
      const selected = tab.dataset.videoTab === id;
      tab.classList.toggle('is-active', selected);
      tab.setAttribute('aria-selected', String(selected));
      tab.tabIndex = selected ? 0 : -1;
    }
    stagePanel?.setAttribute('aria-labelledby', `tab-${id}`);

    playBtn.setAttribute('aria-label', `Play ${entry.title}, ${entry.durationSpoken}`);
    if (playTitle) playTitle.textContent = entry.playLabel;
    if (playMeta) playMeta.textContent = `${entry.duration} · narrated`;

    if (nextBtn && workshopLink) {
      if (entry.nextId && entry.nextLabel) {
        nextBtn.hidden = false;
        workshopLink.hidden = true;
        if (nextLabel) nextLabel.textContent = entry.nextLabel;
      } else {
        nextBtn.hidden = true;
        workshopLink.hidden = false;
      }
    }

    fallbackClock = false;
    audioUnavailable = false;
    syncMuteUi();

    const rate = SPEEDS[speedIndex];
    audio.defaultPlaybackRate = rate;
    audio.muted = muted;
    audio.preload = 'metadata';

    if (changed) {
      audio.pause?.();
      if (audio.getAttribute('src') !== entry.audioSrc) {
        audio.setAttribute('src', entry.audioSrc);
      }
      audio.playbackRate = rate;
    } else if (!autoplay) {
      audio.pause?.();
      try {
        audio.currentTime = 0;
      } catch {
        /* Seeking before metadata is optional. */
      }
    }

    if (syncUrl) syncQuery(id);

    ambientOffset = 0;
    lastAmbientPerf = Number.NaN;
    lastClockText = '';
    lastChapterTitle = '';
    lastAriaNow = '';
    lastAriaMax = '';
    lastAriaText = '';
    renderChapterControls(mod);
    renderTranscript(mod);
    if (!engine.hasCanvasStage()) triggerCrossfade();
    const showPoster = !autoplay && Boolean(mod.poster || mod.createStage);
    const loadMotionT = showPoster ? idleClock(performance.now()) : 0;
    engine.load(mod, autoplay ? 0 : mod.previewTime, {
      showPoster,
      motionT: loadMotionT,
      transitionDur: initialized ? (autoplay ? 0.42 : 0.62) : 0,
    });
    updateScale();
    initialized = true;

    if (autoplay) {
      syncAnchor(0);
      setState('idle');
      play();
    } else {
      syncAnchor(0);
      setState('idle');
      updateChrome(0);
      ensureLoop();
    }
  };

  // --- Event listeners ---

  playBtn.addEventListener('click', (event) => {
    event.stopPropagation();
    play();
  });

  toggleBtn?.addEventListener('click', () => togglePlay());

  viewport.addEventListener('click', (event) => {
    const target = event.target as HTMLElement | null;
    if (target?.closest('[data-video-ended], [data-video-play]')) return;
    togglePlay();
  });

  viewport.addEventListener('dblclick', (event) => {
    if (!fsSupported) return;
    const target = event.target as HTMLElement | null;
    if (target?.closest('[data-video-ended], [data-video-play]')) return;
    toggleFullscreen();
  });

  viewport.addEventListener('pointermove', (event) => {
    if (state !== 'idle' || reducedMotion || event.pointerType === 'touch') return;
    if (docked) {
      engine.setIdlePointer(null);
      return;
    }
    const rect = engine.root.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return;
    engine.setIdlePointer({
      x: ((event.clientX - rect.left) / rect.width) * 1920,
      y: ((event.clientY - rect.top) / rect.height) * 1080,
    });
  });

  viewport.addEventListener('pointerleave', () => {
    engine.setIdlePointer(null);
  });

  viewport.addEventListener('pointercancel', () => {
    engine.setIdlePointer(null);
  });

  audio.addEventListener('play', () => {
    if (fallbackClock) return;
    if (state !== 'playing') {
      syncAnchor(Number.isFinite(audio.currentTime) ? audio.currentTime : 0);
      setState('playing');
      ensureLoop();
    }
  });

  audio.addEventListener('playing', () => {
    if (fallbackClock) return;
    const wasStarting = startingFromIdle;
    startingFromIdle = false;
    setBuffering(false);
    const t = Number.isFinite(audio.currentTime) ? audio.currentTime : visualTime;
    if (wasStarting || Math.abs(t - visualTime) > 0.15) {
      syncAnchor(t);
    }
    if (state === 'playing') {
      engine.renderAt(visualTime, liveMotionT(visualTime));
      updateChrome(visualTime);
      updateSubtitle(visualTime);
    }
  });

  audio.addEventListener('canplay', () => {
    if (fallbackClock) return;
    setBuffering(false);
  });

  audio.addEventListener('waiting', () => {
    if (state === 'playing' && !fallbackClock) setBuffering(true);
  });

  audio.addEventListener('stalled', () => {
    if (state === 'playing' && !fallbackClock && audio.readyState < 3) setBuffering(true);
  });

  audio.addEventListener('error', () => {
    if (destroyed) return;
    if (state === 'playing') {
      enterFallbackClock(true);
      engine.renderAt(visualTime, liveMotionT(visualTime));
      updateChrome(visualTime);
      updateSubtitle(visualTime);
      ensureLoop();
    } else {
      audioUnavailable = true;
      syncMuteUi();
    }
  });

  audio.addEventListener('pause', () => {
    if (state === 'playing' && audio.paused && !scrubbing && !audio.ended && !fallbackClock) {
      syncAnchor(Number.isFinite(audio.currentTime) ? audio.currentTime : visualTime);
      lastAmbientPerf = performance.now();
      setState('paused');
      if (canAnimateAmbient() && (engine.hasCanvasStage() || engine.isTransitioning())) {
        ensureLoop();
      } else {
        stopLoop();
      }
    }
  });

  audio.addEventListener('ended', () => {
    if (fallbackClock) return;
    finishPlayback();
  });

  audio.addEventListener('seeked', () => {
    if (scrubbing || fallbackClock) return;
    const t = Number.isFinite(audio.currentTime) ? audio.currentTime : visualTime;
    syncAnchor(t);
    if (state !== 'idle') {
      engine.renderAt(t, liveMotionT(t));
      updateChrome(t);
      updateSubtitle(t);
    }
  });

  replayBtn?.addEventListener('click', () => {
    if (!fallbackClock) {
      try {
        audio.currentTime = 0;
      } catch {
        /* Ignore seek errors in non-media environments. */
      }
    }
    syncAnchor(0);
    play();
  });

  nextBtn?.addEventListener('click', () => {
    const next = FILMS[current].nextId;
    if (next) select(next, { autoplay: true });
  });

  ccBtn?.addEventListener('click', () => {
    captionsOn = !captionsOn;
    writeStoredString(STORAGE_CC, captionsOn ? '1' : '0');
    syncCcUi();
    updateSubtitle(visualTime);
  });

  speedBtn?.addEventListener('click', () => {
    speedIndex = (speedIndex + 1) % SPEEDS.length;
    const rate = SPEEDS[speedIndex];
    writeStoredString(STORAGE_SPEED, String(rate));
    syncSpeedUi();
    if (state === 'playing') {
      syncAnchor(fallbackClock ? visualTime : Number.isFinite(audio.currentTime) ? audio.currentTime : visualTime);
    }
  });

  muteBtn?.addEventListener('click', () => {
    if (audioUnavailable) return;
    muted = !muted;
    audio.muted = muted;
    syncMuteUi();
  });

  const syncFullscreen = () => {
    const fsEl = fsDoc.fullscreenElement ?? fsDoc.webkitFullscreenElement ?? null;
    const isFs = fsEl === stage;
    stage.classList.toggle('is-fullscreen', isFs);
    if (fsBtn) {
      fsBtn.setAttribute('aria-pressed', String(isFs));
      fsBtn.title = isFs ? 'Exit fullscreen (F)' : 'Fullscreen (F)';
    }
    if (isFs) scheduleFsQuiet();
    else clearFsQuiet();
    requestAnimationFrame(updateScale);
    afterStateChange();
  };

  const toggleFullscreen = () => {
    if (!fsSupported) return;
    const fsEl = fsDoc.fullscreenElement ?? fsDoc.webkitFullscreenElement ?? null;
    if (fsEl === stage) {
      const exit = fsDoc.exitFullscreen ?? fsDoc.webkitExitFullscreen;
      void Promise.resolve(exit?.call(fsDoc)).catch(() => {});
    } else {
      const enter = fsStage.requestFullscreen ?? fsStage.webkitRequestFullscreen;
      void Promise.resolve(enter?.call(fsStage)).catch(() => {});
    }
  };

  fsBtn?.addEventListener('click', toggleFullscreen);
  document.addEventListener('fullscreenchange', syncFullscreen);
  document.addEventListener('webkitfullscreenchange', syncFullscreen);

  const onFsActivity = () => {
    if (stage.classList.contains('is-fullscreen')) scheduleFsQuiet();
  };
  stage.addEventListener('pointermove', onFsActivity);
  stage.addEventListener('pointerdown', onFsActivity);

  // Chapter menu interactions
  chapterBtn?.addEventListener('click', (event) => {
    event.stopPropagation();
    if (chapterMenuOpen) closeChapterMenu();
    else openChapterMenu();
  });

  chapterMenu?.addEventListener('keydown', (event) => {
    const idx = chapterButtons.indexOf(document.activeElement as HTMLButtonElement);
    if (event.key === 'Escape') {
      event.preventDefault();
      closeChapterMenu(true);
    } else if (event.key === 'ArrowDown') {
      event.preventDefault();
      chapterButtons[(idx + 1) % chapterButtons.length]?.focus();
    } else if (event.key === 'ArrowUp') {
      event.preventDefault();
      chapterButtons[(idx - 1 + chapterButtons.length) % chapterButtons.length]?.focus();
    } else if (event.key === 'Home') {
      event.preventDefault();
      chapterButtons[0]?.focus();
    } else if (event.key === 'End') {
      event.preventDefault();
      chapterButtons[chapterButtons.length - 1]?.focus();
    }
  });

  const onDocPointerDown = (event: PointerEvent) => {
    if (chapterMenuOpen && chapterWrap && !chapterWrap.contains(event.target as Node)) {
      closeChapterMenu();
    }
  };
  document.addEventListener('pointerdown', onDocPointerDown);

  // Transcript drawer toggle
  transcriptBtn?.addEventListener('click', () => {
    if (!transcriptEl) return;
    transcriptOpen = !transcriptOpen;
    if (transcriptOpen && stagePanel && hero) {
      const currentH = stagePanel.getBoundingClientRect().height;
      if (currentH > 0) hero.style.setProperty('--stage-open-h', `${Math.round(currentH)}px`);
    }
    transcriptEl.hidden = !transcriptOpen;
    hero?.classList.toggle('is-transcript-open', transcriptOpen);
    transcriptBtn.setAttribute('aria-expanded', String(transcriptOpen));
    transcriptBtn.classList.toggle('is-on', transcriptOpen);
    if (transcriptOpen) highlightTranscript(state === 'idle' ? 0 : visualTime);
    requestAnimationFrame(updateScale);
  });

  // Interactive chapter scrubber with snap, hover preview fill, thumb & pixel-clamped tooltip
  const timeFromPointer = (clientX: number, snapToChapter = false) => {
    if (!scrubEl) return { ratio: 0, time: 0 };
    const rect = scrubEl.getBoundingClientRect();
    if (rect.width <= 0) return { ratio: 0, time: 0 };
    let ratio = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
    const total = duration();
    if (snapToChapter && total > 0) {
      const snapRatio = 6 / rect.width;
      for (const s of activeModule.timeline.scenes) {
        const sRatio = s.start / total;
        if (Math.abs(ratio - sRatio) <= snapRatio) {
          ratio = sRatio;
          break;
        }
      }
    }
    return { ratio, time: ratio * total };
  };

  const jumpChapter = (delta: -1 | 1) => {
    const scenes = activeModule.timeline.scenes;
    const t = state === 'idle' ? 0 : visualTime;
    const currentScene = engine.sceneAt(t);
    const idx = currentScene?.index ?? 0;
    let targetTime = 0;
    if (delta > 0) {
      const next = scenes[Math.min(scenes.length - 1, idx + 1)];
      targetTime = next ? next.start : duration();
    } else {
      if (currentScene && t - currentScene.start > 2) {
        targetTime = currentScene.start;
      } else {
        const prev = scenes[Math.max(0, idx - 1)];
        targetTime = prev ? prev.start : 0;
      }
    }
    seek(targetTime);
    const total = duration();
    positionScrubTip(total > 0 ? targetTime / total : 0, targetTime);
  };

  if (scrubEl) {
    scrubEl.addEventListener('pointerenter', () => {
      scrubHovered = true;
      syncScrubActive();
    });
    scrubEl.addEventListener('pointerleave', () => {
      scrubHovered = false;
      syncScrubActive();
    });
    scrubEl.addEventListener('focus', () => {
      scrubFocused = true;
      syncScrubActive();
      const t = state === 'idle' ? 0 : visualTime;
      const total = duration();
      positionScrubTip(total > 0 ? t / total : 0, t);
    });
    scrubEl.addEventListener('blur', () => {
      scrubFocused = false;
      syncScrubActive();
    });
    scrubEl.addEventListener('pointerdown', (event) => {
      scrubbing = true;
      scrubDragged = false;
      scrubDownX = event.clientX;
      scrubEl.classList.add('is-scrubbing');
      syncScrubActive();
      wasPlayingBeforeScrub = state === 'playing';
      if (wasPlayingBeforeScrub && !fallbackClock) audio.pause?.();
      scrubEl.setPointerCapture?.(event.pointerId);
      const { ratio, time } = timeFromPointer(event.clientX, true);
      scrubTargetT = time;
      scrubDisplayT = time;
      seek(time, { throttleAudio: true, animate: true });
      if (scrubHover) scrubHover.style.transform = `scaleX(${ratio.toFixed(5)})`;
      positionScrubTip(ratio, time);
    });
    scrubEl.addEventListener('pointermove', (event) => {
      const { ratio, time } = timeFromPointer(event.clientX, scrubbing);
      if (scrubHover) scrubHover.style.transform = `scaleX(${ratio.toFixed(5)})`;
      positionScrubTip(ratio, time);
      if (!scrubbing) return;
      if (!scrubDragged) {
        if (Math.abs(event.clientX - scrubDownX) <= 4) return;
        scrubDragged = true;
        scrubDisplayT = visualTime;
        lastScrubPerf = performance.now();
        engine.cancelTransition();
      }
      scrubTargetT = time;
      if (!fallbackClock) {
        pendingAudioSeek = time;
        if (!seekFlushRaf) seekFlushRaf = requestAnimationFrame(flushAudioSeek);
      }
      syncAnchor(time);
      updateChrome(time);
      updateSubtitle(time);
      ensureLoop();
    });
    const finishScrub = () => {
      if (!scrubbing) return;
      const wasDragged = scrubDragged;
      scrubbing = false;
      scrubDragged = false;
      lastScrubPerf = Number.NaN;
      scrubEl.classList.remove('is-scrubbing');
      syncScrubActive();
      if (pendingAudioSeek !== null) flushAudioSeek();
      if (wasDragged) {
        if (Math.abs(visualTime - scrubDisplayT) > 0.12 && !reducedMotion && engine.hasCanvasStage()) {
          engine.seekSmooth(visualTime, liveMotionT(visualTime), 0.16);
        } else {
          engine.renderAt(visualTime, liveMotionT(visualTime));
        }
      }
      if (wasPlayingBeforeScrub) play();
      else {
        scheduleFsQuiet();
        ensureLoop();
      }
    };
    scrubEl.addEventListener('pointerup', finishScrub);
    scrubEl.addEventListener('pointercancel', finishScrub);
    scrubEl.addEventListener('keydown', (event) => {
      const step = event.shiftKey ? 15 : 5;
      let target: number | null = null;
      if (event.key === 'ArrowRight' || event.key === 'ArrowUp') {
        target = (state === 'idle' ? 0 : visualTime) + step;
      } else if (event.key === 'ArrowLeft' || event.key === 'ArrowDown') {
        target = (state === 'idle' ? 0 : visualTime) - step;
      } else if (event.key === 'Home') {
        target = 0;
      } else if (event.key === 'End') {
        target = duration();
      } else if (event.key === 'PageUp') {
        event.preventDefault();
        jumpChapter(1);
        return;
      } else if (event.key === 'PageDown') {
        event.preventDefault();
        jumpChapter(-1);
        return;
      }
      if (target === null) return;
      event.preventDefault();
      const clamped = Math.max(0, Math.min(duration(), target));
      seek(clamped);
      const total = duration();
      positionScrubTip(total > 0 ? clamped / total : 0, clamped);
    });
  }

  const handleShortcut = (event: KeyboardEvent, target: HTMLElement | null) => {
    if (target?.closest('[role="tablist"], [role="menu"]')) return;
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    const key = event.key.toLowerCase();
    if ((key === ' ' && target?.tagName !== 'BUTTON' && target?.tagName !== 'A') || key === 'k') {
      event.preventDefault();
      togglePlay();
    } else if (key === 'm') {
      event.preventDefault();
      muteBtn?.click();
    } else if (key === 'c') {
      event.preventDefault();
      ccBtn?.click();
    } else if (key === 'f' && fsSupported) {
      event.preventDefault();
      toggleFullscreen();
    } else if (event.key === 'ArrowRight' && target !== scrubEl) {
      event.preventDefault();
      seek((state === 'idle' ? 0 : visualTime) + 5);
    } else if (event.key === 'ArrowLeft' && target !== scrubEl) {
      event.preventDefault();
      seek((state === 'idle' ? 0 : visualTime) - 5);
    }
  };

  stage.addEventListener('keydown', (event) => {
    onFsActivity();
    handleShortcut(event, event.target as HTMLElement | null);
  });

  const onDocKeyDown = (event: KeyboardEvent) => {
    if (event.defaultPrevented) return;
    if (document.activeElement !== document.body) return;
    if (!inView || (state !== 'playing' && state !== 'paused')) return;
    handleShortcut(event, null);
  };
  document.addEventListener('keydown', onDocKeyDown);

  for (const tab of tabs) {
    tab.addEventListener('click', () => {
      const id = tab.dataset.videoTab as FilmId;
      if (id in FILMS && id !== current) select(id, { autoplay: false });
    });
    tab.addEventListener('keydown', (event) => {
      const index = tabs.indexOf(tab);
      let target: number | null = null;
      if (event.key === 'ArrowRight') target = (index + 1) % tabs.length;
      else if (event.key === 'ArrowLeft') target = (index - 1 + tabs.length) % tabs.length;
      else if (event.key === 'Home') target = 0;
      else if (event.key === 'End') target = tabs.length - 1;
      if (target === null) return;
      event.preventDefault();
      const nextTab = tabs[target];
      nextTab.focus();
      const id = nextTab.dataset.videoTab as FilmId;
      if (id in FILMS && id !== current) select(id, { autoplay: false });
    });
  }

  // ---------- The explorer: the same sculpture, docked in the cell beside the cards ----------
  // The canvas element itself moves between the hero's viewport and the explorer's cell, gliding there in
  // 0.4 s. Each card asks for one exact state; the stage morphs pose to pose and then holds it. Scrolling
  // picks the card at the reading line, with hysteresis; a click picks it at once and holds the choice
  // until the reader scrolls on.
  const explorer = root.querySelector<HTMLElement>('[data-explorer]');
  const slot = root.querySelector<HTMLElement>('[data-explorer-slot]');
  const cards = [...root.querySelectorAll<HTMLElement>('[data-explorer] .card[data-step]')];
  const exampleBtns = [...root.querySelectorAll<HTMLButtonElement>('[data-ext-go]')];
  const stateLabel = root.querySelector<HTMLElement>('[data-explorer-label]');
  const prevBtn = root.querySelector<HTMLButtonElement>('[data-explorer-prev]');
  const nextStateBtn = root.querySelector<HTMLButtonElement>('[data-explorer-next]');
  const topBtn = root.querySelector<HTMLButtonElement>('[data-explorer-top]');
  const stepNames = cards.map((card) => card.querySelector('.card-tag')?.textContent?.trim() ?? '');
  let step = 1;
  let extFocus: number | null = null;
  let spyLockUntil = 0;
  let spyRaf = 0;
  let actingTimer = 0;
  let actingShown = -1;
  const pad2 = (n: number) => String(n).padStart(2, '0');
  const headerH = () => parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--header-height')) || 57;
  const wide = () => window.innerWidth >= 900;

  const pushJourney = () => {
    engine.setJourneyExtension(extFocus);
    engine.setJourney(docked && state === 'idle' ? step : 0, (canvasHost.clientWidth || viewport.clientWidth) / 1920);
    // the ambient loop paints every frame; when it is off (reduced motion, a hidden tab), paint once
    if (state === 'idle' && !rafId) engine.renderIdle(idleClock(performance.now()));
    ensureLoop();
  };

  const syncActing = () => {
    const acting = docked && step === 7 && state === 'idle' ? (extFocus ?? extensionActAt(idleClock(performance.now()))) : -1;
    if (acting === actingShown) return;
    actingShown = acting;
    exampleBtns.forEach((btn, i) => {
      btn.classList.toggle('is-acting', i === acting);
      btn.setAttribute('aria-pressed', String(i === extFocus));
    });
  };

  const syncExplorerUi = () => {
    cards.forEach((card, i) => {
      const on = i + 1 === step;
      card.classList.toggle('is-active', on);
      card.querySelector('[data-step-go]')?.setAttribute('aria-current', on ? 'step' : 'false');
    });
    if (stateLabel) stateLabel.textContent = `${pad2(step)} / ${pad2(cards.length)} · ${stepNames[step - 1] ?? ''}`;
    if (prevBtn) prevBtn.disabled = step <= 1;
    if (nextStateBtn) nextStateBtn.disabled = step >= cards.length;
    explorer?.classList.toggle('is-film', state !== 'idle');
    syncActing();
    const cycling = docked && step === 7 && extFocus === null && state === 'idle';
    if (cycling && !actingTimer) actingTimer = window.setInterval(syncActing, 200);
    else if (!cycling && actingTimer) {
      window.clearInterval(actingTimer);
      actingTimer = 0;
    }
  };

  /** Moves the canvas between the hero and the cell, gliding from where it was (FLIP). */
  const fly = (toSlot: boolean) => {
    if (!slot || docked === toSlot) return;
    const from = canvasHost.getBoundingClientRect();
    if (toSlot) slot.appendChild(canvasHost);
    else viewport.insertBefore(canvasHost, viewport.firstChild);
    docked = toSlot;
    viewport.classList.toggle('is-docked-away', toSlot);
    explorer?.classList.toggle('is-undocked', !toSlot);
    engine.setIdlePointer(null);
    updateScale();
    const to = canvasHost.getBoundingClientRect();
    if (reducedMotion || from.width <= 0 || to.width <= 0) return;
    canvasHost.style.transition = 'none';
    canvasHost.style.transformOrigin = '0 0';
    canvasHost.style.transform = `translate(${(from.left - to.left).toFixed(1)}px, ${(from.top - to.top).toFixed(1)}px) scale(${(from.width / to.width).toFixed(4)})`;
    canvasHost.classList.add('is-flying');
    viewport.classList.add('is-flight');
    void canvasHost.offsetWidth;
    canvasHost.style.transition = 'transform 0.4s cubic-bezier(0.65, 0, 0.35, 1)';
    canvasHost.style.transform = '';
    let landed = false;
    const land = () => {
      if (landed) return;
      landed = true;
      canvasHost.classList.remove('is-flying');
      viewport.classList.remove('is-flight');
      canvasHost.style.transition = '';
      canvasHost.style.transformOrigin = '';
      canvasHost.removeEventListener('transitionend', land);
    };
    canvasHost.addEventListener('transitionend', land);
    window.setTimeout(land, 520);
  };

  /** Whether the canvas belongs in the cell: idle, not fullscreen, and the explorer well into view. */
  const wantDock = () => {
    if (!explorer || !slot || state !== 'idle' || stage.classList.contains('is-fullscreen')) return false;
    const top = explorer.getBoundingClientRect().top;
    return docked ? top < window.innerHeight * 0.6 : top < window.innerHeight * 0.5;
  };

  /** Where the reading line sits: under the header on desktop, under the pinned cell on narrow windows. */
  const readingLine = () => {
    const h = headerH();
    if (wide() || !explorerCell) return h + (window.innerHeight - h) * 0.4;
    const below = Math.max(explorerCell.getBoundingClientRect().bottom, h);
    return below + (window.innerHeight - below) * 0.3;
  };

  /** The card at the reading line; the current one holds until the line is well past its edges. */
  const spyStep = () => {
    const line = readingLine();
    const rects = cards.map((card) => card.getBoundingClientRect());
    const cur = rects[step - 1];
    if (cur && line >= cur.top - 24 && line <= cur.bottom + 24) return step;
    let k = 1;
    rects.forEach((r, i) => {
      if (r.top <= line) k = i + 1;
    });
    return k;
  };

  const spy = () => {
    spyRaf = 0;
    if (destroyed) return;
    // a film that has ended gives the canvas back once the reader is in the explorer
    if (state === 'ended' && explorer && explorer.getBoundingClientRect().top < window.innerHeight * 0.5) {
      select(current, { autoplay: false, force: true });
    }
    const dock = wantDock();
    if (dock && performance.now() >= spyLockUntil) {
      const k = spyStep();
      if (k !== step) {
        step = k;
        extFocus = null;
      }
    }
    if (dock !== docked) fly(dock);
    syncExplorerUi();
    pushJourney();
  };
  const wakeSpy = () => {
    if (!spyRaf && !destroyed) spyRaf = requestAnimationFrame(spy);
  };
  afterStateChange = () => {
    if (!destroyed) spy();
  };
  // The reader scrolling on releases a choice made by a click.
  const releaseSpy = () => {
    spyLockUntil = 0;
  };

  /** Shows state k at once (and one example extension), scrolling only when the card or the cell is out of sight. */
  const choose = (k: number, ext: number | null = null) => {
    if (!cards.length) return;
    step = Math.max(1, Math.min(cards.length, k));
    extFocus = ext;
    spyLockUntil = performance.now() + 700;
    if (state !== 'idle') select(current, { autoplay: false, force: true });
    let by = 0;
    const er = explorer?.getBoundingClientRect();
    const cr = cards[step - 1].getBoundingClientRect();
    const topEdge = wide() || !explorerCell ? headerH() : Math.max(explorerCell.getBoundingClientRect().bottom, headerH());
    if (er && er.top > window.innerHeight * 0.5) by = er.top - headerH();
    else if (cr.top < topEdge || cr.bottom > window.innerHeight) by = cr.top + cr.height / 2 - readingLine();
    if (by) {
      spyLockUntil = performance.now() + 1100;
      window.scrollBy({ top: by, behavior: reducedMotion ? 'auto' : 'smooth' });
    }
    spy();
  };

  cards.forEach((card, i) => {
    card.addEventListener('click', (event) => {
      if ((event.target as HTMLElement | null)?.closest('[data-ext-go]')) return;
      choose(i + 1);
    });
  });
  exampleBtns.forEach((btn, i) => {
    btn.addEventListener('click', (event) => {
      event.stopPropagation();
      choose(7, i);
    });
  });
  prevBtn?.addEventListener('click', () => choose(step - 1));
  nextStateBtn?.addEventListener('click', () => choose(step + 1));
  topBtn?.addEventListener('click', () => {
    spyLockUntil = 0;
    window.scrollTo({ top: 0, behavior: reducedMotion ? 'auto' : 'smooth' });
  });
  window.addEventListener('scroll', wakeSpy, { passive: true });
  window.addEventListener('resize', wakeSpy);
  window.addEventListener('wheel', releaseSpy, { passive: true });
  window.addEventListener('touchstart', releaseSpy, { passive: true });

  const resizeObserver =
    typeof ResizeObserver !== 'undefined'
      ? new ResizeObserver(() => {
          updateScale();
          wakeSpy();
        })
      : null;
  resizeObserver?.observe(viewport);
  if (slot) resizeObserver?.observe(slot);
  window.addEventListener('resize', updateScale);

  const intersectionObserver =
    typeof IntersectionObserver !== 'undefined'
      ? new IntersectionObserver(
          (entries) => {
            for (const entry of entries) {
              if (entry.isIntersecting) visibleParts.add(entry.target);
              else visibleParts.delete(entry.target);
            }
            inView = visibleParts.size > 0;
            if (!inView && (state === 'idle' || state === 'paused')) stopLoop();
            else if (inView) {
              if (state === 'paused') lastAmbientPerf = performance.now();
              ensureLoop();
            }
          },
          { threshold: 0.01 },
        )
      : null;
  intersectionObserver?.observe(stage);
  if (explorerCell) intersectionObserver?.observe(explorerCell);

  const themeObserver =
    typeof MutationObserver !== 'undefined' ? new MutationObserver(() => engine.setTheme(activeTheme())) : null;
  themeObserver?.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });

  const onMotionChange = (event: MediaQueryListEvent) => {
    reducedMotion = event.matches;
    engine.setReducedMotion(reducedMotion);
    if (reducedMotion && (state === 'idle' || state === 'paused')) stopLoop();
    else {
      if (state === 'paused') lastAmbientPerf = performance.now();
      ensureLoop();
    }
  };
  motionQuery?.addEventListener?.('change', onMotionChange);

  const onVisibility = () => {
    if (document.hidden && (state === 'idle' || state === 'paused')) stopLoop();
    else if (!document.hidden) {
      if (state === 'paused') lastAmbientPerf = performance.now();
      ensureLoop();
    }
  };
  document.addEventListener('visibilitychange', onVisibility);

  syncCcUi();
  syncSpeedUi();
  syncMuteUi();
  select(current, { autoplay: false, syncUrl: false });
  spy();

  return {
    select,
    play,
    pause,
    seek,
    active: () => current,
    destroy() {
      destroyed = true;
      stopLoop();
      clearFsQuiet();
      engine.destroy();
      if (seekFlushRaf) {
        cancelAnimationFrame(seekFlushRaf);
        seekFlushRaf = 0;
      }
      resizeObserver?.disconnect();
      intersectionObserver?.disconnect();
      themeObserver?.disconnect();
      motionQuery?.removeEventListener?.('change', onMotionChange);
      window.removeEventListener('resize', updateScale);
      document.removeEventListener('fullscreenchange', syncFullscreen);
      document.removeEventListener('webkitfullscreenchange', syncFullscreen);
      document.removeEventListener('pointerdown', onDocPointerDown);
      document.removeEventListener('keydown', onDocKeyDown);
      document.removeEventListener('visibilitychange', onVisibility);
      if (spyRaf) cancelAnimationFrame(spyRaf);
      if (actingTimer) window.clearInterval(actingTimer);
      window.removeEventListener('scroll', wakeSpy);
      window.removeEventListener('resize', wakeSpy);
      window.removeEventListener('wheel', releaseSpy);
      window.removeEventListener('touchstart', releaseSpy);
    },
  };
}

if (typeof document !== 'undefined' && document.querySelector('[data-video-stage]')) {
  mountStage(document.body);
}
