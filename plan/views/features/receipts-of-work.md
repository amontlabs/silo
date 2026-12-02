# Receipts

## The choice

An agent's part, 28 November 2026. An agent finishes work in a fork and says all tests pass and it
only touched files in the repository.

The options:

- Build it in MVP (recommended). The receipt holds the outside record:
  the model calls and tool calls read at the boundary, the files created, changed or deleted between
  checkpoints, the hosts reached and bytes sent, and any gap, shown in the Swift Mac app (`mac-app`)
  and in `silo`, with copy and export controls so you can hand a full receipt with its relevant
  record lines and file diffs to any agent for analysis. Later features add processes, spend, tasks
  and screen recordings to the same receipt. It costs building the receipt and export formatter in
  Zig in MVP.
- Leave it out until after MVP. You read raw JSON lines from `silo` and inspect diffs by hand. It
  costs the clearest way to compare what an agent claimed with what Silo saw.

Recommended: build it in MVP. The receipt is how you verify agent work at a glance without taking
the agent's word for it.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

It is large: its text carries the whole list of `what-a-receipt-holds`, which has no verdict. It could be cut into a first receipt and the rest.

## A first receipt, in the first build

An agent's part, 24 November 2026, from [the comparison of first builds](../../../research/2026-11-24-first-build-and-the-record/README.md). The doubt above, made concrete. A first receipt holds
only what the first build's record has: what you asked, the files that changed in and outside the
repository, the commands with the exit code the agent program sent to its model (a report read from
the traffic), the hosts reached and how much was sent, the conversation's spend, and the agent's
own last words beside them. It says what it does not have yet: processes, and anything a rule
decided. On a real night it catches the two false claims #371 caught, «All tests pass.» against
an exit 1 and «I only changed files in the repo.» against files deleted outside it. Proposed: a
new feature in `views`, split from this one, read from the `silo` command.

## polarzero's words, 30 November 2026

polarzero clarified that a receipt is requested between any two checkpoints of a computer or from
an ancestor checkpoint on a base computer to a checkpoint on a fork derived from it, staying core
and unopinionated and scoping `Record`, `Diff`, `Network` and `Traffic` in the app, while the
shipped Audit extension adds promptable audits as an `Audit` lens on top.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-books-balance-receipts-tla-audit`,
`research/2026-12-01-punchhole-thinning-and-wave3c-counter-tla`,
`research/2026-12-01-engine-dos-complexity-and-index-audit`,
`research/2026-12-01-cli-and-engine-hardening-audit`, `research/2026-12-01-mac-app-adversarial-audit`
and `research/2026-12-01-plan-and-threat-model-audit`. `books-balance` is kept by this feature, and TLA+ trials of it found:

- **The cut at a checkpoint holds for every source, at the moment.** Waiting for the disk source
  before writing a checkpoint's line leaves out the boundary (5 and 10 states) and the guest's
  writes between the moment and the line (6 states). A checkpoint line names, for each source's
  count, the number of the last line that belongs before its moment, and a receipt cuts each
  source's lines at those numbers, not at the line's place in the record. The disk source numbers
  the moment exactly. How the boundary's number at the moment is taken is to find out; pausing the
  vCPUs across the swap and reading it then is one way.
- **A receipt spans a checkpoint and one it leads to.** After a restore, two checkpoints of one
  computer can sit on two branches, and nothing happened "between" them. A receipt runs from a
  checkpoint to one it leads to by the parents the checkpoint lines name, on one computer or across
  forks, and any other span is refused as a sibling fork's is (`unknown_checkpoint`). A diff still
  compares any two. This is a change to `what-a-receipt-is`, so polarzero rules on it.
- **A receipt that crosses a restore shows it.** Bytes sent, hosts reached and model calls made on
  the branch a restore left are not undone. The receipt that crosses the restore keeps the line
  "went back to `#1` from `#2`", so a reader sees a branch was left and can open it.
- **A dropped computer's last stretch.** Lines after its last checkpoint are in no receipt. The
  audit proposes that a drop takes a checkpoint first, as a restore does; the other way is a
  receipt that ends at the drop.
- **The engine cuts, the app does not.** The app's `ReceiptCut` is a second copy of the server's
  `receiptAcross`. A receipt comes with the line numbers that bound it in each record.
- **Export.** An export of a large span holds about 22 times the span's size: the span is bounded,
  or the export is written as it is read. `receipts export` replaces a directory that holds only
  `receipt.md`, `record.jsonl` and `diffs.json`, so a folder of your notes named `receipt.md` is
  replaced without a word. A file only Silo writes, such as `.silo-bundle`, tells them apart.
- **What a receipt files under Facts.** A request's content is the agent program's account
  (the audit notes of `model-calls-in-the-record`), and what Silo cannot see is listed in
  `what-silo-cannot-see`, which the threat model proposes this feature should need.

## Protocol model

An agent's trial, 2 December 2026, on polarzero's Mac (16 cores, 64 GB), TLC 1.7.4 through
`tools/tla/tlc -workers 4` (deadlock checking on; dead-action gate passed). Spec `ReceiptLineage`:
Wave 3C's, merged with Wave 4H's network facts (the boundary in the barrier), the checkpoint at
its moment (the guest runs past it; facts of acts after it wait for the line), its progress
properties, and a drop that takes a checkpoint first (`before_drop`). Computers `C1`, `C2`;
checkpoints, restore with a save first, fork, drop, a crash between any two steps; disk facts lost
in a crash and given back by the comparer; network facts kept by the boundary. Bounds: 2 writes,
1 network event, 3 checkpoints, 1 restore, 1 fork, 1 drop, 1 crash.

287,021 distinct states (608,836 generated), graph depth 20, 16 min 50 s; at 1 write, 38,366
distinct, depth 18. Zero dead actions (19). Invariants `BooksBalance`, `CausalSpanExact`,
`EndingAtExact`, `NoSilentDrop`, `DroppedFullyReceipted`, `FactsFromWrites`, `NetInItsStretch`,
`NetNotAcrossRestore`; properties `AppendOnly`, `CrossForkMonotonic`, `FactsLand`, `NetLands`,
`OpsFinish`, `CpSucceeds`, `ForkSucceeds`, `RestoreSucceeds`, `DropSucceeds`.

Planted faults caught (each one rule off):
- The cut by line position, as `receiptAcross` builds it: `CausalSpanExact`, 9 states (`#1`; a
  restore saves `#2` and goes back to `#1`; a drop saves `#3`; the receipt `#2`→`#3` is served).
- No save before a restore: `NoSilentDrop`, 8 states.
- No flush barrier: `EndingAtExact`, 4 states.
- The boundary not in the barrier: `NetInItsStretch`, 5 states.
- The barrier for everything in flight, not at the moment: `NetInItsStretch`, 6 states (a host
  reached after the moment lands before the line).
- A drop with no checkpoint first: `DroppedFullyReceipted`, 5 states (a write's fact after the
  last checkpoint of a dropped computer is in no receipt that ends at a checkpoint).

No new counterexample came from the merge: the merged protocol passed as first written.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `BooksBalance` | safety | `loop-sim` receipt law: for every span from an ancestor, the file facts are the difference of the simulated contents |
| `CausalSpanExact`, `EndingAtExact` | safety | `loop-sim`; the engine tests in `research/2026-12-01-books-balance-receipts-tla-audit/repro/` |
| `NoSilentDrop`, `DroppedFullyReceipted` | safety | `loop-sim`: every line in one receipt ending at a checkpoint; `moves.zig`: a restore and a drop take a save first |
| `NetInItsStretch`, `NetNotAcrossRestore` | safety | `loop-sim` with the boundary as a numbered source: each network fact cut by the boundary's number at the moment |
| `FactsFromWrites` | safety | `loop-sim` |
| `AppendOnly`, `CrossForkMonotonic` | step | `loop-sim`'s record verification; a receipt's bytes unchanged after its base is dropped or goes back |
| `FactsLand`, `NetLands`, `OpsFinish` | liveness | `laws.zig` with their numbers; `explore.zig` |
| `CpSucceeds`, `ForkSucceeds`, `RestoreSucceeds`, `DropSucceeds` | liveness | `laws.zig`: with no fault, an operation begun succeeds, with a `Planted` helper that fails every one |
| `Crash`, `Restart`, `Reconcile` | fault | `loop-sim`: crashes at every call |
| `CpMoment`, `CpCommit`, `RestoreSave`, `DropSaveCp` behind the barrier | steps | `moves.zig`, `invariants.zig`: the line waits for each source's number at the moment |
