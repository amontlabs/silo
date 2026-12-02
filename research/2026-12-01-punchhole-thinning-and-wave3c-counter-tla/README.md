# Thinning by punched holes, model-checked, and the receipt models of Wave 3C counter-audited

An agent's work, 2 December 2026, for polarzero, on polarzero's Mac (M4 Max, 16 cores, 64 GB, macOS
26.5), with `tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25.0.3). Other agents ran their
own TLC trials on the same Mac the whole time (load average 19 to 47), so the times below are long for
their state counts.

It answers the two formal questions Wave 3G and Wave 3C left open:

- **Part A.** Wave 3G (`research/2026-12-01-storage-parsers-wave3-hardening/`, branch
  `fix/storage-parser-hardening`) proposed to drop a checkpoint in the middle of the chain without a
  merge: keep its delta as a link and free with `F_PUNCHHOLE` the blocks no kept checkpoint reads. It
  said no model had checked it. `SiloPunchholeThin` checks it, on Wave 2C's deltas
  (`research/2026-12-01-checkpoints-durability-tla-and-audit/`, branch
  `research/checkpoint-durability-audit`), and a small APFS volume measures what the proposal assumes
  of APFS.
- **Part B.** Wave 3C (`research/2026-12-01-books-balance-receipts-tla-audit/`, branch
  `audit/books-balance-receipts-tla`, commit `1d4947899`) checked receipts across restores and forks
  (`ReceiptLineage`) and reports matched to facts (`MatcherRing`). Its specs are taken from its report
  unchanged, and attacked where they simplify.

It changes no verdict and writes nothing in `plan/`, `engine/` or `app/`. No `.tla` or `.cfg` file is in
the repository: every spec and configuration is printed at the end of its part, and the trial files
were deleted.

## 1. Verdict

**Punch-hole thinning works, with six rules, and writes no data.** With the rules below, TLC finds no
error in any run: every kept checkpoint reads back exactly, after a power cut at any step, with a
restore and a fork reading the chain while drops run, with drops one after another, and on a full
volume. A drop writes no delta data and no index entry. Its only write is one record of the catalog,
overwritten in place.

**On a full volume it frees space, unless something shares the delta files.** APFS overwrites a block
in place, and punches a hole, with no free space at all (measured below). A block that a Time Machine
local snapshot or a clone also holds is different: overwriting it needs a new block, and punching it
frees nothing. So under a snapshot, on a full volume, the catalog's overwrite fails and the drop is
refused before it changes anything; and every punch frees nothing until the snapshot is deleted. macOS
deletes local snapshots when space runs short; it never deletes a clone.

**Wave 3G's sentence about which blocks are dead is unsafe.** It says: "The blocks of it that an older
delta of the chain also holds are dead." Some older delta is not enough. TLC breaks a kept checkpoint
with that rule in 9 states (section 2.1 shows the case).

| # | Rule | Without it, TLC shows |
|---|---|---|
| P1 | **Which entries.** The entry of a link delta d for block b is punched only if a delta from the nearest kept checkpoint before d (included) up to d (excluded) also lists b | With Wave 3G's "an older delta": a kept checkpoint reads zeroes, 9 states. With no check at all: 7 states. With "the delta just before it": no error, but space stays held that nothing reads, 13 states |
| P2 | **Catalog first.** The catalog records the checkpoint as dropped, and that record is on the drive, before the first punch | A punch, then a power cut: the catalog still lists the checkpoint, and it reads zeroes, 9 states |
| P3 | **The index never changes, and a read checks only what it uses.** For each block a read uses one entry, the oldest at or after its checkpoint, and checks that entry's CRC. A punched entry is never that entry for a kept checkpoint (P1) | With Wave 3G's patched restore, which checks every entry of every delta it walks: a restore of a kept checkpoint is refused as damaged after any punch above it, 8 states; with no fault, the restore never succeeds (26-state liveness counterexample) |
| P4 | **Pin per checkpoint.** A drop waits for the readers of that checkpoint, and no reader starts on a checkpoint the catalog lists as dropped. Readers of other checkpoints run while a drop punches | A restore of checkpoint 1 is reading when checkpoint 1 is dropped and its delta unlinked: the restore installs the newer bytes with no error, 8 states |
| P5 | **Sweep.** After each drop, and after a restart, one pass from the catalog alone punches every unread entry of every link delta, not only the delta just dropped | Drop checkpoint 3, then checkpoint 2: an entry of delta 3 that checkpoint 2 read until it went is never freed, 13 states. A power cut in the middle of a drop, with no pass after the restart: 7 states |
| P6 | **Unlink below.** Every delta older than the oldest kept checkpoint is unlinked | 7 states |

Three more rules come from APFS, not from the model (section 2.6): a delta's data sits at 4 KiB-aligned
offsets in whole 4 KiB blocks, since `F_PUNCHHOLE` refuses anything else with `EINVAL`; a delta that may
be punched is not compressed; and every flush's result is checked, since an overwrite of a shared block
is accepted by `pwrite` and fails only at the flush.

**Marking punched entries in the index (design B) is worse.** It is safe only if each mark is on the
drive before its punch (10 states without that), it takes a new block per index block under a
snapshot (10 states), and with a clone that stays it never finishes on a full volume (16 states). P3
needs no mark at all.

**Wave 3C's models hold for what they check, and leave out four things:**

1. **Their liveness cannot tell a working protocol from one that does nothing.** Every property of
   `ReceiptLineage` holds for a helper that never takes a checkpoint (95 states). Every property of
   `MatcherRing` holds for a matcher that calls every fact "gap", with every action firing (98,811
   states). A new property catches each: `CpSucceeds` in 8 states, `HonestExact` in 5. The protocol
   passes both.
2. **Network facts.** Wave 3C's rule 3 makes a checkpoint's line wait for the disk source only. A
   network fact delivered after the line lands in the next receipt (5 states). One from just before a
   restore lands on the branch the restore went back to (10 states). In the matcher, its gap window
   starts at the wrong line, and an honest connection whose report the ring lost is called "no report",
   the sign of a hidden act (10 states). With the boundary in the barrier, both pass.
3. **The guest runs past a checkpoint's moment.** The plan's moment is a pointer swap while the guest
   runs (`checkpoint-per-system`); Wave 3C's model pauses the guest for the whole checkpoint. A write
   made after the moment and delivered before the line is in the receipt ending at that checkpoint, and
   not on its disk (6 states). With the line placed at the moment in the fact stream, it passes.
4. **Operations on two computers at once** (a fork racing a restore or a checkpoint of its source, two
   sibling forks) break nothing: Wave 3C's "one operation at a time" loses no case its properties check.

Wave 3C's app fix `4b37a5d5d` applies to `fix/mac-app-unified-hardening` (Wave 4D) with no conflict
(section 3.5).

## 2. Part A: dropping a checkpoint by punching holes

### 2.1 Which entries a drop frees

The deltas are Wave 2C's. Delta c is opened at checkpoint c's moment. For each block the guest changes
after that moment and before the next one, it holds the bytes the block had at the moment. To read
checkpoint c, start from the live disk; for each block, take the entry of the oldest delta at or after c
that lists it; if none lists it, the block has not changed since c, and the live disk has it.

So a delta's entry is read by the kept checkpoints at or before it for which it is the oldest entry. The
case that breaks Wave 3G's sentence, as TLC printed it (`F_any`, 9 states, one block):

1. Checkpoint 1 is taken. The guest writes the block: delta 1 lists it with its bytes at 1 (`0`).
2. Checkpoints 2 and 3 are taken. Nothing writes the block in between, so delta 2 does not list it.
3. The guest writes the block: delta 3 lists it with its bytes at 3 (`1`). They are also its bytes
   at checkpoint 2. Checkpoint 4 is taken.
4. Checkpoint 3 is dropped. Delta 1, an older delta, lists the block, so Wave 3G's sentence punches
   delta 3's entry. Checkpoint 2 still reads it: it is the oldest entry at or after 2. Checkpoint 2
   now reads zeroes.

The nearest older kept checkpoint of 3 is 2, and delta 2 does not list the block, so P1 keeps the entry.
Had checkpoint 2 been dropped first, delta 2 would be a link and the nearest older kept checkpoint 1;
delta 1 lists the block, so P1 frees delta 3's entry, which only checkpoint 3 read.

Readers that walk the deltas from the newest to the oldest and lay each entry over the last get the same
blocks: a punched entry is always covered by an older entry inside the range (P1). Such a reader must
check the CRC of the entry that stays, not of each entry it lays over, or it refuses (P3).

Dropping the oldest kept checkpoint frees every delta older than the new oldest one: those are the only
deltas no kept checkpoint reads at all (P6). The trace of witness `W_ChainedUnlink` drops checkpoint 1,
then checkpoint 2, and unlinks deltas 1 and 2.

### 2.2 The protocol checked

1. **Begin.** Checkpoint j is taken, older than the newest taken checkpoint, not the save before a
   restore, and no restore or fork is reading it. The catalog's record of j is overwritten in place to
   say "dropped", and flushed. From then on nothing starts reading j.
2. **Punch.** For every link delta d and every block b it lists: if some kept checkpoint is at or
   before d, and a delta between the nearest one and d lists b, punch the entry's 4 KiB of data.
3. **Unlink** every delta older than the oldest kept checkpoint, flushing the folder; the catalog says
   "gone".
4. **Flush** the link deltas with `F_FULLFSYNC`.
5. **After a restart**, the engine runs steps 2 to 4 from the catalog alone. Punching a hole twice is
   harmless.

### 2.3 What the model holds

One computer. A disk of one block in the final run and two in a wider one, written by the guest.
Checkpoint ids 1 to 4 (5 in a wider run). Each delta entry's punch is in the page cache only or on the
drive, and a power cut keeps any subset of the punches not flushed. The catalog is durable at each
write. Free space is counted in units of one block. Faults, from one budget: a power cut, another app
taking every free block, and a Time Machine local snapshot, which holds every block the delta files
hold at that moment. While it exists, a punch or an unlink of those blocks frees nothing, and the
catalog's overwrite takes a new block. macOS deletes it in time (weak fairness). A restore takes its save
as a moment, reads the checkpoint one block at a time, copies the blocks it changes into the save's
delta and swaps the disk in one step. A fork reads one block at a time too. A full volume fails a guest
write that needs a copy, a restore's apply and a fork's copy, cleanly.

Taken as given from Wave 2C: a copy is on the drive when the change it protects lands, the moment is
atomic, and the restore's swap is atomic. Left out: the index's own durability (it never changes here),
byte ranges and the guest's filesystem, two restores, two forks, and the space metadata takes. An
allocation is on the drive only after every earlier punch, as APFS commits its transactions in order;
`FreeOK` checks that the count of free blocks never goes below zero under that assumption.

Invariants: `TypeOK`, `FreeOK`, `AllKeptCheckpointsExact` (every checkpoint the catalog keeps reads
back exactly; a punch only in the page cache counts as on the drive, and the index never changes, so
this also covers a power cut now), `KeptExactAfterCut` (the same, except the checkpoint being dropped
while the engine is up and refuses to read it), `ForkRestoreIsolation` (a restore installs, and a fork
holds, exactly its checkpoint; a CRC mismatch any reader sees is a false alarm, since nothing in the
model is damaged) and `ChainReclaimable` (once everything is quiet and flushed, every entry no kept
checkpoint reads is punched or its delta unlinked). Action property: `NoZeroWriteAllocation` (no step of
a drop lowers the free space while no snapshot exists). Liveness, under weak fairness: `Reclaims` (an
entry nothing reads is eventually freed), `FreesWhenFull` (on a full volume holding such an entry, space
is eventually free), `DropEnds`, and two positive properties with no fault, `RestoreSucceedsIfNoFault`
and `ForkSucceedsIfNoFault`.

### 2.4 Runs

Every run has deadlock checking on, no `-deadlock` and no `--allow-dead-actions`, and passed
`tools/tla/tlc`'s dead-action gate. Unless the row says otherwise: one block, checkpoint ids 1 to 4, two
guest writes, one fault, two blocks of free space at most, one restore, one fork.

| Run | Bounds | States generated, distinct, depth | Time | Result |
|---|---|---|---|---|
| **Final** | as above; every invariant, the action property and the five liveness properties | 3,242,680, 983,259, 28 | 3 min 22 s | no error; the liveness properties over 7,866,072 states of their tableau |
| Two faults | `MaxFaults = 2` | 14,437,388, 4,109,411, 30 | 1 min 14 s | no error |
| Five checkpoints | `MaxCk = 5`, three writes, three blocks of free space | 90,314,652, 24,201,135, 35 | 20 min 19 s | no error |
| Two blocks | `Blocks = {1, 2}` | 21,934,029, 6,400,853, 30 | 4 min 17 s | no error |

The three wider runs check every invariant and the action property; the liveness properties only in
the final run.

**Zero dead actions.** Each of the 25 actions the spec's `\* ACTIONS:` line names fired in the final
run. TLC's coverage, in steps:

`GWrite` 213,069, `GWriteNoSpace` 46,648, `Moment` 97,383, `TBegin` 393,566, `TBeginNoSpace` 102,119, `TRecover` 64,136, `TPunch` 16,888, `TEnd` 687,619, `TUnlink` 354,662, `TFlush` 213,675, `WbPunch` 8,658, `RBegin` 35,048, `RRead` 71,158, `RApply` 46,765, `RFail` 21,646, `KBegin` 162,181, `KRead` 148,489, `KMade` 107,719, `KFail` 40,610, `Fill` 60,610, `Snapshot` 103,119, `SnapshotGone` 260,765, `PowerCut` 104,485, `Restart` 40,984, `Rest` 101,722.

`Rest`, a step that changes nothing and is enabled only when nothing is under way, found no new state,
as in Wave 2C's model.

**Witnesses.** Eight invariants that each deny a state the properties need were checked alone at the
final bounds. TLC reached every one, so no property passed on behaviors that never get there:

| State reached | Counterexample length |
|---|---|
| a drop punching on a full volume | 7 |
| a punch on the drive | 9 |
| two deltas unlinked by drops one after another | 11 |
| a restore reading while a drop punches | 6 |
| a fork made after a punch | 11 |
| a restore done after a punch on the drive | 10 |
| a link delta above a kept checkpoint | 5 |
| a drop refused for space under a snapshot | 7 |

### 2.5 Faults planted, and counterexamples found while designing

Each row changes one constant of the final run and gives TLC's shortest trace. The first three rows
are the planted faults.

| Rule switched off | What TLC printed | The case |
|---|---|---|
| P1, Wave 3G's wording (`ShadowRule = "any"`) | `AllKeptCheckpointsExact`, 9 states | Section 2.1 |
| P1, no check (`"none"`) | `AllKeptCheckpointsExact`, 7 states | Checkpoints 1 and 2; a write after 2 copies into delta 2; checkpoint 3; drop 2: its entry is punched, and checkpoint 1, which reads it, reads zeroes |
| P2, catalog last (`CatalogFirst = FALSE`) | `KeptExactAfterCut`, 9 states; `AllKeptCheckpointsExact` in 8 without a power cut | Checkpoints 1 to 3 with writes after 1 and 2; the drop of 2 punches its entry; the power goes before the catalog is written. Checkpoint 2 is still listed as kept, and reads zeroes for ever |
| P1, "the delta just before" (`"prev"`) | `ChainReclaimable`, 13 states; every safety invariant holds (3,221,215 states generated, 976,597 distinct) | The case of 2.1; dropping 2, then 3, frees nothing, though delta 1 already holds the block for checkpoint 1 |
| P3, every entry checked (`CheckScope = "all"`) | `AllKeptCheckpointsExact`, 8 states; with no fault, `RestoreSucceedsIfNoFault` violated in a 26-state trace | Checkpoints 1 to 3 with writes after 1 and 2; drop 2: its entry is punched, rightly; checkpoint 1 is refused as damaged, since its read walks delta 2 |
| P4, no pin (`PinReaders = FALSE`) | `ForkRestoreIsolation`, 8 states; with no fault, `RestoreSucceedsIfNoFault` and `ForkSucceedsIfNoFault` violated in 14 states | A restore to checkpoint 1 starts; checkpoint 1 is dropped and, being the oldest, its delta is unlinked; the restore reads the block from the live disk: the newer bytes, with no error |
| P5, no sweep (`Sweep = FALSE`), no fault | `ChainReclaimable`, 13 states | Drop 3 while 2 is kept: its entry stays, rightly. Drop 2: delta 1 now covers that entry, and nothing frees it |
| P5, no sweep, one fault | `ChainReclaimable`, 7 states | The drop of the oldest checkpoint begins; the power goes before its unlink; nothing finishes it |
| P6, no unlink (`UnlinkBelow = FALSE`) | `ChainReclaimable`, 7 states | Drop checkpoint 1, the oldest: no punch applies below every kept checkpoint, and delta 1 stays whole |
| A clone instead of a snapshot (`SnapshotLasts = TRUE`) | `FreesWhenFull` violated, 11 states | A clone holds delta 1's block; checkpoint 1 is dropped and its delta unlinked; the volume stays full |

**Readers of other checkpoints need no lock.** Wave 2C's `Pin` kept every reader of the chain and every
merge apart, since a merge rewrites the older delta. A punch only removes what no kept checkpoint
reads. The final run lets a restore or a fork of any other checkpoint read while a drop punches
(witness: 6 states), and nothing breaks.

### 2.6 What APFS does on a full volume, measured

A 40 MB APFS disk image (`hdiutil create -fs APFS`), mounted on this Mac, filled by appending to a
file until `write` failed with `ENOSPC`, then topped off 512 bytes at a time. Two delta-like files: a
data file of 512 blocks of 4 KiB and a one-block index. The program is printed below; the image was
deleted.

Nothing shares the files:

| Case | Result |
|---|---|
| Volume full | Every append fails with `ENOSPC`, while `statfs` still reports 1.4 MB available: the space APFS keeps for itself |
| 32-byte overwrite in place of the index, and of a data block | `pwrite` and `F_FULLFSYNC` both succeed; free space unchanged |
| `F_PUNCHHOLE` of one aligned 4 KiB block in the middle of the data file | Succeeds; 4 KiB more free |
| `F_PUNCHHOLE` at an offset or a length not a multiple of 4 KiB | `EINVAL` (as Wave 2C measured) |
| 230 single-block punches, one block in two, on the full volume | All succeed; 920 KiB punched, 884 KiB more free: splitting the file's extents took 36 KiB of the freed space |

The same files cloned with `clonefile` first, then the volume filled:

| Case | Result |
|---|---|
| 32-byte overwrite in place of the index, and of a data block | `pwrite` succeeds, then `F_FULLFSYNC` fails with `ENOSPC`. `F_BARRIERFSYNC` and `fsync` fail the same way |
| What reads see after that failed flush | The new bytes, even after closing and reopening the file. Once space is back, `F_FULLFSYNC` succeeds |
| `F_PUNCHHOLE` of 16 shared blocks | Succeeds, and frees nothing; the delta reads zeroes there, the clone keeps its bytes |

What this means for the protocol:

- With nothing sharing the files, a drop works on a volume with no space left: the catalog's overwrite
  and the punches need none. A metadata change does take a little of what the punches free.
- An overwrite of a shared block is accepted and then fails at the flush. Anything that writes in place
  must treat a failed flush as a failed write, and never act on what reads show. The catalog write of
  P2 is such a write: under a snapshot, on a full volume, its flush fails and the drop must stop there
  (`TBeginNoSpace` in the model).
- A Time Machine local snapshot shares blocks the way a clone does. It was not measured here: creating
  one needs privileges this test did not use.
- The engine should not decide that the volume is full from `statfs`.

### 2.7 Design B: marking punched entries in the index

Wave 3G's patched index entry carries a CRC of its data, and its restore refuses any entry that fails.
Instead of P3, an entry could be marked punched, in place, before its punch, so that such a reader
skips it. `SiloPunchholeMarks` is the final spec with that added (two constants, one variable, four
actions; the diff is below), checking every entry as Wave 3G's restore does:

| Case | What TLC printed |
|---|---|
| The punch does not wait for the mark to be on the drive | `AllKeptCheckpointsExact`, 10 states: the mark is in the page cache, the punch reaches the drive, the power goes, and checkpoint 1's read meets a punched entry with no mark |
| A snapshot holds the index block | The mark's flush takes a new block, 10 states (`MarkFlushNoAlloc`) |
| A clone that stays, on a full volume | `Reclaims` violated, 16 states: the mark's flush fails with `ENOSPC` each time the drop is tried |
| The punch waits for the mark on the drive | No error: 1,404,688 states generated, 431,796 distinct, depth 27, 21 s |

Design B is safe with its rule, and costs an index write per punched entry and a block per index block
under a snapshot. P3 costs nothing, so it is the one to build.

### 2.8 The spec and its configuration

To run it, copy the two blocks into two files outside the repository and run
`tools/tla/tlc -config SiloPunchholeThin.cfg SiloPunchholeThin.tla`. The other runs change the
constants their row names. The rows of 2.5 check the invariants listed in the configuration without
`PROPERTIES` (the liveness rows: `TypeOK` and the property named), and stop at the first violation.

<details>
<summary><code>SiloPunchholeThin.tla</code></summary>

```tla
-------------------------- MODULE SiloPunchholeThin --------------------------
(* Throwaway trial of Wave 3G's proposal: drop a checkpoint in the middle of  *)
(* the chain without a merge. The catalog marks it dropped; its delta stays  *)
(* as a link; every entry of the link deltas that no kept checkpoint reads   *)
(* is freed with F_PUNCHHOLE; every delta below the oldest kept checkpoint   *)
(* is unlinked. No delta data and no index entry is written.                 *)
(*                                                                           *)
(* Deltas are Wave 2C's: delta c holds, for each block first changed after   *)
(* checkpoint c's moment and before the next one, its bytes at c's moment.   *)
(* Reading checkpoint c lays deltas c, c+1, ... over the live disk; for each *)
(* block the OLDEST entry at or after c wins. The copy-before-write rules    *)
(* Wave 2C checked (barrier per copy, moment, restore save, fork) are taken  *)
(* as given: a copy is on the drive when the change it protects lands.       *)
(*                                                                           *)
(* Explicit here: each entry's punch (page cache or drive), the catalog,     *)
(* free space and ENOSPC, a local snapshot that shares the files, power cuts *)
(* at every step, guest writes, a restore and a fork reading the chain one   *)
(* block at a time while drops run, and chained drops.                       *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Blocks, MaxCk, MaxW, MaxFaults, Cap, MaxRestore,
  ShadowRule,       \* which entries of a link delta are punched:
                    \*   "near": those no kept checkpoint reads: a delta between the nearest older
                    \*           kept checkpoint and it holds the block (the protocol)
                    \*   "prev": the delta just before it holds the block (safe, frees less)
                    \*   "any":  some older delta holds the block (Wave 3G's wording)
                    \*   "none": every entry of the dropped delta
  CatalogFirst,     \* the catalog records the drop before the first punch
  CheckScope,       \* "used": a read checks the CRC of the entries it uses; "all": of every entry it walks
  PinReaders,       \* a drop waits for the readers of that checkpoint; none starts on it once dropped
  Sweep,            \* a pass over every link delta, from the catalog alone, runs after each drop
                    \* and after a restart; without it a drop punches its own delta, once
  UnlinkBelow,      \* every delta below the oldest kept checkpoint is unlinked
  SnapshotLasts     \* what shares the files is never deleted (a clone, not a Time Machine snapshot)

Ck == 1..MaxCk
NONE == 100             \* no entry; a block not read yet
BAD == 99               \* a read refused: the data does not match the entry's CRC
Vals == 0..MaxW
PStates == {"no", "mem", "dur"}   \* not punched, punched in the page cache only, on the drive
Min(S) == CHOOSE x \in S : \A y \in S : x <= y
EmptyDelta == [b \in Blocks |-> NONE]
NoP == [b \in Blocks |-> "no"]
Unread == [b \in Blocks |-> NONE]

VARIABLES
  live,          \* the live disk (Wave 2C's rules make it durable where it matters here)
  ent, df,       \* delta entries (the copied bytes) and whether each delta file exists
  pun,           \* each entry's punch
  cat,           \* the catalog, durable: none, taken, dropped (a link), gone
  snap,          \* ghost: each checkpoint's disk at its moment
  nid, open, saves,
  run, wn, eup,
  other,         \* space the rest of the Mac holds
  sheld,         \* entries a local snapshot also holds; {} when there is none
  shared,        \* a local snapshot exists
  tst, tj,       \* the drop under way and the checkpoint it drops
  rs, rimg,      \* the restore: record and what it read
  fk, fimg,      \* the fork: record and what it read
  nospace, faults

vars == <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared,
          tst, tj, rs, rimg, fk, fimg, nospace, faults>>

-----------------------------------------------------------------------------
Holds(d, b) == df[d] /\ ent[d][b] # NONE           \* the index lists the block
Punched(d, b) == pun[d][b] # "no"                   \* reads see zeroes from the page cache on
Kept == {c \in Ck : cat[c] = "taken"}
\* The entry a read of checkpoint c uses for block b: the oldest at or after c.
Users(c, b) == {d \in c..MaxCk : Holds(d, b)}
Walked(c) == {e \in (c..MaxCk) \X Blocks : Holds(e[1], e[2])}
ReadBlock(c, b) ==
  LET U == Users(c, b) IN
  IF CheckScope = "all" /\ \E e \in Walked(c) : Punched(e[1], e[2]) THEN BAD
  ELSE IF U = {} THEN live[b]
  ELSE IF Punched(Min(U), b) THEN BAD
  ELSE ent[Min(U)][b]

\* Space: every entry whose data is not punched holds a unit, and so does every
\* entry a snapshot holds that the files no longer do. A punch frees its unit
\* at once; a power cut that undoes the punch takes it back, which never
\* overdraws (FreeOK): anything that allocates is on the drive only after every
\* earlier punch, since APFS commits its transactions in order.
Live(e) == Holds(e[1], e[2]) /\ ~Punched(e[1], e[2])
Used == Cardinality({e \in Ck \X Blocks : Live(e)}) + Cardinality({e \in sheld : ~Live(e)})
Free == Cap - Used - other
Settle == [d \in Ck |-> [b \in Blocks |-> IF pun[d][b] = "mem" THEN "dur" ELSE pun[d][b]]]

\* The kept set the drop under way works for: with CatalogFirst the catalog
\* already says so; without it the engine knows it in memory.
KA == {c \in Ck : cat[c] = "taken" /\ c # tj}
\* No checkpoint of K reads entry (d, b).
Unread_(K, d, b) == ~\E c \in K : c <= d /\ \A e \in c..(d - 1) : ~Holds(e, b)
PunchableFor(K, j, d, b) ==
  /\ d = j \/ (Sweep /\ cat[d] = "dropped" /\ df[d])
  /\ Holds(d, b) /\ ~Punched(d, b)
  /\ \E c \in K : c <= d          \* below every kept checkpoint the delta goes whole
  /\ CASE ShadowRule = "near" -> Unread_(K, d, b)
       [] ShadowRule = "prev" -> d > 1 /\ Holds(d - 1, b)
       [] ShadowRule = "any"  -> \E e \in 1..(d - 1) : Holds(e, b)
       [] OTHER               -> TRUE
Punchable(d, b) == PunchableFor(KA, tj, d, b)
BelowFor(K, d) == df[d] /\ \A c \in K : c > d
Below(d) == BelowFor(KA, d)
\* What a pass started from the catalog alone would find to do for checkpoint j.
RecoverWork(j) ==
  /\ Sweep /\ cat[j] = "dropped"
  /\ \/ \E d \in Ck, b \in Blocks : PunchableFor(Kept, j, d, b)
     \/ UnlinkBelow /\ \E d \in Ck : BelowFor(Kept, d)
ReaderOn(k) == (rs.st = "reading" /\ rs.k = k) \/ (fk.st = "reading" /\ fk.k = k)
Dropping(k) == eup /\ tst # "idle" /\ k = tj   \* the engine refuses to read what it is dropping
\* The catalog is overwritten in place; with a snapshot holding its block, that takes a new one.
CatalogFits == ~shared \/ Free >= 1
CatalogCost == IF shared THEN 1 ELSE 0

-----------------------------------------------------------------------------
Init ==
  /\ live = [b \in Blocks |-> 0]
  /\ ent = [c \in Ck |-> EmptyDelta] /\ df = [c \in Ck |-> FALSE] /\ pun = [c \in Ck |-> NoP]
  /\ cat = [c \in Ck |-> "none"] /\ snap = [c \in Ck |-> [b \in Blocks |-> 0]]
  /\ nid = 1 /\ open = 0 /\ saves = {}
  /\ run = TRUE /\ wn = 0 /\ eup = TRUE
  /\ other = 0 /\ sheld = {} /\ shared = FALSE
  /\ tst = "idle" /\ tj = 0
  /\ rs = [st |-> "none", k |-> 0, sv |-> 0] /\ rimg = Unread
  /\ fk = [st |-> "none", k |-> 0] /\ fimg = Unread
  /\ nospace = 0 /\ faults = 0

-----------------------------------------------------------------------------
(* The guest writes. The first change to a block after the moment copies its *)
(* old bytes into the open delta; on a full volume the change fails.          *)
GWrite(b) ==
  /\ run /\ wn < MaxW
  /\ IF open = 0 THEN TRUE ELSE ent[open][b] # NONE \/ Free >= 1
  /\ wn' = wn + 1
  /\ live' = [live EXCEPT ![b] = wn + 1]
  /\ IF open # 0 /\ ent[open][b] = NONE
       THEN ent' = [ent EXCEPT ![open][b] = live[b]] /\ pun' = Settle
       ELSE UNCHANGED <<ent, pun>>
  /\ UNCHANGED <<df, cat, snap, nid, open, saves, run, eup, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>

GWriteNoSpace(b) ==   \* the copy finds the volume full: the guest's write fails, nothing changes
  /\ run /\ wn < MaxW /\ open # 0 /\ ent[open][b] = NONE /\ Free = 0
  /\ wn' = wn + 1
  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, run, eup, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>

TakeMoment == \* a new delta becomes the open one; the checkpoint is the disk now (Wave 2C's moment)
  /\ cat' = [cat EXCEPT ![nid] = "taken"] /\ df' = [df EXCEPT ![nid] = TRUE]
  /\ snap' = [snap EXCEPT ![nid] = live] /\ open' = nid /\ nid' = nid + 1

Moment ==
  /\ eup /\ nid <= MaxCk /\ rs.st # "reading"
  /\ TakeMoment
  /\ UNCHANGED <<live, ent, pun, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>

-----------------------------------------------------------------------------
(* Dropping checkpoint j. *)
Droppable(j) ==
  /\ eup /\ tst = "idle" /\ cat[j] = "taken" /\ j \notin saves
  /\ \E t \in Kept : t > j                  \* sealed: older than the newest taken
  /\ PinReaders => ~ReaderOn(j)

TBegin(j) ==
  /\ Droppable(j)
  /\ CatalogFirst => CatalogFits
  /\ cat' = IF CatalogFirst THEN [cat EXCEPT ![j] = "dropped"] ELSE cat
  /\ other' = IF CatalogFirst THEN other + CatalogCost ELSE other
  /\ tj' = j /\ tst' = "punching"
  /\ UNCHANGED <<live, ent, df, pun, snap, nid, open, saves, run, wn, eup, sheld, shared, rs, rimg, fk, fimg, nospace, faults>>

TBeginNoSpace(j) == \* a snapshot holds the catalog's block and the volume is full: refused, nothing changes
  /\ Droppable(j) /\ CatalogFirst /\ ~CatalogFits
  /\ nospace' = 1
  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, faults>>

\* After a restart, or when a drop left work: the same pass, from the catalog alone.
TRecover(j) ==
  /\ eup /\ tst = "idle" /\ RecoverWork(j)
  /\ tj' = j /\ tst' = "punching"
  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, rs, rimg, fk, fimg, nospace, faults>>

TPunch(d, b) ==     \* F_PUNCHHOLE of the entry's 4 KiB of data: reads see zeroes, the unit is free
  /\ eup /\ tst = "punching" /\ Punchable(d, b)
  /\ pun' = [pun EXCEPT ![d][b] = "mem"]
  /\ UNCHANGED <<live, ent, df, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>

TEnd ==             \* nothing left to punch; without CatalogFirst the catalog is written now
  /\ eup /\ tst = "punching" /\ ~\E d \in Ck, b \in Blocks : Punchable(d, b)
  /\ CatalogFirst \/ tj = 0 \/ CatalogFits
  /\ cat' = IF CatalogFirst \/ tj = 0 THEN cat ELSE [cat EXCEPT ![tj] = "dropped"]
  /\ other' = IF CatalogFirst \/ tj = 0 THEN other ELSE other + CatalogCost
  /\ tst' = "unlinking"
  /\ UNCHANGED <<live, ent, df, pun, snap, nid, open, saves, run, wn, eup, sheld, shared, tj, rs, rimg, fk, fimg, nospace, faults>>

TUnlink(d) ==       \* unlink a delta below the oldest kept checkpoint and flush the folder
  /\ eup /\ tst = "unlinking" /\ UnlinkBelow /\ Below(d)
  /\ df' = [df EXCEPT ![d] = FALSE] /\ ent' = [ent EXCEPT ![d] = EmptyDelta]
  /\ pun' = [Settle EXCEPT ![d] = NoP]
  /\ cat' = [cat EXCEPT ![d] = "gone"]
  /\ UNCHANGED <<live, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>

TFlush ==           \* F_FULLFSYNC of the link deltas: the punches are on the drive
  /\ eup /\ tst = "unlinking" /\ ~(UnlinkBelow /\ \E d \in Ck : Below(d))
  /\ pun' = Settle /\ tst' = "idle" /\ tj' = 0
  /\ UNCHANGED <<live, ent, df, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, rs, rimg, fk, fimg, nospace, faults>>

WbPunch(d, b) ==    \* the page cache reaches the drive on its own
  /\ pun[d][b] = "mem" /\ pun' = [pun EXCEPT ![d][b] = "dur"]
  /\ UNCHANGED <<live, ent, df, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>

-----------------------------------------------------------------------------
(* Restore: the save is a moment; the target is read one block at a time;  *)
(* the blocks it changes are copied into the save's delta; the swap is one *)
(* atomic step (Wave 2C's marker).                                          *)
RBegin(k) ==
  /\ eup /\ run /\ MaxRestore > 0 /\ rs.st = "none"
  /\ cat[k] = "taken" /\ ~Dropping(k) /\ nid <= MaxCk
  /\ TakeMoment
  /\ saves' = saves \cup {nid}
  /\ rs' = [st |-> "reading", k |-> k, sv |-> nid] /\ rimg' = Unread /\ run' = FALSE
  /\ UNCHANGED <<live, ent, pun, wn, eup, other, sheld, shared, tst, tj, fk, fimg, nospace, faults>>

RRead(b) ==
  /\ eup /\ rs.st = "reading" /\ rimg[b] = NONE
  /\ rimg' = [rimg EXCEPT ![b] = ReadBlock(rs.k, b)]
  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, fk, fimg, nospace, faults>>

RCh == {b \in Blocks : rimg[b] # live[b] /\ ent[rs.sv][b] = NONE}
RAllRead == \A b \in Blocks : rimg[b] # NONE
RApply ==
  /\ eup /\ rs.st = "reading" /\ RAllRead /\ \A b \in Blocks : rimg[b] # BAD
  /\ Free >= Cardinality(RCh)
  /\ ent' = [ent EXCEPT ![rs.sv] = [b \in Blocks |-> IF b \in RCh THEN live[b] ELSE ent[rs.sv][b]]]
  /\ live' = rimg /\ pun' = Settle
  /\ rs' = [rs EXCEPT !.st = "done"] /\ run' = TRUE
  /\ UNCHANGED <<df, cat, snap, nid, open, saves, wn, eup, other, sheld, shared, tst, tj, rimg, fk, fimg, nospace, faults>>

RFail ==            \* refused as damaged, or the volume is full: disk.new is deleted
  /\ eup /\ rs.st = "reading" /\ RAllRead
  /\ (\E b \in Blocks : rimg[b] = BAD) \/ Free < Cardinality(RCh)
  /\ nospace' = IF \E b \in Blocks : rimg[b] = BAD THEN nospace ELSE 1
  /\ rs' = [rs EXCEPT !.st = "failed"] /\ run' = TRUE
  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, wn, eup, other, sheld, shared, tst, tj, rimg, fk, fimg, faults>>

(* Fork: read the checkpoint one block at a time into a new disk. *)
KBegin(k) ==
  /\ eup /\ fk.st = "none" /\ cat[k] = "taken" /\ ~Dropping(k)
  /\ fk' = [st |-> "reading", k |-> k] /\ fimg' = Unread
  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, nospace, faults>>

KRead(b) ==
  /\ eup /\ fk.st = "reading" /\ fimg[b] = NONE
  /\ fimg' = [fimg EXCEPT ![b] = ReadBlock(fk.k, b)]
  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, fk, nospace, faults>>

KNeed == Cardinality({b \in Blocks : fimg[b] # live[b]})   \* blocks the fork writes over its clone
KAllRead == \A b \in Blocks : fimg[b] # NONE
KMade ==
  /\ eup /\ fk.st = "reading" /\ KAllRead /\ \A b \in Blocks : fimg[b] # BAD
  /\ Free >= KNeed
  /\ other' = other + KNeed /\ pun' = Settle
  /\ fk' = [fk EXCEPT !.st = "made"]
  /\ UNCHANGED <<live, ent, df, cat, snap, nid, open, saves, run, wn, eup, sheld, shared, tst, tj, rs, rimg, fimg, nospace, faults>>

KFail ==
  /\ eup /\ fk.st = "reading" /\ KAllRead
  /\ (\E b \in Blocks : fimg[b] = BAD) \/ Free < KNeed
  /\ nospace' = IF \E b \in Blocks : fimg[b] = BAD THEN nospace ELSE 1
  /\ fk' = [fk EXCEPT !.st = "failed"]
  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, fimg, faults>>

-----------------------------------------------------------------------------
(* Faults. *)
Fill ==             \* another app takes every free byte
  /\ faults < MaxFaults /\ Free > 0 /\ faults' = faults + 1
  /\ other' = Cap - Used /\ pun' = Settle
  /\ UNCHANGED <<live, ent, df, cat, snap, nid, open, saves, run, wn, eup, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace>>

Snapshot ==         \* Time Machine takes a local snapshot: it holds every block the files hold now
  /\ ~shared /\ faults < MaxFaults /\ faults' = faults + 1
  /\ shared' = TRUE /\ sheld' = {e \in Ck \X Blocks : Live(e)} /\ pun' = Settle
  /\ UNCHANGED <<live, ent, df, cat, snap, nid, open, saves, run, wn, eup, other, tst, tj, rs, rimg, fk, fimg, nospace>>

SnapshotGone ==     \* macOS deletes it, as it does when space runs short
  /\ ~SnapshotLasts /\ shared /\ shared' = FALSE /\ sheld' = {}
  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, tst, tj, rs, rimg, fk, fimg, nospace, faults>>

PowerCut ==         \* every process ends; each punch only the page cache held reaches the drive or not
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ \E P \in SUBSET {e \in Ck \X Blocks : pun[e[1]][e[2]] = "mem"} :
       pun' = [d \in Ck |-> [b \in Blocks |->
                 IF pun[d][b] = "mem" THEN (IF <<d, b>> \in P THEN "dur" ELSE "no") ELSE pun[d][b]]]
  /\ eup' = FALSE /\ run' = FALSE /\ tst' = "idle" /\ tj' = 0
  /\ rs' = IF rs.st = "reading" THEN [rs EXCEPT !.st = "failed"] ELSE rs
  /\ fk' = IF fk.st = "reading" THEN [fk EXCEPT !.st = "failed"] ELSE fk
  /\ UNCHANGED <<live, ent, df, cat, snap, nid, open, saves, wn, other, sheld, shared, rimg, fimg, nospace>>

Restart ==
  /\ ~eup /\ eup' = TRUE /\ run' = TRUE
  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, wn, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>

Quiet ==
  /\ eup /\ tst = "idle" /\ rs.st # "reading" /\ fk.st # "reading"
  /\ ~\E j \in Ck : RecoverWork(j)
Rest == Quiet /\ UNCHANGED vars

-----------------------------------------------------------------------------
\* ACTIONS: GWrite GWriteNoSpace Moment TBegin TBeginNoSpace TRecover TPunch TEnd TUnlink TFlush
\*          WbPunch RBegin RRead RApply RFail KBegin KRead KMade KFail Fill Snapshot SnapshotGone
\*          PowerCut Restart Rest
Next ==
  \/ \E b \in Blocks : GWrite(b) \/ GWriteNoSpace(b)
  \/ Moment
  \/ \E j \in Ck : TBegin(j) \/ TBeginNoSpace(j) \/ TRecover(j)
  \/ \E d \in Ck, b \in Blocks : TPunch(d, b) \/ WbPunch(d, b)
  \/ TEnd \/ TFlush
  \/ \E d \in Ck : TUnlink(d)
  \/ \E k \in Ck : RBegin(k) \/ KBegin(k)
  \/ \E b \in Blocks : RRead(b) \/ KRead(b)
  \/ RApply \/ RFail \/ KMade \/ KFail
  \/ Fill \/ Snapshot \/ SnapshotGone \/ PowerCut \/ Restart
  \/ Rest

Fairness ==
  /\ WF_vars(Restart) /\ WF_vars(SnapshotGone)
  /\ WF_vars(\E j \in Ck : TRecover(j))
  /\ WF_vars(\E d \in Ck, b \in Blocks : TPunch(d, b))
  /\ WF_vars(TEnd) /\ WF_vars(\E d \in Ck : TUnlink(d)) /\ WF_vars(TFlush)
  /\ WF_vars(\E b \in Blocks : RRead(b)) /\ WF_vars(RApply) /\ WF_vars(RFail)
  /\ WF_vars(\E b \in Blocks : KRead(b)) /\ WF_vars(KMade) /\ WF_vars(KFail)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
TypeOK ==
  /\ live \in [Blocks -> Vals]
  /\ ent \in [Ck -> [Blocks -> Vals \cup {NONE}]] /\ df \in [Ck -> BOOLEAN]
  /\ pun \in [Ck -> [Blocks -> PStates]]
  /\ cat \in [Ck -> {"none", "taken", "dropped", "gone"}]
  /\ nid \in 1..(MaxCk + 1) /\ open \in 0..MaxCk /\ saves \subseteq Ck
  /\ sheld \subseteq Ck \X Blocks /\ shared \in BOOLEAN /\ (~shared => sheld = {})
  /\ tst \in {"idle", "punching", "unlinking"} /\ tj \in 0..MaxCk
  /\ rs.st \in {"none", "reading", "done", "failed"} /\ fk.st \in {"none", "reading", "made", "failed"}
  /\ rimg \in [Blocks -> Vals \cup {NONE, BAD}] /\ fimg \in [Blocks -> Vals \cup {NONE, BAD}]
  /\ faults \in 0..MaxFaults

FreeOK == Free >= 0

\* Every checkpoint the catalog keeps reads back exactly as its moment: now, and
\* after a power cut now (a punch in the page cache counts as on the drive; the
\* index never changes, so the entry a read uses is the same either way).
AllKeptCheckpointsExact == \A c \in Kept : \A b \in Blocks : ReadBlock(c, b) = snap[c][b]
\* The same, except the checkpoint the engine is dropping while it is up and
\* refuses to read: what a power cut leaves behind.
KeptExactAfterCut == \A c \in Kept : ~Dropping(c) => \A b \in Blocks : ReadBlock(c, b) = snap[c][b]

\* A restore installs, and a fork holds, exactly the checkpoint it was made from.
\* Nothing in the model is damaged, so a CRC mismatch a reader sees is a false alarm.
ForkRestoreIsolation ==
  /\ rs.st = "done" => rimg = snap[rs.k]
  /\ fk.st = "made" => fimg = snap[fk.k]
  /\ rs.st = "reading" => \A b \in Blocks : rimg[b] # NONE => rimg[b] = snap[rs.k][b]
  /\ fk.st = "reading" => \A b \in Blocks : fimg[b] # NONE => fimg[b] = snap[fk.k][b]

\* A drop takes no space at any step, unless a snapshot holds the catalog's block.
ThinStep ==
  \/ \E j \in Ck : TBegin(j) \/ TBeginNoSpace(j) \/ TRecover(j)
  \/ \E d \in Ck, b \in Blocks : TPunch(d, b)
  \/ TEnd \/ TFlush \/ \E d \in Ck : TUnlink(d)
NoZeroWriteAllocation == [][ThinStep /\ ~shared => Free' >= Free]_vars

\* Entries no kept checkpoint reads, and deltas below the oldest kept one.
DeadNow(d, b) == Holds(d, b) /\ Unread_(Kept, d, b)
Reclaimed(d, b) == ~df[d] \/ pun[d][b] = "dur"
\* Once everything is quiet and on the drive, every such entry is freed.
ChainReclaimable == (Quiet /\ \A d \in Ck, b \in Blocks : pun[d][b] # "mem") =>
                      \A d \in Ck, b \in Blocks : DeadNow(d, b) => Reclaimed(d, b)

\* Liveness.
Reclaims == \A d \in Ck, b \in Blocks : DeadNow(d, b) ~> (Reclaimed(d, b) \/ ~DeadNow(d, b))
FreesWhenFull == (Free = 0 /\ \E d \in Ck, b \in Blocks : DeadNow(d, b) /\ ~Punched(d, b)) ~> (Free > 0)
DropEnds == (tst = "punching") ~> (tst = "idle")
RestoreSucceedsIfNoFault == [](faults = 0 /\ nospace = 0) => ((rs.st = "reading") ~> (rs.st = "done"))
ForkSucceedsIfNoFault == [](faults = 0 /\ nospace = 0) => ((fk.st = "reading") ~> (fk.st = "made"))

\* Witnesses: each must be violated (the state is reached), so no property holds vacuously.
W_DropAtFull == ~(Free = 0 /\ tst = "punching" /\ \E d \in Ck, b \in Blocks : Punchable(d, b))
W_Punched == ~(\E d \in Ck, b \in Blocks : pun[d][b] = "dur" /\ df[d])
W_ChainedUnlink == ~(Cardinality({d \in Ck : cat[d] = "gone"}) >= 2)
W_ReadDuringPunch == ~(rs.st = "reading" /\ tst = "punching" /\ \E b \in Blocks : rimg[b] # NONE)
W_ForkAfterPunch == ~(fk.st = "made" /\ \E d \in Ck, b \in Blocks : Punched(d, b) /\ df[d])
W_RestoreAfterPunch == ~(rs.st = "done" /\ \E d \in Ck, b \in Blocks : pun[d][b] = "dur" /\ df[d])
W_MiddleLink == ~(\E d \in Ck : cat[d] = "dropped" /\ df[d] /\ \E c \in Kept : c < d)
W_SnapRefused == ~(nospace > 0 /\ shared /\ tst = "idle" /\ \E j \in Ck : Droppable(j))
=============================================================================
```

</details>

<details>
<summary><code>SiloPunchholeThin.cfg</code>, the final run</summary>

```
SPECIFICATION Spec
CONSTANTS
  Blocks = {1}
  MaxCk = 4
  MaxW = 2
  MaxFaults = 1
  Cap = 2
  MaxRestore = 1
  ShadowRule = "near"
  CatalogFirst = TRUE
  CheckScope = "used"
  PinReaders = TRUE
  Sweep = TRUE
  UnlinkBelow = TRUE
  SnapshotLasts = FALSE
INVARIANTS
  TypeOK
  FreeOK
  AllKeptCheckpointsExact
  KeptExactAfterCut
  ForkRestoreIsolation
  ChainReclaimable
PROPERTIES
  NoZeroWriteAllocation
  Reclaims
  FreesWhenFull
  DropEnds
  RestoreSucceedsIfNoFault
  ForkSucceedsIfNoFault
```

</details>

<details>
<summary><code>SiloPunchholeMarks.tla</code>, design B, as a diff of <code>SiloPunchholeThin.tla</code></summary>

Its runs: `Blocks = {1}`, `MaxCk = 3`, `MaxW = 2`, `MaxFaults = 2`, `Cap = 2` (`Cap = 3` for the
allocation row, `SnapshotLasts = TRUE` for the clone row), `CheckScope = "all"`, `Marks = TRUE`, the other constants as in the final run. The
diff leaves out one mechanical change: every action that does not set `mark` lists it in its
`UNCHANGED` (TLC refuses an action that leaves a variable unsaid, so a missed one shows at once).

```diff
--- SiloPunchholeThin.tla
+++ SiloPunchholeMarks.tla
@@ -1,4 +1,4 @@
--------------------------- MODULE SiloPunchholeThin --------------------------
+-------------------------- MODULE SiloPunchholeMarks --------------------------
 (* Throwaway trial of Wave 3G's proposal: drop a checkpoint in the middle of  *)
 (* the chain without a merge. The catalog marks it dropped; its delta stays  *)
 (* as a link; every entry of the link deltas that no kept checkpoint reads   *)
@@ -31,7 +31,9 @@
   Sweep,            \* a pass over every link delta, from the catalog alone, runs after each drop
                     \* and after a restart; without it a drop punches its own delta, once
   UnlinkBelow,      \* every delta below the oldest kept checkpoint is unlinked
-  SnapshotLasts     \* what shares the files is never deleted (a clone, not a Time Machine snapshot)
+  SnapshotLasts,    \* what shares the files is never deleted (a clone, not a Time Machine snapshot)
+  Marks,            \* design B: an entry is marked punched in the index, in place, before its punch
+  MarkDurableFirst  \* design B: a punch waits until the flush of its mark succeeded
 
 Ck == 1..MaxCk
 NONE == 100             \* no entry; a block not read yet
@@ -57,10 +59,11 @@
   tst, tj,       \* the drop under way and the checkpoint it drops
   rs, rimg,      \* the restore: record and what it read
   fk, fimg,      \* the fork: record and what it read
-  nospace, faults
+  nospace, faults,
+  mark           \* design B: each entry's index mark: none, in the page cache, on the drive
 
 vars == <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared,
-          tst, tj, rs, rimg, fk, fimg, nospace, faults>>
+          tst, tj, rs, rimg, fk, fimg, nospace, faults, mark>>
 
 -----------------------------------------------------------------------------
 Holds(d, b) == df[d] /\ ent[d][b] # NONE           \* the index lists the block
@@ -71,7 +74,7 @@
 Walked(c) == {e \in (c..MaxCk) \X Blocks : Holds(e[1], e[2])}
 ReadBlock(c, b) ==
   LET U == Users(c, b) IN
-  IF CheckScope = "all" /\ \E e \in Walked(c) : Punched(e[1], e[2]) THEN BAD
+  IF CheckScope = "all" /\ \E e \in Walked(c) : Punched(e[1], e[2]) /\ ~(Marks /\ mark[e[1]][e[2]] # "no") THEN BAD
   ELSE IF U = {} THEN live[b]
   ELSE IF Punched(Min(U), b) THEN BAD
   ELSE ent[Min(U)][b]
@@ -124,7 +127,7 @@
   /\ tst = "idle" /\ tj = 0
   /\ rs = [st |-> "none", k |-> 0, sv |-> 0] /\ rimg = Unread
   /\ fk = [st |-> "none", k |-> 0] /\ fimg = Unread
-  /\ nospace = 0 /\ faults = 0
+  /\ nospace = 0 /\ faults = 0 /\ mark = [c \in Ck |-> NoP]
 
 -----------------------------------------------------------------------------
 (* The guest writes. The first change to a block after the moment copies its *)
@@ -179,8 +182,34 @@
   /\ tj' = j /\ tst' = "punching"
   /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, rs, rimg, fk, fimg, nospace, faults>>
 
+MarkReady(d, b) == ~Marks \/ (IF MarkDurableFirst THEN mark[d][b] = "dur" ELSE mark[d][b] # "no")
+MemMarks == {e \in Ck \X Blocks : mark[e[1]][e[2]] = "mem"}
+
+TMark(d, b) ==      \* design B: rewrite the index entry in place, in the page cache
+  /\ eup /\ tst = "punching" /\ Marks /\ Punchable(d, b) /\ mark[d][b] = "no"
+  /\ mark' = [mark EXCEPT ![d][b] = "mem"]
+  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>
+
+TMarkFlush ==       \* F_FULLFSYNC of the index; a block a snapshot shares needs a new one
+  /\ eup /\ tst = "punching" /\ Marks /\ MemMarks # {}
+  /\ ~shared \/ Free >= 1
+  /\ mark' = [d \in Ck |-> [b \in Blocks |-> IF mark[d][b] = "mem" THEN "dur" ELSE mark[d][b]]]
+  /\ other' = IF shared THEN other + 1 ELSE other
+  /\ pun' = Settle
+  /\ UNCHANGED <<live, ent, df, cat, snap, nid, open, saves, run, wn, eup, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>
+
+TMarkNoSpace ==     \* measured: pwrite succeeds, F_FULLFSYNC fails with ENOSPC
+  /\ eup /\ tst = "punching" /\ Marks /\ MemMarks # {} /\ shared /\ Free = 0
+  /\ IF MarkDurableFirst THEN tst' = "idle" /\ tj' = 0 ELSE UNCHANGED <<tst, tj>>
+  /\ nospace' = 1
+  /\ UNCHANGED <<live, ent, df, pun, mark, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, rs, rimg, fk, fimg, faults>>
+
+WbMark(d, b) ==     \* the page cache reaches the drive on its own, where the block is not shared
+  /\ mark[d][b] = "mem" /\ ~shared /\ mark' = [mark EXCEPT ![d][b] = "dur"]
+  /\ UNCHANGED <<live, ent, df, pun, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>
+
 TPunch(d, b) ==     \* F_PUNCHHOLE of the entry's 4 KiB of data: reads see zeroes, the unit is free
-  /\ eup /\ tst = "punching" /\ Punchable(d, b)
+  /\ eup /\ tst = "punching" /\ Punchable(d, b) /\ MarkReady(d, b)
   /\ pun' = [pun EXCEPT ![d][b] = "mem"]
   /\ UNCHANGED <<live, ent, df, cat, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>
 
@@ -195,7 +224,7 @@
 TUnlink(d) ==       \* unlink a delta below the oldest kept checkpoint and flush the folder
   /\ eup /\ tst = "unlinking" /\ UnlinkBelow /\ Below(d)
   /\ df' = [df EXCEPT ![d] = FALSE] /\ ent' = [ent EXCEPT ![d] = EmptyDelta]
-  /\ pun' = [Settle EXCEPT ![d] = NoP]
+  /\ pun' = [Settle EXCEPT ![d] = NoP] /\ mark' = [mark EXCEPT ![d] = NoP]
   /\ cat' = [cat EXCEPT ![d] = "gone"]
   /\ UNCHANGED <<live, snap, nid, open, saves, run, wn, eup, other, sheld, shared, tst, tj, rs, rimg, fk, fimg, nospace, faults>>
 
@@ -287,9 +316,11 @@
 
 PowerCut ==         \* every process ends; each punch only the page cache held reaches the drive or not
   /\ faults < MaxFaults /\ faults' = faults + 1
-  /\ \E P \in SUBSET {e \in Ck \X Blocks : pun[e[1]][e[2]] = "mem"} :
-       pun' = [d \in Ck |-> [b \in Blocks |->
-                 IF pun[d][b] = "mem" THEN (IF <<d, b>> \in P THEN "dur" ELSE "no") ELSE pun[d][b]]]
+  /\ \E P \in SUBSET {e \in Ck \X Blocks : pun[e[1]][e[2]] = "mem"}, M \in SUBSET MemMarks :
+       /\ pun' = [d \in Ck |-> [b \in Blocks |->
+                    IF pun[d][b] = "mem" THEN (IF <<d, b>> \in P THEN "dur" ELSE "no") ELSE pun[d][b]]]
+       /\ mark' = [d \in Ck |-> [b \in Blocks |->
+                    IF mark[d][b] = "mem" THEN (IF <<d, b>> \in M THEN "dur" ELSE "no") ELSE mark[d][b]]]
   /\ eup' = FALSE /\ run' = FALSE /\ tst' = "idle" /\ tj' = 0
   /\ rs' = IF rs.st = "reading" THEN [rs EXCEPT !.st = "failed"] ELSE rs
   /\ fk' = IF fk.st = "reading" THEN [fk EXCEPT !.st = "failed"] ELSE fk
@@ -305,15 +336,16 @@
 Rest == Quiet /\ UNCHANGED vars
 
 -----------------------------------------------------------------------------
-\* ACTIONS: GWrite GWriteNoSpace Moment TBegin TBeginNoSpace TRecover TPunch TEnd TUnlink TFlush
+\* ACTIONS: GWrite GWriteNoSpace Moment TBegin TBeginNoSpace TRecover TMark TMarkFlush TMarkNoSpace
+\*          WbMark TPunch TEnd TUnlink TFlush
 \*          WbPunch RBegin RRead RApply RFail KBegin KRead KMade KFail Fill Snapshot SnapshotGone
 \*          PowerCut Restart Rest
 Next ==
   \/ \E b \in Blocks : GWrite(b) \/ GWriteNoSpace(b)
   \/ Moment
   \/ \E j \in Ck : TBegin(j) \/ TBeginNoSpace(j) \/ TRecover(j)
-  \/ \E d \in Ck, b \in Blocks : TPunch(d, b) \/ WbPunch(d, b)
-  \/ TEnd \/ TFlush
+  \/ \E d \in Ck, b \in Blocks : TPunch(d, b) \/ WbPunch(d, b) \/ TMark(d, b) \/ WbMark(d, b)
+  \/ TEnd \/ TFlush \/ TMarkFlush \/ TMarkNoSpace
   \/ \E d \in Ck : TUnlink(d)
   \/ \E k \in Ck : RBegin(k) \/ KBegin(k)
   \/ \E b \in Blocks : RRead(b) \/ KRead(b)
@@ -325,6 +357,7 @@
   /\ WF_vars(Restart) /\ WF_vars(SnapshotGone)
   /\ WF_vars(\E j \in Ck : TRecover(j))
   /\ WF_vars(\E d \in Ck, b \in Blocks : TPunch(d, b))
+  /\ WF_vars(\E d \in Ck, b \in Blocks : TMark(d, b)) /\ WF_vars(TMarkFlush) /\ WF_vars(TMarkNoSpace)
   /\ WF_vars(TEnd) /\ WF_vars(\E d \in Ck : TUnlink(d)) /\ WF_vars(TFlush)
   /\ WF_vars(\E b \in Blocks : RRead(b)) /\ WF_vars(RApply) /\ WF_vars(RFail)
   /\ WF_vars(\E b \in Blocks : KRead(b)) /\ WF_vars(KMade) /\ WF_vars(KFail)
@@ -365,9 +398,13 @@
 \* A drop takes no space at any step, unless a snapshot holds the catalog's block.
 ThinStep ==
   \/ \E j \in Ck : TBegin(j) \/ TBeginNoSpace(j) \/ TRecover(j)
-  \/ \E d \in Ck, b \in Blocks : TPunch(d, b)
-  \/ TEnd \/ TFlush \/ \E d \in Ck : TUnlink(d)
+  \/ \E d \in Ck, b \in Blocks : TPunch(d, b) \/ TMark(d, b)
+  \/ TEnd \/ TFlush \/ TMarkFlush \/ TMarkNoSpace \/ \E d \in Ck : TUnlink(d)
 NoZeroWriteAllocation == [][ThinStep /\ ~shared => Free' >= Free]_vars
+\* Design B: the same, snapshot or not.
+NoAllocationEvenShared == [][ThinStep => Free' >= Free]_vars
+\* Design B: flushing a mark takes no space.
+MarkFlushNoAlloc == [][TMarkFlush => Free' >= Free]_vars
 
 \* Entries no kept checkpoint reads, and deltas below the oldest kept one.
 DeadNow(d, b) == Holds(d, b) /\ Unread_(Kept, d, b)
```

</details>

<details>
<summary><code>apfsfull.c</code> and <code>apfsfull2.c</code>, the measurement of 2.6</summary>

`cc -O2 -o apfsfull apfsfull.c && ./apfsfull /path/to/mounted/volume`, on a scratch APFS image.

```c
/* Measures, on an APFS volume filled to the last block, whether an in-place
   overwrite and F_PUNCHHOLE need free space, with and without a clone sharing
   the blocks. Usage: apfsfull DIR */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mount.h>
#include <sys/clonefile.h>

#define BS 4096
static char *dir;
static long long freeb(void){ struct statfs s; statfs(dir,&s); return (long long)s.f_bavail*s.f_bsize; }
static int mk(const char*n,int blocks){ char p[512]; snprintf(p,512,"%s/%s",dir,n);
  int fd=open(p,O_RDWR|O_CREAT|O_TRUNC,0644); char b[BS];
  for(int i=0;i<blocks;i++){ memset(b,'A'+(i%26),BS); if(pwrite(fd,b,BS,(off_t)i*BS)!=BS){perror("mk");exit(1);} }
  fcntl(fd,F_FULLFSYNC); return fd; }
static void fill(void){ char p[512]; snprintf(p,512,"%s/filler",dir);
  int fd=open(p,O_RDWR|O_CREAT|O_APPEND,0644); char b[BS]; memset(b,'F',BS); long n=0;
  while(write(fd,b,BS)==BS) n++;
  int e=errno; fcntl(fd,F_FULLFSYNC);
  /* top off with smaller writes */
  while(write(fd,b,512)==512) n++;
  fcntl(fd,F_FULLFSYNC); close(fd);
  printf("  filled: %ld writes, last errno %s, free now %lld\n",n,strerror(e),freeb()); }
static void unfill(void){ char p[512]; snprintf(p,512,"%s/filler",dir); unlink(p); sync(); }
static int punch(int fd,off_t off,off_t len){ struct fpunchhole ph={0}; ph.fp_offset=off; ph.fp_length=len;
  return fcntl(fd,F_PUNCHHOLE,&ph); }
static void ow(int fd,off_t off,const char*what){ char b[32]; memset(b,'Z',32);
  ssize_t r=pwrite(fd,b,32,off); int e=errno; int s=fcntl(fd,F_FULLFSYNC); int e2=errno;
  printf("  in-place 32 B overwrite %s: pwrite=%zd (%s), F_FULLFSYNC=%d (%s), free %lld\n",what,r,r<0?strerror(e):"ok",s,s<0?strerror(e2):"ok",freeb()); }

int main(int argc,char**argv){ dir=argv[1]; char p[512];
  printf("case 1: no clone\n");
  int d=mk("delta.data",512), x=mk("delta.idx",1);
  fill();
  ow(x,64,"of the index (unshared)");
  ow(d,(off_t)7*BS+100,"of a data block (unshared)");
  long long f0=freeb(); int r=punch(d,(off_t)10*BS,BS); int e=errno; fcntl(d,F_FULLFSYNC);
  printf("  F_PUNCHHOLE one aligned block mid-file: %d (%s), free %lld -> %lld\n",r,r<0?strerror(e):"ok",f0,freeb());
  r=punch(d,(off_t)20*BS+512,BS); e=errno; printf("  F_PUNCHHOLE unaligned offset: %d (%s)\n",r,r<0?strerror(e):"ok");
  r=punch(d,(off_t)30*BS,1000); e=errno; printf("  F_PUNCHHOLE unaligned length: %d (%s)\n",r,r<0?strerror(e):"ok");
  /* refill to zero, then fragment the extent map hole by hole */
  fill();
  int ok=0, fail=0, firste=0; f0=freeb();
  for(int i=40;i<500;i+=2){ r=punch(d,(off_t)i*BS,BS); if(r==0) ok++; else { fail++; if(!firste) firste=errno; } }
  fcntl(d,F_FULLFSYNC);
  printf("  230 alternate single-block punches at 0 free: %d ok, %d failed (%s), free %lld -> %lld (punched %d KiB)\n",ok,fail,fail?strerror(firste):"-",f0,freeb(),ok*4);
  close(d); close(x); unfill();
  snprintf(p,512,"%s/delta.data",dir); unlink(p); snprintf(p,512,"%s/delta.idx",dir); unlink(p); sync();

  printf("case 2: the files cloned (clonefile), as a snapshot or a clone would share them\n");
  d=mk("delta.data",512); x=mk("delta.idx",1); close(d); close(x);
  char a[512],b2[512];
  snprintf(a,512,"%s/delta.data",dir); snprintf(b2,512,"%s/clone.data",dir); if(clonefile(a,b2,0)){perror("clonefile");return 1;}
  snprintf(a,512,"%s/delta.idx",dir); snprintf(b2,512,"%s/clone.idx",dir); if(clonefile(a,b2,0)){perror("clonefile");return 1;}
  snprintf(a,512,"%s/delta.data",dir); d=open(a,O_RDWR); snprintf(a,512,"%s/delta.idx",dir); x=open(a,O_RDWR);
  fill();
  ow(x,64,"of the index (shared with a clone)");
  ow(d,(off_t)7*BS+100,"of a data block (shared with a clone)");
  f0=freeb(); r=punch(d,(off_t)10*BS,BS*16); e=errno; fcntl(d,F_FULLFSYNC);
  printf("  F_PUNCHHOLE 16 aligned shared blocks: %d (%s), free %lld -> %lld\n",r,r<0?strerror(e):"ok",f0,freeb());
  char rb[BS]; ssize_t n=pread(d,rb,BS,(off_t)10*BS); int zero=1; for(int i=0;i<BS;i++) if(rb[i]) zero=0;
  printf("  punched range reads back: %zd bytes, all zero=%d; clone keeps its bytes: ",n,zero);
  snprintf(a,512,"%s/clone.data",dir); int cfd=open(a,O_RDONLY); pread(cfd,rb,BS,(off_t)10*BS); printf("%c\n",rb[0]);
  close(cfd); close(d); close(x); unfill();
  return 0; }
```

```c
/* After an in-place overwrite of a block shared with a clone fails its flush
   with ENOSPC on a full APFS volume: what reads see, what F_BARRIERFSYNC says,
   and whether the change reaches the drive once space is back. Usage: apfsfull2 DIR */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mount.h>
#include <sys/clonefile.h>
#define BS 4096
static char *dir; char p[512];
static void fill(void){ snprintf(p,512,"%s/filler",dir); int fd=open(p,O_RDWR|O_CREAT|O_APPEND,0644);
  char b[BS]; memset(b,'F',BS); while(write(fd,b,BS)==BS); while(write(fd,b,512)==512); fcntl(fd,F_FULLFSYNC); close(fd); }
int main(int argc,char**argv){ dir=argv[1]; char a[512],c[512];
  snprintf(a,512,"%s/idx",dir); int fd=open(a,O_RDWR|O_CREAT|O_TRUNC,0644); char b[BS]; memset(b,'A',BS);
  pwrite(fd,b,BS,0); fcntl(fd,F_FULLFSYNC); close(fd);
  snprintf(c,512,"%s/idx.clone",dir); clonefile(a,c,0);
  fd=open(a,O_RDWR); fill();
  char z='Z'; ssize_t r=pwrite(fd,&z,1,64); int s1=fcntl(fd,F_BARRIERFSYNC); int e1=errno;
  int s2=fcntl(fd,F_FULLFSYNC); int e2=errno; int s3=fsync(fd); int e3=errno;
  char rb; pread(fd,&rb,1,64);
  printf("pwrite=%zd F_BARRIERFSYNC=%d(%s) F_FULLFSYNC=%d(%s) fsync=%d(%s) read back '%c'\n",r,s1,s1?strerror(e1):"ok",s2,s2?strerror(e2):"ok",s3,s3?strerror(e3):"ok",rb);
  close(fd);
  int fd2=open(a,O_RDONLY); pread(fd2,&rb,1,64); printf("reopened, read back '%c'\n",rb); close(fd2);
  snprintf(p,512,"%s/filler",dir); unlink(p); sync();
  fd=open(a,O_RDWR); int s4=fcntl(fd,F_FULLFSYNC); pread(fd,&rb,1,64); printf("space back: F_FULLFSYNC=%d read back '%c'\n",s4,rb); close(fd);
  return 0; }
```

</details>

## 3. Part B: Wave 3C's models counter-audited

Wave 3C's `ReceiptLineage.tla`, `ReceiptLineage.cfg`, `MatcherRing.tla` and `MatcherRing.cfg` were
copied from its report unchanged. The positive properties of 3.1 are in modules that `EXTENDS` them.
The changes of 3.2 to 3.4 add variables, so they are copies with the changes printed as diffs. The
bounds are smaller than Wave 3C's to keep each run short, except the run that says otherwise:
`ReceiptLineage` with two writes, three checkpoints, one restore, one fork, one drop and one crash;
`MatcherRing` with two writes, two checkpoints, one restore, one crash, one claim and a ring of one.

| Run | Spec | States generated, distinct, depth | Time | Result |
|---|---|---|---|---|
| Wave 3C's protocol and properties, with the three new progress properties | `LineageProgress` | 82,999, 43,362, 18 | 29 s | no error |
| The same, the helper failing every checkpoint | `LineageProgress`, `SpecV` | 175, 95, 9 | 0 s | Wave 3C's properties: no error. `CpSucceeds`: violated, 8 states |
| Wave 3C's protocol and properties, with `HonestExact` and `AttributedIfNoFault` | `MatcherProgress` | 197,913, 98,811, 18 | 12 s | no error |
| The same at Wave 3C's bounds (three writes) | `MatcherProgress` | 10,080,152, 4,792,910, 22 | 19 min 05 s | no error; Wave 3C's own counts exactly, so the extracted spec is its spec; the liveness properties over 14,378,730 states of their tableau |
| The matcher calling every fact "gap" | `MatcherProgress`, `SpecV` | 197,913, 98,811, 18 | 10 s | Wave 3C's properties: no error, every action fired. `HonestExact`: violated, 5 states. `AttributedIfNoFault`: violated, 14 states |
| Network facts, the boundary in the barrier | `ReceiptLineageNet`, one write and one network event | 104,260, 53,118, 18 | 11 s | no error |
| The same, the barrier for the disk only | `ReceiptLineageNet` | 343, 255, 9 | 0 s | `NetInItsStretch`, 5 states; `NetNotAcrossRestore`, 10 states |
| Network facts in the matcher, the boundary in the barrier | `MatcherRingNet` | 461,242, 231,447, 18 | 24 s | no error |
| The same, the barrier for the disk and the ring only | `MatcherRingNet` | 51,162, 31,044, 10 | 1 s | `EpistemicSeparation`, 10 states |
| Operations on different computers at once, two forks | `ReceiptLineageConc`, one write | 385,453, 153,507, 18 | 55 s | no error |
| The guest runs past the moment; the line at the moment | `ReceiptLineageMoment` | 1,972,550, 953,324, 22 | 6 min 33 s | no error |
| The same, the barrier as Wave 3C states it | `ReceiptLineageMoment` | 261, 184, 8 | 0 s | `EndingAtExact`, 6 states |

Every run that passed checked Wave 3C's invariants (`TypeOK`, `BooksBalance`, `CausalSpanExact`,
`EndingAtExact`, `NoSilentDrop`, `FactsFromWrites` for the lineage; `TypeOK`, `BooksBalance`,
`EpistemicSeparation`, `HonestAttributed` for the matcher, with `InnocentNotFramed` in the network runs)
and its step and liveness properties (`AppendOnly`, `CrossForkMonotonic`, `FactsLand`, `OpsFinish`;
`AppendOnly`, `OpinionsFinal`, `ReceiptsStable`, `AllMatched`, `OpsFinish`), with deadlock checking on
and the dead-action gate passed. The run of the helper that never takes a checkpoint passes
`--allow-dead-actions`: with no checkpoint, restores and forks have nothing to do.

### 3.1 Positive progress with no fault

Wave 2H's C4 and Wave 3G's 3.2 found that liveness of the form "every operation ends" holds for a
protocol in which every start fails. Wave 3C's properties have the same gap.

- **`ReceiptLineage`.** `OpsFinish` says an operation ends; `FactsLand` says facts land. A helper
  that answers every checkpoint "failed" (its `CpCommit` replaced by a step that ends the operation
  with no line) satisfies both. It satisfies every invariant too: each says something of every
  checkpoint taken, and none is.
  New: `CpSucceeds` (a checkpoint begun is taken), `ForkSucceeds`, `RestoreSucceeds`. Nothing in
  Wave 3C's model makes a checkpoint fail, so they need no fault condition.
- **`MatcherRing`.** `HonestAttributed` lets an honest write be "gap"; `BooksBalance` counts "gap" as
  unattributed; `AllMatched` counts any opinion. A matcher that calls every fact "gap" satisfies all of
  them, in a run where every action, `Finalize` included, fires. New: `HonestExact` (an honest write,
  unclaimed, with no gap in its window, is shown as its run's) and `AttributedIfNoFault` (with no crash,
  claim, lost report or hidden write, every write ends attributed to its run).

### 3.2 Network facts out of order with disk facts

The plan's receipts hold hosts reached and bytes sent (`receipts-of-work`). The boundary, like every
source, numbers its lines and keeps each one until the recorder acknowledges it, across an engine crash
(`sources-number-their-lines`). Wave 3C models disk facts only, and its rule 3 makes a
checkpoint's, a save's and a restore's line wait for the disk source.

`ReceiptLineageNet` adds network events: made while the guest runs, seen by the boundary at once,
delivered in order on their own stream, never taken back by a restore. `NetInItsStretch` says a network
fact lands after the same line that preceded its event.

- **Without the boundary in the barrier**, 5 states: `C1` reaches a host, checkpoint 1's line is
  written (the disk source has nothing in flight), then the network fact lands. It is in the receipt
  that starts at checkpoint 1, not in the one that ends there.
- **Across a restore**, 10 states (`NetNotAcrossRestore`): `C1` takes checkpoint 1, reaches a host,
  and goes back to checkpoint 1; the save and the restore's line wait only for the disk. The network
  fact lands after the line that went back. It is shown on the branch that continues from checkpoint 1,
  which never made the request, and is missing from the receipt that ends at the save.

`MatcherRingNet` adds the same events to the matcher: the kernel reports them like writes, keyed by
guest state a restore takes back (a source port), and the boundary delivers their facts.

- **Without the boundary in the barrier**, 10 states: `R1` writes a file (its report fills the ring of
  one) and opens a connection (its report is lost: a gap at number 1). The file's fact lands and is
  called "gap", as Wave 3C's rule 6 says. Checkpoint 1's line is written. The connection's fact lands after it; its gap
  window starts at that line (kernel number 2), so the lost report at 1 is outside it, and the
  connection is called "no report", the sign of a hidden act, though `R1` made it in the open.

With the boundary in the barrier both models pass. The barrier is one way; section 4 proposes another.

### 3.3 Operations on two computers at once

Wave 3C ran one operation at a time over all computers. `ReceiptLineageConc` lets each computer have
its own: a checkpoint, a restore or a drop starts when that computer has none under way, and a fork
starts while its source takes a checkpoint or goes back, but not while the source is made or dropped
(as the comment on `finish` in `engine/src/core/core.zig` says). With two forks, a fork of `C1` races
a restore of `C1`, a checkpoint of `C1`, a second fork of `C1`, and the drop of `C1` begun after the
fork. No error,
`CrossForkMonotonic` included: a record only holds its own computer's lines and a checkpoint never
changes, so Wave 3C's reduction loses nothing its properties check.

### 3.4 The guest runs past a checkpoint's moment

`checkpoint-per-system` takes a checkpoint as "a pointer swap between two hook calls (under 1 µs)"
while the computer runs. The helper then flushes `disk.raw` and reports, and only then does the engine
write the line. Wave 3C's `Write` is disabled during every operation, so its model never has a write
between the moment and the line.

`ReceiptLineageMoment` splits a checkpoint into its moment (the disk is captured, the guest goes on) and
its line.

- **The barrier as Wave 3C states it** ("written only once the disk source has delivered every write
  before them"), 6 states: the moment, a write, its fact, the line. The write is after the moment, so
  not on checkpoint 1's disk, and its fact is before the line, so in the receipt ending at checkpoint 1.
  `EndingAtExact` fails. A guest that never stops writing could also hold the line back for ever, since
  the barrier waits for an empty stream; that is argued, not checked, since the model bounds writes.
- **The line at the moment**: the barrier waits for the facts of writes before the moment, and the
  facts of writes after it wait for the line. No error, with Wave 3C's liveness properties.

`MatcherRing` has the same simplification: its gap window starts at the kernel number of the last
checkpoint line. With a running guest that must be the kernel number at the moment. This was not
checked.

### 3.5 `4b37a5d5d` on Wave 4D

Read only, with `git`. `4b37a5d5d` (`ReceiptCut.swift` and `ReceiptCutTests.swift`) is in neither
`main` nor `fix/mac-app-unified-hardening` (its head is `23764b5ad`). `git merge-tree --write-tree
--merge-base=4b37a5d5d^ fix/mac-app-unified-hardening 4b37a5d5d` exits 0 with no conflict, and both
files in the tree it writes are byte for byte the ones of `4b37a5d5d`. Since their common base
`d83c1a5c0`, Wave 4D changes neither file; its nearest change is a label in `History.swift`
("Computers" to "Lifecycle"), which `ReceiptCut` does not use. The app was not built or tested on the
merged tree.

### 3.6 The modules

<details>
<summary><code>LineageProgress.tla</code> and <code>MatcherProgress.tla</code>, section 3.1</summary>

```tla
---------------------------- MODULE LineageProgress ----------------------------
(* Wave 4H counter-audit of Wave 3C's ReceiptLineage: positive progress.      *)
(* Wave 3C's module is extended unchanged.                                     *)
EXTENDS ReceiptLineage

\* A checkpoint begun is taken; a fork begun is made. Nothing in the model makes either fail.
CpSucceeds == \A c \in Comps : \A n \in 0..MaxCp : (op[c].k = "cp" /\ Len(cps) = n) ~> (Len(cps) > n)
ForkSucceeds == \A c \in Comps : (op[c].k = "fork") ~> (c \in live)
RestoreSucceeds == \A c \in Comps : \A n \in 0..(MaxCp + MaxRestore + 1) :
    (op[c].k = "restore" /\ Len(rec[c]) = n) ~>
        (\E i \in (n + 1)..Len(rec[c]) : rec[c][i].t = "cp" /\ ~rec[c][i].taken)

\* Planted: a helper that answers every checkpoint "failed"; the operation ends with no line.
CpAbort(c) ==
    /\ up /\ op[c].k = "cp" /\ Flushed(c)
    /\ op' = [op EXCEPT ![c] = None]
    /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, lostF, rec, nRestore, nFork, nDrop, nCrash>>
NextV ==
    \/ \E c \in Comps : Write(c)
    \/ \E c \in Comps, w \in 1..MaxW : EmitFact(c, w) \/ Reconcile(c, w)
    \/ \E c \in Comps : CpBegin(c) \/ CpAbort(c) \/ RestoreSave(c) \/ RestoreCommit(c)
    \/ \E c \in Comps, t \in 1..MaxCp : RestoreBegin(c, t) \/ ForkBegin(c, t)
    \/ \E c \in Comps : ForkCommit(c) \/ DropBegin(c) \/ DropCommit(c)
    \/ Crash \/ Restart
    \/ Done
FairnessV ==
    /\ WF_vars(Restart)
    /\ \A c \in Comps :
        /\ WF_vars(\E w \in 1..MaxW : EmitFact(c, w))
        /\ WF_vars(\E w \in 1..MaxW : Reconcile(c, w))
        /\ WF_vars(CpAbort(c)) /\ WF_vars(RestoreSave(c)) /\ WF_vars(RestoreCommit(c))
        /\ WF_vars(ForkCommit(c)) /\ WF_vars(DropCommit(c))
SpecV == Init /\ [][NextV]_vars /\ FairnessV
=============================================================================
```

```tla
---------------------------- MODULE MatcherProgress ----------------------------
(* Wave 4H counter-audit of Wave 3C's MatcherRing: positive progress.         *)
(* Wave 3C's module is extended unchanged.                                     *)
EXTENDS MatcherRing

FactOf(w) == rec[CHOOSE i \in FactIdx(rec) : rec[i].w = w]
GapIn(w) == LET f == FactOf(w) IN \E g \in gaps : g.ep = f.ep /\ f.lo <= g.n /\ g.n < f.mk
\* A write reported once, unclaimed, with no gap in its window, is shown as its run's: never as a gap.
HonestExact ==
    \A w \in 1..Len(wr) :
        (pub[w] # None /\ ~wr[w].hidden /\ ~Claimed(w) /\ ~GapIn(w))
            => pub[w] = [k |-> "attr", run |-> wr[w].run]
\* With no crash, no claim, no lost report and no hidden write, every write ends attributed to its run.
AttributedIfNoFault ==
    [](nCrash = 0 /\ nClaim = 0 /\ gaps = {} /\ \A w \in 1..Len(wr) : ~wr[w].hidden)
        => <>[](\A w \in 1..Len(wr) : pub[w] = [k |-> "attr", run |-> wr[w].run])

\* Planted: a matcher that calls every fact "gap", the opinion that commits to nothing.
FinalizeV(i) ==
    /\ up /\ i \in FactIdx(rec)
    /\ pub[rec[i].w] = None
    /\ \A j \in FactIdx(rec) : j < i => pub[rec[j].w] # None
    /\ Ready(rec[i])
    /\ pub' = [pub EXCEPT ![rec[i].w] = [k |-> "gap"]]
    /\ UNCHANGED <<up, disk, gk, kq, ep, cps, at, wr, inflight, lostF, rec, ring, reps, gaps, op, nRestore, nCrash, nClaim>>
NextV ==
    \/ \E r \in Runs, h \in BOOLEAN : Write(r, h)
    \/ \E w \in 1..MaxW : Claim(w) \/ EmitFact(w) \/ Reconcile(w)
    \/ Drain
    \/ \E i \in 1..LineMax : FinalizeV(i)
    \/ CpBegin \/ CpCommit
    \/ \E t \in 1..MaxCp : RestoreBegin(t)
    \/ RestoreSave \/ RestoreCommit
    \/ Crash \/ Restart
    \/ Done
FairnessV ==
    /\ WF_vars(Restart) /\ WF_vars(Drain)
    /\ WF_vars(\E w \in 1..MaxW : EmitFact(w)) /\ WF_vars(\E w \in 1..MaxW : Reconcile(w))
    /\ WF_vars(\E i \in 1..LineMax : FinalizeV(i))
    /\ WF_vars(CpCommit) /\ WF_vars(RestoreSave) /\ WF_vars(RestoreCommit)
SpecV == Init /\ [][NextV]_vars /\ FairnessV
=============================================================================
```

</details>

<details>
<summary><code>ReceiptLineageNet.tla</code> and <code>LineageNetFaults.tla</code>, section 3.2</summary>

As a diff of Wave 3C's `ReceiptLineage.tla`. Configuration: Wave 3C's, with `MaxW = 1`, `MaxCp = 3`,
`MaxFork = 1`, `MaxN = 1`, `NetBarrier = TRUE` (or `FALSE`), and `NetInItsStretch` among the
invariants and `NetLands` among the properties. The diff leaves out one mechanical change: every
action of Wave 3C's lists `nN, ncomp, nst, nflight` in its `UNCHANGED`.

```diff
--- ReceiptLineage.tla
+++ ReceiptLineageNet.tla
@@ -1,4 +1,4 @@
--------------------------- MODULE ReceiptLineage --------------------------
+-------------------------- MODULE ReceiptLineageNet --------------------------
 (***************************************************************************)
 (* Receipts cut between checkpoints across restores, forks and drops, from *)
 (* facts that lag behind the writes they are about. Throwaway trial for    *)
@@ -19,7 +19,9 @@
     MaxW, MaxCp, MaxRestore, MaxFork, MaxDrop, MaxCrash,
     Cut,        \* "causal": by the parent each checkpoint line names; "timeslice": by line position, as built
     SaveFirst,  \* a restore first takes a checkpoint of where the computer was
-    CpBarrier   \* a checkpoint's or a restore's line waits until the disk source delivered every write
+    CpBarrier,  \* a checkpoint's or a restore's line waits until the disk source delivered every write
+    MaxN,       \* Wave 4H: network events (bytes sent, a host reached), seen by the boundary
+    NetBarrier  \* Wave 4H: every line that says where the computer is also waits for the boundary
 
 Comps == {C1, C2, C3}
 NoComp == "none"
@@ -41,10 +43,14 @@
     lostF,     \* [Comps -> SUBSET writes]: facts the stream lost in a crash, for the comparer
     rec,       \* [Comps -> Seq(line)]: the record, append-only
     op,        \* [Comps -> op]: an operation under way
-    nRestore, nFork, nDrop, nCrash
+    nRestore, nFork, nDrop, nCrash,
+    nN,        \* Wave 4H: network events so far
+    ncomp,     \* [1..MaxN -> Comps]: the computer each happened in
+    nst,       \* [1..MaxN -> Nat]: the line its stretch starts after, when it happened
+    nflight    \* [Comps -> SUBSET events]: seen by the boundary, not yet in the record
 
 vars == <<up, made, live, origin, disk, cps, at, nW, wc, inflight, lostF, rec, op,
-          nRestore, nFork, nDrop, nCrash>>
+          nRestore, nFork, nDrop, nCrash, nN, ncomp, nst, nflight>>
 
 Max(S) == CHOOSE x \in S : \A y \in S : y <= x
 Content(t) == IF t = 0 THEN {} ELSE cps[t].content
@@ -133,6 +139,8 @@
     /\ rec = [c \in Comps |-> IF c = C1 THEN <<[t |-> "add", p |-> NoComp, cp |-> 0]>> ELSE <<>>]
     /\ op = [c \in Comps |-> None]
     /\ nRestore = 0 /\ nFork = 0 /\ nDrop = 0 /\ nCrash = 0
+    /\ nN = 0 /\ ncomp = [e \in 1..MaxN |-> NoComp] /\ nst = [e \in 1..MaxN |-> 0]
+    /\ nflight = [c \in Comps |-> {}]
 
 \* The guest writes; it runs while the engine is down too, and is paused by an operation.
 Write(c) ==
@@ -159,7 +167,7 @@
     /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, op, nRestore, nFork, nDrop, nCrash>>
 
 Reserved == Cardinality({c \in Comps : op[c].k = "cp" \/ (op[c].k = "restore" /\ ~op[c].saved)})
-Flushed(c) == CpBarrier => (inflight[c] = {} /\ lostF[c] = {})
+Flushed(c) == CpBarrier => (inflight[c] = {} /\ lostF[c] = {} /\ (NetBarrier => nflight[c] = {}))
 \* One operation under way at a time: a record only ever holds its own computer's lines, so
 \* operations on two computers at once change no receipt, and leaving that out keeps the
 \* search small.
@@ -260,7 +268,27 @@
     /\ rec' = [c \in Comps |-> IF lostF[c] # {} THEN Append(rec[c], [t |-> "gap"]) ELSE rec[c]]
     /\ UNCHANGED <<made, live, origin, disk, cps, at, nW, wc, inflight, lostF, op, nRestore, nFork, nDrop, nCrash>>
 
-Quiet == up /\ \A c \in Comps : op[c] = None /\ inflight[c] = {} /\ lostF[c] = {}
+LastReach(c) == Max({k \in 1..Len(rec[c]) : IsReach(rec[c][k])})
+LastReachBefore(c, i) == Max({k \in 1..(i - 1) : IsReach(rec[c][k])})
+
+\* Wave 4H: the guest reaches a host or sends bytes. The boundary sees it at once; its fact
+\* reaches the record later, on a stream of its own. A restore does not take it back.
+Net(c) ==
+    /\ c \in live /\ op[c] = None /\ nN < MaxN
+    /\ nN' = nN + 1
+    /\ ncomp' = [ncomp EXCEPT ![nN + 1] = c]
+    /\ nst' = [nst EXCEPT ![nN + 1] = LastReach(c)]
+    /\ nflight' = [nflight EXCEPT ![c] = @ \cup {nN + 1}]
+    /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, lostF, rec, op, nRestore, nFork, nDrop, nCrash>>
+
+\* The boundary delivers in order; it keeps what the engine has not taken, across a crash.
+EmitNet(c, e) ==
+    /\ up /\ e \in nflight[c] /\ \A v \in nflight[c] : e <= v
+    /\ rec' = [rec EXCEPT ![c] = Append(@, [t |-> "net", e |-> e])]
+    /\ nflight' = [nflight EXCEPT ![c] = @ \ {e}]
+    /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, lostF, op, nRestore, nFork, nDrop, nCrash, nN, ncomp, nst>>
+
+Quiet == up /\ \A c \in Comps : op[c] = None /\ inflight[c] = {} /\ lostF[c] = {} /\ nflight[c] = {}
 Done == Quiet /\ UNCHANGED vars
 
 Next ==
@@ -270,6 +298,8 @@
     \/ \E c \in Comps, t \in 1..MaxCp : RestoreBegin(c, t) \/ ForkBegin(c, t)
     \/ \E c \in Comps : ForkCommit(c) \/ DropBegin(c) \/ DropCommit(c)
     \/ Crash \/ Restart
+    \/ \E c \in Comps : Net(c)
+    \/ \E c \in Comps, e \in 1..MaxN : EmitNet(c, e)
     \/ Done
 
 Fairness ==
@@ -282,6 +312,7 @@
         /\ WF_vars(RestoreCommit(c))
         /\ WF_vars(ForkCommit(c))
         /\ WF_vars(DropCommit(c))
+        /\ WF_vars(\E e \in 1..MaxN : EmitNet(c, e))
 
 Spec == Init /\ [][Next]_vars /\ Fairness
 
@@ -341,5 +372,12 @@
     [][\A to \in 1..Len(cps) : \A from \in Anc(to) : Receipt(from, to)' = Receipt(from, to)]_vars
 
 FactsLand == <>[](\A w \in 1..nW : w \in FactSet(rec[wc[w]]))
+
+\* Wave 4H: a network fact lands in the stretch it happened in, so the receipt that holds that
+\* stretch holds it, and no receipt on another branch does.
+NetInItsStretch ==
+    \A c \in made : \A i \in 1..Len(rec[c]) :
+        rec[c][i].t = "net" => LastReachBefore(c, i) = nst[rec[c][i].e]
+NetLands == <>[](\A e \in 1..nN : \E i \in 1..Len(rec[ncomp[e]]) : rec[ncomp[e]][i].t = "net" /\ rec[ncomp[e]][i].e = e)
 OpsFinish == \A c \in Comps : [](op[c] # None => <>(op[c] = None))
 =============================================================================
```

```tla
---------------------------- MODULE LineageNetFaults ----------------------------
EXTENDS ReceiptLineageNet
\* A network fact never lands past a line that went back: it would be shown on a branch
\* that never made the request.
NetNotAcrossRestore ==
    \A c \in made : \A i \in 1..Len(rec[c]) :
        rec[c][i].t = "net" =>
            ~\E k \in (nst[rec[c][i].e] + 1)..(i - 1) : rec[c][k].t = "cp" /\ ~rec[c][k].taken
=============================================================================
```

</details>

<details>
<summary><code>MatcherRingNet.tla</code>, section 3.2</summary>

As a diff of Wave 3C's `MatcherRing.tla`. Configuration: Wave 3C's, with `MaxW = 2` and
`NetBarrier = TRUE` (or `FALSE`), and `InnocentNotFramed` among the invariants. The diff leaves out
one mechanical change: every action of Wave 3C's but `Write` lists `ninflight` in its `UNCHANGED`.

```diff
--- MatcherRing.tla
+++ MatcherRingNet.tla
@@ -1,4 +1,4 @@
---------------------------- MODULE MatcherRing ---------------------------
+--------------------------- MODULE MatcherRingNet ---------------------------
 (***************************************************************************)
 (* Reports from the kernel ring matched to facts seen from outside, on one *)
 (* computer that takes checkpoints and goes back to them, with receipts    *)
@@ -29,7 +29,8 @@
     NewCountOnGoBack,  \* a restore opens a new count: what comes after carries a new epoch
     RingBarrier,       \* a restore waits until the ring is drained
     GapTaints,         \* a kernel gap in a fact's window makes it unattributed: gap
-    Smear              \* planted: a fact with no report in a gap window goes to the latest run
+    Smear,             \* planted: a fact with no report in a gap window goes to the latest run
+    NetBarrier         \* Wave 4H: a checkpoint's, a save's and a restore's line also wait for the boundary
 
 Runs == {R1, R2}
 Hostile == R2
@@ -52,10 +53,11 @@
     gaps,      \* SUBSET [ep, n]: reports the kernel lost, exactly
     op,        \* the operation under way
     pub,       \* [1..MaxW -> opinion]: final opinions, stored apart from the record
-    nRestore, nCrash, nClaim
+    nRestore, nCrash, nClaim,
+    ninflight  \* Wave 4H: network events the boundary saw, their facts not yet in the record
 
 vars == <<up, disk, gk, kq, ep, cps, at, wr, inflight, lostF, rec, ring, reps, gaps, op, pub,
-          nRestore, nCrash, nClaim>>
+          nRestore, nCrash, nClaim, ninflight>>
 
 LineMax == 1 + MaxW + MaxCp + MaxRestore + MaxCrash
 Max(S) == CHOOSE x \in S : \A y \in S : y <= x
@@ -115,6 +117,7 @@
     /\ op = None
     /\ pub = [w \in 1..MaxW |-> None]
     /\ nRestore = 0 /\ nCrash = 0 /\ nClaim = 0
+    /\ ninflight = {}
 
 \* The kernel puts a report in the ring, or counts it lost when the ring is full.
 Emit(rp) ==
@@ -123,15 +126,16 @@
     ELSE gaps' = gaps \cup {[ep |-> ep, n |-> rp.n]} /\ UNCHANGED ring
 
 \* The guest runs while the engine is down too, and is paused by an operation.
-Write(r, hidden) ==
+Write(r, hidden, net) ==
     /\ op = None
     /\ Len(wr) < MaxW
     /\ hidden => r = Hostile
     /\ LET w == Len(wr) + 1 IN
-       /\ wr' = Append(wr, [run |-> r, key |-> gk, hidden |-> hidden, n |-> kq, ep |-> ep])
+       /\ wr' = Append(wr, [run |-> r, key |-> gk, hidden |-> hidden, n |-> kq, ep |-> ep, net |-> net])
        /\ gk' = gk + 1
-       /\ disk' = disk \cup {w}
-       /\ inflight' = inflight \cup {w}
+       /\ IF net
+          THEN /\ ninflight' = ninflight \cup {w} /\ UNCHANGED <<disk, inflight>>
+          ELSE /\ disk' = disk \cup {w} /\ inflight' = inflight \cup {w} /\ UNCHANGED ninflight
        /\ IF hidden
           THEN UNCHANGED <<ring, gaps, kq>>
           ELSE kq' = kq + 1 /\ Emit([w |-> w, run |-> r, key |-> gk, n |-> kq])
@@ -141,7 +145,7 @@
 \* as the hostile run's.
 Claim(w) ==
     /\ op = None /\ nClaim < MaxClaim
-    /\ w \in disk /\ wr[w].run # Hostile
+    /\ w \in disk /\ wr[w].run # Hostile /\ ~wr[w].net
     /\ kq' = kq + 1
     /\ Emit([w |-> w, run |-> Hostile, key |-> wr[w].key, n |-> kq])
     /\ nClaim' = nClaim + 1
@@ -172,6 +176,14 @@
     /\ lostF' = lostF \ {w}
     /\ UNCHANGED <<up, disk, gk, kq, ep, cps, at, wr, inflight, ring, reps, gaps, op, pub, nRestore, nCrash, nClaim>>
 
+\* Wave 4H: the boundary delivers in order, on a stream of its own, and keeps what the
+\* engine has not taken across a crash.
+EmitNetFact(w) ==
+    /\ up /\ w \in ninflight /\ \A v \in ninflight : w <= v
+    /\ rec' = Append(rec, FactLine(w))
+    /\ ninflight' = ninflight \ {w}
+    /\ UNCHANGED <<up, disk, gk, kq, ep, cps, at, wr, inflight, lostF, ring, reps, gaps, op, pub, nRestore, nCrash, nClaim>>
+
 \* The matcher takes the facts in the order of the record.
 Finalize(i) ==
     /\ up /\ i \in FactIdx(rec)
@@ -182,7 +194,7 @@
     /\ UNCHANGED <<up, disk, gk, kq, ep, cps, at, wr, inflight, lostF, rec, ring, reps, gaps, op, nRestore, nCrash, nClaim>>
 
 Reserved == IF op.k = "cp" \/ (op.k = "restore" /\ ~op.saved) THEN 1 ELSE 0
-Flushed == inflight = {} /\ lostF = {}
+Flushed == inflight = {} /\ lostF = {} /\ (NetBarrier => ninflight = {})
 
 TakeCp ==
     /\ cps' = Append(cps, [par |-> at, content |-> disk, gk |-> gk, kq |-> kq])
@@ -244,12 +256,13 @@
     /\ UNCHANGED <<disk, gk, kq, ep, cps, at, wr, inflight, lostF, ring, reps, gaps, op, pub, nRestore, nCrash, nClaim>>
 
 Quiet ==
-    /\ up /\ op = None /\ ring = <<>> /\ inflight = {} /\ lostF = {}
+    /\ up /\ op = None /\ ring = <<>> /\ inflight = {} /\ lostF = {} /\ ninflight = {}
     /\ \A i \in FactIdx(rec) : pub[rec[i].w] # None
 Done == Quiet /\ UNCHANGED vars
 
 Next ==
-    \/ \E r \in Runs, h \in BOOLEAN : Write(r, h)
+    \/ \E r \in Runs, h \in BOOLEAN, nt \in BOOLEAN : Write(r, h, nt)
+    \/ \E w \in 1..MaxW : EmitNetFact(w)
     \/ \E w \in 1..MaxW : Claim(w) \/ EmitFact(w) \/ Reconcile(w)
     \/ Drain
     \/ \E i \in 1..LineMax : Finalize(i)
@@ -264,6 +277,7 @@
     /\ WF_vars(Drain)
     /\ WF_vars(\E w \in 1..MaxW : EmitFact(w))
     /\ WF_vars(\E w \in 1..MaxW : Reconcile(w))
+    /\ WF_vars(\E w \in 1..MaxW : EmitNetFact(w))
     /\ WF_vars(\E i \in 1..LineMax : Finalize(i))
     /\ WF_vars(CpCommit)
     /\ WF_vars(RestoreSave)
@@ -294,7 +308,7 @@
             unattr == {w \in facts : pub[w].k \in {"gap", "noreport", "several"}}
             pending == {w \in facts : pub[w] = None}
         IN /\ Cardinality(FactIdx(ls)) = Cardinality(facts)
-           /\ facts = Content(to) \ Content(from)
+           /\ {w \in facts : ~wr[w].net} = Content(to) \ Content(from)
            /\ byRun(R1) \cup byRun(R2) \cup unattr \cup pending = facts
            /\ \A w \in facts : Sound(w)
 
```

</details>

<details>
<summary><code>ReceiptLineageConc.tla</code>, section 3.3</summary>

As a diff of Wave 3C's `ReceiptLineage.tla`. Configuration: Wave 3C's, with `MaxW = 1` and `MaxCp = 3`.

```diff
--- ReceiptLineage.tla
+++ ReceiptLineageConc.tla
@@ -1,4 +1,4 @@
--------------------------- MODULE ReceiptLineage --------------------------
+-------------------------- MODULE ReceiptLineageConc --------------------------
 (***************************************************************************)
 (* Receipts cut between checkpoints across restores, forks and drops, from *)
 (* facts that lag behind the writes they are about. Throwaway trial for    *)
@@ -171,7 +171,7 @@
     /\ at' = [at EXCEPT ![c] = Len(cps) + 1]
 
 CpBegin(c) ==
-    /\ up /\ c \in live /\ NoOp
+    /\ up /\ c \in live /\ op[c] = None
     /\ Len(cps) + Reserved < MaxCp
     /\ op' = [op EXCEPT ![c] = [k |-> "cp"]]
     /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, lostF, rec, nRestore, nFork, nDrop, nCrash>>
@@ -183,7 +183,7 @@
     /\ UNCHANGED <<up, made, live, origin, disk, nW, wc, inflight, lostF, nRestore, nFork, nDrop, nCrash>>
 
 RestoreBegin(c, t) ==
-    /\ up /\ c \in live /\ NoOp
+    /\ up /\ c \in live /\ op[c] = None
     /\ nRestore < MaxRestore
     /\ t \in Held(c)
     /\ SaveFirst => Len(cps) + Reserved < MaxCp
@@ -211,7 +211,7 @@
 
 \* The fork's record starts when the fork does, as `computer_added` does in the engine.
 ForkBegin(src, t) ==
-    /\ up /\ src \in live /\ NoOp
+    /\ up /\ src \in live /\ op[src].k \notin {"drop", "fork"} /\ NextComp \notin made
     /\ nFork < MaxFork
     /\ t \in Held(src)
     /\ made' = made \cup {NextComp}
@@ -230,7 +230,7 @@
     /\ UNCHANGED <<up, made, origin, cps, nW, wc, inflight, lostF, rec, nRestore, nFork, nDrop, nCrash>>
 
 DropBegin(c) ==
-    /\ up /\ c \in live /\ NoOp
+    /\ up /\ c \in live /\ op[c] = None
     /\ nDrop < MaxDrop
     /\ op' = [op EXCEPT ![c] = [k |-> "drop"]]
     /\ nDrop' = nDrop + 1
```

</details>

<details>
<summary><code>ReceiptLineageMoment.tla</code>, section 3.4</summary>

As a diff of Wave 3C's `ReceiptLineage.tla`. Configuration: Wave 3C's, with `MaxCp = 3`, `MaxFork = 1`
and `LineAtMoment = TRUE` (or `FALSE`).

```diff
--- ReceiptLineage.tla
+++ ReceiptLineageMoment.tla
@@ -1,4 +1,4 @@
--------------------------- MODULE ReceiptLineage --------------------------
+-------------------------- MODULE ReceiptLineageMoment --------------------------
 (***************************************************************************)
 (* Receipts cut between checkpoints across restores, forks and drops, from *)
 (* facts that lag behind the writes they are about. Throwaway trial for    *)
@@ -19,7 +19,10 @@
     MaxW, MaxCp, MaxRestore, MaxFork, MaxDrop, MaxCrash,
     Cut,        \* "causal": by the parent each checkpoint line names; "timeslice": by line position, as built
     SaveFirst,  \* a restore first takes a checkpoint of where the computer was
-    CpBarrier   \* a checkpoint's or a restore's line waits until the disk source delivered every write
+    CpBarrier,  \* a checkpoint's or a restore's line waits until the disk source delivered every write
+    LineAtMoment \* Wave 4H: a checkpoint's line goes where its moment is in the fact stream: the
+                 \* barrier waits for the writes before the moment, and the facts of writes after
+                 \* it wait for the line
 
 Comps == {C1, C2, C3}
 NoComp == "none"
@@ -136,7 +139,7 @@
 
 \* The guest writes; it runs while the engine is down too, and is paused by an operation.
 Write(c) ==
-    /\ c \in live /\ op[c] = None
+    /\ c \in live /\ (op[c] = None \/ op[c].k = "cp")
     /\ nW < MaxW
     /\ nW' = nW + 1
     /\ wc' = [wc EXCEPT ![nW + 1] = c]
@@ -144,16 +147,20 @@
     /\ inflight' = [inflight EXCEPT ![c] = @ \cup {nW + 1}]
     /\ UNCHANGED <<up, made, live, origin, cps, at, lostF, rec, op, nRestore, nFork, nDrop, nCrash>>
 
+\* Wave 4H: a write after the moment of a checkpoint whose line is not written yet.
+AfterMoment(c, w) == op[c].k = "cp" /\ op[c].ph = "moment" /\ w > op[c].mw
+HeldBack(c, w) == LineAtMoment /\ AfterMoment(c, w)
+
 \* The disk source delivers commits in order: the oldest write first.
 EmitFact(c, w) ==
-    /\ up /\ w \in inflight[c] /\ \A v \in inflight[c] : w <= v
+    /\ up /\ w \in inflight[c] /\ \A v \in inflight[c] : w <= v /\ ~HeldBack(c, w)
     /\ rec' = [rec EXCEPT ![c] = Append(@, [t |-> "fact", w |-> w])]
     /\ inflight' = [inflight EXCEPT ![c] = @ \ {w}]
     /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, lostF, op, nRestore, nFork, nDrop, nCrash>>
 
 \* The comparer gives back, from the disk, a fact the stream lost.
 Reconcile(c, w) ==
-    /\ up /\ w \in lostF[c] /\ \A v \in lostF[c] : w <= v
+    /\ up /\ w \in lostF[c] /\ \A v \in lostF[c] : w <= v /\ ~HeldBack(c, w)
     /\ rec' = [rec EXCEPT ![c] = Append(@, [t |-> "fact", w |-> w])]
     /\ lostF' = [lostF EXCEPT ![c] = @ \ {w}]
     /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, op, nRestore, nFork, nDrop, nCrash>>
@@ -173,12 +180,26 @@
 CpBegin(c) ==
     /\ up /\ c \in live /\ NoOp
     /\ Len(cps) + Reserved < MaxCp
-    /\ op' = [op EXCEPT ![c] = [k |-> "cp"]]
+    /\ op' = [op EXCEPT ![c] = [k |-> "cp", ph |-> "asked", content |-> {}, mw |-> 0]]
+    /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, lostF, rec, nRestore, nFork, nDrop, nCrash>>
+
+\* Wave 4H: the helper swaps the open delta; the checkpoint is the disk now. The guest goes on.
+CpMoment(c) ==
+    /\ up /\ op[c].k = "cp" /\ op[c].ph = "asked"
+    /\ op' = [op EXCEPT ![c] = [k |-> "cp", ph |-> "moment", content |-> disk[c], mw |-> nW]]
     /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, lostF, rec, nRestore, nFork, nDrop, nCrash>>
 
+\* The line: after every fact of a write before the moment (LineAtMoment), or once the source
+\* has delivered every write in flight (the barrier as Wave 3C states it).
+CpBarrierMet(c) ==
+    IF LineAtMoment
+    THEN CpBarrier => \A v \in inflight[c] \cup lostF[c] : v > op[c].mw
+    ELSE Flushed(c)
 CpCommit(c) ==
-    /\ up /\ op[c].k = "cp" /\ Flushed(c)
-    /\ TakeCp(c)
+    /\ up /\ op[c].k = "cp" /\ op[c].ph = "moment" /\ CpBarrierMet(c)
+    /\ cps' = Append(cps, [owner |-> c, par |-> at[c], content |-> op[c].content])
+    /\ rec' = [rec EXCEPT ![c] = Append(@, [t |-> "cp", cp |-> Len(cps) + 1, par |-> at[c], taken |-> TRUE])]
+    /\ at' = [at EXCEPT ![c] = Len(cps) + 1]
     /\ op' = [op EXCEPT ![c] = None]
     /\ UNCHANGED <<up, made, live, origin, disk, nW, wc, inflight, lostF, nRestore, nFork, nDrop, nCrash>>
 
@@ -266,7 +287,7 @@
 Next ==
     \/ \E c \in Comps : Write(c)
     \/ \E c \in Comps, w \in 1..MaxW : EmitFact(c, w) \/ Reconcile(c, w)
-    \/ \E c \in Comps : CpBegin(c) \/ CpCommit(c) \/ RestoreSave(c) \/ RestoreCommit(c)
+    \/ \E c \in Comps : CpBegin(c) \/ CpMoment(c) \/ CpCommit(c) \/ RestoreSave(c) \/ RestoreCommit(c)
     \/ \E c \in Comps, t \in 1..MaxCp : RestoreBegin(c, t) \/ ForkBegin(c, t)
     \/ \E c \in Comps : ForkCommit(c) \/ DropBegin(c) \/ DropCommit(c)
     \/ Crash \/ Restart
@@ -277,6 +298,7 @@
     /\ \A c \in Comps :
         /\ WF_vars(\E w \in 1..MaxW : EmitFact(c, w))
         /\ WF_vars(\E w \in 1..MaxW : Reconcile(c, w))
+        /\ WF_vars(CpMoment(c))
         /\ WF_vars(CpCommit(c))
         /\ WF_vars(RestoreSave(c))
         /\ WF_vars(RestoreCommit(c))
```

</details>

## Plan challenges

Only what the plan's notes, Wave 2C, Wave 3G and Wave 3C have not already weighed.

1. **`thinning-old-checkpoints`: its notes should name how a checkpoint is removed: by punching
   holes, with P1 to P6, in place of Wave 2C's merge (S7).** Wave 3G proposed it; this trial checks it
   and corrects it. Its rule for which blocks are dead, as Wave 3G wrote it, breaks a kept checkpoint (2.1). Its own
   patched restore, which refuses any entry whose CRC fails, refuses kept checkpoints after a punch
   unless the check is limited to the entries a read uses (P3). The merge also needed every reader of
   the chain locked out; the punched drop needs only the readers of the checkpoint it drops (P4). What
   the build brief must also carry: 4 KiB-aligned delta data, no compression of deltas that may be
   punched, and a sweep after every drop and restart (P5).
2. **`low-disk`: on a full volume with a local snapshot, removing a checkpoint fails, not only frees
   nothing.** The decision's notes already say a snapshot may keep the space. Measured here: an
   overwrite of a block a clone shares is accepted, and its flush fails with `ENOSPC` while reads show the
   new bytes. The catalog's record of a drop is such an overwrite. So under a snapshot, on a full volume,
   the removal the alert asks you to make cannot even be recorded until macOS deletes the snapshot.
   I would write: "On a full disk with a local snapshot, removing checkpoints waits until macOS deletes
   the snapshot, and Disk says so." The same holds for `disk.raw` after a fork, since
   `fork-shares-disk-blocks` shares its blocks with the fork's disk: on a full volume a buffered
   overwrite by the guest would be accepted and fail at its flush (how libkrun opens the image was not
   checked), and the `F_FULLFSYNC` that commits a checkpoint (Wave 2C's S2) can fail with `ENOSPC`.
   Both must count as failures.
3. **`receipts-of-work` and `what-a-receipt-is`: the cut at a checkpoint must hold for every source,
   at the moment.** Wave 3C's rule 3 waits for the disk source before a checkpoint's line. It leaves out
   the boundary (3.2: 5 and 10 states), and the guest's writes between the moment and the line (3.4: 6
   states). Proposed: a checkpoint line names, for each source's count, the number of the last line that
   belongs before its moment, and a receipt cuts each source's lines at those numbers, not at the line's
   place in the record. The disk source can number the moment exactly: the moment is a swap between two
   hook calls, and the disk facts come from the same hook. How the boundary's number at the moment is
   taken is to find out; stopping the vCPUs across the swap and reading the boundary's last number then
   is one way. The two fixes the models checked each lift one simplification: the boundary in the
   barrier (3.2) with the guest paused, and the line at the moment (3.4) for the disk. Together they need
   the boundary's number at the moment.
4. **`reports-matched-to-facts` and `matching-reports-to-facts`: say when a fact may be called a gap,
   not only when it must.** Wave 3C's rule 6 says a gap in a fact's window makes it unattributed. Nothing
   says the matcher may not call a fact a gap otherwise, and a matcher that calls every fact a gap meets
   every property checked (3.1). I would write: "A fact is unattributed because of a kernel gap only when
   that gap sits in its window."

## What was verified and what was not

**Run on polarzero's Mac, 2 December 2026**, in `/tmp/silo-tla-wave4h/`, deleted afterwards:

- Every TLC run in the tables of sections 2 and 3, with the numbers given. Every passing run had
  deadlock checking on and passed the dead-action gate, except the run of the helper that never takes a
  checkpoint, which leaves restores and forks nothing to do.
- Every counterexample quoted is TLC's own shortest trace.
- The APFS measurement of 2.6, on a 40 MB disk image, with the program printed there.
- The `git` checks of 3.5.

**Not done:**

- The models are small: one or two blocks, four or five checkpoint ids, two or three writes, one or two
  faults, one restore and one fork. A bug that needs more is outside what TLC searched. Wave 3C's specs
  ran at smaller bounds than Wave 3C's own runs, except `MatcherProgress` at its bounds.
- No power was cut. The power cut is modeled: any part of what was not flushed survives. That APFS
  commits a punch and a later allocation in order is assumed, not measured.
- No Time Machine local snapshot was made; a clone stood for it. Whether macOS deletes a local
  snapshot fast enough under `ENOSPC` was not measured.
- The space metadata takes is modeled as none. Measured: 36 KiB of 920 KiB freed went to splitting
  extents. Whether a punch can fail with `ENOSPC` when the space APFS keeps for itself is used up was
  not found out.
- The index is taken as unchanged and durable; Wave 3G's index, with its CRCs and footer, is not modeled
  entry by entry.
- No code was written or changed: not `delta.rs`, not the engine, not the app. The app was not built on
  the tree of 3.5.
- The gap window of `MatcherRing` with a running guest (3.4) and network facts lost with no boundary
  journal were not modeled.
- The full `tools/ci/check.sh` was not run.
