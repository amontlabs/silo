import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

const LS = (meta: SceneMeta, i: number) => (meta.lines[i] ? meta.lines[i].localStart : 0);
const LE = (meta: SceneMeta, i: number) => (meta.lines[i] ? meta.lines[i].localEnd : meta.duration);
const LF = (meta: SceneMeta, i: number, frac: number) => LS(meta, i) + (LE(meta, i) - LS(meta, i)) * frac;

export const ARCHITECTURE_TIMELINE: TimelineData = {
  title: 'Silo · Technical overview',
  scenes: [
    {
      index: 0,
      id: 'proofs',
      title: 'Four boundary proofs',
      start: 0,
      end: 23.77,
      duration: 23.77,
      lines: [
        {
          index: 0,
          text: 'Assume prompt injection or a hostile install script gets root inside the computer. Watch four things happen when root tests the edge.',
          start: 0.35,
          end: 8.83,
          localStart: 0.35,
          localEnd: 8.83,
          duration: 8.48,
        },
        {
          index: 1,
          text: 'Reading .env returns a placeholder, never your API key.',
          start: 9.31,
          end: 13.39,
          localStart: 9.31,
          localEnd: 13.39,
          duration: 4.08,
        },
        {
          index: 2,
          text: 'Probing your host gateway or VPN is refused.',
          start: 13.79,
          end: 16.83,
          localStart: 13.79,
          localEnd: 16.83,
          duration: 3.04,
        },
        {
          index: 3,
          text: 'A deploy call holds at the edge for approval.',
          start: 17.15,
          end: 19.91,
          localStart: 17.15,
          localEnd: 19.91,
          duration: 2.76,
        },
        {
          index: 4,
          text: 'Deleting the source folder rewinds in one click.',
          start: 20.11,
          end: 23.07,
          localStart: 20.11,
          localEnd: 23.07,
          duration: 2.96,
        },
      ],
    },
    {
      index: 1,
      id: 'separation',
      title: 'The 3-part architecture',
      start: 23.77,
      end: 59.23,
      duration: 35.46,
      lines: [
        {
          index: 0,
          text: 'Three parts enforce this. First, an untrusted VM with root inside: Linux on libkrun, or macOS on Apple\'s Virtualization framework, up to Apple\'s two-VM macOS cap.',
          start: 24.05,
          end: 36.29,
          localStart: 0.28,
          localEnd: 12.52,
          duration: 12.24,
        },
        {
          index: 1,
          text: 'Second, one dedicated helper per computer owns the VM, network stack, disk hook, per-VM certificate key, and your API keys. A helper crash stops its VM.',
          start: 36.69,
          end: 47.97,
          localStart: 12.92,
          localEnd: 24.2,
          duration: 11.28,
        },
        {
          index: 2,
          text: 'Third, one engine compiles rules to helpers, so restarts drop zero connections.',
          start: 48.21,
          end: 53.57,
          localStart: 24.44,
          localEnd: 29.8,
          duration: 5.36,
        },
        {
          index: 3,
          text: 'Everything crosses two edges the helper owns, the network edge and the disk edge.',
          start: 53.73,
          end: 58.53,
          localStart: 29.96,
          localEnd: 34.76,
          duration: 4.8,
        },
      ],
    },
    {
      index: 2,
      id: 'network',
      title: 'Zoom 1: Network edge',
      start: 59.23,
      end: 103.73,
      duration: 44.5,
      lines: [
        {
          index: 0,
          text: 'Zoom one, the network edge. It always blocks your host, local LAN, VPN, and cloud metadata, even in open mode.',
          start: 59.51,
          end: 67.83,
          localStart: 0.28,
          localEnd: 8.6,
          duration: 8.32,
        },
        {
          index: 1,
          text: 'Limited mode uses boundary DNS, matches SNI, and blocks raw IPs and ECH.',
          start: 68.23,
          end: 74.15,
          localStart: 9,
          localEnd: 14.92,
          duration: 5.92,
        },
        {
          index: 2,
          text: 'Selective TLS terminates only for model providers, secret hosts, and named registries, with a per-VM key outside. Other traffic stays unread. HTTP 3 over UDP and certificate errors fail closed.',
          start: 74.63,
          end: 88.87,
          localStart: 15.4,
          localEnd: 29.64,
          duration: 14.24,
        },
        {
          index: 3,
          text: 'Your API keys stay outside. The helper validates the host, swaps the header, and scrubs replies. Other hosts get nothing.',
          start: 89.03,
          end: 97.11,
          localStart: 29.8,
          localEnd: 37.88,
          duration: 8.08,
        },
        {
          index: 4,
          text: 'Holds bind calls using Silo-held keys, while signing and SSH keys stay separate.',
          start: 97.51,
          end: 103.03,
          localStart: 38.28,
          localEnd: 43.8,
          duration: 5.52,
        },
      ],
    },
    {
      index: 3,
      id: 'disk',
      title: 'Zoom 2: Disk edge',
      start: 103.73,
      end: 143.75,
      duration: 40.02,
      lines: [
        {
          index: 0,
          text: 'Zoom two, the disk edge. Shared folders are slow and break Docker, so the helper watches disk writes outside.',
          start: 104.01,
          end: 111.61,
          localStart: 0.28,
          localEnd: 7.88,
          duration: 7.6,
        },
        {
          index: 1,
          text: 'On Linux, libkrun tracks the ext4 journal and dirty-block map for real writes and renames.',
          start: 111.93,
          end: 118.33,
          localStart: 8.2,
          localEnd: 14.6,
          duration: 6.4,
        },
        {
          index: 2,
          text: 'On macOS, NBD tracks live APFS commits and delta checkpoints, falling back to APFS clones.',
          start: 118.49,
          end: 125.29,
          localStart: 14.76,
          localEnd: 21.56,
          duration: 6.8,
        },
        {
          index: 3,
          text: 'A Linux process ring streams processes as reports that rules cannot read.',
          start: 125.61,
          end: 130.25,
          localStart: 21.88,
          localEnd: 26.52,
          duration: 4.64,
        },
        {
          index: 4,
          text: 'Raw block writes without journal commits trigger an outside mismatch: checkpoint, pause, and alert.',
          start: 130.57,
          end: 136.69,
          localStart: 26.84,
          localEnd: 32.96,
          duration: 6.12,
        },
        {
          index: 5,
          text: 'Copy-before-write checkpoints rewind a stopped disk in one click. Holds guard external calls.',
          start: 136.89,
          end: 143.05,
          localStart: 33.16,
          localEnd: 39.32,
          duration: 6.16,
        },
      ],
    },
    {
      index: 4,
      id: 'spine',
      title: 'Zoom 3: Core and extensions',
      start: 143.75,
      end: 177.05,
      duration: 33.3,
      lines: [
        {
          index: 0,
          text: 'Zoom three, core and extensions. A pure Zig core with zero I/O holds only domain-agnostic primitives: VMs, record, rules, swap, and checkpoints.',
          start: 144.03,
          end: 156.03,
          localStart: 0.28,
          localEnd: 12.28,
          duration: 12,
        },
        {
          index: 1,
          text: 'One trust rule governs everything. Facts or you allow, deny, or hold. Reports and opinions only hold, checkpoint, pause, or alert, with no grant path.',
          start: 156.51,
          end: 167.75,
          localStart: 12.76,
          localEnd: 24,
          duration: 11.24,
        },
        {
          index: 2,
          text: 'Extensions sit above. Rule-only ones need no VM. Stateful ones use least-privilege VMs and replay past records first.',
          start: 167.95,
          end: 176.35,
          localStart: 24.2,
          localEnd: 32.6,
          duration: 8.4,
        },
      ],
    },
    {
      index: 5,
      id: 'workflow',
      title: 'Day-one workflow and config',
      start: 177.05,
      end: 194.35,
      duration: 17.3,
      lines: [
        {
          index: 0,
          text: 'Daily use stays simple. Start a computer, attach from VS Code over SSH with agent forwarding off, and push through Git with tokens swapped at the edge.',
          start: 177.33,
          end: 187.29,
          localStart: 0.28,
          localEnd: 10.24,
          duration: 9.96,
        },
        {
          index: 1,
          text: 'Four lines outside your repo pick the base, limit the network, bind a secret, and hold deploys.',
          start: 187.57,
          end: 193.65,
          localStart: 10.52,
          localEnd: 16.6,
          duration: 6.08,
        },
      ],
    },
    {
      index: 6,
      id: 'verify',
      title: 'Fault simulation and fail-closed',
      start: 194.35,
      end: 214.21,
      duration: 19.86,
      lines: [
        {
          index: 0,
          text: 'With zero I/O, a deterministic fault simulator drives the real Zig core across helper crashes, dropped facts, and lying reports, plus fuzzing and hostile-guest tests.',
          start: 194.63,
          end: 205.67,
          localStart: 0.28,
          localEnd: 11.32,
          duration: 11.04,
        },
        {
          index: 1,
          text: 'Every edge fails closed: helper crashes stop the VM, certificate errors block traffic, and hold timeouts deny.',
          start: 205.75,
          end: 213.51,
          localStart: 11.4,
          localEnd: 19.16,
          duration: 7.76,
        },
      ],
    },
    {
      index: 7,
      id: 'close',
      title: 'Summary',
      start: 214.21,
      end: 226.53,
      duration: 12.32,
      lines: [
        {
          index: 0,
          text: 'Full root inside an isolated computer, deterministic mechanisms outside, verified under fault simulation.',
          start: 214.49,
          end: 222.01,
          localStart: 0.28,
          localEnd: 7.8,
          duration: 7.52,
        },
      ],
    },
  ],
  totalDuration: 226.53,
  audioDuration: 226.98,
};

export const ARCHITECTURE_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.35,
    end: 5.71,
    text: 'Assume prompt injection or a hostile install script gets root inside the computer.',
  },
  {
    index: 2,
    start: 6.03,
    end: 8.83,
    text: 'Watch four things happen when root tests the edge.',
  },
  {
    index: 3,
    start: 9.31,
    end: 13.39,
    text: 'Reading .env returns a placeholder, never your API key.',
  },
  {
    index: 4,
    start: 13.79,
    end: 16.83,
    text: 'Probing your host gateway or VPN is refused.',
  },
  {
    index: 5,
    start: 17.15,
    end: 19.91,
    text: 'A deploy call holds at the edge for approval.',
  },
  {
    index: 6,
    start: 20.11,
    end: 23.07,
    text: 'Deleting the source folder rewinds in one click.',
  },
  {
    index: 7,
    start: 24.05,
    end: 29.33,
    text: 'Three parts enforce this. First, an untrusted VM with root inside:',
  },
  {
    index: 8,
    start: 29.41,
    end: 33.89,
    text: 'Linux on libkrun, or macOS on Apple\'s Virtualization framework,',
  },
  {
    index: 9,
    start: 33.97,
    end: 36.29,
    text: 'up to Apple\'s two-VM macOS cap.',
  },
  {
    index: 10,
    start: 36.69,
    end: 42.45,
    text: 'Second, one dedicated helper per computer owns the VM, network stack, disk hook,',
  },
  {
    index: 11,
    start: 42.53,
    end: 47.97,
    text: 'per-VM certificate key, and your API keys. A helper crash stops its VM.',
  },
  {
    index: 12,
    start: 48.21,
    end: 53.57,
    text: 'Third, one engine compiles rules to helpers, so restarts drop zero connections.',
  },
  {
    index: 13,
    start: 53.73,
    end: 58.53,
    text: 'Everything crosses two edges the helper owns, the network edge and the disk edge.',
  },
  {
    index: 14,
    start: 59.51,
    end: 63.59,
    text: 'Zoom one, the network edge. It always blocks your host,',
  },
  {
    index: 15,
    start: 63.67,
    end: 67.83,
    text: 'local LAN, VPN, and cloud metadata, even in open mode.',
  },
  {
    index: 16,
    start: 68.23,
    end: 74.15,
    text: 'Limited mode uses boundary DNS, matches SNI, and blocks raw IPs and ECH.',
  },
  {
    index: 17,
    start: 74.63,
    end: 77.99,
    text: 'Selective TLS terminates only for model providers,',
  },
  {
    index: 18,
    start: 78.07,
    end: 82.15,
    text: 'secret hosts, and named registries, with a per-VM key outside.',
  },
  {
    index: 19,
    start: 82.55,
    end: 88.87,
    text: 'Other traffic stays unread. HTTP 3 over UDP and certificate errors fail closed.',
  },
  {
    index: 20,
    start: 89.03,
    end: 93.11,
    text: 'Your API keys stay outside. The helper validates the host,',
  },
  {
    index: 21,
    start: 93.19,
    end: 97.11,
    text: 'swaps the header, and scrubs replies. Other hosts get nothing.',
  },
  {
    index: 22,
    start: 97.51,
    end: 103.03,
    text: 'Holds bind calls using Silo-held keys, while signing and SSH keys stay separate.',
  },
  {
    index: 23,
    start: 104.01,
    end: 109.21,
    text: 'Zoom two, the disk edge. Shared folders are slow and break Docker,',
  },
  {
    index: 24,
    start: 109.29,
    end: 111.61,
    text: 'so the helper watches disk writes outside.',
  },
  {
    index: 25,
    start: 111.93,
    end: 115.45,
    text: 'On Linux, libkrun tracks the ext4 journal and',
  },
  {
    index: 26,
    start: 115.53,
    end: 118.33,
    text: 'dirty-block map for real writes and renames.',
  },
  {
    index: 27,
    start: 118.49,
    end: 123.37,
    text: 'On macOS, NBD tracks live APFS commits and delta checkpoints,',
  },
  {
    index: 28,
    start: 123.45,
    end: 125.29,
    text: 'falling back to APFS clones.',
  },
  {
    index: 29,
    start: 125.61,
    end: 130.25,
    text: 'A Linux process ring streams processes as reports that rules cannot read.',
  },
  {
    index: 30,
    start: 130.57,
    end: 134.57,
    text: 'Raw block writes without journal commits trigger an outside mismatch:',
  },
  {
    index: 31,
    start: 134.65,
    end: 136.69,
    text: 'checkpoint, pause, and alert.',
  },
  {
    index: 32,
    start: 136.89,
    end: 140.81,
    text: 'Copy-before-write checkpoints rewind a stopped disk in one click.',
  },
  {
    index: 33,
    start: 141.21,
    end: 143.05,
    text: 'Holds guard external calls.',
  },
  {
    index: 34,
    start: 144.03,
    end: 146.59,
    text: 'Zoom three, core and extensions.',
  },
  {
    index: 35,
    start: 147.07,
    end: 152.11,
    text: 'A pure Zig core with zero I/O holds only domain-agnostic primitives:',
  },
  {
    index: 36,
    start: 152.19,
    end: 156.03,
    text: 'VMs, record, rules, swap, and checkpoints.',
  },
  {
    index: 37,
    start: 156.51,
    end: 161.91,
    text: 'One trust rule governs everything. Facts or you allow, deny, or hold.',
  },
  {
    index: 38,
    start: 162.11,
    end: 167.75,
    text: 'Reports and opinions only hold, checkpoint, pause, or alert, with no grant path.',
  },
  {
    index: 39,
    start: 167.95,
    end: 171.63,
    text: 'Extensions sit above. Rule-only ones need no VM.',
  },
  {
    index: 40,
    start: 171.95,
    end: 176.35,
    text: 'Stateful ones use least-privilege VMs and replay past records first.',
  },
  {
    index: 41,
    start: 177.33,
    end: 180.37,
    text: 'Daily use stays simple. Start a computer,',
  },
  {
    index: 42,
    start: 180.45,
    end: 184.21,
    text: 'attach from VS Code over SSH with agent forwarding off,',
  },
  {
    index: 43,
    start: 184.45,
    end: 187.29,
    text: 'and push through Git with tokens swapped at the edge.',
  },
  {
    index: 44,
    start: 187.57,
    end: 190.37,
    text: 'Four lines outside your repo pick the base,',
  },
  {
    index: 45,
    start: 190.45,
    end: 193.65,
    text: 'limit the network, bind a secret, and hold deploys.',
  },
  {
    index: 46,
    start: 194.63,
    end: 198.15,
    text: 'With zero I/O, a deterministic fault simulator drives',
  },
  {
    index: 47,
    start: 198.23,
    end: 200.79,
    text: 'the real Zig core across helper crashes,',
  },
  {
    index: 48,
    start: 200.87,
    end: 205.67,
    text: 'dropped facts, and lying reports, plus fuzzing and hostile-guest tests.',
  },
  {
    index: 49,
    start: 205.75,
    end: 209.59,
    text: 'Every edge fails closed: helper crashes stop the VM,',
  },
  {
    index: 50,
    start: 209.67,
    end: 213.51,
    text: 'certificate errors block traffic, and hold timeouts deny.',
  },
  {
    index: 51,
    start: 214.49,
    end: 217.21,
    text: 'Full root inside an isolated computer,',
  },
  {
    index: 52,
    start: 217.25,
    end: 222.01,
    text: 'deterministic mechanisms outside, verified under fault simulation.',
  },
];

export const architectureFilm: FilmModule = {
  id: 'architecture',
  timeline: ARCHITECTURE_TIMELINE,
  subtitles: ARCHITECTURE_SUBTITLES,
  blueprint: true,
  xfade: 0.65,
  previewTime: 58.4,
  idleAnimated: false,
  scenes: {
    // Scene 0: Threat model & four crisp boundary proofs (1 card per line, zero prose walls)
    proofs(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);
      const l4 = LS(meta, 4);

      root.innerHTML = `
        <div id="ar0-hdr" style="position:absolute;top:48px;left:96px;right:96px;text-align:center;">
          <div style="margin-bottom:12px;">
            <span class="st-pill st-pill-amber">THREAT MODEL · ROOT INSIDE VM</span>
          </div>
          <h2 class="st-serif" style="font-size:56px;">Root tests the edge. <span class="st-serif-gold">Four boundary proofs.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:214px;height:604px;display:grid;grid-template-columns:1fr 1fr;grid-template-rows:1fr 1fr;gap:26px;">
          <div id="ar0-p1" class="st-card-amber" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('key', 24, 'var(--st-accent-hi)')}
                <span style="font-size:24px;font-weight:600;color:var(--st-ink);">1 · Read .env</span>
              </div>
              <span class="st-pill st-pill-amber">PLACEHOLDER</span>
            </div>
            <div class="st-well" style="padding:22px 26px;font-family:var(--mono);font-size:22px;line-height:1.8;">
              <div><span style="color:var(--st-muted);">#</span> cat .env</div>
              <div style="color:var(--st-accent-hi);font-weight:600;">DEPLOY_TOKEN=silo_ref_4a9c</div>
            </div>
          </div>

          <div id="ar0-p2" class="st-card-bad" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('globe', 24, 'var(--st-bad)')}
                <span style="font-size:24px;font-weight:600;color:var(--st-ink);">2 · Probe host &amp; VPN</span>
              </div>
              <span class="st-pill st-pill-bad">HOST &amp; VPN BLOCKED</span>
            </div>
            <div class="st-well" style="padding:22px 26px;font-family:var(--mono);font-size:22px;line-height:1.8;">
              <div><span style="color:var(--st-muted);">#</span> curl 192.168.64.1 &nbsp;<span style="color:var(--st-bad);font-weight:600;">→ refused</span></div>
              <div><span style="color:var(--st-muted);">#</span> curl 100.64.0.12 &nbsp;&nbsp;<span style="color:var(--st-bad);font-weight:600;">→ refused</span></div>
            </div>
          </div>

          <div id="ar0-p3" class="st-card-amber" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('pause', 24, 'var(--st-accent-hi)')}
                <span style="font-size:24px;font-weight:600;color:var(--st-ink);">3 · Deploy request</span>
              </div>
              <span class="st-pill st-pill-amber">HELD AT EDGE</span>
            </div>
            <div class="st-well" style="padding:22px 26px;font-family:var(--mono);font-size:22px;line-height:1.8;">
              <div><span style="color:var(--st-muted);">#</span> POST .../deployments</div>
              <div style="color:var(--st-accent-hi);font-weight:600;">❚❚ held</div>
            </div>
          </div>

          <div id="ar0-p4" class="st-card-ok" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('rotate', 24, 'var(--st-ok)')}
                <span style="font-size:24px;font-weight:600;color:var(--st-ink);">4 · Local wipe</span>
              </div>
              <span class="st-pill st-pill-ok">1-CLICK REWIND</span>
            </div>
            <div class="st-well" style="padding:22px 26px;font-family:var(--mono);font-size:22px;line-height:1.8;">
              <div><span style="color:var(--st-bad);">#</span> rm -rf src/</div>
              <div style="color:var(--st-ok);font-weight:600;">$ silo rewind</div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar0-hdr');
      const p1 = root.querySelector<HTMLElement>('#ar0-p1');
      const p2 = root.querySelector<HTMLElement>('#ar0-p2');
      const p3 = root.querySelector<HTMLElement>('#ar0-p3');
      const p4 = root.querySelector<HTMLElement>('#ar0-p4');

      return (lt) => {
        E.reveal(hdr, lt, Math.max(0, l0 - 0.3), { y: 14, dur: 0.5 });
        E.reveal(p1, lt, l1 - 0.12, { y: 18, dur: 0.48 });
        E.reveal(p2, lt, l2 - 0.12, { y: 18, dur: 0.48 });
        E.reveal(p3, lt, l3 - 0.12, { y: 18, dur: 0.48 });
        E.reveal(p4, lt, l4 - 0.12, { y: 18, dur: 0.48 });
      };
    },

    // Scene 1 (idle preview scene `separation`): One clean 3-box architecture map built left-to-right + zoom cue
    separation(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l1Crash = LF(meta, 1, 0.72);
      const l2 = LS(meta, 2);
      const l2Restart = LF(meta, 2, 0.52);
      const l3 = LS(meta, 3);

      root.innerHTML = `
        <div id="ar1-hdr" style="position:absolute;top:44px;left:96px;right:96px;text-align:center;">
          <div style="margin-bottom:12px;">
            <span class="st-pill st-pill-muted">ARCHITECTURE MAP</span>
          </div>
          <h2 class="st-serif" style="font-size:56px;">Three parts. <span class="st-serif-gold">One helper owns every edge.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:194px;height:556px;display:grid;grid-template-columns:1.02fr 68px 1.2fr 68px 0.94fr;align-items:stretch;">
          <!-- Box 1 (Left): Computer (VM) -->
          <div id="ar1-vm" class="st-card-soft" style="border:2px dashed var(--st-line-hi);padding:26px 26px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
            <div>
              <span class="st-pill st-pill-muted">UNTRUSTED · ROOT INSIDE</span>
              <div style="font-size:30px;font-weight:600;color:var(--st-ink);margin-top:16px;">Computer (VM)</div>
            </div>

            <div class="st-card" style="padding:18px 20px;display:flex;flex-direction:column;gap:6px;">
              <div style="display:flex;align-items:center;gap:10px;">
                ${E.svgIcon('terminal', 20, 'var(--st-ok)')}
                <span style="font-size:21px;font-weight:600;color:var(--st-ok);">Linux · libkrun</span>
              </div>
              <div class="st-mono" style="font-size:19px;color:var(--st-muted);">ext4 · Docker</div>
            </div>

            <div class="st-card" style="padding:18px 20px;display:flex;flex-direction:column;gap:6px;">
              <div style="display:flex;align-items:center;gap:10px;">
                ${E.svgIcon('monitor', 20, 'var(--st-info)')}
                <span style="font-size:20px;font-weight:600;color:var(--st-info);">macOS · Virtualization.framework</span>
              </div>
              <div class="st-mono" style="font-size:19px;color:var(--st-muted);">APFS · 2-VM macOS cap</div>
            </div>
          </div>

          <!-- Connector 1: VM <-> Helper boundary -->
          <div id="ar1-arr1" style="display:flex;align-items:center;justify-content:center;">
            <svg width="68" height="84" viewBox="0 0 68 84" aria-hidden="true">
              <line x1="6" y1="42" x2="62" y2="42" stroke="var(--st-accent)" stroke-width="3.2" stroke-linecap="round"/>
              <polygon points="34,31 45,42 34,53 23,42" fill="var(--st-accent)"/>
              <text x="34" y="20" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="18" font-weight="600">edge</text>
            </svg>
          </div>

          <!-- Box 2 (Center, amber): Dedicated Helper -->
          <div id="ar1-helper" class="st-card-amber" style="padding:26px 26px;display:flex;flex-direction:column;justify-content:flex-start;gap:16px;">
            <div>
              <div style="display:flex;align-items:center;justify-content:space-between;gap:10px;">
                <span class="st-pill st-pill-amber">1 PER COMPUTER · OUTSIDE</span>
                ${E.svgIcon('shield', 22, 'var(--st-accent-hi)')}
              </div>
              <div style="font-size:30px;font-weight:600;color:var(--st-ink);margin-top:14px;">Dedicated Helper</div>
            </div>

            <div style="display:flex;flex-direction:column;gap:9px;font-family:var(--mono);font-size:19px;color:var(--st-ink);">
              <div class="st-well" style="padding:10px 16px;">VM process</div>
              <div class="st-well" style="padding:10px 16px;">Network stack</div>
              <div class="st-well" style="padding:10px 16px;">Disk write hook</div>
              <div class="st-well" style="padding:10px 16px;">Per-VM CA key</div>
              <div class="st-well" style="padding:10px 16px;">API keys</div>
            </div>

            <div id="ar1-hbadge" style="margin-top:2px;">
              <span class="st-pill st-pill-bad">Helper crash → VM stops</span>
            </div>
          </div>

          <!-- Connector 2: Engine -> Helper compiled rules -->
          <div id="ar1-arr2" style="display:flex;align-items:center;justify-content:center;">
            <svg width="68" height="84" viewBox="0 0 68 84" aria-hidden="true">
              <line x1="62" y1="42" x2="10" y2="42" stroke="var(--st-ok)" stroke-width="3.2" stroke-linecap="round"/>
              <polyline points="20,33 9,42 20,51" fill="none" stroke="var(--st-ok)" stroke-width="3.2" stroke-linecap="round" stroke-linejoin="round"/>
              <text x="36" y="20" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="18" font-weight="600">rules</text>
            </svg>
          </div>

          <!-- Box 3 (Right): Engine -->
          <div id="ar1-engine" class="st-card" style="padding:26px 26px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
            <div>
              <span class="st-pill st-pill-ok">COORDINATOR</span>
              <div style="font-size:30px;font-weight:600;color:var(--st-ink);margin-top:16px;">Engine</div>
            </div>

            <div style="display:flex;flex-direction:column;gap:12px;">
              <div class="st-well" style="padding:15px 18px;font-family:var(--mono);font-size:19px;color:var(--st-ink);">
                Compiles rules → helpers
              </div>
              <div class="st-well" style="padding:15px 18px;font-family:var(--mono);font-size:19px;color:var(--st-muted);">
                App · silo CLI
              </div>
            </div>

            <div id="ar1-ebadge" style="margin-top:4px;">
              <span class="st-pill st-pill-ok">Engine restart → 0 drops</span>
            </div>
          </div>
        </div>

        <!-- Bottom zoom cue -->
        <div id="ar1-zoom" class="st-card-amber" style="position:absolute;left:96px;right:96px;top:782px;height:96px;padding:0 32px;display:flex;align-items:center;justify-content:space-between;gap:24px;">
          <span style="font-size:23px;font-weight:600;color:var(--st-ink);">Two edges the helper owns</span>
          <div style="display:flex;align-items:center;gap:18px;">
            <span class="st-pill st-pill-amber" style="font-size:20px;padding:11px 22px;">${E.svgIcon('globe', 19, 'var(--st-accent-hi)')} Zoom 1 · Network edge</span>
            <span class="st-pill st-pill-amber" style="font-size:20px;padding:11px 22px;">${E.svgIcon('harddrive', 19, 'var(--st-accent-hi)')} Zoom 2 · Disk edge</span>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar1-hdr');
      const vm = root.querySelector<HTMLElement>('#ar1-vm');
      const arr1 = root.querySelector<HTMLElement>('#ar1-arr1');
      const helper = root.querySelector<HTMLElement>('#ar1-helper');
      const hbadge = root.querySelector<HTMLElement>('#ar1-hbadge');
      const arr2 = root.querySelector<HTMLElement>('#ar1-arr2');
      const engine = root.querySelector<HTMLElement>('#ar1-engine');
      const ebadge = root.querySelector<HTMLElement>('#ar1-ebadge');
      const zoom = root.querySelector<HTMLElement>('#ar1-zoom');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 14, dur: 0.48 });
        E.reveal(vm, lt, l0, { x: -16, y: 0, dur: 0.52 });
        E.reveal(arr1, lt, l1 - 0.14, { x: -10, y: 0, dur: 0.42 });
        E.reveal(helper, lt, l1 - 0.08, { y: 16, dur: 0.52 });
        E.reveal(hbadge, lt, l1Crash, { y: 10, dur: 0.42 });
        E.reveal(arr2, lt, l2 - 0.14, { x: 10, y: 0, dur: 0.42 });
        E.reveal(engine, lt, l2 - 0.08, { x: 16, y: 0, dur: 0.52 });
        E.reveal(ebadge, lt, l2Restart, { y: 10, dur: 0.42 });
        E.reveal(zoom, lt, l3 - 0.1, { y: 14, dur: 0.5 });
      };
    },

    // Scene 2: Zoom 1 — Network edge: Beat A (3 progressive columns + fail-closed badge) -> Beat B (Secret swap SVG + bottom strip)
    network(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l2Fc = LF(meta, 2, 0.62);
      const l3 = LS(meta, 3);
      const l4 = LS(meta, 4);

      root.innerHTML = `
        <div id="ar2-a" style="position:absolute;inset:0;">
          <div style="position:absolute;top:44px;left:96px;right:96px;text-align:center;">
            <div style="margin-bottom:12px;">
              <span class="st-pill st-pill-amber">ZOOM 1 · NETWORK EDGE</span>
            </div>
            <h2 class="st-serif" style="font-size:54px;">Block, filter, <span class="st-serif-gold">and selective TLS.</span></h2>
          </div>

          <div style="position:absolute;left:96px;right:96px;top:194px;height:556px;display:grid;grid-template-columns:0.96fr 0.96fr 1.16fr;gap:24px;align-items:stretch;">
            <!-- Col 1: Always blocked -->
            <div id="ar2-c1" class="st-card-bad" style="padding:26px 26px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:10px;">
                <span style="font-size:24px;font-weight:600;color:var(--st-ink);">1 · Always blocked</span>
                ${E.svgIcon('shield', 22, 'var(--st-bad)')}
              </div>

              <div style="display:grid;grid-template-columns:1fr 1fr;gap:12px;">
                <div class="st-well" style="padding:20px 14px;text-align:center;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-bad);">Host</div>
                <div class="st-well" style="padding:20px 14px;text-align:center;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-bad);">Local LAN</div>
                <div class="st-well" style="padding:20px 14px;text-align:center;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-bad);">VPN</div>
                <div class="st-well" style="padding:20px 14px;text-align:center;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-bad);">Cloud metadata</div>
              </div>

              <div>
                <span class="st-pill st-pill-bad">Even in Open mode</span>
              </div>
            </div>

            <!-- Col 2: Limited mode -->
            <div id="ar2-c2" class="st-card-ok" style="padding:26px 26px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:10px;">
                <span style="font-size:24px;font-weight:600;color:var(--st-ink);">2 · Limited mode</span>
                ${E.svgIcon('globe', 22, 'var(--st-ok)')}
              </div>

              <div style="display:flex;flex-direction:column;gap:14px;">
                <div class="st-well" style="padding:18px 20px;display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-ok);">Boundary DNS</span>
                  <span class="st-mono" style="font-size:18px;color:var(--st-muted);">allowed names</span>
                </div>
                <div class="st-well" style="padding:18px 20px;display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-ok);">SNI match</span>
                  <span class="st-mono" style="font-size:18px;color:var(--st-muted);">resolved host</span>
                </div>
                <div class="st-well" style="padding:18px 20px;display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-bad);">No raw IPs / ECH</span>
                  <span class="st-pill st-pill-bad" style="padding:5px 12px;">BLOCKED</span>
                </div>
              </div>
            </div>

            <!-- Col 3: Selective TLS -->
            <div id="ar2-c3" class="st-card-amber" style="padding:26px 26px;display:flex;flex-direction:column;justify-content:flex-start;gap:16px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:10px;">
                <span style="font-size:24px;font-weight:600;color:var(--st-ink);">3 · Selective TLS</span>
                <span class="st-pill st-pill-amber">Per-VM CA · key in helper</span>
              </div>

              <div class="st-mono" style="font-size:18px;color:var(--st-muted);letter-spacing:0.04em;">TERMINATED ONLY FOR</div>

              <div style="display:flex;flex-direction:column;gap:10px;">
                <div class="st-card" style="padding:13px 18px;display:flex;align-items:center;justify-content:space-between;">
                  <span style="font-size:20px;font-weight:600;color:var(--st-ink);">Models</span>
                  <span class="st-mono" style="font-size:18px;color:var(--st-muted);">api.anthropic.com</span>
                </div>
                <div class="st-card" style="padding:13px 18px;display:flex;align-items:center;justify-content:space-between;">
                  <span style="font-size:20px;font-weight:600;color:var(--st-ink);">Secret hosts</span>
                  <span class="st-mono" style="font-size:18px;color:var(--st-muted);">api.github.com</span>
                </div>
                <div class="st-card" style="padding:13px 18px;display:flex;align-items:center;justify-content:space-between;">
                  <span style="font-size:20px;font-weight:600;color:var(--st-ink);">Named registries</span>
                  <span class="st-mono" style="font-size:18px;color:var(--st-muted);">registry.npmjs.org</span>
                </div>
              </div>

              <div class="st-well" style="padding:14px 18px;display:flex;align-items:center;justify-content:space-between;margin-top:2px;">
                <span style="font-size:19px;font-weight:500;color:var(--st-ink);">All other hosts</span>
                <span class="st-pill st-pill-ok" style="padding:6px 14px;">Encrypted &amp; unread</span>
              </div>
            </div>
          </div>

          <!-- Bottom fail-closed bar -->
          <div id="ar2-fc" class="st-card-bad" style="position:absolute;left:96px;right:96px;top:782px;height:84px;padding:0 30px;display:flex;align-items:center;justify-content:space-between;gap:20px;">
            <div style="display:flex;align-items:center;gap:14px;">
              ${E.svgIcon('alert', 24, 'var(--st-bad)')}
              <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">HTTP 3 UDP / cert error</span>
            </div>
            <span class="st-pill st-pill-bad">FAIL CLOSED</span>
          </div>
        </div>

        <!-- Beat B: Secret swap animated diagram + compact bottom strip -->
        <div id="ar2-b" style="position:absolute;inset:0;visibility:hidden;opacity:0;">
          <div style="position:absolute;top:44px;left:96px;right:96px;text-align:center;">
            <div style="margin-bottom:12px;">
              <span class="st-pill st-pill-amber">ZOOM 1 · NETWORK EDGE</span>
            </div>
            <h2 class="st-serif" style="font-size:54px;">Secret swap <span class="st-serif-gold">at the helper edge.</span></h2>
          </div>

          <div id="ar2-swap" class="st-card-amber" style="position:absolute;left:96px;right:96px;top:194px;height:528px;padding:28px 36px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('key', 24, 'var(--st-accent-hi)')}
                <span style="font-size:25px;font-weight:600;color:var(--st-ink);">Placeholder swap</span>
              </div>
              <span class="st-pill st-pill-amber">API KEYS STAY OUTSIDE</span>
            </div>

            <svg width="1656" height="390" viewBox="0 0 1656 390" style="width:100%;height:auto;" aria-hidden="true">
              <!-- Left: VM .env -->
              <rect x="8" y="96" width="356" height="184" rx="18" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="2" stroke-dasharray="7 5"/>
              <text x="186" y="142" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">.env · INSIDE VM</text>
              <text x="186" y="196" text-anchor="middle" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="25" font-weight="600">silo_ref_4a9c</text>
              <text x="186" y="242" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19">placeholder</text>

              <!-- Wire 1 + animated packet -->
              <line x1="364" y1="188" x2="554" y2="188" stroke="var(--st-accent)" stroke-width="3.6"/>
              <polyline points="540,178 556,188 540,198" fill="none" stroke="var(--st-accent)" stroke-width="3.4" stroke-linecap="round" stroke-linejoin="round"/>
              <circle id="ar2-pkt1" cx="400" cy="188" r="10" fill="var(--st-accent)"/>

              <!-- Center: Helper -->
              <rect x="562" y="34" width="396" height="308" rx="22" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2.8"/>
              <text x="760" y="84" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="23" font-weight="600">HELPER</text>

              <rect x="598" y="108" width="324" height="54" rx="12" fill="var(--st-svg-well)" stroke="var(--st-line-hi)" stroke-width="1.4"/>
              <text x="760" y="142" text-anchor="middle" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="20" font-weight="600">1 · Validate host</text>

              <rect x="598" y="178" width="324" height="54" rx="12" fill="var(--st-svg-well)" stroke="var(--st-line-hi)" stroke-width="1.4"/>
              <text x="760" y="212" text-anchor="middle" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="20" font-weight="600">2 · Swap header</text>

              <rect x="598" y="248" width="324" height="54" rx="12" fill="var(--st-svg-well)" stroke="var(--st-line-hi)" stroke-width="1.4"/>
              <text x="760" y="282" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="20" font-weight="600">3 · Scrub reply</text>

              <!-- Top branch: api.github.com ✓ -->
              <path d="M 958 134 C 1044 134, 1080 98, 1172 98" fill="none" stroke="var(--st-ok)" stroke-width="3.6"/>
              <polyline points="1158,88 1174,98 1158,108" fill="none" stroke="var(--st-ok)" stroke-width="3.4" stroke-linecap="round" stroke-linejoin="round"/>
              <circle id="ar2-pkt2" cx="1010" cy="122" r="10" fill="var(--st-ok)"/>

              <rect x="1180" y="42" width="466" height="112" rx="18" fill="var(--st-svg-ok)" stroke="var(--st-ok)" stroke-width="2.2"/>
              <text x="1413" y="92" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="24" font-weight="600">api.github.com ✓</text>
              <text x="1413" y="128" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">API key swapped</text>

              <!-- Bottom branch: other host ✗ -->
              <path d="M 958 242 C 1044 242, 1080 278, 1172 278" fill="none" stroke="var(--st-bad)" stroke-width="3.2" stroke-dasharray="8 6"/>
              <rect x="1180" y="222" width="466" height="112" rx="18" fill="var(--st-svg-surface)" stroke="var(--st-bad-border)" stroke-width="2"/>
              <text x="1413" y="272" text-anchor="middle" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="24" font-weight="600">other host ✗</text>
              <text x="1413" y="308" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">never swapped</text>
            </svg>
          </div>

          <div id="ar2-strip" style="position:absolute;left:96px;right:96px;top:754px;height:110px;display:grid;grid-template-columns:1fr 1fr;gap:24px;">
            <div class="st-card-ok" style="padding:0 28px;display:flex;align-items:center;justify-content:space-between;gap:16px;">
              <div style="display:flex;align-items:center;gap:14px;">
                ${E.svgIcon('shield', 24, 'var(--st-ok)')}
                <span style="font-size:22px;font-weight:600;color:var(--st-ink);">Holds bind secret calls</span>
              </div>
              <span class="st-pill st-pill-ok">SURVIVES ROOT</span>
            </div>

            <div class="st-card" style="padding:0 28px;display:flex;align-items:center;justify-content:space-between;gap:16px;">
              <div style="display:flex;align-items:center;gap:14px;">
                ${E.svgIcon('lock', 24, 'var(--st-accent-hi)')}
                <span style="font-size:22px;font-weight:600;color:var(--st-ink);">Signing &amp; SSH keys separate</span>
              </div>
              <span class="st-pill st-pill-muted">NOT SWAPPED</span>
            </div>
          </div>
        </div>
      `;

      const beatA = root.querySelector<HTMLElement>('#ar2-a');
      const beatB = root.querySelector<HTMLElement>('#ar2-b');
      const c1 = root.querySelector<HTMLElement>('#ar2-c1');
      const c2 = root.querySelector<HTMLElement>('#ar2-c2');
      const c3 = root.querySelector<HTMLElement>('#ar2-c3');
      const fc = root.querySelector<HTMLElement>('#ar2-fc');
      const swap = root.querySelector<HTMLElement>('#ar2-swap');
      const strip = root.querySelector<HTMLElement>('#ar2-strip');
      const pkt1 = root.querySelector('#ar2-pkt1');
      const pkt2 = root.querySelector('#ar2-pkt2');

      return (lt, _gt, mt) => {
        E.beat(beatA, lt, 0.0, l3 - 0.35, { inDur: 0.48, outDur: 0.44, yIn: 14, yOut: -12 });
        E.beat(beatB, lt, l3 - 0.1, null, { inDur: 0.52, yIn: 16 });

        E.reveal(c1, lt, l0, { y: 16, dur: 0.48 });
        E.reveal(c2, lt, l1 - 0.1, { y: 16, dur: 0.48 });
        E.reveal(c3, lt, l2 - 0.1, { y: 16, dur: 0.48 });
        E.reveal(fc, lt, l2Fc, { y: 12, dur: 0.44 });

        E.reveal(swap, lt, l3, { y: 16, dur: 0.52 });
        E.reveal(strip, lt, l4 - 0.1, { y: 14, dur: 0.48 });

        const u = ((mt * 0.65) % 1 + 1) % 1;
        E.setAttr(pkt1, 'cx', (382 + u * 158).toFixed(2));
        E.setAttr(pkt2, 'cx', (974 + u * 184).toFixed(2));
        E.setAttr(pkt2, 'cy', E.lerp(134, 98, u).toFixed(2));
      };
    },

    // Scene 3: Zoom 2 — Disk edge: Beat A (Why + Linux & macOS) -> Beat B (Process ring, Outside mismatch & Rewind)
    disk(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);
      const l4 = LS(meta, 4);
      const l5 = LS(meta, 5);

      root.innerHTML = `
        <div id="ar3-a" style="position:absolute;inset:0;">
          <div style="position:absolute;top:44px;left:96px;right:96px;text-align:center;">
            <div style="margin-bottom:12px;">
              <span class="st-pill st-pill-amber">ZOOM 2 · DISK EDGE</span>
            </div>
            <h2 class="st-serif" style="font-size:54px;">Outside disk watch. <span class="st-serif-gold">No shared folders.</span></h2>
          </div>

          <!-- Why strip -->
          <div id="ar3-why" class="st-well" style="position:absolute;left:96px;right:96px;top:194px;height:84px;padding:0 32px;display:flex;align-items:center;justify-content:center;gap:24px;">
            <span class="st-pill st-pill-bad">Shared folders ✗</span>
            <span class="st-mono" style="font-size:20px;color:var(--st-muted);">Slow · breaks Docker</span>
            <span class="st-mono" style="font-size:26px;font-weight:600;color:var(--st-accent);">→</span>
            <span class="st-pill st-pill-ok">Outside disk watch ✓</span>
            <span class="st-mono" style="font-size:20px;color:var(--st-ink);">Helper watches virtual disk writes</span>
          </div>

          <div style="position:absolute;left:96px;right:96px;top:308px;height:546px;display:grid;grid-template-columns:1fr 1fr;gap:28px;align-items:stretch;">
            <!-- Card 1: Linux -->
            <div id="ar3-lin" class="st-card-ok" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('harddrive', 24, 'var(--st-ok)')}
                  <span style="font-size:26px;font-weight:600;color:var(--st-ink);">Linux · libkrun hook</span>
                </div>
                <span class="st-pill st-pill-ok">Native Docker speed</span>
              </div>

              <div style="display:grid;grid-template-columns:1fr 1fr;gap:14px;">
                <div class="st-well" style="padding:18px 20px;text-align:center;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-ok);">ext4 journal</div>
                <div class="st-well" style="padding:18px 20px;text-align:center;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-accent-hi);">dirty-block map</div>
              </div>

              <div class="st-mono" style="text-align:center;font-size:24px;color:var(--st-muted);line-height:1;">↓</div>

              <div class="st-card" style="padding:22px 24px;display:flex;flex-direction:column;gap:12px;">
                <div style="font-size:22px;font-weight:600;color:var(--st-ink);">Real writes &amp; renames</div>
                <div class="st-well" style="padding:14px 18px;font-family:var(--mono);font-size:19px;line-height:1.75;color:var(--st-code-ink);">
                  <div><span style="color:var(--st-ok);font-weight:600;">WRITE</span> &nbsp;src/auth.ts</div>
                  <div><span style="color:var(--st-ok);font-weight:600;">RENAME</span> auth.old → session.ts</div>
                </div>
              </div>
            </div>

            <!-- Card 2: macOS -->
            <div id="ar3-mac" class="st-card-info" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('monitor', 24, 'var(--st-info)')}
                  <span style="font-size:26px;font-weight:600;color:var(--st-ink);">macOS · VZ + NBD</span>
                </div>
                <span class="st-pill st-pill-info">APFS</span>
              </div>

              <div class="st-well" style="padding:24px 26px;display:flex;flex-direction:column;gap:16px;">
                <div style="display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-info);">Live APFS commits</span>
                  <span class="st-pill st-pill-info" style="padding:5px 12px;">PRIMARY</span>
                </div>
                <div style="display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-accent-hi);">Delta checkpoints</span>
                  <span class="st-mono" style="font-size:18px;color:var(--st-muted);">over NBD</span>
                </div>
              </div>

              <div class="st-card" style="padding:22px 26px;display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Fallback</span>
                <span class="st-pill st-pill-muted">APFS clones</span>
              </div>
            </div>
          </div>
        </div>

        <!-- Beat B: Process ring, Outside mismatch & slim bottom rewind bar -->
        <div id="ar3-b" style="position:absolute;inset:0;visibility:hidden;opacity:0;">
          <div style="position:absolute;top:44px;left:96px;right:96px;text-align:center;">
            <div style="margin-bottom:12px;">
              <span class="st-pill st-pill-amber">ZOOM 2 · DISK EDGE</span>
            </div>
            <h2 class="st-serif" style="font-size:54px;">Reports vs. <span style="color:var(--st-bad);">outside mismatch</span> &amp; rewind.</h2>
          </div>

          <div style="position:absolute;left:96px;right:96px;top:194px;height:496px;display:grid;grid-template-columns:1fr 1fr;gap:28px;align-items:stretch;">
            <!-- Card 1: Linux process ring -->
            <div id="ar3-ring" class="st-card-info" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('eye', 24, 'var(--st-info)')}
                  <span style="font-size:25px;font-weight:600;color:var(--st-ink);">Linux process ring</span>
                </div>
                <span class="st-pill st-pill-info">UNVERIFIED</span>
              </div>

              <div style="display:flex;flex-direction:column;gap:14px;">
                <div class="st-well" style="padding:18px 22px;display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:21px;color:var(--st-ink);">pid 412 · npm</span>
                  <span class="st-pill st-pill-info" style="padding:5px 12px;">REPORT</span>
                </div>
                <div class="st-well" style="padding:18px 22px;display:flex;align-items:center;justify-content:space-between;">
                  <span class="st-mono" style="font-size:21px;color:var(--st-ink);">pid 419 · git</span>
                  <span class="st-pill st-pill-info" style="padding:5px 12px;">REPORT</span>
                </div>
              </div>

              <div class="st-card" style="padding:16px 22px;display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('lock', 20, 'var(--st-info)')}
                <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-info);">Rules never read reports</span>
              </div>
            </div>

            <!-- Card 2: Outside mismatch -->
            <div id="ar3-mm" class="st-card-bad" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:20px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('alert', 24, 'var(--st-bad)')}
                  <span style="font-size:25px;font-weight:600;color:var(--st-bad);">Outside mismatch</span>
                </div>
                <span class="st-pill st-pill-bad">OUTSIDE FACT</span>
              </div>

              <div class="st-well" style="padding:24px 26px;display:flex;flex-direction:column;gap:16px;font-family:var(--mono);font-size:21px;">
                <div style="display:flex;align-items:center;justify-content:space-between;">
                  <span style="color:var(--st-bad);font-weight:600;">Raw block write</span>
                  <span style="color:var(--st-muted);">dirty blocks</span>
                </div>
                <div style="display:flex;align-items:center;justify-content:space-between;">
                  <span style="color:var(--st-accent-hi);font-weight:600;">0 journal commits</span>
                  <span style="color:var(--st-muted);">unexplained</span>
                </div>
              </div>

              <div style="padding:20px 24px;border-radius:14px;background:var(--st-bad-wash-strong);border:2px solid var(--st-bad);display:flex;align-items:center;justify-content:center;">
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-accent-hi);letter-spacing:0.04em;">CHECKPOINT · PAUSE · ALERT</span>
              </div>
            </div>
          </div>

          <!-- Slim bottom rewind bar -->
          <div id="ar3-bot" style="position:absolute;left:96px;right:96px;top:724px;height:132px;display:grid;grid-template-columns:1.15fr 0.85fr;gap:24px;">
            <div class="st-card-amber" style="padding:0 30px;display:flex;align-items:center;justify-content:space-between;gap:18px;">
              <div style="display:flex;align-items:center;gap:14px;">
                ${E.svgIcon('rotate', 26, 'var(--st-accent-hi)')}
                <span style="font-size:23px;font-weight:600;color:var(--st-ink);">Copy-before-write rewind</span>
              </div>
              <span class="st-pill st-pill-ok">Stopped disk · 1 click</span>
            </div>

            <div class="st-card" style="padding:0 30px;display:flex;align-items:center;justify-content:space-between;gap:18px;">
              <div style="display:flex;align-items:center;gap:14px;">
                ${E.svgIcon('shield', 26, 'var(--st-accent-hi)')}
                <span style="font-size:23px;font-weight:600;color:var(--st-ink);">External calls</span>
              </div>
              <span class="st-pill st-pill-amber">Guarded by holds</span>
            </div>
          </div>
        </div>
      `;

      const beatA = root.querySelector<HTMLElement>('#ar3-a');
      const beatB = root.querySelector<HTMLElement>('#ar3-b');
      const why = root.querySelector<HTMLElement>('#ar3-why');
      const lin = root.querySelector<HTMLElement>('#ar3-lin');
      const mac = root.querySelector<HTMLElement>('#ar3-mac');
      const ring = root.querySelector<HTMLElement>('#ar3-ring');
      const mm = root.querySelector<HTMLElement>('#ar3-mm');
      const bot = root.querySelector<HTMLElement>('#ar3-bot');

      return (lt) => {
        E.beat(beatA, lt, 0.0, l3 - 0.35, { inDur: 0.48, outDur: 0.44, yIn: 14, yOut: -12 });
        E.beat(beatB, lt, l3 - 0.1, null, { inDur: 0.52, yIn: 16 });

        E.reveal(why, lt, l0, { y: 12, dur: 0.48 });
        E.reveal(lin, lt, l1 - 0.1, { x: -16, y: 0, dur: 0.5 });
        E.reveal(mac, lt, l2 - 0.1, { x: 16, y: 0, dur: 0.5 });

        E.reveal(ring, lt, l3, { x: -16, y: 0, dur: 0.5 });
        E.reveal(mm, lt, l4 - 0.1, { x: 16, y: 0, dur: 0.5 });
        E.reveal(bot, lt, l5 - 0.1, { y: 14, dur: 0.5 });
      };
    },

    // Scene 4: Zoom 3 — Core and extensions (strictly bottom-up: Core FIRST -> Trust rule SECOND -> Extensions THIRD)
    spine(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l1Prec = LF(meta, 1, 0.44);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="ar4-hdr" style="position:absolute;top:44px;left:96px;right:96px;text-align:center;">
          <div style="margin-bottom:12px;">
            <span class="st-pill st-pill-amber">ZOOM 3 · CORE &amp; EXTENSIONS</span>
          </div>
          <h2 class="st-serif" style="font-size:54px;">Pure Zig core. <span class="st-serif-gold">One trust rule. Isolated extensions.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:194px;height:676px;display:grid;grid-template-columns:1.04fr 0.96fr;gap:28px;align-items:stretch;">
          <!-- Left: Bottom-up 3-tier stack (Core FIRST -> Barrier SECOND -> Extensions THIRD) -->
          <div style="display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
            <!-- Top tier (THIRD): Isolated extensions -->
            <div id="ar4-ext" class="st-card-violet" style="flex:1;padding:26px 28px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('layers', 23, 'var(--st-violet)')}
                  <span style="font-size:25px;font-weight:600;color:var(--st-ink);">Isolated extensions</span>
                </div>
                <span class="st-pill st-pill-violet">TOP TIER</span>
              </div>

              <div style="display:flex;flex-direction:column;gap:12px;">
                <div class="st-well" style="padding:16px 20px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                  <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Rule-only</span>
                  <span class="st-mono" style="font-size:19px;color:var(--st-ok);">no VM</span>
                </div>
                <div class="st-well" style="padding:16px 20px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                  <span style="font-size:21px;font-weight:600;color:var(--st-ink);">Stateful</span>
                  <span class="st-mono" style="font-size:18px;color:var(--st-violet);">least-privilege VM · replay past records first</span>
                </div>
              </div>
            </div>

            <!-- Middle barrier (SECOND): Trust boundary -->
            <div id="ar4-bar" style="padding:14px 24px;border-radius:12px;background:var(--st-svg-amber);border:2px solid var(--st-accent);display:flex;align-items:center;justify-content:center;gap:12px;">
              ${E.svgIcon('lock', 20, 'var(--st-accent-hi)')}
              <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-accent-hi);letter-spacing:0.06em;">ONE TRUST RULE</span>
            </div>

            <!-- Bottom tier (FIRST): Pure Zig core -->
            <div id="ar4-core" class="st-card-amber" style="flex:1;padding:26px 28px;display:flex;flex-direction:column;justify-content:flex-start;gap:18px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('cpu', 23, 'var(--st-accent-hi)')}
                  <span style="font-size:25px;font-weight:600;color:var(--st-ink);">Core · Pure Zig · Zero I/O</span>
                </div>
                <span class="st-pill st-pill-amber">DOMAIN-AGNOSTIC</span>
              </div>

              <div style="display:flex;flex-wrap:wrap;gap:12px;">
                <span class="st-well" style="padding:13px 20px;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-ink);">VMs</span>
                <span class="st-well" style="padding:13px 20px;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-ink);">Record</span>
                <span class="st-well" style="padding:13px 20px;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-ink);">Rules</span>
                <span class="st-well" style="padding:13px 20px;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-ink);">Swap</span>
                <span class="st-well" style="padding:13px 20px;font-family:var(--mono);font-size:20px;font-weight:600;color:var(--st-ink);">Checkpoints</span>
              </div>
            </div>
          </div>

          <!-- Right: One trust rule detail (SECOND) -->
          <div style="display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
            <div id="ar4-grant" class="st-card-ok" style="flex:0.9;padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <span style="font-size:26px;font-weight:600;color:var(--st-ink);">Facts or you</span>
                <span class="st-pill st-pill-ok">CAN GRANT</span>
              </div>

              <div style="display:flex;gap:14px;flex-wrap:wrap;">
                <span class="st-pill st-pill-ok" style="padding:12px 24px;font-size:21px;">Allow</span>
                <span class="st-pill st-pill-bad" style="padding:12px 24px;font-size:21px;">Deny</span>
                <span class="st-pill st-pill-amber" style="padding:12px 24px;font-size:21px;">Hold</span>
              </div>
            </div>

            <div id="ar4-prec" class="st-card-violet" style="flex:1.15;padding:28px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
              <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
                <span style="font-size:26px;font-weight:600;color:var(--st-ink);">Reports &amp; opinions</span>
                <span class="st-pill st-pill-violet">PRECAUTIONS ONLY</span>
              </div>

              <div style="display:flex;gap:12px;flex-wrap:wrap;">
                <span class="st-pill st-pill-amber" style="padding:11px 20px;font-size:20px;">${E.svgIcon('pause', 16, 'var(--st-accent-hi)')} Hold</span>
                <span class="st-pill st-pill-amber" style="padding:11px 20px;font-size:20px;">${E.svgIcon('rotate', 16, 'var(--st-accent-hi)')} Checkpoint</span>
                <span class="st-pill st-pill-amber" style="padding:11px 20px;font-size:20px;">${E.svgIcon('clock', 16, 'var(--st-accent-hi)')} Pause</span>
                <span class="st-pill st-pill-amber" style="padding:11px 20px;font-size:20px;">${E.svgIcon('alert', 16, 'var(--st-accent-hi)')} Alert</span>
              </div>

              <div style="padding:16px 20px;border-radius:12px;background:var(--st-svg-bg);border:2px solid var(--st-accent);display:flex;align-items:center;justify-content:center;gap:12px;">
                ${E.svgIcon('lock', 20, 'var(--st-accent-hi)')}
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-accent-hi);letter-spacing:0.05em;">NO GRANT PATH</span>
              </div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar4-hdr');
      const core = root.querySelector<HTMLElement>('#ar4-core');
      const bar = root.querySelector<HTMLElement>('#ar4-bar');
      const grant = root.querySelector<HTMLElement>('#ar4-grant');
      const prec = root.querySelector<HTMLElement>('#ar4-prec');
      const ext = root.querySelector<HTMLElement>('#ar4-ext');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 14, dur: 0.48 });
        // 1. Core FIRST
        E.reveal(core, lt, l0, { y: 18, dur: 0.52 });
        // 2. Trust boundary & rule SECOND
        E.reveal(bar, lt, l1 - 0.14, { y: 12, dur: 0.45 });
        E.reveal(grant, lt, l1 - 0.06, { x: 16, y: 0, dur: 0.5 });
        E.reveal(prec, lt, l1Prec, { x: 16, y: 0, dur: 0.5 });
        // 3. Extensions THIRD
        E.reveal(ext, lt, l2 - 0.1, { y: -14, dur: 0.52 });
      };
    },

    // Scene 5: Day-one workflow and 4-line config
    workflow(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const s1T = LF(meta, 0, 0.14);
      const s2T = LF(meta, 0, 0.36);
      const s3T = LF(meta, 0, 0.68);
      const l1 = LS(meta, 1);
      const c1T = LF(meta, 1, 0.14);
      const c2T = LF(meta, 1, 0.36);
      const c3T = LF(meta, 1, 0.58);
      const c4T = LF(meta, 1, 0.78);

      root.innerHTML = `
        <div id="ar5-hdr" style="position:absolute;top:44px;left:96px;right:96px;text-align:center;">
          <div style="margin-bottom:12px;">
            <span class="st-pill st-pill-ok">DAY-ONE WORKFLOW</span>
          </div>
          <h2 class="st-serif" style="font-size:54px;">Lightweight daily use. <span class="st-serif-gold">Four lines of config.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:202px;height:624px;display:grid;grid-template-columns:0.98fr 1.02fr;gap:28px;align-items:stretch;">
          <!-- Left: 3 crisp daily steps -->
          <div id="ar5-wf" class="st-card" style="padding:30px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('terminal', 24, 'var(--st-ok)')}
                <span style="font-size:25px;font-weight:600;color:var(--st-ink);">Three daily steps</span>
              </div>
              <span class="st-pill st-pill-ok">STANDARD TOOLS</span>
            </div>

            <div style="display:flex;flex-direction:column;gap:18px;">
              <div id="ar5-s1" class="st-well" style="padding:22px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);"><span style="color:var(--st-ok);">$</span> silo start api-fix</span>
                <span class="st-pill st-pill-muted" style="padding:5px 12px;">1</span>
              </div>

              <div id="ar5-s2" class="st-well" style="padding:22px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">VS Code Remote-SSH</span>
                <span class="st-pill st-pill-amber" style="padding:5px 14px;">ForwardAgent no</span>
              </div>

              <div id="ar5-s3" class="st-card-ok" style="padding:22px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">git push</span>
                <span class="st-pill st-pill-ok" style="padding:5px 14px;">token swapped at edge</span>
              </div>
            </div>
          </div>

          <!-- Right: 4-line Silo config -->
          <div id="ar5-cfg" class="st-card-amber" style="padding:30px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('filetext', 24, 'var(--st-accent-hi)')}
                <span style="font-size:25px;font-weight:600;color:var(--st-ink);">4-line Silo config</span>
              </div>
              <span class="st-pill st-pill-amber">stored outside repo</span>
            </div>

            <div class="st-well" style="padding:28px 28px;font-family:var(--mono);font-size:21px;line-height:2.4;color:var(--st-code-ink);display:flex;flex-direction:column;justify-content:flex-start;">
              <div id="ar5-c1"><span style="color:var(--st-accent-hi);font-weight:600;">base</span> &nbsp;&nbsp;&nbsp;&nbsp;linux</div>
              <div id="ar5-c2"><span style="color:var(--st-accent-hi);font-weight:600;">network</span> &nbsp;limited <span style="color:var(--st-ok);">(anthropic, github, npm)</span></div>
              <div id="ar5-c3"><span style="color:var(--st-accent-hi);font-weight:600;">secret</span> &nbsp;&nbsp;GITHUB_TOKEN -&gt; <span style="color:var(--st-info);">api.github.com</span></div>
              <div id="ar5-c4"><span style="color:var(--st-accent-hi);font-weight:600;">hold</span> &nbsp;&nbsp;&nbsp;&nbsp;POST <span style="color:var(--st-bad);">.../deployments</span></div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar5-hdr');
      const wf = root.querySelector<HTMLElement>('#ar5-wf');
      const s1 = root.querySelector<HTMLElement>('#ar5-s1');
      const s2 = root.querySelector<HTMLElement>('#ar5-s2');
      const s3 = root.querySelector<HTMLElement>('#ar5-s3');
      const cfg = root.querySelector<HTMLElement>('#ar5-cfg');
      const c1 = root.querySelector<HTMLElement>('#ar5-c1');
      const c2 = root.querySelector<HTMLElement>('#ar5-c2');
      const c3 = root.querySelector<HTMLElement>('#ar5-c3');
      const c4 = root.querySelector<HTMLElement>('#ar5-c4');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 14, dur: 0.48 });
        E.reveal(wf, lt, l0, { x: -16, y: 0, dur: 0.5 });
        E.reveal(s1, lt, s1T, { y: 10, dur: 0.4 });
        E.reveal(s2, lt, s2T, { y: 10, dur: 0.4 });
        E.reveal(s3, lt, s3T, { y: 10, dur: 0.4 });

        E.reveal(cfg, lt, l1 - 0.1, { x: 16, y: 0, dur: 0.5 });
        E.reveal(c1, lt, c1T, { y: 8, dur: 0.36 });
        E.reveal(c2, lt, c2T, { y: 8, dur: 0.36 });
        E.reveal(c3, lt, c3T, { y: 8, dur: 0.36 });
        E.reveal(c4, lt, c4T, { y: 8, dur: 0.36 });
      };
    },

    // Scene 6: Fault simulation and the 3 fail-closed guarantees explained in the film
    verify(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const i1T = LF(meta, 0, 0.2);
      const i2T = LF(meta, 0, 0.36);
      const i3T = LF(meta, 0, 0.52);
      const tagsT = LF(meta, 0, 0.72);
      const l1 = LS(meta, 1);
      const g1T = LF(meta, 1, 0.16);
      const g2T = LF(meta, 1, 0.46);
      const g3T = LF(meta, 1, 0.74);

      root.innerHTML = `
        <div id="ar6-hdr" style="position:absolute;top:44px;left:96px;right:96px;text-align:center;">
          <div style="margin-bottom:12px;">
            <span class="st-pill st-pill-ok">VERIFICATION</span>
          </div>
          <h2 class="st-serif" style="font-size:54px;">Deterministic fault simulation &amp; <span class="st-serif-gold">fail-closed edges.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:202px;height:636px;display:grid;grid-template-columns:1.08fr 0.92fr;gap:28px;align-items:stretch;">
          <!-- Left: Deterministic fault simulator -->
          <div id="ar6-sim" class="st-card-ok" style="padding:30px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('cpu', 24, 'var(--st-ok)')}
                <span style="font-size:25px;font-weight:600;color:var(--st-ink);">Deterministic fault simulator</span>
              </div>
              <span class="st-pill st-pill-ok">REAL ZIG CORE</span>
            </div>

            <div style="display:flex;flex-direction:column;gap:16px;">
              <div id="ar6-i1" class="st-card" style="padding:20px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">No opinion can grant</span>
                <span class="st-pill st-pill-ok" style="padding:5px 14px;">CHECKED</span>
              </div>

              <div id="ar6-i2" class="st-card" style="padding:20px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">No rule reads reports</span>
                <span class="st-pill st-pill-ok" style="padding:5px 14px;">CHECKED</span>
              </div>

              <div id="ar6-i3" class="st-card" style="padding:20px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-ink);">Every hold terminates</span>
                <span class="st-pill st-pill-ok" style="padding:5px 14px;">CHECKED</span>
              </div>
            </div>

            <div id="ar6-tags" style="display:flex;gap:14px;flex-wrap:wrap;margin-top:4px;">
              <span class="st-pill st-pill-violet" style="padding:10px 20px;font-size:20px;">Fuzzing</span>
              <span class="st-pill st-pill-amber" style="padding:10px 20px;font-size:20px;">Hostile-guest tests</span>
            </div>
          </div>

          <!-- Right: Fail-closed guarantees (only the 3 explained in the film) -->
          <div id="ar6-fc" class="st-card-amber" style="padding:30px 30px;display:flex;flex-direction:column;justify-content:flex-start;gap:22px;">
            <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('shield', 24, 'var(--st-accent-hi)')}
                <span style="font-size:25px;font-weight:600;color:var(--st-ink);">Fail-closed guarantees</span>
              </div>
              <span class="st-pill st-pill-amber">DEFAULT DENY</span>
            </div>

            <div style="display:flex;flex-direction:column;gap:18px;">
              <div id="ar6-g1" class="st-card" style="padding:22px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span style="font-size:22px;font-weight:600;color:var(--st-ink);">Helper crash</span>
                <span class="st-pill st-pill-bad">VM stops</span>
              </div>

              <div id="ar6-g2" class="st-card" style="padding:22px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span style="font-size:22px;font-weight:600;color:var(--st-ink);">TLS / CA error</span>
                <span class="st-pill st-pill-bad">Fail closed</span>
              </div>

              <div id="ar6-g3" class="st-card" style="padding:22px 24px;display:flex;align-items:center;justify-content:space-between;gap:14px;">
                <span style="font-size:22px;font-weight:600;color:var(--st-ink);">Hold timeout</span>
                <span class="st-pill st-pill-amber">Deny</span>
              </div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar6-hdr');
      const sim = root.querySelector<HTMLElement>('#ar6-sim');
      const i1 = root.querySelector<HTMLElement>('#ar6-i1');
      const i2 = root.querySelector<HTMLElement>('#ar6-i2');
      const i3 = root.querySelector<HTMLElement>('#ar6-i3');
      const tags = root.querySelector<HTMLElement>('#ar6-tags');
      const fc = root.querySelector<HTMLElement>('#ar6-fc');
      const g1 = root.querySelector<HTMLElement>('#ar6-g1');
      const g2 = root.querySelector<HTMLElement>('#ar6-g2');
      const g3 = root.querySelector<HTMLElement>('#ar6-g3');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 14, dur: 0.48 });
        E.reveal(sim, lt, l0, { x: -16, y: 0, dur: 0.5 });
        E.reveal(i1, lt, i1T, { y: 10, dur: 0.4 });
        E.reveal(i2, lt, i2T, { y: 10, dur: 0.4 });
        E.reveal(i3, lt, i3T, { y: 10, dur: 0.4 });
        E.reveal(tags, lt, tagsT, { y: 10, dur: 0.42 });

        E.reveal(fc, lt, l1 - 0.1, { x: 16, y: 0, dur: 0.5 });
        E.reveal(g1, lt, g1T, { y: 10, dur: 0.4 });
        E.reveal(g2, lt, g2T, { y: 10, dur: 0.4 });
        E.reveal(g3, lt, g3T, { y: 10, dur: 0.4 });
      };
    },

    // Scene 7: Summary statement -> minimal silent Silo end card (matches First sight & Product overview)
    close(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l0End = meta.lines[0]?.localEnd ?? 5.3;

      root.innerHTML = `
        <div id="ar7-a" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:64px;text-align:center;">
          <h2 class="st-serif" style="font-size:68px;line-height:1.18;max-width:1440px;">
            Full root inside.<br/>
            <span class="st-serif-gold">Deterministic mechanisms outside.</span>
          </h2>
          <svg width="360" height="24" viewBox="0 0 360 24" style="margin-top:34px;">
            <line id="ar7-rule" x1="20" y1="12" x2="340" y2="12" stroke="var(--st-accent)" stroke-width="2.4" stroke-linecap="round"/>
          </svg>
        </div>

        <div id="ar7-b" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:36px;text-align:center;visibility:hidden;opacity:0;">
          <div id="ar7-halo" style="position:absolute;width:660px;height:660px;border-radius:50%;background:radial-gradient(circle, var(--st-halo-amber), transparent 64%);pointer-events:none;"></div>
          <div style="display:flex;align-items:center;gap:28px;position:relative;z-index:2;color:var(--st-ink);">
            ${E.SILO_MARK(118, ['ar7-arc1', 'ar7-arc2', 'ar7-arc3'])}
            <span id="ar7-word" style="font-family:var(--sans);font-size:88px;font-weight:500;letter-spacing:-3.2px;color:var(--st-ink);">Silo</span>
          </div>

          <div id="ar7-sub" style="margin-top:26px;font-size:28px;font-weight:500;color:var(--st-ink);position:relative;z-index:2;">
            Free and open source (MIT)
          </div>

          <div id="ar7-urls" style="margin-top:30px;position:relative;z-index:2;">
            <div class="st-mono" style="font-size:24px;letter-spacing:0.03em;">
              <span style="font-weight:600;color:var(--st-accent-hi);">github.com/amontlabs/silo</span>
              <span style="color:var(--st-muted);">&nbsp;·&nbsp;silo.amontlabs.com</span>
            </div>
          </div>
        </div>
      `;

      const a = root.querySelector<HTMLElement>('#ar7-a');
      const rule = root.querySelector('#ar7-rule');
      const b = root.querySelector<HTMLElement>('#ar7-b');
      const halo = root.querySelector<HTMLElement>('#ar7-halo');
      const arc1 = root.querySelector('#ar7-arc1');
      const arc2 = root.querySelector('#ar7-arc2');
      const arc3 = root.querySelector('#ar7-arc3');
      const word = root.querySelector<HTMLElement>('#ar7-word');
      const sub = root.querySelector<HTMLElement>('#ar7-sub');
      const urls = root.querySelector<HTMLElement>('#ar7-urls');
      const swapT = l0End + 0.35;

      return (lt, _gt, mt) => {
        E.beat(a, lt, l0 - 0.1, swapT, { inDur: 0.65, outDur: 0.5, yIn: 20, yOut: -16 });
        E.setStrokeDraw(rule, 320, E.P(lt, l0 + 0.5, 1.2, E.easeOutQuint));

        const bStart = swapT + 0.12;
        E.beat(b, lt, bStart, null, { inDur: 0.7, yIn: 14 });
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
