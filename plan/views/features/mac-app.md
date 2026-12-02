# The Swift Mac app for MVP

## The choice

An agent's part, 28 November 2026 (updated 30 November 2026). You want to use Silo every day on
your Mac: create a computer, switch its network between open, limited and closed, enter a secret
without pasting it into a chat, approve a browser sign-in, restore a checkpoint, fork a computer,
review and revert recent actions in History, inspect a receipt and copy or export it to give to an
agent for analysis.

The options:

- Build the views-only Swift Mac app early over the settled C interface (recommended). The Swift
  app holds no logic (`mac-app-language`) and calls the exact same Zig client (`mvp-api`) that
  `silo` calls. Every MVP feature lands in the app as it is built so you never need to touch the
  command line, while post-MVP screens (`now-in-the-app`, `disk-in-the-app`, `network-in-the-app`,
  extension panels and held-request queues) wait until after MVP. It costs building and maintaining
  a SwiftUI shell alongside the early engine features.
- Keep the Mac app minimal and tacked onto the end of MVP (`receipts-of-work`), driving setup,
  secrets and network controls from the command line. It costs touching the CLI for daily use and
  defers testing the C interface from Swift until the end of MVP.

Recommended: build the views-only Swift Mac app early over the settled C interface. Because all
state, validation, diffing and receipt export live in Zig, adding full MVP control to Swift adds
thin views rather than duplicate logic.

## polarzero's words, 28 November 2026

polarzero asked to be able to handle every MVP action from the Swift Mac app without having to
touch the command line, including copy and export controls so a full receipt and its relevant data
can be handed straight to an agent for analysis.

## Protocol model

Checked 30 November 2026 on Apple Silicon macOS 26.5 (`tools/tla/tlc`, TLC2 2.19) on throwaway
branch `trial/mac-app` covering the cross-process `silo-engine` ↔ `libsilo_client` ↔ Swift
`SiloStore` snapshot, follow, auxiliary-read, reconnection, and in-flight mutation protocol (all
four binary triggers apply: cross-process crash/restart, multi-step resync/reconciliation, racing
external CLI clients, and temporal liveness of UI action resolution and convergence).

- **State space:** 11,129 states generated, 4,772 distinct states, graph depth 18, deadlock checking
  on, temporal liveness on (`ActionsEventuallyResolve`, `EventuallyConverges`), **zero dead
  actions** confirmed by `tools/tla/tlc` coverage gate.
- **Design findings during the trial:**
  - The initial draft folded external client mutations into one atomic step, which `tools/tla/tlc`
    rejected with a dead-action failure on `ClientMutationRefused` (`0:0`). Splitting external
    operation start (`ExternalStartOp`) from completion (`DriverFinishOp`) exercised real
    `SILO_OPERATION_UNDER_WAY` races and ring eviction (`SILO_FOLLOW_RESYNC`), and adding explicit
    `inFlightRead` forced epoch+history gating on slow auxiliary reads (`checkpoints_list`,
    `record_query`, `receipts_list`) so a read started before an engine rebuild cannot poison the
    new history's cache.
- **Planted fault caught:** removing the race guard (`~cliOpRunning /\ cliOpId >= inFlightMut.opId`)
  in `ClientMutationAccepted` produced a 10-state counterexample violating `NoStuckCompletedOp`
  when `silo_engine_follow` delivered operation completion before the `SiloAccepted` RPC returned.

| TLA+ property or transition | Enforcing code check |
|---|---|
| `AppShowsOnlyRealStates` (no optimistic UI state; every displayed projection state is a real engine state) | `app/Tests/SiloAppTests/StoreStateMachineTests.swift` |
| `AuxCacheMatchesHistory` (auxiliary reads commit only when both connection epoch and history match) | `app/Tests/SiloAppTests/StoreStateMachineTests.swift` |
| `NoStuckCompletedOp` (follow finishing an op before `SiloAccepted` returns clears pending action immediately) | `app/Tests/SiloAppTests/StoreStateMachineTests.swift` |
| `NeverAheadOfEngine` (monotonic seq application within a history; stale snapshots rejected by epoch) | `app/Tests/SiloAppTests/StoreStateMachineTests.swift` |
| `ActionsEventuallyResolve` (every accepted, refused, or lost action resolves out of pending/unknown) | `app/Tests/SiloAppTests/StoreStateMachineTests.swift` |
| `EventuallyConverges` (after crash, restart, rebuild, or ring eviction, store converges to live engine) | `app/Tests/SiloAppTests/StoreStateMachineTests.swift`, `app/Tests/SiloE2ETests/` |
| `EngineCrash` / `ClientMutationLost` (`SILO_OUTCOME_UNKNOWN`, `SILO_ENGINE_UNREACHABLE`, reconnect & resync) | `app/Tests/SiloAppTests/StoreStateMachineTests.swift`, `app/Tests/SiloClientTests/` |
| `EngineRebuildNewHistory` / `ClientFollowResync` (`SILO_FOLLOW_RESYNC`, `SILO_SESSION_EVICTED`, cache wipe) | `app/Tests/SiloAppTests/StoreStateMachineTests.swift`, `app/Tests/SiloE2ETests/` |
| `ExternalStartOp` / `ClientMutationRefused` (`SILO_OPERATION_UNDER_WAY` without mutating displayed state) | `app/Tests/SiloAppTests/StoreStateMachineTests.swift`, `app/Tests/SiloClientTests/` |

### One handle pinned to its history (1 December 2026)

Checked 1 December 2026 on Apple Silicon (`tools/tla/tlc`, TLC 2.19) on throwaway branch
`trial/client-history-pinning`, never merged. The question: can one `libsilo_client` handle stay
pinned to the history it opened on, so that the app needs no second `reader` handle and no
`PoisonFlag`?

Before this change, `Client.reconnect` registered a new session in a rebuilt engine and carried
on. A rebuilt engine numbers its sessions and computers from 1 again, so a call asked on the old
history could start computer 1 of the new one. Now the client sets a `history_changed` latch
instead. From then on every call and read of that handle fails with `SILO_HISTORY_CHANGED` (1011).
A call already written to the engine when it was rebuilt fails with `SILO_OUTCOME_UNKNOWN`. The
handle stays open until the app closes it and opens a new one. `silo_engine_follow` and
`silo_engine_snapshot` are not pinned: they follow the engine into the new history, and the follow
says `SILO_FOLLOW_RESYNC` with it, which is how the app sees the rebuild.

- **State space:** 51,593,088 states generated, 11,988,716 distinct, depth 67, with deadlock and
  liveness checking on (`ActionsEventuallyResolve`, `EventuallyConverges`) and zero dead actions.
  Bounds: 2 histories, 2 user actions, 1 auxiliary read, 2 faults (crash, socket drop, session
  eviction), session and operation ids reused across histories.
- **Planted faults caught:** today's `reconnect`, which registers in the new history, broke
  `NoCrossHistoryMutation` in 19 states: a second action asked on history 1 ran in history 2 with
  session id 1. With every invariant on, the same fault broke `NoCrossHistoryReadCommit` first, in
  20 states: a read answered by history 2 was cached under history 1. A store that keeps a handle
  after `SILO_OUTCOME_UNKNOWN` broke `ActionsEventuallyResolve` in 25 states.
- **Found while building the model:** results come back to the store in any order, because
  `perform` and `serve` are separate tasks. The status read's `history == snapshot.history` guard
  is not needed under the pin: without it the state space is the same and the store still shows
  only the pinned history. An action queued behind a closed handle gets `SILO_HANDLE_CLOSED`.
  The model's store treated it as an unknown outcome, which cost one extra reconnection. The
  library returns `SILO_HANDLE_CLOSED` only for a call it never sent, while a call already sent
  that a close wakes fails with `SILO_OUTCOME_UNKNOWN`. So the app's store resolves
  `SILO_HANDLE_CLOSED` as not carried out and keeps the connection that replaced the closed one.

| TLA+ property or transition | Check |
|---|---|
| `HReconnectNewPinned` (no session in the new history; a call written before is `OutcomeUnknown`, one not written is `HistoryChanged`) | `engine/src/client/client.zig`: "a call sent before the engine was rebuilt has an unknown outcome…", "a call on an idle connection to an engine rebuilt since is never written…", "a call not yet sent when the engine was rebuilt fails with HistoryChanged"; `engine/test/c_api_test.zig`: "a call written before the engine was rebuilt has an unknown outcome, and the next fails with SILO_HISTORY_CHANGED" |
| `HLatched` (a latched handle reaches the engine no more) | `engine/src/client/client.zig`: every pinning test ends by checking that no call or read reaches the engine |
| `HNewSession` (a new session only in the opened history) | `engine/src/client/client.zig`: "a new session after an unknown outcome is never opened in a rebuilt engine" |
| `HSend` and `HRecvRead` (a read names the opened history) | `engine/src/client/client.zig`: "a read, a reply and a whole state are never answered from a rebuilt engine" |
| `NoCrossHistoryMutation`, `NoCrossHistoryReadCommit` | `engine/src/client/client.zig`: "a client never carries out a call or reads in a history it was not opened on, random drops, evictions and rebuilds" (random operations against an engine that drops, evicts and is rebuilt, checked after every step); `app/Tests/SiloAppTests/StoreStateMachineTests.swift` |
| `SFollowNewHistory`, `FRingResync` (the follow and the snapshot are not pinned) | `engine/test/c_api_test.zig`: "a handle is pinned to the history it opened on, and a follow resyncs into the new one", "two clients follow a live engine in lockstep, through a resync" |
| `CloseCore` (a call queued behind a close never reaches the engine) | `engine/test/c_api_test.zig`: "a call queued behind a close returns SILO_HANDLE_CLOSED without reaching the engine" |
| The C interface fits an app's thread | `engine/test/c_api_test.zig`: "a rebuild seen by a handle fits the stack an app's thread has" (512 KiB and 256 KiB) |
| `UserPerform`, `SResMut*`, `AuxStart`, `SResReadCommit`, `LivePinned` (one handle, no `PoisonFlag`, the app closes the handle on `SILO_HISTORY_CHANGED`) | `app/Tests/SiloAppTests/StoreStateMachineTests.swift`, `app/Tests/SiloE2ETests/`, with the app change that removes the `reader` handle |
| `ActionsEventuallyResolve`, `EventuallyConverges` with `SILO_HISTORY_CHANGED` | `app/Tests/SiloAppTests/StoreStateMachineTests.swift`, `app/Tests/SiloE2ETests/` |

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-mac-app-adversarial-audit`,
`research/2026-12-01-mac-app-wave2-deep-audit`, `research/2026-12-01-swift-ffi-bundle-wave3-audit`,
`research/2026-12-01-mac-app-wave5-counter-and-dos-audit`,
`research/2026-12-01-apptracer-and-liquid-glass-audit` and
`research/2026-12-01-macos-security-and-apfs-live-probes`. The reports are on their audit branches,
not yet on `main`. The app is built; these are what its next changes have to handle. Three of them
are tests kept in the app's suite as known issues, which fail the day the bug is gone.

- **Reading the record by line number** (the test
  `auditA_aRecordReadAfterTheClockWasSetBackHoldsEveryLine`, marked as a known issue).
  `silo_record_query` takes no `after_seq`, though the engine's query and `silo record query --after` do. The app can ask only "since this
  time", and a line's time is the Mac's clock, which goes back when it is changed or corrected:
  the app then misses lines and nothing tells it. The same input bounds the first read: today it
  gathers up to 65,536 pages before Swift sees any, and with 200,000 lines keeping the newest 10,000
  costs 9 s and 630 MB. The fix is one more input on the C function, which changes its signature.
- **A line the app cannot read** (the test
  `wave2H_aRecordWithOneUnreadableLineStillShowsTheLinesAfterIt`, marked as a known issue). It must not be dropped silently, which makes a
  gap Silo did not record, nor shown as a gap, which is the recorder's word. The audit proposes that
  the client hands it on as its stored text and number, and the app shows it apart from facts,
  reports, opinions and gaps, as "a line this app cannot read". polarzero's to rule.
- **A close that cannot wake a follower that connects** (the test
  `wave3_2_aCloseWakesASnapshotWhoseFollowerIsConnecting`, marked as a known issue). The C header says a
  close wakes a call under way; `c.zig` cannot wake a follower that is still connecting. Either the
  header says so, or the follower is made cancellable before it connects.
- **Memory is bounded by lines, not bytes.** `RecordLog.capacity` keeps 10,000 lines per computer,
  and a line can be 1 MiB: 10,000 lines of 32 KB hold 942 MB and peak at 1.6 GB when read. The
  audit proposes a bound in bytes too, such as 64 MiB, shown in the Record lens as the line cap is.
  polarzero's to rule.
- **The app holds no copy of the engine's rules.** `EpistemicClassifier.classify(recordLine:)`
  repeats the recorder's `kindIndex`, and `ReceiptCut` the server's `receiptAcross`; the first copy
  once differed. The engine says each line's kind and each receipt's bounds.
- **An action carries its history.** A `UserAction` is made with the history it was asked in, so
  the store cannot send it into another.
- **`app-shows-only-real-states` checks the Swift store too.** Its `at` names only the Zig simulator.
  `StoreStateMachineTests` is added, and checks after each convergence that every read the store
  holds agrees with the state shown.
- **Traces carry no secret.** See `secrets-held-outside`'s audit notes.
- **Signing.** The app is signed ad hoc today, so its identity is a CDHash that changes with every
  build, and the engine cannot check who calls it (`who-can-call-the-engine`'s audit notes).
