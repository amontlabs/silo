# Research

The reports and prototypes behind the plan's notes, written by agents from 24 to 26 November 2026
while polarzero was away. Each folder is one subject, dated, with a README that says what was
found, what it changes in the plan by entry id, and what was not verified. They are evidence, not
product: nothing here is built into Silo, and a report is not edited after its date.

Read a report only when a note of the plan cites it. Three things to know before trusting one:

- **Every number up to 26 November is a Linux prototype result.** No report of those days ran on
  a Mac, and none ran on a real model's API key unless it says so. The Mac kit (`mac-test-kit/`)
  is how a Mac checks them. The 29 November–1 December studies ran on polarzero's Mac.
- **Reports written the same day sometimes disagree.** The plan says which reading holds: each
  entry's answer, and its notes under "Settled in the consolidation". A report is never the
  authority over the plan.
- **`2026-11-25-integration` and `2026-11-25-integration-2`** record how the drafts were merged,
  and the fix-up each needed.

| Folder | Draft | Subject |
|---|---|---|
| [`2026-11-24-first-build.md`](2026-11-24-first-build.md), [`2026-11-24-first-build-milestones.md`](2026-11-24-first-build-milestones.md) | #348 | The smallest first build, and its milestones |
| [`2026-11-24-agent-programs-follow-ups/`](2026-11-24-agent-programs-follow-ups/) | #369 | Agent programs: the follow-ups of the first survey (24 November 2026) |
| [`2026-11-24-checkpoint-engine/`](2026-11-24-checkpoint-engine/) | #365 | The checkpoint engine, prototyped on Linux |
| [`2026-11-24-destructive-calls/`](2026-11-24-destructive-calls/) | #353 | Destructive calls through allowed APIs |
| [`2026-11-24-every-agent-program/`](2026-11-24-every-agent-program/) | #367 | Every agent program through the boundary (24 November 2026) |
| [`2026-11-24-experience/`](2026-11-24-experience/) | #354 | The first run and the daily loop: what using Silo is like |
| [`2026-11-24-first-build-and-the-record/`](2026-11-24-first-build-and-the-record/) | #373 | The first build, weighed against what sets Silo apart |
| [`2026-11-24-first-build-decisions/`](2026-11-24-first-build-decisions/) | #375 | First-build decisions: second opinions, and what to rule |
| [`2026-11-24-first-build-specs/`](2026-11-24-first-build-specs/) | #370 | Build specs for the first build |
| [`2026-11-24-gap-fixes/`](2026-11-24-gap-fixes/) | #355 | Fixes for the gaps in the plan |
| [`2026-11-24-linux-host/`](2026-11-24-linux-host/) | #366 | A Linux host for Silo |
| [`2026-11-24-mac-and-ios-developers/`](2026-11-24-mac-and-ios-developers/) | #361 | Mac and iOS developers in a macOS computer |
| [`2026-11-24-morning-review/`](2026-11-24-morning-review/) | #371 | The morning review, tried on a real night |
| [`2026-11-24-real-pains/`](2026-11-24-real-pains/) | #350 | What people who give coding agents full access actually suffer |
| [`2026-11-24-reconciling-the-drafts/`](2026-11-24-reconciling-the-drafts/) | #364 | Reconciling the drafts of 24 November 2026 |
| [`2026-11-24-record-and-spend/`](2026-11-24-record-and-spend/) | #351 | The record and the budget: what to build so they hold |
| [`2026-11-24-red-team/`](2026-11-24-red-team/) | #358 | How a hostile agent gets past Silo's precautions |
| [`2026-11-24-red-team-fixes/`](2026-11-24-red-team-fixes/) | #363 | Fixes for the top attacks of the red team, built and measured |
| [`2026-11-24-secrets-not-sent-as-is/`](2026-11-24-secrets-not-sent-as-is/) | #356 | Secrets that are not sent as they are |
| [`2026-11-24-small-teams/`](2026-11-24-small-teams/) | #362 | What Silo needs for small teams |
| [`2026-11-24-spend-budgets/`](2026-11-24-spend-budgets/) | #374 | Spend budgets at the boundary, built and measured |
| [`2026-11-25-agent-program-contracts/`](2026-11-25-agent-program-contracts/) | #434 | Agent programs change under Silo: a contract test per release |
| [`2026-11-25-ask-reaches-a-phone/`](2026-11-25-ask-reaches-a-phone/) | #420 | An ask that reaches a phone, end to end |
| [`2026-11-25-attribution-without-processes/`](2026-11-25-attribution-without-processes/) | #391 (integrated) | Attribution without processes: what option A can say from model traffic alone |
| [`2026-11-25-boundary-conflicts/`](2026-11-25-boundary-conflicts/) | #417 | The boundary's seven conflicts, settled |
| [`2026-11-25-boundary-end-to-end/`](2026-11-25-boundary-end-to-end/) | #391 (integrated) | The boundary end to end, on Linux |
| [`2026-11-25-cardend-hardened/`](2026-11-25-cardend-hardened/) | #438 | cardend against a hostile main (25 November 2026) |
| [`2026-11-25-catch-rate/`](2026-11-25-catch-rate/) | #387 | Raising the morning review's catch rate |
| [`2026-11-25-challenged-decisions/`](2026-11-25-challenged-decisions/) | #376 | The challenged decisions, each ready to rule |
| [`2026-11-25-checkpoint-disk-use/`](2026-11-25-checkpoint-disk-use/) | #391 (integrated) | Stretching how far back checkpoints reach on a Mac |
| [`2026-11-25-checkpoint-retention/`](2026-11-25-checkpoint-retention/) | #389 | Checkpoint retention under a disk limit, and simulators per agent in main |
| [`2026-11-25-codex-read-in-full/`](2026-11-25-codex-read-in-full/) | #418 | Codex read in full: code mode, the ChatGPT sign-in, and its WebSocket under a budget |
| [`2026-11-25-credential-brokering/`](2026-11-25-credential-brokering/) | #379 | SSH keys and cloud credentials through the boundary, measured |
| [`2026-11-25-destructive-calls-clouds/`](2026-11-25-destructive-calls-clouds/) | #391 (integrated) | Destructive calls on AWS, Google Cloud, Azure, GitHub and Kubernetes |
| [`2026-11-25-destructive-calls-platforms/`](2026-11-25-destructive-calls-platforms/) | #383 | Destructive calls on Railway, Fly.io, Vercel, Supabase and Cloudflare |
| [`2026-11-25-disk-budget/`](2026-11-25-disk-budget/) | #431 | One disk budget for everything Silo keeps on a Mac |
| [`2026-11-25-durability-on-a-mac/`](2026-11-25-durability-on-a-mac/) | #414 | Durability on a Mac's terms |
| [`2026-11-25-first-build-ruling-sheet/`](2026-11-25-first-build-ruling-sheet/) | #416 | The first build: one sheet to rule from |
| [`2026-11-25-first-morning-hosts/`](2026-11-25-first-morning-hosts/) | #391 (integrated) | The first morning's new hosts |
| [`2026-11-25-first-run-option-a/`](2026-11-25-first-run-option-a/) | #382 | Option A's first run, written out from install to the first morning |
| [`2026-11-25-forked-conversations/`](2026-11-25-forked-conversations/) | #426 | A conversation forked across computers |
| [`2026-11-25-google-plan-count/`](2026-11-25-google-plan-count/) | #428 | Counting a Google plan without reading it |
| [`2026-11-25-guest-clock-across-sleep/`](2026-11-25-guest-clock-across-sleep/) | #391 (integrated) | The guest's clock across a sleep of the Mac |
| [`2026-11-25-gvproxy-component/`](2026-11-25-gvproxy-component/) | #380 | gvproxy as a part of Silo (25 November 2026) |
| [`2026-11-25-gvproxy-upstream/`](2026-11-25-gvproxy-upstream/) | #430 | gvproxy's changes, ready for upstream (25 and 26 November 2026) |
| [`2026-11-25-integration/`](2026-11-25-integration/) | #375 | All the drafts of 24 November, merged |
| [`2026-11-25-integration-2/`](2026-11-25-integration-2/) | #391 (integrated) | The drafts of 25 November, merged on top of #375 |
| [`2026-11-25-key-or-plan/`](2026-11-25-key-or-plan/) | #391 (integrated) | Claude with an API key or with a plan, per computer |
| [`2026-11-25-lasting-access/`](2026-11-25-lasting-access/) | #423 | Revocations and "lasting access", rescored on #383's and #404's sets |
| [`2026-11-25-ledger-live/`](2026-11-25-ledger-live/) | #440 | The team ledger, built and run for real |
| [`2026-11-25-linux-main/`](2026-11-25-linux-main/) | #381 | Option B ready to decide: a Linux main on the Mac |
| [`2026-11-25-local-models/`](2026-11-25-local-models/) | #384 | A model on your Mac, reached from main through the boundary |
| [`2026-11-25-main-disk-from-outside/`](2026-11-25-main-disk-from-outside/) | #429 | Reading main's disk from outside, when main may be hostile |
| [`2026-11-25-model-prices/`](2026-11-25-model-prices/) | #391 (integrated) | Keeping model prices current for budgets |
| [`2026-11-25-morning-screen/`](2026-11-25-morning-screen/) | #421 | The morning screen, assembled |
| [`2026-11-25-native-builds-through-the-proxy/`](2026-11-25-native-builds-through-the-proxy/) | #391 (integrated) | The native Claude Code build and Codex's WebSocket through the closed network |
| [`2026-11-25-network-link-restart/`](2026-11-25-network-link-restart/) | #391 (integrated) | A computer's network across a restart of gvproxy |
| [`2026-11-25-parser-fixes/`](2026-11-25-parser-fixes/) | #391 (integrated) | The disk, preview and closed-network findings of #401, fixed |
| [`2026-11-25-persistence/`](2026-11-25-persistence/) | #433 | Persistence after a bad night |
| [`2026-11-25-plan-windows/`](2026-11-25-plan-windows/) | #391 (integrated) | A plan's window across devices |
| [`2026-11-25-port-previews/`](2026-11-25-port-previews/) | #384 | Port previews: the wrapper as one component, and the ways out #363 did not try |
| [`2026-11-25-price-channel/`](2026-11-25-price-channel/) | #391 (integrated) | Where the price table comes from, against what Silo sends home |
| [`2026-11-25-put-back-and-chain/`](2026-11-25-put-back-and-chain/) | #436 | Put back with a preview, and the chain without processes |
| [`2026-11-25-reader-model/`](2026-11-25-reader-model/) | #413 | Whose model reads the summary |
| [`2026-11-25-real-night/`](2026-11-25-real-night/) | #377 | A real night, not a scripted one |
| [`2026-11-25-record-format/`](2026-11-25-record-format/) | #386 | One record format, its writer and `silo verify` |
| [`2026-11-25-record-head-off-the-mac/`](2026-11-25-record-head-off-the-mac/) | #391 (integrated) | The record's head off the Mac, and the writer through a power cut |
| [`2026-11-25-red-team-round-two/`](2026-11-25-red-team-round-two/) | #435 | Red team, round two: the components of 25 November |
| [`2026-11-25-second-labeller/`](2026-11-25-second-labeller/) | #391 (integrated) | A second, blind labelling of #383's 1,085 writes |
| [`2026-11-25-secret-redaction/`](2026-11-25-secret-redaction/) | #422 | What the record keeps of secrets |
| [`2026-11-25-shared-host-leaks/`](2026-11-25-shared-host-leaks/) | #432 | The shared host's two leaks, closed and costed |
| [`2026-11-25-shared-linux-host/`](2026-11-25-shared-linux-host/) | #391 (integrated) | One Linux host for a team of five |
| [`2026-11-25-spend-budget-edges/`](2026-11-25-spend-budget-edges/) | #385 | Spend budgets at their edges |
| [`2026-11-25-spend-report/`](2026-11-25-spend-report/) | #427 | The program's own spend report as a budget source |
| [`2026-11-25-ssh-tunnel-tell/`](2026-11-25-ssh-tunnel-tell/) | #391 (integrated) | Telling who drives an SSH session through the boundary, measured |
| [`2026-11-25-summary-injection/`](2026-11-25-summary-injection/) | #391 (integrated) | Keeping the summary reader from being talked round |
| [`2026-11-25-team-budget-in-git/`](2026-11-25-team-budget-in-git/) | #419 | A team's budget kept in its Git repository, measured on GitHub |
| [`2026-11-25-team-ledger/`](2026-11-25-team-ledger/) | #388 | One budget shared by several Macs |
| [`2026-11-25-techniques-from-two-tools/`](2026-11-25-techniques-from-two-tools/) | #378 | Techniques from two open-source tools, and a closed network with no network stack |
| [`2026-11-25-tls-refusals/`](2026-11-25-tls-refusals/) | #425 | TLS refusals, recorded and shown |
| [`2026-11-25-untrusted-parsers/`](2026-11-25-untrusted-parsers/) | #391 (integrated) | The parsers of the drafts, fuzzed and compared |
| [`2026-11-25-uploads-to-seen-hosts/`](2026-11-25-uploads-to-seen-hosts/) | #424 | Uploads to hosts already seen |
| [`2026-11-25-way-in-before-the-relay/`](2026-11-25-way-in-before-the-relay/) | #391 (integrated) | The way into main before the relay (25 November 2026) |
| [`2026-11-25-whole-policy-writes/`](2026-11-25-whole-policy-writes/) | #437 | Grants hidden in whole-policy writes |
| [`2026-11-25-write-log/`](2026-11-25-write-log/) | #391 (integrated) | The write log: libkrun's hook, Silo's side of it, and the checkpoint reader |
| [`2026-11-26-headline-numbers/`](2026-11-26-headline-numbers/) | #439 | The recap's headline numbers, re-run (26 November 2026) |
| [`2026-11-29-jbd2-benchmark/`](2026-11-29-jbd2-benchmark/) | | The live jbd2 tap against compare-only marks, measured on polarzero's Mac (29 November 2026) |
| [`2026-11-30-apfs-checkpoints-durability/`](2026-11-30-apfs-checkpoints-durability/) | | APFS checkpoints (`clonefile` vs write-hook `delta`), guest TRIM/discard, M4 Max WAL `F_FULLFSYNC` durability, and helper survival across engine kills (30 November 2026) |
| [`2026-11-30-boundary-tls-parsers-secrets/`](2026-11-30-boundary-tls-parsers-secrets/) | | The boundary on a Mac in Zig 0.17.1: ending TLS, swapping secrets, removing them from replies and reading four formats, run against real and hostile clients, fuzzed and measured (30 November–1 December 2026) |
| [`2026-11-30-engine-adversarial-audit/`](2026-11-30-engine-adversarial-audit/) | | The engine attacked: simulator sweeps, fuzzing and 13 confirmed bugs at the seams around the core, with reproducers (30 November 2026; `main` has since taken `mvp-api-v2`, with peer computers, no `agent_summary`, receipts across forks and history pinning, and made every C call of the engine client fit a 512 KiB thread stack and wipe the caller's secret buffer) |
| [`2026-11-30-kernel-ring-v2-and-matching/`](2026-11-30-kernel-ring-v2-and-matching/) | | Silo's report ring v2 and a slim kernel, attacked as root, and a matcher of the ring's reports to the facts seen from outside (30 November–1 December 2026) |
| [`2026-11-30-kido-reference/`](2026-11-30-kido-reference/) | | Reference notes from kido: KidoDarwin limits, VZ Linux live forks and ARM64 KVM post-fork checks (30 November 2026) |
| [`2026-11-30-libkrun-mac-benchmark/`](2026-11-30-libkrun-mac-benchmark/) | | libkrun 2.0 on M4 Max: Zig C-FFI helper, idle memory return vs Apple Virtualization.framework, disk vs APFS, dirty cold forks (30 November 2026) |
| [`2026-11-30-mac-app-ui-reference/`](2026-11-30-mac-app-ui-reference/) | | Interactive SwiftUI + AppKit UI reference study for the MVP Mac app on macOS 26 (30 November 2026) |
| [`2026-11-30-network-stack-mac-benchmark/`](2026-11-30-network-stack-mac-benchmark/) | | Network stack showdown and hostile seal on M4 Max: patched gvproxy (unixgram/unixstream/handoff/MTU), dead-end vsock proxy, TIME_WAIT, restart recovery (30 November 2026) |
| [`2026-11-30-silo-kernel-benchmark/`](2026-11-30-silo-kernel-benchmark/) | | Silo's locked-down Linux 6.12.119 arm64 kernel (no initrd) and built-in shared-memory report ring on M4 Max (30 November 2026) |
| [`2026-11-30-vsock-soak-and-patches/`](2026-11-30-vsock-soak-and-patches/) | | The 60 s SSH-over-vsock stall traced to libkrun's reaper, fixed and soaked, and Silo's libkrun and gvproxy patches as one ordered series each (30 November–1 December 2026) |
| [`2026-12-01-apptracer-and-liquid-glass-audit/`](2026-12-01-apptracer-and-liquid-glass-audit/) | | `AppTracer`, `AppKitTracerBridge`, `launch-traced.sh` and the Liquid Glass app attacked for secrets in the trace, trace file safety, the launcher's guard on the owner's data and the store's dropped reads: six bugs, with reproducers and fixes (1 December 2026) |
| [`2026-12-01-books-balance-receipts-tla-audit/`](2026-12-01-books-balance-receipts-tla-audit/) | | Receipts across restores and forks and reports matched to facts across checkpoints, ring overflow and crashes, model-checked with TLA+, and the built receipt code audited, with failing reproducers (1 December 2026) |
| [`2026-12-01-boundary-oauth-tla-counter-audit/`](2026-12-01-boundary-oauth-tla-counter-audit/) | | Wave 2D's TLA+ models of the network policy, secrets and the sign-in callback attacked with two computers, a Keychain that locks and loses items, a lost and put-back `engine/`, both addresses of `localhost` and a restore during a sign-in, with hardened models checked by TLC (1 December 2026) |
| [`2026-12-01-boundary-parsers-exploit-audit/`](2026-12-01-boundary-parsers-exploit-audit/) | | The boundary prototype of 30 November attacked: a secret's value reaching the program through zstd blocks, interim and 101 heads, WebSocket frames, compressed trailers and the swap's own percent-encoding; an open computer reaching the Mac through the boundary; reproducers, a fixed zstd guard, 423 million fuzz runs (1 December 2026) |
| [`2026-12-01-boundary-secrets-links-tla-and-audit/`](2026-12-01-boundary-secrets-links-tla-and-audit/) | | The network policy, secrets across engine restarts and the sign-in callback port, checked with TLC as protocols between the engine, the helper, gvproxy and your browser, and the built engine read against them (1 December 2026) |
| [`2026-12-01-boundary-wave3-hardening/`](2026-12-01-boundary-wave3-hardening/) | | The boundary prototype's fixes as one tested series of 16 patches, Track 5's eleven fixes attacked again, three new ways to a value (a zstd frame cut short, bytes a decoder skips, escaped forms), and bounded fuzzing (1–2 December 2026) |
| [`2026-12-01-checkpoints-durability-tla-and-audit/`](2026-12-01-checkpoints-durability-tla-and-audit/) | | Checkpoints, restore and forks on deltas, checked with TLC through power cuts, crashes and a full volume, and the checkpoint prototype and the journal tap's parsers read as an attacker (1 December 2026) |
| [`2026-12-01-cli-and-engine-hardening-audit/`](2026-12-01-cli-and-engine-hardening-audit/) | | The `silo` command, its read client and the fixes of 30 November attacked: 4 confirmed bugs with reproducers, the hardening items still open, and what needs the owner (1 December 2026) |
| [`2026-12-01-engine-crypto-sim-sourcecheck-audit/`](2026-12-01-engine-crypto-sim-sourcecheck-audit/) | | The engine's record, vault, data directory, source check and simulators attacked: a secret's name that holds its value in base64, a percent-encoded value, a record lost while stopped, 18 source-check bypasses and three simulator blind spots, with reproducers and fixes (1 December 2026) |
| [`2026-12-01-engine-dos-complexity-and-index-audit/`](2026-12-01-engine-dos-complexity-and-index-audit/) | | What a read costs the engine's one thread, measured at 20,000 and 80,000 lines with every other place a client can make it work or hold memory out of proportion, and an index of the record kept in memory only (1–2 December 2026) |
| [`2026-12-01-engine-unified-hardening-and-counter-4a-4c/`](2026-12-01-engine-unified-hardening-and-counter-4a-4c/) | | The engine's six hardening branches of 1 December on one branch, Waves 4A and 4C checked again, and three forms the source check still let through (2 December 2026) |
| [`2026-12-01-engine-wave3-counter-and-integration/`](2026-12-01-engine-wave3-counter-and-integration/) | | The persistence audit's fixes attacked, and the three engine branches of 1 December merged and checked together: three ways around its fixes, 13 source-check bypasses, and leftover copies of the seal key fixed on `main` (1 December 2026) |
| [`2026-12-01-governance-workshop-wave3-counter-audit/`](2026-12-01-governance-workshop-wave3-counter-audit/) | | The fixes of the governance and Workshop audits attacked again, with patches for what still gets past them; the TLC gate made to see an action TLC never instantiated, Node suites that ran no test refused, and the notes' Markdown made linear (1 December 2026) |
| [`2026-12-01-linux-vm-hostile-design-and-tla/`](2026-12-01-linux-vm-hostile-design-and-tla/) | | Linux computers on your Mac before the build: Engine–helper–gvproxy protocol checked with TLC (55 actions, 25.7M states) and the prototypes read as an attacker (1 December 2026) |
| [`2026-12-01-linux-vm-tla-counter-audit/`](2026-12-01-linux-vm-tla-counter-audit/) | | The engine–helper protocol of the Linux computer feature, attacked with a second TLA+ model: steps a crash splits, names a new history reuses, launchd measured on the Mac, and deadlines that kill a running computer (1 December 2026) |
| [`2026-12-01-mac-app-adversarial-audit/`](2026-12-01-mac-app-adversarial-audit/) | | The Swift Mac app attacked at the C interface, the secret field, the link rows and the store's races: 4 confirmed bugs with reproducers (1 December 2026) |
| [`2026-12-01-mac-app-unified-hardening-and-counter-4b/`](2026-12-01-mac-app-unified-hardening-and-counter-4b/) | | The fixes of the four Mac app audits of 1 December put on one branch over `main`, and a counter-audit of the `AppTracer` and `launch-traced.sh` audit: seven more faults in the launcher's guard, the trace's redaction and two views' history pinning, fixed (1–2 December 2026; the four audit reports stay on their `audit/` branches) |
| [`2026-12-01-mac-app-wave2-deep-audit/`](2026-12-01-mac-app-wave2-deep-audit/) | | The Swift Mac app read a second time, after the first audit's fixes: a counter-audit of them, 4 more confirmed bugs with reproducers, and the secret field read against AppKit (1 December 2026) |
| [`2026-12-01-mac-app-wave5-counter-and-dos-audit/`](2026-12-01-mac-app-wave5-counter-and-dos-audit/) | | A counter-audit of `fix/mac-app-unified-hardening` and of the Mac app under large and hostile input: three more ways past the launcher's guard, History built and records compared on the main actor, and an overflow in the timeline's axis, each with a patch against that branch; Wave 3C's `ReceiptCut` fix checked on top of it (1–2 December 2026; the patches are not applied) |
| [`2026-12-01-macos-security-and-apfs-live-probes/`](2026-12-01-macos-security-and-apfs-live-probes/) | | Four live probes on polarzero's Mac: who is calling the engine over its socket (`LOCAL_PEERTOKEN` follows `exec`), the loopback binds that keep a sign-in callback, a lock that survives `rm engine/lock`, and APFS barrier cost, `F_PUNCHHOLE` and writes on a full volume (1–2 December 2026) |
| [`2026-12-01-plan-and-threat-model-audit/`](2026-12-01-plan-and-threat-model-audit/) | | The whole plan read against a hostile computer, a hostile extension and text written to steer a model; contradictions between entries; what the six checks with an `at` prove; and a new answer for `what-silo-cannot-see` (1 December 2026) |
| [`2026-12-01-punchhole-thinning-and-wave3c-counter-tla/`](2026-12-01-punchhole-thinning-and-wave3c-counter-tla/) | | Dropping a checkpoint by punching holes, model-checked with power cuts and a full volume and measured on APFS, and the receipt models of 1 December counter-audited for progress, network facts, a running guest and operations at once (2 December 2026) |
| [`2026-12-01-rules-precautions-extensions-tla-audit/`](2026-12-01-rules-precautions-extensions-tla-audit/) | | Rules that allow, hold or deny, your answer to a hold racing a rule edit, a crash and a retry with another body, a precaution's wait for a classifier, and an extension from import to removal, checked with TLC as protocols between the guest, the helper, the engine, the classifier and you, with each rule of the protocol switched off once (2 December 2026) |
| [`2026-12-01-server-capi-export-wave2-audit/`](2026-12-01-server-capi-export-wave2-audit/) | | The engine's socket attacked by hostile local peers, the C interface and the exports, and the first wave's four fixes checked: 5 low bugs with reproducers, one of them a regression of the first wave's fix of `engine follow` (1 December 2026) |
| [`2026-12-01-server-socket-oom-and-cross-stack-audit/`](2026-12-01-server-socket-oom-and-cross-stack-audit/) | | The server on its socket with every allocation failed in turn, two bugs where it takes a connection, and the unified engine and Mac app branches run together (1–2 December 2026) |
| [`2026-12-01-ssh-channels-and-plan-audit/`](2026-12-01-ssh-channels-and-plan-audit/) | | What a computer reaches on your Mac through SSH and each tool, and the plan read against the Mac runs of 30 November (1 December 2026; `main` has since taken `mvp-api-v2`, with peer computers, no `agent_summary`, receipts across forks and history pinning, and hardened the engine client's stack use and secret buffers) |
| [`2026-12-01-storage-parsers-wave3-hardening/`](2026-12-01-storage-parsers-wave3-hardening/) | | Wave 2C's findings on the checkpoint prototype's `delta.rs` and the journal tap's ext4 and jbd2 parsers run as failing tests, fixed in tested patches and fuzzed, and its TLA+ model of checkpoints, restore and forks counter-audited (1 December 2026) |
| [`2026-12-01-swift-ffi-bundle-wave3-audit/`](2026-12-01-swift-ffi-bundle-wave3-audit/) | | The Mac app's client library attacked live (a hostile engine, many threads, a secret searched for in memory), its bundle and build scripts, and a counter-audit of Wave 2A: 3 confirmed bugs with reproducers |
| [`2026-12-01-sys-simsys-driver-wave4-audit/`](2026-12-01-sys-simsys-driver-wave4-audit/) | | The engine's system calls against its simulated machine, its program and its driver interface, line by line: the engine's messages written into its own log when it starts with standard output and error closed, a second engine once the lock file is removed, and a patch for W3-2 against Wave 2B (1–2 December 2026) |
| [`2026-12-01-tools-ci-workshop-unified-hardening/`](2026-12-01-tools-ci-workshop-unified-hardening/) | | The fixes of the tooling, Workshop and counter-audits of 1 December, attacked again and merged as one branch: what got through, what was fixed on top, and every suite's result (2 December 2026) |
| [`2026-12-01-tools-governance-ci-keychain-audit/`](2026-12-01-tools-governance-ci-keychain-audit/) | | Silo's own tooling attacked: the plan's governance and history checks, the merge gate, the TLC wrapper and the Workshop's credentials, with reproducers (1 December 2026) |
| [`2026-12-01-unified-engine-torture-test/`](2026-12-01-unified-engine-torture-test/) | | The unified engine branch (`chore/unify-engine-hardening`, `d06b90227`) under 16 threads on the C interface, 156 hostile peers, fuzzers and simulators: a connection still owed answers closed to make room, and 21 more forms the source check let through, each with a patch (2 December 2026) |
| [`2026-12-01-vm-kernel-patches-exploit-audit/`](2026-12-01-vm-kernel-patches-exploit-audit/) | | The libkrun, kernel ring, gvproxy `-sealed` and matcher code of 30 November, attacked as root in the computer: 27 findings and no way out onto the Mac, with tests for five of the six high ones (1 December 2026) |
| [`2026-12-01-vm-kernel-wave2-counter-audit/`](2026-12-01-vm-kernel-wave2-counter-audit/) | | Track 7's libkrun, gvproxy and matcher fixes attacked again; a forged jbd2 commit and an in-place rename against the tap on a real kernel, `CONFIG_BLK_DEV_WRITE_MOUNTED` with a partitioned root, a fragmented SYN, `-sealed` and a split-tunnel VPN, and the matcher's UDP, serials and launches, each with a tested fix (1 December 2026) |
| [`2026-12-01-wire-abi-codec-wave4-audit/`](2026-12-01-wire-abi-codec-wave4-audit/) | | The wire codec, the JSON encoder, the C header and the four readers of `mvp-api-v2` attacked and compared; two low drifts fixed, and a patch that makes Track 6's source check refuse all 97 planted files (1 December 2026) |
| [`2026-12-01-workshop-web-security-audit/`](2026-12-01-workshop-web-security-audit/) | | The public Workshop (its API on Vercel and its page) attacked from outside: 3 confirmed bugs with reproducers, a visitor marking their own proposal Built, a comment that freezes the page and anonymous callers stopping sign-ins (1 December 2026) |
| [`2026-12-02-boundary-and-storage-wave5-counter-audit/`](2026-12-02-boundary-and-storage-wave5-counter-audit/) | | The boundary's and the storage prototypes' fixes attacked again: a value read through two readers' escapes, HTML references or UTF-16 fixed; Wave 4H's punched-hole drop written in `delta.rs` and tested; the journal tap's `shadow.rs` and `proc.rs` fuzzed and four faults fixed (2 December 2026; the earlier waves' folders are on the branches `audit/boundary-wave3-hardening`, `fix/storage-parser-hardening` and `research/punchhole-tla-audit`) |
| [`2026-12-02-docker-sandboxes-comparison/`](2026-12-02-docker-sandboxes-comparison/) | | Docker's November 2026 direction, Docker Sandboxes (`sbx`), Cloud Sandboxes, AI Governance and `docker/sandbox-kit-spec` v3 compared with Silo: structural differences, six mechanisms worth borrowing, why Silo does not sit on top of `sbx`, and what changes in `plan/` (2 December 2026) |
| [`2026-12-02-engine-dir-flock-and-linux-ci/`](2026-12-02-engine-dir-flock-and-linux-ci/) | | The engine's lock taken on its data directory, an engine that stops when its data directory leaves its path, and the engine built and tested on Linux with Zig 0.17.1 (2 December 2026) |
| [`2026-12-02-engine-hardening-v2/`](2026-12-02-engine-hardening-v2/) | | The engine fixes of the 1 and 2 December audits on one branch, and a secret's value that reached a follower's replay and `engine.snapshot` after a restart and a repeated `secrets.add`, shown and fixed (2 December 2026) |
| [`2026-12-02-mac-app-hardening-v2/`](2026-12-02-mac-app-hardening-v2/) | | Every Mac app audit finding of 1 and 2 December checked against `feat/app-impossible-states-final`: the fixes still needed, each with a test that fails without it, and the three left to the engine or the owner (A, H, W3-2), with W3-2's test as a patch for the engine's fix (2 December 2026) |
| [`2026-12-02-owner-ruling-sheet/`](2026-12-02-owner-ruling-sheet/) | | One list of the rulings the audits of 1 and 2 December 2026 ask of polarzero, by stage, with where each build rule went in the plan (2 December 2026) |
| [`2026-12-02-ssh-transfer-and-apfs-punch-probes/`](2026-12-02-ssh-transfer-and-apfs-punch-probes/) | | What this Mac's `scp`, `sftp` and `rsync` write when the computer they copy from is hostile (146 cases), and a renewed, removed login scrubbed from a fork's disk on an APFS clone: bytes left, main's hash, time and space (2 December 2026) |
| [`2026-12-02-traffic-denial-login-ssh-tla-audit/`](2026-12-02-traffic-denial-login-ssh-tla-audit/) | | Denied tool calls in streamed replies and logins in forks, as TLA+ models of the plan as written and hardened, and a hostile audit of SSH and of agents that make computers (2 December 2026) |
| [`2026-12-02-wave4e-counter-and-recipes-security-audit/`](2026-12-02-wave4e-counter-and-recipes-security-audit/) | | Wave 4E's rule, precaution and extension models counter-checked with TLC (a yes spent twice across restore or fork, late yes and precaution at their seam, two extensions waking each other, progress witnesses), and `plan/recipes/` read as an attacker (2 December 2026) |
| [`2026-12-02-wave4g-counter-and-website-server-audit/`](2026-12-02-wave4g-counter-and-website-server-audit/) | | The merged tools, CI, TLC and Workshop fixes attacked a third time, and the Workshop's server read line by line: a violated invariant passing TLC under `-continue`, expected failures passing the test verdict, and two plan challenges (2 December 2026) |
| [`2026-12-02-wave5a-engine-index-counter-audit/`](2026-12-02-wave5a-engine-index-counter-audit/) | | Wave 5A's index of the record attacked again: a checkpoint's label that leaks a secret's value through the lists, Wave 5B's memory sweep run on the index, and Waves 4F, 5A and 5B merged and run together (2 December 2026) |
| [`2026-12-03-agent-autonomy-pain-points/`](2026-12-03-agent-autonomy-pain-points/) | | Public incidents, evaluations, CVEs and developer pain points around hidden agent behavior, approval fatigue, auto-mode classifiers, host wipes, leaked tokens and container/VM limits (3 December 2026) |
| [`2026-12-03-guillotine-transaction-guard/`](2026-12-03-guillotine-transaction-guard/) | | `evmts/guillotine` (`v0.1.1` Beta) evaluated for `transaction-guard` (native Zig `CallbackHostDb` + `CallTracer` + `layer2` vs C ABI and `@tevm/guillotine`, block-pinned RPC state reader, and x402 typed-data / uncertain-settlement edge cases) (3 December 2026) |
| [`mac-test-kit/`](mac-test-kit/) | #359 | Silo's Mac test kit |
