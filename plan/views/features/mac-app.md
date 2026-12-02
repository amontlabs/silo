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

### One action under way per key, and an acceptance that waits for its state (2 December 2026)

Checked 2 December 2026 on Apple Silicon, macOS 26.5 (`tools/tla/tlc`, TLC 2.19), in the untracked
folder `tla-trial/` of a throwaway worktree, never merged. The question: can the store own every
action, with at most one under way per `ActionKey`, a `submit` that checks and records in one
piece, and an end `done` that is written only once the state shown holds the acceptance, also for
a call the engine accepts with no operation?

The model has the engine (one thread: durable, then the reply, then the events), each handle's
pinned call connection and its follower, the session loop and its hand-over to the main actor,
each connection's `CallQueue` worker, the store, an external caller and the driver. An action is
`set` (accepted with no operation, or `unchanged`) or `run` (accepted with an operation).

- **State space:** 49,058,869 states generated, 10,885,298 distinct, depth 41, with deadlock and
  liveness checking on and zero dead actions (the least fired, `ReqVanish`, 23,442 times). Bounds:
  2 keys, 2 actions, 2 histories, 4 connections, 1 fault (an engine crash followed by a restart or
  a rebuild, a drop of the call connection, a ring eviction, or a `RESYNC` that read nothing
  again), 1 external call on the key of the first action.
- **A second run, with two faults:** 1 key, 2 actions, 2 faults, 1 external call, 5 connections.
  29,589,831 states generated, 8,460,022 distinct, depth 43, every property holds. `RepLost` never
  fires there, because it needs two calls on one connection, so that run is not the final one.
- **What TLC found, and the rule that fixed it:**
  1. *An action with an operation never ends, 13 states. Today's code has it.* The operation
     starts and ends, the follower is told to resync, and the store shows that whole state before
     `callReturned` runs. The operation is not running, its events were never handed over, and
     `highestObservedOpId` is still below it, so `waitingOp` waits for ever. Fix: the queued job
     reads `engineStatus().eventSeq` after every accepted reply, and a `waitingOp` whose operation
     is not running once `projection.seq >= reaching` ends `unknown`.
  2. *An accepted call with no operation never ends, 20 states.* The reply is read, the engine
     crashes, the read of the event number fails. The session replaces the connection by itself,
     and the store shows the new connection's state before `callReturned` runs. The call's
     connection is no longer the open one, so nothing is replaced and no later whole state comes.
     Fix: an action with no event number takes `projection.seq` as its number as soon as the store
     is live on a connection opened after the one its call went on, in `callReturned` too.
  3. *`done` written before the state shows the acceptance, 17 states.* The rule "or a whole state
     read after `acceptTicket`" trusts `SILO_FOLLOW_RESYNC`. `silo_engine_follow` also says
     `RESYNC` when it applied events and had no memory to hand them out, and the state then read
     is the follower's own, not one read again. It can stop one event short of the acceptance.
     Fix: an action that read its event number ends only on `projection.seq >= reaching`, or,
     for one with an operation, on the `operationFinished` of it that `follow` already handed
     over.
  4. *The same `RESYNC` makes today's `waitingOp` say `unknown` for an operation still running,
     15 states.* Fixed by the rule of finding 1, which uses no ticket.
  5. *Endless reconnection, 29 states*, in a draft that replaced the connection for as long as an
     action had no event number: an operation still running kept it so. Fixed by the rule of
     finding 2: the first state that surely holds the acceptance gives the action its number.
- **The ticket, for the record.** With a rule built on `acceptTicket`, `ticket > acceptTicket` is
  the exact comparison: `>=` writes `done` on a state read before the acceptance, in 11 states.
  That rule also needs the ticket of the whole state shown and a second replacement, and it
  passes (675,621 distinct states at 2 keys, 1 fault). The rule kept uses no ticket. It rests on
  one fact of the library: a call returns an acceptance only when its reply was read before its
  handle was closed. With a library that broke this, TLC breaks `DoneMeansShown` in 22 states.
- **Planted faults caught:** ending an acceptance with no operation at its reply breaks
  `DoneMeansShown` in 10 states. Not replacing the connection when the event number could not be
  read breaks `EveryActionEnds` in 15 states. Letting any whole state end such an action breaks
  `DoneMeansShown` in 16 states, on a state read before the acceptance. Checking the key before a
  suspension instead of inside `submit` breaks `OneCallPerKey` in 8 states. Keeping what is under
  way across a rebuild breaks `DoneMeansShown` in 17 states, and `EveryKeyFrees` in 23 when only
  that property is checked.
- **Not in the model:** `start` and `stop`, the other reads, and a call the engine carries out
  after the app was told its outcome is unknown, which is one more external call.

| TLA+ property or transition | Check |
|---|---|
| `OneCallPerKey`, `NotStartedSendsNothing` (`Submit`, `SubmitRefusedNotLive`, `SubmitRefusedUnderWay`) | `app/Tests/SiloAppTests/StoreStateMachineTests.swift`: two submits of one key in one main-actor turn start one call; a submit while not live, or of a key under way, sends nothing and says why |
| `NoGapAfterAccept`, `EndIsFinal` | `StoreStateMachineTests.swift`: from `submit` to its end an action is in `underWay`; an end written is never rewritten, across a new history too |
| `DoneMeansShown` (`LibStatusRead`, `CallReturned`, `DeliverFollowed`, `DeliverLive`) | `StoreStateMachineTests.swift`: an acceptance with no operation, and `unchanged`, ends `done` only once `projection.seq >= reaching`, with the reply before the events and after them |
| `EndsAreTrue` | `StoreStateMachineTests.swift`, one case per answer: an engine refusal, `handleClosed` and `historyChanged` end `refused`; an operation that failed ends `failed`; `done` only after an acceptance |
| `UnknownIsEarned`, finding 1 (`RingEvict`, `FollowResync`, `DeliverResynced`) | `StoreStateMachineTests.swift`: an operation that started and ended inside a whole state shown before the answer ends `unknown`, and fails on today's code first; an operation still running is never said to have ended |
| Finding 2 (`EngineCrash`, `LibGiveUp`, `SessEnd`, `SessOpen`) | `StoreStateMachineTests.swift`: the event number could not be read and the connection was already replaced: the action ends on the newer connection's state, shown before or after the answer |
| Finding 3 (`FollowFalseResync`) | `StoreStateMachineTests.swift`: `sessionResynced(whole: true)` with a state one event short of `reaching` ends nothing |
| `EveryActionEnds`, `EveryKeyFrees` with no event number (`LibStatusRead` on a closed handle, `LibReconnect` on a rebuilt engine) | `StoreStateMachineTests.swift`: the store replaces the call's connection when it is still the open one, and never a newer one |
| `EngineRebuild`, `NoCrossHistoryMutation`, `Pinned` | `StoreStateMachineTests.swift`: a new history ends every action under way `unknown` and empties `underWay`; `engine/src/client/client.zig` pinning tests, as in the section above |
| `LibCancelled`, `RepLost`, `ReqVanish`, `ConnDrop`, `LibGiveUp` (`SILO_OUTCOME_UNKNOWN`, `unknownOutcome(lostAfter:)`) | `StoreStateMachineTests.swift`; `app/Tests/SiloClientTests/` |
| `Take` behind a close (`SILO_HANDLE_CLOSED`, the newer connection stays) | `engine/test/c_api_test.zig`: "a call queued behind a close returns SILO_HANDLE_CLOSED without reaching the engine"; `StoreStateMachineTests.swift` |
| The fact the kept rule rests on (`CloseLeak` off) | `engine/test/c_api_test.zig`: "a call whose request the engine reads after its handle was closed returns SILO_OUTCOME_UNKNOWN, never an acceptance", and the same for a call whose acceptance the engine writes after the close |
| `ExternalFlip`, `ExternalStartOp` (`unchanged`, `operation_under_way`, a row changed back) | `StoreStateMachineTests.swift`; `app/Tests/SiloE2ETests/` |
| `AppShowsOnlyRealStates`, `ProjectionOnlyFromEngine`, `EventuallyConverges` | `StoreStateMachineTests.swift`, `app/Tests/SiloE2ETests/`, as today |

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-mac-app-adversarial-audit`,
`research/2026-12-01-mac-app-wave2-deep-audit`, `research/2026-12-01-swift-ffi-bundle-wave3-audit`,
`research/2026-12-01-mac-app-wave5-counter-and-dos-audit`,
`research/2026-12-01-apptracer-and-liquid-glass-audit` and
`research/2026-12-01-macos-security-and-apfs-live-probes`. The reports are on their audit branches,
not yet on `main`. The app is built; these are what its next changes have to handle. Three of them
are tests kept in the app's suite as known issues, which fail the day the bug is gone.

- **Reading the record by line number** (originally `auditA_aRecordReadAfterTheClockWasSetBackHoldsEveryLine`).
  `silo_record_query` now takes `after_seq` on `main` (`1d33f4754`), closing the clock-step-back
  skip. The first read can still use `after_seq` to bound initial paging rather than gathering up to
  65,536 pages before Swift sees any (with 200,000 lines, keeping the newest 10,000 cost 9 s and
  630 MB).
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
