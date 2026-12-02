# Checkpoint deltas and the journal tap's parsers: Wave 2C's findings run, fixed and fuzzed, and its TLA+ model counter-audited

An agent's work, 1 December 2026, for polarzero. Wave 2C (`research/2026-12-01-checkpoints-durability-tla-and-audit/`,
branch `research/checkpoint-durability-audit`, commit `4a190c0c8`) checked checkpoints, restore and forks on
deltas with TLC, then read two prototypes as an attacker would: `delta.rs` of
`2026-11-30-apfs-checkpoints-durability` and the ext4 and jbd2 parsers of `2026-11-29-jbd2-benchmark`.
Most of its prototype findings were read, not run. This report runs each of them as a failing test, fixes
them in a patch that makes every test pass, fuzzes the patched parsers, and checks three things Wave 2C's
model did not. It changes no verdict and writes nothing in `plan/`. The patches are to research
prototypes, not to Silo: they are evidence for the first build worker's brief, not code to merge.

Everything is in [`poc/`](poc/). `poc/run.sh` takes the original files from this repository, applies the
patches, and runs the tests and the fuzzer on both (section 2).

## 1. Verdict

Every finding of Wave 2C on these files is real. Each one fails a test against the original file, and
the test passes against the patched file. Twelve more came out of the reproducers and the fuzzer. One of
them needs no hostile guest: on a journal without checksums, the 29 November parser misreads every
transaction that logs a block, and then waits on it for ever. mke2fs made journals without checksums
until e2fsprogs 1.43 (2016), and makes them still whenever `metadata_csum` is off.

Wave 2C's TLA+ model holds up. With no fault at all, every checkpoint, restore, fork and thinning it
starts succeeds, so its liveness was not vacuous for this protocol. Its liveness properties alone could not
have shown that: they pass on a helper that refuses every checkpoint (section 3.2). A full volume in the
middle of a merge, a restore's copy or a fork's copy breaks nothing (section 3.4). A fork of a fork
holds its source only if it starts from a fork recorded made (section 3.5).

Two of Wave 2C's rules need a sentence more. S10 says reading skips an entry whose data does not match
its CRC. Skipping is right only for the entries of the last hook call of a delta that was never sealed:
those are the only ones a power cut can tear. Anywhere else a mismatch is damage, and skipping it hands
the restore the newer bytes without a word (D7 below). The patch refuses such a delta. And the merge S7
describes needs free space at the moment the disk is full (section 4).

### Findings

"Wave 2C" says whether Wave 2C reported it: "shown" if it ran it, "read" if it found it by reading.
Every row has a test in `poc/` that fails on the original file and passes on the patched one, except D12,
which no test outside the file can reach (it has a unit test in the patched file).

| # | Finding | Where | Wave 2C | Severity | What the test shows on the original |
|---|---|---|---|---|---|
| D1 | A `ckpt` request sent again truncates the open delta | `delta.rs:41-56` | read (S3) | Critical | Restoring checkpoint d1 gives block 5 the bytes written after its moment (`X`, not 6) |
| D2 | The same request while the hook writes through the old descriptors: the index gets a zero-filled start | `delta.rs:41-56` | read (S3) | Critical | Restore writes block 11's old bytes over block 0, the partition table |
| D3 | A full volume marks blocks copied that have no index entry (`write_all_at` at 164 or 174 fails after `mark` at 171) | `delta.rs:158-175` | read (S9) | High | The guest's write fails; written again, it lands with no copy, and the checkpoint restores the new bytes (block 1 when the data write fails, block 3 when the index write does) |
| D4 | No barrier between the copy and the change it protects | `delta.rs:164,174` | modeled (S1) | Critical | Copy, write, guest flush, power cut: the checkpoint restores block 3 as `X` |
| D5 | A torn or zero-filled `.idx` tail reads as entries "block 0 at offset 0" | `delta.rs:169-175,285-298` | read (S10) | High | After a power cut mid-copy, block 0 is restored as zeroes; with 32 zero bytes appended, as block 4's bytes |
| D6 | An index entry on the drive whose data is not | `delta.rs:169-175` | modeled (S10) | High | Block 4 restored as zeroes |
| D7 | No checksum is checked on restore | `delta.rs:285-298` | read (S10) | High | One flipped bit in a sealed delta is restored silently |
| D8 | An entry past the disk | `delta.rs:288,298` | read | Medium | Block 2^40: panic, index out of bounds. Block 8 or 63 of an 8-block disk: the restored disk grows |
| D9 | A failed restore leaves `OUT` half written | `delta.rs:272-312` | read | Medium | `OUT` exists after the error |
| D10 | A disk whose size is not a multiple of 4 KiB grows on restore | `delta.rs:298` | new | Low | 10,000 bytes restored as 12,288 |
| D11 | `offset + len - 1` overflows in the hook | `delta.rs:210` | new | Low | Debug build: panic. libkrun checks ranges before the hook, so only a libkrun bug reaches it |
| D12 | Any `lseek` error is taken as "no more data", so a discard skips its copy | `delta.rs:126` | read | Medium | Not reachable from outside the file; the patched file's unit test fails `lseek` with `EIO` |
| O1 | 100-byte group descriptors | `ext4.rs:129,168` | shown (#1) | High | Panic: range end 4100 out of range for 4096 |
| O2 | 4,294,967,280 groups are read one by one, one block read per group | `ext4.rs:132,165-176` | shown (#2) | High | 1,000,001 block reads and still going; the fuzzer found 122 superblocks that each read 200,000+ |
| O3 | Three shared tree blocks make 157,216,000 extents | `ext4.rs:381-415` | shown (#3) | High | 10,001 reads and 3,389,460 extents before the test's cap |
| O4 | Inode 0, or one past the table | `ext4.rs:201-206` | shown (#4, #5) | High | Panic. A superblock naming its journal or orphan inode out of range does it: 730 such panics in the release fuzz run |
| O5 | `first_data_block` past `blocks_count` | `ext4.rs:132` | shown (#6) | Medium | Debug: subtraction overflow. Release refuses |
| O6 | A file name with a newline or a tab forges lines and columns of the export | `facts.rs:17-26`, `shadow.rs:868-905` | read | High | A real mkfs image exports 53 lines for 52 paths; one line has 7 columns |
| O7 | A journal inode with no extents | `shadow.rs:103` | read | High | Panic on `jmap[0]` |
| O8 | The journal superblock's `start` is not checked | `jbd2.rs:54`, `shadow.rs:137` | read | High | Panic: index 4,294,967,280 of 1,024 |
| O9 | `next` overflows at position `u32::MAX` | `jbd2.rs:72` | read | Medium | Debug: panic. Release wraps to position 0, the journal superblock |
| O10 | Without journal checksums, a tag's flags are read at byte 4; they are at byte 6 | `jbd2.rs:179-190` | new | High | A journal debugfs wrote with no checksum parses as `Missing(8)` instead of its transaction of blocks 300, 301, 302 |
| O11 | `s_log_block_size` of 64 or more | `ext4.rs:99` | new | Medium | Debug: shift overflow. Release masks the shift: 66 passes as 4 KiB blocks |
| O12 | `ipg * ngroups` in `u32` | `ext4.rs:133` | new | Medium | Debug: overflow. Release accepts an inode count that wrapped, after 65,537 block reads |
| O13 | `blocks_count` near `u64::MAX` | `ext4.rs:132` | new | Medium | Debug: overflow. Release accepts a filesystem of 0 groups |
| O14 | An inode table at block 2^64-2 | `ext4.rs:205,247` | new | Medium | Debug: overflow in `inode_loc` and in `merge`. Release puts inode 33 in block 0 |
| O15 | GPT LBAs times 512 | `ext4.rs:44,51` | new | Medium | Debug: overflow. Release accepts a partition at LBA 2^56 at a wrapped offset |
| O16 | The block reader's `(b + 1) * BS` | `shadow.rs:84` | new | Medium | Debug: overflow, 15 times in the fuzzer's 2,000 loads |
| O17 | Two names print the same | `facts.rs:17-26` | new | Medium | The byte `0xFF` and the four characters `\xff` both print `\xff`. Escaping `\n` alone would add more such pairs |
| O18 | A journal of 4 billion blocks is accepted | `jbd2.rs:61` | new | Low | One transaction read 1,000,001 blocks and was still going. In `shadow.rs` the journal's own size bounds it |
| O19 | A block shorter than 4 KiB from the reader | `jbd2.rs:157-166` | new | Low | Panic. The tap reads partial writes back as whole blocks, so only a caller's bug reaches it |

### What the patches do

`delta.rs` (`poc/delta/delta.patch`, which also adds `crc32c` to the launcher's `Cargo.toml`):

- Deltas are created with `O_EXCL`, and their folder is flushed (D1, D2). A request whose delta exists
  gets `AlreadyExists`. Answering it as before, and dropping a request older than the open delta, are
  `main.rs`'s part and are not in the patch.
- A block is marked copied only after its data and its index entry are written. A hook call that fails
  anywhere unmarks what it marked and truncates both files back (D3).
- A hook call that copied ends with `F_BARRIERFSYNC` of `.data`, then of `.idx` (D4).
- An index entry is 32 bytes: magic, the number of the hook call, the block, the data offset, the
  CRC32C of the 4 KiB copied, and a CRC32C of the entry's first 28 bytes. `seal` appends a footer that
  counts the entries before it (D5 to D7).
- `restore` checks every entry against the disk and the data file. An entry that fails is skipped only
  if it belongs to the last hook call of a delta that has no footer; anything else refuses the restore as
  damaged. It builds `OUT.part`, flushes it, renames it to `OUT` and flushes the folder, and deletes
  `OUT.part` on any error (D5 to D9). It writes only the bytes of the last block that the disk has (D10).
- The hook refuses a range that overflows (D11). A discard copies the rest of its range when `lseek`
  fails with anything but `ENXIO` (D12).

The observer (`poc/observer/ext4.patch`, `jbd2.patch`, `facts-shadow.patch`):

- The superblock is checked, as the kernel checks it, before anything is computed from it: 4 KiB blocks,
  8 to 32,768 blocks per group, inodes per group a whole number of inode blocks and at most 32,768, a
  descriptor size that is a power of two, the first data block inside the filesystem, at most 2^22
  groups, the inode count equal to the product computed in 64 bits, and the last block it claims
  readable inside the partition (O1, O2, O5, O11 to O13).
- Each descriptor block is read once, and every bitmap and inode table it names lies inside the
  filesystem (O2, O14). `inode_loc` returns an error for inode 0 and for one past the table (O4). Sums are
  checked or saturating (O14, O15, O16).
- An extent tree is a tree: a tree block reached twice refuses the inode. Extents come in logical
  order, never overlap and are never empty, and one inode has at most 2^22 of them (O3). The shadow
  refuses a filesystem whose files claim more blocks than it has, which bounds every later walk.
- The journal superblock's `start` is 0 or a position inside the log, the journal is at most 2^24
  blocks, and a transaction reads at most one pass round the log (O8, O9, O18). Every block must be 4
  KiB (O19). A tag's flags are read at byte 6 whatever the checksum version, as the kernel's
  `journal_block_tag_t` has them (O10). A journal inode with no extents, or a journal longer than 2^24
  blocks, is refused (O7).
- `show` prints `\\` for a backslash and `\xNN` for each byte of a control character, of U+2028 and
  U+2029, and of invalid UTF-8. No two names print the same, and no name makes a line or a column (O6,
  O17). The JSON facts were already escaped; with this, a backslash in a name appears doubled there too.

## 2. Before and after

Run on polarzero's Mac, 1 December 2026 (M4 Max, 16 cores, 64 GB, macOS 26.5, Rust 1.99.0). Other
agents ran their own work on it the whole time (load average 26 to 59), so the times are long for
what was done.

### The reproducers

`delta.rs` is compiled unchanged except two lines: its `use std::fs::{File, OpenOptions}` and its
`libc::fcntl` point at `poc/delta/shimfs.rs`. The shim passes every call to the real file and keeps what
was not flushed, so a test can cut the power: it puts back what a file held at its last flush, or
zero-fills what grew (as a filesystem whose size reached the drive before its data), or keeps only the
index. A barrier makes its file's writes durable. That is the same assumption as Wave 2C's model: that
`F_BARRIERFSYNC` on the delta orders later writes to `disk.raw` on the same volume, which nobody has
measured (Wave 2C's test C3). The full volume is an `ENOSPC` the shim returns after a set number of
writes. libkrun is a three-line stub of its `BlockWriteHook` trait; each test plays its part, the hook
first and the change after it.

The observer's `ext4.rs`, `jbd2.rs`, `facts.rs` and `shadow.rs` are compiled unchanged as a library. The
seeds are real filesystems: `mkfs.ext4` 1.47.2 on the Linux test machine made a 32 MiB ext4 holding files
named `new\n12\t0\tfile\t0\t644\tmade-up`, `tab\tname` and `esc\x0a` (a backslash, literally), and
`debugfs` wrote two committed transactions into its journal, once with `jbd2` checksums v3 and once with
none. `poc/observer/seeds/build.py` rebuilds them from 62 KB.

| Suite | Build | Original files | Patched files |
|---|---|---|---|
| `delta.rs`, 18 reproducers | debug | 3 pass, 15 fail | 18 pass |
| | release | 4 pass, 14 fail (D11 does not overflow in release) | 18 pass |
| `delta.rs`, 5 unit tests in the patched file | debug | (not in the original) | 5 pass |
| observer, 25 reproducers | debug | 6 pass, 19 fail | 25 pass |
| | release | 7 pass, 18 fail (O5 is refused in release) | 25 pass |

The tests that pass on the original files are the regressions: discards over data and holes, unaligned
discards and writes, `F_PUNCHHOLE` refused with `EINVAL` when not 4 KiB aligned (as Wave 2C measured), a
chain of three checkpoints each restored exactly, a checksummed journal, a sequence number that wraps, a
flipped descriptor byte, the seeds loading, and the JSON facts. They show the patch changes nothing
that worked.

Each patched suite ran five times in a row with the same result each time; no test is flaky.

### The fuzzer

`poc/observer/fuzz.rs` mutates the seeds and calls each parser under `catch_unwind`. A mutation is 1
to 4 of: a byte, a bit, a number from a list of edge values (0, 1, 2^31, 2^32 - 1, `u64::MAX` and so
on) of 1, 2, 4 or 8 bytes in either byte order, or a copy from elsewhere in the block. Every reader it
hands a parser counts its calls and stops at a cap, so a walk that does not end shows as a cap hit, not
a hang. An allocator counts live bytes; a watchdog ends the run on one input over 10 s or 4 GiB live.

| Target | What is mutated | Cap |
|---|---|---|
| `sb` | a seed's superblock and first descriptor block, then `Geo::parse`, `inode_loc` of the inodes the shadow asks for, `static_meta` | 200,000 block reads |
| `ext` | half: a seed's inode and its tree blocks; half: a made-up tree of 1 to 4 layers of up to 340 entries, children shared, one node in ten pointing back up | 20,000 reads or 4 million extents |
| `dir` | a seed's directory block, then `dir_entries` | |
| `jbd` | a seed journal's first 9 blocks, then `JSuper::parse` and `parse_txn` from its start, from other positions, and with other sequence numbers | 200,000 reads |
| `show` | a random name with control bytes, invalid UTF-8 and backslashes; a property: no control byte, and a name one byte different prints differently | |
| `load` | 1 to 3 blocks of a whole seed (superblock, descriptors, inode table, directory, tree, journal), then `Shadow::load`, `export` and `paths`; a property: one export line of six columns per path | 400,000 reads |

"Props" counts outputs that broke the target's property; "max reads" is the most reads one input made.

| Files | Build | Iterations | Panics (sites) | Cap hits | Props | Max reads (`sb`, `ext`) | Peak live | Watchdog |
|---|---|---|---|---|---|---|---|---|
| original | release | 255,000 (50,000 a target, 5,000 loads) | 807 (3) | 122 `sb`, 2,555 `ext` | 44,413 `show`, 3,645 `load` | 200,001, 20,001 | 227 MiB | none |
| original | debug | 102,000 (20,000 a target, 2,000 loads) | 595 (9) | 971 `ext` | 17,750 `show`, 1,437 `load` | 1, 20,001 | 227 MiB | none |
| patched | release | 20,400,000 (4,000,000 a target, 400,000 loads) | 0 | 0 | 0 | 2, 7 | 101 MiB | none |
| patched | debug | 5,100,000 (1,000,000 a target, 100,000 loads) | 0 | 0 | 0 | 2, 7 | 101 MiB | none |

The patched runs took 86.6 s (release) and 86.3 s (debug); the longest single input took 129 ms, under
load. The original's panic sites, debug build: `ext4.rs:99` (shift), `:132` (subtraction), `:133`
(multiplication), `:202` (inode 0), `:205` (index), `:247` (`merge`), `shadow.rs:84` (block reader),
`:103` (`jmap[0]`), `:137` (`jm[p]`). In release, `ext4.rs:205`, `shadow.rs:103` and `shadow.rs:137`.
`ext4.rs:247` and `shadow.rs:84` were found by the fuzzer alone. The `ext` caps are O3: in release,
1 tree in 20 reached 20,000 reads, and the 50,000 trees took 28 s against 18 s for 4,000,000 patched
ones. `dir_entries` gave no panic before or after: it already checks every length.

`poc/run.sh 500000` rebuilt both from this repository's files and the patches and ran all of the above
again: section 5 has its output.

## 3. Wave 2C's TLA+ model, counter-audited

`tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25.0.3), 3 to 8 workers, on the same Mac and
under the same load. Wave 2C's `SiloCheckpoints.tla` and its configuration were copied from its report
unchanged. Every check below is in a second module, `SiloCheckpointsAudit`, that `EXTENDS` it and uses
its actions as they are; it is printed at the end of this section. No `.tla` or `.cfg` file is in the
repository.

### 3.1 Wave 2C's run, again

The final configuration without its two temporal properties: 11,464,743 states generated, 3,212,846
distinct, depth 44, no error, in 1 min 15 s. These are Wave 2C's numbers exactly.

### 3.2 Positive progress with no fault

Wave 2H (`research/linux-vm-counter-audit`) found that Track 4's liveness properties hold for a protocol
in which every start fails, and asked for a property that says an operation with no fault succeeds
(its C4). Wave 2C's two properties have the same gap. `EveryOpEnds` counts a checkpoint that fails as
ended, and `Converges` holds once everything is quiet. Four properties were added:

```tla
CheckpointSucceedsIfNoFault == [](faults = 0) => \A c \in Ck : (cat[c] = "opening") ~> (cat[c] = "taken")
RestoreSucceedsIfNoFault    == [](faults = 0) => ((rs.st = "begun") ~> (rs.st = "done"))
ForkSucceedsIfNoFault       == [](faults = 0) => ((fk.st = "making") ~> (fk.st = "made"))
ThinSucceedsIfNoFault       == [](faults = 0) => \A j \in Ck : (cat[j] = "dropping") ~> (cat[j] = "gone")
```

- **Wave 2C's protocol passes them.** Final bounds with `MaxFaults = 0`, the four properties with
  `Converges` and `EveryOpEnds`, every invariant, deadlock checking on: 240,584 states generated, 79,046
  distinct, depth 40, no error, in 58 s; the properties over 1,343,782 states of their tableau. With
  `MaxFaults = 1` the properties add nothing: a behavior with a fault satisfies them, and a behavior
  without one is a behavior of the `MaxFaults = 0` run, under the same fairness.
- **Wave 2C's properties alone would not have shown it.** A planted helper answers every moment
  "failed" with no fault (its `HMoment` replaced by `HMomentNoSpace` without the fault count). With
  `Converges` and `EveryOpEnds` only: 11,121 states generated, 2,726 distinct, no error. With
  `CheckpointSucceedsIfNoFault`: violated, 21 states then stuttering; each of the three checkpoints opens
  and fails, and nothing else happens.

### 3.3 Dead branches, `Rest`, and states never reached

TLC's coverage of the run of 3.1 counts each expression. Three things came out of it.

- **`Rest` fired 131,348 times and found 0 new states.** That is what it is: `Quiet /\ UNCHANGED vars`,
  a step that changes nothing, there only so that deadlock checking does not report a quiet state.
  `tools/tla/tlc`'s dead-action gate counts steps, not new states, so it passes `Rest`. It hides no
  deadlock: it is enabled only when nothing is under way.
- **Two branches of the protocol were never evaluated.** In `HMoment`, "a request whose delta exists and
  is not the open one is dropped" (`superseded: dropped`, Wave 2C's counterexample 3) and "the ghost of
  a checkpoint whose delta is created a second time is kept" (`IF sset[c]`). Neither is reached with
  one fault at the final bounds. The runs with two faults of 3.4 evaluate the first (73,944 times with
  forks), with no error, so that rule is checked there. The second is never evaluated, even with two
  faults. By reading,
  the final rules make it unreachable: a checkpoint still opening never loses its delta, since creating it
  flushes the folder and neither the clean-up nor thinning touches an opening checkpoint. It is a guard
  of a draft.
- **The other branches never evaluated are the drafts' branches** (`DiscardGuard`, `MomentCopiesInFlight`,
  `AbandonTorn` set to `FALSE`), as expected.

Eight invariants that state the negation of a state the properties need were each checked alone at the
final bounds (`MaxW = 1`, `MaxFaults = 1`). TLC reached every one, so no property was checked only on
behaviors that never get there:

| State reached | Counterexample length |
|---|---|
| all three checkpoints taken at once | 13 |
| a restore that changed the disk, done | 18 |
| a fork of a checkpoint that laid a delta over its clone, made | 12 |
| a checkpoint in the middle gone while an older one is kept | 18 |
| a merge in which both deltas hold the same block | 17 |
| a merge that moves a block into the older delta | 18 |
| a checkpoint kept as a link | 8 |
| a restore done after a thinning | 18 |

### 3.4 A full volume later than Wave 2C's faults

Wave 2C's model has a full volume at the hook's copy and at a delta's creation, and only at the first
step of a merge, a restore's clone and a fork's clone. On APFS a write can fail with `ENOSPC` at any
point, and a rename or an unlink can too, since every metadata change is copied. Three faults were
added, from the same budget:

- `TNoSpaceLate`: while the merged file is written or flushed, or at its rename or the unlink (`built`,
  `synced`, `renamed`). The drop is abandoned and the checkpoint stays taken. At `renamed` the older
  delta already holds the merge.
- `RNoSpaceLate`: after the restore copied into the save's delta and wrote `disk.new`, or at their flush.
  The restore fails and `disk.new` is deleted; the save's delta keeps the copies, which hold its bytes.
- `KNoSpaceLate`: while the fork lays deltas over its clone, or at its flush. The fork fails and its
  disk is deleted.

None of them breaks an invariant or wedges an operation:

| Run | Bounds | States generated, distinct, depth | Time | Late faults fired (merge, restore, fork) |
|---|---|---|---|---|
| Liveness | final bounds; `Converges`, `EveryOpEnds`, `ThinSucceedsIfNoFault`; properties over 42,054,624 tableau states | 12,411,205, 3,504,552, 44 | 34 min | 15,224, 800, 27,201 |
| Two changes | `MaxW = 2`, no fork | 3,146,147, 680,735, 41 | 27 s | 7,782, 356, none |
| Two faults | `MaxFaults = 2`, no fork | 4,499,195, 915,802, 41 | 35 s | 26,605, 1,618, none |
| Two faults with forks | `MaxFaults = 2` | 151,944,966, 37,429,784, 48 | 10 min 32 s | 763,731, 34,316, 654,410 |

Every run checked every invariant with deadlock checking on, and found no error. Why none breaks:

- A merge abandoned at `renamed` leaves the older delta holding the merge, and the dropped checkpoint
  taken. Both read back as their moments: the merged file adds to the older delta only blocks the
  dropped delta held, and the older checkpoint read those from the dropped delta anyway. Doing the drop
  again later merges the same entries again.
- A merged file abandoned before its rename is never renamed in, and `GcTmp` removes it.
- A restore abandoned after its copies leaves them in the save's delta. They are the save's own bytes,
  since the computer did not run in between, and the computer flushes them before it starts (`StartFlushes`).
- In the runs with no fork, the `NoFork` constraint stops each behavior at its first fork; the
  liveness run and the last run have forks.

### 3.5 A fork of a fork

The model's fork is a disk, not a computer. A grandchild C3 is a clone of the fork C2's file, which
reads none of C1's deltas and so takes no pin. Its invariant is that C3, once recorded made, holds what
C2 was made to hold.

- **If C3 may start while C2 is still being made:** `GrandchildIsolation` fails in 9 states. C2's clone
  of the live disk is in the page cache only when the power goes, so C2's file reads as garbage; the
  engine restarts; C3 clones that file, flushes it and is recorded made. C2 is then deleted as never made,
  and C3 is a fork of nothing.
- **If C3 starts only from a fork recorded made:** no error. With one fault, no thinning and no
  restore (constraint `NoThinNoRestore`), every invariant and `GrandchildIsolation`: 4,891,793 states
  generated, 1,130,658 distinct, depth 34, in 55 s; the grandchild's steps fired 444,340 times. With no
  fault, `Converges`, `EveryOpEnds`, `ForkSucceedsIfNoFault` and `GrandchildSucceedsIfNoFault`: 897,090
  generated, 253,038 distinct, depth 44, in 3 min 3 s, the properties over 2,783,418 tableau states. The
  first try of this run stopped on an error of my module, not of the protocol: the fairness of the
  grandchild's steps left the other variables free. The numbers are from the run after the fix.

Thinning while a fork reads the chain is Wave 2C's `Pin`, already shown necessary (its row `Pin`, 20
states). One thing the model does not show: its `lock` holds one owner, so a second fork waits for the
first. If forks may run at once, the pin must count its readers, or the first fork to finish frees the
chain under the second.

### 3.6 What the model still leaves out

- A volume that stays full. Each `ENOSPC` above is one fault, after which space is back. Section 4's
  first challenge is about the case where it is not.
- Two forks, two restores, four checkpoints, byte ranges and the guest's filesystem, as Wave 2C says.
- A fork that runs: C2 takes no checkpoints and no writes here.

<details>
<summary><code>SiloCheckpointsAudit.tla</code>, the module of this section</summary>

```tla
------------------------ MODULE SiloCheckpointsAudit ------------------------
(* Wave 3G counter-audit of Wave 2C's SiloCheckpoints. Wave 2C's module is    *)
(* extended unchanged: every action of it is used verbatim. This module adds  *)
(*  - positive progress with no fault (Wave 2H's C4 pattern);                 *)
(*  - reachability witnesses (invariants expected to FAIL) for the states     *)
(*    each property needs, to show which bounds exercise them;                *)
(*  - a full volume later in a merge, a restore's apply and a fork's apply;   *)
(*  - a grandchild fork C3 of the fork C2 of this computer C1.                *)
EXTENDS SiloCheckpoints

CONSTANTS LateNoSpace,         \* TRUE adds the late full-volume faults below
          UseK2,               \* TRUE adds the grandchild fork
          GrandchildFromMade   \* the grandchild's source must be a fork recorded made

VARIABLES fk2, f2step, f2img, f2snap, f2dur
k2 == <<fk2, f2step, f2img, f2snap, f2dur>>
varsX == <<vars, k2>>

-----------------------------------------------------------------------------
(* A full volume later than Wave 2C's faults: while the merged file is      *)
(* written or flushed, or at the rename or unlink on a copy-on-write volume *)
(* (built, synced, renamed). The drop is abandoned; the checkpoint stays.   *)
TNoSpaceLate ==
  /\ eup /\ tst \in {"built", "synced", "renamed"}
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ cat' = [cat EXCEPT ![tj] = "taken"] /\ tst' = "idle" /\ tj' = 0
  /\ lock' = IF Pin THEN "free" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eup, nid, easked, gho, rst, frk, tmp, tx>>

(* A full volume while the restore copies into the save's delta and writes  *)
(* disk.new, or at their flush: the restore fails and disk.new is deleted.  *)
RNoSpaceLate ==
  /\ eup /\ rp \in {"applied", "synced"}
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ rs' = [rs EXCEPT !.st = "failed"] /\ rp' = "idle" /\ nbx' = FALSE
  /\ lock' = IF Pin THEN "free" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, nb, lgen, rimg, frk, thn>>

(* A full volume while the fork lays deltas over its clone, or at its flush. *)
KNoSpaceLate ==
  /\ eup /\ fstep \in {"applying", "applied", "synced"}
  /\ faults < MaxFaults /\ faults' = faults + 1
  /\ fk' = [fk EXCEPT !.st = "failed"] /\ fstep' = "idle" /\ fx' = FALSE
  /\ lock' = IF Pin THEN "free" ELSE lock
  /\ UNCHANGED <<gen, dsk, hlp, wn, eng, gho, rst, fimg, fdur, fsnap, fdone, fnext, flast, thn>>

-----------------------------------------------------------------------------
(* The grandchild: C3, a fork of C2's disk (C2 = the fork above). C2 is not *)
(* running in this model, so C3 is a clone of C2's file. It reads no delta  *)
(* of C1, so it takes no pin.                                               *)
K2Begin ==
  /\ eup /\ UseK2 /\ fk2 = "none" /\ fx
  /\ IF GrandchildFromMade THEN fk.st = "made" ELSE fk.st \in {"making", "made"}
  /\ fk2' = "making" /\ f2step' = "begun"
  /\ UNCHANGED <<f2img, f2snap, f2dur>>

K2Clone ==      \* clonefile of C2's disk
  /\ eup /\ f2step = "begun" /\ fx
  /\ f2img' = fimg /\ f2snap' = fsnap /\ f2dur' = FALSE /\ f2step' = "applied"
  /\ UNCHANGED fk2

K2Sync ==
  /\ eup /\ f2step = "applied"
  /\ f2dur' = TRUE /\ f2step' = "synced"
  /\ UNCHANGED <<fk2, f2img, f2snap>>

K2Made ==
  /\ eup /\ f2step = "synced"
  /\ fk2' = "made" /\ f2step' = "idle"
  /\ UNCHANGED <<f2img, f2snap, f2dur>>

K2Fail ==       \* its source is gone before the clone, or the clone finds the volume full
  /\ eup /\ f2step = "begun" /\ (~fx \/ faults < MaxFaults)
  /\ faults' = IF fx THEN faults + 1 ELSE faults
  /\ fk2' = "failed" /\ f2step' = "idle"
  /\ UNCHANGED <<f2img, f2snap, f2dur>>

K2Recover ==
  /\ eup /\ fk2 = "making" /\ f2step = "lost"
  /\ fk2' = "failed" /\ f2step' = "idle"
  /\ UNCHANGED <<f2img, f2snap, f2dur>>

-----------------------------------------------------------------------------
InitX == Init /\ fk2 = "none" /\ f2step = "idle" /\ f2img = [b \in Blocks |-> 0]
              /\ f2snap = [b \in Blocks |-> 0] /\ f2dur = FALSE

QuietX == Quiet /\ fk2 # "making" /\ f2step = "idle"
RestX == QuietX /\ UNCHANGED varsX

\* Wave 2C's Next, disjunct by disjunct, with the grandchild left alone; an engine crash
\* and a power cut also end the grandchild's progress and its unflushed disk.
NextX ==
  \/ (\E b \in Blocks, k \in {"w", "d"} : GReq(b, k)) /\ UNCHANGED k2
  \/ (GuestFlush \/ Start \/ Stop) /\ UNCHANGED k2
  \/ (\E w \in inf : HHook(w)) /\ UNCHANGED k2
  \/ (\E w \in inf : HDrop(w)) /\ UNCHANGED k2
  \/ (\E w \in inf : HFence(w)) /\ UNCHANGED k2
  \/ (\E w \in inf : HLand(w)) /\ UNCHANGED k2
  \/ (\E w \in inf : HNoSpace(w)) /\ UNCHANGED k2
  \/ (\E b \in Blocks : WbLive(b)) /\ UNCHANGED k2
  \/ (\E c \in Ck, b \in Blocks, p \in {"idx", "dat"} : WbEnt(c, b, p)) /\ UNCHANGED k2
  \/ MAsk /\ UNCHANGED k2
  \/ (\E c \in Ck : HMoment(c) \/ HMomentNoSpace(c)) /\ UNCHANGED k2
  \/ (HFlush \/ ERead) /\ UNCHANGED k2
  \/ (HCrash \/ HRestart \/ ERestart) /\ UNCHANGED k2
  \/ /\ ECrash
     /\ f2step' = Lost(f2step)
     /\ UNCHANGED <<fk2, f2img, f2snap, f2dur>>
  \/ /\ PowerCut
     /\ f2step' = Lost(f2step)
     /\ f2img' = IF f2dur THEN f2img ELSE [b \in Blocks |-> G]
     /\ UNCHANGED <<fk2, f2snap, f2dur>>
  \/ (\E k \in Ck : RBegin(k)) /\ UNCHANGED k2
  \/ (RSaveFailed \/ RClone \/ RNoSpace \/ RApply \/ RSync \/ RSwap \/ RDone \/ RRecover) /\ UNCHANGED k2
  \/ (\E k \in 0..MaxCk : KBegin(k)) /\ UNCHANGED k2
  \/ (KClone \/ KApply \/ KSync \/ KMade \/ KNoSpace \/ KRecover) /\ UNCHANGED k2
  \/ (\E j \in Ck : TBegin(j) \/ TRecover(j)) /\ UNCHANGED k2
  \/ (TBuild \/ TSync \/ TRename \/ TUnlink \/ TNoSpace) /\ UNCHANGED k2
  \/ (\E c \in Ck : GcDelta(c)) /\ UNCHANGED k2
  \/ GcTmp /\ UNCHANGED k2
  \/ LateNoSpace /\ TNoSpaceLate /\ UNCHANGED k2
  \/ LateNoSpace /\ RNoSpaceLate /\ UNCHANGED k2
  \/ LateNoSpace /\ KNoSpaceLate /\ UNCHANGED k2
  \/ (K2Begin \/ K2Clone \/ K2Sync \/ K2Made \/ K2Fail \/ K2Recover) /\ UNCHANGED vars
  \/ RestX

\* The grandchild's steps leave every other variable as it is, as in NextX.
FairnessX == Fairness /\ WF_varsX(K2Clone /\ UNCHANGED vars) /\ WF_varsX(K2Sync /\ UNCHANGED vars)
                      /\ WF_varsX(K2Made /\ UNCHANGED vars) /\ WF_varsX(K2Recover /\ UNCHANGED vars)
                      /\ WF_varsX(K2Fail /\ ~fx /\ UNCHANGED vars)

SpecX == InitX /\ [][NextX]_varsX /\ FairnessX

-----------------------------------------------------------------------------
TypeOKX == TypeOK /\ fk2 \in {"none", "making", "made", "failed"}
           /\ f2step \in {"idle", "begun", "applied", "synced", "lost"}
           /\ f2img \in [Blocks -> Vals] /\ f2snap \in [Blocks -> Vals] /\ f2dur \in BOOLEAN

\* The grandchild recorded made holds exactly the disk C2 was made to hold.
GrandchildIsolation == fk2 = "made" => f2img = f2snap

ConvergesX == <>[]QuietX

\* Wave 2H's C4 pattern: with no fault at all, each operation ends in success, not
\* merely ends.
CheckpointSucceedsIfNoFault ==
  [](faults = 0) => \A c \in Ck : (cat[c] = "opening") ~> (cat[c] = "taken")
RestoreSucceedsIfNoFault ==
  [](faults = 0) => ((rs.st = "begun") ~> (rs.st = "done"))
ForkSucceedsIfNoFault ==
  [](faults = 0) => ((fk.st = "making") ~> (fk.st = "made"))
ThinSucceedsIfNoFault ==
  [](faults = 0) => \A j \in Ck : (cat[j] = "dropping") ~> (cat[j] = "gone")
GrandchildSucceedsIfNoFault ==
  [](faults = 0) => ((fk2 = "making") ~> (fk2 = "made"))

-----------------------------------------------------------------------------
(* Reachability witnesses: each is the negation of a state a property needs. *)
(* TLC reporting it violated shows the state is reached under those bounds;  *)
(* a pass means the bounds never reach it, so the properties that need it    *)
(* were checked vacuously there.                                            *)
W_AllTaken      == ~(\A c \in Ck : cat[c] = "taken")
W_RestoreDone   == ~(rs.st = "done" /\ rimg # snap[rs.sv])     \* a restore that changed the disk
W_ForkOfCkpt    == ~(fk.st = "made" /\ fk.src # 0 /\ \E b \in Blocks : fdone[b])  \* a fork that laid a delta
W_ThinMiddle    == ~(\E j \in Ck : cat[j] = "gone" /\ \E o \in 1..(j - 1) : cat[o] \in {"taken", "link"})
\* A merge in which both deltas hold the same block, so "the older entry wins" is exercised.
W_MergeConflict == ~(tst = "built" /\ Older(tj) # {} /\
                     \E b \in Blocks : ent[Max(Older(tj))][b].v # NONE /\ ent[tj][b].v # NONE)
W_MergeMoves    == ~(tst = "built" /\ Older(tj) # {} /\
                     \E b \in Blocks : ent[Max(Older(tj))][b].v = NONE /\ ent[tj][b].v # NONE)
W_LinkKept      == ~(\E c \in Ck : cat[c] = "link")
W_RestoreAfterThin == ~(rs.st = "done" /\ \E j \in Ck : cat[j] = "gone")
W_Grandchild    == ~(fk2 = "made")

\* State constraints that keep a run on the part of the protocol its question is about.
NoFork == fk.st = "none" /\ fk2 = "none"
NoThinNoRestore == tst = "idle" /\ (\A c \in Ck : cat[c] # "dropping") /\ rs.st = "none"
=============================================================================
```

</details>

The configurations are Wave 2C's, with `SPECIFICATION SpecX`, `INVARIANT TypeOKX` in place of `TypeOK`,
`GrandchildIsolation` added to the invariants, and these lines changed:

| Run | Changed |
|---|---|
| 3.1 | Wave 2C's module and configuration, no `PROPERTIES` |
| 3.2 | `MaxFaults = 0`; `PROPERTIES ConvergesX EveryOpEnds` and the four of 3.2; the planted runs in a copy of Wave 2C's module with `HMoment` replaced |
| 3.3 witnesses | each `W_` invariant alone, no `PROPERTIES` |
| 3.4 | `LateNoSpace = TRUE`; the liveness run with `PROPERTIES ConvergesX EveryOpEnds ThinSucceedsIfNoFault`; the others with no `PROPERTIES`, `MaxW = 2` or `MaxFaults = 2`, and `CONSTRAINT NoFork` where the table says "no fork" |
| 3.5 | `UseK2 = TRUE`. `GrandchildFromMade = FALSE`, no `PROPERTIES`; or `TRUE` with `CONSTRAINT NoThinNoRestore` and no `PROPERTIES`; or `TRUE` with `MaxFaults = 0` and `PROPERTIES ConvergesX EveryOpEnds ForkSucceedsIfNoFault GrandchildSucceedsIfNoFault` |

Every run but 3.1 passes `--allow-dead-actions`: the switches turned off leave their actions nothing to
do, and so do the faults when `MaxFaults = 0`.

## 4. Plan challenges

- **`file-changes-from-outside` promises "each checksum-verified jbd2 commit", and many guests'
  journals have no checksum.** mke2fs turns on `metadata_csum`, and with it jbd2 checksums, by default
  only since e2fsprogs 1.43 (2016). A filesystem made before that, or made or tuned with
  `^metadata_csum`, has a journal with none, and root inside can turn them off. On such a journal the 29
  November parser reads every transaction that logs a block wrong and returns "missing" (O10, shown on a
  journal debugfs wrote). `Shadow::load` then stops replaying without a word; the tap, by its code, waits
  for blocks it already has. No gap is written. The patch reads such journals. The plan should say what
  it wants. I would write: "A journal without checksums is read the same way; its facts say that no
  checksum was checked." The other answer is a gap and checkpoint comparisons for such a computer, which
  takes commit grain away from it.
- **`thinning-checkpoints` and `low-disk`: removing a checkpoint in the middle needs free space, so it
  fails when the disk is full.** Wave 2C's S7 drops checkpoint j by writing a merged file of j's delta
  and the older one's, then renaming it in. Until the rename, both exist: the merge needs free space up to
  the size of both deltas. Under #365's model of agents rewriting 2 GiB an hour, two hourly deltas need up
  to 4 GiB. `low-disk`'s late preset pauses the computers at 2 GB free, and asks you to remove
  checkpoints. `thinning-checkpoints` removes the oldest first, but never the save before a restore. One
  case: a restore at 09:00 keeps its save; the older checkpoints go one by one; at 15:00 the disk is at 2
  GB and the save is the oldest. Every checkpoint left is in the middle, and each removal fails with
  `ENOSPC` (section 3.4 shows it fails cleanly). Nothing can be freed until you set the save aside. A drop
  that needs no space exists. The dropped delta stays in the chain as a link, as Wave 2C's catalog already
  allows. The blocks of it that an older delta of the chain also holds are dead: no kept checkpoint reads
  them. They are punched out with `F_PUNCHHOLE`, which APFS does at 4 KiB alignment. It frees exactly
  "the space that only it held", writes no new data and renames nothing, and can be done again after a
  crash. `clonefile` does not help a merge: it clones whole files only. I would put the punched drop in
  place of S7's merge, after a TLA+ trial of its own.

## 5. What was verified and what was not

**Run on polarzero's Mac, 1 December 2026**, in `/tmp/silo-wave3g/`, deleted afterwards:

- Every test of section 2 against the original and the patched files, debug and release; the patched
  suites five times in a row.
- The four fuzz runs of section 2, and `poc/run.sh 500000` from this repository's files, in 103 s. It
  printed the test counts of section 2's table for both builds of both suites, and for the fuzzer:
  2,550,000 inputs on the patched files in release and 2,550,000 in debug, with 0 panics, 0 cap hits and
  0 broken outputs; 25,500 on the original files in each build, with 80 panics at 3 sites in release, 161
  at 8 sites in debug, 255 cap hits in release and 243 in debug. It ended with `PASS` and status 0.
- The TLC runs of section 3.
- The seeds were made on the Linux test machine (Ubuntu, e2fsprogs 1.47.2) and their files deleted
  there.

**Not done:**

- Nothing ran in a virtual machine and no power was cut. The shim's power cut is a model of one, with
  the barrier assumption of Wave 2C's model. Whether `F_BARRIERFSYNC` orders writes to another file of the
  volume is still unmeasured (Wave 2C's test C3), and so is the cost of two barriers per hook call that
  copied.
- `main.rs` is not patched. Answering a repeated `ckpt` as before, dropping a request older than the open
  delta (S3), the flush of `disk.raw` after the moment (S2), and copying the block of the change in
  flight at the moment (S6) are its part. So is rebuilding the copied-blocks bitmap from the index after
  a restart (S5); the patched index makes that possible.
- `shadow.rs`'s `apply`, `attribute` and `reconcile` and `proc.rs` were not fuzzed: they need a live
  stream of transactions. `paths` and `export` still build every path in full, so a chain of nested
  directories costs memory quadratic in its depth (Wave 2C's note); the extent budget bounds the number of
  directories by the filesystem's size, not their depth.
- The journal's checksums still do not stand against root inside, as Wave 2C says: the seed is the
  superblock's UUID. They catch torn blocks.
- A journal without checksums was read as debugfs writes it, not as a running kernel writes it.
- The export is compared with the 25 November reader, `2026-11-25-write-log/reader/ckptread.py`, whose
  `show` (line 766, `decode('utf-8', 'backslashreplace')`) has the same two faults as `facts.rs`'s: a
  newline in a name makes a line, and the byte `0xFF` prints as the four characters `\xff` do. The two
  must print alike, so it needs the same change; it is not made here, since a dated report is not
  edited.
- The thinning without a merge of section 4 is a proposal. No model checked it.
