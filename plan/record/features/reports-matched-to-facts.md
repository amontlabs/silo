# Reports matched to facts

## The choice

An agent's part, 22 November 2026. A program inside main says it wrote 2 MB to `out.log`. The disk,
seen from outside, shows that `out.log` did not change.

The options:

- Build it (recommended). That report gets "mismatch", and a report the disk agrees with gets
  "matched". A matched report is still unverified. It costs one more mark on screen, and one thing
  to learn: matched does not mean seen.
- Leave it out. Each report stands alone. It costs the one signal that what the inside says and what
  Silo saw disagree.

Recommended: build it. The comparison is cheap once both the file changes and the processes are in
the record.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

Matched and mismatch are opinions, so they are kept beside the record and say whose they are. This
feature therefore originally came after `opinions-beside-the-record`. Which classifier gives them is
not said, and how a report is matched to a fact is open: `matching-reports-to-facts`.

An agent's part, 30 November 2026. On polarzero's direction, `matching-reports-to-facts` and this
feature moved into `mvp` right after `processes-in-the-record` so MVP ties kernel reports to outside
disk and network facts and flags mismatches directly. `opinions-beside-the-record` was removed from
`needs` because it bundles post-MVP extension classifiers; MVP keeps a small built-in opinion slot
apart from the record for `matched` and `mismatch`, keeping `opinion-stored-apart` and
`never-shown-as-a-fact`. Note on the 22 November example above: under `matching-reports-to-facts`,
a buffered content write to `out.log` gets `mismatch` only once a sync or committed transaction is
contradicted by the disk fact; hidden writes with no report show as `unattributed` (no report while
the kernel count had no gap).

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-vm-kernel-patches-exploit-audit`,
`research/2026-12-01-vm-kernel-wave2-counter-audit`,
`research/2026-12-01-books-balance-receipts-tla-audit` and
`research/2026-12-01-punchhole-thinning-and-wave3c-counter-tla`. The reports are on their audit
branches, not yet on `main`.

The prototype matcher attributed work to the wrong run without anyone being root. With the fixes
below it gave the expected verdict on all 12 synthetic runs. Before its port into the engine:

- **A write report accounts for one change.** Today it accounts for every later change of its file,
  for ever, so a raw write into the file's blocks months later is put down to the run that last
  wrote it. A write's account is the first commit that lands the file's data and is not wholly a
  raw write the kernel reported, and raw writes are matched to `write` facts by block. A first fix,
  "the first commit that writes the file's data", let a raw write that landed first take that
  commit, and then flagged the honest writeback.
- **UDP is joined by source port.** Joined by destination, another run's datagrams to a server one
  run had `connect()`ed to are put down to that run. The kernel reports a UDP socket's first send
  with its source port, as it does a TCP SYN; that report is not written yet.
- **A run starts only with a value the helper put in its launch.** Today any exec that names
  `silo-run` starts one. A reused serial is refused.
- **Docker.** overlayfs copy-up writes a file's data with no write report. Without a rule for the
  file's creator, every such fact is `unattributed: no report`, and the benchmark check of
  `matching-reports-to-facts` fails on Docker.
- **Facts are compared after IP reassembly.**
- **A restore and a fork start a new count.** A restore takes back the guest's file keys and the
  kernel's report numbers, so a report from one side of it matches a fact from the other: a hidden
  write of one run shown as another's (TLC, 14 and 15 states). Every restore opens a new count once
  the paused guest's ring is drained. How the restored kernel learns it was restored is to find
  out: the VMM could write a new generation into the ring region outside guest RAM on every restore
  and fork, or the guest could read Linux's VM generation ID device.
- **"Not matched yet" is a third state.** A fact whose report may still be in the ring is neither
  attributed nor unattributed. Calling it "no report" accuses an honest run (4 states), and an
  opinion that changes later is one a reader may already have acted on. The fact stays "not matched
  yet" until the ring is drained past its mark; then one opinion is written, once.
- **A gap reaches only its window.** A kernel gap reaches the facts whose window, from the last
  checkpoint or restore line to the fact's mark, holds it. A fact is unattributed because of a gap
  only when that gap sits in its window. A matcher that calls every fact a gap otherwise meets
  every property the trial checked; a positive property (an honest run is matched exactly) catches
  it.
- **Network facts.** A connection fact that arrives after a checkpoint's line, or whose report the
  ring lost, is placed by the boundary's own number at the checkpoint's moment; otherwise an honest
  connection is called "no report", the sign of a hidden act (TLC, 10 states).

## Protocol model

An agent's trial, 2 December 2026, on polarzero's Mac (16 cores, 64 GB), TLC 1.7.4 through
`tools/tla/tlc -workers 4` (deadlock checking on; dead-action gate passed). Spec `MatcherRing`:
Wave 3C's, merged with Wave 4H's network acts (a source port a restore takes back, facts from the
boundary, the boundary in the barrier) and its progress properties; a checkpoint is now taken at a
moment the guest runs past, and a fact's gap window starts at the kernel number at the moment of
the last checkpoint, not at its line. Runs `R1` and a hostile `R2` (hides acts, claims `R1`'s
files, floods the ring); a ring of one; restore with a save, ring drained and a new count; crash.
Bounds: 2 acts, 2 checkpoints, 1 restore, 1 crash, 1 claim.

352,042 distinct states (726,474 generated), graph depth 19, 2 min 29 s. Zero dead actions (16).
Invariants `BooksBalance`, `EpistemicSeparation`, `HonestAttributed`, `HonestExact`,
`InnocentNotFramed`; properties `AppendOnly`, `OpinionsFinal`, `ReceiptsStable`, `AllMatched`,
`AttributedIfNoFault`, `OpsFinish`.

Planted faults caught:
- The window starting at the kernel number at the line (as Wave 3C's model had it):
  `EpistemicSeparation`, 9 states. The moment at kernel number 0; `R1` writes a file (its report
  fills the ring) and opens a connection (its report lost: gap at 1); the line is written at 2;
  the connection's fact lands after the line, its window starts at 2 and misses the gap, and `R1`'s open
  act is called "no report", the sign of a hidden one. With the window at the moment it is "gap".
  This settles Wave 4H's unchecked item.
- One count across a restore: `HonestAttributed`, 13 states.
- An opinion before the ring drained: `EpistemicSeparation`, 4 states.
- An unattributed act smeared onto the latest run: `EpistemicSeparation`, 6 states.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `EpistemicSeparation` | safety | `matcher-sim` (new, `engine/sim/matcher_sim.zig`): the kernel ring as a bounded source, the disk source, the boundary and the comparer; a law per clause, each with a `Planted` fault |
| `HonestAttributed`, `HonestExact` | safety | `matcher-sim`, honest runs, no gap in the window |
| `InnocentNotFramed` | safety | `matcher-sim`, planted: one count across a restore |
| `BooksBalance` (per run, unattributed, not matched yet) | safety | `matcher-sim` receipt law |
| `AppendOnly`, `OpinionsFinal`, `ReceiptsStable` | step | `matcher-sim`; `loop-sim`'s record verification |
| `AllMatched`, `AttributedIfNoFault` | liveness | `laws.zig`, with their numbers |
| `OpsFinish` | liveness | `laws.zig`, `explore.zig` |
| `Write` hidden, `Claim`, `Emit` with a full ring | hostile, fault | `matcher-sim` hostile source; ring capacity a parameter |
| `CpMoment` (window start = kernel number at the moment), `RestoreSave`, `RestoreCommit` (drain, new count) | steps | `moves.zig`, `invariants.zig`, `explore.zig` |
| `Crash`, `Restart`, `Reconcile` | fault | `matcher-sim` and `loop-sim`: crashes at every call |
