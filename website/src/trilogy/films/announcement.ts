import { createAnnouncementStage } from '../sculpture/announcement';
import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

export const ANNOUNCEMENT_TIMELINE: TimelineData = {
  title: 'Silo · Announcement',
  scenes: [
    {
      index: 0,
      id: 'hook',
      title: 'Why inside guardrails fail',
      start: 0,
      end: 17.54,
      duration: 17.54,
      lines: [
        {
          index: 0,
          text: 'People approve 95% of agent prompts, then turn them off. Instructions get silently ignored. Auto-mode gets tricked, and same-machine hooks break.',
          start: 0.15,
          end: 10.79,
          localStart: 0.15,
          localEnd: 10.79,
          duration: 10.64,
        },
        {
          index: 1,
          text: 'Plain VMs leave real keys inside, calls unchecked, and only the agent\'s word for what happened.',
          start: 11.03,
          end: 17.19,
          localStart: 11.03,
          localEnd: 17.19,
          duration: 6.16,
        },
      ],
    },
    {
      index: 1,
      id: 'flip',
      title: 'Control moves outside',
      start: 17.54,
      end: 31.06,
      duration: 13.52,
      lines: [
        {
          index: 0,
          text: 'Silo moves control outside.',
          start: 17.72,
          end: 19.84,
          localStart: 0.18,
          localEnd: 2.3,
          duration: 2.12,
        },
        {
          index: 1,
          text: 'Your usual agents get isolated macOS or Linux computers with sudo and their own screen. Nothing they run can reach your machine, your local network, or turn Silo off.',
          start: 20.04,
          end: 30.68,
          localStart: 2.5,
          localEnd: 13.14,
          duration: 10.64,
        },
      ],
    },
    {
      index: 2,
      id: 'edge',
      title: 'Keys, boundary and outside record',
      start: 31.06,
      end: 47.54,
      duration: 16.48,
      lines: [
        {
          index: 0,
          text: 'Real keys never enter. Agents see only placeholders, swapped outside strictly for allowed services.',
          start: 31.24,
          end: 38.24,
          localStart: 0.18,
          localEnd: 7.18,
          duration: 7,
        },
        {
          index: 1,
          text: 'Rules and extensions act on traffic going out or coming back. Disk changes and network calls land in an outside record nothing inside can edit.',
          start: 38.44,
          end: 47.16,
          localStart: 7.38,
          localEnd: 16.1,
          duration: 8.72,
        },
      ],
    },
    {
      index: 3,
      id: 'scale',
      title: 'Rewind, forks and primitives',
      start: 47.54,
      end: 59.26,
      duration: 11.72,
      lines: [
        {
          index: 0,
          text: 'One click rewinds the whole computer or forks parallel runs.',
          start: 47.72,
          end: 51.8,
          localStart: 0.18,
          localEnd: 4.26,
          duration: 4.08,
        },
        {
          index: 1,
          text: 'Isolated extensions run on deterministic primitives, where only your rules or you can allow access.',
          start: 52.12,
          end: 58.92,
          localStart: 4.58,
          localEnd: 11.38,
          duration: 6.8,
        },
      ],
    },
    {
      index: 4,
      id: 'close',
      title: 'Silo',
      start: 59.26,
      end: 62.76,
      duration: 3.5,
      lines: [],
    },
  ],
  totalDuration: 62.76,
  audioDuration: 63.21,
};

export const ANNOUNCEMENT_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.15,
    end: 4.79,
    text: 'People approve 95% of agent prompts, then turn them off.',
  },
  {
    index: 2,
    start: 5.03,
    end: 7.23,
    text: 'Instructions get silently ignored.',
  },
  {
    index: 3,
    start: 7.43,
    end: 10.79,
    text: 'Auto-mode gets tricked, and same-machine hooks break.',
  },
  {
    index: 4,
    start: 11.03,
    end: 14.63,
    text: 'Plain VMs leave real keys inside, calls unchecked,',
  },
  {
    index: 5,
    start: 14.75,
    end: 17.19,
    text: 'and only the agent\'s word for what happened.',
  },
  {
    index: 6,
    start: 17.72,
    end: 19.84,
    text: 'Silo moves control outside.',
  },
  {
    index: 7,
    start: 20.04,
    end: 23,
    text: 'Your usual agents get isolated macOS or Linux',
  },
  {
    index: 8,
    start: 23.2,
    end: 25.68,
    text: 'computers with sudo and their own screen.',
  },
  {
    index: 9,
    start: 25.96,
    end: 30.68,
    text: 'Nothing they run can reach your machine, your local network, or turn Silo off.',
  },
  {
    index: 10,
    start: 31.24,
    end: 33.12,
    text: 'Real keys never enter.',
  },
  {
    index: 11,
    start: 33.32,
    end: 38.24,
    text: 'Agents see only placeholders, swapped outside strictly for allowed services.',
  },
  {
    index: 12,
    start: 38.44,
    end: 42.04,
    text: 'Rules and extensions act on traffic going out or coming back.',
  },
  {
    index: 13,
    start: 42.36,
    end: 47.16,
    text: 'Disk changes and network calls land in an outside record nothing inside can edit.',
  },
  {
    index: 14,
    start: 47.72,
    end: 51.8,
    text: 'One click rewinds the whole computer or forks parallel runs.',
  },
  {
    index: 15,
    start: 52.12,
    end: 55.4,
    text: 'Isolated extensions run on deterministic primitives,',
  },
  {
    index: 16,
    start: 55.52,
    end: 58.92,
    text: 'where only your rules or you can allow access.',
  },
];

// Typographic stand-in used only where no 2D canvas exists (a test runner); browsers draw the sculpture.
function makeFallbackScene(host: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
  host.innerHTML = `
    <div style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:22px;padding:120px;text-align:center;">
      <div class="st-mono" style="font-size:20px;letter-spacing:0.12em;text-transform:uppercase;color:var(--st-muted);">${meta.title}</div>
      <div style="max-width:1180px;font-family:var(--sans);font-size:38px;line-height:1.35;color:var(--st-ink);">${meta.lines.map((l) => l.text).join(' ') || 'Silo · Free and open source'}</div>
    </div>
  `;
  return () => {
    E.setCamera(960, 540, 1);
  };
}

export const announcementFilm: FilmModule = {
  id: 'announcement',
  timeline: ANNOUNCEMENT_TIMELINE,
  subtitles: ANNOUNCEMENT_SUBTITLES,
  blueprint: false,
  xfade: 0.4,
  previewTime: 16.0,
  idleAnimated: true,
  createStage: createAnnouncementStage,
  poster(host: HTMLElement, E: StageEngineApi) {
    host.innerHTML = `
      <div style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:24px;">
        ${E.SILO_MARK(76)}
        <div class="st-mono" style="font-size:22px;letter-spacing:0.08em;text-transform:uppercase;color:var(--st-muted);">Silo · Announcement</div>
      </div>
    `;
  },
  scenes: {
    hook: makeFallbackScene,
    flip: makeFallbackScene,
    edge: makeFallbackScene,
    scale: makeFallbackScene,
    close: makeFallbackScene,
  },
};
