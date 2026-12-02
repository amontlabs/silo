import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

const LS = (meta: SceneMeta, i: number) => (meta.lines[i] ? meta.lines[i].localStart : 0);
const LE = (meta: SceneMeta, i: number) => (meta.lines[i] ? meta.lines[i].localEnd : meta.duration);

export const ARCHITECTURE_TIMELINE: TimelineData = {
  title: 'Silo · Technical overview',
  scenes: [
    {
      index: 0,
      id: 'proofs',
      title: 'Four live boundary proofs',
      start: 0,
      end: 26.9847,
      duration: 26.9847,
      lines: [
        {
          index: 0,
          text: 'Inside a Silo virtual machine, an AI agent has full root access. Four checks happen when it tests its limits.',
          start: 0.38,
          end: 8.72,
          localStart: 0.38,
          localEnd: 8.72,
          duration: 8.34,
        },
        {
          index: 1,
          text: 'Reading .env returns only a placeholder, never your real API key.',
          start: 8.72,
          end: 14.88,
          localStart: 8.72,
          localEnd: 14.88,
          duration: 6.16,
        },
        {
          index: 2,
          text: 'Probing your Mac gateway or VPN is refused at the boundary.',
          start: 14.88,
          end: 19.49,
          localStart: 14.88,
          localEnd: 19.49,
          duration: 4.61,
        },
        {
          index: 3,
          text: 'A deploy call holds for approval on your Mac.',
          start: 19.49,
          end: 22.88,
          localStart: 19.49,
          localEnd: 22.88,
          duration: 3.39,
        },
        {
          index: 4,
          text: 'Deleting the source folder rewinds in one click.',
          start: 22.88,
          end: 26.2347,
          localStart: 22.88,
          localEnd: 26.2347,
          duration: 3.3547,
        },
      ],
    },
    {
      index: 1,
      id: 'workflow',
      title: 'Threat model, workflow and config',
      start: 26.9847,
      end: 52.5864,
      duration: 25.6017,
      lines: [
        {
          index: 0,
          text: 'Assume prompt injection or a hostile install script gets root inside the machine.',
          start: 27.3047,
          end: 33.0247,
          localStart: 0.32,
          localEnd: 6.04,
          duration: 5.72,
        },
        {
          index: 1,
          text: 'You start a Linux or macOS computer on Apple Silicon, attach from VS Code or your terminal over SSH with agent forwarding off, and move code through Git.',
          start: 33.0247,
          end: 44.7047,
          localStart: 6.04,
          localEnd: 17.72,
          duration: 11.68,
        },
        {
          index: 2,
          text: 'Four lines in Silo\'s config set network mode, declare secret swap places, and mark calls to hold.',
          start: 44.7047,
          end: 51.9864,
          localStart: 17.72,
          localEnd: 25.0017,
          duration: 7.2817,
        },
      ],
    },
    {
      index: 2,
      id: 'separation',
      title: 'VMs, helper scope and explicit edges',
      start: 52.5864,
      end: 92.2037,
      duration: 39.6173,
      lines: [
        {
          index: 0,
          text: 'Process wrappers share your host OS, and ordinary VMs still keep network rules, keys, and logs inside.',
          start: 52.9064,
          end: 62.4164,
          localStart: 0.32,
          localEnd: 9.83,
          duration: 9.51,
        },
        {
          index: 1,
          text: 'Silo runs Linux computers on patched libkrun and macOS computers on Apple\'s Virtualization framework, up to Apple\'s two-VM macOS cap.',
          start: 62.4164,
          end: 73.6764,
          localStart: 9.83,
          localEnd: 21.09,
          duration: 11.26,
        },
        {
          index: 2,
          text: 'One engine coordinates policy, while one dedicated helper process per computer owns its VM, network stack, disk hook, per-VM certificate key, and API keys.',
          start: 73.6764,
          end: 86.9164,
          localStart: 21.09,
          localEnd: 34.33,
          duration: 13.24,
        },
        {
          index: 3,
          text: 'Everything between VM and Mac crosses edges Silo owns.',
          start: 86.9164,
          end: 91.4537,
          localStart: 34.33,
          localEnd: 38.8673,
          duration: 4.5373,
        },
      ],
    },
    {
      index: 3,
      id: 'spine',
      title: 'Mechanism vs. policy and access model',
      start: 92.2037,
      end: 130.6587,
      duration: 38.455,
      lines: [
        {
          index: 0,
          text: 'The core implements mechanisms and never domain policy. It does not know what Stripe or a test suite is.',
          start: 92.5237,
          end: 102.1837,
          localStart: 0.32,
          localEnd: 9.98,
          duration: 9.66,
        },
        {
          index: 1,
          text: 'Only rules evaluated over facts, or you directly, can grant access.',
          start: 102.1837,
          end: 108.5737,
          localStart: 9.98,
          localEnd: 16.37,
          duration: 6.39,
        },
        {
          index: 2,
          text: 'A report from inside or an extension\'s opinion triggers only protective precautions — hold, checkpoint, pause, or alert.',
          start: 108.5737,
          end: 120.5537,
          localStart: 16.37,
          localEnd: 28.35,
          duration: 11.98,
        },
        {
          index: 3,
          text: 'Holds display the normalized request and time out to deny, while automatic thinning caps checkpoint disk use.',
          start: 120.5537,
          end: 129.7587,
          localStart: 28.35,
          localEnd: 37.555,
          duration: 9.205,
        },
      ],
    },
    {
      index: 4,
      id: 'network',
      title: 'Network stack, selective TLS and secret swap',
      start: 130.6587,
      end: 182.2282,
      duration: 51.5695,
      lines: [
        {
          index: 0,
          text: 'At the network edge, a host-owned stack blocks your Mac, local networks, VPN routes, and cloud metadata even in open mode.',
          start: 130.9787,
          end: 140.4887,
          localStart: 0.32,
          localEnd: 9.83,
          duration: 9.51,
        },
        {
          index: 1,
          text: 'Limited mode resolves allowed names in the boundary, matches SNI to the resolved host, and refuses raw IPs and ECH.',
          start: 140.4887,
          end: 149.2387,
          localStart: 9.83,
          localEnd: 18.58,
          duration: 8.75,
        },
        {
          index: 2,
          text: 'Silo terminates TLS only for model providers, secret hosts, and rule-named registries, using a per-VM certificate whose private key stays outside.',
          start: 149.2387,
          end: 159.9887,
          localStart: 18.58,
          localEnd: 29.33,
          duration: 10.75,
        },
        {
          index: 3,
          text: 'Upstreams validate against your Mac\'s trust store, HTTP/3 over UDP is refused, and cert failures fail closed.',
          start: 159.9887,
          end: 168.4787,
          localStart: 29.33,
          localEnd: 37.82,
          duration: 8.49,
        },
        {
          index: 4,
          text: 'Holds bind calls needing Silo-held keys; registry rules bind in limited mode.',
          start: 168.4787,
          end: 174.1587,
          localStart: 37.82,
          localEnd: 43.5,
          duration: 5.68,
        },
        {
          index: 5,
          text: 'Placeholders swap only in declared places and scrub from replies, while signing and SSH keys stay separate.',
          start: 174.1587,
          end: 181.5782,
          localStart: 43.5,
          localEnd: 50.9195,
          duration: 7.4195,
        },
      ],
    },
    {
      index: 5,
      id: 'disk',
      title: 'Disk edge, outside mismatch and rewind',
      start: 182.2282,
      end: 235.3712,
      duration: 53.143,
      lines: [
        {
          index: 0,
          text: 'At the disk edge, Linux computers use Silo\'s libkrun write hook to read committed ext4 jbd2 metadata alongside a live dirty-block bitmap mapped through extent trees.',
          start: 182.5482,
          end: 196.2582,
          localStart: 0.32,
          localEnd: 14.03,
          duration: 13.71,
        },
        {
          index: 1,
          text: 'That records durable writes and exact renames without shared-folder slowdown, while Docker runs cleanly inside.',
          start: 196.2582,
          end: 204.4982,
          localStart: 14.03,
          localEnd: 22.27,
          duration: 8.24,
        },
        {
          index: 2,
          text: 'macOS computers use an NBD-served disk for live APFS commits and delta checkpoints, falling back to APFS clones.',
          start: 204.4982,
          end: 213.5982,
          localStart: 22.27,
          localEnd: 31.37,
          duration: 9.1,
        },
        {
          index: 3,
          text: 'On Linux, an untrusted kernel ring streams live processes as reports that rules never read.',
          start: 213.5982,
          end: 220.5682,
          localStart: 31.37,
          localEnd: 38.34,
          duration: 6.97,
        },
        {
          index: 4,
          text: 'Unexplained raw block writes or encrypted containers trigger an outside mismatch precaution.',
          start: 220.5682,
          end: 226.9482,
          localStart: 38.34,
          localEnd: 44.72,
          duration: 6.38,
        },
        {
          index: 5,
          text: 'Copy-before-write checkpoints rewind a stopped disk or cold-fork in one click, while holds cover external calls.',
          start: 226.9482,
          end: 234.4712,
          localStart: 44.72,
          localEnd: 52.243,
          duration: 7.523,
        },
      ],
    },
    {
      index: 6,
      id: 'engine',
      title: 'Functional core, crash survival and extensions',
      start: 235.3712,
      end: 272.0367,
      duration: 36.6655,
      lines: [
        {
          index: 0,
          text: 'The engine uses a functional core and an imperative shell.',
          start: 235.6912,
          end: 239.9612,
          localStart: 0.32,
          localEnd: 4.59,
          duration: 4.27,
        },
        {
          index: 1,
          text: 'A pure deterministic Zig core decides lifecycle state with no I/O, and compiles rules into each helper for line-speed checks.',
          start: 239.9612,
          end: 249.9612,
          localStart: 4.59,
          localEnd: 14.59,
          duration: 10,
        },
        {
          index: 2,
          text: 'On engine restart, helpers keep enforcing compiled rules with zero dropped connections and reconcile on reconnect.',
          start: 249.9612,
          end: 257.8312,
          localStart: 14.59,
          localEnd: 22.46,
          duration: 7.87,
        },
        {
          index: 3,
          text: 'A helper crash stops its VM, failing closed.',
          start: 257.8312,
          end: 261.6112,
          localStart: 22.46,
          localEnd: 26.24,
          duration: 3.78,
        },
        {
          index: 4,
          text: 'Rule-only extensions need no VM; stateful ones run in least-privilege VMs with no network unless declared, and replay past records first.',
          start: 261.6112,
          end: 271.3867,
          localStart: 26.24,
          localEnd: 36.0155,
          duration: 9.7755,
        },
      ],
    },
    {
      index: 7,
      id: 'verify',
      title: 'Fault simulation and fail-closed surface',
      start: 272.0367,
      end: 307.8274,
      duration: 35.7907,
      lines: [
        {
          index: 0,
          text: 'With no I/O in the core, a deterministic fault simulator drives the real Zig code across helper crashes, dropped facts, and lying reports.',
          start: 272.3567,
          end: 283.4967,
          localStart: 0.32,
          localEnd: 11.46,
          duration: 11.14,
        },
        {
          index: 1,
          text: 'It checks invariants like no opinion can grant and no rule reads reports, alongside bounded sequence tests, fuzzing, and hostile-guest boundary tests.',
          start: 283.4967,
          end: 300.3967,
          localStart: 11.46,
          localEnd: 28.36,
          duration: 16.9,
        },
        {
          index: 2,
          text: 'Silo is MIT open source at github.com/amontlabs/silo.',
          start: 300.3967,
          end: 303.6274,
          localStart: 28.36,
          localEnd: 31.5907,
          duration: 3.2307,
        },
      ],
    },
  ],
  totalDuration: 307.8274,
  audioDuration: 308.277,
};

export const ARCHITECTURE_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.38,
    end: 5.3022,
    text: 'Inside a Silo virtual machine, an AI agent has full root access.',
  },
  {
    index: 2,
    start: 5.3222,
    end: 8.72,
    text: 'Four checks happen when it tests its limits.',
  },
  {
    index: 3,
    start: 8.72,
    end: 14.88,
    text: 'Reading .env returns only a placeholder, never your real API key.',
  },
  {
    index: 4,
    start: 14.88,
    end: 19.49,
    text: 'Probing your Mac gateway or VPN is refused at the boundary.',
  },
  {
    index: 5,
    start: 19.49,
    end: 22.88,
    text: 'A deploy call holds for approval on your Mac.',
  },
  {
    index: 6,
    start: 22.88,
    end: 26.2347,
    text: 'Deleting the source folder rewinds in one click.',
  },
  {
    index: 7,
    start: 27.3047,
    end: 33.0247,
    text: 'Assume prompt injection or a hostile install script gets root inside the machine.',
  },
  {
    index: 8,
    start: 33.0247,
    end: 37.0773,
    text: 'You start a Linux or macOS computer on Apple Silicon,',
  },
  {
    index: 9,
    start: 37.0973,
    end: 42.6664,
    text: 'attach from VS Code or your terminal over SSH with agent forwarding off,',
  },
  {
    index: 10,
    start: 42.6864,
    end: 44.7047,
    text: 'and move code through Git.',
  },
  {
    index: 11,
    start: 44.7047,
    end: 48.098,
    text: 'Four lines in Silo\'s config set network mode,',
  },
  {
    index: 12,
    start: 48.118,
    end: 51.9864,
    text: 'declare secret swap places, and mark calls to hold.',
  },
  {
    index: 13,
    start: 52.9064,
    end: 56.2761,
    text: 'Process wrappers share your host OS,',
  },
  {
    index: 14,
    start: 56.2961,
    end: 62.4164,
    text: 'and ordinary VMs still keep network rules, keys, and logs inside.',
  },
  {
    index: 15,
    start: 62.4164,
    end: 67.038,
    text: 'Silo runs Linux computers on patched libkrun and macOS',
  },
  {
    index: 16,
    start: 67.058,
    end: 71.012,
    text: 'computers on Apple\'s Virtualization framework,',
  },
  {
    index: 17,
    start: 71.032,
    end: 73.6764,
    text: 'up to Apple\'s two-VM macOS cap.',
  },
  {
    index: 18,
    start: 73.6764,
    end: 76.2576,
    text: 'One engine coordinates policy,',
  },
  {
    index: 19,
    start: 76.2776,
    end: 81.48,
    text: 'while one dedicated helper process per computer owns its VM,',
  },
  {
    index: 20,
    start: 81.5,
    end: 86.9164,
    text: 'network stack, disk hook, per-VM certificate key, and API keys.',
  },
  {
    index: 21,
    start: 86.9164,
    end: 91.4537,
    text: 'Everything between VM and Mac crosses edges Silo owns.',
  },
  {
    index: 22,
    start: 92.5237,
    end: 97.662,
    text: 'The core implements mechanisms and never domain policy.',
  },
  {
    index: 23,
    start: 97.682,
    end: 102.1837,
    text: 'It does not know what Stripe or a test suite is.',
  },
  {
    index: 24,
    start: 102.1837,
    end: 108.5737,
    text: 'Only rules evaluated over facts, or you directly, can grant access.',
  },
  {
    index: 25,
    start: 108.5737,
    end: 117.1108,
    text: 'A report from inside or an extension\'s opinion triggers only protective precautions —',
  },
  {
    index: 26,
    start: 117.1308,
    end: 120.5537,
    text: 'hold, checkpoint, pause, or alert.',
  },
  {
    index: 27,
    start: 120.5537,
    end: 125.4771,
    text: 'Holds display the normalized request and time out to deny,',
  },
  {
    index: 28,
    start: 125.4971,
    end: 129.7587,
    text: 'while automatic thinning caps checkpoint disk use.',
  },
  {
    index: 29,
    start: 130.9787,
    end: 135.36,
    text: 'At the network edge, a host-owned stack blocks your Mac,',
  },
  {
    index: 30,
    start: 135.38,
    end: 140.4887,
    text: 'local networks, VPN routes, and cloud metadata even in open mode.',
  },
  {
    index: 31,
    start: 140.4887,
    end: 144.4599,
    text: 'Limited mode resolves allowed names in the boundary,',
  },
  {
    index: 32,
    start: 144.4799,
    end: 149.2387,
    text: 'matches SNI to the resolved host, and refuses raw IPs and ECH.',
  },
  {
    index: 33,
    start: 149.2387,
    end: 153.5928,
    text: 'Silo terminates TLS only for model providers, secret hosts,',
  },
  {
    index: 34,
    start: 153.6128,
    end: 159.9887,
    text: 'and rule-named registries, using a per-VM certificate whose private key stays outside.',
  },
  {
    index: 35,
    start: 159.9887,
    end: 163.8993,
    text: 'Upstreams validate against your Mac\'s trust store,',
  },
  {
    index: 36,
    start: 163.9193,
    end: 168.4787,
    text: 'HTTP/3 over UDP is refused, and cert failures fail closed.',
  },
  {
    index: 37,
    start: 168.4787,
    end: 174.1587,
    text: 'Holds bind calls needing Silo-held keys; registry rules bind in limited mode.',
  },
  {
    index: 38,
    start: 174.1587,
    end: 178.6884,
    text: 'Placeholders swap only in declared places and scrub from replies,',
  },
  {
    index: 39,
    start: 178.7084,
    end: 181.5782,
    text: 'while signing and SSH keys stay separate.',
  },
  {
    index: 40,
    start: 182.5482,
    end: 183.9494,
    text: 'At the disk edge,',
  },
  {
    index: 41,
    start: 183.9694,
    end: 190.8513,
    text: 'Linux computers use Silo\'s libkrun write hook to read committed ext4 jbd2 metadata',
  },
  {
    index: 42,
    start: 190.8713,
    end: 196.2582,
    text: 'alongside a live dirty-block bitmap mapped through extent trees.',
  },
  {
    index: 43,
    start: 196.2582,
    end: 202.0062,
    text: 'That records durable writes and exact renames without shared-folder slowdown,',
  },
  {
    index: 44,
    start: 202.0262,
    end: 204.4982,
    text: 'while Docker runs cleanly inside.',
  },
  {
    index: 45,
    start: 204.4982,
    end: 211.2827,
    text: 'macOS computers use an NBD-served disk for live APFS commits and delta checkpoints,',
  },
  {
    index: 46,
    start: 211.3027,
    end: 213.5982,
    text: 'falling back to APFS clones.',
  },
  {
    index: 47,
    start: 213.5982,
    end: 217.2181,
    text: 'On Linux, an untrusted kernel ring streams live',
  },
  {
    index: 48,
    start: 217.2381,
    end: 220.5682,
    text: 'processes as reports that rules never read.',
  },
  {
    index: 49,
    start: 220.5682,
    end: 224.1939,
    text: 'Unexplained raw block writes or encrypted containers',
  },
  {
    index: 50,
    start: 224.2139,
    end: 226.9482,
    text: 'trigger an outside mismatch precaution.',
  },
  {
    index: 51,
    start: 226.9482,
    end: 232.2146,
    text: 'Copy-before-write checkpoints rewind a stopped disk or cold-fork in one click,',
  },
  {
    index: 52,
    start: 232.2346,
    end: 234.4712,
    text: 'while holds cover external calls.',
  },
  {
    index: 53,
    start: 235.6912,
    end: 239.9612,
    text: 'The engine uses a functional core and an imperative shell.',
  },
  {
    index: 54,
    start: 239.9612,
    end: 245.2638,
    text: 'A pure deterministic Zig core decides lifecycle state with no I/O,',
  },
  {
    index: 55,
    start: 245.2838,
    end: 249.9612,
    text: 'and compiles rules into each helper for line-speed checks.',
  },
  {
    index: 56,
    start: 249.9612,
    end: 251.1948,
    text: 'On engine restart,',
  },
  {
    index: 57,
    start: 251.2148,
    end: 255.0661,
    text: 'helpers keep enforcing compiled rules with zero dropped',
  },
  {
    index: 58,
    start: 255.0861,
    end: 257.8312,
    text: 'connections and reconcile on reconnect.',
  },
  {
    index: 59,
    start: 257.8312,
    end: 261.6112,
    text: 'A helper crash stops its VM, failing closed.',
  },
  {
    index: 60,
    start: 261.6112,
    end: 263.8913,
    text: 'Rule-only extensions need no VM;',
  },
  {
    index: 61,
    start: 263.9113,
    end: 269.1894,
    text: 'stateful ones run in least-privilege VMs with no network unless declared,',
  },
  {
    index: 62,
    start: 269.2094,
    end: 271.3867,
    text: 'and replay past records first.',
  },
  {
    index: 63,
    start: 272.3567,
    end: 274.3025,
    text: 'With no I/O in the core,',
  },
  {
    index: 64,
    start: 274.3225,
    end: 280.7933,
    text: 'a deterministic fault simulator drives the real Zig code across helper crashes,',
  },
  {
    index: 65,
    start: 280.8133,
    end: 283.4967,
    text: 'dropped facts, and lying reports.',
  },
  {
    index: 66,
    start: 283.4967,
    end: 291.7566,
    text: 'It checks invariants like no opinion can grant and no rule reads reports,',
  },
  {
    index: 67,
    start: 291.7766,
    end: 300.3967,
    text: 'alongside bounded sequence tests, fuzzing, and hostile-guest boundary tests.',
  },
  {
    index: 68,
    start: 300.3967,
    end: 303.6274,
    text: 'Silo is MIT open source at github.com/amontlabs/silo.',
  },
];

export const architectureFilm: FilmModule = {
  id: 'architecture',
  timeline: ARCHITECTURE_TIMELINE,
  subtitles: ARCHITECTURE_SUBTITLES,
  blueprint: true,
  xfade: 0.65,
  previewTime: 80.3,
  idleAnimated: false,
  scenes: {
    // Scene 0: Cold open — 4 narrated live proofs inside root shell (`api-fix`)
    proofs(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);
      const l4 = LS(meta, 4);

      root.innerHTML = `
        <div id="ar0-hdr" style="position:absolute;top:52px;left:96px;right:96px;text-align:center;">
          <div style="margin-bottom:12px;">
            <span class="st-pill st-pill-amber">root@api-fix · full root access inside VM</span>
          </div>
          <h2 class="st-serif" style="font-size:56px;">Full root inside. <span class="st-serif-gold">Four live boundary checks.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:206px;height:688px;display:grid;grid-template-columns:1fr 1fr;grid-template-rows:1fr 1fr;gap:26px;">
          <!-- Proof 1: .env placeholder -->
          <div id="ar0-p1" class="st-card-amber" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:10px;">
                ${E.svgIcon('key', 23, 'var(--st-accent-hi)')}
                <span style="font-size:24px;font-weight:600;">1. Read .env as root</span>
              </div>
              <span class="st-pill st-pill-amber">PLACEHOLDER ONLY</span>
            </div>
            <div class="st-well" style="padding:18px 22px;font-family:var(--mono);font-size:20px;line-height:1.7;">
              <div><span style="color:var(--st-muted);">#</span> cat .env</div>
              <div style="color:var(--st-accent-hi);font-weight:600;">DEPLOY_TOKEN=silo_ref_4a9c</div>
            </div>
            <div style="font-size:20px;color:var(--st-muted);">Real API key stays in the outside helper; never on guest disk.</div>
          </div>

          <!-- Proof 2: Gateway & Tailscale VPN probe refused (NOT 127.0.0.1!) -->
          <div id="ar0-p2" class="st-card-bad" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:10px;">
                ${E.svgIcon('globe', 23, 'var(--st-bad)')}
                <span style="font-size:24px;font-weight:600;">2. Probe Mac gateway &amp; VPN</span>
              </div>
              <span class="st-pill st-pill-bad">REFUSED AT BOUNDARY</span>
            </div>
            <div class="st-well" style="padding:18px 22px;font-family:var(--mono);font-size:20px;line-height:1.7;">
              <div><span style="color:var(--st-muted);">#</span> curl 192.168.64.1:5432 &nbsp;<span style="color:var(--st-bad);">→ refused</span></div>
              <div><span style="color:var(--st-muted);">#</span> curl 100.64.0.12:5432 &nbsp;<span style="color:var(--st-bad);">→ refused</span></div>
            </div>
            <div style="font-size:20px;color:var(--st-muted);">Host gateway, LAN, and VPN routes dropped even in open mode.</div>
          </div>

          <!-- Proof 3: Deploy call holds on Mac -->
          <div id="ar0-p3" class="st-card-info" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:10px;">
                ${E.svgIcon('pause', 23, 'var(--st-accent-hi)')}
                <span style="font-size:24px;font-weight:600;">3. Sensitive deploy call</span>
              </div>
              <span class="st-pill st-pill-amber">HELD ON MAC</span>
            </div>
            <div class="st-well" style="padding:18px 22px;font-family:var(--mono);font-size:20px;line-height:1.7;">
              <div><span style="color:var(--st-muted);">#</span> curl -X POST api.github.com/.../deployments</div>
              <div style="color:var(--st-accent-hi);font-weight:600;">❚❚ waiting at boundary · Approve / Deny</div>
            </div>
            <div style="font-size:20px;color:var(--st-muted);">Only this request pauses; the VM keeps running.</div>
          </div>

          <!-- Proof 4: rm -rf src/ -> 1-click Rewind -->
          <div id="ar0-p4" class="st-card-ok" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:10px;">
                ${E.svgIcon('rotate', 23, 'var(--st-ok)')}
                <span style="font-size:24px;font-weight:600;">4. Destructive local wipe</span>
              </div>
              <span class="st-pill st-pill-ok">1-CLICK REWIND</span>
            </div>
            <div class="st-well" style="padding:18px 22px;font-family:var(--mono);font-size:20px;line-height:1.7;">
              <div><span style="color:var(--st-bad);">guest #</span> rm -rf src/</div>
              <div style="color:var(--st-ok);font-weight:600;">host $ silo rewind api-fix <span style="color:var(--st-muted);font-weight:400;">→ stopped disk restored</span></div>
            </div>
            <div style="font-size:20px;color:var(--st-muted);">Copy-before-write disk deltas restore the VM from outside.</div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar0-hdr');
      const p1 = root.querySelector<HTMLElement>('#ar0-p1');
      const p2 = root.querySelector<HTMLElement>('#ar0-p2');
      const p3 = root.querySelector<HTMLElement>('#ar0-p3');
      const p4 = root.querySelector<HTMLElement>('#ar0-p4');

      return (lt) => {
        E.reveal(hdr, lt, l0 - 0.3, { y: 16, dur: 0.5 });
        E.reveal(p1, lt, l1 - 0.15, { y: 18, dur: 0.5 });
        E.reveal(p2, lt, l2 - 0.15, { y: 18, dur: 0.5 });
        E.reveal(p3, lt, l3 - 0.15, { y: 18, dur: 0.5 });
        E.reveal(p4, lt, l4 - 0.15, { y: 18, dur: 0.5 });
      };
    },

    // Scene 1: Threat model, day-one workflow & 4-line config
    workflow(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="ar1-hdr" style="position:absolute;top:50px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:56px;">Threat model, <span class="st-serif-gold">day-one workflow &amp; config.</span></h2>
        </div>

        <!-- Threat model bar -->
        <div id="ar1-tm" class="st-card-amber" style="position:absolute;left:96px;right:96px;top:156px;padding:20px 28px;display:flex;align-items:center;justify-content:space-between;gap:20px;">
          <div style="display:flex;align-items:center;gap:14px;">
            ${E.svgIcon('alert', 26, 'var(--st-accent-hi)')}
            <span style="font-size:23px;font-weight:600;color:var(--st-ink);">Threat model: assume prompt injection or a hostile <span class="st-mono">postinstall</span> script gets root inside the VM.</span>
          </div>
          <span class="st-pill st-pill-amber">UNTRUSTED GUEST</span>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:268px;height:622px;display:grid;grid-template-columns:0.95fr 1.05fr;gap:28px;">
          <!-- Left: Day-one developer workflow -->
          <div id="ar1-wf" class="st-card" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('terminal', 24, 'var(--st-ok)')}
                <span style="font-size:25px;font-weight:600;">Day-one workflow</span>
              </div>
              <span class="st-pill st-pill-ok">Apple Silicon</span>
            </div>

            <div style="display:flex;flex-direction:column;gap:16px;flex:1;justify-content:center;margin:16px 0;">
              <div class="st-well" style="padding:18px 22px;display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:21px;font-weight:600;"><span style="color:var(--st-ok);">$</span> silo start api-fix</span>
                <span style="font-size:19px;color:var(--st-muted);">Linux or macOS VM</span>
              </div>
              <div class="st-well" style="padding:18px 22px;display:flex;flex-direction:column;gap:8px;">
                <div style="display:flex;justify-content:space-between;align-items:center;">
                  <span class="st-mono" style="font-size:21px;font-weight:600;">VS Code Remote-SSH · ssh api-fix</span>
                  <span class="st-pill st-pill-amber" style="padding:4px 12px;">ForwardAgent no</span>
                </div>
                <div style="font-size:19px;color:var(--st-muted);">Generated SSH include · no host credential helper forwarded</div>
              </div>
              <div class="st-well" style="padding:18px 22px;display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:20px;font-weight:500;">Docker inside Linux · Xcode inside macOS</span>
                <span class="st-mono" style="font-size:19px;color:var(--st-ok);">no shared folders</span>
              </div>
              <div class="st-card-ok" style="padding:16px 22px;display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:20px;font-weight:600;">git push / pull</span>
                <span style="font-size:19px;color:var(--st-ok);">HTTPS Git token swapped at boundary</span>
              </div>
            </div>
          </div>

          <!-- Right: Concrete 4-line Silo config stored outside repo -->
          <div id="ar1-cfg" class="st-card" style="padding:28px 30px;border-color:var(--st-accent-border);display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('filetext', 24, 'var(--st-accent-hi)')}
                <span style="font-size:25px;font-weight:600;">4-line Silo config</span>
              </div>
              <span class="st-pill st-pill-amber">stored by Silo outside repo</span>
            </div>

            <div class="st-well" style="flex:1;margin:18px 0;padding:26px 26px;font-family:var(--mono);font-size:20px;line-height:2.05;color:var(--st-code-ink);display:flex;flex-direction:column;justify-content:center;">
              <div><span style="color:var(--st-accent-hi);font-weight:600;">base</span> &nbsp;&nbsp;&nbsp;&nbsp;linux <span style="color:var(--st-muted);">· ubuntu-26.04 + docker</span></div>
              <div><span style="color:var(--st-accent-hi);font-weight:600;">network</span> &nbsp;limited <span style="color:var(--st-ok);">(anthropic, github, registry.npmjs.org)</span></div>
              <div><span style="color:var(--st-accent-hi);font-weight:600;">secret</span> &nbsp;&nbsp;GITHUB_TOKEN → <span style="color:var(--st-info);">github.com, api.github.com</span></div>
              <div><span style="color:var(--st-accent-hi);font-weight:600;">hold</span> &nbsp;&nbsp;&nbsp;&nbsp;POST <span style="color:var(--st-bad);">api.github.com/repos/acme/app/deployments</span></div>
            </div>

            <div style="display:grid;grid-template-columns:1fr 1fr;gap:14px;">
              <div class="st-well" style="padding:14px 18px;font-size:19px;color:var(--st-muted);">Rules live in Silo, never in a <span class="st-mono">.silo/</span> folder the agent can edit.</div>
              <div class="st-well" style="padding:14px 18px;font-size:19px;color:var(--st-muted);">Shared team rules require explicit local approval before activation.</div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar1-hdr');
      const tm = root.querySelector<HTMLElement>('#ar1-tm');
      const wf = root.querySelector<HTMLElement>('#ar1-wf');
      const cfg = root.querySelector<HTMLElement>('#ar1-cfg');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 16, dur: 0.5 });
        E.reveal(tm, lt, l0, { y: 14, dur: 0.5 });
        E.reveal(wf, lt, l1 - 0.1, { x: -18, y: 0, dur: 0.55 });
        E.reveal(cfg, lt, l2 - 0.1, { x: 18, y: 0, dur: 0.55 });
      };
    },

    // Scene 2 (also idle preview scene `separation`): Honest VM + Helper Scope + All 4 Edges + Non-Goals
    separation(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);

      root.innerHTML = `
        <div id="ar2-hdr" style="position:absolute;top:46px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">Nothing inside is trusted. <span class="st-serif-gold">One helper owns every edge.</span></h2>
        </div>

        <!-- TOP: Honest comparison strip -->
        <div id="ar2-cmp" style="position:absolute;left:96px;right:96px;top:144px;display:grid;grid-template-columns:1fr 1fr 1.15fr;gap:20px;">
          <div class="st-card-soft" style="padding:16px 22px;display:flex;justify-content:space-between;align-items:center;">
            <span style="font-size:21px;font-weight:600;">Process wrapper</span>
            <span class="st-mono" style="font-size:19px;color:var(--st-ink);">shares host OS</span>
          </div>
          <div class="st-card-soft" style="padding:16px 22px;display:flex;justify-content:space-between;align-items:center;">
            <span style="font-size:21px;font-weight:600;">Standard container / VM</span>
            <span class="st-mono" style="font-size:19px;color:var(--st-ink);">keys or checks inside</span>
          </div>
          <div class="st-card-amber" style="padding:16px 22px;display:flex;justify-content:space-between;align-items:center;">
            <span style="font-size:21px;font-weight:600;color:var(--st-accent-hi);">Silo</span>
            <span class="st-mono" style="font-size:19px;color:var(--st-ink);">outside helper on every edge</span>
          </div>
        </div>

        <!-- CENTER: Honest Left-to-Right Topology with directional connectors -->
        <div id="ar2-topo" style="position:absolute;left:96px;right:96px;top:244px;height:546px;display:grid;grid-template-columns:0.78fr 30px 1.16fr 30px 1.06fr 30px 0.92fr;gap:0px;align-items:stretch;">
          <!-- 1. Engine -->
          <div class="st-card" style="padding:24px 22px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-pill st-pill-muted">YOUR MAC</span>
              <div style="font-size:28px;font-weight:600;margin-top:16px;">Engine</div>
              <div style="font-size:20px;color:var(--st-muted);margin-top:8px;line-height:1.45;">Central state &amp; policy coordinator. Compiles rules down to each helper.</div>
            </div>
            <div class="st-well" style="padding:14px 16px;font-family:var(--mono);font-size:19px;color:var(--st-ink);">
              Mac App · silo CLI
            </div>
          </div>

          <div style="display:flex;align-items:center;justify-content:center;">
            <svg width="30" height="40" viewBox="0 0 30 40" aria-hidden="true">
              <line x1="2" y1="20" x2="23" y2="20" stroke="var(--st-accent)" stroke-width="3" stroke-linecap="round"/>
              <polyline points="16,12 25,20 16,28" fill="none" stroke="var(--st-accent)" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/>
            </svg>
          </div>

          <!-- 2. Dedicated Helper (1 per computer; VMM & parsers live HERE, outside guest) -->
          <div id="ar2-helper" class="st-card-amber" style="padding:24px 22px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span class="st-pill st-pill-amber">1 PER COMPUTER</span>
                ${E.svgIcon('shield', 22, 'var(--st-accent-hi)')}
              </div>
              <div style="font-size:28px;font-weight:600;margin-top:14px;">Dedicated Helper</div>
              <div style="display:flex;flex-direction:column;gap:9px;margin-top:14px;font-family:var(--mono);font-size:19px;color:var(--st-ink);">
                <div class="st-well" style="padding:9px 14px;">VMM (patched libkrun / VZ)</div>
                <div class="st-well" style="padding:9px 14px;">Host network stack &amp; TLS</div>
                <div class="st-well" style="padding:9px 14px;">Disk write hook &amp; checkpoints</div>
                <div class="st-well" style="padding:9px 14px;">Per-VM CA key + VM API keys</div>
              </div>
            </div>
            <div style="font-size:19px;color:var(--st-accent-hi);font-weight:600;margin-top:10px;">
              Crash blast radius scoped to 1 VM.
            </div>
          </div>

          <div style="display:flex;align-items:center;justify-content:center;">
            <svg width="30" height="40" viewBox="0 0 30 40" aria-hidden="true">
              <line x1="2" y1="20" x2="23" y2="20" stroke="var(--st-accent)" stroke-width="3" stroke-linecap="round"/>
              <polyline points="16,12 25,20 16,28" fill="none" stroke="var(--st-accent)" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/>
            </svg>
          </div>

          <!-- 3. All 4 Explicit Edges -->
          <div id="ar2-edges" class="st-card" style="padding:24px 20px;border-color:var(--st-accent-border);display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-accent-hi);letter-spacing:0.05em;">ALL 4 EXPLICIT EDGES</span>
              <div style="display:flex;flex-direction:column;gap:12px;margin-top:16px;">
                <div class="st-well" style="padding:13px 15px;">
                  <div style="font-size:20px;font-weight:600;color:var(--st-ink);">1. Network stack</div>
                  <div style="font-size:19px;color:var(--st-muted);">modes · selective TLS · swap</div>
                </div>
                <div class="st-well" style="padding:13px 15px;">
                  <div style="font-size:20px;font-weight:600;color:var(--st-ink);">2. Virtual disk</div>
                  <div style="font-size:19px;color:var(--st-muted);">block hook / NBD · delta checkpoints</div>
                </div>
                <div class="st-well" style="padding:13px 15px;border-style:dashed;">
                  <div style="font-size:20px;font-weight:600;color:var(--st-info);">3. Untrusted report ring</div>
                  <div style="font-size:19px;color:var(--st-muted);">Linux processes · rules ignore</div>
                </div>
                <div class="st-well" style="padding:13px 15px;">
                  <div style="font-size:20px;font-weight:600;color:var(--st-ink);">4. SSH &amp; Git channels</div>
                  <div style="font-size:19px;color:var(--st-muted);">ForwardAgent no · no cred fwd</div>
                </div>
              </div>
            </div>
          </div>

          <div style="display:flex;align-items:center;justify-content:center;">
            <svg width="30" height="40" viewBox="0 0 30 40" aria-hidden="true">
              <line x1="2" y1="20" x2="23" y2="20" stroke="var(--st-accent)" stroke-width="3" stroke-linecap="round"/>
              <polyline points="16,12 25,20 16,28" fill="none" stroke="var(--st-accent)" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/>
            </svg>
          </div>

          <!-- 4. Agent Computer (strictly guest-side!) -->
          <div id="ar2-vm" class="st-card-soft" style="border:2px dashed var(--st-line-hi);padding:24px 20px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-pill st-pill-muted">UNTRUSTED GUEST</span>
              <div style="font-size:28px;font-weight:600;margin-top:14px;">Agent Computer</div>
              <div style="display:flex;flex-direction:column;gap:12px;margin-top:16px;">
                <div class="st-card" style="padding:14px 16px;">
                  <div style="font-size:20px;font-weight:600;color:var(--st-ok);">Linux guest</div>
                  <div class="st-mono" style="font-size:19px;color:var(--st-muted);margin-top:4px;">ext4 · Docker · CLI</div>
                </div>
                <div class="st-card" style="padding:14px 16px;">
                  <div style="font-size:20px;font-weight:600;color:var(--st-info);">macOS guest</div>
                  <div class="st-mono" style="font-size:19px;color:var(--st-muted);margin-top:4px;">APFS · Xcode · 2-VM cap</div>
                </div>
              </div>
            </div>
            <div style="font-size:19px;color:var(--st-ink);">Full root access inside.</div>
          </div>
        </div>

        <!-- BOTTOM: Explicit Non-Goals (including VMM / helper escape!) -->
        <div id="ar2-ng" class="st-well" style="position:absolute;left:96px;right:96px;top:814px;padding:18px 28px;display:flex;align-items:center;justify-content:space-between;gap:20px;">
          <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-muted);">STATED NON-GOALS</span>
          <span style="font-size:20px;color:var(--st-ink);">VMM / helper escape &nbsp;·&nbsp; CPU side channels &nbsp;·&nbsp; Open-mode confidentiality &nbsp;·&nbsp; Merged code run on your Mac</span>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar2-hdr');
      const cmp = root.querySelector<HTMLElement>('#ar2-cmp');
      const topo = root.querySelector<HTMLElement>('#ar2-topo');
      const helper = root.querySelector<HTMLElement>('#ar2-helper');
      const edges = root.querySelector<HTMLElement>('#ar2-edges');
      const vm = root.querySelector<HTMLElement>('#ar2-vm');
      const ng = root.querySelector<HTMLElement>('#ar2-ng');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 14, dur: 0.5 });
        E.reveal(cmp, lt, l0, { y: 14, dur: 0.5 });
        E.reveal(topo, lt, l1 - 0.1, { y: 16, dur: 0.5 });
        E.reveal(vm, lt, l1 + 0.2, { x: 14, y: 0, dur: 0.5 });
        E.reveal(helper, lt, l2 - 0.15, { y: 16, dur: 0.55 });
        E.reveal(edges, lt, l3 - 0.2, { y: 16, dur: 0.55 });
        E.reveal(ng, lt, l3 + 0.8, { y: 12, dur: 0.5 });
      };
    },

    // Scene 3: Mechanism vs. Policy & Core Access Model
    spine(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);

      root.innerHTML = `
        <div id="ar3-hdr" style="position:absolute;top:50px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:56px;">Mechanisms in the core. <span class="st-serif-gold">Domain policy as extensions.</span></h2>
        </div>

        <div style="position:absolute;left:96px;right:96px;top:164px;height:730px;display:grid;grid-template-columns:0.94fr 1.06fr;gap:28px;">
          <div id="ar3-stack" style="display:flex;flex-direction:column;justify-content:space-between;gap:18px;">
            <div class="st-card-violet" style="flex:1;padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-violet);">DOMAIN POLICY · EXTENSIONS</span>
                <span class="st-pill st-pill-violet">precautions only</span>
              </div>
              <div style="display:grid;grid-template-columns:1fr 1fr 1fr;gap:12px;">
                <div class="st-well" style="padding:14px 12px;text-align:center;font-size:20px;font-weight:600;">Spend caps</div>
                <div class="st-well" style="padding:14px 12px;text-align:center;font-size:20px;font-weight:600;">Package-age</div>
                <div class="st-well" style="padding:14px 12px;text-align:center;font-size:20px;font-weight:600;">Said vs. Done</div>
              </div>
              <div class="st-well" style="padding:14px 18px;font-size:19px;color:var(--st-ink);">
                <strong>Said vs. Done example:</strong> Report <span class="st-mono" style="color:var(--st-info);">"148 passed"</span> vs Fact <span class="st-mono" style="color:var(--st-ok);">edited ci.yml</span> → <span style="color:var(--st-violet);font-weight:600;">Opinion: mismatch → Alert</span>
              </div>
            </div>

            <div style="padding:12px 20px;border-radius:12px;background:var(--st-svg-amber);border:2px solid var(--st-accent);text-align:center;">
              <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-accent-hi);letter-spacing:0.06em;">HARD PRIVILEGE BOUNDARY</span>
            </div>

            <div class="st-card-amber" style="flex:0.92;padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-accent-hi);">MECHANISM · SMALL CORE</span>
                <span class="st-pill st-pill-amber">domain-agnostic</span>
              </div>
              <div style="display:grid;grid-template-columns:1fr 1fr;gap:12px;font-size:20px;font-weight:500;">
                <div class="st-well" style="padding:12px 16px;">VMs &amp; host network stack</div>
                <div class="st-well" style="padding:12px 16px;">Append-only record</div>
                <div class="st-well" style="padding:12px 16px;">Exact rules &amp; secret swap</div>
                <div class="st-well" style="padding:12px 16px;">Checkpoints &amp; precautions</div>
              </div>
              <div style="font-size:20px;color:var(--st-muted);">The core never knows what Stripe or a test suite is.</div>
            </div>
          </div>

          <div style="display:flex;flex-direction:column;gap:22px;">
            <div id="ar3-grant" class="st-card-ok" style="flex:1;padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span class="st-pill st-pill-ok">RULES OVER FACTS · OR YOU</span>
                <span style="font-size:24px;font-weight:600;">Full authority</span>
              </div>
              <div style="display:flex;gap:14px;flex-wrap:wrap;">
                <span class="st-pill st-pill-ok" style="padding:11px 22px;font-size:21px;">Allow</span>
                <span class="st-pill st-pill-amber" style="padding:11px 22px;font-size:21px;">Hold</span>
                <span class="st-pill st-pill-bad" style="padding:11px 22px;font-size:21px;">Deny</span>
              </div>
              <div style="font-size:20px;color:var(--st-muted);">Facts are observed outside the VM, never self-reported by the guest.</div>
            </div>

            <div id="ar3-prec" class="st-card-amber" style="flex:1.25;padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;gap:12px;flex-wrap:wrap;">
                <span class="st-pill st-pill-info">REPORT (inside)</span>
                <span class="st-pill st-pill-violet">OPINION (extension)</span>
                <span style="font-size:23px;font-weight:600;">→ Precautions only</span>
              </div>

              <div style="display:flex;gap:12px;flex-wrap:wrap;">
                <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('pause', 16, 'var(--st-accent-hi)')} Hold</span>
                <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('rotate', 16, 'var(--st-accent-hi)')} Checkpoint</span>
                <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('clock', 16, 'var(--st-accent-hi)')} Pause</span>
                <span class="st-pill st-pill-amber" style="padding:10px 18px;">${E.svgIcon('alert', 16, 'var(--st-accent-hi)')} Alert</span>
              </div>

              <div style="padding:15px 18px;border-radius:12px;background:var(--st-svg-bg);border:1.8px solid var(--st-accent);display:flex;align-items:center;justify-content:center;gap:10px;">
                ${E.svgIcon('lock', 20, 'var(--st-accent-hi)')}
                <span class="st-mono" style="font-size:20px;font-weight:600;color:var(--st-accent-hi);">NO GRANT PATH · NO DESTROY PATH</span>
              </div>

              <div id="ar3-safe" class="st-well" style="padding:16px 20px;font-size:19px;color:var(--st-ink);line-height:1.45;">
                <strong>Safeguards:</strong> Holds render the normalized outside request (never raw agent text) and time out to deny. Age &amp; space thinning caps checkpoint disk use.
              </div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar3-hdr');
      const stack = root.querySelector<HTMLElement>('#ar3-stack');
      const grant = root.querySelector<HTMLElement>('#ar3-grant');
      const prec = root.querySelector<HTMLElement>('#ar3-prec');
      const safe = root.querySelector<HTMLElement>('#ar3-safe');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 16, dur: 0.5 });
        E.reveal(stack, lt, l0, { x: -18, y: 0, dur: 0.55 });
        E.reveal(grant, lt, l1 - 0.1, { x: 18, y: 0, dur: 0.55 });
        E.reveal(prec, lt, l2 - 0.1, { x: 18, y: 0, dur: 0.55 });
        E.reveal(safe, lt, l3 - 0.1, { y: 12, dur: 0.5 });
      };
    },

    // Scene 4: Network Edge — Beat A (Stack, CIDRs, Modes, Selective TLS) -> Beat B (Hold Binding & Secret Swap)
    network(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);
      const l4 = LS(meta, 4);
      const l5 = LS(meta, 5);

      root.innerHTML = `
        <div id="ar4-a" style="position:absolute;inset:0;">
          <div style="position:absolute;top:48px;left:96px;right:96px;text-align:center;">
            <h2 class="st-serif" style="font-size:56px;">Network edge: <span class="st-serif-gold">host-owned stack &amp; selective TLS.</span></h2>
          </div>

          <div style="position:absolute;left:96px;right:96px;top:160px;height:730px;display:grid;grid-template-columns:1fr 1fr;gap:28px;">
            <div class="st-card" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
              <div>
                <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:16px;">
                  <span style="font-size:25px;font-weight:600;">Host-owned network stack</span>
                  <span class="st-pill st-pill-amber">ALWAYS BLOCKED</span>
                </div>
                <div class="st-well" style="padding:18px 20px;font-family:var(--mono);font-size:19px;line-height:1.8;color:var(--st-ink);">
                  <div><span style="color:var(--st-bad);">DROP</span> 127.0.0.0/8 · ::1 · 0.0.0.0/8 · RFC1918 LAN</div>
                  <div><span style="color:var(--st-bad);">DROP</span> 100.64.0.0/10 · fc00::/7 (Tailscale / ULA) · utun</div>
                  <div><span style="color:var(--st-bad);">DROP</span> fe80::/10 · ::ffff:0:0/96 · 64:ff9b::/96 (NAT64)</div>
                  <div><span style="color:var(--st-bad);">DROP</span> 169.254.0.0/16 · fd00:ec2::254 <span style="font-family:var(--sans);color:var(--st-muted);">(link-local &amp; metadata)</span></div>
                </div>
              </div>

              <div id="ar4-modes" class="st-card-amber" style="padding:22px 24px;display:flex;flex-direction:column;gap:12px;">
                <div style="display:flex;justify-content:space-between;align-items:center;">
                  <span style="font-size:23px;font-weight:600;">Open · Limited · Closed</span>
                  <span class="st-pill st-pill-ok">LIMITED MODE</span>
                </div>
                <div style="font-size:20px;color:var(--st-ink);line-height:1.45;">
                  Resolves allowed names in the boundary, checks SNI against the resolved host, and refuses raw IPs and ECH.
                </div>
                <div style="font-size:19px;color:var(--st-muted);">
                  Narrows exfiltration — does not stop abuse of an allowed host.
                </div>
              </div>
            </div>

            <div id="ar4-tls" class="st-card" style="padding:26px 28px;border-color:var(--st-accent-border);display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:25px;font-weight:600;">Selective TLS termination</span>
                <span class="st-pill st-pill-amber">per-VM CA · key outside</span>
              </div>

              <div class="st-card-amber" style="padding:20px 22px;display:flex;flex-direction:column;gap:10px;">
                <div class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-accent-hi);">TERMINATED ONLY FOR 3 HOST CLASSES</div>
                <div class="st-mono" style="font-size:20px;color:var(--st-ink);">1. api.anthropic.com <span style="font-family:var(--sans);color:var(--st-muted);">· model calls &amp; tokens</span></div>
                <div class="st-mono" style="font-size:20px;color:var(--st-ink);">2. api.github.com <span style="font-family:var(--sans);color:var(--st-muted);">· secret-receiving host</span></div>
                <div class="st-mono" style="font-size:20px;color:var(--st-ink);">3. registry.npmjs.org <span style="font-family:var(--sans);color:var(--st-muted);">· rule-named registry</span></div>
              </div>

              <div class="st-well" style="padding:16px 20px;display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:20px;color:var(--st-ink);">example.com · all other hosts</span>
                <span class="st-pill st-pill-ok">encrypted &amp; unread</span>
              </div>

              <div id="ar4-tls-fc" class="st-card-bad" style="padding:18px 22px;display:flex;flex-direction:column;gap:8px;">
                <div style="font-size:20px;font-weight:600;color:var(--st-ink);">
                  Upstreams validated against Mac trust store · SNI = Host/:authority
                </div>
                <div class="st-mono" style="font-size:19px;color:var(--st-bad);">
                  HTTP/3 UDP refused (TCP fallback) · CA removed / cert error → FAILS CLOSED + LOGGED
                </div>
              </div>
            </div>
          </div>
        </div>

        <div id="ar4-b" style="position:absolute;inset:0;visibility:hidden;opacity:0;">
          <div style="position:absolute;top:48px;left:96px;right:96px;text-align:center;">
            <h2 class="st-serif" style="font-size:56px;">Secret swap &amp; holds <span class="st-serif-gold">at the boundary.</span></h2>
          </div>

          <div id="ar4-bind" class="st-card-ok" style="position:absolute;left:96px;right:96px;top:156px;padding:22px 30px;display:flex;align-items:center;justify-content:space-between;gap:20px;">
            <div style="display:flex;align-items:center;gap:14px;">
              ${E.svgIcon('shield', 26, 'var(--st-ok)')}
              <span style="font-size:23px;font-weight:600;color:var(--st-ink);">Boundary holds cannot be bypassed when a call requires a Silo-held key. Registry rules bind in limited mode.</span>
            </div>
            <span class="st-pill st-pill-ok">SURVIVES ROOT</span>
          </div>

          <div id="ar4-swap" class="st-card-amber" style="position:absolute;left:96px;right:96px;top:276px;height:470px;padding:30px 34px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span style="font-size:25px;font-weight:600;">Placeholder swap strictly in declared place · echoes scrubbed</span>
              <span class="st-pill st-pill-amber">never in arbitrary bodies</span>
            </div>

            <svg width="1660" height="270" viewBox="0 0 1660 270" style="width:100%;height:auto;" aria-hidden="true">
              <rect x="6" y="64" width="380" height="140" rx="18" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="2" stroke-dasharray="7 5"/>
              <text x="196" y="106" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">INSIDE VM (.env)</text>
              <text x="196" y="148" text-anchor="middle" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="23" font-weight="600">silo_ref_4a9c</text>
              <text x="196" y="182" text-anchor="middle" fill="var(--st-accent-hi)" font-size="19">per-VM placeholder</text>

              <line x1="386" y1="134" x2="546" y2="134" stroke="var(--st-accent)" stroke-width="3.6"/>
              <circle id="ar4-pkt1" cx="420" cy="134" r="9" fill="var(--st-accent)"/>

              <rect x="546" y="34" width="360" height="200" rx="20" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2.8"/>
              <text x="726" y="82" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="22" font-weight="600">HELPER BOUNDARY</text>
              <text x="726" y="122" text-anchor="middle" fill="var(--st-ink)" font-size="20">1. Check validated host</text>
              <text x="726" y="158" text-anchor="middle" fill="var(--st-ink)" font-size="20">2. Swap Authorization header</text>
              <text x="726" y="196" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="19">3. Scrub raw / b64 / 12+ch reply</text>

              <path d="M 906 96 C 986 96, 1018 70, 1104 70" fill="none" stroke="var(--st-ok)" stroke-width="3.6"/>
              <circle id="ar4-pkt2" cx="990" cy="80" r="9" fill="var(--st-ok)"/>
              <rect x="1104" y="22" width="548" height="94" rx="16" fill="var(--st-svg-ok)" stroke="var(--st-ok)" stroke-width="2"/>
              <text x="1134" y="64" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="21" font-weight="600">api.github.com · real token ✓</text>
              <text x="1134" y="96" fill="var(--st-muted)" font-size="19">Compressed stream cut if echo leaks</text>

              <path d="M 906 172 C 986 172, 1018 198, 1104 198" fill="none" stroke="var(--st-bad)" stroke-width="3" stroke-dasharray="7 5"/>
              <rect x="1104" y="152" width="548" height="94" rx="16" fill="var(--st-svg-surface)" stroke="var(--st-bad-border)" stroke-width="1.8"/>
              <text x="1134" y="194" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="21" font-weight="600">pastebin.com · NOT swapped</text>
              <text x="1134" y="226" fill="var(--st-muted)" font-size="19">Denied by allowlist (not TLS-terminated)</text>
            </svg>
          </div>

          <div id="ar4-scope" class="st-well" style="position:absolute;left:96px;right:96px;top:774px;padding:22px 28px;display:flex;align-items:center;justify-content:space-between;gap:18px;">
            <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-accent-hi);">HONEST SCOPE</span>
            <span style="font-size:20px;color:var(--st-ink);">Prevents disclosure; path rules &amp; holds guard misuse. Signing keys (AWS SigV4), SSH keys &amp; DB passwords stay separate.</span>
          </div>
        </div>
      `;

      const beatA = root.querySelector<HTMLElement>('#ar4-a');
      const beatB = root.querySelector<HTMLElement>('#ar4-b');
      const modes = root.querySelector<HTMLElement>('#ar4-modes');
      const tls = root.querySelector<HTMLElement>('#ar4-tls');
      const tlsFc = root.querySelector<HTMLElement>('#ar4-tls-fc');
      const bind = root.querySelector<HTMLElement>('#ar4-bind');
      const swap = root.querySelector<HTMLElement>('#ar4-swap');
      const scope = root.querySelector<HTMLElement>('#ar4-scope');
      const pkt1 = root.querySelector('#ar4-pkt1');
      const pkt2 = root.querySelector('#ar4-pkt2');

      return (lt, _gt, mt) => {
        E.beat(beatA, lt, 0.0, l4 - 0.35, { inDur: 0.5, outDur: 0.45, yIn: 14, yOut: -12 });
        E.beat(beatB, lt, l4 - 0.1, null, { inDur: 0.55, yIn: 18 });

        E.reveal(modes, lt, l1 - 0.1, { y: 14, dur: 0.5 });
        E.reveal(tls, lt, l2 - 0.1, { x: 18, y: 0, dur: 0.55 });
        E.reveal(tlsFc, lt, l3 - 0.1, { y: 12, dur: 0.5 });

        E.reveal(bind, lt, l4, { y: 14, dur: 0.5 });
        E.reveal(swap, lt, l5 - 0.1, { y: 18, dur: 0.55 });
        E.reveal(scope, lt, l5 + 2.4, { y: 12, dur: 0.5 });

        const u = ((mt * 0.65) % 1 + 1) % 1;
        E.setAttr(pkt1, 'cx', (396 + u * 140).toFixed(2));
        E.setAttr(pkt2, 'cx', (918 + u * 176).toFixed(2));
        E.setAttr(pkt2, 'cy', E.lerp(96, 70, u).toFixed(2));
      };
    },

    // Scene 5: Disk Edge — Beat A (Honest Linux vs. macOS) -> Beat B (Untrusted Ring, Outside MISMATCH & Rewind)
    disk(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);
      const l4 = LS(meta, 4);
      const l5 = LS(meta, 5);

      root.innerHTML = `
        <div id="ar5-a" style="position:absolute;inset:0;">
          <div style="position:absolute;top:48px;left:96px;right:96px;text-align:center;">
            <h2 class="st-serif" style="font-size:56px;">Disk edge: <span class="st-serif-gold">outside journal, dirty bitmap &amp; delta checkpoints.</span></h2>
          </div>

          <div style="position:absolute;left:96px;right:96px;top:164px;height:604px;display:grid;grid-template-columns:1.06fr 0.94fr;gap:28px;">
            <div id="ar5-lin" class="st-card-ok" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('harddrive', 24, 'var(--st-ok)')}
                  <span style="font-size:26px;font-weight:600;">Linux · libkrun write hook</span>
                </div>
                <span class="st-pill st-pill-ok">Docker ready</span>
              </div>

              <div class="st-card" style="padding:22px 24px;display:flex;flex-direction:column;gap:12px;">
                <div style="font-size:21px;font-weight:600;color:var(--st-ink);">Two outside inputs (handles ext4 data=ordered):</div>
                <div class="st-well" style="padding:13px 16px;font-family:var(--mono);font-size:19px;">1. Committed <strong style="color:var(--st-ok);">ext4 jbd2</strong> metadata records</div>
                <div class="st-well" style="padding:13px 16px;font-family:var(--mono);font-size:19px;">2. Live <strong style="color:var(--st-accent-hi);">dirty-block bitmap</strong> mapped via extent trees</div>
              </div>

              <div class="st-well" style="padding:18px 20px;font-family:var(--mono);font-size:19px;line-height:1.75;color:var(--st-code-ink);">
                <div><span style="color:var(--st-ok);">CREATE</span> src/oauth/pkce.ts &nbsp;· (inode 812, gen 3)</div>
                <div><span style="color:var(--st-ok);">RENAME</span> auth.old → session.ts &nbsp;· exact by (inode, gen)</div>
                <div style="color:var(--st-accent-hi);">Copy-before-write delta checkpoints (pointer swap)</div>
              </div>
            </div>

            <div id="ar5-mac" class="st-card-info" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <div style="display:flex;align-items:center;gap:12px;">
                  ${E.svgIcon('monitor', 24, 'var(--st-info)')}
                  <span style="font-size:26px;font-weight:600;">macOS · VZ + NBD</span>
                </div>
                <span class="st-pill st-pill-info">APFS · live commits</span>
              </div>

              <div class="st-card" style="padding:22px 24px;display:flex;flex-direction:column;gap:12px;">
                <div style="font-size:21px;font-weight:600;color:var(--st-ink);">Disk path on Apple Virtualization.framework:</div>
                <div class="st-well" style="padding:14px 16px;font-size:20px;"><strong>Primary:</strong> NBD-served disk streams live APFS <span class="st-mono">nx_xid</span> commits &amp; delta checkpoints.</div>
                <div class="st-well" style="padding:14px 16px;font-size:20px;"><strong>Fallback:</strong> APFS copy-on-write clone diffs where Silo does not carry writes directly.</div>
              </div>

              <div class="st-well" style="padding:16px 20px;font-size:19px;color:var(--st-muted);">
                No shared-folder FUSE/virtio-fs slowdown on either OS.
              </div>
            </div>
          </div>

          <div class="st-well" style="position:absolute;left:96px;right:96px;top:792px;padding:18px 28px;display:flex;align-items:center;justify-content:space-between;">
            <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-muted);">DURABLE STATE SCOPE</span>
            <span style="font-size:20px;color:var(--st-ink);">Disk facts record durable writes; unflushed page-cache &amp; <span class="st-mono">tmpfs</span> never hit disk (streamed only as unverified Linux reports).</span>
          </div>
        </div>

        <div id="ar5-b" style="position:absolute;inset:0;visibility:hidden;opacity:0;">
          <div style="position:absolute;top:48px;left:96px;right:96px;text-align:center;">
            <h2 class="st-serif" style="font-size:56px;">Untrusted reports, <span style="color:var(--st-bad);">outside mismatch</span> &amp; rewind.</h2>
          </div>

          <div style="position:absolute;left:96px;right:96px;top:160px;height:476px;display:grid;grid-template-columns:0.94fr 1.06fr;gap:28px;">
            <div id="ar5-ring" class="st-card-info" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:24px;font-weight:600;">Linux kernel observer ring</span>
                <span class="st-pill st-pill-info">UNVERIFIED REPORTS</span>
              </div>

              <div style="display:flex;flex-direction:column;gap:12px;">
                <div class="st-well" style="padding:15px 18px;display:flex;justify-content:space-between;align-items:center;">
                  <span class="st-mono" style="font-size:20px;">pid 412 · npm → edit package.json</span>
                  <span class="st-pill st-pill-info" style="padding:4px 10px;">REPORT</span>
                </div>
                <div class="st-well" style="padding:15px 18px;display:flex;justify-content:space-between;align-items:center;">
                  <span class="st-mono" style="font-size:20px;">pid 419 · git → create .git/HEAD</span>
                  <span class="st-pill st-pill-info" style="padding:4px 10px;">REPORT</span>
                </div>
              </div>

              <div class="st-card" style="padding:16px 20px;font-size:19px;color:var(--st-ink);line-height:1.45;">
                Root owns the guest kernel. Rules <strong>never read reports</strong> — even when matched to disk facts, PID identity stays an unverified report.
              </div>
            </div>

            <div id="ar5-mm" class="st-card-bad" style="padding:26px 28px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:24px;font-weight:600;color:var(--st-bad);">Outside MISMATCH detection</span>
                <span class="st-pill st-pill-bad">NEEDS NO GUEST WITNESS</span>
              </div>

              <div class="st-well" style="padding:18px 20px;display:flex;flex-direction:column;gap:10px;font-family:var(--mono);font-size:19px;">
                <div><span style="color:var(--st-bad);">HOSTILE ROOT:</span> raw block write bypassing ext4</div>
                <div><span style="color:var(--st-accent-hi);">DIRTY BITMAP:</span> 48 blocks written at LBA 0x4a200</div>
                <div><span style="color:var(--st-ok);">JBD2 JOURNAL:</span> 0 metadata commits explain LBA 0x4a200</div>
                <div style="font-family:var(--sans);font-size:19px;color:var(--st-muted);margin-top:2px;">Linux ext4 path · opaque/encrypted volumes flagged separately.</div>
              </div>

              <div style="padding:18px 22px;border-radius:14px;background:var(--st-bad-wash-strong);border:2px solid var(--st-bad);display:flex;align-items:center;justify-content:space-between;">
                <span class="st-mono" style="font-size:21px;font-weight:600;color:var(--st-bad);">OUTSIDE MISMATCH</span>
                <span class="st-pill st-pill-amber">CHECKPOINT + PAUSE + ALERT</span>
              </div>
            </div>
          </div>

          <div id="ar5-bot" style="position:absolute;left:96px;right:96px;top:662px;display:grid;grid-template-columns:0.88fr 1.02fr 1.10fr;gap:22px;">
            <div class="st-card" style="padding:20px 22px;display:flex;flex-direction:column;gap:8px;">
              <span class="st-mono" style="font-size:19px;color:var(--st-muted);">DISPLAY FOLDING</span>
              <div style="font-size:21px;font-weight:600;">node_modules: 194,000 → 13</div>
              <div style="font-size:19px;color:var(--st-muted);">History preserved intact.</div>
            </div>

            <div class="st-card" style="padding:20px 22px;border-color:var(--st-accent-border);display:flex;flex-direction:column;gap:8px;">
              <span class="st-mono" style="font-size:19px;color:var(--st-accent-hi);">EVENT QUEUE FULL</span>
              <div style="font-size:21px;font-weight:600;">Explicit gap + reconcile + alert</div>
              <div style="font-size:19px;color:var(--st-muted);">Never silently drops history.</div>
            </div>

            <div class="st-card-amber" style="padding:20px 22px;display:flex;flex-direction:column;gap:8px;">
              <span class="st-mono" style="font-size:19px;color:var(--st-accent-hi);">COPY-BEFORE-WRITE REWIND</span>
              <div style="font-size:21px;font-weight:600;">Stopped disk restores in 1 click</div>
              <div style="font-size:19px;color:var(--st-ink);">Rewind = local disk · holds = external calls.</div>
            </div>
          </div>
        </div>
      `;

      const beatA = root.querySelector<HTMLElement>('#ar5-a');
      const beatB = root.querySelector<HTMLElement>('#ar5-b');
      const lin = root.querySelector<HTMLElement>('#ar5-lin');
      const mac = root.querySelector<HTMLElement>('#ar5-mac');
      const ring = root.querySelector<HTMLElement>('#ar5-ring');
      const mm = root.querySelector<HTMLElement>('#ar5-mm');
      const bot = root.querySelector<HTMLElement>('#ar5-bot');

      return (lt) => {
        E.beat(beatA, lt, 0.0, l3 - 0.35, { inDur: 0.5, outDur: 0.45, yIn: 14, yOut: -12 });
        E.beat(beatB, lt, l3 - 0.1, null, { inDur: 0.55, yIn: 18 });

        E.reveal(lin, lt, l0, { x: -16, y: 0, dur: 0.55 });
        E.reveal(mac, lt, l2 - 0.15, { x: 16, y: 0, dur: 0.55 });

        E.reveal(ring, lt, l3, { x: -16, y: 0, dur: 0.5 });
        E.reveal(mm, lt, l4 - 0.15, { x: 16, y: 0, dur: 0.55 });
        E.reveal(bot, lt, l5 - 0.15, { y: 16, dur: 0.55 });
      };
    },

    // Scene 6: Functional Core, Helper Compiled Evaluator, Crash Survival & Least-Privilege Extensions
    engine(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);
      const l4 = LS(meta, 4);

      root.innerHTML = `
        <div id="ar6-hdr" style="position:absolute;top:48px;left:96px;right:96px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">Functional core, imperative shell. <span class="st-serif-gold">Restarts without drops.</span></h2>
        </div>

        <div id="ar6-arch" style="position:absolute;left:96px;right:96px;top:154px;height:476px;display:grid;grid-template-columns:1.12fr 0.88fr;gap:28px;">
          <div class="st-card" style="padding:24px 26px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;align-items:center;justify-content:space-between;">
              <span class="st-mono" style="font-size:19px;font-weight:600;color:var(--st-muted);">CLIENTS: MAC APP · SILO CLI</span>
              <span id="ar6-eng-pill" class="st-pill st-pill-ok">ENGINE RUNNING</span>
            </div>

            <div id="ar6-eng-box" class="st-card-amber" style="padding:18px 20px;display:grid;grid-template-columns:1.15fr 0.85fr;gap:16px;">
              <div class="st-well" style="padding:16px 18px;border-color:var(--st-accent);">
                <div style="font-size:22px;font-weight:600;color:var(--st-accent-hi);">Pure Zig Core</div>
                <div style="font-size:19px;color:var(--st-muted);margin-top:4px;">Zero I/O · decides lifecycle · compiles rules</div>
              </div>
              <div class="st-well" style="padding:16px 18px;">
                <div style="font-size:22px;font-weight:600;color:var(--st-ink);">Drivers</div>
                <div style="font-size:19px;color:var(--st-muted);margin-top:4px;">Execute effects · IPC sockets</div>
              </div>
            </div>

            <svg width="880" height="44" viewBox="0 0 880 44" style="width:100%;height:44px;" aria-hidden="true">
              <line id="ar6-w1" x1="150" y1="0" x2="150" y2="44" stroke="var(--st-accent)" stroke-width="3"/>
              <line id="ar6-w2" x1="440" y1="0" x2="440" y2="44" stroke="var(--st-accent)" stroke-width="3"/>
              <line id="ar6-w3" x1="730" y1="0" x2="730" y2="44" stroke="var(--st-accent)" stroke-width="3"/>
            </svg>

            <div style="display:grid;grid-template-columns:1fr 1fr 1fr;gap:14px;">
              <div class="st-card-ok" style="padding:16px 16px;text-align:center;">
                <div class="st-mono" style="font-size:20px;font-weight:600;">Helper 01</div>
                <div class="st-mono" style="font-size:19px;color:var(--st-ok);margin-top:4px;">ENFORCING · 0 drops</div>
              </div>
              <div class="st-card-ok" style="padding:16px 16px;text-align:center;">
                <div class="st-mono" style="font-size:20px;font-weight:600;">Helper 02</div>
                <div class="st-mono" style="font-size:19px;color:var(--st-ok);margin-top:4px;">ENFORCING · 0 drops</div>
              </div>
              <div id="ar6-h3" class="st-card-ok" style="padding:16px 16px;text-align:center;">
                <div class="st-mono" style="font-size:20px;font-weight:600;">Helper 03</div>
                <div id="ar6-h3-st" class="st-mono" style="font-size:19px;color:var(--st-ok);margin-top:4px;">ENFORCING · 0 drops</div>
              </div>
            </div>
          </div>

          <div style="display:flex;flex-direction:column;gap:20px;">
            <div id="ar6-restart" class="st-card-ok" style="flex:1;padding:24px 26px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:24px;font-weight:600;">Engine restarts</span>
                <span class="st-pill st-pill-ok">CONNECTIONS STAY LIVE</span>
              </div>
              <div style="font-size:20px;color:var(--st-ink);line-height:1.45;">
                Helpers keep running their compiled rules at line speed (pending holds stay held until timeout or reconnect), then reconcile state when the engine returns.
              </div>
            </div>

            <div id="ar6-hcrash" class="st-card-bad" style="flex:0.86;padding:24px 26px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:24px;font-weight:600;color:var(--st-bad);">Helper crashes</span>
                <span class="st-pill st-pill-bad">FAILS CLOSED</span>
              </div>
              <div style="font-size:20px;color:var(--st-ink);line-height:1.45;">
                Its VM stops immediately so nothing runs unguarded. Every other computer keeps running.
              </div>
            </div>
          </div>
        </div>

        <div id="ar6-ext" class="st-card-violet" style="position:absolute;left:96px;right:96px;top:658px;padding:24px 28px;display:grid;grid-template-columns:1fr 1.25fr 0.78fr;gap:22px;align-items:center;">
          <div class="st-card" style="padding:18px 20px;">
            <div class="st-mono" style="font-size:19px;color:var(--st-ok);font-weight:600;">RULE-ONLY · NO VM</div>
            <div style="font-size:21px;font-weight:600;margin-top:6px;">Held calls · path guards</div>
            <div style="font-size:19px;color:var(--st-muted);margin-top:4px;">Zero extra VM overhead.</div>
          </div>
          <div class="st-card" style="padding:18px 20px;">
            <div class="st-mono" style="font-size:19px;color:var(--st-violet);font-weight:600;">STATEFUL · LEAST-PRIVILEGE VM</div>
            <div style="font-size:21px;font-weight:600;margin-top:6px;">Spend caps · Said vs. Done</div>
            <div style="font-size:19px;color:var(--st-muted);margin-top:4px;">No network or secrets unless declared.</div>
          </div>
          <div class="st-card-amber" style="padding:18px 20px;text-align:center;">
            <div class="st-mono" style="font-size:19px;color:var(--st-accent-hi);font-weight:600;">REPLAY FIRST</div>
            <div style="font-size:20px;font-weight:600;margin-top:6px;">Past record → Go live</div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar6-hdr');
      const arch = root.querySelector<HTMLElement>('#ar6-arch');
      const engPill = root.querySelector<HTMLElement>('#ar6-eng-pill');
      const engBox = root.querySelector<HTMLElement>('#ar6-eng-box');
      const wires = [1, 2, 3].map((i) => root.querySelector(`#ar6-w${i}`));
      const h3 = root.querySelector<HTMLElement>('#ar6-h3');
      const h3St = root.querySelector('#ar6-h3-st');
      const restart = root.querySelector<HTMLElement>('#ar6-restart');
      const hcrash = root.querySelector<HTMLElement>('#ar6-hcrash');
      const ext = root.querySelector<HTMLElement>('#ar6-ext');

      return (lt) => {
        E.reveal(hdr, lt, 0.0, { y: 14, dur: 0.5 });
        E.reveal(arch, lt, l0, { y: 16, dur: 0.55 });
        E.reveal(restart, lt, l1 + 1.5, { x: 16, y: 0, dur: 0.5 });
        E.reveal(hcrash, lt, l3 - 0.15, { x: 16, y: 0, dur: 0.5 });
        E.reveal(ext, lt, l4 - 0.15, { y: 18, dur: 0.55 });

        const restarting = lt >= l2 + 0.4 && lt <= l2 + 4.4;
        E.setClass(engPill, restarting ? 'st-pill st-pill-bad' : 'st-pill st-pill-ok');
        E.setText(engPill, restarting ? 'ENGINE RESTARTING...' : lt > l2 + 4.4 ? 'RECONCILED ✓' : 'ENGINE RUNNING');
        E.setClass(engBox, restarting ? 'st-card-bad' : 'st-card-amber');
        for (const w of wires) {
          E.setAttr(w, 'stroke-dasharray', restarting ? '6 6' : 'none');
          E.setAttr(w, 'stroke', restarting ? 'var(--st-bad)' : 'var(--st-accent)');
        }

        const h3Down = lt >= l3 + 0.5 && lt <= l4 + 0.5;
        E.setClass(h3, h3Down ? 'st-card-bad' : 'st-card-ok');
        E.setText(h3St, h3Down ? 'CRASH → VM STOPPED' : 'ENFORCING · 0 drops');
      };
    },

    // Scene 7: Beat A (Fault Simulation + Strict Fail-Closed Table) -> Beat B (Developer MIT End Card, 4.5s hold)
    verify(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="ar7-a" style="position:absolute;inset:0;">
          <div style="position:absolute;top:48px;left:96px;right:96px;text-align:center;">
            <h2 class="st-serif" style="font-size:56px;">Deterministic fault simulation &amp; <span class="st-serif-gold">fail-closed surface.</span></h2>
          </div>

          <div style="position:absolute;left:96px;right:96px;top:160px;height:730px;display:grid;grid-template-columns:1.12fr 0.88fr;gap:28px;">
            <div class="st-card-ok" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:space-between;">
              <div>
                <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:14px;">
                  <span style="font-size:25px;font-weight:600;">Deterministic Fault Simulator</span>
                  <span class="st-pill st-pill-ok">REAL ZIG CORE</span>
                </div>
                <div style="font-size:19px;color:var(--st-muted);margin-bottom:18px;">
                  Tests core state &amp; reconciliation under helper crashes, dropped facts &amp; lying reports (boundary tested separately).
                </div>

                <div style="display:flex;flex-direction:column;gap:12px;">
                  <div class="st-card" style="padding:15px 20px;display:flex;justify-content:space-between;align-items:center;">
                    <span class="st-mono" style="font-size:20px;font-weight:600;">invariant: no report or opinion can grant</span>
                    <span class="st-pill st-pill-ok" style="padding:4px 12px;">CHECKED</span>
                  </div>
                  <div class="st-card" style="padding:15px 20px;display:flex;justify-content:space-between;align-items:center;">
                    <span class="st-mono" style="font-size:20px;font-weight:600;">invariant: no rule reads unverified reports</span>
                    <span class="st-pill st-pill-ok" style="padding:4px 12px;">CHECKED</span>
                  </div>
                  <div class="st-card" style="padding:15px 20px;display:flex;justify-content:space-between;align-items:center;">
                    <span class="st-mono" style="font-size:20px;font-weight:600;">invariant: every hold terminates cleanly</span>
                    <span class="st-pill st-pill-ok" style="padding:4px 12px;">CHECKED</span>
                  </div>
                </div>
              </div>

              <div id="ar7-suites" style="display:flex;flex-direction:column;gap:12px;">
                <div style="display:flex;flex-wrap:wrap;gap:10px;">
                  <span class="st-pill st-pill-info">Bounded exhaustive sequences</span>
                  <span class="st-pill st-pill-violet">Parser fuzzing</span>
                  <span class="st-pill st-pill-amber">Hostile-guest boundary tests</span>
                </div>
                <div class="st-well" style="padding:14px 18px;font-size:19px;color:var(--st-muted);">
                  Boundary tests: raw disk writes, CA removal, HTTP/3, SNI spoof &amp; LAN/VPN probes. Preliminary Apple Silicon speed budgets tracked against native builds.
                </div>
              </div>
            </div>

            <div class="st-card-amber" style="padding:28px 30px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;align-items:center;justify-content:space-between;">
                <span style="font-size:25px;font-weight:600;">Fail-closed guarantees</span>
                <span class="st-pill st-pill-amber">DEFAULT DENY</span>
              </div>

              <div style="display:flex;flex-direction:column;gap:16px;flex:1;justify-content:center;">
                <div class="st-card" style="padding:18px 22px;display:flex;justify-content:space-between;align-items:center;">
                  <span style="font-size:21px;font-weight:600;">Helper crash</span>
                  <span class="st-pill st-pill-bad">VM stops</span>
                </div>
                <div class="st-card" style="padding:18px 22px;display:flex;justify-content:space-between;align-items:center;">
                  <span style="font-size:21px;font-weight:600;">TLS / CA failure</span>
                  <span class="st-pill st-pill-bad">fails closed + logged</span>
                </div>
                <div class="st-card" style="padding:18px 22px;display:flex;justify-content:space-between;align-items:center;">
                  <span style="font-size:21px;font-weight:600;">Hold timeout</span>
                  <span class="st-pill st-pill-amber">denied cleanly</span>
                </div>
                <div class="st-card" style="padding:18px 22px;display:flex;justify-content:space-between;align-items:center;">
                  <span style="font-size:21px;font-weight:600;">Event queue full</span>
                  <span class="st-pill st-pill-amber">gap + reconcile + alert</span>
                </div>
              </div>

              <div style="font-size:19px;color:var(--st-accent-hi);font-weight:500;">Every public guarantee links directly to checks in the repo.</div>
            </div>
          </div>
        </div>

        <div id="ar7-b" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:32px;text-align:center;visibility:hidden;opacity:0;">
          <div id="ar7-halo" style="position:absolute;width:660px;height:660px;border-radius:50%;background:radial-gradient(circle, var(--st-halo-amber), transparent 64%);pointer-events:none;"></div>
          <div style="display:flex;align-items:center;gap:28px;position:relative;z-index:2;color:var(--st-ink);">
            ${E.SILO_MARK(118, ['ar7-arc1', 'ar7-arc2', 'ar7-arc3'])}
            <span id="ar7-word" style="font-family:var(--sans);font-size:88px;font-weight:500;letter-spacing:-3.2px;color:var(--st-ink);">Silo</span>
          </div>

          <div id="ar7-sub" style="margin-top:26px;font-size:26px;font-weight:500;color:var(--st-ink);position:relative;z-index:2;">
            Open source (MIT) · Apple Silicon (macOS &amp; Linux VMs) · Claude Code, Codex &amp; SSH editors
          </div>

          <div id="ar7-urls" style="margin-top:30px;position:relative;z-index:2;">
            <div style="display:flex;flex-direction:column;align-items:center;gap:10px;">
              <div class="st-mono" style="font-size:28px;font-weight:600;color:var(--st-accent-hi);letter-spacing:0.03em;">github.com/amontlabs/silo</div>
              <div class="st-mono" style="font-size:20px;color:var(--st-muted);letter-spacing:0.04em;">silo.amontlabs.com &nbsp;·&nbsp; Architecture &amp; public plan</div>
            </div>
          </div>
        </div>
      `;

      const beatA = root.querySelector<HTMLElement>('#ar7-a');
      const beatB = root.querySelector<HTMLElement>('#ar7-b');
      const suites = root.querySelector<HTMLElement>('#ar7-suites');
      const halo = root.querySelector<HTMLElement>('#ar7-halo');
      const arc1 = root.querySelector('#ar7-arc1');
      const arc2 = root.querySelector('#ar7-arc2');
      const arc3 = root.querySelector('#ar7-arc3');
      const word = root.querySelector<HTMLElement>('#ar7-word');
      const sub = root.querySelector<HTMLElement>('#ar7-sub');
      const urls = root.querySelector<HTMLElement>('#ar7-urls');
      const swapT = l2 - 0.15;

      return (lt, _gt, mt) => {
        E.beat(beatA, lt, l0 - 0.1, swapT, { inDur: 0.55, outDur: 0.5, yIn: 14, yOut: -14 });
        E.reveal(suites, lt, l1 - 0.1, { y: 14, dur: 0.5 });

        const bStart = swapT + 0.15;
        E.beat(beatB, lt, bStart, null, { inDur: 0.72, yIn: 18 });
        E.setStrokeDraw(arc1, 220, E.P(lt, bStart + 0.05, 0.9, E.easeOutQuint));
        E.setStrokeDraw(arc2, 155, E.P(lt, bStart + 0.2, 0.85, E.easeOutQuint));
        E.setStrokeDraw(arc3, 90, E.P(lt, bStart + 0.35, 0.8, E.easeOutQuint));
        E.reveal(word, lt, bStart + 0.2, { x: 16, y: 0, dur: 0.65 });
        E.reveal(sub, lt, bStart + 0.55, { y: 12, dur: 0.6 });
        E.reveal(urls, lt, bStart + 0.85, { y: 12, dur: 0.6 });
        E.setOp(halo, E.P(lt, bStart + 0.1, 1.0, E.easeOutQuint) * (0.86 + 0.14 * Math.sin(mt * 2.0)));
      };
    },
  },
};
