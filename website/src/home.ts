// Home page trilogy video switcher and playback controls.
// Supports `?watch=overview` and `?watch=architecture` for direct sharing of any of the three videos.

export type VideoId = 'teaser' | 'overview' | 'architecture';

export interface VideoEntry {
  id: VideoId;
  title: string;
  duration: string;
  durationSpoken: string;
  playLabel: string;
  src: string;
  poster: string;
  endedLabel: string;
  endedHeading: string;
  nextId?: VideoId;
  nextLabel?: string;
}

export const VIDEOS: Record<VideoId, VideoEntry> = {
  teaser: {
    id: 'teaser',
    title: 'First sight',
    duration: '0:59',
    durationSpoken: '59 seconds',
    playLabel: 'Watch first sight',
    src: '/videos/silo-teaser.mp4',
    poster: '/videos/poster-teaser.jpg',
    endedLabel: 'Finished First sight',
    endedHeading: 'See the full product in action.',
    nextId: 'overview',
    nextLabel: 'Watch product overview (5:20)',
  },
  overview: {
    id: 'overview',
    title: 'Product overview',
    duration: '5:20',
    durationSpoken: '5 minutes 20 seconds',
    playLabel: 'Watch product overview',
    src: '/videos/silo-overview.mp4',
    poster: '/videos/poster-overview.jpg',
    endedLabel: 'Finished Product overview',
    endedHeading: 'Look inside the architecture.',
    nextId: 'architecture',
    nextLabel: 'Watch technical overview (4:13)',
  },
  architecture: {
    id: 'architecture',
    title: 'Technical overview',
    duration: '4:13',
    durationSpoken: '4 minutes 13 seconds',
    playLabel: 'Watch technical overview',
    src: '/videos/silo-architecture.mp4',
    poster: '/videos/poster-architecture.jpg',
    endedLabel: 'Finished Technical overview',
    endedHeading: 'Follow the build in the Workshop.',
  },
};

export const VIDEO_ORDER: readonly VideoId[] = ['teaser', 'overview', 'architecture'];

export function videoFromQuery(search: string): VideoId {
  const param = new URLSearchParams(search).get('watch');
  return param === 'overview' || param === 'architecture' ? param : 'teaser';
}

export interface StageController {
  select(id: VideoId, options?: { autoplay?: boolean; syncUrl?: boolean }): void;
  play(): void;
  active(): VideoId;
}

export function mountStage(root: HTMLElement = document.body): StageController | null {
  const stage = root.querySelector<HTMLElement>('[data-video-stage]');
  const player = stage?.querySelector<HTMLVideoElement>('[data-video-player]');
  const poster = stage?.querySelector<HTMLImageElement>('[data-video-poster]');
  const playBtn = stage?.querySelector<HTMLButtonElement>('[data-video-play]');
  const playTitle = stage?.querySelector<HTMLElement>('[data-video-play-title]');
  const playMeta = stage?.querySelector<HTMLElement>('[data-video-play-meta]');
  const endedBox = stage?.querySelector<HTMLElement>('[data-video-ended]');
  const endedLabel = stage?.querySelector<HTMLElement>('[data-video-ended-label]');
  const endedHeading = stage?.querySelector<HTMLElement>('[data-video-ended-heading]');
  const nextBtn = stage?.querySelector<HTMLButtonElement>('[data-video-next]');
  const nextLabel = stage?.querySelector<HTMLElement>('[data-video-next-label]');
  const workshopLink = stage?.querySelector<HTMLAnchorElement>('[data-video-workshop]');
  const replayBtn = stage?.querySelector<HTMLButtonElement>('[data-video-replay]');
  const tabs = [...(stage?.querySelectorAll<HTMLButtonElement>('[data-video-tab]') ?? [])];
  if (!stage || !player || !poster || !playBtn || !endedBox || !tabs.length) return null;

  let current: VideoId = videoFromQuery(window.location.search);

  const setState = (state: 'idle' | 'playing' | 'ended') => {
    stage.classList.toggle('is-playing', state === 'playing');
    stage.classList.toggle('is-ended', state === 'ended');
    endedBox.hidden = state !== 'ended';
  };

  const syncQuery = (id: VideoId) => {
    try {
      const url = new URL(window.location.href);
      if (id === 'teaser') url.searchParams.delete('watch');
      else url.searchParams.set('watch', id);
      window.history.replaceState(null, '', url.pathname + url.search + url.hash);
    } catch {
      /* History updates are optional in restricted environments. */
    }
  };

  const play = () => {
    setState('playing');
    const attempt = player.play?.();
    if (attempt && typeof attempt.catch === 'function') {
      attempt.catch(() => {
        /* If playback is blocked, leave the native video controls accessible. */
      });
    }
  };

  const select = (id: VideoId, { autoplay = false, syncUrl = true }: { autoplay?: boolean; syncUrl?: boolean } = {}) => {
    const entry = VIDEOS[id];
    const changed = current !== id || player.getAttribute('src') !== entry.src;
    current = id;
    stage.dataset.active = id;

    for (const tab of tabs) {
      const selected = tab.dataset.videoTab === id;
      tab.classList.toggle('is-active', selected);
      tab.setAttribute('aria-selected', String(selected));
      tab.tabIndex = selected ? 0 : -1;
    }

    poster.src = entry.poster;
    playBtn.setAttribute('aria-label', `Play ${entry.title}, ${entry.durationSpoken}`);
    if (playTitle) playTitle.textContent = entry.playLabel;
    if (playMeta) playMeta.textContent = `${entry.duration} · narrated with subtitles`;

    if (endedLabel) endedLabel.textContent = entry.endedLabel;
    if (endedHeading) endedHeading.textContent = entry.endedHeading;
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

    if (changed) {
      player.pause?.();
      player.setAttribute('poster', entry.poster);
      player.setAttribute('src', entry.src);
      player.load?.();
    } else if (!autoplay) {
      player.pause?.();
      try {
        player.currentTime = 0;
      } catch {
        /* Seeking before metadata is optional. */
      }
    }

    if (syncUrl) syncQuery(id);

    if (autoplay) {
      play();
    } else {
      setState('idle');
    }
  };

  playBtn.addEventListener('click', () => play());

  player.addEventListener('play', () => setState('playing'));
  player.addEventListener('ended', () => setState('ended'));

  replayBtn?.addEventListener('click', () => {
    try {
      player.currentTime = 0;
    } catch {
      /* Ignore seek errors in non-media environments. */
    }
    play();
  });

  nextBtn?.addEventListener('click', () => {
    const next = VIDEOS[current].nextId;
    if (next) select(next, { autoplay: true });
  });

  for (const tab of tabs) {
    tab.addEventListener('click', () => {
      const id = tab.dataset.videoTab as VideoId;
      if (id in VIDEOS) select(id, { autoplay: false });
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
      const id = nextTab.dataset.videoTab as VideoId;
      if (id in VIDEOS) select(id, { autoplay: false });
    });
  }

  for (const jump of root.querySelectorAll<HTMLElement>('[data-jump-video]')) {
    jump.addEventListener('click', () => {
      const id = jump.dataset.jumpVideo as VideoId;
      if (!(id in VIDEOS)) return;
      const reduced = window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
      stage.scrollIntoView?.({ behavior: reduced ? 'auto' : 'smooth', block: 'center' });
      select(id, { autoplay: true });
    });
  }

  select(current, { autoplay: false, syncUrl: false });

  return {
    select,
    play,
    active: () => current,
  };
}

if (typeof document !== 'undefined' && document.querySelector('[data-video-stage]')) {
  mountStage(document.body);
}
