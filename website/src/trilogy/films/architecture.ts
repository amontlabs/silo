import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

const LS = (meta: SceneMeta, i: number) => (meta.lines[i] ? meta.lines[i].localStart : 0);
const LE = (meta: SceneMeta, i: number) => (meta.lines[i] ? meta.lines[i].localEnd : meta.duration);

export const ARCHITECTURE_TIMELINE: TimelineData = {
  "title": "Silo · Technical Overview",
  "scenes": [
    {
      "index": 0,
      "id": "edge",
      "title": "Nothing inside is trusted",
      "start": 0.0,
      "end": 31.3342,
      "duration": 31.3342,
      "lines": [
        {
          "index": 0,
          "text": "Good systems architecture starts from one constraint. In Silo, that constraint is simple: never trust anything running inside the agent's environment.",
          "start": 0.5,
          "end": 9.4099,
          "localStart": 0.5,
          "localEnd": 9.4099,
          "duration": 8.9099
        },
        {
          "index": 1,
          "text": "Process wrappers share your host operating system. Containers share its kernel. A virtual machine narrows everything an untrusted agent can touch down to two virtual edges: the network and the disk.",
          "start": 9.6299,
          "end": 22.0294,
          "localStart": 9.6299,
          "localEnd": 22.0294,
          "duration": 12.3995
        },
        {
          "index": 2,
          "text": "Silo lives strictly outside both edges, in a separate operating system and address space that nothing inside can reach, inspect, or silence.",
          "start": 22.2494,
          "end": 30.9342,
          "localStart": 22.2494,
          "localEnd": 30.9342,
          "duration": 8.6848
        }
      ]
    },
    {
      "index": 1,
      "id": "separation",
      "title": "Core, drivers and helpers",
      "start": 31.3342,
      "end": 75.2864,
      "duration": 43.9522,
      "lines": [
        {
          "index": 0,
          "text": "Inside Silo itself, we split deciding from doing.",
          "start": 31.6842,
          "end": 34.6848,
          "localStart": 0.35,
          "localEnd": 3.3506,
          "duration": 3.0006
        },
        {
          "index": 1,
          "text": "Every client, including the desktop app, the command line, and external tools, is a thin view talking to one versioned engine API.",
          "start": 34.9048,
          "end": 42.99,
          "localStart": 3.5706,
          "localEnd": 11.6557,
          "duration": 8.0851
        },
        {
          "index": 2,
          "text": "At the center sits a pure deterministic core written in Zig. It touches no sockets, no files, and no hypervisors, with fixed memory, bounded loops, and no hidden side effects. Given a call, it emits numbered events and effects for drivers to execute.",
          "start": 43.21,
          "end": 58.6189,
          "localStart": 11.8757,
          "localEnd": 27.2847,
          "duration": 15.4089
        },
        {
          "index": 3,
          "text": "And each computer is owned by its own isolated helper process, holding the virtual machine and enforcing its boundary directly. If the engine crashes or restarts, every running helper stays up and keeps enforcing every rule without dropping a single connection.",
          "start": 58.8389,
          "end": 74.8864,
          "localStart": 27.5047,
          "localEnd": 43.5522,
          "duration": 16.0475
        }
      ]
    },
    {
      "index": 2,
      "id": "boundary",
      "title": "Boundary primitives",
      "start": 75.2864,
      "end": 117.9955,
      "duration": 42.709,
      "lines": [
        {
          "index": 0,
          "text": "Zoom into a helper's boundary, and you find only deterministic primitives, never domain policy.",
          "start": 75.6364,
          "end": 81.6322,
          "localStart": 0.35,
          "localEnd": 6.3457,
          "duration": 5.9958
        },
        {
          "index": 1,
          "text": "All outbound packets pass through a host-owned network stack, where your host and local network are unreachable even in open mode.",
          "start": 81.8522,
          "end": 89.1044,
          "localStart": 6.5657,
          "localEnd": 13.818,
          "duration": 7.2523
        },
        {
          "index": 2,
          "text": "Model traffic is read directly on the wire from outside, with no in-guest hooks an agent could tamper with or bypass.",
          "start": 89.3244,
          "end": 96.3043,
          "localStart": 14.038,
          "localEnd": 21.0179,
          "duration": 6.9799
        },
        {
          "index": 3,
          "text": "Deterministic rules allow, hold, or deny requests on exact facts, letting one call pause synchronously at the boundary without ever stalling the core.",
          "start": 96.5243,
          "end": 105.7224,
          "localStart": 21.2379,
          "localEnd": 30.436,
          "duration": 9.1981
        },
        {
          "index": 4,
          "text": "And secrets exist inside the computer only as placeholders, swapped mid-flight strictly to their permitted host, with echoed values scrubbed from replies and prompt-cache prefixes left intact.",
          "start": 105.9424,
          "end": 117.5955,
          "localStart": 30.656,
          "localEnd": 42.309,
          "duration": 11.653
        }
      ]
    },
    {
      "index": 3,
      "id": "disk",
      "title": "Reports and disk facts",
      "start": 117.9955,
      "end": 224.4757,
      "duration": 106.4803,
      "lines": [
        {
          "index": 0,
          "text": "Watching file changes outside a virtual machine used to force a bad tradeoff. Shared folders make builds twice as slow and small files over a hundred times slower. Diffing checkpoints lags behind and loses renames, and an inside watcher alone fails once an agent has full access.",
          "start": 118.3455,
          "end": 136.0553,
          "localStart": 0.35,
          "localEnd": 18.0598,
          "duration": 17.7098
        },
        {
          "index": 1,
          "text": "Every virtual disk write already passes through Silo's helper. Silo copies only the small file system journal right in memory, with zero extra disk reads and virtually zero overhead on Apple Silicon, decoding each checksummed commit every five seconds, or in milliseconds on an explicit save, for creates, edits, deletes, and exact renames.",
          "start": 136.2752,
          "end": 157.6825,
          "localStart": 18.2798,
          "localEnd": 39.687,
          "duration": 21.4073
        },
        {
          "index": 2,
          "text": "On Linux, Silo pairs that with a small observer built into its locked-down kernel, streaming processes and live mutations, including memory-only and short-lived files, over a lockless ring in milliseconds. Because it runs inside the guest, everything from it stays an unverified report that rules can never read.",
          "start": 157.9025,
          "end": 177.1771,
          "localStart": 39.907,
          "localEnd": 59.1816,
          "duration": 19.2746
        },
        {
          "index": 3,
          "text": "Both streams stamp the same file identity, generation, and transaction keys, never guessing by timestamps. Seconds later, the disk commit locks in the fact and marks the report matched, or flags a mismatch if anything inside lied or bypassed the file system. Memory-only files stay unverified reports.",
          "start": 177.3971,
          "end": 196.3681,
          "localStart": 59.4016,
          "localEnd": 78.3726,
          "duration": 18.971
        },
        {
          "index": 4,
          "text": "Generated directories like package trees and container layers fold down from hundreds of thousands of events to a handful of lines, while bursts coalesce without touching history. If a buffer overflows or commits stall, Silo writes an explicit gap and reconciles back to exact disk truth.",
          "start": 196.5881,
          "end": 214.0959,
          "localStart": 78.5926,
          "localEnd": 96.1004,
          "duration": 17.5078
        },
        {
          "index": 5,
          "text": "Checkpoints go back to one job: instant copy-on-write rewind and forks, plus reconciling the stream, while idle computers return unused memory to the host.",
          "start": 214.3159,
          "end": 224.0757,
          "localStart": 96.3204,
          "localEnd": 106.0803,
          "duration": 9.7598
        }
      ]
    },
    {
      "index": 4,
      "id": "policy",
      "title": "Isolated extensions",
      "start": 224.4757,
      "end": 271.8165,
      "duration": 47.3407,
      "lines": [
        {
          "index": 0,
          "text": "Because the core stays unopinionated, anything that knows a domain, like spend budgets, package-age gates, or checking claims against facts, lives outside the core as an extension.",
          "start": 224.8257,
          "end": 235.2746,
          "localStart": 0.35,
          "localEnd": 10.7989,
          "duration": 10.4489
        },
        {
          "index": 1,
          "text": "This split only works because the privilege boundary is enforced by construction. In the core's access model, only an exact fact or the user can grant access. An opinion or inside report can trigger only a protective precaution: holding a call, taking a checkpoint, pausing, or alerting. Granting or destroying from a guess is simply unrepresentable.",
          "start": 235.4946,
          "end": 256.844,
          "localStart": 11.0189,
          "localEnd": 32.3682,
          "duration": 21.3494
        },
        {
          "index": 2,
          "text": "Any extension that executes code runs in its own isolated virtual machine with only the channels its manifest declares, able to replay against recorded history before going live, and physically incapable of weakening your rules.",
          "start": 257.064,
          "end": 271.4165,
          "localStart": 32.5882,
          "localEnd": 46.9407,
          "duration": 14.3525
        }
      ]
    },
    {
      "index": 5,
      "id": "verification",
      "title": "Deterministic checks",
      "start": 271.8165,
      "end": 304.5511,
      "duration": 32.7346,
      "lines": [
        {
          "index": 0,
          "text": "Keeping the core pure unlocks the final piece of the architecture: deterministic verification.",
          "start": 272.1665,
          "end": 277.7353,
          "localStart": 0.35,
          "localEnd": 5.9188,
          "duration": 5.5688
        },
        {
          "index": 1,
          "text": "A fault simulator drives the real core across millions of random event orderings and engine crashes, injecting dropped facts, delayed deliveries, and lying guest reports while checking every invariant at every step.",
          "start": 277.9553,
          "end": 290.8518,
          "localStart": 6.1388,
          "localEnd": 19.0353,
          "duration": 12.8965
        },
        {
          "index": 2,
          "text": "Real virtual machine builds face hostile escape suites, startup and memory budgets are measured on real hardware, and every public guarantee stays tied to a passing check.",
          "start": 291.0718,
          "end": 301.1511,
          "localStart": 19.2553,
          "localEnd": 29.3346,
          "duration": 10.0793
        }
      ]
    }
  ],
  "totalDuration": 304.5511,
  "audioDuration": 305.0011
};

export const ARCHITECTURE_SUBTITLES: SubtitleCue[] = [
  { start: 0.5, end: 3.67, text: "Good systems architecture starts from one constraint.", index: 1 },
  { start: 3.69, end: 5.96, text: "In Silo, that constraint is simple:", index: 2 },
  { start: 5.98, end: 9.36, text: "never trust anything running inside the agent's environment.", index: 3 },
  { start: 9.6299, end: 12.81, text: "Process wrappers share your host operating system.", index: 4 },
  { start: 12.83, end: 14.93, text: "Containers share its kernel.", index: 5 },
  { start: 14.95, end: 17.8, text: "A virtual machine narrows everything an untrusted", index: 6 },
  { start: 17.82, end: 22.02, text: "agent can touch down to two virtual edges: the network and the disk.", index: 7 },
  { start: 22.2494, end: 24.62, text: "Silo lives strictly outside both edges,", index: 8 },
  { start: 24.64, end: 29.95, text: "in a separate operating system and address space that nothing inside can reach, inspect,", index: 9 },
  { start: 29.97, end: 30.96, text: "or silence.", index: 10 },
  { start: 31.6842, end: 34.73, text: "Inside Silo itself, we split deciding from doing.", index: 11 },
  { start: 34.9048, end: 39.84, text: "Every client, including the desktop app, the command line, and external tools,", index: 12 },
  { start: 39.86, end: 42.97, text: "is a thin view talking to one versioned engine API.", index: 13 },
  { start: 43.21, end: 46.73, text: "At the center sits a pure deterministic core written in Zig.", index: 14 },
  { start: 46.75, end: 52.5, text: "It touches no sockets, no files, and no hypervisors, with fixed memory, bounded loops,", index: 15 },
  { start: 52.52, end: 54.25, text: "and no hidden side effects.", index: 16 },
  { start: 54.27, end: 58.66, text: "Given a call, it emits numbered events and effects for drivers to execute.", index: 17 },
  { start: 58.8389, end: 62.56, text: "And each computer is owned by its own isolated helper process,", index: 18 },
  { start: 62.58, end: 66.68, text: "holding the virtual machine and enforcing its boundary directly.", index: 19 },
  { start: 66.7, end: 69.01, text: "If the engine crashes or restarts,", index: 20 },
  { start: 69.03, end: 72.33, text: "every running helper stays up and keeps enforcing every rule", index: 21 },
  { start: 72.35, end: 74.89, text: "without dropping a single connection.", index: 22 },
  { start: 75.6364, end: 80.06, text: "Zoom into a helper's boundary, and you find only deterministic primitives,", index: 23 },
  { start: 80.08, end: 81.63, text: "never domain policy.", index: 24 },
  { start: 81.8522, end: 85.19, text: "All outbound packets pass through a host-owned network stack,", index: 25 },
  { start: 85.21, end: 89.03, text: "where your host and local network are unreachable even in open mode.", index: 26 },
  { start: 89.3244, end: 92.65, text: "Model traffic is read directly on the wire from outside,", index: 27 },
  { start: 92.67, end: 96.36, text: "with no in-guest hooks an agent could tamper with or bypass.", index: 28 },
  { start: 96.5243, end: 100.63, text: "Deterministic rules allow, hold, or deny requests on exact facts,", index: 29 },
  { start: 100.65, end: 105.72, text: "letting one call pause synchronously at the boundary without ever stalling the core.", index: 30 },
  { start: 105.9424, end: 109.42, text: "And secrets exist inside the computer only as placeholders,", index: 31 },
  { start: 109.44, end: 112.59, text: "swapped mid-flight strictly to their permitted host,", index: 32 },
  { start: 112.61, end: 117.45, text: "with echoed values scrubbed from replies and prompt-cache prefixes left intact.", index: 33 },
  { start: 118.3455, end: 123.13, text: "Watching file changes outside a virtual machine used to force a bad tradeoff.", index: 34 },
  { start: 123.15, end: 128.67, text: "Shared folders make builds twice as slow and small files over a hundred times slower.", index: 35 },
  { start: 128.69, end: 131.93, text: "Diffing checkpoints lags behind and loses renames,", index: 36 },
  { start: 131.95, end: 136.1, text: "and an inside watcher alone fails once an agent has full access.", index: 37 },
  { start: 136.2752, end: 140.0, text: "Every virtual disk write already passes through Silo's helper.", index: 38 },
  { start: 140.02, end: 143.89, text: "Silo copies only the small file system journal right in memory,", index: 39 },
  { start: 143.91, end: 148.35, text: "with zero extra disk reads and virtually zero overhead on Apple Silicon,", index: 40 },
  { start: 148.37, end: 151.51, text: "decoding each checksummed commit every five seconds,", index: 41 },
  { start: 151.53, end: 157.73, text: "or in milliseconds on an explicit save, for creates, edits, deletes, and exact renames.", index: 42 },
  { start: 157.9025, end: 162.81, text: "On Linux, Silo pairs that with a small observer built into its locked-down kernel,", index: 43 },
  { start: 162.83, end: 168.21, text: "streaming processes and live mutations, including memory-only and short-lived files,", index: 44 },
  { start: 168.23, end: 170.62, text: "over a lockless ring in milliseconds.", index: 45 },
  { start: 170.64, end: 172.88, text: "Because it runs inside the guest,", index: 46 },
  { start: 172.9, end: 177.11, text: "everything from it stays an unverified report that rules can never read.", index: 47 },
  { start: 177.3971, end: 182.27, text: "Both streams stamp the same file identity, generation, and transaction keys,", index: 48 },
  { start: 182.29, end: 184.42, text: "never guessing by timestamps.", index: 49 },
  { start: 184.44, end: 188.9, text: "Seconds later, the disk commit locks in the fact and marks the report matched,", index: 50 },
  { start: 188.92, end: 193.54, text: "or flags a mismatch if anything inside lied or bypassed the file system.", index: 51 },
  { start: 193.56, end: 196.42, text: "Memory-only files stay unverified reports.", index: 52 },
  { start: 196.5881, end: 200.29, text: "Generated directories like package trees and container layers fold down", index: 53 },
  { start: 200.31, end: 204.18, text: "from hundreds of thousands of events to a handful of lines,", index: 54 },
  { start: 204.2, end: 207.4, text: "while bursts coalesce without touching history.", index: 55 },
  { start: 207.42, end: 209.85, text: "If a buffer overflows or commits stall,", index: 56 },
  { start: 209.87, end: 214.08, text: "Silo writes an explicit gap and reconciles back to exact disk truth.", index: 57 },
  { start: 214.3159, end: 218.59, text: "Checkpoints go back to one job: instant copy-on-write rewind and forks,", index: 58 },
  { start: 218.61, end: 224.09, text: "plus reconciling the stream, while idle computers return unused memory to the host.", index: 59 },
  { start: 224.8257, end: 229.96, text: "Because the core stays unopinionated, anything that knows a domain, like spend budgets,", index: 60 },
  { start: 229.98, end: 232.92, text: "package-age gates, or checking claims against facts,", index: 61 },
  { start: 232.94, end: 235.32, text: "lives outside the core as an extension.", index: 62 },
  { start: 235.4946, end: 239.94, text: "This split only works because the privilege boundary is enforced by construction.", index: 63 },
  { start: 239.96, end: 244.83, text: "In the core's access model, only an exact fact or the user can grant access.", index: 64 },
  { start: 244.85, end: 249.93, text: "An opinion or inside report can trigger only a protective precaution: holding a call,", index: 65 },
  { start: 249.95, end: 253.02, text: "taking a checkpoint, pausing, or alerting.", index: 66 },
  { start: 253.04, end: 256.88, text: "Granting or destroying from a guess is simply unrepresentable.", index: 67 },
  { start: 257.064, end: 261.66, text: "Any extension that executes code runs in its own isolated virtual machine", index: 68 },
  { start: 261.68, end: 264.53, text: "with only the channels its manifest declares,", index: 69 },
  { start: 264.55, end: 268.49, text: "able to replay against recorded history before going live,", index: 70 },
  { start: 268.51, end: 271.47, text: "and physically incapable of weakening your rules.", index: 71 },
  { start: 272.1665, end: 275.69, text: "Keeping the core pure unlocks the final piece of the architecture:", index: 72 },
  { start: 275.71, end: 277.78, text: "deterministic verification.", index: 73 },
  { start: 277.9553, end: 279.79, text: "A fault simulator drives the real core", index: 74 },
  { start: 279.81, end: 285.25, text: "across millions of random event orderings and engine crashes, injecting dropped facts,", index: 75 },
  { start: 285.27, end: 286.67, text: "delayed deliveries,", index: 76 },
  { start: 286.69, end: 290.77, text: "and lying guest reports while checking every invariant at every step.", index: 77 },
  { start: 291.0718, end: 294.22, text: "Real virtual machine builds face hostile escape suites,", index: 78 },
  { start: 294.24, end: 297.57, text: "startup and memory budgets are measured on real hardware,", index: 79 },
  { start: 297.59, end: 301.06, text: "and every public guarantee stays tied to a passing check.", index: 80 },
];

export const architectureFilm: FilmModule = {
  id: 'architecture',
  timeline: ARCHITECTURE_TIMELINE,
  subtitles: ARCHITECTURE_SUBTITLES,
  blueprint: true,
  xfade: 0.72,
  previewTime: 62.5,
  idleAnimated: false,
  scenes: {
    edge(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="ar1-hdr" style="position:absolute;top:68px;left:110px;right:110px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">Nothing inside the computer <span class="st-serif-gold">is trusted.</span></h2>
        </div>

        <div style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:grid;grid-template-columns:0.86fr 0.86fr 1.28fr;gap:26px;">
          <div id="ar1-c1" class="st-card" style="padding:32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-pill st-pill-bad" style="margin-bottom:18px;">PROCESS WRAPPER</span>
              <h3 style="font-size:32px;font-weight:500;">Shares host OS</h3>
            </div>
            <svg width="390" height="230" viewBox="0 0 390 230" style="display:block;margin:auto;">
              <rect x="8" y="12" width="374" height="206" rx="18" fill="var(--st-svg-surface)" stroke="var(--st-bad-border)" stroke-width="1.8"/>
              <text x="26" y="42" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="12">SHARED HOST OS</text>
              <rect x="26" y="64" width="154" height="128" rx="12" fill="var(--st-svg-bad)" stroke="var(--st-bad)" stroke-width="1.5"/>
              <text x="103" y="134" text-anchor="middle" fill="var(--st-ink)" font-size="20" font-weight="500">Agent</text>
              <line x1="180" y1="128" x2="210" y2="128" stroke="var(--st-bad)" stroke-width="2" stroke-dasharray="4 4"/>
              <rect x="210" y="64" width="154" height="128" rx="12" fill="var(--st-svg-well)" stroke="var(--st-line)" stroke-width="1.5"/>
              <text x="287" y="134" text-anchor="middle" fill="var(--st-muted)" font-size="20" font-weight="500">Your Host</text>
            </svg>
            <div class="st-well" style="padding:20px;display:flex;flex-wrap:wrap;gap:10px;">
              <span class="st-pill st-pill-bad">host files</span>
              <span class="st-pill st-pill-bad">localhost</span>
              <span class="st-pill st-pill-bad">processes</span>
              <span class="st-pill st-pill-bad">keys</span>
            </div>
          </div>

          <div id="ar1-c2" class="st-card" style="padding:32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-pill st-pill-amber" style="margin-bottom:18px;">CONTAINER</span>
              <h3 style="font-size:32px;font-weight:500;">Shares kernel</h3>
            </div>
            <svg width="390" height="230" viewBox="0 0 390 230" style="display:block;margin:auto;">
              <rect x="22" y="18" width="160" height="114" rx="14" fill="var(--st-svg-surface)" stroke="var(--st-accent-border)" stroke-width="1.5"/>
              <text x="102" y="82" text-anchor="middle" fill="var(--st-ink)" font-size="20" font-weight="500">Container</text>
              <rect x="208" y="18" width="160" height="114" rx="14" fill="var(--st-svg-well)" stroke="var(--st-line)" stroke-width="1.5"/>
              <text x="288" y="82" text-anchor="middle" fill="var(--st-muted)" font-size="20" font-weight="500">Host</text>
              <rect x="22" y="148" width="346" height="64" rx="12" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="1.8"/>
              <text x="195" y="186" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="14">ONE SHARED KERNEL</text>
            </svg>
            <div class="st-well" style="padding:20px;display:flex;flex-wrap:wrap;gap:10px;">
              <span class="st-pill st-pill-amber">shared kernel</span>
              <span class="st-pill st-pill-amber">syscalls</span>
              <span class="st-pill st-pill-muted">no macOS</span>
            </div>
          </div>

          <div id="ar1-c3" class="st-card-amber" style="padding:30px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span class="st-pill st-pill-ok">${E.svgIcon('check', 13, 'var(--st-ok)')} VIRTUAL MACHINE</span>
              <span class="st-mono" style="font-size:14px;color:var(--st-accent-hi);">2 EDGES ONLY</span>
            </div>

            <svg width="680" height="460" viewBox="0 0 680 460" style="display:block;margin:auto;">
              <rect id="ar1-outer" x="14" y="16" width="652" height="428" rx="26" fill="var(--st-svg-bg)" stroke="var(--st-accent)" stroke-width="2.6"/>
              <text x="42" y="54" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="14">SILO · SEPARATE OS</text>

              <rect x="44" y="84" width="352" height="328" rx="18" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="1.8" stroke-dasharray="7 6"/>
              <text x="220" y="174" text-anchor="middle" fill="var(--st-ink)" font-size="32" font-weight="500">Guest VM</text>
              <text x="220" y="212" text-anchor="middle" fill="var(--st-muted)" font-size="18">Own kernel &amp; memory</text>
              <rect x="82" y="256" width="276" height="48" rx="10" fill="var(--st-svg-well)" stroke="var(--st-line)"/>
              <text x="220" y="286" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="15">full access inside</text>
              <rect x="82" y="320" width="276" height="48" rx="10" fill="var(--st-bad-wash)" stroke="var(--st-bad-border)"/>
              <text x="220" y="350" text-anchor="middle" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="14">cannot reach Silo</text>

              <line x1="396" y1="184" x2="466" y2="184" stroke="var(--st-accent)" stroke-width="2.8"/>
              <circle id="ar1-p1" cx="404" cy="184" r="6" fill="var(--st-svg-dot-light)" stroke="var(--st-accent)" stroke-width="1.5"/>
              <rect x="466" y="142" width="174" height="84" rx="14" fill="var(--st-svg-surface)" stroke="var(--st-accent)" stroke-width="1.8"/>
              <text x="553" y="191" text-anchor="middle" fill="var(--st-ink)" font-size="22" font-weight="500">Network</text>

              <line x1="396" y1="320" x2="466" y2="320" stroke="var(--st-ok)" stroke-width="2.8"/>
              <circle id="ar1-p2" cx="404" cy="320" r="6" fill="var(--st-svg-dot-light)" stroke="var(--st-ok)" stroke-width="1.5"/>
              <rect x="466" y="278" width="174" height="84" rx="14" fill="var(--st-svg-ok)" stroke="var(--st-ok)" stroke-width="1.8"/>
              <text x="553" y="327" text-anchor="middle" fill="var(--st-ink)" font-size="22" font-weight="500">Virtual Disk</text>
            </svg>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar1-hdr');
      const c1 = root.querySelector<HTMLElement>('#ar1-c1');
      const c2 = root.querySelector<HTMLElement>('#ar1-c2');
      const c3 = root.querySelector<HTMLElement>('#ar1-c3');
      const outer = root.querySelector('#ar1-outer');
      const p1 = root.querySelector('#ar1-p1');
      const p2 = root.querySelector('#ar1-p2');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l1 + 5, x: 955, y: 540, z: 1.006 },
          { t: meta.duration + 0.3, x: 995, y: 540, z: 1.032 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, 0.0, { y: 18, dur: 0.65 });
        const dim = E.P(lt, l2 - 0.1, 0.8, E.easeOutQuint);
        E.reveal(c1, lt, l1 - 0.2, { y: 24, dur: 0.62, maxOp: E.lerp(1, 0.54, dim) });
        E.reveal(c2, lt, l1 + 3.2, { y: 24, dur: 0.62, maxOp: E.lerp(1, 0.54, dim) });
        E.reveal(c3, lt, l1 + 6.4, { y: 24, dur: 0.7 });
        E.setStrokeDraw(outer, 2200, E.P(lt, l2 - 0.1, 1.2, E.easeOutQuint));

        const u = ((mt * 0.72) % 1 + 1) % 1;
        E.setAttr(p1, 'cx', (400 + u * 62).toFixed(3));
        E.setAttr(p2, 'cx', (400 + ((u + 0.5) % 1) * 62).toFixed(3));
      };
    },

    separation(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);
      const crashT = l3 + 6.8;
      const recoverT = l3 + 11.4;

      root.innerHTML = `
        <div id="ar2-hdr" style="position:absolute;top:66px;left:110px;right:110px;display:flex;justify-content:space-between;align-items:center;">
          <h2 class="st-serif" style="font-size:54px;">The core <span class="st-serif-gold">decides</span>, and drivers <span style="color:var(--st-ok);">act outside.</span></h2>
          <span id="ar2-status" class="st-pill st-pill-ok" style="font-size:19px;padding:9px 18px;">ALL PROCESSES RUNNING</span>
        </div>

        <div style="position:absolute;left:110px;right:110px;top:188px;height:686px;display:flex;flex-direction:column;justify-content:space-between;">
          <div id="ar2-t1" class="st-card" style="padding:22px 32px;display:flex;align-items:center;justify-content:space-between;">
            <div style="display:flex;align-items:center;gap:14px;">
              <span class="st-mono" style="font-size:19px;color:var(--st-info);letter-spacing:0.06em;">THIN CLIENTS</span>
              <span class="st-pill st-pill-info" style="font-size:19px;padding:8px 16px;">Desktop App</span>
              <span class="st-pill st-pill-info" style="font-size:19px;padding:8px 16px;">CLI</span>
              <span class="st-pill st-pill-info" style="font-size:19px;padding:8px 16px;">Tools</span>
            </div>
            <span class="st-mono" style="font-size:19px;color:var(--st-muted);">One versioned Engine API</span>
          </div>

          <div id="ar2-t2" class="st-card-amber" style="padding:30px 36px;display:grid;grid-template-columns:1.28fr 0.72fr;gap:28px;align-items:center;position:relative;overflow:hidden;">
            <div id="ar2-crash-tint" style="position:absolute;inset:0;background:var(--st-bad-wash-strong);opacity:0;pointer-events:none;"></div>
            <div style="position:relative;z-index:2;">
              <div style="display:flex;align-items:center;gap:12px;margin-bottom:14px;">
                <span class="st-pill st-pill-amber" style="font-size:19px;padding:8px 16px;">PURE ZIG CORE</span>
                <span id="ar2-eng-pill" class="st-pill st-pill-ok" style="font-size:19px;padding:8px 16px;">● RUNNING</span>
              </div>
              <div style="font-size:32px;font-weight:500;margin-bottom:16px;">call → events + effects</div>
              <div style="display:flex;flex-wrap:wrap;gap:10px;">
                <span class="st-pill st-pill-muted">no sockets</span>
                <span class="st-pill st-pill-muted">no files</span>
                <span class="st-pill st-pill-muted">no hypervisors</span>
                <span class="st-pill st-pill-amber">fixed memory · bounded loops</span>
              </div>
            </div>
            <div class="st-well" style="padding:26px;position:relative;z-index:2;">
              <div class="st-mono" style="font-size:19px;color:var(--st-accent-hi);margin-bottom:10px;">DRIVERS</div>
              <div style="font-size:23px;font-weight:500;">Execute side effects outside the core</div>
            </div>
          </div>

          <div style="display:flex;justify-content:space-around;padding:0 120px;">
            <span class="st-mono" style="font-size:19px;color:var(--st-ok);">▼ isolated process</span>
            <span class="st-mono" style="font-size:19px;color:var(--st-ok);">▼ isolated process</span>
            <span class="st-mono" style="font-size:19px;color:var(--st-ok);">▼ isolated process</span>
          </div>

          <div id="ar2-t3" style="display:grid;grid-template-columns:repeat(3,1fr);gap:24px;">
            <div class="st-card-ok" style="padding:26px;display:flex;flex-direction:column;gap:14px;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:24px;font-weight:500;">Helper 01</span>
                <span class="st-pill st-pill-ok">● ENFORCING</span>
              </div>
              <div class="st-well" style="padding:14px 16px;font-family:var(--mono);font-size:19px;color:var(--st-ok);">VM + boundary · 0 drops</div>
            </div>
            <div class="st-card-ok" style="padding:26px;display:flex;flex-direction:column;gap:14px;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:24px;font-weight:500;">Helper 02</span>
                <span class="st-pill st-pill-ok">● ENFORCING</span>
              </div>
              <div class="st-well" style="padding:14px 16px;font-family:var(--mono);font-size:19px;color:var(--st-ok);">VM + desktop · active</div>
            </div>
            <div class="st-card-ok" style="padding:26px;display:flex;flex-direction:column;gap:14px;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:24px;font-weight:500;">Helper 03</span>
                <span class="st-pill st-pill-ok">● ENFORCING</span>
              </div>
              <div class="st-well" style="padding:14px 16px;font-family:var(--mono);font-size:19px;color:var(--st-ok);">outlives engine restarts</div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar2-hdr');
      const t1 = root.querySelector<HTMLElement>('#ar2-t1');
      const t2 = root.querySelector<HTMLElement>('#ar2-t2');
      const t3 = root.querySelector<HTMLElement>('#ar2-t3');
      const crashTint = root.querySelector<HTMLElement>('#ar2-crash-tint');
      const engPill = root.querySelector('#ar2-eng-pill');
      const status = root.querySelector('#ar2-status');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l2 + 4, x: 960, y: 530, z: 1.01 },
          { t: l3 + 4, x: 960, y: 556, z: 1.022 },
          { t: meta.duration + 0.3, x: 960, y: 548, z: 1.032 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.reveal(t1, lt, l1 - 0.15, { y: 20, dur: 0.62 });
        E.reveal(t2, lt, l2 - 0.15, { y: 24, dur: 0.68 });
        E.reveal(t3, lt, l3 - 0.15, { y: 26, dur: 0.7 });

        const crashIn = E.P(lt, crashT, 0.55, E.easeOutQuint);
        const crashOut = E.P(lt, recoverT, 0.65, E.easeOutQuint);
        const down = Math.max(0, crashIn - crashOut);

        E.setOp(crashTint, down * (0.75 + 0.25 * Math.sin(mt * 8)));
        E.setStyle(t2, 'borderColor', E.lerpToken('accent', 'bad', down));

        if (down > 0.35) {
          E.setClass(engPill, 'st-pill st-pill-bad');
          E.setText(engPill, '✕ RESTARTING...');
          E.setClass(status, 'st-pill st-pill-amber');
          E.setText(status, 'ENGINE DOWN · ALL HELPERS STILL ENFORCING');
        } else if (lt > recoverT + 0.4) {
          E.setClass(engPill, 'st-pill st-pill-ok');
          E.setText(engPill, '● RECONNECTED');
          E.setClass(status, 'st-pill st-pill-ok');
          E.setText(status, 'RECOVERED · 0 DROPPED CONNECTIONS');
        } else {
          E.setClass(engPill, 'st-pill st-pill-ok');
          E.setText(engPill, '● RUNNING');
          E.setClass(status, 'st-pill st-pill-ok');
          E.setText(status, 'ALL PROCESSES RUNNING');
        }
      };
    },

    boundary(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);
      const l4 = LS(meta, 4);

      root.innerHTML = `
        <div id="ar3-hdr" style="position:absolute;top:68px;left:110px;right:110px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">The boundary gives primitives and <span class="st-serif-gold">leaves policy outside.</span></h2>
        </div>

        <div id="ar3-a" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:grid;grid-template-columns:repeat(3,1fr);gap:26px;">
          <div id="ar3-p1" class="st-card" style="padding:34px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-pill st-pill-info" style="margin-bottom:20px;">PRIMITIVE 01</span>
              <h3 style="font-size:32px;font-weight:500;">Host Network Stack</h3>
            </div>
            <div class="st-well" style="padding:22px;display:flex;flex-direction:column;gap:14px;font-family:var(--mono);font-size:15px;">
              <div style="display:flex;justify-content:space-between;"><span style="color:var(--st-muted);">modes</span><span style="color:var(--st-info);">Open · Limited · Closed</span></div>
              <div style="display:flex;justify-content:space-between;"><span style="color:var(--st-muted);">host loopback</span><span style="color:var(--st-bad);">dropped</span></div>
              <div style="display:flex;justify-content:space-between;"><span style="color:var(--st-muted);">LAN</span><span style="color:var(--st-bad);">dropped</span></div>
            </div>
            <div class="st-card-bad" style="padding:22px;text-align:center;font-size:20px;font-weight:500;">Host &amp; LAN unreachable</div>
          </div>

          <div id="ar3-p2" class="st-card" style="padding:34px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-pill st-pill-ok" style="margin-bottom:20px;">PRIMITIVE 02</span>
              <h3 style="font-size:32px;font-weight:500;">Wire Reading</h3>
            </div>
            <div class="st-well" style="padding:22px;display:flex;flex-direction:column;gap:14px;font-family:var(--mono);font-size:15px;">
              <div style="display:flex;justify-content:space-between;"><span style="color:var(--st-muted);">auth</span><span style="color:var(--st-ok);">API keys &amp; subs</span></div>
              <div style="display:flex;justify-content:space-between;"><span style="color:var(--st-muted);">in-guest hooks</span><span style="color:var(--st-ok);">none</span></div>
              <div style="display:flex;justify-content:space-between;"><span style="color:var(--st-muted);">tamper</span><span style="color:var(--st-ok);">unreachable</span></div>
            </div>
            <div class="st-card-ok" style="padding:22px;text-align:center;font-size:20px;font-weight:500;">Read strictly outside VM</div>
          </div>

          <div id="ar3-p3" class="st-card-amber" style="padding:34px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-pill st-pill-amber" style="margin-bottom:20px;">PRIMITIVE 03</span>
              <h3 style="font-size:32px;font-weight:500;">Sync Allow / Hold / Deny</h3>
            </div>
            <div class="st-well" style="padding:22px;display:flex;flex-direction:column;gap:14px;font-family:var(--mono);font-size:15px;">
              <div style="display:flex;justify-content:space-between;"><span style="color:var(--st-muted);">input</span><span style="color:var(--st-accent-hi);">exact wire facts</span></div>
              <div style="display:flex;justify-content:space-between;"><span style="color:var(--st-muted);">held call</span><span style="color:var(--st-accent-hi);">pauses in helper</span></div>
              <div style="display:flex;justify-content:space-between;"><span style="color:var(--st-muted);">core</span><span style="color:var(--st-ok);">never stalled</span></div>
            </div>
            <div class="st-well" style="padding:22px;">
              <svg width="420" height="72" viewBox="0 0 420 72" style="display:block;width:100%;">
                <line x1="12" y1="22" x2="408" y2="22" stroke="var(--st-line-hi)" stroke-width="2.6"/>
                <circle id="ar3-flow" cx="24" cy="22" r="5.5" fill="var(--st-ok)"/>
                <text x="12" y="11" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="11">CORE KEEPS FLOWING</text>
                <line x1="12" y1="56" x2="210" y2="56" stroke="var(--st-accent)" stroke-width="2.6"/>
                <rect x="210" y="42" width="96" height="26" rx="6" fill="var(--st-accent-wash-strong)" stroke="var(--st-accent)"/>
                <text x="258" y="59" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="12">⏸ HELD</text>
              </svg>
            </div>
          </div>
        </div>

        <div id="ar3-b" class="st-card-amber" style="position:absolute;left:110px;right:110px;top:196px;height:668px;padding:34px;display:flex;flex-direction:column;justify-content:space-between;">
          <div style="display:flex;justify-content:space-between;align-items:center;">
            <span class="st-pill st-pill-amber" style="font-size:14px;padding:8px 16px;">PRIMITIVE 04 · SECRET SWAP</span>
            <span class="st-pill st-pill-ok" style="font-size:14px;padding:8px 16px;">prompt-cache intact</span>
          </div>

          <svg width="1632" height="470" viewBox="0 0 1632 470" style="display:block;margin:auto;">
            <rect x="14" y="48" width="440" height="374" rx="20" fill="var(--st-svg-bg)" stroke="var(--st-line-hi)" stroke-width="1.8" stroke-dasharray="7 6"/>
            <text x="44" y="96" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="14">INSIDE GUEST VM</text>
            <text x="44" y="148" fill="var(--st-ink)" font-size="30" font-weight="500">Stable Placeholder</text>
            <rect x="44" y="186" width="380" height="64" rx="12" fill="var(--st-svg-well)" stroke="var(--st-line)"/>
            <text x="234" y="225" text-anchor="middle" fill="var(--st-info)" font-family="IBM Plex Mono" font-size="16">silo_placeholder_4a9c</text>
            <text x="44" y="376" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="15">← scrubbed reply</text>

            <line x1="454" y1="218" x2="574" y2="218" stroke="var(--st-info)" stroke-width="3.2"/>
            <circle id="ar3-s1" cx="468" cy="218" r="7.5" fill="var(--st-info)"/>

            <rect x="574" y="28" width="484" height="414" rx="24" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2.6"/>
            <text x="816" y="78" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="15">HELPER BOUNDARY</text>
            <text x="816" y="128" text-anchor="middle" fill="var(--st-ink)" font-size="30" font-weight="500">Swap &amp; Scrub</text>
            <rect x="610" y="166" width="412" height="72" rx="12" fill="var(--st-svg-bg)" stroke="var(--st-accent-border)"/>
            <text x="816" y="208" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="16">Swap on permitted host only</text>
            <rect x="610" y="258" width="412" height="68" rx="12" fill="var(--st-svg-bg)" stroke="var(--st-ok-border)"/>
            <text x="816" y="298" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="16">← Scrub echoed values</text>
            <rect x="610" y="346" width="412" height="62" rx="12" fill="var(--st-info-wash)" stroke="var(--st-info-border)"/>
            <text x="816" y="383" text-anchor="middle" fill="var(--st-info)" font-family="IBM Plex Mono" font-size="15">Prompt-cache prefix preserved</text>

            <line x1="1058" y1="218" x2="1178" y2="218" stroke="var(--st-ok)" stroke-width="3.2"/>
            <circle id="ar3-s2" cx="1072" cy="218" r="7.5" fill="var(--st-ok)"/>
            <line x1="1178" y1="298" x2="1058" y2="298" stroke="var(--st-accent-hi)" stroke-width="2.6" stroke-dasharray="6 5"/>
            <line x1="574" y1="298" x2="454" y2="298" stroke="var(--st-ok)" stroke-width="2.6" stroke-dasharray="6 5"/>
            <circle id="ar3-s3" cx="1162" cy="298" r="6.5" fill="var(--st-accent)"/>

            <rect x="1178" y="48" width="440" height="374" rx="20" fill="var(--st-svg-ok)" stroke="var(--st-ok-border)" stroke-width="1.8"/>
            <text x="1208" y="96" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="14">PERMITTED HOST</text>
            <text x="1208" y="148" fill="var(--st-ink)" font-size="30" font-weight="500">Real Credential</text>
            <rect x="1208" y="186" width="380" height="64" rx="12" fill="var(--st-svg-well)" stroke="var(--st-ok-border)"/>
            <text x="1398" y="225" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="16">Bearer ••••••••</text>
          </svg>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar3-hdr');
      const a = root.querySelector<HTMLElement>('#ar3-a');
      const b = root.querySelector<HTMLElement>('#ar3-b');
      const p1 = root.querySelector<HTMLElement>('#ar3-p1');
      const p2 = root.querySelector<HTMLElement>('#ar3-p2');
      const p3 = root.querySelector<HTMLElement>('#ar3-p3');
      const flow = root.querySelector('#ar3-flow');
      const s1 = root.querySelector('#ar3-s1');
      const s2 = root.querySelector('#ar3-s2');
      const s3 = root.querySelector('#ar3-s3');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l4 - 0.5, x: 965, y: 540, z: 1.02 },
          { t: l4 + 0.5, x: 958, y: 540, z: 0.995 },
          { t: meta.duration + 0.3, x: 960, y: 540, z: 1.024 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.beat(a, lt, l0 - 0.1, l4 - 0.35, { inDur: 0.65, outDur: 0.58 });
        E.beat(b, lt, l4 - 0.12, null, { inDur: 0.68 });

        E.reveal(p1, lt, l1 - 0.2, { y: 24, dur: 0.62 });
        E.reveal(p2, lt, l2 - 0.2, { y: 24, dur: 0.62 });
        E.reveal(p3, lt, l3 - 0.2, { y: 24, dur: 0.62 });

        const uf = ((mt * 0.8) % 1 + 1) % 1;
        E.setAttr(flow, 'cx', (18 + uf * 384).toFixed(3));
        E.setAttr(s1, 'cx', (460 + uf * 108).toFixed(3));
        E.setAttr(s2, 'cx', (1064 + uf * 108).toFixed(3));
        E.setAttr(s3, 'cx', (1172 - uf * 108).toFixed(3));
      };
    },

    disk(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);
      const l4 = LS(meta, 4);
      const l5 = LS(meta, 5);
      const d0 = meta.lines[0].duration;
      const d3 = meta.lines[3].duration;
      const d4 = meta.lines[4].duration;

      root.innerHTML = `
        <div id="ar4-hdr" style="position:absolute;top:68px;left:110px;right:110px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">Inside reports stay separate from <span class="st-serif-gold">disk facts.</span></h2>
        </div>

        <div id="ar4-a" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:flex;flex-direction:column;justify-content:space-between;">
          <div style="display:grid;grid-template-columns:repeat(3,1fr);gap:22px;height:158px;">
            <div id="ar4-x1" class="st-card" style="padding:26px 28px;display:flex;justify-content:space-between;align-items:center;">
              <div>
                <div class="st-mono" style="font-size:13px;color:var(--st-bad);margin-bottom:8px;">SHARED FOLDER</div>
                <div style="font-size:24px;font-weight:500;">2×–192× slower</div>
              </div>
              <span class="st-pill st-pill-bad">✕</span>
            </div>

            <div id="ar4-x2" class="st-card" style="padding:26px 28px;display:flex;justify-content:space-between;align-items:center;">
              <div>
                <div class="st-mono" style="font-size:13px;color:var(--st-accent-hi);margin-bottom:8px;">DIFF CHECKPOINTS</div>
                <div style="font-size:24px;font-weight:500;">Lags · loses renames</div>
              </div>
              <span class="st-pill st-pill-bad">✕</span>
            </div>

            <div id="ar4-x3" class="st-card" style="padding:26px 28px;display:flex;justify-content:space-between;align-items:center;">
              <div>
                <div class="st-mono" style="font-size:13px;color:var(--st-bad);margin-bottom:8px;">INSIDE WATCHER ALONE</div>
                <div style="font-size:24px;font-weight:500;">Untrustworthy with sudo</div>
              </div>
              <span class="st-pill st-pill-bad">✕</span>
            </div>
          </div>

          <div id="ar4-good" class="st-card-ok" style="height:484px;padding:30px 34px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span class="st-pill st-pill-ok" style="font-size:14px;padding:8px 16px;">${E.svgIcon('harddrive', 14, 'var(--st-ok)')} OUTSIDE DISK JOURNAL TAP</span>
              <span class="st-mono" style="font-size:14px;color:var(--st-ok);">~0% OVERHEAD · 0 EXTRA DISK READS</span>
            </div>

            <div style="display:grid;grid-template-columns:1.02fr 0.98fr;gap:28px;align-items:center;flex:1;margin-top:10px;">
              <svg width="790" height="330" viewBox="0 0 790 330" style="display:block;width:100%;height:auto;">
                <rect x="8" y="64" width="186" height="144" rx="16" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="1.8" stroke-dasharray="6 5"/>
                <text x="101" y="126" text-anchor="middle" fill="var(--st-ink)" font-size="24" font-weight="500">Guest VM</text>
                <text x="101" y="158" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="13">disk writes</text>

                <line x1="194" y1="116" x2="572" y2="116" stroke="var(--st-line-hi)" stroke-width="3"/>
                <polygon points="572,116 558,108 558,124" fill="var(--st-wire)"/>
                <text x="383" y="96" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="12">NORMAL WRITES PASS STRAIGHT THROUGH</text>
                <circle id="ar4-dp1" cx="240" cy="116" r="5.5" fill="var(--st-muted)"/>
                <circle id="ar4-dp2" cx="430" cy="116" r="5.5" fill="var(--st-muted)"/>

                <rect x="576" y="62" width="204" height="106" rx="16" fill="var(--st-svg-bg)" stroke="var(--st-line-hi)" stroke-width="1.8"/>
                <text x="678" y="110" text-anchor="middle" fill="var(--st-ink)" font-size="22" font-weight="500">Disk Image</text>
                <text x="678" y="140" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="13">native speed</text>

                <path d="M352 116 L352 206" fill="none" stroke="var(--st-ok)" stroke-width="2.8"/>
                <circle cx="352" cy="116" r="7" fill="var(--st-ok)"/>
                <circle id="ar4-jp0" cx="352" cy="140" r="6" fill="var(--st-svg-dot-light)" stroke="var(--st-ok)" stroke-width="1.5"/>

                <rect x="234" y="206" width="236" height="108" rx="16" fill="var(--st-svg-ok)" stroke="var(--st-ok)" stroke-width="2"/>
                <text x="352" y="252" text-anchor="middle" fill="var(--st-ink)" font-size="21" font-weight="500">Memory Tap</text>
                <text x="352" y="282" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="13">64 MB journal only</text>

                <line x1="470" y1="260" x2="572" y2="260" stroke="var(--st-ok)" stroke-width="3"/>
                <polygon points="572,260 558,252 558,268" fill="var(--st-ok)"/>
                <circle id="ar4-jp1" cx="486" cy="260" r="6" fill="var(--st-svg-dot-light)" stroke="var(--st-ok)" stroke-width="1.5"/>

                <rect x="576" y="206" width="204" height="108" rx="16" fill="var(--st-svg-ok)" stroke="var(--st-ok-border)" stroke-width="2"/>
                <text x="678" y="252" text-anchor="middle" fill="var(--st-ink)" font-size="21" font-weight="500">Host Thread</text>
                <text x="678" y="282" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="13">~1% of 1 core</text>
              </svg>

              <div class="st-well" style="padding:26px 28px;display:flex;flex-direction:column;gap:18px;font-family:var(--mono);font-size:16px;">
                <div style="display:flex;justify-content:space-between;align-items:center;">
                  <span><span style="color:var(--st-ok);">CREATE</span> &nbsp;src/oauth/pkce.ts</span>
                  <span style="color:var(--st-muted);">~5s · commit</span>
                </div>
                <div style="display:flex;justify-content:space-between;align-items:center;">
                  <span><span style="color:var(--st-info);">EDIT</span>   &nbsp;&nbsp;&nbsp;src/server/routes.ts</span>
                  <span style="color:var(--st-ok);">18ms · fsync</span>
                </div>
                <div style="display:flex;justify-content:space-between;align-items:center;">
                  <span><span style="color:var(--st-accent-hi);">RENAME</span> &nbsp;auth.old → session.ts</span>
                  <span style="color:var(--st-ok);">exact</span>
                </div>
                <div style="display:flex;justify-content:space-between;align-items:center;">
                  <span><span style="color:var(--st-bad);">DELETE</span> &nbsp;tmp/debug_dump.sql</span>
                  <span style="color:var(--st-muted);">~5s · commit</span>
                </div>
              </div>
            </div>
          </div>
        </div>

        <div id="ar4-b" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:grid;grid-template-columns:0.95fr 1.05fr;gap:28px;">
          <div style="display:flex;flex-direction:column;gap:24px;">
            <div id="ar4-s1" class="st-card-info" style="flex:1;padding:30px 32px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span class="st-pill st-pill-info" style="font-size:13px;padding:7px 14px;">${E.svgIcon('zap', 13, 'var(--st-info)')} LINUX KERNEL RING</span>
                <span class="st-mono" style="font-size:13px;color:var(--st-info);">MILLISECONDS</span>
              </div>
              <div style="font-size:29px;font-weight:500;">Live processes &amp; mutations</div>
              <svg width="690" height="44" viewBox="0 0 690 44" style="display:block;width:100%;">
                <line x1="8" y1="22" x2="676" y2="22" stroke="var(--st-info-border)" stroke-width="2.6" stroke-dasharray="6 5"/>
                <circle id="ar4-k1" cx="40" cy="22" r="6" fill="var(--st-info)"/>
                <circle id="ar4-k2" cx="260" cy="22" r="6" fill="var(--st-info-bright)"/>
                <circle id="ar4-k3" cx="480" cy="22" r="6" fill="var(--st-info)"/>
              </svg>
              <div style="display:flex;flex-wrap:wrap;gap:10px;align-items:center;">
                <span class="st-pill st-pill-muted">RAM-only &amp; short-lived</span>
                <span class="st-pill st-pill-info">inode · gen · tid</span>
                <span class="st-pill st-pill-muted">REPORT · unverified</span>
              </div>
            </div>

            <div id="ar4-s2" class="st-card-ok" style="flex:1;padding:30px 32px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span class="st-pill st-pill-ok" style="font-size:13px;padding:7px 14px;">${E.svgIcon('shield', 13, 'var(--st-ok)')} OUTSIDE DISK JOURNAL</span>
                <span class="st-mono" style="font-size:13px;color:var(--st-ok);">~5s OR FSYNC</span>
              </div>
              <div style="font-size:29px;font-weight:500;">Checksummed disk commits</div>
              <svg width="690" height="44" viewBox="0 0 690 44" style="display:block;width:100%;">
                <line x1="8" y1="22" x2="676" y2="22" stroke="var(--st-ok)" stroke-width="3"/>
                <circle id="ar4-d1" cx="120" cy="22" r="6.5" fill="var(--st-svg-dot-light)" stroke="var(--st-ok)" stroke-width="1.6"/>
                <circle id="ar4-d2" cx="460" cy="22" r="6.5" fill="var(--st-ok)"/>
              </svg>
              <div style="display:flex;flex-wrap:wrap;gap:10px;align-items:center;">
                <span class="st-pill st-pill-ok">exact renames</span>
                <span class="st-pill st-pill-ok">inode · gen · tid</span>
                <span class="st-pill st-pill-ok">FACT · disk</span>
              </div>
            </div>
          </div>

          <div id="ar4-join" class="st-card" style="padding:32px 34px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span id="ar4-join-title" style="font-size:26px;font-weight:500;">Live Record Stream</span>
              <span id="ar4-join-badge" class="st-pill st-pill-info">unverified live</span>
            </div>

            <div style="display:flex;flex-direction:column;gap:18px;flex:1;justify-content:center;">
              <div id="ar4-m1" class="st-well" style="padding:22px 24px;display:flex;justify-content:space-between;align-items:center;">
                <div>
                  <div class="st-mono" style="font-size:16px;color:var(--st-ink);">edit src/routes.ts</div>
                  <div class="st-mono" style="font-size:13px;color:var(--st-muted);margin-top:4px;">pid 412 · npm · inode 9812 · tid 44</div>
                </div>
                <span id="ar4-m1-pill" class="st-pill st-pill-muted">REPORT · LIVE</span>
              </div>

              <div id="ar4-m2" class="st-well" style="padding:22px 24px;display:flex;justify-content:space-between;align-items:center;">
                <div>
                  <div class="st-mono" style="font-size:16px;color:var(--st-ink);">rename auth.old → session.ts</div>
                  <div class="st-mono" style="font-size:13px;color:var(--st-muted);margin-top:4px;">pid 412 · git · same inode+gen</div>
                </div>
                <span id="ar4-m2-pill" class="st-pill st-pill-muted">REPORT · LIVE</span>
              </div>

              <div id="ar4-m3" class="st-well" style="padding:22px 24px;border-style:dashed;display:flex;justify-content:space-between;align-items:center;">
                <div>
                  <div class="st-mono" style="font-size:16px;color:var(--st-muted);">/tmp/scratch.sock</div>
                  <div class="st-mono" style="font-size:13px;color:var(--st-faint);margin-top:4px;">RAM only · never hit disk</div>
                </div>
                <span class="st-pill st-pill-muted">REPORT ONLY</span>
              </div>

              <div id="ar4-m4" class="st-well" style="padding:22px 24px;border-color:var(--st-bad-border);background:var(--st-bad-wash);display:flex;justify-content:space-between;align-items:center;">
                <div>
                  <div class="st-mono" style="font-size:16px;color:var(--st-bad);">raw disk block write</div>
                  <div class="st-mono" style="font-size:13px;color:var(--st-accent-hi);margin-top:4px;">bypassed FS · no kernel report</div>
                </div>
                <span class="st-pill st-pill-bad">MISMATCH</span>
              </div>
            </div>
          </div>
        </div>

        <div id="ar4-c" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:grid;grid-template-columns:1.12fr 0.92fr;gap:28px;">
          <div class="st-card" style="padding:34px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:25px;font-weight:500;">Append-Only Record</span>
              <span class="st-pill st-pill-amber">never silent</span>
            </div>
            <div style="display:flex;flex-direction:column;gap:18px;flex:1;justify-content:center;">
              <div id="ar4-r1" class="st-well" style="padding:22px 24px;display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:17px;">#4021 · Outside disk commit</span>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>
              <div id="ar4-r2" class="st-well" style="padding:22px 24px;border-color:var(--st-info-border);display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:17px;color:var(--st-info);">#4022 · node_modules (194k → 13)</span>
                <span class="st-pill st-pill-info">FOLDED</span>
              </div>
              <div id="ar4-r3" class="st-well" style="padding:22px 24px;border-color:var(--st-accent-border);background:var(--st-accent-wash);display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:17px;color:var(--st-accent-hi);">#4023 · Overflow / commit stall</span>
                <span class="st-pill st-pill-amber">EXPLICIT GAP</span>
              </div>
              <div id="ar4-r4" class="st-well" style="padding:22px 24px;border-color:var(--st-ok-border);display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:17px;color:var(--st-ok);">#4024 · Checkpoint reconcile</span>
                <span class="st-pill st-pill-ok">HEALED · 0.6s</span>
              </div>
            </div>
          </div>

          <div id="ar4-eff" style="display:flex;flex-direction:column;gap:26px;">
            <div class="st-card-info" style="flex:1;padding:36px;display:flex;flex-direction:column;justify-content:center;gap:30px;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:25px;font-weight:500;">Copy-on-Write Checkpoints</span>
                <span class="st-pill st-pill-info">one job: rewind</span>
              </div>
              <div style="display:grid;grid-template-columns:repeat(6,1fr);gap:10px;">
                <div style="height:84px;border-radius:12px;background:var(--st-svg-block-shared);border:1.5px solid var(--st-info-border);display:flex;align-items:center;justify-content:center;font-family:var(--mono);font-size:13px;color:var(--st-info);">shared</div>
                <div style="height:84px;border-radius:12px;background:var(--st-svg-block-shared);border:1.5px solid var(--st-info-border);display:flex;align-items:center;justify-content:center;font-family:var(--mono);font-size:13px;color:var(--st-info);">shared</div>
                <div style="height:84px;border-radius:12px;background:var(--st-svg-block-shared);border:1.5px solid var(--st-info-border);display:flex;align-items:center;justify-content:center;font-family:var(--mono);font-size:13px;color:var(--st-info);">shared</div>
                <div style="height:84px;border-radius:12px;background:var(--st-svg-block-shared);border:1.5px solid var(--st-info-border);display:flex;align-items:center;justify-content:center;font-family:var(--mono);font-size:13px;color:var(--st-info);">shared</div>
                <div style="height:84px;border-radius:12px;background:var(--st-svg-block-shared);border:1.5px solid var(--st-info-border);display:flex;align-items:center;justify-content:center;font-family:var(--mono);font-size:13px;color:var(--st-info);">shared</div>
                <div style="height:84px;border-radius:12px;background:var(--st-accent-wash-strong);border:1.5px solid var(--st-accent);display:flex;align-items:center;justify-content:center;font-family:var(--mono);font-size:13px;color:var(--st-accent-hi);">delta</div>
              </div>
            </div>

            <div class="st-card-ok" style="flex:1;padding:36px;display:flex;flex-direction:column;justify-content:center;gap:30px;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:25px;font-weight:500;">Idle Memory Return</span>
                <span id="ar4-ram-lbl" class="st-pill st-pill-ok">IDLE RAM: 4.0 GB</span>
              </div>
              <div style="height:24px;border-radius:999px;background:var(--st-svg-bar-track);border:1px solid var(--st-ok-border);overflow:hidden;">
                <div id="ar4-ram-bar" style="height:100%;width:100%;transform-origin:0 50%;transform:scaleX(0.86);background:linear-gradient(90deg,var(--st-ok-bright),var(--st-info-bright));border-radius:999px;"></div>
              </div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar4-hdr');
      const a = root.querySelector<HTMLElement>('#ar4-a');
      const b = root.querySelector<HTMLElement>('#ar4-b');
      const c = root.querySelector<HTMLElement>('#ar4-c');
      const x1 = root.querySelector<HTMLElement>('#ar4-x1');
      const x2 = root.querySelector<HTMLElement>('#ar4-x2');
      const x3 = root.querySelector<HTMLElement>('#ar4-x3');
      const good = root.querySelector<HTMLElement>('#ar4-good');
      const dp1 = root.querySelector('#ar4-dp1');
      const dp2 = root.querySelector('#ar4-dp2');
      const jp0 = root.querySelector('#ar4-jp0');
      const jp1 = root.querySelector('#ar4-jp1');
      const s1 = root.querySelector<HTMLElement>('#ar4-s1');
      const s2 = root.querySelector<HTMLElement>('#ar4-s2');
      const join = root.querySelector<HTMLElement>('#ar4-join');
      const joinTitle = root.querySelector('#ar4-join-title');
      const joinBadge = root.querySelector('#ar4-join-badge');
      const k1 = root.querySelector('#ar4-k1');
      const k2 = root.querySelector('#ar4-k2');
      const k3 = root.querySelector('#ar4-k3');
      const d1 = root.querySelector('#ar4-d1');
      const d2 = root.querySelector('#ar4-d2');
      const m1 = root.querySelector<HTMLElement>('#ar4-m1');
      const m2 = root.querySelector<HTMLElement>('#ar4-m2');
      const m3 = root.querySelector<HTMLElement>('#ar4-m3');
      const m4 = root.querySelector<HTMLElement>('#ar4-m4');
      const m1Pill = root.querySelector('#ar4-m1-pill');
      const m2Pill = root.querySelector('#ar4-m2-pill');
      const r1 = root.querySelector<HTMLElement>('#ar4-r1');
      const r2 = root.querySelector<HTMLElement>('#ar4-r2');
      const r3 = root.querySelector<HTMLElement>('#ar4-r3');
      const r4 = root.querySelector<HTMLElement>('#ar4-r4');
      const eff = root.querySelector<HTMLElement>('#ar4-eff');
      const ramBar = root.querySelector<HTMLElement>('#ar4-ram-bar');
      const ramLbl = root.querySelector('#ar4-ram-lbl');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l2 - 0.5, x: 964, y: 542, z: 1.018 },
          { t: l2 + 0.5, x: 958, y: 540, z: 0.994 },
          { t: l4 - 0.5, x: 964, y: 540, z: 1.02 },
          { t: l4 + 0.5, x: 958, y: 540, z: 0.995 },
          { t: meta.duration + 0.3, x: 960, y: 540, z: 1.024 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.beat(a, lt, l0 - 0.1, l2 - 0.35, { inDur: 0.65, outDur: 0.58 });
        E.beat(b, lt, l2 - 0.12, l4 - 0.35, { inDur: 0.68, outDur: 0.58 });
        E.beat(c, lt, l4 - 0.12, null, { inDur: 0.68 });

        const dimX = E.P(lt, l1 - 0.1, 0.75, E.easeOutQuint);
        E.reveal(x1, lt, l0 + d0 * 0.22, { y: 18, dur: 0.58, maxOp: E.lerp(1, 0.62, dimX) });
        E.reveal(x2, lt, l0 + d0 * 0.56, { y: 18, dur: 0.58, maxOp: E.lerp(1, 0.62, dimX) });
        E.reveal(x3, lt, l0 + d0 * 0.74, { y: 18, dur: 0.58, maxOp: E.lerp(1, 0.62, dimX) });
        E.reveal(good, lt, l1 - 0.15, { y: 24, dur: 0.68 });

        const ud = ((mt * 0.62) % 1 + 1) % 1;
        E.setAttr(dp1, 'cx', (204 + ud * 356).toFixed(3));
        E.setAttr(dp2, 'cx', (204 + ((ud + 0.5) % 1) * 356).toFixed(3));
        const uj = ((mt * 0.78) % 1 + 1) % 1;
        E.setAttr(jp0, 'cy', (120 + uj * 82).toFixed(3));
        E.setAttr(jp1, 'cx', (474 + uj * 90).toFixed(3));

        E.reveal(s1, lt, l2 - 0.05, { x: -20, y: 0, dur: 0.62 });
        E.reveal(s2, lt, l2 + 0.55, { x: -20, y: 0, dur: 0.62 });
        E.reveal(join, lt, l2 + 0.25, { x: 22, y: 0, dur: 0.65 });
        E.reveal(m1, lt, l2 + 1.8, { y: 12, dur: 0.52 });
        E.reveal(m2, lt, l2 + 4.0, { y: 12, dur: 0.52 });
        E.reveal(m3, lt, l2 + 7.2, { y: 12, dur: 0.52 });
        E.reveal(m4, lt, l3 + d3 * 0.56, { y: 12, dur: 0.55 });

        const matchU = E.P(lt, l3 + d3 * 0.3, 0.75, E.easeOutQuint);
        if (lt >= l3 + d3 * 0.28) {
          E.setText(joinTitle, 'Deterministic Key Match');
          E.setClass(joinBadge, 'st-pill st-pill-amber');
          E.setText(joinBadge, 'no clock guesses');
          const borderCol = E.lerpToken('line', 'ok', matchU * 0.75);
          E.setStyle(m1, 'borderColor', borderCol);
          E.setStyle(m2, 'borderColor', borderCol);
          E.setClass(m1Pill, 'st-pill st-pill-ok');
          E.setText(m1Pill, 'FACT · MATCHED');
          E.setClass(m2Pill, 'st-pill st-pill-ok');
          E.setText(m2Pill, 'FACT · MATCHED');
        } else {
          E.setText(joinTitle, 'Live Record Stream');
          E.setClass(joinBadge, 'st-pill st-pill-info');
          E.setText(joinBadge, 'unverified live');
          const baseBorder = E.tokenHex('line');
          E.setStyle(m1, 'borderColor', baseBorder);
          E.setStyle(m2, 'borderColor', baseBorder);
          E.setClass(m1Pill, 'st-pill st-pill-muted');
          E.setText(m1Pill, 'REPORT · LIVE');
          E.setClass(m2Pill, 'st-pill st-pill-muted');
          E.setText(m2Pill, 'REPORT · LIVE');
        }

        const uk = ((mt * 1.15) % 1 + 1) % 1;
        E.setAttr(k1, 'cx', (14 + uk * 654).toFixed(3));
        E.setAttr(k2, 'cx', (14 + ((uk + 0.33) % 1) * 654).toFixed(3));
        E.setAttr(k3, 'cx', (14 + ((uk + 0.66) % 1) * 654).toFixed(3));
        const us = ((mt * 0.36) % 1 + 1) % 1;
        E.setAttr(d1, 'cx', (14 + us * 654).toFixed(3));
        E.setAttr(d2, 'cx', (14 + ((us + 0.5) % 1) * 654).toFixed(3));

        E.reveal(r1, lt, l4 + 0.1, { y: 10, dur: 0.48 });
        E.reveal(r2, lt, l4 + d4 * 0.1, { y: 10, dur: 0.52 });
        E.reveal(r3, lt, l4 + d4 * 0.56, { y: 10, dur: 0.52 });
        E.reveal(r4, lt, l4 + d4 * 0.78, { y: 10, dur: 0.52 });
        const effFocus = E.P(lt, l5 - 0.35, 0.72, E.easeOutQuint);
        E.reveal(eff, lt, l4 + 0.2, { x: 20, y: 0, dur: 0.68, maxOp: E.lerp(0.42, 1.0, effFocus) });
        const rp = E.P(lt, l5 + 1.2, 4.6, E.easeInOutQuart);
        const gb = E.lerp(4.0, 0.6, rp);
        E.setTf(ramBar, `scaleX(${E.lerp(0.86, 0.18, rp).toFixed(4)})`);
        E.setText(ramLbl, `IDLE RAM: ${gb.toFixed(1)} GB`);
      };
    },

    policy(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="ar5-hdr" style="position:absolute;top:68px;left:110px;right:110px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">Extensions run outside and <span class="st-serif-gold">cannot grant or destroy.</span></h2>
        </div>

        <div id="ar5-a" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:flex;flex-direction:column;justify-content:space-between;">
          <div class="st-card-violet" style="padding:34px;height:294px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span class="st-mono" style="font-size:15px;color:var(--st-violet);letter-spacing:0.1em;">POLICY · EXTENSIONS (OUTSIDE CORE)</span>
              <span class="st-pill st-pill-violet">domain-aware</span>
            </div>
            <div style="display:grid;grid-template-columns:repeat(3,1fr);gap:22px;">
              <div class="st-well" style="padding:30px;text-align:center;"><div style="font-size:26px;font-weight:500;">Spend Budgets</div></div>
              <div class="st-well" style="padding:30px;text-align:center;"><div style="font-size:26px;font-weight:500;">Package-Age Gate</div></div>
              <div class="st-well" style="padding:30px;text-align:center;"><div style="font-size:26px;font-weight:500;">Claims vs. Facts</div></div>
            </div>
          </div>

          <div style="display:flex;align-items:center;gap:18px;">
            <div style="flex:1;height:2px;background:linear-gradient(90deg,transparent,var(--st-accent),transparent);"></div>
            <span class="st-pill st-pill-amber" style="font-size:14px;padding:9px 18px;">HARD PRIVILEGE BOUNDARY</span>
            <div style="flex:1;height:2px;background:linear-gradient(90deg,transparent,var(--st-accent),transparent);"></div>
          </div>

          <div class="st-card" style="padding:34px;height:282px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span class="st-mono" style="font-size:15px;color:var(--st-ok);letter-spacing:0.1em;">MECHANISM · SMALL UNOPINIONATED CORE</span>
              <span class="st-pill st-pill-ok">stable</span>
            </div>
            <div style="display:grid;grid-template-columns:repeat(4,1fr);gap:18px;">
              <div class="st-well" style="padding:26px 18px;text-align:center;"><div style="font-size:22px;font-weight:500;">VM &amp; Network</div></div>
              <div class="st-well" style="padding:26px 18px;text-align:center;"><div style="font-size:22px;font-weight:500;">Wire &amp; Disk Record</div></div>
              <div class="st-well" style="padding:26px 18px;text-align:center;"><div style="font-size:22px;font-weight:500;">Rules &amp; Secrets</div></div>
              <div class="st-well" style="padding:26px 18px;text-align:center;"><div style="font-size:22px;font-weight:500;">Precautions</div></div>
            </div>
          </div>
        </div>

        <div id="ar5-b" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:grid;grid-template-columns:1.2fr 0.84fr;gap:28px;">
          <div class="st-card" style="padding:32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:24px;font-weight:500;">Core Access Model</span>
              <span class="st-pill st-pill-bad">no escalation path</span>
            </div>

            <svg width="880" height="480" viewBox="0 0 880 480" style="display:block;margin:auto;">
              <rect x="14" y="34" width="290" height="132" rx="18" fill="var(--st-svg-ok)" stroke="var(--st-ok)" stroke-width="2"/>
              <text x="159" y="110" text-anchor="middle" fill="var(--st-ink)" font-size="30" font-weight="500">Fact  |  User</text>

              <line x1="304" y1="100" x2="494" y2="100" stroke="var(--st-ok)" stroke-width="3.2"/>
              <polygon points="494,100 478,91 478,109" fill="var(--st-ok)"/>

              <rect x="498" y="34" width="366" height="132" rx="18" fill="var(--st-svg-ok)" stroke="var(--st-ok-border)" stroke-width="2"/>
              <text x="681" y="110" text-anchor="middle" fill="var(--st-ok)" font-size="26" font-weight="500">Grant · Allow · Deny</text>

              <line x1="304" y1="316" x2="494" y2="134" stroke="var(--st-bad)" stroke-width="2.8" stroke-dasharray="7 6"/>
              <rect x="304" y="196" width="200" height="62" rx="14" fill="var(--st-svg-bad)" stroke="var(--st-bad)" stroke-width="2"/>
              <text x="404" y="233" text-anchor="middle" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="14" font-weight="500">✕ UNREPRESENTABLE</text>

              <rect x="14" y="310" width="290" height="132" rx="18" fill="var(--st-svg-violet)" stroke="var(--st-violet)" stroke-width="2"/>
              <text x="159" y="386" text-anchor="middle" fill="var(--st-ink)" font-size="28" font-weight="500">Opinion | Report</text>

              <line x1="304" y1="376" x2="494" y2="376" stroke="var(--st-accent)" stroke-width="3.2"/>
              <polygon points="494,376 478,367 478,385" fill="var(--st-accent)"/>

              <rect x="498" y="310" width="366" height="132" rx="18" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2"/>
              <text x="681" y="386" text-anchor="middle" fill="var(--st-accent-hi)" font-size="25" font-weight="500">Hold · Checkpoint · Pause</text>
            </svg>
          </div>

          <div id="ar5-ext" class="st-card-violet" style="padding:34px;display:flex;flex-direction:column;justify-content:space-between;">
            <h3 style="font-size:32px;font-weight:500;">Extension VM</h3>
            <div style="display:flex;flex-direction:column;gap:18px;flex:1;justify-content:center;">
              <div class="st-well" style="padding:24px;font-size:21px;font-weight:500;">Own isolated VM</div>
              <div class="st-well" style="padding:24px;font-size:21px;font-weight:500;">Manifest channels only</div>
              <div class="st-well" style="padding:24px;font-size:21px;font-weight:500;color:var(--st-ok);">Replay past history first</div>
              <div class="st-well" style="padding:24px;font-size:21px;font-weight:500;color:var(--st-accent-hi);">Cannot weaken rules</div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ar5-hdr');
      const a = root.querySelector<HTMLElement>('#ar5-a');
      const b = root.querySelector<HTMLElement>('#ar5-b');
      const ext = root.querySelector<HTMLElement>('#ar5-ext');

      return (lt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l1 - 0.5, x: 964, y: 540, z: 1.018 },
          { t: l1 + 0.5, x: 958, y: 540, z: 0.995 },
          { t: meta.duration + 0.3, x: 960, y: 540, z: 1.025 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.beat(a, lt, l0 - 0.1, l1 - 0.35, { inDur: 0.65, outDur: 0.58 });
        E.beat(b, lt, l1 - 0.12, null, { inDur: 0.68 });
        E.reveal(ext, lt, l2 - 0.25, { x: 24, y: 0, dur: 0.68 });
      };
    },

    verification(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l2End = LE(meta, 2);
      const swapT = l2End - 0.15;

      root.innerHTML = `
        <div id="ar6-a" style="position:absolute;inset:0;">
          <div id="ar6-hdr" style="position:absolute;top:68px;left:110px;right:110px;text-align:center;">
            <h2 class="st-serif" style="font-size:54px;">Deterministic simulation <span class="st-serif-gold">checks every guarantee.</span></h2>
          </div>

          <div style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:flex;flex-direction:column;justify-content:space-between;">
            <div id="ar6-sim" class="st-card-amber" style="padding:36px 40px;height:390px;display:grid;grid-template-columns:1.05fr 0.95fr;gap:34px;align-items:center;">
              <div>
                <div class="st-mono" style="font-size:14px;color:var(--st-accent-hi);letter-spacing:0.1em;margin-bottom:12px;">FAULT SIMULATOR</div>
                <div id="ar6-cnt" class="st-mono" style="font-size:74px;font-weight:500;letter-spacing:-2px;color:var(--st-ink);line-height:1.05;margin-bottom:22px;">0</div>
                <span class="st-pill st-pill-ok" style="font-size:15px;padding:10px 18px;">${E.svgIcon('check', 15, 'var(--st-ok)')} 0 INVARIANT VIOLATIONS</span>
              </div>

              <div class="st-well" style="padding:28px;display:flex;flex-direction:column;gap:15px;font-family:var(--mono);font-size:16px;">
                <div style="display:flex;justify-content:space-between;"><span>Random event order</span><span style="color:var(--st-ok);">PASS</span></div>
                <div style="display:flex;justify-content:space-between;"><span>Engine crashes</span><span style="color:var(--st-ok);">PASS</span></div>
                <div style="display:flex;justify-content:space-between;"><span>Dropped facts &amp; delays</span><span style="color:var(--st-ok);">PASS</span></div>
                <div style="display:flex;justify-content:space-between;"><span>Lying guest reports</span><span style="color:var(--st-ok);">PASS</span></div>
                <div style="display:flex;justify-content:space-between;"><span>Privilege escalation</span><span style="color:var(--st-ok);">UNREPRESENTABLE</span></div>
              </div>
            </div>

            <div style="display:grid;grid-template-columns:repeat(3,1fr);gap:24px;height:248px;">
              <div id="ar6-c1" class="st-card" style="padding:36px;display:flex;flex-direction:column;justify-content:center;gap:20px;">
                <span class="st-pill st-pill-bad" style="align-self:flex-start;">REAL VM BUILDS</span>
                <div style="font-size:30px;font-weight:500;">Hostile escape suites</div>
              </div>
              <div id="ar6-c2" class="st-card" style="padding:36px;display:flex;flex-direction:column;justify-content:center;gap:20px;">
                <span class="st-pill st-pill-info" style="align-self:flex-start;">APPLE SILICON</span>
                <div style="font-size:30px;font-weight:500;">Startup &amp; RAM budgets</div>
              </div>
              <div id="ar6-c3" class="st-card-ok" style="padding:36px;display:flex;flex-direction:column;justify-content:center;gap:20px;">
                <span class="st-pill st-pill-ok" style="align-self:flex-start;">PUBLIC PROMISES</span>
                <div style="font-size:30px;font-weight:500;">Tied to passing checks</div>
              </div>
            </div>
          </div>
        </div>

        <div id="ar6-b" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:36px;text-align:center;">
          <div id="ar6-halo" style="position:absolute;width:640px;height:640px;border-radius:50%;background:radial-gradient(circle, var(--st-halo-amber), transparent 64%);pointer-events:none;"></div>
          <div style="display:flex;align-items:center;gap:28px;position:relative;z-index:2;color:var(--st-ink);">
            ${E.SILO_MARK(112, ['ar6-a1', 'ar6-a2', 'ar6-a3'])}
            <span id="ar6-word" style="font-family:var(--sans);font-size:84px;font-weight:500;letter-spacing:-3.2px;color:var(--st-ink);">Silo</span>
          </div>
          <div id="ar6-url" class="st-mono st-export-only" style="margin-top:34px;font-size:20px;letter-spacing:0.12em;color:var(--st-muted);position:relative;z-index:2;">
            silo.amontlabs.com &nbsp;&nbsp;·&nbsp;&nbsp; github.com/amontlabs/silo
          </div>
        </div>
      `;

      const arA = root.querySelector<HTMLElement>('#ar6-a');
      const arB = root.querySelector<HTMLElement>('#ar6-b');
      const hdr = root.querySelector<HTMLElement>('#ar6-hdr');
      const sim = root.querySelector<HTMLElement>('#ar6-sim');
      const cnt = root.querySelector('#ar6-cnt');
      const c1 = root.querySelector<HTMLElement>('#ar6-c1');
      const c2 = root.querySelector<HTMLElement>('#ar6-c2');
      const c3 = root.querySelector<HTMLElement>('#ar6-c3');
      const halo = root.querySelector<HTMLElement>('#ar6-halo');
      const a1 = root.querySelector('#ar6-a1');
      const a2 = root.querySelector('#ar6-a2');
      const a3 = root.querySelector('#ar6-a3');
      const word = root.querySelector<HTMLElement>('#ar6-word');
      const url = root.querySelector<HTMLElement>('#ar6-url');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l2, x: 964, y: 542, z: 1.015 },
          { t: swapT, x: 960, y: 540, z: 1.024 },
          { t: meta.duration, x: 960, y: 540, z: 1.038 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.beat(arA, lt, l0 - 0.1, swapT, { inDur: 0.65, outDur: 0.62 });
        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.reveal(sim, lt, l1 - 0.25, { y: 24, dur: 0.68 });

        const cp = E.P(lt, l1 + 0.1, 16.5, E.easeOutCubic);
        E.setText(cnt, Math.round(cp * 4280000).toLocaleString());

        E.reveal(c1, lt, l2 - 0.15, { y: 22, dur: 0.62 });
        E.reveal(c2, lt, l2 + 2.8, { y: 22, dur: 0.62 });
        E.reveal(c3, lt, l2 + 5.6, { y: 22, dur: 0.65 });

        const bStart = swapT + 0.18;
        E.beat(arB, lt, bStart, null, { inDur: 0.85, yIn: 20, sIn: 0.96 });
        E.setStrokeDraw(a1, 220, E.P(lt, bStart + 0.05, 0.95, E.easeOutQuint));
        E.setStrokeDraw(a2, 155, E.P(lt, bStart + 0.22, 0.88, E.easeOutQuint));
        E.setStrokeDraw(a3, 90, E.P(lt, bStart + 0.38, 0.82, E.easeOutQuint));
        E.reveal(word, lt, bStart + 0.24, { x: 18, y: 0, dur: 0.72 });
        E.reveal(url, lt, bStart + 0.62, { y: 14, dur: 0.72 });
        E.setOp(halo, E.P(lt, bStart + 0.15, 1.1, E.easeOutQuint) * (0.88 + 0.12 * Math.sin(mt * 2.1)));
      };
    },
  },
};
