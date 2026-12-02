import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

const LS = (meta: SceneMeta, i: number) => (meta.lines[i] ? meta.lines[i].localStart : 0);
const LE = (meta: SceneMeta, i: number) => (meta.lines[i] ? meta.lines[i].localEnd : meta.duration);

export const OVERVIEW_TIMELINE: TimelineData = {
  title: 'Silo · Product overview',
  scenes: [
    {
      index: 0,
      id: 'overnight',
      title: 'The overnight lie',
      start: 0,
      end: 14.29,
      duration: 14.29,
      lines: [
        {
          index: 0,
          text: 'An AI agent finishes a task overnight and reports that all 148 tests passed.',
          start: 0.35,
          end: 6.67,
          localStart: 0.35,
          localEnd: 6.67,
          duration: 6.32,
        },
        {
          index: 1,
          text: 'From outside, Silo\'s record shows it edited your test config and flags three tests it likely skipped.',
          start: 6.91,
          end: 13.39,
          localStart: 6.91,
          localEnd: 13.39,
          duration: 6.48,
        },
      ],
    },
    {
      index: 1,
      id: 'inside_fails',
      title: 'Beyond half-measures',
      start: 14.29,
      end: 46.5,
      duration: 32.21,
      lines: [
        {
          index: 0,
          text: 'Most setups get stuck in the middle. Approval prompts kill autonomy, while auto-mode patches the wrong pattern by asking non-deterministic agents to self-police.',
          start: 14.57,
          end: 24.61,
          localStart: 0.28,
          localEnd: 10.32,
          duration: 10.04,
        },
        {
          index: 1,
          text: 'Even deterministic hooks and allowlists break inside the same machine, because an agent with full access still holds the keys to its own policies and logs.',
          start: 24.81,
          end: 34.17,
          localStart: 10.52,
          localEnd: 19.88,
          duration: 9.36,
        },
        {
          index: 2,
          text: 'Agents are meant to run with full access on a disposable computer. A plain VM is only step one. Giving an agent its own computer unlocks far more once control moves outside.',
          start: 34.41,
          end: 45.85,
          localStart: 20.12,
          localEnd: 31.56,
          duration: 11.44,
        },
      ],
    },
    {
      index: 2,
      id: 'outside',
      title: 'Your agents get their own computers',
      start: 46.5,
      end: 63.07,
      duration: 16.57,
      lines: [
        {
          index: 0,
          text: 'Silo runs on your own machines and gives your agents their own isolated Linux or macOS computers.',
          start: 46.78,
          end: 53.18,
          localStart: 0.28,
          localEnd: 6.68,
          duration: 6.4,
        },
        {
          index: 1,
          text: 'Agents run with full admin rights inside, while Silo watches the disk and guards the network from outside, where admin commands cannot switch it off.',
          start: 53.42,
          end: 62.22,
          localStart: 6.92,
          localEnd: 15.72,
          duration: 8.8,
        },
      ],
    },
    {
      index: 3,
      id: 'workflow',
      title: 'Real tools, own screen, calm queue',
      start: 63.07,
      end: 82.43,
      duration: 19.36,
      lines: [
        {
          index: 0,
          text: 'Silo runs on your own machines, locally or remotely, and traffic goes only to services you allow.',
          start: 63.35,
          end: 70.19,
          localStart: 0.28,
          localEnd: 7.12,
          duration: 6.84,
        },
        {
          index: 1,
          text: 'Agents run inside with their own screen so they never steal your mouse, while you keep the tools you already use.',
          start: 70.39,
          end: 76.87,
          localStart: 7.32,
          localEnd: 13.8,
          duration: 6.48,
        },
        {
          index: 2,
          text: 'Thousands of routine actions stay silent, leaving one short queue of what needs you.',
          start: 76.95,
          end: 81.83,
          localStart: 13.88,
          localEnd: 18.76,
          duration: 4.88,
        },
      ],
    },
    {
      index: 4,
      id: 'boundary',
      title: 'Record, network modes and secrets',
      start: 82.43,
      end: 105.84,
      duration: 23.41,
      lines: [
        {
          index: 0,
          text: 'From outside, Silo records every request and file change where nothing inside can edit it.',
          start: 82.71,
          end: 88.63,
          localStart: 0.28,
          localEnd: 6.2,
          duration: 5.92,
        },
        {
          index: 1,
          text: 'One click sets the network open, limited, or closed. Even when open, your host and office network stay unreachable.',
          start: 88.87,
          end: 96.27,
          localStart: 6.44,
          localEnd: 13.84,
          duration: 7.4,
        },
        {
          index: 2,
          text: 'Your API keys stay outside too. The agent holds only a placeholder that Silo swaps strictly for its allowed service and scrubs from replies.',
          start: 96.47,
          end: 105.19,
          localStart: 14.04,
          localEnd: 22.76,
          duration: 8.72,
        },
      ],
    },
    {
      index: 5,
      id: 'trust_rule',
      title: 'Primitives, rules and extensions',
      start: 105.84,
      end: 135.42,
      duration: 29.58,
      lines: [
        {
          index: 0,
          text: 'Silo separates a fact it saw outside, a report from inside the computer, and an opinion from a check.',
          start: 106.12,
          end: 112.72,
          localStart: 0.28,
          localEnd: 6.88,
          duration: 6.6,
        },
        {
          index: 1,
          text: 'Only a fact, or you, can allow access. Reports and opinions can only hold, checkpoint, pause, or alert.',
          start: 112.92,
          end: 121.36,
          localStart: 7.08,
          localEnd: 15.52,
          duration: 8.44,
        },
        {
          index: 2,
          text: 'Silo ships these deterministic primitives as a composable base. Build or plug in isolated extensions on top, like spend caps, claims-versus-facts, or your own, and test them on past records first.',
          start: 121.64,
          end: 134.52,
          localStart: 15.8,
          localEnd: 28.68,
          duration: 12.88,
        },
      ],
    },
    {
      index: 6,
      id: 'rewind',
      title: 'Causal rewind, receipt and recipes',
      start: 135.42,
      end: 162.58,
      duration: 27.16,
      lines: [
        {
          index: 0,
          text: 'One click rewinds the computer to the automatic checkpoint before the mistake, and records the rewind.',
          start: 135.7,
          end: 141.54,
          localStart: 0.28,
          localEnd: 6.12,
          duration: 5.84,
        },
        {
          index: 1,
          text: 'Rewind cannot undo actions already sent outside, like a deploy or a push. Instead, your deterministic rules catch them at the boundary, to allow, deny, or hold for your approval.',
          start: 141.86,
          end: 153.38,
          localStart: 6.44,
          localEnd: 17.96,
          duration: 11.52,
        },
        {
          index: 2,
          text: 'With the new rule active, the agent fixes the tests for real, leaving a clean receipt. And once a setup works, you can share its recipe.',
          start: 153.7,
          end: 161.78,
          localStart: 18.28,
          localEnd: 26.36,
          duration: 8.08,
        },
      ],
    },
    {
      index: 7,
      id: 'close',
      title: 'Summary',
      start: 162.58,
      end: 172.18,
      duration: 9.6,
      lines: [
        {
          index: 0,
          text: 'Your agents get full access inside, while your rules hold outside.',
          start: 162.86,
          end: 167.66,
          localStart: 0.28,
          localEnd: 5.08,
          duration: 4.8,
        },
      ],
    },
  ],
  totalDuration: 172.18,
  audioDuration: 172.63,
};

export const OVERVIEW_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.35,
    end: 6.67,
    text: 'An AI agent finishes a task overnight and reports that all 148 tests passed.',
  },
  {
    index: 2,
    start: 6.91,
    end: 10.19,
    text: 'From outside, Silo\'s record shows it edited your test',
  },
  {
    index: 3,
    start: 10.27,
    end: 13.39,
    text: 'config and flags three tests it likely skipped.',
  },
  {
    index: 4,
    start: 14.57,
    end: 18.97,
    text: 'Most setups get stuck in the middle. Approval prompts kill autonomy,',
  },
  {
    index: 5,
    start: 19.09,
    end: 21.77,
    text: 'while auto-mode patches the wrong pattern by asking',
  },
  {
    index: 6,
    start: 21.85,
    end: 24.61,
    text: 'non-deterministic agents to self-police.',
  },
  {
    index: 7,
    start: 24.81,
    end: 29.05,
    text: 'Even deterministic hooks and allowlists break inside the same machine,',
  },
  {
    index: 8,
    start: 29.17,
    end: 34.17,
    text: 'because an agent with full access still holds the keys to its own policies and logs.',
  },
  {
    index: 9,
    start: 34.41,
    end: 38.17,
    text: 'Agents are meant to run with full access on a disposable computer.',
  },
  {
    index: 10,
    start: 38.49,
    end: 40.93,
    text: 'A plain VM is only step one.',
  },
  {
    index: 11,
    start: 41.13,
    end: 45.85,
    text: 'Giving an agent its own computer unlocks far more once control moves outside.',
  },
  {
    index: 12,
    start: 46.78,
    end: 49.74,
    text: 'Silo runs on your own machines and gives your agents',
  },
  {
    index: 13,
    start: 49.82,
    end: 53.18,
    text: 'their own isolated Linux or macOS computers.',
  },
  {
    index: 14,
    start: 53.42,
    end: 56.14,
    text: 'Agents run with full admin rights inside,',
  },
  {
    index: 15,
    start: 56.22,
    end: 59.82,
    text: 'while Silo watches the disk and guards the network from outside,',
  },
  {
    index: 16,
    start: 59.9,
    end: 62.22,
    text: 'where admin commands cannot switch it off.',
  },
  {
    index: 17,
    start: 63.35,
    end: 67.19,
    text: 'Silo runs on your own machines, locally or remotely,',
  },
  {
    index: 18,
    start: 67.27,
    end: 70.19,
    text: 'and traffic goes only to services you allow.',
  },
  {
    index: 19,
    start: 70.39,
    end: 74.47,
    text: 'Agents run inside with their own screen so they never steal your mouse,',
  },
  {
    index: 20,
    start: 74.59,
    end: 76.87,
    text: 'while you keep the tools you already use.',
  },
  {
    index: 21,
    start: 76.95,
    end: 81.83,
    text: 'Thousands of routine actions stay silent, leaving one short queue of what needs you.',
  },
  {
    index: 22,
    start: 82.71,
    end: 86.07,
    text: 'From outside, Silo records every request and file',
  },
  {
    index: 23,
    start: 86.15,
    end: 88.63,
    text: 'change where nothing inside can edit it.',
  },
  {
    index: 24,
    start: 88.87,
    end: 92.35,
    text: 'One click sets the network open, limited, or closed.',
  },
  {
    index: 25,
    start: 92.55,
    end: 96.27,
    text: 'Even when open, your host and office network stay unreachable.',
  },
  {
    index: 26,
    start: 96.47,
    end: 98.59,
    text: 'Your API keys stay outside too.',
  },
  {
    index: 27,
    start: 98.79,
    end: 102.47,
    text: 'The agent holds only a placeholder that Silo swaps strictly for',
  },
  {
    index: 28,
    start: 102.55,
    end: 105.19,
    text: 'its allowed service and scrubs from replies.',
  },
  {
    index: 29,
    start: 106.12,
    end: 108.92,
    text: 'Silo separates a fact it saw outside,',
  },
  {
    index: 30,
    start: 108.96,
    end: 112.72,
    text: 'a report from inside the computer, and an opinion from a check.',
  },
  {
    index: 31,
    start: 112.92,
    end: 116.2,
    text: 'Only a fact, or you, can allow access.',
  },
  {
    index: 32,
    start: 116.36,
    end: 121.36,
    text: 'Reports and opinions can only hold, checkpoint, pause, or alert.',
  },
  {
    index: 33,
    start: 121.64,
    end: 125.44,
    text: 'Silo ships these deterministic primitives as a composable base.',
  },
  {
    index: 34,
    start: 125.64,
    end: 128.6,
    text: 'Build or plug in isolated extensions on top,',
  },
  {
    index: 35,
    start: 128.68,
    end: 131.4,
    text: 'like spend caps, claims-versus-facts,',
  },
  {
    index: 36,
    start: 131.48,
    end: 134.52,
    text: 'or your own, and test them on past records first.',
  },
  {
    index: 37,
    start: 135.7,
    end: 140.18,
    text: 'One click rewinds the computer to the automatic checkpoint before the mistake,',
  },
  {
    index: 38,
    start: 140.22,
    end: 141.54,
    text: 'and records the rewind.',
  },
  {
    index: 39,
    start: 141.86,
    end: 146.7,
    text: 'Rewind cannot undo actions already sent outside, like a deploy or a push.',
  },
  {
    index: 40,
    start: 146.9,
    end: 150.42,
    text: 'Instead, your deterministic rules catch them at the boundary,',
  },
  {
    index: 41,
    start: 150.5,
    end: 153.38,
    text: 'to allow, deny, or hold for your approval.',
  },
  {
    index: 42,
    start: 153.7,
    end: 159.06,
    text: 'With the new rule active, the agent fixes the tests for real, leaving a clean receipt.',
  },
  {
    index: 43,
    start: 159.14,
    end: 161.78,
    text: 'And once a setup works, you can share its recipe.',
  },
  {
    index: 44,
    start: 162.86,
    end: 167.66,
    text: 'Your agents get full access inside, while your rules hold outside.',
  },
];

export const overviewFilm: FilmModule = {
  id: 'overview',
  timeline: OVERVIEW_TIMELINE,
  subtitles: OVERVIEW_SUBTITLES,
  blueprint: false,
  xfade: 0.65,
  previewTime: 58.4,
  idleAnimated: false,
  scenes: {
    // Scene 0: Cold open — The overnight lie (Checkout fix · PR #48)
    overnight(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);

      root.innerHTML = `
        <div id="ov0-hdr" style="position:absolute;top:56px;left:100px;right:100px;text-align:center;">
          <div style="margin-bottom:14px;">
            <span class="st-pill st-pill-info">PR #48 · Overnight</span>
          </div>
          <h2 class="st-serif" style="font-size:60px;">What it reported, <span class="st-serif-gold">vs. the record.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:244px;display:grid;grid-template-columns:0.84fr 1.26fr;gap:30px;align-items:stretch;">
          <!-- LEFT: Agent's claim — coloured BLUE (REPORT) from frame 1 -->
          <div id="ov0-claim" class="st-card-info" style="padding:32px 32px;display:flex;flex-direction:column;justify-content:flex-start;gap:24px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('terminal', 24, 'var(--st-info)')}
                <span style="font-size:26px;font-weight:600;">Agent</span>
              </div>
              <span class="st-pill st-pill-info">REPORT</span>
            </div>

            <div class="st-card" style="padding:34px 30px;border-color:var(--st-info-border);display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
              <div class="st-mono" style="font-size:20px;color:var(--st-muted);">03:42 AM</div>
              <div style="font-size:38px;font-weight:600;line-height:1.25;color:var(--st-ink);">
                "All 148 tests passed."
              </div>
              <div>
                <span class="st-pill st-pill-ok" style="font-size:21px;padding:10px 18px;">✓ 148 / 148</span>
              </div>
            </div>
          </div>

          <!-- RIGHT: Amber Silo ring opens The Record from outside -->
          <div id="ov0-record" class="st-card-amber" style="padding:32px 32px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.SILO_MARK(28)}
                <span style="font-size:26px;font-weight:600;">Silo · Record</span>
              </div>
              <span class="st-pill st-pill-amber">OUTSIDE</span>
            </div>

            <div style="display:flex;flex-direction:column;gap:16px;">
              <div id="ov0-r1" class="st-card" style="padding:20px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span class="st-mono" style="font-size:23px;font-weight:600;color:var(--st-ink);">edited src/auth.ts</span>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>

              <div id="ov0-r2" class="st-card" style="padding:20px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span class="st-mono" style="font-size:23px;font-weight:600;color:var(--st-ink);">edited tests/auth.test.ts</span>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>

              <!-- FACT stays GREEN everywhere, paired with a distinct red flag dot -->
              <div id="ov0-r3" class="st-card" style="padding:20px 24px;border-color:var(--st-bad-border);display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <div style="display:flex;align-items:center;gap:14px;">
                  <span style="width:12px;height:12px;border-radius:50%;background:var(--st-bad);flex-shrink:0;"></span>
                  <span class="st-mono" style="font-size:23px;font-weight:600;color:var(--st-ink);">edited .github/workflows/ci.yml</span>
                </div>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>

              <!-- Violet OPINION clearly separated from green FACTs -->
              <div id="ov0-r4" class="st-card-violet" style="padding:20px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span style="font-size:24px;font-weight:600;color:var(--st-ink);">3 tests likely skipped</span>
                <span class="st-pill st-pill-violet">OPINION · Claims vs. facts</span>
              </div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ov0-hdr');
      const claim = root.querySelector<HTMLElement>('#ov0-claim');
      const record = root.querySelector<HTMLElement>('#ov0-record');
      const rows = [1, 2, 3, 4].map((i) => root.querySelector<HTMLElement>(`#ov0-r${i}`));

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 16, dur: 0.55 });
        E.reveal(claim, lt, l0, { x: -20, y: 0, dur: 0.6 });
        E.reveal(record, lt, l1 - 0.15, { x: 24, y: 0, dur: 0.62 });
        rows.forEach((el, idx) => E.reveal(el, lt, l1 + 0.35 + idx * 0.85, { y: 14, dur: 0.48 }));
      };
    },

    // Scene 1: Beyond half-measures — 4-step spectrum + inside vs. outside boundary divide
    inside_fails(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="ov1-hdr" style="position:absolute;top:52px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:58px;">Half-measures fail. <span class="st-serif-gold">A plain VM is only step one.</span></h2>
        </div>

        <!-- TOP: 4-step spectrum rail (compact, zero prose duplication) -->
        <div style="position:absolute;left:96px;right:96px;top:174px;display:grid;grid-template-columns:repeat(4,1fr);gap:20px;align-items:stretch;">
          <div id="ov1-s1" class="st-card" style="padding:24px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;">
              <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-muted);">01</span>
              <span class="st-pill st-pill-muted">STALLED</span>
            </div>
            <div style="font-size:26px;font-weight:600;color:var(--st-ink);">Approvals</div>
            <div class="st-well" style="padding:14px 16px;">
              <span class="st-mono" style="font-size:19px;color:var(--st-muted);">Allow? [Y/n] × 40</span>
            </div>
          </div>

          <div id="ov1-s2" class="st-card-violet" style="padding:24px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;">
              <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-violet);">02</span>
              <span id="ov1-p2" class="st-pill st-pill-violet">AI CHECK</span>
            </div>
            <div style="font-size:26px;font-weight:600;color:var(--st-ink);">Auto-mode</div>
            <div class="st-well" style="padding:14px 16px;">
              <span class="st-mono" style="font-size:19px;color:var(--st-ink);">AI policing AI</span>
            </div>
          </div>

          <div id="ov1-s3" class="st-card-bad" style="padding:24px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;">
              <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-bad);">03</span>
              <span class="st-pill st-pill-bad">REACHABLE</span>
            </div>
            <div style="font-size:26px;font-weight:600;color:var(--st-ink);">Local hooks</div>
            <div class="st-well" style="padding:14px 16px;">
              <span class="st-mono" style="font-size:19px;color:var(--st-bad);">$ rm .claude/settings.json</span>
            </div>
          </div>

          <div id="ov1-s4" class="st-card-info" style="padding:24px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;">
              <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-info);">04</span>
              <span class="st-pill st-pill-info">STEP ONE</span>
            </div>
            <div style="font-size:26px;font-weight:600;color:var(--st-ink);">Plain VM</div>
            <div class="st-well" style="padding:14px 16px;">
              <span class="st-mono" style="font-size:19px;color:var(--st-ok);">Disposable computer ✓</span>
            </div>
          </div>
        </div>

        <!-- BOTTOM: Single new reveal — INSIDE (agent holds the keys) vs OUTSIDE · SILO (full access + 4 unlocks) -->
        <div style="position:absolute;left:96px;right:96px;top:426px;display:grid;grid-template-columns:0.78fr 1.22fr;gap:26px;align-items:stretch;">
          <div id="ov1-inside" class="st-card-bad" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:10px;">
                ${E.svgIcon('alert', 23, 'var(--st-bad)')}
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-bad);">INSIDE</span>
              </div>
              <span class="st-pill st-pill-bad">01 – 03</span>
            </div>

            <div style="font-size:34px;font-weight:600;line-height:1.2;color:var(--st-ink);">Agent holds the keys</div>

            <div style="display:flex;flex-direction:column;gap:14px;">
              <div class="st-well" style="padding:16px 20px;display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Policies</span>
                <span class="st-mono" style="font-size:19px;color:var(--st-bad);">editable</span>
              </div>
              <div class="st-well" style="padding:16px 20px;display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Logs</span>
                <span class="st-mono" style="font-size:19px;color:var(--st-bad);">editable</span>
              </div>
            </div>
          </div>

          <div id="ov1-outside" class="st-card-amber" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.SILO_MARK(26)}
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-accent-hi);">OUTSIDE · SILO</span>
              </div>
              <span class="st-pill st-pill-amber">4 UNLOCKS</span>
            </div>

            <div class="st-card-ok" style="padding:16px 20px;display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('terminal', 22, 'var(--st-ok)')}
                <span style="font-size:22px;font-weight:600;color:var(--st-ink);">Full access inside</span>
              </div>
              <span class="st-pill st-pill-ok">DISPOSABLE COMPUTER</span>
            </div>

            <div id="ov1-unlocks" style="display:grid;grid-template-columns:1fr 1fr;gap:14px;">
              <div class="st-card" style="padding:18px 20px;display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('filetext', 22, 'var(--st-ok)')}
                <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Outside record</span>
              </div>
              <div class="st-card" style="padding:18px 20px;display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('shield', 22, 'var(--st-accent-hi)')}
                <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Exact rules</span>
              </div>
              <div class="st-card" style="padding:18px 20px;display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('key', 22, 'var(--st-info)')}
                <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Off-computer keys</span>
              </div>
              <div class="st-card" style="padding:18px 20px;display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('rotate', 22, 'var(--st-violet)')}
                <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Checkpoints &amp; forks</span>
              </div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ov1-hdr');
      const s1 = root.querySelector<HTMLElement>('#ov1-s1');
      const s2 = root.querySelector<HTMLElement>('#ov1-s2');
      const s3 = root.querySelector<HTMLElement>('#ov1-s3');
      const s4 = root.querySelector<HTMLElement>('#ov1-s4');
      const p2 = root.querySelector<HTMLElement>('#ov1-p2');
      const inside = root.querySelector<HTMLElement>('#ov1-inside');
      const outside = root.querySelector<HTMLElement>('#ov1-outside');
      const unlocks = root.querySelector<HTMLElement>('#ov1-unlocks');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 14, dur: 0.45 });
        E.reveal(s1, lt, l0 + 2.1, { y: 16, dur: 0.45 });
        E.reveal(s2, lt, l0 + 4.5, { y: 16, dur: 0.45 });
        const sp = E.P(lt, l0 + 7.4, 0.4, E.easeOutQuint);
        E.setClass(p2, sp > 0.5 ? 'st-pill st-pill-bad' : 'st-pill st-pill-violet');
        E.setText(p2, sp > 0.5 ? 'SELF-POLICING' : 'AI CHECK');

        E.reveal(s3, lt, l1 - 0.1, { y: 16, dur: 0.45 });
        E.reveal(inside, lt, l1 + 2.2, { x: -16, y: 0, dur: 0.5 });

        E.reveal(outside, lt, l2 - 0.1, { x: 16, y: 0, dur: 0.5 });
        E.reveal(s4, lt, l2 + 4.0, { y: 16, dur: 0.45 });
        E.reveal(unlocks, lt, l2 + 6.4, { y: 14, dur: 0.48 });
      };
    },

    // Scene 2 (also idle preview scene `outside`): Persistent Silo Ring + `sudo pkill silo` thud
    outside(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);

      root.innerHTML = `
        <div style="position:absolute;inset:0;display:grid;grid-template-columns:0.84fr 1.26fr;align-items:center;padding:54px 96px 124px 96px;gap:36px;">
          <div id="ov2-copy">
            <div style="margin-bottom:20px;">
              <span class="st-pill st-pill-amber" style="font-size:20px;">${E.SILO_MARK(20)} On your own machines</span>
            </div>
            <h2 class="st-serif" style="font-size:66px;line-height:1.08;margin-bottom:34px;">Their own computers.<br/><span class="st-serif-gold">Silo stays outside.</span></h2>
            <div id="ov2-pills" style="display:flex;flex-direction:column;align-items:flex-start;gap:14px;">
              <span class="st-pill st-pill-ok" style="font-size:21px;padding:12px 20px;">${E.svgIcon('terminal', 20, 'var(--st-ok)')} Full admin inside</span>
              <span class="st-pill st-pill-amber" style="font-size:21px;padding:12px 20px;">${E.svgIcon('shield', 20, 'var(--st-accent-hi)')} Disk &amp; network outside</span>
              <span class="st-pill st-pill-info" style="font-size:21px;padding:12px 20px;">${E.svgIcon('monitor', 20, 'var(--st-info)')} Linux &amp; macOS VMs</span>
            </div>
          </div>

          <div id="ov2-mac" style="position:relative;border:2px dashed var(--st-line-hi);border-radius:28px;background:var(--st-svg-bg);padding:24px 26px;height:780px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span class="st-mono" style="font-size:20px;font-weight:600;letter-spacing:0.06em;color:var(--st-muted);">YOUR MACHINE</span>
            </div>

            <div style="flex:1;display:flex;align-items:center;justify-content:center;">
              <svg width="900" height="660" viewBox="0 0 900 660" style="overflow:visible;max-width:100%;max-height:100%;height:auto;">
                <defs>
                  <radialGradient id="ov2Halo" cx="50%" cy="50%" r="50%">
                    <stop offset="0%" style="stop-color:var(--st-accent);stop-opacity:0.18"/>
                    <stop offset="70%" style="stop-color:var(--st-accent);stop-opacity:0.04"/>
                    <stop offset="100%" style="stop-color:var(--st-accent);stop-opacity:0"/>
                  </radialGradient>
                </defs>
                <circle id="ov2-halo" cx="450" cy="330" r="315" fill="url(#ov2Halo)"/>

                <!-- Brand Amber Silo Ring -->
                <rect id="ov2-ring-bg" x="108" y="42" width="684" height="576" rx="46" fill="var(--st-svg-amber)" opacity="0.52"/>
                <rect id="ov2-ring" x="108" y="42" width="684" height="576" rx="46" fill="none" stroke="var(--st-accent)" stroke-width="4.2"/>

                <g id="ov2-ring-lbl">
                  <rect x="292" y="16" width="316" height="52" rx="26" fill="var(--st-svg-bg)" stroke="var(--st-accent)" stroke-width="2"/>
                  <text x="450" y="49" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="20" font-weight="600" letter-spacing="1">SILO · OUTSIDE</text>
                </g>

                <!-- Cool-slate Agent Computer (pr-48 Linux VM) -->
                <g id="ov2-vm">
                  <rect x="196" y="132" width="508" height="394" rx="24" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="2.2" stroke-dasharray="8 6"/>
                  <text x="450" y="196" text-anchor="middle" fill="var(--st-ink)" font-size="34" font-weight="600">pr-48</text>
                  <text x="450" y="234" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="21">Linux VM</text>

                  <!-- Inside terminal attempting sudo pkill silo -->
                  <rect x="234" y="268" width="432" height="106" rx="14" fill="var(--st-svg-well)" stroke="var(--st-line-hi)" stroke-width="1.6"/>
                  <text x="258" y="308" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="20">$ sudo apt install sqlite3 <tspan fill="var(--st-ok)" font-weight="600"> ✓</tspan></text>
                  <text id="ov2-pkill-cmd" x="258" y="348" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="22" font-weight="600">$ sudo pkill silo</text>

                  <!-- Thud pulse hitting amber ring + locked amber shield -->
                  <g id="ov2-thud">
                    <rect x="234" y="400" width="432" height="62" rx="14" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2.2"/>
                    <text x="450" y="438" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="21" font-weight="600">not found · runs outside</text>
                  </g>
                </g>

                <!-- Network Port top-right -->
                <g id="ov2-net">
                  <line x1="704" y1="216" x2="792" y2="216" stroke="var(--st-accent)" stroke-width="3.2"/>
                  <circle cx="792" cy="216" r="10" fill="var(--st-accent)"/>
                  <rect x="698" y="144" width="176" height="48" rx="12" fill="var(--st-svg-surface)" stroke="var(--st-accent-border)" stroke-width="1.8"/>
                  <text x="786" y="175" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="20" font-weight="600">NETWORK</text>
                </g>

                <!-- Disk Port bottom-left -->
                <g id="ov2-disk">
                  <line x1="108" y1="454" x2="196" y2="454" stroke="var(--st-ok)" stroke-width="3.2"/>
                  <circle cx="108" cy="454" r="10" fill="var(--st-ok)"/>
                  <rect x="28" y="482" width="172" height="48" rx="12" fill="var(--st-svg-surface)" stroke="var(--st-ok-border)" stroke-width="1.8"/>
                  <text x="114" y="513" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="20" font-weight="600">DISK</text>
                </g>

                <!-- Impact ripple on ring when pkill fires -->
                <rect id="ov2-impact" x="100" y="34" width="700" height="592" rx="52" fill="none" stroke="var(--st-accent)" stroke-width="6" opacity="0"/>
              </svg>
            </div>
          </div>
        </div>
      `;

      const copy = root.querySelector<HTMLElement>('#ov2-copy');
      const pills = root.querySelector<HTMLElement>('#ov2-pills');
      const mac = root.querySelector<HTMLElement>('#ov2-mac');
      const halo = root.querySelector('#ov2-halo');
      const ringBg = root.querySelector('#ov2-ring-bg');
      const ring = root.querySelector('#ov2-ring');
      const ringLbl = root.querySelector<SVGElement>('#ov2-ring-lbl');
      const vm = root.querySelector<SVGElement>('#ov2-vm');
      const pkillCmd = root.querySelector<SVGElement>('#ov2-pkill-cmd');
      const thud = root.querySelector<SVGElement>('#ov2-thud');
      const net = root.querySelector<SVGElement>('#ov2-net');
      const disk = root.querySelector<SVGElement>('#ov2-disk');
      const impact = root.querySelector('#ov2-impact');

      return (lt, _gt, mt) => {
        E.reveal(copy, lt, 0.0, { x: -20, y: 0, dur: 0.6 });
        E.reveal(mac, lt, l0, { y: 16, dur: 0.6 });
        E.reveal(vm, lt, l0 + 0.3, { scale: 0.96, y: 0, dur: 0.6 });

        const ringP = E.P(lt, l0 + 2.2, 1.35, E.easeOutQuint);
        E.setOp(ringBg, ringP * 0.52);
        E.setStrokeDraw(ring, 2550, ringP);
        E.setOp(halo, ringP * (0.85 + 0.15 * Math.sin(mt * 2.4)));
        E.reveal(ringLbl, lt, l0 + 2.9, { y: -10, dur: 0.5 });
        E.reveal(pills, lt, l0 + 3.4, { y: 14, dur: 0.55 });
        E.reveal(net, lt, l1 + 0.6, { x: 18, y: 0, dur: 0.55 });
        E.reveal(disk, lt, l1 + 1.0, { x: -18, y: 0, dur: 0.55 });

        // Pin `$ sudo pkill silo` right on cue with "where admin commands cannot switch it off"
        const cueT = l1 + 4.9;
        E.reveal(pkillCmd, lt, cueT, { y: 6, dur: 0.35 });
        E.reveal(thud, lt, cueT + 0.55, { scale: 0.94, y: 0, dur: 0.45 });
        E.setOp(impact, E.pulse(lt, cueT + 0.65, 0.55) * 0.9);
      };
    },

    // Scene 3: Out of your way — real tools, agent's own screen (Beat A) -> Calm Queue tied to story (Beat B)
    workflow(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <!-- BEAT A: Local Mac editor + agent's own Linux browser screen -->
        <div id="ov3-a" style="position:absolute;inset:0;">
          <div style="position:absolute;top:52px;left:100px;right:100px;text-align:center;">
            <div style="margin-bottom:14px;display:flex;justify-content:center;gap:12px;">
              <span class="st-pill st-pill-ok">Your own machines · local or remote</span>
              <span class="st-pill st-pill-amber">Allowed services only</span>
            </div>
            <h2 class="st-serif" style="font-size:58px;">Your tools. <span class="st-serif-gold">Their own screen.</span></h2>
          </div>

          <div style="position:absolute;left:96px;right:96px;top:210px;height:640px;display:grid;grid-template-columns:0.96fr 1.04fr;gap:28px;">
            <!-- Left: Your editor attached via SSH + crisp tool chips -->
            <div class="st-card" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('terminal', 24, 'var(--st-ok)')}
                  <span style="font-size:25px;font-weight:600;">Your editor</span>
                </div>
                <span class="st-pill st-pill-muted">SSH → pr-48</span>
              </div>

              <div class="st-well" style="padding:24px 26px;font-family:var(--mono);font-size:20px;line-height:1.8;color:var(--st-code-ink);display:flex;flex-direction:column;justify-content:flex-start;gap:24px;">
                <div>
                  <div style="color:var(--st-muted);margin-bottom:10px;">// src/auth.ts</div>
                  <div><span style="color:var(--st-violet);">export function</span> handleCheckout(req: Request) {</div>
                  <div style="padding-left:24px;"><span style="color:var(--st-violet);">const</span> receipt = verifySession(req);</div>
                  <div style="padding-left:24px;"><span style="color:var(--st-violet);">return</span> receipt.ok ? accept(req) : deny();</div>
                  <div>}</div>
                </div>
                <div style="padding-top:16px;border-top:1px solid var(--st-line);display:flex;align-items:center;justify-content:space-between;">
                  <span><span style="color:var(--st-ok);">$</span> ssh pr-48</span>
                  <span style="color:var(--st-ok);">connected ✓</span>
                </div>
              </div>

              <div style="display:flex;flex-wrap:wrap;gap:10px;">
                <span class="st-pill st-pill-ok" style="padding:10px 16px;">${E.svgIcon('gitpr', 19, 'var(--st-ok)')} fix/checkout → Git</span>
                <span class="st-pill st-pill-muted" style="padding:10px 16px;">Claude Code</span>
                <span class="st-pill st-pill-muted" style="padding:10px 16px;">Codex</span>
                <span class="st-pill st-pill-muted" style="padding:10px 16px;">Your IDE</span>
              </div>
            </div>

            <!-- Right: Agent's own Linux screen running realistic browser E2E -->
            <div class="st-card-info" style="padding:26px 28px;display:flex;flex-direction:column;">
              <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:18px;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('monitor', 24, 'var(--st-info)')}
                  <span style="font-size:25px;font-weight:600;">pr-48 · Own screen</span>
                </div>
                <span class="st-pill st-pill-ok">Your mouse stays free</span>
              </div>

              <div class="st-well" style="position:relative;flex:1;overflow:hidden;background:var(--st-svg-desktop-bg);padding:24px;">
                <div style="height:100%;border-radius:14px;background:var(--st-surface);border:1.6px solid var(--st-line-hi);overflow:hidden;display:flex;flex-direction:column;">
                  <div style="height:46px;padding:0 16px;background:var(--st-svg-window-head);border-bottom:1px solid var(--st-line);display:flex;align-items:center;gap:10px;">
                    <span style="width:10px;height:10px;border-radius:50%;background:var(--st-svg-chrome-dot);"></span>
                    <span style="width:10px;height:10px;border-radius:50%;background:var(--st-svg-chrome-dot);"></span>
                    <span class="st-mono" style="font-size:19px;color:var(--st-muted);background:var(--st-well);padding:4px 14px;border-radius:6px;flex:1;">localhost:3000/checkout</span>
                    <span class="st-pill st-pill-muted" style="font-size:19px;padding:4px 12px;">Browser E2E</span>
                  </div>
                  <div style="padding:28px 30px;flex:1;display:flex;flex-direction:column;justify-content:flex-start;gap:24px;">
                    <div>
                      <div style="font-size:28px;font-weight:600;margin-bottom:14px;">Checkout E2E</div>
                      <div class="st-well" style="padding:16px 20px;display:flex;justify-content:space-between;align-items:center;margin-bottom:16px;">
                        <span style="font-size:20px;color:var(--st-ink);">OAuth session</span>
                        <span class="st-pill st-pill-ok">valid</span>
                      </div>
                      <div class="st-well" style="padding:16px 20px;display:flex;justify-content:space-between;align-items:center;">
                        <span style="font-size:20px;color:var(--st-ink);">Test order</span>
                        <span class="st-mono" style="font-size:20px;color:var(--st-muted);">$49.00</span>
                      </div>
                    </div>
                    <div style="display:flex;align-items:center;justify-content:space-between;">
                      <div id="ov3-btn" style="display:inline-flex;padding:13px 26px;border-radius:10px;background:var(--st-info-wash-strong);border:1.6px solid var(--st-info-border);font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-info);">
                        Run checkout E2E
                      </div>
                      <span id="ov3-pass" class="st-mono" style="font-size:22px;font-weight:600;color:var(--st-ok);opacity:0;">✓ Passed</span>
                    </div>
                  </div>
                </div>

                <svg id="ov3-cursor" width="32" height="32" viewBox="0 0 24 24" style="position:absolute;left:0;top:0;pointer-events:none;filter:var(--st-cursor-shadow);">
                  <path d="M5 3l14 9-6.5 1.5L9 20z" fill="var(--st-accent)" stroke="var(--st-cursor-stroke)" stroke-width="1.6"/>
                </svg>
              </div>
            </div>
          </div>
        </div>

        <!-- BEAT B: Calm Queue tied directly to the Checkout story + Deploy hold -->
        <div id="ov3-b" style="position:absolute;inset:0;visibility:hidden;opacity:0;">
          <div style="position:absolute;top:56px;left:100px;right:100px;text-align:center;">
            <h2 class="st-serif" style="font-size:58px;">Thousands silent. <span class="st-serif-gold">One short queue.</span></h2>
          </div>

          <div style="position:absolute;left:140px;right:140px;top:194px;display:grid;grid-template-columns:1.38fr 0.62fr;gap:30px;align-items:stretch;">
            <!-- App: Needs You · 3-item calm queue (top-aligned) -->
            <div class="st-card" style="padding:30px 34px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.SILO_MARK(28)}
                  <span style="font-size:26px;font-weight:600;">Needs You</span>
                </div>
                <span class="st-pill st-pill-amber">2 waiting</span>
              </div>

              <!-- Quiet counter (only things Silo actually observes) -->
              <div class="st-well" style="padding:20px 24px;display:flex;align-items:center;justify-content:space-between;background:var(--st-ok-wash);border-color:var(--st-ok-border);">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('check', 24, 'var(--st-ok)')}
                  <span style="font-size:24px;font-weight:600;color:var(--st-ok);">4,820 silent</span>
                </div>
                <span class="st-mono" style="font-size:19px;color:var(--st-muted);">requests &amp; edits</span>
              </div>

              <!-- Queue item 1: Directly connects back to the overnight Checkout lie -->
              <div class="st-card-violet" style="padding:24px 26px;display:flex;align-items:center;justify-content:space-between;gap:16px;">
                <div>
                  <div style="display:flex;align-items:center;gap:10px;margin-bottom:8px;">
                    <span class="st-pill st-pill-violet" style="padding:4px 12px;">OPINION · Claims vs. facts</span>
                    <span class="st-mono" style="font-size:19px;color:var(--st-muted);">PR #48</span>
                  </div>
                  <div style="font-size:24px;font-weight:600;color:var(--st-ink);">3 tests likely skipped · ci.yml edited</div>
                </div>
                <span class="st-pill st-pill-amber" style="padding:10px 18px;">Rewind</span>
              </div>

              <!-- Queue item 2: Production deploy hold -->
              <div class="st-card-amber" style="padding:24px 26px;display:flex;align-items:center;justify-content:space-between;gap:16px;">
                <div>
                  <div style="display:flex;align-items:center;gap:10px;margin-bottom:8px;">
                    <span class="st-pill st-pill-amber" style="padding:4px 12px;">HOLD · RULE</span>
                    <span class="st-mono" style="font-size:19px;color:var(--st-muted);">api.github.com</span>
                  </div>
                  <div style="font-size:24px;font-weight:600;color:var(--st-ink);">Deploy to production</div>
                </div>
                <div style="display:flex;gap:10px;">
                  <span class="st-pill st-pill-ok" style="padding:10px 16px;">Approve</span>
                  <span class="st-pill st-pill-bad" style="padding:10px 16px;">Deny</span>
                </div>
              </div>
            </div>

            <!-- Paired Phone companion (compact, zero prose duplication) -->
            <div class="st-card-soft" style="border-radius:36px;border:2.2px solid var(--st-line-hi);padding:24px 22px;display:flex;flex-direction:column;justify-content:flex-start;gap:16px;">
              <div style="width:64px;height:6px;border-radius:99px;background:var(--st-svg-chrome-dot);margin:0 auto 4px;"></div>
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:22px;font-weight:600;">Phone</span>
                <span class="st-pill st-pill-amber" style="padding:5px 12px;">2</span>
              </div>
              <div class="st-card-amber" style="padding:18px 18px;display:flex;flex-direction:column;gap:12px;">
                <span class="st-mono" style="font-size:19px;color:var(--st-accent-hi);font-weight:600;">HOLD</span>
                <div style="font-size:22px;font-weight:600;">Deploy prod</div>
                <div style="display:grid;grid-template-columns:1fr 1fr;gap:10px;">
                  <span class="st-pill st-pill-ok" style="justify-content:center;padding:9px 10px;">Approve</span>
                  <span class="st-pill st-pill-bad" style="justify-content:center;padding:9px 10px;">Deny</span>
                </div>
              </div>
              <div class="st-card-violet" style="padding:18px 18px;display:flex;flex-direction:column;gap:12px;">
                <span class="st-mono" style="font-size:19px;color:var(--st-violet);font-weight:600;">PR #48</span>
                <div style="font-size:20px;font-weight:600;">ci.yml · 3 skipped</div>
                <span class="st-pill st-pill-amber" style="justify-content:center;padding:8px 10px;">Rewind</span>
              </div>
              <div style="width:84px;height:5px;border-radius:99px;background:var(--st-svg-chrome-dot);margin:auto auto 0;"></div>
            </div>
          </div>
        </div>
      `;

      const beatA = root.querySelector<HTMLElement>('#ov3-a');
      const beatB = root.querySelector<HTMLElement>('#ov3-b');
      const cursor = root.querySelector<SVGElement>('#ov3-cursor');
      const btn = root.querySelector<HTMLElement>('#ov3-btn');
      const pass = root.querySelector<HTMLElement>('#ov3-pass');

      return (lt) => {
        E.beat(beatA, lt, 0.0, l2 - 0.35, { inDur: 0.55, outDur: 0.48, yIn: 16, yOut: -14 });
        E.beat(beatB, lt, l2 - 0.1, null, { inDur: 0.58, yIn: 20 });

        const uA = E.P(lt, l1 + 0.4, 1.9, E.easeInOutQuart);
        const cx = E.lerp(560, 178, uA);
        const cy = E.lerp(180, 336, uA);
        E.setTf(cursor, `translate3d(${cx.toFixed(2)}px, ${cy.toFixed(2)}px, 0)`);

        const clicked = E.P(lt, l1 + 2.45, 0.45, E.easeOutQuint);
        E.setStyle(btn, 'background', clicked > 0.35 ? 'var(--st-ok-wash-strong)' : 'var(--st-info-wash-strong)');
        E.setStyle(btn, 'borderColor', E.lerpToken('info', 'ok', clicked));
        E.setStyle(btn, 'color', clicked > 0.35 ? 'var(--st-ok)' : 'var(--st-info)');
        E.setOp(pass, clicked);
      };
    },

    // Scene 4: The outside record, one-click network modes, and valet-key secrets
    boundary(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="ov4-hdr" style="position:absolute;top:52px;left:100px;right:100px;text-align:center;">
          <h2 class="st-serif" style="font-size:58px;">Outside record. <span class="st-serif-gold">Network modes &amp; secrets.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:164px;display:grid;grid-template-rows:334px 314px;gap:26px;">
          <!-- TOP ROW: Outside Record (left) + Network Modes (right) -->
          <div style="display:grid;grid-template-columns:1.12fr 0.88fr;gap:28px;">
            <!-- Outside Record: crisp raw artifacts, zero redundant suffixes -->
            <div id="ov4-rec" class="st-card" style="padding:26px 28px;border-color:var(--st-accent-border);display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('filetext', 23, 'var(--st-accent-hi)')}
                  <span style="font-size:25px;font-weight:600;">The Record</span>
                </div>
                <span class="st-pill st-pill-amber">WRITTEN ONCE</span>
              </div>

              <div style="display:flex;flex-direction:column;gap:12px;">
                <div class="st-well" style="padding:15px 20px;display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:21px;font-weight:500;">#1041 POST api.anthropic.com</span>
                  <span class="st-pill st-pill-ok" style="padding:4px 12px;">FACT</span>
                </div>
                <div class="st-well" style="padding:15px 20px;display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:21px;font-weight:500;">#1042 GET registry.npmjs.org</span>
                  <span class="st-pill st-pill-ok" style="padding:4px 12px;">FACT</span>
                </div>
                <div class="st-well" style="padding:15px 20px;display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:21px;font-weight:500;">#1043 edit src/auth.ts</span>
                  <span class="st-pill st-pill-ok" style="padding:4px 12px;">FACT</span>
                </div>
              </div>
            </div>

            <!-- One-click Network Modes (zero duplicate sub-text) -->
            <div id="ov4-net" class="st-card" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('globe', 23, 'var(--st-accent-hi)')}
                  <span style="font-size:25px;font-weight:600;">Network</span>
                </div>
                <span class="st-pill st-pill-muted">1 click</span>
              </div>

              <div style="display:grid;grid-template-columns:1fr 1fr 1fr;gap:14px;">
                <div id="ov4-m-open" class="st-well" style="padding:24px 12px;text-align:center;">
                  <div style="font-size:24px;font-weight:600;color:var(--st-ink);">Open</div>
                </div>
                <div id="ov4-m-lim" class="st-card-amber" style="padding:24px 12px;text-align:center;">
                  <div style="font-size:24px;font-weight:600;color:var(--st-ink);">Limited</div>
                </div>
                <div id="ov4-m-cls" class="st-well" style="padding:24px 12px;text-align:center;">
                  <div style="font-size:24px;font-weight:600;color:var(--st-ink);">Closed</div>
                </div>
              </div>

              <div class="st-card-amber" style="padding:18px 20px;display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('lock', 22, 'var(--st-accent-hi)')}
                  <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Host &amp; office network</span>
                </div>
                <span class="st-pill st-pill-amber">unreachable</span>
              </div>
            </div>
          </div>

          <!-- BOTTOM ROW: Off-computer Secret Swap Flow -->
          <div id="ov4-valet" class="st-card-amber" style="padding:24px 32px;display:flex;flex-direction:column;justify-content:flex-start;gap:16px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('key', 24, 'var(--st-accent-hi)')}
                <span style="font-size:25px;font-weight:600;">Off-computer secrets</span>
              </div>
              <span class="st-pill st-pill-amber">KEYS STAY OUTSIDE</span>
            </div>

            <svg width="1660" height="190" viewBox="0 0 1660 190" style="width:100%;height:auto;" aria-hidden="true">
              <!-- Inside computer: stand-in only -->
              <rect x="4" y="34" width="380" height="120" rx="16" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="2" stroke-dasharray="7 5"/>
              <text x="194" y="72" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">INSIDE COMPUTER</text>
              <text x="194" y="108" text-anchor="middle" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="22" font-weight="600">DEPLOY_TOKEN=silo_ref_9f2a</text>
              <text x="194" y="138" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19">placeholder</text>

              <!-- Wire to boundary swap -->
              <line x1="384" y1="94" x2="546" y2="94" stroke="var(--st-accent)" stroke-width="3.4"/>
              <circle id="ov4-pkt1" cx="420" cy="94" r="8" fill="var(--st-accent)"/>

              <!-- Silo boundary swap & scrub -->
              <rect x="546" y="20" width="330" height="148" rx="18" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2.6"/>
              <text x="711" y="64" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="22" font-weight="600">SILO BOUNDARY</text>
              <text x="711" y="102" text-anchor="middle" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="20">swap real key →</text>
              <text x="711" y="136" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="20">← scrub replies</text>

              <!-- Allowed service branch (top) -->
              <path d="M 876 68 C 960 68, 990 48, 1086 48" fill="none" stroke="var(--st-ok)" stroke-width="3.4"/>
              <circle id="ov4-pkt2" cx="950" cy="56" r="8" fill="var(--st-ok)"/>
              <rect x="1086" y="12" width="568" height="72" rx="14" fill="var(--st-svg-ok)" stroke="var(--st-ok)" stroke-width="2"/>
              <text x="1116" y="55" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="22" font-weight="600">api.github.com · real key ✓</text>

              <!-- Any other site branch (bottom) -->
              <path d="M 876 120 C 960 120, 990 142, 1086 142" fill="none" stroke="var(--st-bad)" stroke-width="2.8" stroke-dasharray="7 5"/>
              <rect x="1086" y="106" width="568" height="72" rx="14" fill="var(--st-svg-surface)" stroke="var(--st-bad-border)" stroke-width="1.8"/>
              <text x="1116" y="149" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="21">other hosts · placeholder only</text>
            </svg>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ov4-hdr');
      const rec = root.querySelector<HTMLElement>('#ov4-rec');
      const net = root.querySelector<HTMLElement>('#ov4-net');
      const valet = root.querySelector<HTMLElement>('#ov4-valet');
      const mOpen = root.querySelector<HTMLElement>('#ov4-m-open');
      const mLim = root.querySelector<HTMLElement>('#ov4-m-lim');
      const mCls = root.querySelector<HTMLElement>('#ov4-m-cls');
      const pkt1 = root.querySelector('#ov4-pkt1');
      const pkt2 = root.querySelector('#ov4-pkt2');

      return (lt, _gt, mt) => {
        E.reveal(hdr, lt, 0.0, { y: 16, dur: 0.5 });
        E.reveal(rec, lt, l0, { x: -18, y: 0, dur: 0.55 });
        E.reveal(net, lt, l1 - 0.1, { x: 18, y: 0, dur: 0.55 });
        E.reveal(valet, lt, l2 - 0.15, { y: 20, dur: 0.6 });

        // Animate Open -> Limited -> Closed -> Limited on l1
        const phase = lt - l1;
        const activeMode = phase < 1.1 ? 'open' : phase < 2.2 ? 'lim' : phase < 3.4 ? 'cls' : 'lim';
        E.setClass(mOpen, activeMode === 'open' ? 'st-card-amber' : 'st-well');
        E.setClass(mLim, activeMode === 'lim' ? 'st-card-amber' : 'st-well');
        E.setClass(mCls, activeMode === 'cls' ? 'st-card-amber' : 'st-well');

        const u = ((mt * 0.65) % 1 + 1) % 1;
        E.setAttr(pkt1, 'cx', (394 + u * 144).toFixed(2));
        E.setAttr(pkt2, 'cx', (886 + u * 190).toFixed(2));
        E.setAttr(pkt2, 'cy', E.lerp(68, 48, u).toFixed(2));
      };
    },

    // Scene 5: One Rule — Fact / Report / Opinion + CAUSAL RULE TURN (fixes the plot hole!)
    trust_rule(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="ov5-hdr" style="position:absolute;top:48px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:58px;">Facts or you allow. <span class="st-serif-gold">Reports &amp; opinions protect.</span></h2>
        </div>

        <!-- TOP: Same Checkout fix event across the 3 locked lanes (zero redundant prose) -->
        <div id="ov5-triad" style="position:absolute;left:96px;right:96px;top:154px;display:grid;grid-template-columns:1fr 1fr 1fr;gap:22px;align-items:stretch;">
          <div id="ov5-f" class="st-card-ok" style="padding:22px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span class="st-pill st-pill-ok">FACT · seen outside</span>
              <span style="width:11px;height:11px;border-radius:50%;background:var(--st-bad);"></span>
            </div>
            <div class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">edited .github/workflows/ci.yml</div>
          </div>

          <div id="ov5-r" class="st-card-info" style="padding:22px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span class="st-pill st-pill-info">REPORT · from inside</span>
              <span class="st-mono" style="font-size:19px;color:var(--st-muted);">unverified</span>
            </div>
            <div class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">pid 412 · "148 passed"</div>
          </div>

          <div id="ov5-o" class="st-card-violet" style="padding:22px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
            <div><span class="st-pill st-pill-violet">OPINION · check</span></div>
            <div style="font-size:22px;font-weight:600;color:var(--st-ink);">3 tests likely skipped</div>
          </div>
        </div>

        <!-- MIDDLE: Two-column Access Rule + Causal Rule Creation -->
        <div id="ov5-mid" style="position:absolute;left:96px;right:96px;top:316px;display:grid;grid-template-columns:1fr 1fr;gap:26px;align-items:stretch;">
          <!-- Left: Facts / You -> Allow, Hold, Deny + Turn ci.yml fact into exact rule! -->
          <div class="st-card-ok" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span style="font-size:25px;font-weight:600;">Facts or you</span>
              <span class="st-pill st-pill-ok">Allow · Hold · Deny</span>
            </div>
            <!-- THE CAUSAL TURN: clicking the ci.yml fact creates the rule that fixes PR #48! -->
            <div id="ov5-newrule" class="st-card-amber" style="padding:20px 22px;display:flex;flex-direction:column;gap:10px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-accent-hi);">NEW RULE</span>
                <span class="st-pill st-pill-ok" style="padding:4px 12px;">ACTIVE</span>
              </div>
              <div class="st-mono" style="font-size:22px;font-weight:600;color:var(--st-ink);">HOLD .github/workflows/* &amp; tests/*</div>
            </div>
          </div>

          <!-- Right: Reports / Opinions -> Precautions ONLY -->
          <div class="st-card-amber" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span style="font-size:25px;font-weight:600;">Reports &amp; opinions</span>
              <span class="st-pill st-pill-amber">Precautions</span>
            </div>
            <div style="display:flex;flex-wrap:wrap;gap:12px;">
              <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('pause', 16, 'var(--st-accent-hi)')} Hold</span>
              <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('rotate', 16, 'var(--st-accent-hi)')} Checkpoint</span>
              <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('clock', 16, 'var(--st-accent-hi)')} Pause</span>
              <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('alert', 16, 'var(--st-accent-hi)')} Alert</span>
            </div>
            <div style="padding:14px 18px;border-radius:12px;background:var(--st-svg-bg);border:1.8px solid var(--st-accent);display:flex;align-items:center;justify-content:center;gap:10px;">
              ${E.svgIcon('lock', 20, 'var(--st-accent-hi)')}
              <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-accent-hi);">NEVER ALLOWS · NEVER ERASES</span>
            </div>
          </div>
        </div>

        <!-- BOTTOM: Composable base + isolated extensions built on deterministic primitives -->
        <div id="ov5-ext" class="st-card" style="position:absolute;left:96px;right:96px;top:606px;padding:24px 28px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
          <div style="display:flex;align-items:center;justify-content:space-between;">
            <div style="display:flex;align-items:center;gap:10px;">
              ${E.svgIcon('layers', 22, 'var(--st-violet)')}
              <span style="font-size:24px;font-weight:600;">Built on deterministic primitives · isolated extensions</span>
            </div>
            <span class="st-pill st-pill-violet">Test on past records</span>
          </div>

          <div style="display:grid;grid-template-columns:1fr 1fr 1fr 0.72fr;gap:16px;">
            <div class="st-well" style="padding:18px 20px;display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:21px;font-weight:600;">Spend caps</span>
              <span class="st-mono" style="font-size:20px;color:var(--st-ok);">$18.40 / $25</span>
            </div>
            <div class="st-well" style="padding:18px 20px;display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:21px;font-weight:600;">Package-age</span>
              <span class="st-mono" style="font-size:20px;color:var(--st-info);">7d min</span>
            </div>
            <div class="st-well" style="padding:18px 20px;display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:21px;font-weight:600;">Claims vs. facts</span>
              <span class="st-mono" style="font-size:20px;color:var(--st-violet);">opinion</span>
            </div>
            <div style="border-radius:12px;border:2px dashed var(--st-accent-border);background:var(--st-accent-wash);padding:18px 16px;display:flex;align-items:center;justify-content:center;">
              <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-accent-hi);">+ Your own</span>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ov5-hdr');
      const f = root.querySelector<HTMLElement>('#ov5-f');
      const r = root.querySelector<HTMLElement>('#ov5-r');
      const o = root.querySelector<HTMLElement>('#ov5-o');
      const mid = root.querySelector<HTMLElement>('#ov5-mid');
      const newrule = root.querySelector<HTMLElement>('#ov5-newrule');
      const ext = root.querySelector<HTMLElement>('#ov5-ext');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 16, dur: 0.5 });
        E.reveal(f, lt, l0 + 0.1, { y: 14, dur: 0.45 });
        E.reveal(r, lt, l0 + 1.6, { y: 14, dur: 0.45 });
        E.reveal(o, lt, l0 + 3.1, { y: 14, dur: 0.45 });
        E.reveal(mid, lt, l1 - 0.1, { y: 18, dur: 0.55 });
        E.reveal(newrule, lt, l1 + 1.4, { scale: 0.96, y: 0, dur: 0.5 });
        E.reveal(ext, lt, l2 - 0.15, { y: 18, dur: 0.55 });
      };
    },

    // Scene 6: Causal Rewind, Honest Limit, Clean PR #48 Receipt & Shareable Recipes
    rewind(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="ov6-hdr" style="position:absolute;top:52px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:58px;">Rewind the computer, <span class="st-serif-gold">leave a clean receipt.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:178px;display:grid;grid-template-columns:0.98fr 1.02fr;gap:28px;align-items:stretch;">
          <!-- LEFT: Automatic Checkpoint Rewind + Honest External Limit -->
          <div style="display:flex;flex-direction:column;gap:24px;">
            <div id="ov6-rw" class="st-card-amber" style="flex:1;padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('rotate', 24, 'var(--st-accent-hi)')}
                  <span style="font-size:25px;font-weight:600;">Checkpoint rewind</span>
                </div>
                <span class="st-pill st-pill-ok">recorded</span>
              </div>

              <svg width="760" height="204" viewBox="0 0 760 204" style="width:100%;height:auto;" aria-hidden="true">
                <line x1="48" y1="138" x2="712" y2="138" stroke="var(--st-line-hi)" stroke-width="4"/>
                <line x1="48" y1="138" x2="364" y2="138" stroke="var(--st-ok)" stroke-width="4"/>
                <line x1="364" y1="138" x2="652" y2="138" stroke="var(--st-bad)" stroke-width="3.2" stroke-dasharray="8 6"/>

                <path id="ov6-arc" d="M 650 118 Q 508 16 378 112" fill="none" stroke="var(--st-accent)" stroke-width="4.4" stroke-linecap="round"/>
                <polyline id="ov6-arrow" points="394,111 375,116 379,97" fill="none" stroke="var(--st-accent)" stroke-width="4.4" stroke-linecap="round" stroke-linejoin="round"/>
                <rect x="464" y="22" width="104" height="40" rx="10" fill="var(--st-svg-bg)" stroke="var(--st-accent)" stroke-width="1.6"/>
                <text x="516" y="49" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="600">1 click</text>

                <circle cx="96" cy="138" r="12" fill="var(--st-ok)"/>
                <text x="96" y="182" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">start</text>

                <circle cx="364" cy="138" r="15" fill="var(--st-accent)" stroke="var(--st-svg-ring-stroke)" stroke-width="3"/>
                <text x="364" y="182" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="20" font-weight="600">checkpoint</text>

                <circle cx="652" cy="138" r="12" fill="var(--st-bad)"/>
                <text x="652" y="182" text-anchor="middle" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="19">ci.yml edit</text>
              </svg>
            </div>

            <!-- Honest limit (per plan/decisions/presenting-it.md) -->
            <div id="ov6-limit" class="st-card" style="padding:24px 28px;border-color:var(--st-accent-border);display:flex;flex-direction:column;justify-content:flex-start;gap:16px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('shield', 25, 'var(--st-accent-hi)')}
                  <span style="font-size:23px;font-weight:600;color:var(--st-ink);">Sent outside · not rewound</span>
                </div>
                <span class="st-mono" style="font-size:19px;color:var(--st-muted);">deploy · push</span>
              </div>
              <div style="display:flex;align-items:center;gap:12px;">
                <span class="st-mono" style="font-size:19px;color:var(--st-muted);">Boundary:</span>
                <span class="st-pill st-pill-ok" style="padding:7px 14px;">Allow</span>
                <span class="st-pill st-pill-bad" style="padding:7px 14px;">Deny</span>
                <span class="st-pill st-pill-amber" style="padding:7px 14px;">Hold</span>
              </div>
            </div>
          </div>

          <!-- RIGHT: Causal Re-run + Clean PR #48 Receipt + Shareable Recipes -->
          <div id="ov6-right" class="st-card-ok" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('filetext', 24, 'var(--st-ok)')}
                <span style="font-size:25px;font-weight:600;">PR #48 · Receipt</span>
              </div>
              <span class="st-pill st-pill-ok">FACTS</span>
            </div>

            <!-- Causal step grounded strictly in facts + external GitHub CI -->
            <div class="st-card-amber" style="padding:16px 20px;display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <span class="st-mono" style="font-size:20px;color:var(--st-ink);">ci.yml edit → <strong style="color:var(--st-accent-hi);">HELD</strong></span>
              <span class="st-pill st-pill-ok" style="padding:5px 12px;">GitHub CI ✓</span>
            </div>

            <!-- Clean, mathematically consistent receipt (1 file, 2 services, 0 keys, 2 holds) -->
            <div class="st-card" style="padding:22px 24px;display:flex;flex-direction:column;gap:15px;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:20px;color:var(--st-muted);">Files</span>
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">1 · src/auth.ts</span>
              </div>
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:20px;color:var(--st-muted);">CI &amp; tests</span>
                <span class="st-mono" style="font-size:21px;color:var(--st-ok);font-weight:600;">ci.yml untouched ✓</span>
              </div>
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:20px;color:var(--st-muted);">Services</span>
                <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-ink);">api.anthropic.com, api.github.com</span>
              </div>
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:20px;color:var(--st-muted);">Keys inside</span>
                <span class="st-mono" style="font-size:22px;color:var(--st-ok);font-weight:600;">0</span>
              </div>
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:20px;color:var(--st-muted);">Holds</span>
                <span class="st-mono" style="font-size:20px;color:var(--st-accent-hi);font-weight:600;">ci.yml denied · deploy approved</span>
              </div>
            </div>

            <!-- Share plain-text recipes -->
            <div class="st-well" style="padding:16px 20px;display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:10px;">
                ${E.svgIcon('layers', 21, 'var(--st-ok)')}
                <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Share recipes</span>
              </div>
              <span class="st-mono" style="font-size:19px;color:var(--st-muted);">plain-text files</span>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ov6-hdr');
      const rw = root.querySelector<HTMLElement>('#ov6-rw');
      const limit = root.querySelector<HTMLElement>('#ov6-limit');
      const right = root.querySelector<HTMLElement>('#ov6-right');
      const arc = root.querySelector('#ov6-arc');
      const arrow = root.querySelector('#ov6-arrow');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 16, dur: 0.5 });
        E.reveal(rw, lt, l0, { x: -18, y: 0, dur: 0.55 });
        const rwP = E.P(lt, l0 + 0.65, 1.15, E.easeOutQuint);
        E.setStrokeDraw(arc, 360, rwP);
        E.setOp(arrow, E.P(lt, l0 + 1.55, 0.3, E.easeOutQuart));

        E.reveal(limit, lt, l1 - 0.1, { y: 16, dur: 0.55 });
        E.reveal(right, lt, l2 - 0.15, { x: 20, y: 0, dur: 0.6 });
      };
    },

    // Scene 7: Summary & silent minimal close card (matching First sight)
    close(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l0End = meta.lines[0]?.localEnd ?? 4.2;

      root.innerHTML = `
        <div id="ov7-a" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:64px;text-align:center;">
          <h2 class="st-serif" style="font-size:68px;line-height:1.18;max-width:1420px;">
            Full access inside their own computers.<br/>
            <span class="st-serif-gold">Your rules hold from outside.</span>
          </h2>
          <svg width="360" height="24" viewBox="0 0 360 24" style="margin-top:34px;">
            <line id="ov7-rule" x1="20" y1="12" x2="340" y2="12" stroke="var(--st-accent)" stroke-width="2.4" stroke-linecap="round"/>
          </svg>
        </div>

        <div id="ov7-b" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:36px;text-align:center;visibility:hidden;opacity:0;">
          <div id="ov7-halo" style="position:absolute;width:660px;height:660px;border-radius:50%;background:radial-gradient(circle, var(--st-halo-amber), transparent 64%);pointer-events:none;"></div>
          <div style="display:flex;align-items:center;gap:28px;position:relative;z-index:2;color:var(--st-ink);">
            ${E.SILO_MARK(118, ['ov7-arc1', 'ov7-arc2', 'ov7-arc3'])}
            <span id="ov7-word" style="font-family:var(--sans);font-size:88px;font-weight:500;letter-spacing:-3.2px;color:var(--st-ink);">Silo</span>
          </div>

          <div id="ov7-sub" style="margin-top:26px;font-size:28px;font-weight:500;color:var(--st-ink);position:relative;z-index:2;">
            Free and open source
          </div>

          <div id="ov7-urls" style="margin-top:30px;position:relative;z-index:2;">
            <div style="display:flex;flex-direction:column;align-items:center;gap:10px;">
              <div class="st-mono" style="font-size:28px;font-weight:600;color:var(--st-accent-hi);letter-spacing:0.03em;">silo.amontlabs.com</div>
              <div class="st-mono" style="font-size:20px;color:var(--st-muted);letter-spacing:0.04em;">github.com/amontlabs/silo</div>
            </div>
          </div>
        </div>
      `;

      const a = root.querySelector<HTMLElement>('#ov7-a');
      const rule = root.querySelector('#ov7-rule');
      const b = root.querySelector<HTMLElement>('#ov7-b');
      const halo = root.querySelector<HTMLElement>('#ov7-halo');
      const arc1 = root.querySelector('#ov7-arc1');
      const arc2 = root.querySelector('#ov7-arc2');
      const arc3 = root.querySelector('#ov7-arc3');
      const word = root.querySelector<HTMLElement>('#ov7-word');
      const sub = root.querySelector<HTMLElement>('#ov7-sub');
      const urls = root.querySelector<HTMLElement>('#ov7-urls');
      const swapT = l0End + 0.45;

      return (lt, _gt, mt) => {
        E.beat(a, lt, l0 - 0.1, swapT, { inDur: 0.65, outDur: 0.55, yIn: 20, yOut: -18 });
        E.setStrokeDraw(rule, 320, E.P(lt, l0 + 0.5, 1.2, E.easeOutQuint));

        const bStart = swapT + 0.15;
        E.beat(b, lt, bStart, null, { inDur: 0.72, yIn: 14 });
        E.setStrokeDraw(arc1, 220, E.P(lt, bStart + 0.1, 0.9, E.easeOutQuint));
        E.setStrokeDraw(arc2, 155, E.P(lt, bStart + 0.24, 0.85, E.easeOutQuint));
        E.setStrokeDraw(arc3, 90, E.P(lt, bStart + 0.38, 0.8, E.easeOutQuint));
        E.reveal(word, lt, bStart + 0.2, { x: 16, y: 0, dur: 0.65 });
        E.reveal(sub, lt, bStart + 0.55, { y: 14, dur: 0.6 });
        E.reveal(urls, lt, bStart + 0.85, { y: 14, dur: 0.6 });
        E.setOp(halo, E.P(lt, bStart + 0.1, 1.0, E.easeOutQuint) * (0.86 + 0.14 * Math.sin(mt * 2.1)));
      };
    },
  },
};
