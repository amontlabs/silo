# Checkpoints taken on their own

## The choice

An agent's part, 22 November 2026. Three agents work in main all afternoon. At 15:40 one of them
deletes the database it was migrating. Silo took checkpoints on its own every few minutes and at
each ask, so there is one from 15:38, with the database and the agents' conversations as they were.

The options:

- Build it (recommended). Checkpoints are taken while agents work, kept out of their reach and never
  changed. It costs disk on your Mac for what changes after each checkpoint, which thinning keeps
  down. A checkpoint holds the disk only, so the programs that were running start again after a
  restore.
- Leave it out. Going back relies on Git and on copies you make yourself. It costs everything Git
  does not hold: the database, installed packages, settings, and work not yet committed.

Recommended: build it. Restore, forks from a moment and putting back one run all start from these
checkpoints, and a checkpoint nobody has to remember is the only kind that exists before the
mistake.

## Audit notes (December 2026)

An agent's part, 2 December 2026. A TLA+ trial of the delta design, with power cuts, crashes and a
full volume (`research/2026-12-01-checkpoints-durability-tla-and-audit`), live probes on
polarzero's Mac (`research/2026-12-01-macos-security-and-apfs-live-probes`) and a second attack on
the patched `delta.rs` (`research/2026-12-02-boundary-and-storage-wave5-counter-audit`) found the
rules below. TLC breaks a checkpoint
with any of the first eight switched off.

1. A copy of a block's old bytes, and its index entry, reach the drive before the guest's write to
   that block. The hook copies up to 16 blocks and their index entries, puts one `F_BARRIERFSYNC`
   on the delta and the index, then lets those writes through. The delta is on the volume of
   `disk.raw`. Without the barrier, a power cut leaves an older checkpoint holding blocks written
   after its moment, with nothing to tell (14 states). Measured on the Mac: one barrier per hook
   call held the guest to 111 to 718 writes a second, and 32 to 78 under a heavy writer beside it;
   one barrier per 16 copies gave 5,700 to 25,000. Not measured yet: that a barrier on the delta
   orders later writes to `disk.raw` on the same volume. A power-cut test on a Mac settles it
   before the design is relied on.
2. A checkpoint counts as taken, and is shown, only after an `F_FULLFSYNC` of `disk.raw` that
   follows its moment. Without it, a power cut takes the guest's last writes before the moment out
   of the checkpoint (7 states). That flush took 4 ms on a quiet Mac and 0.1 to 4 s while another
   program wrote.
3. Moments only move forward. A delta is created with `O_EXCL`, and a request older than the open
   delta, or whose delta exists, never creates or swaps. The engine sends an effect again after a
   restart, and `Open::create` truncates: TLC empties a taken checkpoint's delta in 11 states.
4. The engine records a checkpoint as opening before its delta exists. A moment no helper lived to
   commit is never taken: its delta stays in the chain as a link if it holds copies, and is deleted
   if it is empty. A helper's report counts only from the helper the engine started last.
5. The helper flushes the deltas before it starts the computer.
6. The moment copies the block of the write in flight into the new delta, so a checkpoint is
   exactly the disk at its swap.
7. A copy that fails fails the guest's write and marks nothing copied. Today `delta.rs` marks a
   block copied before its index entry is written.
8. Each index entry carries a CRC32C of its block, and a read skips an entry whose data does not
   match. Today a zero-filled tail of the `.idx` file reads as "block 0 at offset 0", which can
   overwrite the restored disk's partition table.
9. A delta that exists and is not the open one belongs to a checkpoint that failed: it is removed,
   and the request is made again. Today a folder flush that fails with `ENOSPC` leaves both files,
   and the request sent again is answered as a checkpoint that holds nothing.
10. One write in flight per disk. libkrun's virtio-blk has one worker thread per disk today; a disk
    with several queues needs a second hook call after each write (TLC loses a copy in 10 states).
11. The Mac-side readers of the deltas and of the journal are fed bytes the guest wrote, so each is
    bounded and fuzzed (`file-changes-in-the-record`'s audit notes).

Two questions stay open for polarzero:

- What the computer sees when a copy fails after its checkpoint was made, as when an `npm ci` fills
  the last 2 GB of the Mac at 02:00. The guest's write then fails (ext4 aborts its journal and goes
  read-only) or lands and damages every checkpoint that needed the block. The trial proposes space
  set aside for the open checkpoint's copies; when it runs out, the guest's write fails, the engine
  pauses the computer and alerts, and no checkpoint changes.
- libkrun turns a guest flush into `fsync(2)`, which on macOS does not stop the drive from
  reordering writes. After a power cut the live disk can hold a journal commit without the blocks
  it commits, which ext4 cannot repair. The trial proposes `F_BARRIERFSYNC` per guest flush (0.43 ms
  at the median on a quiet Mac), to measure with the power-off test.

## Protocol model

An agent's part, 2 December 2026, on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with
TLC 2.19 (`tla2tools.jar` 1.7.4) and four workers. Deadlock checking and the dead-action gate were on.
The trial is
Wave 2C's `SiloCheckpoints` (`research/2026-12-01-checkpoints-durability-tla-and-audit`) with Wave
3G's late full-volume faults, grandchild fork and progress properties
(`research/2026-12-01-storage-parsers-wave3-hardening`) folded into one spec, and hardened:

- The hook's five actions over the changes in flight are named (`HHookAny`, `HDropAny`,
  `HFenceAny`, `HLandAny`, `HNoSpaceAny`), so the gate counts each.
- `HMoment`'s unreachable `IF sset[c]` branch is deleted.
- Durability uses batched `F_FULLFSYNC` (ruling on 2.22). The hook copies a batch of blocks and
  their index entries into the open delta. It releases the waiting guest writes once all required
  flushes of the delta and index succeed. A write to a block whose copy is in the open delta but
  still waiting for a flush joins that batch. A checkpoint
  counts as taken only after an `F_FULLFSYNC` of `disk.raw` that follows its moment. No step relies
  on `F_BARRIERFSYNC` ordering writes across files, so test C3 no longer gates the design.
- The fork's login scrub (`login-handling`: punch every block ext4 marks free in the fork's copy,
  overwrite every copy of a known program's token) is its own step, `KScrub`, after the deltas are
  laid over the clone (`KApply`) and before the flush (`KSync`). Every crash and full volume can
  strike between those steps. `ForkDiskClean` is checked when the fork is recorded made. This
  closes the gap left by `SiloLoginIsolation`, whose fork copies and scrubs in one atomic step.
- A fork of a fork (grandchild C3) starts only from a fork recorded made, in the same spec.

**The strict run.** `./tlc -workers 4 -lncheck final -config SiloCheckpoints.cfg SiloCheckpoints.tla`
in `trial/cluster-c`. The trial's copy of `tools/tla/tlc` fixes a broken pipe in the coverage gate.
The bounds were one block, one guest change, three checkpoint ids, one fault, one change in flight,
one restore, one fork and one grandchild. TLC checked the 12 invariants and seven temporal
properties listed in the table. It found no error over 41,009,593 generated states and 10,763,798
distinct states, at depth 49, in 48 minutes 43 seconds. The temporal check took 17 minutes 16 seconds
of that, over 19 branches and 204,512,162 nodes of the behavior graph.

**Fairness.** `CheckSpec` uses the original `Init` and `Next`. It requires the fields in `Observed`
to change infinitely often if `ProgressEnabled` stays true. Each disjunct of `ProgressEnabled`
selects a weakly fair action using only those fields. If they stop changing while the guard stays
true, that same action remains enabled and never fires. The original action-by-action weak fairness
excludes that behavior, so TLC checks the properties over a superset of the original fair behaviors.
The argument needs each disjunct to imply that its action is enabled, which was checked guard by
guard. A disjunct left out only lets more behaviors through (case 5 below).

**Action coverage.** The `.cfg` names all 57 actions of `Next` on `\* ACTIONS:` lines. Every one fired: the
rarest was `RNoSpace`, with 2,448 transitions and 378 new states, and `HNoSpaceAny` reached the
fewest new states, 27 over 13,059 transitions. `Rest`, which can fire only when every operation is quiet and changes no state, fired 316,987 times.

**The no-fault progress properties.** Wave 3G's `[](faults = 0) => (P ~> Q)` is written
`P ~> (Q \/ faults > 0)`. Once a fault occurs, `faults > 0` holds for the rest of the behavior. In a
behavior with zero faults, both forms require an operation that begins to reach success.

**Planted faults.** TLC printed the following counterexamples. Trace lengths include the initial
state. The bounds are those of the strict run except where stated.

| Planted | Broken | States | The case |
|---|---|---|---|
| `Fence = FALSE`, which leaves the copied delta unflushed | `CrashImage` | 8 | A write is in flight at checkpoint 1's moment. The moment copies the old bytes into the delta's page cache, then the write lands. `F_FULLFSYNC` puts the new bytes of `disk.raw` on the drive. The engine records the checkpoint as taken even though its durable image reads the new bytes. |
| `Mutant = "helper_fails"`, with `MaxFaults = 0` | `CheckpointSucceedsIfNoFault` | 26, then a start/stop loop | Three checkpoints open and fail without a fault. The same mutant satisfies `Converges` and `EveryOpEnds` over 24,883 generated states and 5,916 distinct states at depth 27. |
| `BatchWait = FALSE`, with `MaxW = 2` and `MaxInflight = 2` | `CrashImage` | 10 | The first write copies the old bytes into the delta. The second write to the same block lands before the delta is flushed. The moment's `F_FULLFSYNC` of `disk.raw` puts the new bytes on the drive. |
| `ScrubFork = FALSE` | `ForkDiskClean` | 6 | A fork recorded made with main's login on its disk |
| `ScrubLast = FALSE`: the scrub runs before the deltas are laid | `ForkDiskClean` | 13 | A fork of checkpoint 1: the clone is scrubbed, then delta 1's old block, which can hold an earlier login version, is laid over it |
| `GrandchildFromMade = FALSE` | `GrandchildIsolation` | 9 | C2's clone is in the page cache when power goes. C3 clones that file's crash image, flushes it and is recorded made. |
| `GrandchildFromMade = FALSE` | `GrandchildDiskClean` | 8 | C3 clones C2 before C2's scrub |

**Reachability witnesses.** TLC reached three taken checkpoints in 13 states, an engine crash
between `KScrub` and `KSync` in six, a fork recorded made after applying a checkpoint delta in 13,
and a grandchild recorded made in ten. With `MaxInflight = 2`, it reached two changes waiting on
one `F_FULLFSYNC` in seven states.

**Counterexamples found while designing, and what changed:**

1. *`ForkDiskClean`, 13 states,* with the scrub placed right after the clone. Laying a checkpoint's
   deltas over the clone brings back blocks from before a renewal, which can hold an earlier refresh
   token (`SiloLoginIsolation`'s L2). Fix: the scrub runs after the last delta is laid, and the
   flush after the scrub.
2. *`CrashImage`, 10 states,* with batching and no wait: the case of the table above. Fix: a write
   to a block whose copy is not yet flushed joins the batch.
3. The progress mutant's first trace let the helper stall. `SpecM` adds fairness for the planted
   failure response so the trace shows the helper answering "failed" without a fault.
4. The original wrapper reported actions missing from the passing safety run because `grep -q`
   closed the pipe early. With `pipefail` enabled, the producer's broken pipe invalidated a
   successful match. The trial sends the same coverage text through a here-string.
5. *A temporal property, 26 states then stuttering,* on the first full `CheckSpec` run. A merge of
   checkpoint 1, which has no older checkpoint, goes straight to `renamed`, and the behavior stops
   there. `TUnlink` was enabled and weakly fair in `Fairness`, but `ProgressEnabled` left out
   `tst = "renamed"`, so `CheckSpec` allowed the stop. The gap was in the checking condition, not
   the protocol: a disjunct left out only admits more behaviors. Fix: `"renamed"` joins the merge
   steps in `ProgressEnabled`. Every other fair action's guard was then checked against its
   disjunct.

**Limits.** The model uses one abstract login mark for the fork's disk. `SiloLoginIsolation` checks
the rules for finding older versions and allocated copies. The storage simulator still needs to
check the actual scrub. The first fork has no login changes of its own, so the grandchild inherits
the first fork's scrub of main's login. `SiloCheckpoints` restores the checkpoint bytes. Preserving
current login files is a separate `SiloLoginIsolation` result, and keeping them across a restore
is an open plan decision. The full spec with two changes did not finish: it stopped for memory
after 459,850,378 generated states and 111,042,477 distinct states at depth 36, with no error
reported. Two changes waiting on one batch are checked instead in `BatchCheckpoints`, which keeps
the checkpoint actions of `Next` and drops restore, fork and thinning: two writes, two in flight,
one checkpoint, one fault. It passed `TypeOK`, `CheckpointsImmutable`, `CrashImage`, `DiscardSafe`
and `BatchReleasedOnlyAfterSync` over 40,588 generated and 11,762 distinct states at depth 17,
with all 23 of its actions firing, and rejects `BatchWait = FALSE` in 10 states.

**Mapping to the Zig checks.** Add `zig build storage-sim` to run the helper's delta store on
`io.sim_sys`. Stop at every storage call using each `sim_sys.Crash` mode (`lose_all`, `keep_first`,
`zero_fill`, `out_of_order`). Read kept checkpoints and recorded forks back from the crash image.
Add full sync, clone and hole punching to `io.sim_sys` with their crash behavior. Inject `ENOSPC`
at writes, flushes and metadata changes. `zig build sim` runs `sim/laws.zig` over seeds, and
`zig build loop-sim` crashes the runtime at each call. Set and check a step bound for each new
liveness law as required by `liveness-has-a-number`. The four login laws come from the separate
`SiloLoginIsolation` model.

| TLA+ | Kind | Entry | Zig check that will enforce it |
|---|---|---|---|
| `TypeOK` | safety | C R F | `core/invariants.zig` `checkState`: catalog states opening, link, dropping; the restore's save and marker; the fork's and grandchild's records and scrub step; the helper's generation |
| `CheckpointsImmutable` | safety | C | `sim` law `checkpoints_read_back_as_taken`; `storage-sim` reads every kept checkpoint back after every call |
| `CrashImage` | safety | C | `storage-sim`: after every call, each crash kind, then every kept checkpoint read back |
| `DiscardSafe` | safety | C | `storage-sim` with discards among the guest's actions; `test/fuzz_test.zig` drives the hook with write, write-zeroes and discard ranges across a batch |
| `ThinningPreservesKept` | safety | C | `sim` law `thinning_keeps_the_rest`; `storage-sim` crashes at every call of a merge |
| `PreRestoreSaveHolds` | safety | R | `sim` law `restore_swaps_only_after_its_save`; `loop-sim` crashes the engine at every call of a restore |
| `RestoreExact` | safety | R | `sim` law `restored_disk_is_the_checkpoint`, with `storage-sim` holding the restored disk |
| `NoBootOnHalfRestore` | safety | R | `core/moves.zig`: start refused while a restore is under way; `sim` law `computersMoveByTheTable` covers the cell |
| `ForkIsolation` | safety | F | `sim` law `fork_holds_its_source`; `storage-sim` crashes at every call of a fork |
| `ForkDiskClean` (also in `SiloLoginIsolation`) | safety | F | `storage-sim` seeds synthetic tokens in the login file, freed blocks and a transcript. Crash across clone, apply, scrub and flush. The durable disk of a fork recorded made contains none of the tokens. Add `sim` law `fork_holds_no_login_of_main`. |
| `ForkCannotRevokeMain` (`SiloLoginIsolation`) | safety | F | Add `sim` law `fork_cannot_revoke_main` with a fake provider that revokes a token family on reuse. Verify in `storage-sim` that the punch removes earlier token versions from the fork. |
| `MainNeverSignedOut` (`SiloLoginIsolation`) | safety | R | If the plan takes login retention, add `sim` law `restore_keeps_current_login`: a restore past a renewal preserves current login files. Use `loop-sim` across each restore call, including that write. |
| `GrandchildIsolation` | safety | F | `core/moves.zig`: a fork of a fork refused unless its source is recorded made; `sim` law `grandchild_holds_its_source`; `storage-sim` crashes at every call of both forks |
| `GrandchildDiskClean` | safety | F | `storage-sim`: a grandchild recorded made holds no marked token of main |
| `Converges` | liveness | C R F | Add `sim` law `checkpoint_work_settles` to `settle` in `sim/world.zig`. After new work stops and drivers answer, check the step bound for draining requests and releasing pins. |
| `EveryOpEnds` | liveness | C R F | `sim` law `operations_end_once_drivers_answer`, extended to moments, restores, forks, grandchildren and merges |
| `CheckpointSucceedsIfNoFault` | liveness | C | Add `sim` law `operations_succeed_without_faults` for a moment becoming taken within the step bound. Check the catalog result in fault-free `loop-sim` histories. |
| `RestoreSucceedsIfNoFault` | liveness | R | Apply that law to a restore committing its swap after recording the save. Check the resulting disk and record in `loop-sim`. |
| `ForkSucceedsIfNoFault` | liveness | F | Apply that law to a fork reaching made with a scrubbed disk. Check the record and read the fork in `loop-sim`. |
| `ThinSucceedsIfNoFault` | liveness | C | Apply that law to a selected checkpoint becoming gone within the step bound. Read the kept checkpoints in `storage-sim`. |
| `GrandchildSucceedsIfNoFault` | liveness | F | Apply that law to a grandchild reaching made with a made parent. Read back the grandchild in `storage-sim`. |
| `MainEndsSignedIn` (`SiloLoginIsolation`) | liveness | R F | Add `sim` law `main_ends_signed_in` with a fake provider that rotates tokens. Drive checkpoints and forks, and add restore with login retention if the plan takes it. |
| `PowerCut` | fault | C R F | Use all `storage-sim` crash modes and the Mac kit's forced power-off (C2). |
| `HCrash` | fault | C | Add a helper crash action to `sim/actions.zig`. Drop in-flight changes and requests, and keep the page cache. |
| `HRestart` | recovery | C | In `sim/world.zig`, reopen the helper's delta chain, check the interrupted moment's verdict and flush deltas before starting the guest. |
| `ECrash` | fault | C R F | Crash the engine at every runtime call in `loop-sim`, including across the fork's scrub. |
| `ERestart` | recovery | C R F | In `loop-sim`, restart from the durable catalog and resend pending effects. Check that stale helper generations cannot finish an operation. |
| `HNoSpaceAny` | fault | C | In `storage-sim`, inject `ENOSPC` into a copy needed by a guest write. The write fails and the checkpoint image stays intact. |
| `HMomentNoSpace` | fault | C R | In `storage-sim`, inject `ENOSPC` while reserving a delta after creating its file. The moment fails and the orphan is collected. |
| `RNoSpace` | fault | R | Inject `ENOSPC` at the restore clone in `storage-sim`. The saved disk remains live. |
| `RNoSpaceLate` | fault | R | Inject `ENOSPC` while applying or flushing restore output. Check that the live disk remains in place and no provisional disk boots. |
| `KNoSpace` | fault | F | Inject `ENOSPC` at the fork clone. Check that `loop-sim` records failure and releases its pin. |
| `KNoSpaceLate` | fault | F | Inject `ENOSPC` during delta apply, scrub or flush. Check that no provisional fork becomes made and that the source is intact. |
| `K2Fail` | fault | F | In `storage-sim`, fail the grandchild clone with `ENOSPC`. Verify that the parent is intact and the grandchild remains unavailable. |
| `TNoSpace` | fault | C | In `storage-sim`, fail thinning before the merge. Check that the selected checkpoint remains taken. |
| `TNoSpaceLate` | fault | C | Inject `ENOSPC` while writing, flushing, renaming or unlinking during thinning. Read back every kept checkpoint. |
| `RRecover` | recovery | R | In `loop-sim`, recover a crashed restore using the swap marker. Check that a committed swap runs once. |
| `KRecover` | recovery | F | In `loop-sim`, recover a fork interrupted before made. Check that the provisional output is removed. |
| `K2Recover` | recovery | F | In `loop-sim`, recover an interrupted grandchild and check that the parent remains made. |
| `TRecover` | recovery | C | In `storage-sim`, resume a dropping checkpoint after a crash and read back every kept checkpoint. |
| `HFenceAny`, `BatchWait` | durability boundary | C | Crash before, between and after required sync calls in `storage-sim`. Use batches with repeated blocks and ranges up to 16 blocks in `test/fuzz_test.zig`. |
| `HFlush` | durability boundary | C | In `storage-sim`, crash before and after the post-moment sync of `disk.raw`. Check that a taken checkpoint holds its moment. |
| `KScrub` | durability boundary | F | Crash between apply, scrub and flush in `storage-sim` and `loop-sim`. Check that a scrub in memory is insufficient to record the fork made. |
| `WbLive` | writeback | C | Have `io.sim_sys` persist individual dirty `disk.raw` blocks before a crash. Reconstruct each taken checkpoint. |
| `WbEnt` | writeback | C | Persist delta data and index independently in `io.sim_sys`. Check that a torn entry is skipped. |
| `GuestFlush` | writeback | C | Drive a guest flush during a batch in `storage-sim` and read checkpoints from the durable image. |
| `GReq` and stale or repeated requests | environment | C | Enumerate writes and discards with `sim/explore.zig`. Drive repeated and reordered requests through `sim/actions.zig`. |
