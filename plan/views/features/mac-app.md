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
