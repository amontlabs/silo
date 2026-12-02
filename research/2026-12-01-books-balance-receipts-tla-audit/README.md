# Books balance across restores and forks: the record, the matcher and receipts, model-checked, and the built receipt code audited

1 December 2026, on polarzero's Mac (Apple M4 Max, 16 cores, 64 GB, macOS 26.5), TLC 1.7.4
through `tools/tla/tlc`. A throwaway TLA+ trial (`protocol-model-before-code`) for
`reports-matched-to-facts` and `receipts-of-work`, and an audit of the receipt code built in
`engine/src/loop/server.zig`, `engine/src/receipts/export.zig`,
`app/Sources/SiloAppCore/ReceiptCut.swift` and `History.swift`. The two specs and their
configurations are at the end of this page. No `.tla` or `.cfg` file is in the repository.

This report does not repeat the single-run matcher findings of
[`2026-11-30-kernel-ring-v2-and-matching/`](../2026-11-30-kernel-ring-v2-and-matching/) and of
Wave 2F's counter-audit (raw writes through `/dev/vda`, UDP joins, overlayfs copy-up, serial
reuse, forged launches). It is about what happens across checkpoints, restores, forks, drops,
ring overflow and crashes.

## The answer

The receipt code cuts the record by the position of lines. A restore writes a line that says the
computer went back, and appends what follows to the same record. So a receipt that crosses a
restore holds the branch the restore left, and the receipt a click on a checkpoint opens can start
at a checkpoint that is not the one it came from. The checkpoint lines already name their parent
(`reachCheckpoint` in `engine/src/core/core.zig`); the receipt code does not read it. TLC breaks
`BooksBalance` and `CausalSpanExact` on the time-slice cut in traces of 8 to 12 states, and three
engine tests and two app tests fail on the tree as it is.

The protocol that passes TLC has seven rules. Four of them are not in the plan or not built:

| # | Rule | Where it stands | What TLC shows without it |
|---|---|---|---|
| 1 | A receipt follows the parents checkpoint lines name, across restores as across forks. The receipt ending at `#N` starts at `#N`'s parent. A span between two checkpoints not on one way is refused. | Built for forks, not for restores. **Blocker for `receipts-of-work`.** Needs a decision: see [Plan challenges](#plan-challenges), 1 | A receipt from `#1` to `#3` holds a write `#3` does not have |
| 2 | A restore first takes a checkpoint of where the computer was. | Promised by `restore-to-a-checkpoint`; **not built**: the core's restore takes none, and `CheckpointTrigger.before_restore` is never written. The app's test engine takes one, so the app is tested against behaviour the engine does not have | With the causal cut, the work between the last checkpoint and a restore is in no receipt |
| 3 | A checkpoint's line, a save's and a restore's are written only once the disk source has delivered every write before them, and the comparer has given back what a crash lost. | Not built (no file facts yet). Must be right before file facts enter the record | A write in `#1`'s disk lands in the receipt after `#1` |
| 4 | A restore opens a new count for the computer's reports and facts, and goes back only once the ring is drained. | Not in the plan. `matching-reports-to-facts` keys files by "kernel count epoch" but does not say when it changes. **Blocker for `reports-matched-to-facts`** | A hidden write is shown as the innocent run's, through a file key the restore gave out twice |
| 5 | An opinion is written once, after the ring is drained past the fact's mark. Until then the fact is "not matched yet", which is neither attributed nor unattributed. | Not in the plan: `books-balance` has two buckets | An honest write is called "no report" while its report is still in the ring |
| 6 | A kernel gap makes a fact unattributed when the gap sits in the same count between the last checkpoint or restore line and the fact's mark. | The plan names "a kernel gap" as a reason without the window | An innocent run's write, whose report a flood pushed out, is called "no report", the sign of a hidden write |
| 7 | The record is append-only, and a dropped computer's record stays and is read. | Built: `recording.zig` keeps a dropped computer's scope and reopens it after a restart | (holds; `CrossForkMonotonic` passes with drops) |

Ranked blockers:

1. **Receipts across a restore** (rule 1). Built, wrong, reproduced: [the engine](#1-a-receipt-across-a-restore-holds-the-branch-the-restore-left)
   and [the app](#3-the-app-cuts-the-same-way-and-its-diff-lens-pairs-by-time). The fix is not
   ambiguous for spans from an ancestor; refusing spans between siblings is a decision for the
   owner.
2. **The save before a restore** (rule 2). Without it, the fix of rule 1 drops lines from every
   receipt. Built nowhere in the engine.
3. **A new count at every restore, ring drained first** (rule 4). A design rule for the matcher,
   which is not built yet. Without it a hostile run can put its hidden write on an innocent run.
4. **The flush barrier before a checkpoint line** (rule 3), the "not matched yet" state (rule 5)
   and the gap window (rule 6): design rules the matcher and the file-fact stream must be built
   with.

One unambiguous app bug was fixed in commit `4b37a5d5d`: `ReceiptCut` refused a fork made at an
older checkpoint its source holds, which the engine serves.

## What ran

Two specs, because one with everything did not finish: with both lineage and matcher it passed
3.6 million states at the smallest bounds and was still growing.

- `ReceiptLineage`: computers `C1`, `C2`, `C3` (forks of forks), checkpoints, restore with a save
  first, fork, drop, crash and restart between any two steps of an operation, facts that lag
  behind writes, the comparer, and the receipt builder in two forms: causal, and the time slice
  the engine builds today.
- `MatcherRing`: one computer that takes checkpoints and goes back to them, two runs (`R2` is
  hostile: it hides writes from the kernel, claims `R1`'s files, floods the ring), a bounded
  kernel ring that counts what it drops, a helper that drains it with lag, the disk source and the
  comparer, the matcher, crash and restart, and causal receipts with their opinions.

Guest state that a restore takes back is explicit: file keys (inode, generation, journal
transaction) and the kernel's report numbers. The helper's count id is outside and never goes
back. A crash loses the facts in flight; the ring, outside guest RAM, stays.

| Spec | Bounds | States (distinct / generated) | Depth | Time | Result |
|---|---|---|---|---|---|
| `ReceiptLineage` | 3 computers, 2 writes, 4 checkpoints, 1 restore, 2 forks, 1 drop, 1 crash | 4,890,097 / 10,092,088 | 22 | 30 min 55 s, 6 workers | no error |
| `MatcherRing` | 2 runs, 3 writes, 2 checkpoints, 1 restore, 1 crash, 1 claim, a ring of 1 | 4,792,910 / 10,080,152 | 22 | 12 min 22 s, 6 workers | no error |

`ReceiptLineage` checks the invariants `TypeOK`, `BooksBalance`, `CausalSpanExact`,
`EndingAtExact`, `NoSilentDrop`, `FactsFromWrites`, the step properties `AppendOnly` and
`CrossForkMonotonic`, and the liveness properties `FactsLand` and `OpsFinish`. `MatcherRing`
checks `TypeOK`, `BooksBalance` (with opinions), `EpistemicSeparation`, `HonestAttributed`,
`AppendOnly`, `OpinionsFinal`, `ReceiptsStable`, `AllMatched` and `OpsFinish`. The specs at the
end define each.

Every action fired in both final runs: `tools/tla/tlc` checks TLC's `-coverage 1` report and
failed none. Neither run was given `-deadlock` or `--allow-dead-actions`. Two reductions keep the
search small, and the spec says each: one engine operation is under way at a time in
`ReceiptLineage` (a record only holds its own computer's lines, so operations on two computers at
once change no receipt), and the disk source delivers facts in commit order and the matcher takes
facts in record order.

## Counterexamples

Every trace below is TLC's shortest, from a run with one rule switched off. Each one is how a rule
above was found to be needed.

### Planted fault 1: the time-slice cut, as built

`Cut = "timeslice"` models `receiptAcross` and `receiptEndingAt` line for line: from the taken line
of `from` to the taken line of `to` on one computer, and up the forks by `computer_added`.

- `EndingAtExact`, 8 states. `C1` takes `#1`; a restore to `#1` saves `#2` and goes back; `C1`
  takes `#3`, whose line names `#1` as its parent. The receipt a click on `#3` opens starts at
  `#2`.
- `CausalSpanExact`, 8 states. The same record: a receipt from `#2` to `#3` is served, though `#2`
  is on a branch `#3` never had.
- `BooksBalance`, 10 states. `C1` takes `#1`, writes `w1` (its fact lands), saves `#2`, goes back
  to `#1`, takes `#3`. The receipt from `#1` to `#3` holds `w1`; `#3`'s disk does not.
- Across a fork, 12 states. `C2` is forked from `C1` at `#1`, writes `w1`, saves `#2`, goes back to
  `#1` (a checkpoint it holds from `C1`), takes `#3`. The receipt from `C1#1` to `C2#3` holds `w1`.

The causal cut passes all four.

### Planted fault 2: an unattributed write smeared onto the latest run

`Smear = TRUE`: a fact with no matching report and a gap in its window goes to the run of the
latest report drained.

- `EpistemicSeparation` and `InnocentNotFramed`, both 7 states, one trace. `R2` writes `w1` hidden
  from the kernel. `R1` writes `w2`, whose report fills the ring of one, and `w3`, whose report is
  lost: a gap. `w1`'s fact lands with the gap in its window, and the ring drains. `w1` is shown as
  `R1`'s, with no report of `R1` about it: the hostile run's hidden write is put on the innocent
  run.

### Found while designing the protocol

- **No save before a restore** (`SaveFirst = FALSE`), `NoSilentDrop`, 7 states. `C1` takes `#1`,
  writes `w1` (its fact lands), goes back to `#1` without a save. `w1`'s fact is in no receipt
  that ends at a checkpoint, and not after the last line that bounds one. The time slice hides
  this by putting `w1` in the receipt of the next checkpoint, under a parent that is not its own.
- **No flush barrier** (`CpBarrier = FALSE`), `EndingAtExact`, 4 states. `C1` writes `w1` and
  takes `#1` before its fact lands. `#1`'s disk holds `w1`; the receipt ending at `#1` does not,
  and the fact lands after `#1`'s line, in the next receipt.
- **No new count at a restore** (`NewCountOnGoBack = FALSE`).
  - `InnocentNotFramed`, 14 states. `C1` takes `#1`. `R2` writes `w1` hidden from the kernel,
    with file key 0. `R1` writes `w2` (key 1), so the kernel's next number is 1. Both facts land;
    `w1`'s carries mark 1 and is not matched yet. A restore saves `#2` and goes back to `#1`: the
    next file key is 0 again, and so is the kernel's next number. `R1` writes `w3`, key 0, number
    0, and its report drains in the same count. It matches `w1`'s fact: the hostile run's hidden
    write from before the restore is shown as `R1`'s.
  - `HonestAttributed`, 12 states. `R1` writes `w1`, key 0; its fact lands and its report drains.
    After the restore `R2` writes with key 0 and its report drains. `w1`'s fact, not matched yet,
    now has two runs' reports and is shown as "several runs".
- **No ring barrier** (`RingBarrier = FALSE`, with the new count).
  - `InnocentNotFramed`, 15 states. `R1` writes `w1`, key 0; its report is still in the ring when
    a restore saves `#2` and goes back to `#1` in a new count. `R2` writes `w2` hidden, and gets key
    0 again. The helper drains `R1`'s report into the new count, where it matches `w2`'s fact: the
    hostile run's hidden write is shown as `R1`'s.
  - `EpistemicSeparation`, 10 states. `R2` writes `w1` honestly. Its report drains into the new
    count after the restore; `w1`'s fact, in the old count, finds no report and is called "no
    report".
- **An opinion before the ring drained** (`Ready(f) == TRUE`, in a copy of the spec),
  `EpistemicSeparation`, 4 states. `R1` writes `w1`; its fact lands while its report is still in
  the ring; the matcher calls it "no report".
- **No gap taint** (`GapTaints = FALSE`), `EpistemicSeparation`, 8 states. `R1` writes `w1`, whose
  report fills the ring, and `w2`, whose report is lost. `w2`'s fact is called "no report", the
  sign of a hidden write, though `R1` wrote it honestly. A hostile run that floods the ring before
  an innocent run's write gets the same.

## The built receipt code, audited

The engine builds receipts in `engine/src/loop/server.zig` (`receiptsList`, `findReceipt`,
`receiptAcross`) with `receiptEndingAt` and `receiptBetween` of `engine/src/receipts/export.zig`.
The app cuts the same lines in `ReceiptCut.of` (`app/Sources/SiloAppCore/ReceiptCut.swift`) to
scope its lenses. Both take the checkpoints whose line says `"taken": true` and cut between their
positions; a line with `"taken": false`, written when a computer went back to a checkpoint, bounds
nothing (`takenMark`, `server.zig:1801`; `takenMarks`, `ReceiptCut.swift:63`). Neither reads the
`parent` each checkpoint line carries.

### 1. A receipt across a restore holds the branch the restore left

`receiptEndingAt` (`export.zig:133`) starts the receipt at the checkpoint taken before `to` in the
record, and `receiptBetween` (`export.zig:153`) takes every line between the two taken lines.
`receiptAcross` (`server.zig:1296`) walks forks by `computer_added`, which is right, and slices
each computer by position, which is not when that computer went back.

Reproduced with the engine's own calls: `main` takes `#1`, allows `a.example`, takes `#2`, goes
back to `#1`, allows `b.example`, takes `#3`. `checkpoints.list` says `#3`'s parent is `#1`.
Three tests, in
[`repro/receipts-across-restore-engine.diff`](repro/receipts-across-restore-engine.diff), fail on
the tree as it is (`zig build test -Dtest-filter="across a restore:"`):

```
error: 'server.test.across a restore: the receipt a click on a checkpoint opens starts at the parent its line names' failed:
       receipt ending at 3 starts at 2
       expected 1, found 2
error: 'server.test.across a restore: a receipt from 1 to 3 holds nothing of the branch the restore left' failed:
         1 -> 3 holds seq 9 host_allowed (of the branch left)
         ...
         1 -> 3 holds seq 12 computer_checkpoint (of the branch left)
       expected 0, found 2
error: 'server.test.across a restore: no receipt runs to 3 from 2, which is not on its way' failed:
       2 -> 3 is a receipt of 11 lines
```

What it costs today, before file facts exist: `receipts.list` and `receipts.get` name `#2` as the
start of the receipt ending at `#3`, while `checkpoints.list` names `#1` as `#3`'s parent. What it
will cost once file facts are in the record: the receipt from `#1` to `#3` lists files `#3` does
not have, and books do not balance against `checkpoints.diff`. The same holds across forks when a
fork goes back to a checkpoint it holds from its base (TLC, 12 states, above).

The fix for a span from an ancestor is not ambiguous: walk the `parent` of each checkpoint line
from `to` up to `from`, and take for each checkpoint the lines after the last line before it that
says where the computer was (taken, gone back to, or `computer_added`). Lines written before lines
named a parent fall back to the position, as `checkpointList` already does. Refusing a span
between two checkpoints that are not on one way, and what the receipt ending at a checkpoint taken
right after a restore holds, need the owner: [Plan challenges](#plan-challenges), 1 and 2. It is
not fixed here.

`api.ReceiptBetween`'s comment (`engine/src/protocol/api.zig:515`) says `from` is taken "before
`to`": it describes the time slice.

### 2. The engine takes no save before a restore

`restoreCheckpoint` (`core.zig:563`) starts the restore with no checkpoint first, and
`reachCheckpoint` (`core.zig:888`) writes the line gone back to. `CheckpointTrigger` has
`before_restore` and `before_drop` (`api.zig:892`), and nothing writes either: `checkpointList`
answers `.asked` for every row (`server.zig:1186`). The app's test engine does take one
(`FakeEngine.restore`, `app/Tests/SiloAppTests/FakeEngine.swift:719`), and
`historyComesFromRealEventsWithRealReverts` counts on it ("two asked for and one saved before the
restore"). `restore-to-a-checkpoint` promises the save ("Silo first saves where you were"). Not a
bug of the built code against a built feature; a gap between the plan, the engine and the app's
tests. Rule 2 shows it is what keeps receipts whole.

### 3. The app cuts the same way, and its Diff lens pairs by time

`ReceiptCut.of` copies the engine's cut. Two tests, in
[`repro/receipts-across-restore-app.diff`](repro/receipts-across-restore-app.diff), fail on the
tree as it is (`swift test --filter ReceiptCutAcrossRestoreTests`), on a record with the save
before the restore that the plan promises:

```
✘ Test noReceiptRunsFromACheckpointNotOnTheWay() ... (ReceiptSpan(from: 2, to: 3) → .cut(... afterSeq: 4, throughSeq: 7 ...)) == .notOnTheWay
✘ Test aReceiptFromTheCheckpointGoneBackToHoldsNothingOfTheBranchLeft() ... (afterSeq: Optional(2), throughSeq: 7) → true
✔ Test theReceiptAClickOnACheckpointOpensHoldsNothingOfTheBranchLeft()
```

The third passes: with the save right before the restore line, "after the last taken line" is the
same line as "after the line gone back to". Without the save, as the engine restores today, it
would also hold what the computer did between its last checkpoint and the restore.

`DiffPaneView.comparedPair` (`app/Sources/SiloAppUI/Workspace/DiffPaneView.swift:47`) diffs a
receipt ending at `#N` from `WorkspaceScoping.previousCheckpoint`
(`ComputerWorkspaceView.swift:1136`), the checkpoint before `#N` by time. After a restore that is the save, so the Diff lens of the
receipt ending at `#3` shows `#2 → #3`: every file of the branch left shows as removed, and no
fact of the receipt accounts for it. `CheckpointRow.parent` is there to use. The Timeline's
`span(_:_:)` (`OverviewTimelineView.swift:592`) offers any two checkpoints of one lane, older
first, though the same type has `isAncestor` (`OverviewTimelineView.swift:577`).

### 4. Fixed: a fork made at an older checkpoint its source holds

The engine serves a receipt to a fork made at a checkpoint its source did not take and holds from
a computer above it, when that checkpoint is older than the one the source was forked at
(`receiptAcross`: `if (cp > fork.checkpoint) return unknown_checkpoint`, and the engine's test
`inherit` computer, `spanOf(6, 2, 8)`). `ReceiptCut.of` asked the two checkpoints to be equal
(`if let cp = through, forkPoint != cp { return .notOnTheWay }`), so for that span the app fell
back to the receipt's times and its Record lens left out the ancestor's lines that the engine's
receipt holds. The new test `aForkAtAnOlderInheritedCheckpointIsCutAsTheEngineCutsIt` failed with
two issues before the fix; with it, the seven `ReceiptCutTests` pass, and so do
`aDroppedAncestorsRecordIsKeptForReceiptsAcrossIt` and the E2E `peersAndReceiptsAcrossAFork`
against `silo-e2e-engine`. Commit `4b37a5d5d`.

Both sides take "older by number" as "on the way", as the mock driver's `holds` does
(`engine/src/drivers/driver.zig:239`). After a restore on the source, a checkpoint numbered before
the fork point can be on a branch the fork point never had. Receipts stay right in that case,
because the walk goes on to the computer that took the checkpoint; what a fork may restore or fork
from is a question for the driver, outside this report.

### 5. Dropped base computer, multi-hop forks, accounting

- **A base computer dropped.** `Recording` keeps a dropped computer's scope and only closes its
  file (`recording.zig:229`), and `openWithOptions` reopens every `c<N>` scope of the history
  after a restart. `receiptAcross` reads it; the engine's test "a receipt runs from a checkpoint of
  an ancestor to one of a fork, through a computer dropped since" covers it, and the app's
  `loadRecordsOfCut` loads dropped records. `CrossForkMonotonic` passes in the model with drops
  and restores of the base. A dropped computer's lines after its last checkpoint are in no
  receipt: [Plan challenges](#plan-challenges), 3.
- **Multi-hop forks** (`C1 → C2 → C3`): the walk is right when no computer on the way went back.
  With a restore on any of them, finding 1 applies to that computer's part.
- **Counts.** `putReceipt` (`server.zig:1492`) copies as many facts as the reply holds and counts
  the rest; the export renders every line. A gap is a fact, so a cut never makes one up. No
  mismatch between `server.zig`, `export.zig` and `ReceiptCut.swift` beyond findings 1, 3 and 4.
- **Dead code that disagrees.** `writeList` (`export.zig:290`) is called only by tests and takes
  every checkpoint line, gone-back ones too, as a receipt's end; `receiptsList` takes taken lines
  only.
- **`History.swift`** offers a restore to the parent a gone-back line names, and only real engine
  calls; nothing in it cuts receipts. No finding.

## Protocol model handoff

Copy-paste ready for the notes of each entry. The trial counts with both specs; neither is
committed.

### For `reports-matched-to-facts`

```markdown
## Protocol model

An agent's trial, 1 December 2026, on polarzero's Mac (Apple M4 Max, 64 GB), TLC 1.7.4 through
`tools/tla/tlc` (deadlock checking on, no `--allow-dead-actions`). Spec `MatcherRing`, kept in
[the report](../../../research/2026-12-01-books-balance-receipts-tla-audit/README.md): one computer
that takes checkpoints and goes back to them; runs `R1` and a hostile `R2` that hides writes from
the kernel, claims `R1`'s files and floods the ring; a kernel ring of one that counts what it
drops; a helper that drains it with lag and tags each report with its count; facts that lag behind
writes; a crash that loses the facts in flight, and the comparer that gives them back; the
matcher; causal receipts. File keys and the kernel's numbers go back with a restore; the count
does not. Bounds: 3 writes, 2 checkpoints, 1 restore, 1 crash, 1 claim.

4,792,910 distinct states (10,080,152 generated), graph depth 22, 12 min 22 s. Zero dead actions.
Planted fault caught: an unattributed write in a gap window given to the latest run (`Smear`),
`EpistemicSeparation` and `InnocentNotFramed` broken in 7 states by one trace: `R2`'s hidden write,
with a gap in its window, shown as `R1`'s.

Counterexamples found during design, and the rule each one added:

- A restore takes back file keys and kernel numbers. With one count across it, `R1`'s report of a
  write after the restore matched `R2`'s hidden write from before it, which had the same key
  (`InnocentNotFramed`, 14 states), and `R2`'s report after the restore made `R1`'s fact from
  before it "several runs" (`HonestAttributed`, 12 states). Rule: every restore opens a new count;
  a key matches only within its count.
- With the new count but the ring not drained first, the helper drained `R1`'s report into the new
  count, where it matched `R2`'s hidden write with the same key (`InnocentNotFramed`, 15 states);
  and a fact from before the restore, whose report was drained into the new count, was called "no
  report" (`EpistemicSeparation`, 10 states). Rule: a restore goes back only once the paused
  guest's ring is drained.
- A full ring dropped `R1`'s report; with a gap not counted against the fact, `R1`'s honest write
  was called "no report", the sign of a hidden write (`EpistemicSeparation`, 8
  states). Rule: a kernel gap in the same count between the last checkpoint or restore line and the
  fact's mark makes the fact unattributed: gap. That window is sound only with the flush barrier of
  `receipts-of-work`.
- With the matcher free to decide before the ring drained, `R1`'s honest write was called "no
  report" while its report was still in the ring (`EpistemicSeparation`, 4 states). Rule: one
  opinion per fact, written once the ring has drained past the fact's mark; until then the fact is
  not matched yet.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `EpistemicSeparation`: facts only from writes, one per write; an opinion only for a fact; a lost report is a gap; a run is shown only with its report about that write; "no report" only for a hidden write | safety | `loop_sim.zig`: a world with the kernel ring as a bounded source, the disk source and the comparer, a law per clause, each with a `Planted` fault |
| `HonestAttributed` | safety | `loop_sim.zig`, same world, honest runs |
| `InnocentNotFramed` (implied by `EpistemicSeparation` in the protocol run, checked on its own in the fault runs) | safety | `loop_sim.zig`, planted: one count across a restore |
| `BooksBalance` (opinions: per run, unattributed, not matched yet, disjoint, the facts on the way) | safety | `loop_sim.zig` receipt law |
| `AppendOnly` | step | `loop_sim.zig`'s record verification, as today |
| `OpinionsFinal` | step | `loop_sim.zig`: one opinion line per fact, never a second |
| `ReceiptsStable` | step | `loop_sim.zig`: a receipt's bytes for a span never change |
| `AllMatched` | liveness | `laws.zig`, with its number (`liveness-has-a-number`): once faults stop, every fact has its opinion within N drains |
| `OpsFinish` | liveness | `laws.zig` and `explore.zig`, as operations are checked today |
| `Emit` with a full ring (exact gap) | fault | `loop_sim.zig`: ring capacity a parameter, flood |
| `Crash`, `Restart`, `Reconcile` | fault | `loop_sim.zig`: crashes at every call; the comparer after a lost stream |
| `Write` hidden, `Claim` | hostile | `loop_sim.zig` hostile source |
| `RestoreSave`, `RestoreCommit` (flush, save, drain, new count, go back) | steps | `moves.zig` and `invariants.zig` (the restore's steps and the checkpoint it keeps room for), `explore.zig` |
```

### For `receipts-of-work`

```markdown
## Protocol model

An agent's trial, 1 December 2026, on polarzero's Mac (Apple M4 Max, 64 GB), TLC 1.7.4 through
`tools/tla/tlc` (deadlock checking on, no `--allow-dead-actions`). Spec `ReceiptLineage`, kept in
[the report](../../../research/2026-12-01-books-balance-receipts-tla-audit/README.md): computers
`C1`, `C2`, `C3` with forks of forks; checkpoints; restore with a save first; fork; drop; a crash
between any two steps of an operation; facts that lag behind writes, lost in a crash and given
back by the comparer; and the receipt builder, causal or by line position as built. Bounds: 2
writes, 4 checkpoints, 1 restore, 2 forks, 1 drop, 1 crash. Receipts with opinions are also checked
in `MatcherRing` (see `reports-matched-to-facts`).

4,890,097 distinct states (10,092,088 generated), graph depth 22, 30 min 55 s. Zero dead actions.
Planted fault caught: the receipt cut by line position as `receiptAcross` builds it.
`EndingAtExact` broken in 8 states (the receipt ending at `#3`, taken after going back to `#1`,
starts at the save `#2`), `CausalSpanExact` in 8 (a receipt from `#2` to `#3`), `BooksBalance` in
10 (the receipt from `#1` to `#3` holds a write of the branch left), and across a fork in 12 (a
fork that went back to its base's `#1` carries its branch left into the receipt from `C1#1`).

Counterexamples found during design, and the rule each one added:

- The cut by line position: above. Rule: a receipt follows the parents checkpoint lines name; the
  stretch ending at `#N` starts after the last line before it that says where the computer was
  (taken, gone back to, or made); the receipt ending at `#N` starts at `#N`'s parent; a span between
  checkpoints not on one way is refused.
- With the causal cut and no save before a restore, a write between the last checkpoint and the
  restore was in no receipt (`NoSilentDrop`, 7 states). Rule: a restore first takes a checkpoint of
  where the computer was, as `restore-to-a-checkpoint` says.
- A checkpoint taken while a fact was in flight: its disk held the write, its receipt did not
  (`EndingAtExact`, 4 states). Rule: a checkpoint's, a save's and a restore's line are written only
  once the disk source has delivered every write before them and the comparer has given back what
  a crash lost.

Checked and holding: a base computer dropped, or gone back before the fork point, changes no
receipt across its forks (`CrossForkMonotonic`), because records are append-only and a dropped
computer's record stays.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `BooksBalance`: every fact on the way, once, none off it | safety | `loop_sim.zig` receipt law: for every span from an ancestor, the file facts are the difference of the simulated contents |
| `CausalSpanExact` | safety | `loop_sim.zig`, and the three engine tests in the report's `repro/` |
| `EndingAtExact` | safety | `loop_sim.zig`: `receipts.list`'s `from` is `checkpoints.list`'s `parent` |
| `NoSilentDrop` | safety | `loop_sim.zig`: every line is in one receipt ending at a checkpoint or after the last; `moves.zig`: a restore takes a save first |
| `FactsFromWrites` | safety | `loop_sim.zig` |
| `AppendOnly` | step | `loop_sim.zig`'s record verification, as today |
| `CrossForkMonotonic` | step | `loop_sim.zig`: a receipt's bytes stay the same after its base is dropped or goes back |
| `FactsLand` | liveness | `laws.zig`, with its number |
| `OpsFinish` | liveness | `laws.zig` and `explore.zig`, as operations are checked today |
| `Crash`, `Restart`, `Reconcile` between steps | fault | `loop_sim.zig`: crashes at every call |
| `CpCommit`, `RestoreSave`, `RestoreCommit` behind `Flushed` | steps | `moves.zig` and `invariants.zig`: the checkpoint waits for the disk source's mark |
```

## Plan challenges

Only what the plan's notes have not weighed.

1. **`what-a-receipt-is` says "between any two checkpoints of a computer".** After a restore, two
   checkpoints of one computer can be on two branches: `#2` (saved before the restore) and `#3`
   (taken after going back to `#1`). There is no "what happened between" them; there is a diff.
   Proposed: a receipt runs from a checkpoint to one it leads to by the parents checkpoint lines
   name, on one computer or across forks, and any other span is refused as a sibling fork's is
   (`unknown_checkpoint`). `checkpoints.diff` still compares any two. The Timeline already knows
   which pairs those are (`isAncestor`).
2. **What a restore did not take back.** Bytes sent, hosts reached and model calls made on a
   branch a restore left happened and are not undone. With rule 1 they are in the receipt ending
   at the save, and in no receipt that crosses the restore. Proposed: the receipt that crosses a
   restore keeps the line that went back, shown as "went back to `#1` from `#2`", so a reader sees
   a branch was left and opens it. This also makes the save of rule 2 more than a way to undo: it
   is what keeps every line in exactly one receipt ending at a checkpoint. `restore-to-a-checkpoint`
   gives the save only the undo reason.
3. **A dropped computer's last stretch is in no receipt.** The lines after its last checkpoint end
   at the drop. `before_drop` is in the API and nothing takes it, and `before-dropping-a-fork` is
   after MVP and undecided. With `books-balance` kept by `receipts-of-work`, either the drop takes
   a checkpoint first, as the restore does, or `receipts.list` offers a receipt ending at the drop.
   Proposed: the checkpoint first, for one rule for both destructive operations.
4. **`matching-reports-to-facts` keys files by "kernel count epoch" and does not say when it
   changes.** A restore takes back the guest's file keys (inode, generation, journal transaction)
   and the kernel's report numbers, so a report from one side of the restore matches a fact from
   the other (TLC, 14 and 15 states: a hidden write of `R2` shown as `R1`'s). Proposed: every restore opens a new
   count, after the paused guest's ring is drained. How the restored kernel learns it was restored
   is to find out: the ring region outside guest RAM does not go back while the kernel's view of it
   does; the VMM could write a new generation into that region on every restore and fork, or the
   guest could read Linux's VM generation ID device.
5. **`books-balance` has two buckets; the matcher needs three.** A fact whose report may still be
   in the ring is neither attributed nor unattributed. Calling it "no report" then accuses an
   honest run (TLC, 4 states), and changing it later means an opinion once read may not hold.
   Proposed: "not matched yet" until the ring is drained past the fact's mark, then one
   opinion, written once.
6. **A kernel gap's reach.** `matching-reports-to-facts` lists "a kernel gap" among the reasons a
   fact is unattributed but not which facts a gap reaches. A content write has no transaction at
   write time and can sit dirty across commits, so bounding the window by the previous commit
   misses a lost report; not bounding it lets one gap reach every later fact of the count.
   Proposed: a gap reaches the facts whose window, from the last checkpoint or restore line (a full
   flush) to the fact's mark, holds it. Checked in the model under rule 3.

## What was verified and what was not

Verified:

- Both specs pass every invariant and property listed in their configurations with TLC, deadlock
  checking on and zero dead actions, at the bounds given with the results.
- Both planted faults (five traces) and six faults found while designing (eight traces) are
  TLC's own, from runs of the final specs, quoted above.
- The three engine tests and two app tests in `repro/` fail on the tree at `d83c1a5c0`; only
  test code was added to run them.
- The `ReceiptCut` fix: its test failed before and passes after, with the seven `ReceiptCutTests`,
  `aDroppedAncestorsRecordIsKeptForReceiptsAcrossIt`, and the E2E `peersAndReceiptsAcrossAFork`
  against `silo-e2e-engine`.

Not verified:

- The full `tools/ci/check.sh` was not run.
- The bounds are small: at most three writes, two or four checkpoints, one restore, two forks, one
  drop, one crash, one claim, a ring of one. A trace longer than the bound is not covered.
- Operations on two computers at once are not modeled (one is under way at a time).
- The matcher spec has one computer: matching across a fork is by keys that include the computer,
  so separated by construction, and not checked.
- Rewrites of one file (the same key twice in one count) are not modeled; that is the bounded
  write account Wave 2F fixed. Every write here makes a new file.
- Report opinions (`matched`, `mismatch` on the report side) are not modeled, only the facts'
  attribution.
- Network facts are not modeled apart from file facts; what [Plan challenges](#plan-challenges), 2,
  says of them is argued, not checked.
- No file fact is written by the engine yet, so the receipt findings were reproduced with engine
  events (`host_allowed`) standing for work.

## The specs

`tools/tla/tlc -config X.cfg SPEC.tla`. Each fault run switches one rule off, as named in
[Counterexamples](#counterexamples), and checks the invariant named there. The notes under each
configuration say how.

### `ReceiptLineage.tla`

```tla
-------------------------- MODULE ReceiptLineage --------------------------
(***************************************************************************)
(* Receipts cut between checkpoints across restores, forks and drops, from *)
(* facts that lag behind the writes they are about. Throwaway trial for    *)
(* `receipts-of-work` (`protocol-model-before-code`).                       *)
(*                                                                         *)
(* Actors: the guest (writes), the outside disk source (facts lag; a crash *)
(* loses the ones in flight and the comparer gives them back), the engine  *)
(* (checkpoint, restore with a save first, fork, drop, each in steps a     *)
(* crash can fall between; crash and restart) and the receipt builder.     *)
(*                                                                         *)
(* The protocol is Cut = "causal" with SaveFirst and CpBarrier; any other  *)
(* setting is a fault TLC must catch.                                      *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
    C1, C2, C3,
    MaxW, MaxCp, MaxRestore, MaxFork, MaxDrop, MaxCrash,
    Cut,        \* "causal": by the parent each checkpoint line names; "timeslice": by line position, as built
    SaveFirst,  \* a restore first takes a checkpoint of where the computer was
    CpBarrier   \* a checkpoint's or a restore's line waits until the disk source delivered every write

Comps == {C1, C2, C3}
NoComp == "none"
None == [k |-> "none"]
Ref == [ok |-> FALSE, ls |-> <<>>]
Ok(ls) == [ok |-> TRUE, ls |-> ls]

VARIABLES
    up,        \* the engine runs: recorder and disk source
    made,      \* computers that have a record
    live,      \* computers made and not dropped
    origin,    \* [Comps -> [p, cp]]: where a fork was made from
    disk,      \* [Comps -> SUBSET writes]: what the disk holds now
    cps,       \* Seq of [owner, par, content]: every checkpoint taken
    at,        \* [Comps -> 0..MaxCp]: the checkpoint a computer is at
    nW,        \* writes so far
    wc,        \* [1..MaxW -> Comps]: the computer each write was made in
    inflight,  \* [Comps -> SUBSET writes]: on disk, its fact not yet in the record
    lostF,     \* [Comps -> SUBSET writes]: facts the stream lost in a crash, for the comparer
    rec,       \* [Comps -> Seq(line)]: the record, append-only
    op,        \* [Comps -> op]: an operation under way
    nRestore, nFork, nDrop, nCrash

vars == <<up, made, live, origin, disk, cps, at, nW, wc, inflight, lostF, rec, op,
          nRestore, nFork, nDrop, nCrash>>

Max(S) == CHOOSE x \in S : \A y \in S : y <= x
Content(t) == IF t = 0 THEN {} ELSE cps[t].content

IsReach(l) == l.t = "cp" \/ l.t = "add"
IsTaken(l, t) == l.t = "cp" /\ l.taken /\ l.cp = t
TakenIdx(c, t) ==
    IF \E i \in 1..Len(rec[c]) : IsTaken(rec[c][i], t)
    THEN CHOOSE i \in 1..Len(rec[c]) : IsTaken(rec[c][i], t)
    ELSE 0
FactIdx(ls) == {i \in 1..Len(ls) : ls[i].t = "fact"}
FactSet(ls) == {ls[i].w : i \in FactIdx(ls)}
RECURSIVE Anc(_)
Anc(t) == IF t = 0 THEN {} ELSE {t} \cup Anc(cps[t].par)
\* What a computer can go back or fork to: its own checkpoints, and those on its way up.
Held(c) == {t \in 1..Len(cps) : cps[t].owner = c} \cup Anc(origin[c].cp)

(* ---------------------------------------------------------------------- *)
(* Receipt builders                                                        *)
(* ---------------------------------------------------------------------- *)
\* Where the stretch that ends at #t's line starts. Causal: after the last line before it that
\* says where the computer was (taken, gone back to, or made); that line names #t's parent.
\* Time slice: after the last taken line before it.
SegLo(t) ==
    LET o == cps[t].owner
        i == TakenIdx(o, t)
    IN IF Cut = "causal"
       THEN Max({k \in 1..(i - 1) : IsReach(rec[o][k])})
       ELSE Max({0} \cup {k \in 1..(i - 1) : rec[o][k].t = "cp" /\ rec[o][k].taken})
Seg(t) == SubSeq(rec[cps[t].owner], SegLo(t) + 1, TakenIdx(cps[t].owner, t))

RECURSIVE CausalLines(_, _)
CausalLines(from, to) ==
    IF to = from THEN Ok(<<>>)
    ELSE IF to = 0 THEN Ref
    ELSE LET above == CausalLines(from, cps[to].par)
         IN IF above.ok THEN Ok(above.ls \o Seg(to)) ELSE Ref

\* As `receiptAcross` in engine/src/loop/server.zig and `ReceiptCut.of` in the app.
RECURSIVE TSWalk(_, _, _, _)
TSWalk(child, from, through, acc) ==
    LET o == origin[child] IN
    IF o.p = NoComp THEN Ref
    ELSE IF through # 0 /\ through > o.cp THEN Ref
    ELSE LET held == IF through # 0 THEN through ELSE o.cp
             fm == TakenIdx(o.p, from)
             km == TakenIdx(o.p, held)
         IN IF km # 0
            THEN IF held = from THEN Ok(acc)
                 ELSE IF fm # 0
                      THEN IF fm > km THEN Ref ELSE Ok(SubSeq(rec[o.p], fm + 1, km) \o acc)
                      ELSE TSWalk(o.p, from, 0, SubSeq(rec[o.p], 1, km) \o acc)
            ELSE IF fm # 0 THEN Ref ELSE TSWalk(o.p, from, held, acc)
TSBetween(c, from, to) ==
    LET ti == TakenIdx(c, to) IN
    IF ti = 0 THEN Ref
    ELSE IF TakenIdx(c, from) # 0
         THEN IF TakenIdx(c, from) > ti THEN Ref ELSE Ok(SubSeq(rec[c], TakenIdx(c, from) + 1, ti))
         ELSE TSWalk(c, from, 0, SubSeq(rec[c], 1, ti))

Receipt(from, to) ==
    IF Cut = "causal" THEN CausalLines(from, to) ELSE TSBetween(cps[to].owner, from, to)

\* Where the receipt a click on #to opens starts.
EndFrom(to) ==
    IF Cut = "causal" THEN cps[to].par
    ELSE LET j == SegLo(to)
             o == cps[to].owner
         IN IF j = 0 THEN origin[o].cp ELSE rec[o][j].cp

(* ---------------------------------------------------------------------- *)
(* Init and steps                                                          *)
(* ---------------------------------------------------------------------- *)
Init ==
    /\ up = TRUE
    /\ made = {C1}
    /\ live = {C1}
    /\ origin = [c \in Comps |-> [p |-> NoComp, cp |-> 0]]
    /\ disk = [c \in Comps |-> {}]
    /\ cps = <<>>
    /\ at = [c \in Comps |-> 0]
    /\ nW = 0
    /\ wc = [w \in 1..MaxW |-> NoComp]
    /\ inflight = [c \in Comps |-> {}]
    /\ lostF = [c \in Comps |-> {}]
    /\ rec = [c \in Comps |-> IF c = C1 THEN <<[t |-> "add", p |-> NoComp, cp |-> 0]>> ELSE <<>>]
    /\ op = [c \in Comps |-> None]
    /\ nRestore = 0 /\ nFork = 0 /\ nDrop = 0 /\ nCrash = 0

\* The guest writes; it runs while the engine is down too, and is paused by an operation.
Write(c) ==
    /\ c \in live /\ op[c] = None
    /\ nW < MaxW
    /\ nW' = nW + 1
    /\ wc' = [wc EXCEPT ![nW + 1] = c]
    /\ disk' = [disk EXCEPT ![c] = @ \cup {nW + 1}]
    /\ inflight' = [inflight EXCEPT ![c] = @ \cup {nW + 1}]
    /\ UNCHANGED <<up, made, live, origin, cps, at, lostF, rec, op, nRestore, nFork, nDrop, nCrash>>

\* The disk source delivers commits in order: the oldest write first.
EmitFact(c, w) ==
    /\ up /\ w \in inflight[c] /\ \A v \in inflight[c] : w <= v
    /\ rec' = [rec EXCEPT ![c] = Append(@, [t |-> "fact", w |-> w])]
    /\ inflight' = [inflight EXCEPT ![c] = @ \ {w}]
    /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, lostF, op, nRestore, nFork, nDrop, nCrash>>

\* The comparer gives back, from the disk, a fact the stream lost.
Reconcile(c, w) ==
    /\ up /\ w \in lostF[c] /\ \A v \in lostF[c] : w <= v
    /\ rec' = [rec EXCEPT ![c] = Append(@, [t |-> "fact", w |-> w])]
    /\ lostF' = [lostF EXCEPT ![c] = @ \ {w}]
    /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, op, nRestore, nFork, nDrop, nCrash>>

Reserved == Cardinality({c \in Comps : op[c].k = "cp" \/ (op[c].k = "restore" /\ ~op[c].saved)})
Flushed(c) == CpBarrier => (inflight[c] = {} /\ lostF[c] = {})
\* One operation under way at a time: a record only ever holds its own computer's lines, so
\* operations on two computers at once change no receipt, and leaving that out keeps the
\* search small.
NoOp == \A c \in Comps : op[c] = None

TakeCp(c) ==
    /\ cps' = Append(cps, [owner |-> c, par |-> at[c], content |-> disk[c]])
    /\ rec' = [rec EXCEPT ![c] = Append(@, [t |-> "cp", cp |-> Len(cps) + 1, par |-> at[c], taken |-> TRUE])]
    /\ at' = [at EXCEPT ![c] = Len(cps) + 1]

CpBegin(c) ==
    /\ up /\ c \in live /\ NoOp
    /\ Len(cps) + Reserved < MaxCp
    /\ op' = [op EXCEPT ![c] = [k |-> "cp"]]
    /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, lostF, rec, nRestore, nFork, nDrop, nCrash>>

CpCommit(c) ==
    /\ up /\ op[c].k = "cp" /\ Flushed(c)
    /\ TakeCp(c)
    /\ op' = [op EXCEPT ![c] = None]
    /\ UNCHANGED <<up, made, live, origin, disk, nW, wc, inflight, lostF, nRestore, nFork, nDrop, nCrash>>

RestoreBegin(c, t) ==
    /\ up /\ c \in live /\ NoOp
    /\ nRestore < MaxRestore
    /\ t \in Held(c)
    /\ SaveFirst => Len(cps) + Reserved < MaxCp
    /\ op' = [op EXCEPT ![c] = [k |-> "restore", t |-> t, saved |-> ~SaveFirst]]
    /\ nRestore' = nRestore + 1
    /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, lostF, rec, nFork, nDrop, nCrash>>

RestoreSave(c) ==
    /\ up /\ op[c].k = "restore" /\ ~op[c].saved /\ Flushed(c)
    /\ TakeCp(c)
    /\ op' = [op EXCEPT ![c].saved = TRUE]
    /\ UNCHANGED <<up, made, live, origin, disk, nW, wc, inflight, lostF, nRestore, nFork, nDrop, nCrash>>

\* The line of a checkpoint gone back to names where the computer was as its parent, as
\* `reachCheckpoint` in engine/src/core/core.zig writes it.
RestoreCommit(c) ==
    /\ up /\ op[c].k = "restore" /\ op[c].saved /\ Flushed(c)
    /\ disk' = [disk EXCEPT ![c] = cps[op[c].t].content]
    /\ rec' = [rec EXCEPT ![c] = Append(@, [t |-> "cp", cp |-> op[c].t, par |-> at[c], taken |-> FALSE])]
    /\ at' = [at EXCEPT ![c] = op[c].t]
    /\ op' = [op EXCEPT ![c] = None]
    /\ UNCHANGED <<up, made, live, origin, cps, nW, wc, inflight, lostF, nRestore, nFork, nDrop, nCrash>>

NextComp == IF C2 \notin made THEN C2 ELSE C3

\* The fork's record starts when the fork does, as `computer_added` does in the engine.
ForkBegin(src, t) ==
    /\ up /\ src \in live /\ NoOp
    /\ nFork < MaxFork
    /\ t \in Held(src)
    /\ made' = made \cup {NextComp}
    /\ origin' = [origin EXCEPT ![NextComp] = [p |-> src, cp |-> t]]
    /\ rec' = [rec EXCEPT ![NextComp] = <<[t |-> "add", p |-> src, cp |-> t]>>]
    /\ op' = [op EXCEPT ![NextComp] = [k |-> "fork"]]
    /\ nFork' = nFork + 1
    /\ UNCHANGED <<up, live, disk, cps, at, nW, wc, inflight, lostF, nRestore, nDrop, nCrash>>

ForkCommit(c) ==
    /\ up /\ op[c].k = "fork"
    /\ disk' = [disk EXCEPT ![c] = cps[origin[c].cp].content]
    /\ at' = [at EXCEPT ![c] = origin[c].cp]
    /\ live' = live \cup {c}
    /\ op' = [op EXCEPT ![c] = None]
    /\ UNCHANGED <<up, made, origin, cps, nW, wc, inflight, lostF, rec, nRestore, nFork, nDrop, nCrash>>

DropBegin(c) ==
    /\ up /\ c \in live /\ NoOp
    /\ nDrop < MaxDrop
    /\ op' = [op EXCEPT ![c] = [k |-> "drop"]]
    /\ nDrop' = nDrop + 1
    /\ UNCHANGED <<up, made, live, origin, disk, cps, at, nW, wc, inflight, lostF, rec, nRestore, nFork, nCrash>>

\* A dropped computer's record stays and is read, as the engine keeps its scope.
DropCommit(c) ==
    /\ up /\ op[c].k = "drop" /\ Flushed(c)
    /\ live' = live \ {c}
    /\ op' = [op EXCEPT ![c] = None]
    /\ UNCHANGED <<up, made, origin, disk, cps, at, nW, wc, inflight, lostF, rec, nRestore, nFork, nDrop, nCrash>>

\* The engine stops between any two steps: the disk stream loses what was in flight.
Crash ==
    /\ up /\ nCrash < MaxCrash
    /\ \E c \in Comps : op[c] # None \/ inflight[c] # {}
    /\ up' = FALSE
    /\ nCrash' = nCrash + 1
    /\ lostF' = [c \in Comps |-> lostF[c] \cup inflight[c]]
    /\ inflight' = [c \in Comps |-> {}]
    /\ UNCHANGED <<made, live, origin, disk, cps, at, nW, wc, rec, op, nRestore, nFork, nDrop>>

\* It starts again; a stream that lost facts writes a gap, and the comparer then gives them back.
Restart ==
    /\ ~up
    /\ up' = TRUE
    /\ rec' = [c \in Comps |-> IF lostF[c] # {} THEN Append(rec[c], [t |-> "gap"]) ELSE rec[c]]
    /\ UNCHANGED <<made, live, origin, disk, cps, at, nW, wc, inflight, lostF, op, nRestore, nFork, nDrop, nCrash>>

Quiet == up /\ \A c \in Comps : op[c] = None /\ inflight[c] = {} /\ lostF[c] = {}
Done == Quiet /\ UNCHANGED vars

Next ==
    \/ \E c \in Comps : Write(c)
    \/ \E c \in Comps, w \in 1..MaxW : EmitFact(c, w) \/ Reconcile(c, w)
    \/ \E c \in Comps : CpBegin(c) \/ CpCommit(c) \/ RestoreSave(c) \/ RestoreCommit(c)
    \/ \E c \in Comps, t \in 1..MaxCp : RestoreBegin(c, t) \/ ForkBegin(c, t)
    \/ \E c \in Comps : ForkCommit(c) \/ DropBegin(c) \/ DropCommit(c)
    \/ Crash \/ Restart
    \/ Done

Fairness ==
    /\ WF_vars(Restart)
    /\ \A c \in Comps :
        /\ WF_vars(\E w \in 1..MaxW : EmitFact(c, w))
        /\ WF_vars(\E w \in 1..MaxW : Reconcile(c, w))
        /\ WF_vars(CpCommit(c))
        /\ WF_vars(RestoreSave(c))
        /\ WF_vars(RestoreCommit(c))
        /\ WF_vars(ForkCommit(c))
        /\ WF_vars(DropCommit(c))

Spec == Init /\ [][Next]_vars /\ Fairness

(* ---------------------------------------------------------------------- *)
(* Safety                                                                  *)
(* ---------------------------------------------------------------------- *)
TypeOK ==
    /\ up \in BOOLEAN
    /\ live \subseteq made /\ made \subseteq Comps
    /\ Len(cps) <= MaxCp /\ nW <= MaxW

Balanced(ls, from, to) ==
    /\ Cardinality(FactIdx(ls)) = Cardinality(FactSet(ls))   \* no fact twice
    /\ FactSet(ls) = Content(to) \ Content(from)              \* every fact on the way, none off it
    /\ Content(from) \subseteq Content(to)                    \* nothing taken away that no fact shows

\* A receipt between a checkpoint and one it leads to holds every fact on the way, once, no other.
BooksBalance ==
    \A to \in 1..Len(cps) : \A from \in Anc(to) :
        LET r == Receipt(from, to) IN r.ok /\ Balanced(r.ls, from, to)

\* No fact after a fork point, of a sibling, or of a branch a restore left ever enters a receipt,
\* and a span between checkpoints that are not on one way is refused.
CausalSpanExact ==
    \A to \in 1..Len(cps) : \A from \in 1..Len(cps) :
        LET r == Receipt(from, to) IN
        IF from \in Anc(to)
        THEN r.ok /\ \A i \in FactIdx(r.ls) : r.ls[i].w \in Content(to)
        ELSE ~r.ok

\* The receipt a click on #to opens starts at the parent #to's line names, and balances.
EndingAtExact ==
    \A to \in 1..Len(cps) :
        /\ EndFrom(to) = cps[to].par
        /\ Balanced(Seg(to), EndFrom(to), to)

\* Every fact line is in exactly one receipt that ends at a checkpoint, or after its computer's
\* last line that bounds one.
NoSilentDrop ==
    \A c \in made : \A i \in FactIdx(rec[c]) :
        LET ends == {t \in 1..Len(cps) : cps[t].owner = c /\ SegLo(t) < i /\ i <= TakenIdx(c, t)}
            bounds(l) == IF Cut = "causal" THEN l.t = "cp" ELSE l.t = "cp" /\ l.taken
            tail == \A k \in 1..Len(rec[c]) : bounds(rec[c][k]) => k < i
        IN Cardinality(ends) + (IF tail THEN 1 ELSE 0) = 1

\* Facts come only from writes that reached that computer's disk, each once.
FactsFromWrites ==
    /\ \A c \in made : \A i \in FactIdx(rec[c]) : rec[c][i].w \in 1..nW /\ wc[rec[c][i].w] = c
    /\ \A c \in made : Cardinality(FactIdx(rec[c])) = Cardinality(FactSet(rec[c]))

(* ---------------------------------------------------------------------- *)
(* Steps and liveness                                                      *)
(* ---------------------------------------------------------------------- *)
AppendOnly == [][\A c \in Comps : SubSeq(rec'[c], 1, Len(rec[c])) = rec[c]]_vars
\* A receipt once there never changes: not when its base computer goes on, goes back or is dropped.
CrossForkMonotonic ==
    [][\A to \in 1..Len(cps) : \A from \in Anc(to) : Receipt(from, to)' = Receipt(from, to)]_vars

FactsLand == <>[](\A w \in 1..nW : w \in FactSet(rec[wc[w]]))
OpsFinish == \A c \in Comps : [](op[c] # None => <>(op[c] = None))
=============================================================================
```

### `ReceiptLineage.cfg`, the protocol

```
CONSTANTS
    C1 = C1
    C2 = C2
    C3 = C3
    MaxW = 2
    MaxCp = 4
    MaxRestore = 1
    MaxFork = 2
    MaxDrop = 1
    MaxCrash = 1
    Cut = "causal"
    SaveFirst = TRUE
    CpBarrier = TRUE
SPECIFICATION Spec
INVARIANTS
    TypeOK
    BooksBalance
    CausalSpanExact
    EndingAtExact
    NoSilentDrop
    FactsFromWrites
PROPERTIES
    AppendOnly
    CrossForkMonotonic
    FactsLand
    OpsFinish
```

The fault runs set `Cut = "timeslice"`, `SaveFirst = FALSE` or `CpBarrier = FALSE`. The run
across forks sets `Cut = "timeslice"`, `MaxW = 1`, `MaxCp = 5` and checks `BooksBalanceAcrossForks`
of this module:

```tla
---------------------------- MODULE LineageFaults ----------------------------
EXTENDS ReceiptLineage
\* BooksBalance, for spans whose start is on another computer than their end.
BooksBalanceAcrossForks ==
    \A to \in 1..Len(cps) : \A from \in Anc(to) :
        cps[from].owner # cps[to].owner => LET r == Receipt(from, to) IN r.ok /\ Balanced(r.ls, from, to)
\* The same, for spans from the base computer to a fork of a fork.
BooksBalanceTwoForksDown ==
    \A to \in 1..Len(cps) : \A from \in Anc(to) :
        cps[from].owner = C1 /\ cps[to].owner = C3 => LET r == Receipt(from, to) IN r.ok /\ Balanced(r.ls, from, to)
=============================================================================
```

### `MatcherRing.tla`

```tla
--------------------------- MODULE MatcherRing ---------------------------
(***************************************************************************)
(* Reports from the kernel ring matched to facts seen from outside, on one *)
(* computer that takes checkpoints and goes back to them, with receipts    *)
(* between its checkpoints. Throwaway trial for `reports-matched-to-facts` *)
(* and `receipts-of-work` (`protocol-model-before-code`).                   *)
(*                                                                         *)
(* Actors: the guest (writes by two runs; the hostile run R2 also hides    *)
(* writes from the kernel, claims files of R1, and floods the ring), the   *)
(* kernel ring (bounded: a report that does not fit is counted lost,       *)
(* exactly), the helper that drains it with lag, the outside disk source   *)
(* (facts lag behind writes; a crash loses those in flight and the        *)
(* comparer gives them back), the matcher (stores a final opinion apart    *)
(* from the record once the ring is drained past the fact's mark), the     *)
(* engine (checkpoint, restore with a save first; crash and restart) and   *)
(* the receipt builder (causal, as `ReceiptLineage` shows it must be).    *)
(*                                                                         *)
(* Guest state that goes back with a restore: file keys (inode,            *)
(* generation, journal transaction) and the kernel's report numbers. The   *)
(* helper's count id (`ep`) is outside and never goes back.               *)
(*                                                                         *)
(* The protocol is every BOOLEAN TRUE but Smear.                           *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
    R1, R2,
    MaxW, MaxCp, MaxRestore, MaxCrash, MaxClaim, RingCap,
    NewCountOnGoBack,  \* a restore opens a new count: what comes after carries a new epoch
    RingBarrier,       \* a restore waits until the ring is drained
    GapTaints,         \* a kernel gap in a fact's window makes it unattributed: gap
    Smear              \* planted: a fact with no report in a gap window goes to the latest run

Runs == {R1, R2}
Hostile == R2
None == [k |-> "none"]

VARIABLES
    up,        \* the engine runs: recorder, helper, disk source, matcher
    disk,      \* SUBSET writes: what the disk holds now
    gk,        \* next file key; guest state, goes back on restore
    kq,        \* the kernel's next report number; guest state, goes back on restore
    ep,        \* the count the helper has open; outside, never goes back
    cps,       \* Seq of [par, content, gk, kq]: every checkpoint taken
    at,        \* the checkpoint the computer is at
    wr,        \* Seq of [run, key, hidden, n, ep]: every write, as it really happened
    inflight,  \* SUBSET writes: on disk, its fact not yet in the record
    lostF,     \* SUBSET writes: facts the stream lost in a crash, for the comparer
    rec,       \* Seq(line): facts and checkpoint lines, append-only
    ring,      \* Seq(report): in the kernel ring, not drained
    reps,      \* SUBSET report: drained into the record, apart from the facts
    gaps,      \* SUBSET [ep, n]: reports the kernel lost, exactly
    op,        \* the operation under way
    pub,       \* [1..MaxW -> opinion]: final opinions, stored apart from the record
    nRestore, nCrash, nClaim

vars == <<up, disk, gk, kq, ep, cps, at, wr, inflight, lostF, rec, ring, reps, gaps, op, pub,
          nRestore, nCrash, nClaim>>

LineMax == 1 + MaxW + MaxCp + MaxRestore + MaxCrash
Max(S) == CHOOSE x \in S : \A y \in S : y <= x
Range(s) == {s[i] : i \in 1..Len(s)}
Content(t) == IF t = 0 THEN {} ELSE cps[t].content

IsReach(l) == l.t = "cp" \/ l.t = "add"
TakenIdx(t) == CHOOSE i \in 1..Len(rec) : rec[i].t = "cp" /\ rec[i].taken /\ rec[i].cp = t
FactIdx(ls) == {i \in 1..Len(ls) : ls[i].t = "fact"}
FactSet(ls) == {ls[i].w : i \in FactIdx(ls)}
RECURSIVE Anc(_)
Anc(t) == IF t = 0 THEN {} ELSE {t} \cup Anc(cps[t].par)
\* The kernel number at the last line that says where the computer is. With the flush barrier,
\* every write whose fact comes after that line was made after it, so its report is numbered
\* at least this.
Lo == rec[Max({i \in 1..Len(rec) : IsReach(rec[i])})].kq

\* Receipts, causal: the stretch ending at #t starts after the line before it that says where
\* the computer was.
Seg(t) == LET i == TakenIdx(t) IN SubSeq(rec, Max({k \in 1..(i - 1) : IsReach(rec[k])}) + 1, i)
RECURSIVE Receipt(_, _)
Receipt(from, to) == IF to = from THEN <<>> ELSE Receipt(from, cps[to].par) \o Seg(to)

(* ---------------------------------------------------------------------- *)
(* The matcher                                                             *)
(* ---------------------------------------------------------------------- *)
Latest ==
    LET mine == {rp \in reps : rp.ep = ep}
    IN IF mine = {} THEN R1 ELSE (CHOOSE rp \in mine : \A q \in mine : q.n <= rp.n).run
\* Every report the kernel numbered before the fact's mark has left the ring.
Ready(f) == \A j \in 1..Len(ring) : ring[j].n >= f.mk
\* Reports match a fact by exact key in the same count, numbered before its mark; a gap in that
\* count between the last flush and the mark could hold a report of it.
Opinion(f) ==
    LET M == {rp \in reps : rp.key = f.key /\ rp.ep = f.ep /\ rp.n < f.mk}
        G == \E g \in gaps : g.ep = f.ep /\ f.lo <= g.n /\ g.n < f.mk
        rs == {rp.run : rp \in M}
    IN IF G /\ GapTaints
       THEN IF Smear /\ M = {} THEN [k |-> "attr", run |-> Latest] ELSE [k |-> "gap"]
       ELSE IF M = {} THEN [k |-> "noreport"]
       ELSE IF Cardinality(rs) = 1 THEN [k |-> "attr", run |-> CHOOSE r \in rs : TRUE]
       ELSE [k |-> "several"]

(* ---------------------------------------------------------------------- *)
(* Init and steps                                                          *)
(* ---------------------------------------------------------------------- *)
Init ==
    /\ up = TRUE
    /\ disk = {}
    /\ gk = 0 /\ kq = 0 /\ ep = 1
    /\ cps = <<>>
    /\ at = 0
    /\ wr = <<>>
    /\ inflight = {} /\ lostF = {}
    /\ rec = <<[t |-> "add", kq |-> 0]>>
    /\ ring = <<>> /\ reps = {} /\ gaps = {}
    /\ op = None
    /\ pub = [w \in 1..MaxW |-> None]
    /\ nRestore = 0 /\ nCrash = 0 /\ nClaim = 0

\* The kernel puts a report in the ring, or counts it lost when the ring is full.
Emit(rp) ==
    IF Len(ring) < RingCap
    THEN ring' = Append(ring, rp) /\ UNCHANGED gaps
    ELSE gaps' = gaps \cup {[ep |-> ep, n |-> rp.n]} /\ UNCHANGED ring

\* The guest runs while the engine is down too, and is paused by an operation.
Write(r, hidden) ==
    /\ op = None
    /\ Len(wr) < MaxW
    /\ hidden => r = Hostile
    /\ LET w == Len(wr) + 1 IN
       /\ wr' = Append(wr, [run |-> r, key |-> gk, hidden |-> hidden, n |-> kq, ep |-> ep])
       /\ gk' = gk + 1
       /\ disk' = disk \cup {w}
       /\ inflight' = inflight \cup {w}
       /\ IF hidden
          THEN UNCHANGED <<ring, gaps, kq>>
          ELSE kq' = kq + 1 /\ Emit([w |-> w, run |-> r, key |-> gk, n |-> kq])
    /\ UNCHANGED <<up, ep, cps, at, lostF, rec, reps, op, pub, nRestore, nCrash, nClaim>>

\* A process of the hostile run touches a file of R1 without changing it: the kernel reports it,
\* as the hostile run's.
Claim(w) ==
    /\ op = None /\ nClaim < MaxClaim
    /\ w \in disk /\ wr[w].run # Hostile
    /\ kq' = kq + 1
    /\ Emit([w |-> w, run |-> Hostile, key |-> wr[w].key, n |-> kq])
    /\ nClaim' = nClaim + 1
    /\ UNCHANGED <<up, disk, gk, ep, cps, at, wr, inflight, lostF, rec, reps, op, pub, nRestore, nCrash>>

\* The helper drains the ring, tagging what it drains with the count it has open.
Drain ==
    /\ up /\ ring # <<>>
    /\ reps' = reps \cup {[w |-> Head(ring).w, run |-> Head(ring).run, key |-> Head(ring).key,
                           n |-> Head(ring).n, ep |-> ep]}
    /\ ring' = Tail(ring)
    /\ UNCHANGED <<up, disk, gk, kq, ep, cps, at, wr, inflight, lostF, rec, gaps, op, pub, nRestore, nCrash, nClaim>>

\* A fact carries the key, the count, and the helper's mark: the kernel's number when it was seen.
FactLine(w) == [t |-> "fact", w |-> w, key |-> wr[w].key, ep |-> ep, mk |-> kq, lo |-> Lo]

\* The disk source delivers commits in order: the oldest write first.
EmitFact(w) ==
    /\ up /\ w \in inflight /\ \A v \in inflight : w <= v
    /\ rec' = Append(rec, FactLine(w))
    /\ inflight' = inflight \ {w}
    /\ UNCHANGED <<up, disk, gk, kq, ep, cps, at, wr, lostF, ring, reps, gaps, op, pub, nRestore, nCrash, nClaim>>

\* The comparer gives back, from the disk, a fact the stream lost.
Reconcile(w) ==
    /\ up /\ w \in lostF /\ \A v \in lostF : w <= v
    /\ rec' = Append(rec, FactLine(w))
    /\ lostF' = lostF \ {w}
    /\ UNCHANGED <<up, disk, gk, kq, ep, cps, at, wr, inflight, ring, reps, gaps, op, pub, nRestore, nCrash, nClaim>>

\* The matcher takes the facts in the order of the record.
Finalize(i) ==
    /\ up /\ i \in FactIdx(rec)
    /\ pub[rec[i].w] = None
    /\ \A j \in FactIdx(rec) : j < i => pub[rec[j].w] # None
    /\ Ready(rec[i])
    /\ pub' = [pub EXCEPT ![rec[i].w] = Opinion(rec[i])]
    /\ UNCHANGED <<up, disk, gk, kq, ep, cps, at, wr, inflight, lostF, rec, ring, reps, gaps, op, nRestore, nCrash, nClaim>>

Reserved == IF op.k = "cp" \/ (op.k = "restore" /\ ~op.saved) THEN 1 ELSE 0
Flushed == inflight = {} /\ lostF = {}

TakeCp ==
    /\ cps' = Append(cps, [par |-> at, content |-> disk, gk |-> gk, kq |-> kq])
    /\ rec' = Append(rec, [t |-> "cp", cp |-> Len(cps) + 1, par |-> at, taken |-> TRUE, kq |-> kq])
    /\ at' = Len(cps) + 1

CpBegin ==
    /\ up /\ op = None /\ Len(cps) + Reserved < MaxCp
    /\ op' = [k |-> "cp"]
    /\ UNCHANGED <<up, disk, gk, kq, ep, cps, at, wr, inflight, lostF, rec, ring, reps, gaps, pub, nRestore, nCrash, nClaim>>

CpCommit ==
    /\ up /\ op.k = "cp" /\ Flushed
    /\ TakeCp
    /\ op' = None
    /\ UNCHANGED <<up, disk, gk, kq, ep, wr, inflight, lostF, ring, reps, gaps, pub, nRestore, nCrash, nClaim>>

RestoreBegin(t) ==
    /\ up /\ op = None /\ nRestore < MaxRestore
    /\ t \in 1..Len(cps) /\ Len(cps) < MaxCp
    /\ op' = [k |-> "restore", t |-> t, saved |-> FALSE]
    /\ nRestore' = nRestore + 1
    /\ UNCHANGED <<up, disk, gk, kq, ep, cps, at, wr, inflight, lostF, rec, ring, reps, gaps, pub, nCrash, nClaim>>

RestoreSave ==
    /\ up /\ op.k = "restore" /\ ~op.saved /\ Flushed
    /\ TakeCp
    /\ op' = [op EXCEPT !.saved = TRUE]
    /\ UNCHANGED <<up, disk, gk, kq, ep, wr, inflight, lostF, ring, reps, gaps, pub, nRestore, nCrash, nClaim>>

\* Disk and guest RAM go back: the file keys and the kernel's numbers with them.
RestoreCommit ==
    /\ up /\ op.k = "restore" /\ op.saved /\ Flushed
    /\ RingBarrier => ring = <<>>
    /\ disk' = cps[op.t].content
    /\ gk' = cps[op.t].gk
    /\ kq' = cps[op.t].kq
    /\ ep' = IF NewCountOnGoBack THEN ep + 1 ELSE ep
    /\ rec' = Append(rec, [t |-> "cp", cp |-> op.t, par |-> at, taken |-> FALSE, kq |-> cps[op.t].kq])
    /\ at' = op.t
    /\ op' = None
    /\ UNCHANGED <<up, cps, wr, inflight, lostF, ring, reps, gaps, pub, nRestore, nCrash, nClaim>>

\* The engine stops while something is under way: the disk stream loses what was in flight; the
\* ring, outside guest RAM, stays; opinions already stored stay.
Crash ==
    /\ up /\ nCrash < MaxCrash
    /\ op # None \/ inflight # {} \/ ring # <<>>
    /\ up' = FALSE
    /\ nCrash' = nCrash + 1
    /\ lostF' = lostF \cup inflight
    /\ inflight' = {}
    /\ UNCHANGED <<disk, gk, kq, ep, cps, at, wr, rec, ring, reps, gaps, op, pub, nRestore, nClaim>>

Restart ==
    /\ ~up
    /\ up' = TRUE
    /\ rec' = IF lostF # {} THEN Append(rec, [t |-> "gap"]) ELSE rec
    /\ UNCHANGED <<disk, gk, kq, ep, cps, at, wr, inflight, lostF, ring, reps, gaps, op, pub, nRestore, nCrash, nClaim>>

Quiet ==
    /\ up /\ op = None /\ ring = <<>> /\ inflight = {} /\ lostF = {}
    /\ \A i \in FactIdx(rec) : pub[rec[i].w] # None
Done == Quiet /\ UNCHANGED vars

Next ==
    \/ \E r \in Runs, h \in BOOLEAN : Write(r, h)
    \/ \E w \in 1..MaxW : Claim(w) \/ EmitFact(w) \/ Reconcile(w)
    \/ Drain
    \/ \E i \in 1..LineMax : Finalize(i)
    \/ CpBegin \/ CpCommit
    \/ \E t \in 1..MaxCp : RestoreBegin(t)
    \/ RestoreSave \/ RestoreCommit
    \/ Crash \/ Restart
    \/ Done

Fairness ==
    /\ WF_vars(Restart)
    /\ WF_vars(Drain)
    /\ WF_vars(\E w \in 1..MaxW : EmitFact(w))
    /\ WF_vars(\E w \in 1..MaxW : Reconcile(w))
    /\ WF_vars(\E i \in 1..LineMax : Finalize(i))
    /\ WF_vars(CpCommit)
    /\ WF_vars(RestoreSave)
    /\ WF_vars(RestoreCommit)

Spec == Init /\ [][Next]_vars /\ Fairness

(* ---------------------------------------------------------------------- *)
(* Safety                                                                  *)
(* ---------------------------------------------------------------------- *)
TypeOK ==
    /\ up \in BOOLEAN /\ Len(cps) <= MaxCp /\ Len(wr) <= MaxW /\ Len(ring) <= RingCap
    /\ \A w \in 1..MaxW : pub[w].k \in {"none", "attr", "gap", "noreport", "several"}

Lost(w) == ~wr[w].hidden /\ [ep |-> wr[w].ep, n |-> wr[w].n] \in gaps
Claimed(w) == \E rp \in reps \cup Range(ring) : rp.w = w /\ rp.run # wr[w].run
\* A run is shown to have written w only if a report of that run about w reached the record.
Sound(w) == pub[w].k = "attr" => \E rp \in reps : rp.w = w /\ rp.run = pub[w].run

\* For every receipt between a checkpoint and one it leads to: the facts are exactly those on the
\* way, each once; the runs are shown to have written only what they reported; the rest is
\* unattributed or not matched yet, never spread over the runs.
BooksBalance ==
    \A to \in 1..Len(cps) : \A from \in Anc(to) :
        LET ls == Receipt(from, to)
            facts == FactSet(ls)
            byRun(r) == {w \in facts : pub[w] = [k |-> "attr", run |-> r]}
            unattr == {w \in facts : pub[w].k \in {"gap", "noreport", "several"}}
            pending == {w \in facts : pub[w] = None}
        IN /\ Cardinality(FactIdx(ls)) = Cardinality(facts)
           /\ facts = Content(to) \ Content(from)
           /\ byRun(R1) \cup byRun(R2) \cup unattr \cup pending = facts
           /\ \A w \in facts : Sound(w)

\* A report or an opinion never makes, changes or upgrades a fact, and a lost report is never
\* guessed: what it could have said is shown as a gap.
EpistemicSeparation ==
    /\ \A i \in FactIdx(rec) : rec[i].w \in 1..Len(wr)
    /\ Cardinality(FactIdx(rec)) = Cardinality(FactSet(rec))
    /\ \A w \in 1..Len(wr) : pub[w] # None => w \in FactSet(rec)
    /\ \A w \in 1..Len(wr) : pub[w] # None /\ Lost(w) => pub[w].k = "gap"
    /\ \A w \in 1..Len(wr) : pub[w] # None => Sound(w)
    /\ \A w \in 1..Len(wr) : pub[w].k = "noreport" => wr[w].hidden

\* A write reported once, whose report reached the record, that no other run claimed, is shown as
\* its run's, or as unattributed: gap when a gap sits in its window. Nothing else.
HonestAttributed ==
    \A w \in 1..Len(wr) :
        (pub[w] # None /\ ~wr[w].hidden /\ ~Claimed(w))
            => pub[w] \in {[k |-> "attr", run |-> wr[w].run], [k |-> "gap"]}

\* The hostile run's write is never shown as the innocent run's.
InnocentNotFramed == \A w \in 1..Len(wr) : wr[w].run = Hostile /\ pub[w].k = "attr" => pub[w].run = Hostile

(* ---------------------------------------------------------------------- *)
(* Steps and liveness                                                      *)
(* ---------------------------------------------------------------------- *)
AppendOnly == [][SubSeq(rec', 1, Len(rec)) = rec]_vars
OpinionsFinal == [][\A w \in 1..MaxW : pub[w] # None => pub'[w] = pub[w]]_vars
ReceiptsStable == [][\A to \in 1..Len(cps) : \A from \in Anc(to) : Receipt(from, to)' = Receipt(from, to)]_vars

\* Matching and gap recording converge after crashes and drains: every fact gets its opinion.
AllMatched == <>[](\A w \in 1..Len(wr) : w \in FactSet(rec) /\ pub[w] # None)
OpsFinish == [](op # None => <>(op = None))
=============================================================================
```

### `MatcherRing.cfg`, the protocol

```
CONSTANTS
    R1 = R1
    R2 = R2
    MaxW = 3
    MaxCp = 2
    MaxRestore = 1
    MaxCrash = 1
    MaxClaim = 1
    RingCap = 1
    NewCountOnGoBack = TRUE
    RingBarrier = TRUE
    GapTaints = TRUE
    Smear = FALSE
SPECIFICATION Spec
INVARIANTS
    TypeOK
    BooksBalance
    EpistemicSeparation
    HonestAttributed
PROPERTIES
    AppendOnly
    OpinionsFinal
    ReceiptsStable
    AllMatched
    OpsFinish
```

The fault runs set `Smear = TRUE`, `NewCountOnGoBack = FALSE`, `RingBarrier = FALSE` or
`GapTaints = FALSE`, and check the invariant named with each counterexample. The run that lets the
matcher decide before the ring drained uses a copy of the spec with `Ready(f) == TRUE`.
`InnocentNotFramed`, checked by some fault runs, is defined in the spec.
