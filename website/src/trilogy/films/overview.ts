import { createOverviewSculpture, createOverviewStage } from '../sculpture/overview';
import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

export const OVERVIEW_TIMELINE: TimelineData = {
  title: 'Silo · Product overview',
  scenes: [
    {
      index: 0,
      id: 'hook',
      title: 'Why inside guardrails fail',
      start: 0,
      end: 32.23,
      duration: 32.23,
      lines: [
        {
          index: 0,
          text: 'People approve 95% of agent prompts until they stop reading, so they turn them off. Instructions get silently ignored. Auto-mode puts another probabilistic model in charge, and it can still be tricked. Even deterministic hooks break when the agent has full access on the same machine.',
          start: 0.3,
          end: 18.62,
          localStart: 0.3,
          localEnd: 18.62,
          duration: 18.32,
        },
        {
          index: 1,
          text: 'Agents need their own computers, and a plain VM is only step one. Inside a plain VM, your real keys still sit on disk, external calls leave unchecked, and you have to take the agent\'s word for what it did.',
          start: 18.94,
          end: 31.58,
          localStart: 18.94,
          localEnd: 31.58,
          duration: 12.64,
        },
      ],
    },
    {
      index: 1,
      id: 'flip',
      title: 'Control moves outside',
      start: 32.23,
      end: 58.89,
      duration: 26.66,
      lines: [
        {
          index: 0,
          text: 'Silo moves control outside.',
          start: 32.51,
          end: 34.51,
          localStart: 0.28,
          localEnd: 2.28,
          duration: 2,
        },
        {
          index: 1,
          text: 'You keep your usual agents and editors, and your agents get their own isolated macOS or Linux computers on your machines. Inside, they have sudo and run whatever software the work needs, like Docker, a browser, or Xcode, on their own screen without touching your mouse, focus, or ports. Nothing they run can reach your machine, your local network, or turn Silo off.',
          start: 34.99,
          end: 58.27,
          localStart: 2.76,
          localEnd: 26.04,
          duration: 23.28,
        },
      ],
    },
    {
      index: 2,
      id: 'boundary',
      title: 'Keys and the boundary',
      start: 58.89,
      end: 93.45,
      duration: 34.56,
      lines: [
        {
          index: 0,
          text: 'Your real keys and tokens never enter the computer, so an agent can never stumble onto a stray key or leak it. It only sees placeholders, swapped outside strictly for allowed services and scrubbed from replies.',
          start: 59.17,
          end: 72.97,
          localStart: 0.28,
          localEnd: 14.08,
          duration: 13.8,
        },
        {
          index: 1,
          text: 'Rules and extensions can act on traffic crossing the boundary, going out or coming back. Routine work runs without interruption, while rules block a host, snapshot the disk, hold a call that matters for you, or run any check in another computer or on a fresh fork, from simulating a transaction to scanning a response.',
          start: 73.25,
          end: 92.77,
          localStart: 14.36,
          localEnd: 33.88,
          duration: 19.52,
        },
      ],
    },
    {
      index: 3,
      id: 'record',
      title: 'Outside record and receipts',
      start: 93.45,
      end: 112.38,
      duration: 18.93,
      lines: [
        {
          index: 0,
          text: 'Every disk change and network call, including every call to a model, lands in an outside record nothing inside can edit. You get a clean receipt for every run, and extensions can audit that record for hidden behavior, like faked test passes, quiet logic changes, or edits left out of its summary.',
          start: 93.73,
          end: 111.73,
          localStart: 0.28,
          localEnd: 18.28,
          duration: 18,
        },
      ],
    },
    {
      index: 4,
      id: 'scale',
      title: 'Rewind, forks and extensions',
      start: 112.38,
      end: 157.49,
      duration: 45.11,
      lines: [
        {
          index: 0,
          text: 'Silo takes checkpoints while agents work. One click rewinds the whole computer, including its files, packages, and local state. You can also fork a checkpoint into parallel runs.',
          start: 112.66,
          end: 124.02,
          localStart: 0.28,
          localEnd: 11.64,
          duration: 11.36,
        },
        {
          index: 1,
          text: 'Everything ships as deterministic primitives you can build on. Add extensions like spend budgets or request checks, and test them on past records first. Each runs whatever code you write in its own isolated computer, with its own boundary rules and the same uneditable outside record you or your agents can inspect. To act on your other computers, Silo provides tools to read records, show alerts, and take protective actions like holding, pausing, or denying. None of those tools are destructive, and only your rules or you can allow access.',
          start: 124.26,
          end: 156.82,
          localStart: 11.88,
          localEnd: 44.44,
          duration: 32.56,
        },
      ],
    },
    {
      index: 5,
      id: 'close',
      title: 'Summary',
      start: 157.49,
      end: 161.49,
      duration: 4,
      lines: [],
    },
  ],
  totalDuration: 161.49,
  audioDuration: 161.94,
};

export const OVERVIEW_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.3,
    end: 6.06,
    text: 'People approve 95% of agent prompts until they stop reading, so they turn them off.',
  },
  {
    index: 2,
    start: 6.3,
    end: 8.62,
    text: 'Instructions get silently ignored.',
  },
  {
    index: 3,
    start: 8.86,
    end: 13.58,
    text: 'Auto-mode puts another probabilistic model in charge, and it can still be tricked.',
  },
  {
    index: 4,
    start: 13.82,
    end: 18.62,
    text: 'Even deterministic hooks break when the agent has full access on the same machine.',
  },
  {
    index: 5,
    start: 18.94,
    end: 23.26,
    text: 'Agents need their own computers, and a plain VM is only step one.',
  },
  {
    index: 6,
    start: 23.5,
    end: 27.1,
    text: 'Inside a plain VM, your real keys still sit on disk,',
  },
  {
    index: 7,
    start: 27.3,
    end: 31.58,
    text: 'external calls leave unchecked, and you have to take the agent\'s word for what it did.',
  },
  {
    index: 8,
    start: 32.51,
    end: 34.51,
    text: 'Silo moves control outside.',
  },
  {
    index: 9,
    start: 34.99,
    end: 37.15,
    text: 'You keep your usual agents and editors,',
  },
  {
    index: 10,
    start: 37.19,
    end: 42.23,
    text: 'and your agents get their own isolated macOS or Linux computers on your machines.',
  },
  {
    index: 11,
    start: 42.51,
    end: 47.39,
    text: 'Inside, they have sudo and run whatever software the work needs, like Docker,',
  },
  {
    index: 12,
    start: 47.47,
    end: 52.99,
    text: 'a browser, or Xcode, on their own screen without touching your mouse, focus, or ports.',
  },
  {
    index: 13,
    start: 53.55,
    end: 58.27,
    text: 'Nothing they run can reach your machine, your local network, or turn Silo off.',
  },
  {
    index: 14,
    start: 59.17,
    end: 62.61,
    text: 'Your real keys and tokens never enter the computer,',
  },
  {
    index: 15,
    start: 62.69,
    end: 66.21,
    text: 'so an agent can never stumble onto a stray key or leak it.',
  },
  {
    index: 16,
    start: 66.53,
    end: 68.37,
    text: 'It only sees placeholders,',
  },
  {
    index: 17,
    start: 68.45,
    end: 72.97,
    text: 'swapped outside strictly for allowed services and scrubbed from replies.',
  },
  {
    index: 18,
    start: 73.25,
    end: 76.61,
    text: 'Rules and extensions can act on traffic crossing the boundary,',
  },
  {
    index: 19,
    start: 76.69,
    end: 78.45,
    text: 'going out or coming back.',
  },
  {
    index: 20,
    start: 78.69,
    end: 82.93,
    text: 'Routine work runs without interruption, while rules block a host,',
  },
  {
    index: 21,
    start: 83.17,
    end: 85.97,
    text: 'snapshot the disk, hold a call that matters for you,',
  },
  {
    index: 22,
    start: 86.01,
    end: 89.65,
    text: 'or run any check in another computer or on a fresh fork,',
  },
  {
    index: 23,
    start: 89.73,
    end: 92.77,
    text: 'from simulating a transaction to scanning a response.',
  },
  {
    index: 24,
    start: 93.73,
    end: 97.97,
    text: 'Every disk change and network call, including every call to a model,',
  },
  {
    index: 25,
    start: 98.05,
    end: 101.29,
    text: 'lands in an outside record nothing inside can edit.',
  },
  {
    index: 26,
    start: 101.49,
    end: 103.65,
    text: 'You get a clean receipt for every run,',
  },
  {
    index: 27,
    start: 103.69,
    end: 106.77,
    text: 'and extensions can audit that record for hidden behavior,',
  },
  {
    index: 28,
    start: 106.89,
    end: 111.73,
    text: 'like faked test passes, quiet logic changes, or edits left out of its summary.',
  },
  {
    index: 29,
    start: 112.66,
    end: 115.14,
    text: 'Silo takes checkpoints while agents work.',
  },
  {
    index: 30,
    start: 115.62,
    end: 120.66,
    text: 'One click rewinds the whole computer, including its files, packages, and local state.',
  },
  {
    index: 31,
    start: 120.98,
    end: 124.02,
    text: 'You can also fork a checkpoint into parallel runs.',
  },
  {
    index: 32,
    start: 124.26,
    end: 127.38,
    text: 'Everything ships as deterministic primitives you can build on.',
  },
  {
    index: 33,
    start: 127.78,
    end: 130.82,
    text: 'Add extensions like spend budgets or request checks,',
  },
  {
    index: 34,
    start: 130.86,
    end: 132.98,
    text: 'and test them on past records first.',
  },
  {
    index: 35,
    start: 133.22,
    end: 136.82,
    text: 'Each runs whatever code you write in its own isolated computer,',
  },
  {
    index: 36,
    start: 136.86,
    end: 140.18,
    text: 'with its own boundary rules and the same uneditable outside',
  },
  {
    index: 37,
    start: 140.38,
    end: 142.82,
    text: 'record you or your agents can inspect.',
  },
  {
    index: 38,
    start: 143.06,
    end: 147.06,
    text: 'To act on your other computers, Silo provides tools to read records,',
  },
  {
    index: 39,
    start: 147.14,
    end: 151.78,
    text: 'show alerts, and take protective actions like holding, pausing, or denying.',
  },
  {
    index: 40,
    start: 151.86,
    end: 156.82,
    text: 'None of those tools are destructive, and only your rules or you can allow access.',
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

export const overviewFilm: FilmModule = {
  id: 'overview',
  timeline: OVERVIEW_TIMELINE,
  subtitles: OVERVIEW_SUBTITLES,
  blueprint: false,
  xfade: 0.56,
  previewTime: 36.0,
  // The idle poster is the computer breathing with its agents, so it keeps moving before playback.
  idleAnimated: true,
  createStage: createOverviewStage,
  createSculpture: createOverviewSculpture,
  poster(host: HTMLElement, E: StageEngineApi) {
    host.innerHTML = `
      <div style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:24px;">
        ${E.SILO_MARK(76)}
        <div class="st-mono" style="font-size:22px;letter-spacing:0.08em;text-transform:uppercase;color:var(--st-muted);">Silo · Product overview</div>
      </div>
    `;
  },
  scenes: {
    hook: makeFallbackScene,
    flip: makeFallbackScene,
    boundary: makeFallbackScene,
    record: makeFallbackScene,
    scale: makeFallbackScene,
    close: makeFallbackScene,
  },
};
