# Checkpoints, restore and forks before the build: the storage protocol checked with TLC, and the prototypes read as an attacker

An agent's work, 1 December 2026, for polarzero. `checkpoints-taken-on-their-own`,
`restore-to-a-checkpoint` and `forking-a-computer` are taken MVP features, built on the copy-before-write
delta that `checkpoint-per-system` took. `guides/engineering.md` asks for a TLA+ trial before the first
build worker starts when a feature has processes that crash on their own, a recovery in several steps,
actors that race and a liveness property. These three have all four: the engine and the helper write
the same files, a power cut keeps any part of what was not flushed, a restore and a merge of deltas
span several durable steps, and the guest, the engine's rules and your calls race on the same disk.
This report holds that trial, then reads the checkpoint prototypes and the Mac-side disk readers as
root inside the computer would. It changes no verdict and writes nothing in `plan/`.

It builds on the engine–helper protocol of `research/2026-12-01-linux-vm-hostile-design-and-tla/` (branch
`research/linux-vm-hostile-audit`, commit `b4f0e3b4d`, "Track 4" below) and does not repeat it: the lock as
proof that a helper is gone, the lease, numbered commands, generations and gvproxy are there. Track 4
found that `delta.rs` can corrupt every older checkpoint on a power cut (its B1, F19). This report models
the storage itself: the live disk, the deltas, the engine's catalog, the save before a restore, the merge
that thinning does, a fork's disk, and the drive under all of them.

## 1. Verdict

The three features can be built on the delta design, once the rules below are in the first build
worker's brief. TLC found a counterexample for each rule switched off. One rule rests on a fact no one
has measured, and needs a Mac test first: that `F_BARRIERFSYNC` on the delta orders later writes to
`disk.raw` on the same APFS volume (test C3).

| # | What must change before the build | Where | Severity |
|---|---|---|---|
| S1 | Each copy of a block's old bytes reaches the drive before the change it protects: a barrier on the delta after every hook call that copied, after the moment's copy, and after the restore's copies, with the delta on the volume of `disk.raw`. Track 4's B1, now checked: without the barrier TLC corrupts the older of two checkpoints in 14 states | `2026-11-30-apfs-checkpoints-durability/launcher/src/delta.rs:164,174` | Critical |
| S2 | A checkpoint counts as taken only after an `F_FULLFSYNC` of `disk.raw` that follows its moment. Without it, a power cut takes from a checkpoint the guest's writes made just before its moment (7 states). Track 4's fix point 4 ("a checkpoint counts as made from its moment") is not enough | `launcher/src/main.rs:333-375` | Critical |
| S3 | Moments only move forward. A delta is created with `O_EXCL`; a request older than the open delta, or whose delta exists, never creates or swaps. The engine sends an effect again after a restart (`engine/src/drivers/driver.zig:2-5`), and `Open::create` truncates: TLC empties a taken checkpoint's delta in 11 states | `delta.rs:41-56` | Critical |
| S4 | The engine records a checkpoint as opening before its delta exists. A moment its helper did not live to commit is never taken: its delta stays in the chain as a link if it holds copies, and is deleted if empty. A helper's report counts only from the helper the engine started last | the engine's catalog, the helper | High |
| S5 | The helper flushes the deltas before it starts the computer, so a copy it did not fence itself (a dead helper's, an abandoned restore's) is on the drive before the hook counts the block as copied | the helper | High |
| S6 | The moment copies the block of the change in flight into the new delta, so a checkpoint is exactly the disk at its swap | `main.rs:350` | High |
| S7 | Thinning merges a delta into the next older delta of the chain, flushes the merged file and renames it in before it unlinks the merged one. It merges only deltas older than the newest taken checkpoint, one at a time, never while a fork or a restore reads the chain, and never the save before a restore | not built | High |
| S8 | A restore saves first, as an ordinary moment, copies the blocks it changes into the save's delta, flushes them, and only then swaps the restored disk in, with a marker; nothing starts the computer while a restore is under way. A fork's clone is taken by the helper under its moment lock, reads the deltas up to the one open at that clone, and is flushed before the fork is recorded made | `delta.rs:272-312`, `main.rs:308-312` | High |
| S9 | A copy that fails fails the guest's change and marks nothing. `delta.rs` marks a block copied (line 171) before its index entry is written (line 174): after a full volume fails a write, the next change to those blocks lands with no copy. The plan must also say what the computer sees when its disk fills (section 5) | `delta.rs:158-175` | High |
| S10 | Each index entry carries a CRC32C of its block, and reading skips an entry whose data does not match. Without it TLC reads garbage after a power cut (8 states); in the prototype a zero-filled tail of `.idx` reads as entries "block 0 at offset 0" and can overwrite the restored disk's partition table | `delta.rs:169-175, 285-298` | High |
| S11 | The Mac-side ext4 and jbd2 parsers of the journal tap: six faults shown with crafted bytes (panics, 4 billion group reads, 157 million extents from three blocks), and lines of its export forged by a file name that holds a newline | `2026-11-29-jbd2-benchmark/observer/src/` | High |
| S12 | One change in flight per disk is a condition the whole design rests on. With two in flight, TLC loses a copy in 10 states. libkrun's virtio-blk has one worker thread per disk today; a multi-queue disk needs a second hook call after each write | libkrun's virtio-blk | Medium |

## 2. The protocol model

### What the model holds

One computer. Its disk is one block in the final run and two in the wider ones, written by a guest
that is root and hostile: it writes or discards any block, the same one again and again. Every file has a page cache and a drive, and a power
cut keeps on the drive only what reached it.

- **The live disk, `disk.raw`.** For each block, what reads see (the page cache) and what the drive
  holds. The operating system writes any block back at any time; a guest flush is `F_FULLFSYNC` of
  `disk.raw`.
- **The deltas.** One file per checkpoint. For each block, the entry the hook copied: its old bytes, and
  how far it got to the drive. The index entry and the data reach the drive on their own, so after a
  power cut an entry is whole, missing, or torn (its index on the drive without its data). Creating or
  unlinking a delta flushes the folder in the same step.
- **The helper.** Whether it is up and its virtual machine runs; the open delta; the changes in flight
  between the hook and libkrun's `pwrite` or `F_PUNCHHOLE`; the moment it must flush; the requests the
  engine sent it; its generation; and, after a restart, its verdict on a moment it found half done.
- **The engine.** Whether it is up; its catalog, durable, where each checkpoint is none, opening,
  taken, link, dropping, gone or failed, and the next id; the moment it awaits; the progress of a
  restore, a fork and a merge, in memory; the lock between a reader of the chain and a merge. Reports
  from the helper are messages: several can be on their way, and the engine's crash loses those not
  yet read.
- **Restore, fork and thinning.** The restore's record (durable), the new disk `disk.new` beside the
  live one, and the marker the swap writes. The fork's record (durable) and its disk, flushed or not.
  The merged file of a thinning, entry by entry.
- **Ghosts**, for the properties only: each checkpoint's disk at its moment, the disk a fork must hold,
  the disk a restore installed.

Faults are actions, all drawn from one budget: a power cut (every process ends), a helper crash (the
page cache stays), an engine crash (its memory and unread reports go), and a full volume at each step
that takes space: the hook's copy, a delta's creation, the restore's clone or apply, a fork's clone, a
merge. The page cache reaching the drive on its own is not a fault; it is always possible.

`F_BARRIERFSYNC` is modeled as the copy reaching the drive at the barrier. A barrier that a power cut
loses also loses everything sent after it, which is the state of a power cut just before the barrier,
and the model reaches that state. This holds only if APFS orders, after a barrier on one file, the
writes later sent to another file of the same volume. No one has measured that (test C3).

The section below is written to be pasted as it is into the notes of
`checkpoints-taken-on-their-own`, `restore-to-a-checkpoint` and `forking-a-computer`.

## Protocol model

An agent's part, 1 December 2026, on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with
`tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25.0.3). The spec and its configurations are
in `research/2026-12-01-checkpoints-durability-tla-and-audit/README.md`. No `.tla` or `.cfg` file is in
the repository. Other agents ran their own TLC trials on the same Mac throughout (load average 44 to
56), so the times below are long for their state counts.

- **The final run.** `tools/tla/tlc -workers 8 -config SiloCheckpoints.cfg SiloCheckpoints.tla`, with
  deadlock checking on, no `--allow-dead-actions`, nine invariants and two temporal properties under
  weak fairness: 11,464,743 states generated, 3,212,846 distinct, graph depth 44, no error, in
  45 min 10 s on 8 workers; the temporal properties were checked over the 28,915,614 states of their
  tableau in 3 min 34 s. Bounds: one block, one guest change, three checkpoint ids, one fault, one
  change in flight.
- **Zero dead actions.** Each of the 47 actions besides `Init` fired (TLC's `-coverage 1`, gated by
  `tools/tla/tlc`). TLC lists the hook's five actions, whose disjuncts range over the changes in flight,
  as lines of `Next`; by their positions, `HHook` fired 103,330 times, `HDrop` 51,359, `HFence` 495,041,
  `HLand` 242,125 and `HNoSpace` 4,158. `Rest` fired only into states already found.
- **A safety run with two changes.** The same spec and invariants with `MaxW = 2`, deadlock checking and
  the dead-action gate on, no temporal property: 84,525,658 states generated, 22,258,919 distinct,
  depth 48, no error, in 8 min 1 s on 8 workers.
- **A safety run with two faults.** The final run's bounds with `MaxFaults = 2` (two of power cut,
  crashes and full volume in one behavior), every invariant, deadlock checking and the dead-action gate
  on: 126,421,117 states generated, 30,965,758 distinct, depth 48, no error, in 9 min 47 s on 8 workers.
- **A wide safety run.** Two blocks, two changes, the blocks declared symmetric, every invariant,
  deadlock checking and the dead-action gate on: 212,821,491 states generated, 53,899,898 distinct,
  depth 48, no error, in 47 min 55 s on 8 workers.
- **The planted fault.** The hook's barrier was removed (`Fence = FALSE`, what `delta.rs:164,174` does).
  TLC printed a 14-state counterexample ending in a power cut: checkpoint 1's moment swaps, the guest
  writes block 1, the hook copies its old bytes into delta 1's page cache only, the write lands, the
  `F_FULLFSYNC` of `disk.raw` that commits checkpoint 1 puts the new bytes on the drive, checkpoint 2
  is taken, the power goes, and checkpoint 1 reads the new bytes (`OlderIntact`). Two more faults
  were planted: a discard that skips the hook (`DiscardSafe`, 8 states) and a merged delta renamed in
  before it is flushed (`ThinningPreservesKept`, 19 states).

**Counterexamples found while designing, and what changed:**

1. *`CheckpointsImmutable`, 7 states.* A discard passed the hook before the moment and landed after it.
   The draft counted it in the checkpoint, so the checkpoint read one way before the change landed and
   another after, and the moment's flush could come before the landing. Fix: the moment copies the block
   of the change in flight into the new delta; a checkpoint is the disk at its swap.
2. *`CrashImage`, 14 states.* The helper died between a copy and its barrier. The new helper read the
   copy back from the page cache, counted the block as copied, and let the next change land with no
   copy on the drive. Fix: a restarted helper flushes the deltas before it counts their entries (made
   general in 9).
3. *Deadlock, 15 states.* After an engine restart, the request for checkpoint 1, sent again, reached
   the helper after the save of a restore had opened delta 2, and swapped the open delta back to 1.
   Fix: a request whose delta exists never swaps again.
4. *An exception in `TRename`, 15 states.* A merge picked as its destination a failed checkpoint's empty
   file, and the clean-up of unreferenced files deleted it mid-merge. Fix: the destination is the next
   older delta of the chain (taken or link), never an orphan file.
5. *`CheckpointsImmutable`, 12 states.* A helper died after reporting "flushed" for checkpoint 1. Its
   successor found delta 1 empty and reported "failed". The engine read the dead helper's report first,
   recorded checkpoint 1 as taken, and the new helper never copied into delta 1. Fix: a report counts
   only from the helper the engine started last (Track 4's generations).
6. *`CheckpointsImmutable`, 19 states.* The same stale request reached the helper after checkpoint 1 had
   been thinned and its file unlinked; the helper created delta 1 again and swapped back to it. Fix:
   moments only move forward; a request older than the open delta is dropped.
7. *`ForkIsolation`, 20 states.* A fork of checkpoint 1 read delta 1 while it was still open. A copy
   landed in delta 1 after the fork had read it, and the fork then took a newer delta's entry, which
   holds bytes from after its clone. Fix: the helper takes the clone under its moment lock and names
   the open delta; the fork reads up to that delta and no newer.
8. *`PreRestoreSaveHolds`, 22 states.* Thinning removed the save before a restore. The plan already
   forbids it (`thinning-checkpoints`: "it never removes the save before a restore until you set it
   aside"), and the model now follows it.
9. *`CrashImage`, 23 states.* An engine crash abandoned a restore after it had copied blocks into the
   save's delta, unflushed. The computer started again and the hook counted those blocks as copied.
   Fix, replacing 2: the helper flushes the deltas before it starts the computer.
10. *`CheckpointsImmutable`, 24 states.* Thinning began on delta 2 while checkpoint 3 was still opening.
    The helper crashed, checkpoint 3 failed, and the new helper reopened delta 2, the delta being merged:
    its next copy went into a file about to be unlinked. Fix: only a delta older than the newest taken
    checkpoint is merged.
11. *Faults of the spec, not of the protocol.* A deadlock in 15 states came from modeling reports as one
    slot that a later report overwrote; reports are now messages. Two exceptions came from TLC exploring
    both sides of a disjunction inside an action (`KBegin`) and from an invariant reading the restore's
    save before any restore (`PreRestoreSaveHolds`); both were rewritten.

**Each rule, switched off on its own** (two blocks, two changes, one fault, every invariant, deadlock
checking on, `--allow-dead-actions` because a rule switched off leaves some actions nothing to do).
"States" is the length of TLC's counterexample.

| Rule switched off | What TLC printed | The case |
|---|---|---|
| `Fence`: the copy is on the drive before the change it protects | `CrashImage`, 8 states | A discard is in flight at checkpoint 1's moment. Its block is copied into delta 1's page cache only, the discard lands, and the moment's `F_FULLFSYNC` of `disk.raw` puts the zeroes on the drive first |
| `FlushAtMoment`: `disk.raw` is flushed after the moment, before the checkpoint is taken | `CrashImage`, 7 states | A discard lands just before the moment, in the page cache only; the checkpoint is taken; a power cut would give it back the block's old bytes |
| `ExclusiveCreate`: moments only move forward | `CheckpointsImmutable`, 11 states | The engine crashes after asking for checkpoint 1; restarted, it asks again; the helper truncates delta 1, losing the copy of block 2 that checkpoint 1 needs |
| `CatalogFirst`: a checkpoint is recorded as opening before its delta exists | Deadlock, 9 states; with deadlock checking off, `CheckpointsImmutable`, 16 states | The engine crashes before recording moment 2; nothing ever settles it. With the deadlock set aside: after a power cut, the clean-up deletes delta 2, which the catalog never knew, and checkpoint 1 reads a discarded block as zeroes |
| `AbandonTorn`: a moment not committed before its helper died is never taken | `CheckpointsImmutable`, 11 states | A discard lands, the moment swaps, the power goes; the new helper finishes the moment, and checkpoint 1 is taken without the discard that came before it |
| `StartFlushes`: the deltas are flushed before the computer starts | `CrashImage`, 14 states | The helper dies between a copy and its barrier; restarted, it counts the unflushed copy and lets the next change land |
| `MomentCopiesInFlight`: the moment copies the block of the change in flight | `CheckpointsImmutable`, 7 states | The case of counterexample 1 |
| `Crc`: an index entry carries its block's CRC; a torn entry is skipped | `CrashImage`, 8 states | The index entry of a copy reaches the drive before its data; a power cut would give the checkpoint garbage where the live disk still holds the right bytes |
| `NoSpaceFailsWrite`: a copy that fails fails the change | `CheckpointsImmutable`, 8 states | The volume is full when a discard needs its copy; the discard lands without one |
| `SaveBeforeSwap`: the save's copies are flushed before the swap | `CrashImage`, 16 states | A restore copies block 2's pre-restore bytes into the save's delta, in the page cache only, and swaps the restored disk in; a power cut would leave the save reading the restored bytes |
| `ForkDurableFirst`: a fork's disk is flushed before the fork is recorded | `ForkIsolation`, 6 states | A fork is recorded made, then the power goes before its disk reached the drive |
| `Pin`: a reader of the chain and a merge exclude each other | `RestoreExact`, 20 states; `ForkIsolation` alone, 20 states | Thinning drops checkpoint 1 while a restore to it has cloned and not yet read the deltas; the restored disk holds the newer bytes. The same with a fork of checkpoint 1, recorded made with the wrong bytes |
| `MergeSafe`: a merged delta is flushed before it replaces the older one | `CrashImage`, 19 states | Thinning renames the merged file over delta 1 straight after writing it; a power cut would leave checkpoint 1 without the bytes delta 1 held |
| `DiscardGuard`: a discard goes through the hook like a write | `CheckpointsImmutable`, 8 states | A discard after checkpoint 1 lands with no copy |
| One change in flight (`MaxInflight = 2`) | `CrashImage`, 10 states | Two discards of block 1 are in flight. The first copies the block, not yet fenced; the second finds the block copied, lands, and is flushed before the first copy's barrier |

**Mapping to the Zig checks.** The engine has no checkpoint store yet: `MockDriver.holds`
(`engine/src/drivers/driver.zig:236`) stands for it. Each row says where the check goes. "The store
simulator" is new: the helper's delta store run on `io.sim_sys`, as `sim/loop_sim.zig` runs the
engine's runtime, stopped at every call with each of `sim_sys.Crash` (`lose_all`, `keep_first`,
`zero_fill`, `out_of_order`). `io.sim_sys` needs three new calls for it: a barrier, a clone and a punched
hole, each with what a crash keeps.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `TypeOK` | safety | `core/invariants.zig` `checkState`: the catalog's new states (opening, link, dropping), the restore's save and marker, the fork's record and the helper's generation are classed, and fail to compile until they are |
| `CheckpointsImmutable` | safety | New law `checkpoints_read_back_as_taken` in `sim/laws.zig`, read in a world whose driver holds a simulated chain of deltas (`sim/world.zig`); and the store simulator, which reads every kept checkpoint back after every call |
| `CrashImage` | safety | The store simulator: after every call, a crash of each kind, then every kept checkpoint read back from what the crash kept |
| `PreRestoreSaveHolds` | safety | New law `restore_swaps_only_after_its_save` in `sim/laws.zig`; `sim/loop_sim.zig` crashes the engine at every call of a restore |
| `RestoreExact` | safety | New law `restored_disk_is_the_checkpoint` in `sim/laws.zig`, with the store simulator holding the restored disk |
| `NoBootOnHalfRestore` | safety | `core/moves.zig`: start refused while a restore is under way; `sim/laws.zig` `computersMoveByTheTable` covers the new cell |
| `ForkIsolation` | safety | New law `fork_holds_its_source` in `sim/laws.zig`; the store simulator crashes at every call of a fork |
| `ThinningPreservesKept` | safety | New law `thinning_keeps_the_rest` in `sim/laws.zig`; the store simulator crashes at every call of a merge |
| `DiscardSafe` | safety | The store simulator with discards among the guest's actions; `test/fuzz_test.zig` drives the hook with random write, write-zeroes and discard ranges |
| `Converges` | liveness | New liveness law `checkpoint_work_settles` in `sim/laws.zig`, with its number (`liveness-has-a-number`), checked on `settle` in `sim/world.zig` |
| `EveryOpEnds` | liveness | `sim/laws.zig` `operations_end_once_drivers_answer`, extended to moments, restores, forks and merges |
| `PowerCut` | fault | The store simulator's crash kinds; the Mac kit's forced power-off (C2) |
| `HCrash`, `HRestart` | fault | A helper process in `sim/world.zig` (Track 4's), whose restart reopens the chain and returns its verdict |
| `ECrash`, `ERestart` | fault | `sim/loop_sim.zig`, as today: a crash at every call the runtime makes, then effects sent again |
| `HNoSpace`, `HMomentNoSpace`, `RNoSpace`, `KNoSpace`, `TNoSpace` | fault | `io.sim_sys` faults failing the store's writes with "no space"; an action of `sim/actions.zig` |
| `WbLive`, `WbEnt`, `GuestFlush` | fault | `io.sim_sys`'s crash keeping any part, in any order, of what was not flushed |
| `GReq` (a write or discard of any block), stale and repeated requests | fault | Guest actions of the store simulator, enumerated by `sim/explore.zig`; repeated and reordered requests in `sim/actions.zig` |

## The spec, its configurations, and what it leaves out

The spec is `SiloCheckpoints.tla`, below, with the configuration of the final run. The switches at the
top name the protocol's rules; `TRUE` is the protocol above. To run it, copy both blocks into two files
outside the repository and run `tools/tla/tlc -config SiloCheckpoints.cfg SiloCheckpoints.tla`. The
other runs change the constants their row names. The planted fault of the handoff uses the invariant
`OlderIntact` and the action constraint `NoMomentInFlight`, so that the copy in the trace is the hook's
own. The wide run declares the blocks as model values `b1` and `b2`, with `SYMMETRY Perms`.

What the model leaves out, so that the reader knows what TLC did not check:

- One computer, two blocks, two changes, three checkpoint ids, one restore, one fork. A bug that needs
  four checkpoints, two forks or two restores is outside what TLC searched.
- Blocks are values. Byte ranges that span blocks, unaligned writes and torn sectors are not modeled;
  `delta.rs` copies whole 4 KiB blocks around any range (section 3), and the hook sees the range before
  it lands.
- The engine–helper messages are reliable apart from loss on an engine crash and repeats after a
  restart. Track 4's model checks their loss, repetition and reordering.
- Seal, footer and compression of a delta are not modeled; with a barrier per copy, they add nothing a
  restore depends on.
- The merged file of a thinning reaches the drive only through its flush, not a part at a time. With
  `MergeSafe` the merged file is flushed before it is used, so a part on the drive is never read.
- The space a merge or a restore takes is not counted; a full volume is a fault at each step that takes
  space.
- The guest's filesystem is not modeled. A checkpoint is a set of block values, and "exact" means each
  block holds the value it held at the moment.

`Img`, `FixSnap` and `pend` serve only the first draft of the moment (`MomentCopiesInFlight = FALSE`);
`OlderIntact`, `NoMomentInFlight` and `Perms` serve only the runs that name them.

The wide run, the runs with a rule switched off and the planted faults were made before the hook's five
actions and `ERead` had disjuncts of their own in `Next`, and before the definitions only later runs
name; neither changes a behavior.

<details>
<summary><code>SiloCheckpoints.tla</code>, the spec of the final run</summary>

```tla
-------------------------- MODULE SiloCheckpoints --------------------------
(* Throwaway protocol trial for checkpoints-taken-on-their-own,              *)
(* restore-to-a-checkpoint and forking-a-computer. One computer's disk on    *)
(* APFS: the live disk (disk.raw), one delta file per checkpoint written by  *)
(* the helper's copy-before-write hook, the engine's catalog, a restore that *)
(* saves first, thinning that merges a delta into the one before it, and a   *)
(* fork. Page cache and drive are separate for every file, so a power cut    *)
(* keeps any subset of what was not flushed. Faults: power cut, helper       *)
(* crash, engine crash, a full volume at every write that takes space, and   *)
(* a hostile guest writing and discarding any block.                         *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Blocks, MaxW, MaxCk, MaxFaults, MaxInflight,
          \* Protocol rules. TRUE is the protocol handed off; FALSE gives the
          \* draft each counterexample was found on, or a planted fault.
          Fence,            \* the hook's copy is durable (barrier) before the change it protects lands
          DiscardGuard,     \* a discard goes through the hook like a write
          CatalogFirst,     \* the catalog records a checkpoint "opening" before its delta exists
          ExclusiveCreate,  \* moments only move forward: a delta is created O_EXCL, and a request
                            \* older than the open delta, or whose delta exists, never creates or swaps
          FlushAtMoment,    \* disk.raw is flushed after the moment, before the checkpoint is taken
          Crc,              \* an index entry carries its block's CRC; a torn entry is skipped
          AbandonTorn,      \* a moment its helper did not live to commit is never taken
          MergeSafe,        \* a merged delta is flushed before it replaces the older one
          Pin,              \* a reader of the chain (fork, restore) and a merge exclude each other
          SaveBeforeSwap,   \* the save's copies are durable before the restored disk is swapped in
          ForkDurableFirst, \* a fork's disk is flushed before the fork is recorded made
          NoSpaceFailsWrite, \* a copy that fails fails the guest's change; nothing marks it copied
          MomentCopiesInFlight, \* the moment copies the block of the change in flight into the new delta
          StartFlushes      \* the helper flushes the deltas before it starts the computer, so an entry
                            \* it did not fence itself (a dead helper's, a restore's) is durable before it counts

Ck == 1..MaxCk
NONE == 100          \* no entry for this block in this delta
Z == 50              \* what a discarded block reads
G == 60              \* garbage: an index entry whose data never reached the drive
Vals == (0..MaxW) \cup {Z, G}
EStates == {"no", "mem", "idx", "dur"}   \* page cache only (or data alone on the drive), index alone on the drive, both
Empty == [v |-> NONE, s |-> "no"]
EmptyDelta == [b \in Blocks |-> Empty]
NoRep == [c |-> 0, r |-> "ok", g |-> 0]
Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Max(S) == CHOOSE x \in S : \A y \in S : x >= y

VARIABLES
  lm, ld,          \* the live disk: page cache (what reads see), drive
  ent, df,         \* deltas: entry per checkpoint and block; the file exists (create and unlink flush the folder)
  gen,             \* the generation of the helper the engine started last (Track 4's lease)
  hup, run, open, inf, mf, reps, req, verdict,  \* the helper: up, its VM running, open delta, changes in flight,
                                                \* moment to flush, reports on their way, requests, verdict after a restart
  wn,              \* guest changes made so far
  eup, nid, cat, easked,                        \* the engine: up, next id (durable), catalog (durable), awaited moment
  snap, sset, pend,                             \* ghosts: each checkpoint's disk at its moment
  rs, rp, nb, nbx, lgen, rimg,                  \* restore: record (durable), progress, new disk, swap marker, ghost
  fk, fstep, fimg, fx, fdur, fsnap, fdone, fnext, flast, \* fork: record (durable), progress, its disk, ghost
  tst, tj, tmp, tx,                             \* thinning: progress, checkpoint dropped, merged file
  lock, faults

dsk == <<lm, ld, ent, df>>
hlp == <<hup, run, open, inf, mf, reps, req, verdict>>
eng == <<eup, nid, cat, easked>>
gho == <<snap, sset, pend>>
rst == <<rs, rp, nb, nbx, lgen, rimg>>
frk == <<fk, fstep, fimg, fx, fdur, fsnap, fdone, fnext, flast>>
thn == <<tst, tj, tmp, tx>>
vars == <<gen, dsk, hlp, wn, eng, gho, rst, frk, thn, lock, faults>>

-----------------------------------------------------------------------------
(* Reading a checkpoint back: the live disk with the deltas c, c+1, ... laid *)
(* over it, the oldest entry winning for each block.                         *)
Durable(e) == CASE e.s = "dur" -> e
                [] e.s = "idx" -> IF Crc THEN Empty ELSE [v |-> G, s |-> "dur"]
                [] OTHER -> Empty
Cut(D) == [c \in Ck |-> [b \in Blocks |-> Durable(D[c][b])]]
Recon(c, E, L) == [b \in Blocks |->
    LET ds == {d \in c..MaxCk : df[d] /\ E[d][b].v # NONE}
    IN IF ds = {} THEN L[b] ELSE E[Min(ds)][b].v]
ReconMem(c) == Recon(c, ent, lm)          \* what a restore reads now
ReconDur(c) == Recon(c, Cut(ent), ld)     \* what a power cut now would leave

IsEmpty(c) == \A b \in Blocks : ent[c][b].v = NONE
NeedCopy(w) == open # 0 /\ ent[open][w.b].v = NONE
Hooked == {w \in inf : w.ph \in {"copied", "fenced"}}
\* A change the hook has seen before the swap belongs to the moment.
Img == [b \in Blocks |-> IF \E w \in Hooked : w.b = b
                           THEN (CHOOSE w \in Hooked : w.b = b).v ELSE lm[b]]
\* A change seen before the moment that never lands leaves the block as it was.
FixSnap == [c \in Ck |-> [b \in Blocks |->
    IF \E p \in pend : p.c = c /\ p.b = b
      THEN (CHOOSE p \in pend : p.c = c /\ p.b = b).old ELSE snap[c][b]]]
Set(w, f) == (inf \ {w}) \cup {f}
LockFree == ~Pin \/ lock = "free"
Opening == {c \in Ck : cat[c] = "opening"}
NoOpening == Opening = {}
Older(j) == {c \in 1..(j - 1) : df[c] /\ cat[c] \in {"taken", "link"}}   \* the chain, never an orphan file
\* The deltas a restarted helper may copy into.
Cand == {c \in Ck : df[c] /\ cat[c] \in {"taken", "link", "dropping"}}
        \cup {c \in Opening : df[c] /\ (~AbandonTorn \/ ~IsEmpty(c))}
Lost(x) == IF x = "idle" THEN "idle" ELSE "lost"

-----------------------------------------------------------------------------
Init ==
  /\ lm = [b \in Blocks |-> 0] /\ ld = [b \in Blocks |-> 0]
  /\ ent = [c \in Ck |-> EmptyDelta] /\ df = [c \in Ck |-> FALSE]
  /\ hup = TRUE /\ run = TRUE /\ open = 0 /\ inf = {} /\ mf = 0 /\ reps = {} /\ gen = 0
  /\ req = {} /\ verdict = NoRep
  /\ wn = 0
  /\ eup = TRUE /\ nid = 1 /\ cat = [c \in Ck |-> "none"] /\ easked = 0
  /\ snap = [c \in Ck |-> [b \in Blocks |-> 0]] /\ sset = [c \in Ck |-> FALSE] /\ pend = {}
  /\ rs = [st |-> "none", to |-> 0, sv |-> 0] /\ rp = "idle"
  /\ nb = [b \in Blocks |-> 0] /\ nbx = FALSE /\ lgen = 0 /\ rimg = [b \in Blocks |-> 0]
  /\ fk = [st |-> "none", src |-> 0] /\ fstep = "idle" /\ fimg = [b \in Blocks |-> 0]
  /\ fx = FALSE /\ fdur = FALSE /\ fsnap = [b \in Blocks |-> 0]
  /\ fdone = [b \in Blocks |-> FALSE] /\ fnext = 0 /\ flast = 0
  /\ tst = "idle" /\ tj = 0 /\ tmp = EmptyDelta /\ tx = FALSE
  /\ lock = "free" /\ faults = 0

-----------------------------------------------------------------------------
(* The guest: root inside, hostile. It writes or discards any block, the same *)
(* one again and again if it likes.                                           *)
GReq(b, k) ==
  /\ run /\ wn < MaxW /\ Cardinality(inf) < MaxInflight
  /\ wn' = wn + 1
  /\ inf' = inf \cup {[id |-> wn + 1, b |-> b, k |-> k,
                       v |-> IF k = "w" THEN wn + 1 ELSE Z, ph |-> "req", d |-> 0]}
  /\ UNCHANGED <<gen, dsk, hup, run, open, mf, reps, req, verdict, eng, gho, rst, frk, thn, lock, faults>>

GuestFlush ==   \* a guest flush: F_FULLFSYNC of disk.raw alone (SyncMode::Full)
  /\ run /\ ld # lm
  /\ ld' = lm
  /\ UNCHANGED <<gen, lm, ent, df, hlp, wn, eng, gho, rst, frk, thn, lock, faults>>

Start ==        \* the helper flushes the deltas, then starts the computer
  /\ hup /\ ~run /\ rs.st # "begun"
  /\ run' = TRUE
  /\ ent' = IF StartFlushes
             THEN [c \in Ck |-> [b \in Blocks |->
                    IF ent[c][b].v # NONE THEN [ent[c][b] EXCEPT !.s = "dur"] ELSE ent[c][b]]]
             ELSE ent
  /\ UNCHANGED <<gen, lm, ld, df, hup, open, inf, mf, reps, req, verdict, wn, eng, gho, rst, frk, thn, lock, faults>>

Stop ==
  /\ run /\ inf = {}
  /\ run' = FALSE
  /\ UNCHANGED <<gen, dsk, hup, open, inf, mf, reps, req, verdict, wn, eng, gho, rst, frk, thn, lock, faults>>

(* The hook, on libkrun's one block thread, before each change lands. *)
HHook(w) ==
  /\ hup /\ w \in inf /\ w.ph = "req"
  /\ IF w.k = "d" /\ ~DiscardGuard
       THEN /\ inf' = Set(w, [w EXCEPT !.ph = "fenced"]) /\ UNCHANGED ent
       ELSE IF NeedCopy(w)
         THEN /\ ent' = [ent EXCEPT ![open][w.b] = [v |-> lm[w.b], s |-> "mem"]]
              /\ inf' = Set(w, [w EXCEPT !.ph = "copied", !.d = open])
         ELSE /\ inf' = Set(w, [w EXCEPT !.ph = "fenced"]) /\ UNCHANGED ent
  /\ UNCHANGED <<gen, lm, ld, df, hup, run, open, mf, reps, req, verdict, wn, eng, gho, rst, frk, thn, lock, faults>>

HDrop(w) ==     \* the hook drops a discard of a block the open delta still needs (libkrun patch 0008)
  /\ hup /\ w \in inf /\ w.ph = "req" /\ w.k = "d" /\ NeedCopy(w)
  /\ inf' = inf \ {w}
  /\ UNCHANGED <<gen, dsk, hup, run, open, mf, reps, req, verdict, wn, eng, gho, rst, frk, thn, lock, faults>>

HFence(w) ==    \* F_BARRIERFSYNC of the delta: its copy is on the drive before anything sent after
  /\ hup /\ w \in inf /\ w.ph = "copied"
  /\ ent' = IF Fence /\ ent[w.d][w.b].v # NONE
              THEN [ent EXCEPT ![w.d][w.b].s = "dur"] ELSE ent
  /\ inf' = Set(w, [w EXCEPT !.ph = "fenced"])
  /\ UNCHANGED <<gen, lm, ld, df, hup, run, open, mf, reps, req, verdict, wn, eng, gho, rst, frk, thn, lock, faults>>

HLand(w) ==     \* libkrun's pwrite (or F_PUNCHHOLE) of the change, into the page cache
  /\ hup /\ w \in inf /\ w.ph = "fenced"
  /\ lm' = [lm EXCEPT ![w.b] = w.v]
  /\ inf' = inf \ {w}
  /\ pend' = {p \in pend : p.id # w.id}
  /\ UNCHANGED <<gen, ld, ent, df, hup, run, open, mf, reps, req, verdict, wn, eng, snap, sset, rst, frk, thn, lock, faults>>

HNoSpace(w) ==  \* fault: the copy finds the volume full
  /\ hup /\ w \in inf /\ w.ph = "req" /\ NeedCopy(w) /\ (w.k = "w" \/ DiscardGuard)
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ inf' = IF NoSpaceFailsWrite THEN inf \ {w} ELSE Set(w, [w EXCEPT !.ph = "fenced"])
  /\ UNCHANGED <<gen, dsk, hup, run, open, mf, reps, req, verdict, wn, eng, gho, rst, frk, thn, lock>>

(* The page cache reaches the drive on its own, a block or an entry at a time. *)
WbLive(b) ==
  /\ lm[b] # ld[b]
  /\ ld' = [ld EXCEPT ![b] = lm[b]]
  /\ UNCHANGED <<gen, lm, ent, df, hlp, wn, eng, gho, rst, frk, thn, lock, faults>>

\* An entry's data reaching the drive alone reads after a cut as no entry at all, as in
\* "mem"; so the drive gets the index first ("idx"), or the whole entry ("dur").
NextS(s, part) == CASE s = "mem" /\ part = "idx" -> "idx"
                    [] s = "mem" /\ part = "dat" -> "dur"
                    [] s = "idx" /\ part = "dat" -> "dur"
                    [] OTHER -> s
WbEnt(c, b, part) ==
  /\ ent[c][b].v # NONE /\ NextS(ent[c][b].s, part) # ent[c][b].s
  /\ ent' = [ent EXCEPT ![c][b].s = NextS(@, part)]
  /\ UNCHANGED <<gen, lm, ld, df, hlp, wn, eng, gho, rst, frk, thn, lock, faults>>

-----------------------------------------------------------------------------
(* A checkpoint's moment. *)
MAsk ==         \* the engine asks for a checkpoint: an interval, or a moment it sees
  /\ eup /\ nid <= MaxCk /\ NoOpening /\ easked = 0 /\ rs.st # "begun"
  /\ nid' = nid + 1 /\ easked' = nid /\ req' = req \cup {nid}
  /\ cat' = IF CatalogFirst THEN [cat EXCEPT ![nid] = "opening"] ELSE cat
  /\ UNCHANGED <<gen, dsk, hup, run, open, inf, mf, reps, verdict, wn, eup, gho, rst, frk, thn, lock, faults>>

HMoment(c) ==   \* the helper creates delta c (flushing the folder) and swaps the open delta to it
  /\ hup /\ c \in req /\ req' = req \ {c}
  /\ IF verdict.c = c
       THEN /\ reps' = reps \cup {verdict}
            /\ UNCHANGED <<ent, df, open, mf, gho>>
     ELSE IF ExclusiveCreate /\ c < open
       THEN UNCHANGED <<ent, df, open, mf, reps, gho>>       \* older than the open delta: dropped
     ELSE IF ExclusiveCreate /\ df[c]
       THEN \* its delta exists: never created or swapped again
            IF open = c
              THEN /\ mf' = IF FlushAtMoment THEN c ELSE mf    \* answered as before
                   /\ reps' = IF FlushAtMoment THEN reps ELSE reps \cup {[c |-> c, r |-> "ok", g |-> gen]}
                   /\ UNCHANGED <<ent, df, open, gho>>
              ELSE UNCHANGED <<ent, df, open, mf, reps, gho>>    \* superseded: dropped
     ELSE /\ df' = [df EXCEPT ![c] = TRUE]
          /\ LET e1 == IF ExclusiveCreate THEN ent ELSE [ent EXCEPT ![c] = EmptyDelta]
             IN ent' = IF MomentCopiesInFlight
                         THEN [e1 EXCEPT ![c] = [b \in Blocks |->
                                 IF (\E w \in Hooked : w.b = b) /\ e1[c][b].v = NONE
                                   THEN [v |-> lm[b], s |-> IF Fence THEN "dur" ELSE "mem"]
                                   ELSE e1[c][b]]]
                         ELSE e1
          /\ open' = c
          /\ IF sset[c]
               THEN UNCHANGED gho
               ELSE IF MomentCopiesInFlight
                 THEN /\ snap' = [snap EXCEPT ![c] = lm]
                      /\ sset' = [sset EXCEPT ![c] = TRUE]
                      /\ UNCHANGED pend
                 ELSE /\ snap' = [snap EXCEPT ![c] = Img]
                      /\ sset' = [sset EXCEPT ![c] = TRUE]
                      /\ pend' = pend \cup {[c |-> c, b |-> w.b, id |-> w.id, old |-> lm[w.b]] : w \in Hooked}
          /\ mf' = IF FlushAtMoment THEN c ELSE mf
          /\ reps' = IF FlushAtMoment THEN reps ELSE reps \cup {[c |-> c, r |-> "ok", g |-> gen]}
  /\ UNCHANGED <<gen, lm, ld, hup, run, inf, verdict, wn, eng, rst, frk, thn, lock, faults>>

HMomentNoSpace(c) ==  \* fault: the delta is created but reserving its space fails
  /\ hup /\ c \in req /\ ~df[c] /\ verdict.c # c
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ req' = req \ {c} /\ df' = [df EXCEPT ![c] = TRUE]
  /\ reps' = reps \cup {[c |-> c, r |-> "fail", g |-> gen]}
  /\ UNCHANGED <<gen, lm, ld, ent, hup, run, open, inf, mf, verdict, wn, eng, gho, rst, frk, thn, lock>>

HFlush ==       \* F_FULLFSYNC of disk.raw after the moment, then the helper reports it
  /\ hup /\ mf # 0
  /\ ld' = lm
  /\ reps' = reps \cup {[c |-> mf, r |-> "ok", g |-> gen]} /\ mf' = 0
  /\ UNCHANGED <<gen, lm, ent, df, hup, run, open, inf, req, verdict, wn, eng, gho, rst, frk, thn, lock, faults>>

EReport(r) ==   \* the engine reads a report; it records it if it awaits it
  /\ eup /\ r \in reps
  /\ reps' = reps \ {r}
  /\ IF r.c = easked /\ r.g = gen      \* a report of a replaced helper is ignored
       THEN /\ cat' = [cat EXCEPT ![r.c] =
                         CASE r.r = "ok" -> "taken"
                           [] r.r = "link" -> "link"
                           [] OTHER -> IF CatalogFirst THEN "failed" ELSE "none"]
            /\ easked' = 0
       ELSE UNCHANGED <<cat, easked>>
  /\ UNCHANGED <<gen, dsk, hup, run, open, inf, mf, req, verdict, wn, eup, nid, gho, rst, frk, thn, lock, faults>>

ERead == \E r \in reps : EReport(r)

-----------------------------------------------------------------------------
(* Crashes and restarts. *)
HCrash ==       \* the helper dies; the page cache stays
  /\ hup /\ faults < MaxFaults /\ faults' = faults + 1
  /\ hup' = FALSE /\ run' = FALSE /\ open' = 0 /\ inf' = {} /\ mf' = 0
  /\ req' = {} /\ verdict' = NoRep
  /\ snap' = FixSnap /\ pend' = {}
  /\ UNCHANGED <<gen, dsk, reps, wn, eng, sset, rst, frk, thn, lock>>

HRestart ==     \* the engine starts a new helper; it reopens the chain
  /\ eup /\ ~hup
  /\ hup' = TRUE /\ gen' = gen + 1
  /\ open' = IF Cand = {} THEN 0 ELSE Max(Cand)
  /\ LET oc == IF NoOpening THEN 0 ELSE Max(Opening)
         torn == oc # 0 /\ df[oc] /\ ~IsEmpty(oc)
     IN IF oc = 0
          THEN /\ verdict' = NoRep /\ mf' = 0 /\ UNCHANGED <<reps, snap, sset>>
        ELSE IF AbandonTorn
          THEN \* a moment not committed before its helper died is never taken
               /\ verdict' = [c |-> oc, r |-> IF torn THEN "link" ELSE "fail", g |-> gen + 1]
               /\ reps' = reps \cup {verdict'}
               /\ mf' = 0 /\ UNCHANGED <<snap, sset>>
          ELSE \* first draft: the new helper finishes the moment
               /\ verdict' = NoRep /\ UNCHANGED reps
               /\ mf' = IF df[oc] THEN oc ELSE 0
               /\ IF df[oc] /\ ~sset[oc]
                    THEN /\ snap' = [snap EXCEPT ![oc] = lm] /\ sset' = [sset EXCEPT ![oc] = TRUE]
                    ELSE UNCHANGED <<snap, sset>>
  /\ UNCHANGED <<dsk, run, inf, req, wn, eng, pend, rst, frk, thn, lock, faults>>

ECrash ==       \* the engine dies; its memory goes, its catalog stays
  /\ eup /\ faults < MaxFaults /\ faults' = faults + 1
  /\ eup' = FALSE /\ easked' = 0 /\ reps' = {}
  /\ rp' = Lost(rp) /\ fstep' = Lost(fstep) /\ tst' = Lost(tst) /\ tj' = 0 /\ lock' = "free"
  /\ UNCHANGED <<gen, dsk, hup, run, open, inf, mf, req, verdict, wn, nid, cat, gho, rs, nb, nbx, lgen, rimg, fk, fimg, fx, fdur, fsnap, fdone, fnext, flast, tmp, tx>>

ERestart ==     \* effects still under way are sent again
  /\ ~eup /\ eup' = TRUE
  /\ easked' = IF NoOpening THEN 0 ELSE Max(Opening)
  /\ req' = IF hup THEN req \cup Opening ELSE req
  /\ UNCHANGED <<gen, dsk, hup, run, open, inf, mf, reps, verdict, wn, nid, cat, gho, rst, frk, thn, lock, faults>>

PowerCut ==     \* every process ends; whatever only the page cache held is gone
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ lm' = ld /\ ent' = Cut(ent)
  /\ hup' = FALSE /\ run' = FALSE /\ open' = 0 /\ inf' = {} /\ mf' = 0 /\ reps' = {}
  /\ req' = {} /\ verdict' = NoRep
  /\ eup' = FALSE /\ easked' = 0
  /\ snap' = FixSnap /\ pend' = {}
  /\ rp' = Lost(rp)
  /\ fstep' = Lost(fstep) /\ fimg' = IF fdur THEN fimg ELSE [b \in Blocks |-> G]
  /\ tst' = Lost(tst) /\ tj' = 0 /\ tmp' = [b \in Blocks |-> Durable(tmp[b])]
  /\ lock' = "free"
  /\ UNCHANGED <<gen, ld, df, wn, nid, cat, sset, rs, nb, nbx, lgen, rimg, fk, fx, fdur, fsnap, fdone, fnext, flast, tx>>

-----------------------------------------------------------------------------
(* Restore: stop, save first, build the restored disk beside the live one, *)
(* swap it in. The save is a moment like any other; the blocks the restore *)
(* changes are copied into its delta first.                                *)
RBegin(k) ==
  /\ eup /\ ~run /\ inf = {} /\ rs.st = "none" /\ cat[k] = "taken"
  /\ nid <= MaxCk /\ NoOpening /\ easked = 0 /\ LockFree
  /\ rs' = [st |-> "begun", to |-> k, sv |-> nid]
  /\ nid' = nid + 1 /\ easked' = nid /\ req' = req \cup {nid}
  /\ cat' = IF CatalogFirst THEN [cat EXCEPT ![nid] = "opening"] ELSE cat
  /\ rp' = "save" /\ lock' = IF Pin THEN "restore" ELSE lock
  /\ UNCHANGED <<gen, dsk, hup, run, open, inf, mf, reps, verdict, wn, eup, gho, nb, nbx, lgen, rimg, frk, thn, faults>>

RSaveFailed ==  \* the save could not be taken: the restore does not happen
  /\ eup /\ rp = "save" /\ cat[rs.sv] \in {"failed", "link"}
  /\ rs' = [rs EXCEPT !.st = "failed"] /\ rp' = "idle"
  /\ lock' = IF Pin THEN "free" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, nb, nbx, lgen, rimg, frk, thn, faults>>

RClone ==       \* clonefile(disk.raw, disk.new)
  /\ eup /\ rp = "save" /\ cat[rs.sv] = "taken"
  /\ nb' = lm /\ nbx' = TRUE /\ rp' = "cloned"
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rs, lgen, rimg, frk, thn, lock, faults>>

RNoSpace ==     \* fault: the clone or the apply finds the volume full; disk.new is deleted
  /\ eup /\ ((rp = "save" /\ cat[rs.sv] = "taken") \/ rp = "cloned")
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ rs' = [rs EXCEPT !.st = "failed"] /\ rp' = "idle" /\ nbx' = FALSE
  /\ lock' = IF Pin THEN "free" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, nb, lgen, rimg, frk, thn>>

RApply ==       \* lay the checkpoint over disk.new; copy each block it changes into the save's delta first
  /\ eup /\ rp = "cloned"
  /\ LET t == ReconMem(rs.to) IN
       /\ nb' = t
       /\ ent' = [ent EXCEPT ![rs.sv] = [b \in Blocks |->
                    IF t[b] # lm[b] /\ ent[rs.sv][b].v = NONE
                      THEN [v |-> lm[b], s |-> "mem"] ELSE ent[rs.sv][b]]]
  /\ rp' = "applied"
  /\ UNCHANGED <<gen, lm, ld, df, hlp, wn, eng, gho, rs, nbx, lgen, rimg, frk, thn, lock, faults>>

RSync ==        \* F_FULLFSYNC of the save's delta and of disk.new
  /\ eup /\ rp = "applied" /\ SaveBeforeSwap
  /\ ent' = [ent EXCEPT ![rs.sv] = [b \in Blocks |->
               IF ent[rs.sv][b].v # NONE THEN [ent[rs.sv][b] EXCEPT !.s = "dur"] ELSE ent[rs.sv][b]]]
  /\ rp' = "synced"
  /\ UNCHANGED <<gen, lm, ld, df, hlp, wn, eng, gho, rs, nb, nbx, lgen, rimg, frk, thn, lock, faults>>

RSwap ==        \* rename disk.new over disk.raw with its restore marker, flush the folder: one atomic step
  /\ eup /\ rp = IF SaveBeforeSwap THEN "synced" ELSE "applied"
  /\ lm' = nb /\ ld' = nb
  /\ lgen' = 1 /\ rimg' = nb /\ nbx' = FALSE /\ rp' = "swapped"
  /\ UNCHANGED <<gen, ent, df, hlp, wn, eng, gho, rs, nb, frk, thn, lock, faults>>

RDone ==
  /\ eup /\ rp = "swapped"
  /\ rs' = [rs EXCEPT !.st = "done"] /\ rp' = "idle"
  /\ lock' = IF Pin THEN "free" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, nb, nbx, lgen, rimg, frk, thn, faults>>

RRecover ==     \* after a crash: the marker says whether the swap happened
  /\ eup /\ rs.st = "begun" /\ rp = "lost"
  /\ rs' = [rs EXCEPT !.st = IF lgen = 1 THEN "done" ELSE "failed"]
  /\ nbx' = FALSE /\ rp' = "idle"
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, nb, lgen, rimg, frk, thn, lock, faults>>

-----------------------------------------------------------------------------
(* Fork: a clone of the live disk, or a clone with a checkpoint laid over it. *)
KBegin(k) ==
  /\ eup /\ fk.st = "none" /\ (IF k = 0 THEN TRUE ELSE cat[k] = "taken") /\ LockFree
  /\ fk' = [st |-> "making", src |-> k] /\ fstep' = "begun"
  /\ lock' = IF Pin THEN "fork" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, fimg, fx, fdur, fsnap, fdone, fnext, flast, thn, faults>>

KClone ==       \* the helper clones disk.raw under its moment lock and names the open delta
  /\ eup /\ hup /\ fstep = "begun"
  /\ fimg' = lm /\ fx' = TRUE /\ fdur' = FALSE /\ flast' = open
  /\ fsnap' = IF fk.src = 0 THEN lm ELSE snap[fk.src]
  /\ fdone' = [b \in Blocks |-> FALSE] /\ fnext' = fk.src
  /\ fstep' = IF fk.src = 0 THEN "applied" ELSE "applying"
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, fk, thn, lock, faults>>

KApply ==       \* one delta at a time, oldest first, up to the one open at the clone
  /\ eup /\ fstep = "applying"
  /\ fimg' = [b \in Blocks |-> IF ~fdone[b] /\ df[fnext] /\ ent[fnext][b].v # NONE
                                 THEN ent[fnext][b].v ELSE fimg[b]]
  /\ fdone' = [b \in Blocks |-> fdone[b] \/ (df[fnext] /\ ent[fnext][b].v # NONE)]
  /\ fnext' = fnext + 1
  /\ fstep' = IF fnext >= flast THEN "applied" ELSE "applying"
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, fk, fx, fdur, fsnap, flast, thn, lock, faults>>

KSync ==        \* F_FULLFSYNC of the fork's disk and its folder
  /\ eup /\ fstep = "applied"
  /\ fdur' = TRUE /\ fstep' = "synced"
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, fk, fimg, fx, fsnap, fdone, fnext, flast, thn, lock, faults>>

KMade ==
  /\ eup /\ fstep \in (IF ForkDurableFirst THEN {"synced"} ELSE {"applied", "synced"})
  /\ fk' = [fk EXCEPT !.st = "made"] /\ fstep' = "idle"
  /\ lock' = IF Pin THEN "free" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, fimg, fx, fdur, fsnap, fdone, fnext, flast, thn, faults>>

KNoSpace ==     \* fault: the clone finds the volume full
  /\ eup /\ fstep = "begun" /\ faults < MaxFaults /\ faults' = faults + 1
  /\ fk' = [fk EXCEPT !.st = "failed"] /\ fstep' = "idle"
  /\ lock' = IF Pin THEN "free" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, fimg, fx, fdur, fsnap, fdone, fnext, flast, thn>>

KRecover ==     \* after a crash: a fork not recorded made is deleted
  /\ eup /\ fk.st = "making" /\ fstep = "lost"
  /\ fk' = [fk EXCEPT !.st = "failed"] /\ fx' = FALSE /\ fstep' = "idle"
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, fimg, fdur, fsnap, fdone, fnext, flast, thn, lock, faults>>

-----------------------------------------------------------------------------
(* Thinning: drop checkpoint j by merging its delta into the one before.   *)
(* The oldest goes whole. Only a sealed delta is merged.                  *)
\* Older than the newest taken checkpoint, so no restarted helper reopens it, and no
\* copy into it is still waiting for its barrier.
Sealed(j) == (\E t \in Ck : cat[t] = "taken" /\ t > j) /\ ~\E w \in inf : w.ph = "copied" /\ w.d = j

TBegin(j) ==
  /\ eup /\ cat[j] = "taken" /\ df[j] /\ Sealed(j) /\ tst = "idle" /\ LockFree
  /\ j # rs.sv                 \* the save before a restore is kept until you set it aside
  /\ \A c \in Ck : cat[c] # "dropping"
  /\ cat' = [cat EXCEPT ![j] = "dropping"] /\ tj' = j /\ tst' = "begun"
  /\ lock' = IF Pin THEN "thin" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eup, nid, easked, gho, rst, frk, tmp, tx, faults>>

TBuild ==       \* write the merged file: the older delta's entries win
  /\ eup /\ tst = "begun"
  /\ IF Older(tj) = {}
       THEN /\ tst' = "renamed" /\ UNCHANGED <<tmp, tx>>
       ELSE LET o == Max(Older(tj)) IN
            /\ tmp' = [b \in Blocks |->
                 IF ent[o][b].v # NONE THEN [v |-> ent[o][b].v, s |-> "mem"]
                 ELSE IF ent[tj][b].v # NONE THEN [v |-> ent[tj][b].v, s |-> "mem"]
                 ELSE Empty]
            /\ tx' = TRUE /\ tst' = "built"
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, frk, tj, lock, faults>>

TSync ==        \* F_FULLFSYNC of the merged file
  /\ eup /\ tst = "built"
  /\ tmp' = [b \in Blocks |-> IF tmp[b].v # NONE THEN [tmp[b] EXCEPT !.s = "dur"] ELSE tmp[b]]
  /\ tst' = "synced"
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, frk, tj, tx, lock, faults>>

TRename ==      \* rename it over the older delta and flush the folder
  /\ eup /\ tst \in (IF MergeSafe THEN {"synced"} ELSE {"built", "synced"})
  /\ ent' = [ent EXCEPT ![Max(Older(tj))] = tmp]
  /\ tx' = FALSE /\ tst' = "renamed"
  /\ UNCHANGED <<gen, lm, ld, df, hlp, wn, eng, gho, rst, frk, tj, tmp, lock, faults>>

TUnlink ==      \* unlink delta j and flush the folder; the catalog says it is gone
  /\ eup /\ tst = "renamed"
  /\ df' = [df EXCEPT ![tj] = FALSE] /\ ent' = [ent EXCEPT ![tj] = EmptyDelta]
  /\ cat' = [cat EXCEPT ![tj] = "gone"]
  /\ tst' = "idle" /\ tj' = 0
  /\ lock' = IF Pin THEN "free" ELSE lock
  /\ UNCHANGED <<gen, lm, ld, hlp, wn, eup, nid, easked, gho, rst, frk, tmp, tx, faults>>

TNoSpace ==     \* fault: the merged file finds the volume full; the checkpoint stays
  /\ eup /\ tst = "begun" /\ faults < MaxFaults /\ faults' = faults + 1
  /\ cat' = [cat EXCEPT ![tj] = "taken"] /\ tst' = "idle" /\ tj' = 0
  /\ lock' = IF Pin THEN "free" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eup, nid, easked, gho, rst, frk, tmp, tx>>

TRecover(j) ==  \* after a crash: a drop the catalog holds is done again from the start
  /\ eup /\ cat[j] = "dropping" /\ tst = "lost" /\ LockFree
  /\ tj' = j /\ tst' = "begun" /\ lock' = IF Pin THEN "thin" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, frk, tmp, tx, faults>>

-----------------------------------------------------------------------------
(* Files nothing refers to. *)
GcDelta(c) ==
  /\ eup /\ hup /\ df[c] /\ cat[c] \in {"none", "failed"}
  /\ c # open /\ c # easked /\ c \notin req
  /\ df' = [df EXCEPT ![c] = FALSE] /\ ent' = [ent EXCEPT ![c] = EmptyDelta]
  /\ UNCHANGED <<gen, lm, ld, hlp, wn, eng, gho, rst, frk, thn, lock, faults>>

GcTmp ==
  /\ eup /\ tx /\ tst \in {"idle", "lost"}
  /\ tx' = FALSE
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, frk, tst, tj, tmp, lock, faults>>

Quiet ==
  /\ eup /\ hup /\ reps = {} /\ inf = {} /\ req = {}
  /\ \A c \in Ck : cat[c] \notin {"opening", "dropping"} /\ (df[c] => cat[c] \notin {"none", "failed"})
  /\ rs.st # "begun" /\ fk.st # "making" /\ lock = "free" /\ ~tx /\ ~nbx
  /\ rp = "idle" /\ fstep = "idle" /\ tst = "idle"

Rest == Quiet /\ UNCHANGED vars

-----------------------------------------------------------------------------
Next ==
  \/ \E b \in Blocks, k \in {"w", "d"} : GReq(b, k)
  \/ GuestFlush \/ Start \/ Stop
  \/ \E w \in inf : HHook(w)
  \/ \E w \in inf : HDrop(w)
  \/ \E w \in inf : HFence(w)
  \/ \E w \in inf : HLand(w)
  \/ \E w \in inf : HNoSpace(w)
  \/ \E b \in Blocks : WbLive(b)
  \/ \E c \in Ck, b \in Blocks, p \in {"idx", "dat"} : WbEnt(c, b, p)
  \/ MAsk \/ \E c \in Ck : HMoment(c) \/ HMomentNoSpace(c)
  \/ HFlush \/ ERead
  \/ HCrash \/ HRestart \/ ECrash \/ ERestart \/ PowerCut
  \/ \E k \in Ck : RBegin(k)
  \/ RSaveFailed \/ RClone \/ RNoSpace \/ RApply \/ RSync \/ RSwap \/ RDone \/ RRecover
  \/ \E k \in 0..MaxCk : KBegin(k)
  \/ KClone \/ KApply \/ KSync \/ KMade \/ KNoSpace \/ KRecover
  \/ \E j \in Ck : TBegin(j) \/ TRecover(j)
  \/ TBuild \/ TSync \/ TRename \/ TUnlink \/ TNoSpace
  \/ \E c \in Ck : GcDelta(c)
  \/ GcTmp
  \/ Rest

Fairness ==
  /\ WF_vars(ERestart) /\ WF_vars(HRestart)
  /\ WF_vars(\E c \in Ck : HMoment(c)) /\ WF_vars(HFlush) /\ WF_vars(ERead)
  /\ WF_vars(\E w \in inf : HHook(w)) /\ WF_vars(\E w \in inf : HFence(w))
  /\ WF_vars(\E w \in inf : HLand(w))
  /\ WF_vars(RSaveFailed) /\ WF_vars(RClone) /\ WF_vars(RApply) /\ WF_vars(RSync)
  /\ WF_vars(RSwap) /\ WF_vars(RDone) /\ WF_vars(RRecover)
  /\ WF_vars(KClone) /\ WF_vars(KApply) /\ WF_vars(KSync) /\ WF_vars(KMade) /\ WF_vars(KRecover)
  /\ WF_vars(TBuild) /\ WF_vars(TSync) /\ WF_vars(TRename) /\ WF_vars(TUnlink)
  /\ WF_vars(\E j \in Ck : TRecover(j))
  /\ WF_vars(\E c \in Ck : GcDelta(c)) /\ WF_vars(GcTmp)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
EntryT == [v : Vals \cup {NONE}, s : EStates]
RepT == [c : 0..MaxCk, r : {"ok", "fail", "link"}, g : 0..MaxFaults]
TypeOK ==
  /\ lm \in [Blocks -> Vals] /\ ld \in [Blocks -> Vals]
  /\ ent \in [Ck -> [Blocks -> EntryT]] /\ df \in [Ck -> BOOLEAN]
  /\ hup \in BOOLEAN /\ run \in BOOLEAN /\ open \in 0..MaxCk
  /\ Cardinality(inf) <= MaxInflight
  /\ \A w \in inf : w.b \in Blocks /\ w.k \in {"w", "d"} /\ w.v \in Vals
                    /\ w.ph \in {"req", "copied", "fenced"} /\ w.d \in 0..MaxCk
  /\ gen \in 0..MaxFaults /\ mf \in 0..MaxCk /\ reps \subseteq RepT /\ verdict \in RepT /\ req \subseteq Ck /\ wn \in 0..MaxW
  /\ eup \in BOOLEAN /\ nid \in 1..(MaxCk + 1) /\ easked \in 0..MaxCk
  /\ cat \in [Ck -> {"none", "opening", "taken", "link", "dropping", "gone", "failed"}]
  /\ snap \in [Ck -> [Blocks -> Vals]] /\ sset \in [Ck -> BOOLEAN]
  /\ rs.st \in {"none", "begun", "done", "failed"}
  /\ rp \in {"idle", "save", "cloned", "applied", "synced", "swapped", "lost"}
  /\ nb \in [Blocks -> Vals] /\ nbx \in BOOLEAN /\ lgen \in 0..1
  /\ fk.st \in {"none", "making", "made", "failed"}
  /\ fstep \in {"idle", "begun", "applying", "applied", "synced", "lost"}
  /\ fimg \in [Blocks -> Vals] /\ fx \in BOOLEAN /\ fdur \in BOOLEAN
  /\ tst \in {"idle", "begun", "built", "synced", "renamed", "lost"}
  /\ tmp \in [Blocks -> EntryT] /\ tx \in BOOLEAN
  /\ lock \in {"free", "restore", "fork", "thin"} /\ faults \in 0..MaxFaults

Kept == {c \in Ck : cat[c] \in {"taken", "dropping"}}

\* Every kept checkpoint reads back exactly as its moment, now ...
CheckpointsImmutable == \A c \in Kept : ReconMem(c) = snap[c]
\* ... and after a power cut that would happen now.
CrashImage == \A c \in Kept : ReconDur(c) = snap[c]

\* The restored disk replaces the live one only once the save is taken and
\* reads back as the disk before the restore; until then the disk is as saved.
PreRestoreSaveHolds == rs.st # "none" =>
  /\ lgen = 1 => /\ cat[rs.sv] \in {"taken", "dropping"}
                 /\ ReconMem(rs.sv) = snap[rs.sv] /\ ReconDur(rs.sv) = snap[rs.sv]
  /\ (rs.st = "begun" /\ lgen = 0 /\ cat[rs.sv] = "taken") => lm = snap[rs.sv] /\ ld = snap[rs.sv]
RestoreExact == lgen = 1 => rimg = snap[rs.to]
NoBootOnHalfRestore == run => rs.st # "begun"

\* A fork recorded made holds exactly the disk it was made from, on the drive.
ForkIsolation == fk.st = "made" => fx /\ fimg = fsnap

\* Kept checkpoints survive a drop of another, at every step of the merge.
ThinningPreservesKept ==
  (\E j \in Ck : cat[j] \in {"dropping", "gone"}) =>
     \A c \in Kept : ReconMem(c) = snap[c] /\ ReconDur(c) = snap[c]

\* A discarded block reads as zeroes only once a delta that needs its old bytes holds them.
DiscardSafe == \A c \in Kept, b \in Blocks :
  /\ (lm[b] = Z /\ snap[c][b] # Z) => \E d \in c..MaxCk : df[d] /\ ent[d][b].v # NONE
  /\ (ld[b] = Z /\ snap[c][b] # Z) => \E d \in c..MaxCk : df[d] /\ Durable(ent[d][b]).v # NONE

\* For showing one trace only (planted fault 1): the older of two checkpoints, and
\* no moment while a change is in flight, so the copy is the hook's own.
OlderIntact == (cat[1] = "taken" /\ cat[2] = "taken") => ReconMem(1) = snap[1]
NoMomentInFlight == (open' # open /\ open' # 0) => Hooked = {}

\* Blocks are interchangeable: used by the wide safety run only (TLC's symmetry is unsound
\* for liveness).
Perms == Permutations(Blocks)

\* Liveness.
Converges == <>[]Quiet
EveryOpEnds ==
  /\ \A c \in Ck : cat[c] = "opening" ~> cat[c] \in {"taken", "failed", "link"}
  /\ \A c \in Ck : cat[c] = "dropping" ~> cat[c] \in {"gone", "taken"}
  /\ rs.st = "begun" ~> rs.st \in {"done", "failed"}
  /\ fk.st = "making" ~> fk.st \in {"made", "failed"}
=============================================================================
```

</details>

<details>
<summary><code>SiloCheckpoints.cfg</code>, the configuration of the final run</summary>

```
SPECIFICATION Spec
CONSTANTS
  Blocks = {1}
  MaxW = 1
  MaxCk = 3
  MaxFaults = 1
  MaxInflight = 1
  Fence = TRUE
  DiscardGuard = TRUE
  CatalogFirst = TRUE
  ExclusiveCreate = TRUE
  FlushAtMoment = TRUE
  Crc = TRUE
  AbandonTorn = TRUE
  MergeSafe = TRUE
  Pin = TRUE
  SaveBeforeSwap = TRUE
  ForkDurableFirst = TRUE
  NoSpaceFailsWrite = TRUE
  MomentCopiesInFlight = TRUE
  StartFlushes = TRUE
INVARIANTS
  TypeOK
  CheckpointsImmutable
  CrashImage
  PreRestoreSaveHolds
  RestoreExact
  NoBootOnHalfRestore
  ForkIsolation
  ThinningPreservesKept
  DiscardSafe
PROPERTIES
  Converges
  EveryOpEnds
```

</details>

The other runs differ from it in these lines only:

| Run | Changed |
|---|---|
| Safety with two changes | `MaxW = 2`; no `PROPERTIES` |
| Two faults | `MaxFaults = 2`; no `PROPERTIES` |
| Wide safety | `Blocks = {b1, b2}` with `b1 = b1` and `b2 = b2` as model values, `MaxW = 2`, `SYMMETRY Perms`; no `PROPERTIES` |
| Each rule switched off | `Blocks = {1, 2}`, `MaxW = 2`, that rule `= FALSE` (or `MaxInflight = 2`); no `PROPERTIES`; the `Pin` rows also with `Blocks = {1}`, `MaxW = 1` |
| Planted fault of the handoff | `Blocks = {1, 2}`, `MaxW = 2`, `Fence = FALSE`; `INVARIANTS TypeOK OlderIntact`; `ACTION_CONSTRAINT NoMomentInFlight` |
| The two other planted faults | `Blocks = {1, 2}`, `MaxW = 2`, `DiscardGuard = FALSE` (`DiscardSafe`) or `MergeSafe = FALSE` (`ThinningPreservesKept`) |

## 3. Findings in the prototypes

Root inside the computer is treated as hostile. Each finding names the file and line, the case, and the
fix. "Shown" means run on this Mac; "read" means found by reading.

### 3.1 `delta.rs` and the launcher, line by line

The files are in `2026-11-30-apfs-checkpoints-durability/launcher/src/`.

| Lines | What the code does | The case | Fix |
|---|---|---|---|
| `delta.rs:41-56` | `Open::create` opens `NAME.data` and `NAME.idx` with `create(true).truncate(true)` | The engine sends an effect again after it restarts. A second `ckpt DIR NAME` truncates the open delta, through a second descriptor on the same file, while the hook keeps writing at its old offsets: the index then holds zeros, which read as entries "block 0 at offset 0" (S3, S10) | `O_EXCL`; refuse a request whose delta exists or is older than the open one; flush the folder after creating |
| `delta.rs:41-56` | No `fsync` of the folder, no space reserved | A power cut can leave the copies on the drive and the file's name not (S4); a full volume fails copies at random later | Flush the folder before the swap; reserve space for the open delta (section 5) |
| `delta.rs:49` | The bitmap of copied blocks lives in memory | Nothing rebuilds it after a restart; the prototype has no restart | Rebuild it from the index after flushing the delta, skipping entries whose CRC fails (S5) |
| `delta.rs:67-74` | `seal` flushes data then index, after the swap (`main.rs:368`), and its failure is only reported | A seal is the only flush the delta gets (Track 4's F19) | A barrier per copy (S1); the seal adds a footer: count and a hash of the index |
| `delta.rs:108` | `Delta::new` opens `disk.raw` once, read-only | A restore that swaps `disk.raw` by rename leaves this descriptor on the old file: if the helper outlives the restore, every later copy holds the old disk's bytes | A restored disk always gets a new helper, or the hook checks that its descriptor and libkrun's name the same inode |
| `delta.rs:117-136` | A discard copies only the ranges `lseek(SEEK_DATA)` reports as data | Line 126 treats any error of `lseek` as "no more data" and skips the rest of the copy; the discard then lands. Shown on this Mac: `SEEK_DATA` does see a 4 KiB write into a hole that was never flushed, so delayed allocation does not fool it (section 3.3) | Stop only on `ENXIO`; on any other error copy the whole range |
| `delta.rs:158-175` | For each block: write its data (164), mark it copied (171); then write the run's index entries (174) | A full volume fails line 164 or 174 after earlier blocks of the run were marked: those blocks are marked with no index entry. The hook fails the guest's write (225-227), the guest writes again, and the hook skips the copy (S9) | Write data and index, then mark; on an error, unmark the run and truncate both files back |
| `delta.rs:164, 174` | `write_all_at` into the page cache, no barrier | Track 4's F19, here a 14-state trace (S1) | `F_BARRIERFSYNC` before the hook returns, or one barrier for several calls whose changes wait for it |
| `delta.rs:169-170` | An entry is the block number and the data offset, nothing else | An index entry can reach the drive before its data; a torn `.idx` tail reads as zeros (S10) | A CRC32C of the block in each entry; reading skips a mismatch |
| `delta.rs:206` | The hook holds the delta's lock while it copies | A discard of a few GiB holds the moment for seconds (Track 4's F21) | As Track 4: a deadline per operation, or patch `0008` to drop such a discard |
| `delta.rs:224-228` | An error of the hook fails the guest's request (`0003`: "fails the request with an I/O error and leaves the disk unchanged") | Right, once S9 is fixed | |
| `delta.rs:272-312` | `restore`: clone `LIVE` to `OUT`, lay the deltas over it | Entries are not checked: a block number past the disk panics on `done[b / 64]` (288) or writes past the image (298); a data offset past the file stops the restore half way with `OUT` written (296); no CRC; the folder is not flushed. `sync_all` is `F_FULLFSYNC` on macOS (Rust's standard library) | Check every entry against the disk and the data file; CRC; write `OUT` as `disk.new`, flush it and the folder, swap with a marker (S8) |
| `main.rs:308-312` | `clone PATH`: `clonefile` of `disk.raw` while the computer runs, outside the delta's lock | A fork of a checkpoint built this way can read a delta newer than its clone (counterexample 7) | The helper takes the clone under its moment lock and names the open delta (S8) |
| `main.rs:333-375` | `ckpt`: create the new delta, swap it in under the lock, seal the old one, answer | `disk.raw` is never flushed at the moment (S2); the block of the change in flight is not copied (S6); a repeated `ckpt` truncates (S3) | The moment: swap, copy the block in flight, `F_FULLFSYNC` of `disk.raw`, then report |

### 3.2 The journal tap's parsers, as a hostile guest feeds them

`2026-11-29-jbd2-benchmark/observer/src/` parses ext4 and its jbd2 journal on the Mac, from bytes root
inside wrote. Track 4 (F22) noted that nothing fuzzes it. A probe in the scratch space of this session
compiled its `ext4.rs` and `jbd2.rs` unchanged and fed them crafted bytes:

| # | Crafted input | Where | What happened (debug build / release build) | Fix |
|---|---|---|---|---|
| 1 | A 64-bit superblock whose group descriptors are 100 bytes | `ext4.rs:129, 167-168` | Panic in both: "range end index 4100 out of range for slice of length 4096" | Require a power of two, as ext4 does |
| 2 | `blocks_count` and `blocks_per_group` making 4,294,967,280 groups | `ext4.rs:132, 165-176` | 2,000,000 group reads and still going when the probe stopped it; five vectors grow by one entry a group | Bound the groups by the partition's size, with checked arithmetic |
| 3 | An inode whose extent tree has 4 index entries over a chain of 3 shared blocks | `ext4.rs:381-415` | 20,001 reads of 3 blocks gave 6,779,600 extents, and would give 157,216,000 if let run | Refuse a tree block reached twice; a budget of extents; extents sorted, not overlapping, inside the disk (the 25 November rules R3 and R6) |
| 4 | Inode number 0 | `ext4.rs:201-206` | Debug: "attempt to subtract with overflow"; release: index out of bounds | Check `1 ≤ ino ≤ inodes_count` |
| 5 | An inode number past the table | `ext4.rs:205` | Panic in both: index out of bounds | Same |
| 6 | `first_data_block` past `blocks_count` | `ext4.rs:132` | Debug: "attempt to subtract with overflow"; release: refused | `checked_sub` |

Read, not run:

- `shadow.rs:91` passes the superblock's journal inode number to `inode_loc`, so cases 4 and 5 reach it
  from the first block read. A journal inode with no extents leaves `jmap` empty, and `shadow.rs:103`
  panics on `jmap[0]`.
- `jbd2.rs:72` overflows in a debug build when a position is `u32::MAX`; the journal superblock's `start`
  (`jbd2.rs:54`) is not checked against its length. A transaction whose commit block never comes is
  "missing" for ever (`jbd2.rs:157-159`), and the tap waits on it.
- `shadow.rs:222-227` lists every block of a directory's extents, so case 3 also exhausts memory there.
- `shadow.rs:765-790` (`paths`) builds every path in full. A chain of n nested directories with
  255-byte names costs about 127·n² bytes: 100,000 levels need over a terabyte.
- `facts.rs:17-26` (`show`) escapes invalid UTF-8 and nothing else, and `export` (`shadow.rs:868-905`)
  writes one tab-separated line per path. A file named `a\n12\t0\tfile\t0\t644\t/home/u/made-up` adds a
  line for a file that does not exist, and a name with a tab shifts the columns. The JSON form
  (`facts.rs:28-37`) escapes control characters; the text form must as well.
- The journal's checksums do not stand against root inside: the seed comes from the superblock's UUID,
  which root reads and writes. They catch torn blocks, not lies. The tap's facts are reports, as
  Track 4's B6 says.

The 25 November readers (`2026-11-25-main-disk-from-outside/proto/`) were fuzzed then and follow six
rules (R1 to R6 in that report): lengths checked before use, no allocation sized by the disk, extents in
order and inside the disk, a budget and depth limit on every walk. The 29 November observer, written
later, does not follow R2, R3 or R6. The rules exist; the newer code needs them, and a fuzz target of its
own with the six inputs above as seeds (test C11).

### 3.3 Measured on this Mac

A probe on the internal APFS volume, in this session's scratch space:

- A 4 KiB `pwrite` into a hole of a sparse file, not flushed: `lseek(SEEK_DATA)` from 0 returned its
  offset at once, four times in a row. So the hook's skip of holes (`delta.rs:125`) is not fooled by a
  write still in the page cache.
- `F_PUNCHHOLE` of 4 KiB at an offset 512 bytes past a 4 KiB boundary failed with `EINVAL`. The same at a
  4 KiB boundary succeeded and read back as zeros. The hook copies whole 4 KiB blocks around any range
  (`delta.rs:209-210`), so an unaligned discard is covered either way.
- After `F_FULLFSYNC`, APFS held 16 KiB for the 4 KiB write. After punching the first 4 KiB, `SEEK_DATA`
  reported the remaining 12 KiB of zeros as data: a discard there makes the hook copy three blocks of
  zeros, which `delta.rs:160-161` keeps as index entries with no data.

## 4. Tests to have before the features ship

Each line names the property of section 2 it checks. "Mac kit" means a test of `research/mac-test-kit/`;
"sim" a Zig simulator check; "fuzz" a target of `test/fuzz_test.zig` or of the helper's own fuzzing.

| # | Checks | Where | What it does | Passes when |
|---|---|---|---|---|
| C1 | every invariant | sim | The store simulator of section 2, every counterexample above replayed as a scripted history | Each fails with its rule removed and passes with it |
| C2 | `CrashImage`, `ThinningPreservesKept`, `PreRestoreSaveHolds` | Mac kit | A forced power-off (the power button held) during a guest write load, with 10 checkpoints kept, a merge and a restore under way in turn (Track 4's H8, widened) | Every kept checkpoint restored matches a paused clone of its moment, or is refused as damaged; none is wrong silently |
| C3 | the model's barrier | Mac kit | `F_BARRIERFSYNC` on file A, then writes to file B on the same volume, on an external APFS drive pulled mid-run, 1,000 rounds; `fs_usage` shows the barrier's I/O completing first | After every pull, no write to B is on the drive without the writes to A before the barrier. If it fails, the hook needs `F_FULLFSYNC` (4 ms) or batched waits |
| C4 | `StartFlushes` | Mac kit | SIGKILL the helper between a copy and its barrier (a test switch in the helper), restart it, start the computer, rewrite the block, cut the power | The checkpoint holds the old bytes |
| C5 | `ExclusiveCreate` | Mac kit | SIGKILL the engine after it asks for a checkpoint; restart it so it sends the request again; then send an old request after a newer moment | The open delta keeps every entry; the old request changes nothing |
| C6 | `NoSpaceFailsWrite`, S9 | Mac kit and sim | The computer's volume is a small APFS disk image filled to the last block; the guest writes; space is freed; the guest writes the same blocks again | The first write fails with an I/O error, no block is marked, the second write copies |
| C7 | `DiscardSafe` | Mac kit | `fstrim` of the whole disk after each of 20 moments, with `lseek` failures injected in the hook | Every checkpoint restores exact |
| C8 | `ThinningPreservesKept` | sim and Mac kit | A merge stopped by SIGKILL and by power-off at each of its steps, the merge done again after restart | The kept checkpoints restore exact; the merged checkpoint is gone or still whole |
| C9 | `ForkIsolation`, `Pin` | Mac kit | A fork of a checkpoint while the computer writes, a moment is taken and a merge is asked | The fork's disk equals a paused clone of the checkpoint's moment |
| C10 | `PreRestoreSaveHolds`, `NoBootOnHalfRestore` | Mac kit | SIGKILL the engine at each step of a restore, and fill the volume at each step | The computer never starts on `disk.new`; the save restores to the disk before the restore; a full volume leaves the live disk as it was |
| C11 | S11 | fuzz | The observer's ext4, jbd2 and shadow code, with the six inputs of 3.2 as seeds, under a memory cap; the export read back by a parser of its format | No panic, no allocation above the cap, no line the parser reads that the disk did not hold |
| C12 | S12 | Mac kit | Start a computer whose disk device has more than one queue | The helper refuses it |
| C13 | `Crc` | sim | `zero_fill` and `keep_first` crashes on the index file | A torn entry is skipped; a restore never reads garbage |

## 5. Plan challenges

- **`checkpoint-per-system` says what happens when a copy fails only for taking a checkpoint.** "If
  the copy fails, as on a full disk, no checkpoint is made, and the record says so." With deltas the copy
  that fails is a later one: the first write to a block after the moment, while the checkpoint is
  already made. Two outcomes are possible and the plan names neither: the guest's write fails with an
  I/O error (when it is a journal write, ext4 aborts its journal and, as Ubuntu mounts it, goes
  read-only, so the computer stops working), or the write lands and every checkpoint that needed the
  block is damaged. One case: at 02:00 an `npm ci` in
  main fills the last 2 GB of a 512 GB Mac. I would write: "The open checkpoint holds space set aside
  for its copies. When that runs out, the guest's write fails, the engine pauses the computer and
  alerts, and no checkpoint changes." How much to set aside is `space-the-engine-keeps`'s question.
- **`checkpoint-per-system` puts the moment at "a pointer swap between two hook calls (under 1 µs)".** The swap
  stays under 1 µs for the computer, but a checkpoint is safe only after `disk.raw` is flushed after it
  (S2): `F_FULLFSYNC` took 4 ms on a quiet Mac and 0.1 to 4 s while another program wrote
  (`2026-11-30-apfs-checkpoints-durability`). Without the flush, a power cut takes the guest's last
  writes before the moment out of the checkpoint (7 states). I would add: "The checkpoint counts as taken
  once `disk.raw` is flushed after its moment; until then it is not shown." With a checkpoint at each
  ask, the engine shows it 4 ms to a few seconds after the ask.
- **`restore-saves-first` and `checkpoint-per-system` describe the save before a restore as a copy, and
  the restore as deltas laid over a clone.** With deltas, the save is a moment like any other, and it
  holds the disk before the restore only once the blocks the restore changes are copied into its delta
  and flushed before the swap (S8; 16 states without). I would say so in `restore-saves-first`'s notes.
  It also costs space: the changed blocks are held twice, in the save's delta and in the restored disk,
  until the old disk file is deleted.
- **`thinning-checkpoints` says "removing a checkpoint frees the space that only it held".** With deltas,
  removing the oldest checkpoint deletes its delta whole. Removing one in the middle merges its delta into
  the one before it: only the blocks that one already holds are freed, and the others move. A day of
  hourly checkpoints thinned to one frees only the copies of blocks rewritten in more than one of
  those hours. The
  plan's simulations of reach (`2026-11-25-checkpoint-retention`) should count this. The merge also needs
  the rules of S7, which TLC showed each necessary.
- **`fork-shares-disk-blocks` says a fork "stores only what changes afterwards".** True of a fork of the
  live disk. A fork of a checkpoint is a clone of `disk.raw` with the newer deltas laid over it: on
  creation it already holds every block changed since that checkpoint. A fork of yesterday's checkpoint
  after 20 GiB of rewrites takes up to 20 GiB when made. `forking-a-computer`'s notes should say which
  fork is the cheap one.
- **libkrun's default flush leaves the live disk itself unprotected on a Mac power cut.** A guest flush
  becomes `fsync(2)` (`SyncMode::Relaxed`), which on macOS does not stop the drive from reordering
  writes. After a power cut the live disk can hold a journal commit without the blocks it commits, which
  ext4 cannot repair. Checkpoints that S1 and S2 protect survive, so a restore gets the computer back.
  The plan's "what a program had not yet written to the disk is not in it, as after a power cut" assumes
  the disk after a power cut is consistent. I would measure `F_BARRIERFSYNC` per guest flush (0.43 ms at
  the median when quiet, per the 30 November study), which gives ext4 the ordering it relies on.
- **`checkpoint-storage`'s property `checkpoint-never-changes` lists only a hostile test as its check.** Its
  failures here come from power cuts and crashes, not from the guest. I would add the store simulator
  (C1) and the power-off test (C2) to its checks. The CRC of S10 also answers part of the 25 November
  question "should a checkpoint carry a hash of its blocks?": a CRC32C per copied block catches torn
  writes at hardware speed; a SHA-256 for rot can come later.

## 6. What was verified and what was not

**Run on polarzero's Mac, 1 December 2026** (M4 Max, 16 cores, 64 GB, macOS 26.5; TLC 2.19 from
`tla2tools.jar` 1.7.4 on OpenJDK 25.0.3; Rust 1.99 for the probe), while other agents ran TLC trials of
their own on the same machine:

- The final run of section 2, with deadlock checking on and the dead-action gate on; the safety run with
  two changes, the run with two faults and the wide run.
- Every rule switched off on its own, and the three planted faults.
- The probe of the observer's parsers (3.2), in debug and release builds, and the APFS probe (3.3).
- The model's files lived in `/tmp/silo-tla-checkpoints/` and were deleted after the runs; the probes
  lived in this session's scratch space and were deleted too. No `.tla` or `.cfg` file was committed. No
  trial branch was made: this worktree is the trial.

**Read, not run:** `delta.rs`, `main.rs` and the scripts of `2026-11-30-apfs-checkpoints-durability`;
libkrun patch `0003` of `2026-11-29-jbd2-benchmark`; that benchmark's `jbd2.rs`, `ext4.rs`, `shadow.rs`
and `facts.rs`; the readers and report of `2026-11-25-main-disk-from-outside`; the engine's
`drivers/driver.zig`, `core/state.zig`, `sim/laws.zig`, `sim/loop_sim.zig`, `sim/world.zig` and
`io/sim_sys.zig`. Every finding of 3.1 comes from reading; by this repository's rule each needs its test
(section 4) before its fix.

**Not done:**

- No virtual machine ran and no power was cut. Whether a barrier on one APFS file orders later writes to
  another file of the volume is not measured; S1 rests on it (test C3).
- The cost of a barrier per hook call under a real guest's writes is not measured. The 30 November
  study's 0.43 ms median is for a barrier alone.
- The model has one computer and small bounds (section 2). It does not model byte ranges, the guest's
  filesystem, compression, or the space each step takes.
- Linux hosts (reflink, qcow2) and macOS computers (NBD) are not modeled; their checkpoints are clones,
  not deltas.
