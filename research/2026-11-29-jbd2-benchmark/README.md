# The live jbd2 tap against compare-only marks, measured on this Mac

An agent's work, 29 November 2026, for polarzero. `file-changes-from-outside`, taken today, says
how Silo gets a computer's file changes from the writes that reach its disk, and asks for one trial
before it ships: on Apple Silicon, recording off against compare-only temporary disk marks against
the live jbd2 commit tap, over interleaved runs of a build, Git, `npm ci`, a Docker build and
50,000 small files, against the 5% of `record-overhead-limit`. This folder builds both observers,
boots Ubuntu 26.04 on libkrun with each of them on this Mac, and measures them. It changes no
verdict and writes nothing in `plan/`.

## The answer

**Ship the live jbd2 tap in the first build (MVP), not compare-only marks first.** On this Mac it
met the 5% target with room to spare, it stayed exact, and it never lost the stream in the
benchmark. The marks did better on one measure only: their hook costs less per write (72 to 90 ns
against 119 to 486 ns; 8 ms against 20 ms a boot), since they copy nothing on the block thread.

- **Speed.** Paired by round, the tap changed the wall time of the five workloads by −0.5% to
  +0.1% each, and by −0.0% for the five together (95% interval −1.6% to +0.7%). Recording off and
  the tap cannot be told apart at this load. The highest upper bound of any interval is +4.6%, on
  the 0.67 s burst of 50,000 files.
- **Cost on the host.** The tap's thread used 2.5 s of CPU per boot of about four minutes (about
  1% of one core), and its hook 20 ms in all on libkrun's block thread. It copied the journal's
  378 MiB and read nothing back. The marks used 4.1 s and read 341 MiB back from the disk.
- **Exact.** At every checkpoint, the tap's copy of the filesystem matched an independent reader's
  walk of the disk, path for path, and its facts folded onto the last walk gave the next one with
  zero differences, renames by inode and generation included.
- **Never lost.** 0 gaps and 0 ring drops in 8 boots (the ring peaked at 5,384 of its 16,384
  slots). The marks lost the stream 5 times, in 4 of 8 boots: four times the 64 MiB journal
  wrapped faster than a 5-second mark during the 50,000-file burst, once their own copy of the
  metadata failed. Each time they rebuilt it from a full view of the disk.
- **Delay.** A create, delete or rename reaches the record 2.5 to 6.4 s after it happens with
  the tap, 5.8 s at the median (jbd2's 5 s timer, rounded up to the next second), and 10 to 30 ms after an `fsync` or
  a `sync`. The marks add up to a mark's 5 s on top: 6 to 11 s, and 0.3 to 5 s after an `fsync`.

Three things the plan should hear, below with their numbers: the record is large unless more
trees are folded (about 1.1 million lines and 199 MB a boot here, before compression); "written
where no file is" needs a second test or it fires on ordinary temporary files; and a write in
place reaches the record only when the guest writes it back, 30 s later by default.

## What ran

Everything below ran on polarzero's Mac: an M4 Max (12 performance and 4 efficiency cores, 64 GB),
macOS 26.5. Other agents' work kept the Mac's load average between about 3 and 11 during the
runs; each run records it.

- **The computer.** Ubuntu 26.04's arm64 cloud image with its own kernel (7.0.0-43-generic) and
  initrd, 8 virtual processors and 8 GiB, booted by `silo-observe` on libkrun's `main` of
  23 November 2026 (715c1c98) with three patches, on Apple's Hypervisor framework. SSH reaches it
  over vsock. Its root disk is a 24 GiB raw file on APFS, an ext4 filesystem with a 64 MiB jbd2
  journal (checksums v3, no fast commits), mounted `discard,commit=5`. Ubuntu's image ships
  `commit=30`; the trial sets the kernel's default of 5, which the decision's delays assume.
  A fresh APFS clone of one prepared disk starts every boot.
- **The arms.** `off` is libkrun's block device with no hook at all. `marks` and `tap` are the
  two observers, in `observer/`:
  - **Compare-only marks** keep a bitmap of the 4 KiB blocks written. Every 5 seconds a mark
    swaps the bitmap, keeps the journal's blocks as they are by copy-before-write while it reads
    them, reads the journal's new transactions back from the disk, checks every jbd2 checksum,
    applies them to the host's copy of the filesystem's metadata, and names the owner of each
    block written. Then the view is dropped: no checkpoint is kept. When the journal has moved
    past what it can read, it writes a gap and rebuilds its copy from a full copy-before-write
    view of the disk, without pausing the computer.
  - **The jbd2 tap** keeps the same bitmap and a queue of the ranges written. libkrun hands it
    the bytes of every write to the journal's 64 MiB, which it copies into a ring of 16,384
    4 KiB slots. A thread applies each transaction when its commit block arrives, after checking
    every checksum, and writes the file facts of that commit.
  - Both write the same facts, one JSON line each, keyed by inode and generation:
    `create`, `delete`, `rename`, `link`, `unlink`, `change` (size, mode, owner, time, blocks),
    `write` (blocks of a file written in place), `unowned` (blocks written that no file, metadata
    or journal owns) and `gap`. Two real lines, from commits 11824 and 11825 of the tap:
    `{"t":1795978667520470000,"c":11824,"op":"create","ino":787901,"gen":2601831507,"kind":"file","size":7,"mode":"664","path":"/home/silo/eq/a/f9"}`
    and
    `{"t":1795978667649094000,"c":11825,"op":"rename","ino":787894,"gen":587066806,"kind":"file","from":"/home/silo/eq/a/f2","path":"/home/silo/eq/b/f2-moved"}`.
    The marks write the mark's number as `m` beside the commit's `c`.
- **The host's copy of the metadata** (the shadow) is built when the computer starts, from the
  disk at rest: 232,361 inodes, 23,145 directories and 42,059 blocks in 0.2 to 0.9 s. Its
  listing of every path equals `ckptread.py walk` (the write log's reader, written separately in
  Python) line for line.
- **The workloads**, in `scripts/guest-bench.sh`, each timed inside the computer and ending with
  `sync`, so the disk work is inside the time:
  - `build`: Git 2.47 with `make -j8` (GCC 15 needs `-std=gnu17` for it), about 7.8 s;
  - `checkout`: four switches between v2.0.0 and v2.47.0 of a Git worktree, about 0.9 s;
  - `npmci`: `npm ci --offline` of 618 packages, 62,555 files and 465 MB, about 5.9 s;
  - `docker`: `docker build --no-cache` of a 3,865-file context over `alpine:3.20`, about 3.7 s;
  - `smallfiles`: 8 jobs create 50,000 files of 1 to 3 KiB, `sync`, `rm -rf`, `sync`, about
    0.67 s.

## Speed: wall time against recording off

`scripts/bench.sh 8 3`: 8 rounds; in each round one fresh boot per arm, in an order that rotates
every round, and in each boot the five workloads 3 times. 24 runs per workload and arm. The Mac's
load average at the start of a run: median 7.8, from 5.5 to 11.3. `scripts/analyze.py` prints
everything below from `raw/bench/runs.jsonl` (in `raw/bench/analysis.txt`).

Wall time in seconds over all 24 runs. p99 of 24 runs is the slowest run.

| Workload | off: median, p95, max | marks: median, p95, max | tap: median, p95, max |
|---|---|---|---|
| build (Git, `make -j8`) | 7.801, 8.815, 9.180 | 7.700, 8.712, 10.935 | 7.731, 8.584, 8.676 |
| checkout (4 switches) | 0.921, 1.087, 1.104 | 0.911, 1.089, 1.101 | 0.909, 1.059, 1.081 |
| `npm ci` | 5.944, 6.546, 6.742 | 5.925, 6.511, 6.514 | 5.883, 6.494, 6.503 |
| Docker build | 3.743, 4.086, 4.165 | 3.754, 4.087, 4.113 | 3.748, 4.045, 4.162 |
| 50,000 small files | 0.665, 0.731, 0.752 | 0.675, 0.741, 0.751 | 0.670, 0.722, 0.756 |

The overhead against `off`. The boots of one round ran within about ten minutes of each other, so
the pairing by round removes most of the Mac's changing load: per round, the median of the arm's
runs over the median of `off`'s; then the median of the 8 ratios, and a 95% interval from
resampling the rounds. Unpaired (all 24 runs against all 24), every interval spans about
−8% to +8% at this load, and every median lies between −1.3% and +1.4%.

| Workload | marks | tap |
|---|---|---|
| build | −1.0% [−1.6%, +0.1%] | −0.5% [−1.6%, +0.2%] |
| checkout | −1.1% [−3.6%, +3.1%] | −0.7% [−1.9%, +1.6%] |
| `npm ci` | +1.0% [−0.7%, +1.4%] | +0.1% [−0.6%, +1.4%] |
| Docker build | −0.4% [−1.0%, +1.6%] | −0.5% [−1.6%, +1.3%] |
| 50,000 small files | +0.2% [−2.0%, +4.4%] | −0.1% [−1.5%, +4.6%] |
| the five, summed per run | −0.6% [−1.7%, +0.6%] | −0.0% [−1.6%, +0.7%] |

## Cost on the host

CPU of the whole `silo-observe` process (the computer's 8 processors, libkrun and the observer),
median over the 24 runs, in seconds; and per boot (boot, then 3 × the five workloads):

| | off | marks | tap |
|---|---|---|---|
| build | 53.57 | 53.22 | 52.70 |
| checkout | 0.95 | 0.95 | 0.97 |
| `npm ci` | 14.18 | 14.62 (+0.44) | 14.49 (+0.31) |
| Docker build | 5.75 | 5.81 | 5.78 |
| 50,000 small files | 1.32 | 1.38 | 1.58 (+0.26) |
| a whole boot | 237.1 | 245.9 | 234.2 |
| the observer's thread, per boot | | 4.13 s (2.62 to 5.65) | 2.53 s (2.45 to 2.61) |
| the hook on the block thread, per boot | | 8 ms | 20 ms |
| journal copied by the hook, per boot | | | 378 MiB |
| journal read back from the disk, per boot | | 341 MiB (median) | 0 |
| journal blocks kept by copy-before-write, per boot | | 0 to 3,703 | |
| gaps, rebuilds over 8 boots | | 5, 4 | 0, 0 |

- The tap's thread works when commits come: 453 ms during an `npm ci` (about 8% of one core over
  its 5.9 s), 305 ms during the 50,000 files, 69 ms during the Docker build, 12 ms during the
  build. It runs beside the computer's processors, and the wall times above do not move.
- The marks do their work every 5 s whatever happens, and a run's work lands in the next run's
  numbers; per boot is the fair comparison. Their extra second and a half is the rebuilds (2.6 s
  in a boot with none, 4.6 to 5.7 s in boots with them) and the reading back.
- The marks' gaps: four times a journal block failed its checksum because a newer transaction
  had already overwritten it (the journal wrapped within one 5 s mark, each time in the 50,000-file
  burst), and once the marks' own copy of the metadata met an extent block it did not hold right
  (`extent-magic`, round 6; not traced). A rebuild read the whole metadata from a full view in 0.66
  to 0.77 s and wrote about 51,500 reconcile facts, the burst seen as one comparison.

## The hook, per 4 KiB write

`silo-observe hookbench` calls the observers' own hook code, 200,000 times a case, on this Mac
(`raw/hookbench-2.txt`). The median is of batch means (mach time ticks every 41.7 ns); p99 and
max are per call.

| Case | median | p99 | max |
|---|---|---|---|
| libkrun's own copy of a write's bytes, when the hook asks for them (4 KiB) | 66 ns | 84 ns | 9 µs |
| tap, a data write: bitmap and the queue of ranges | 46 ns | 84 ns | 17 µs |
| tap, a journal write: the same, and the 4 KiB copied into the ring | 152 ns | 291 ns | 15 µs |
| marks, a write with no view open: bitmap under the marks' lock | 44 ns | 84 ns | 9 µs |
| marks, a journal block written during a view: copied first | 683 ns | 1.25 µs | 0.48 ms |
| copy-before-write, the first write to a block of a full view | 809 ns | 1.33 µs | 12.3 ms |

In the benchmark computers, the tap's hook took 119 to 486 ns per call on average (more where the
journal's share of writes is higher: the 50,000 files), the marks' 72 to 90 ns. The write log's
Linux numbers of 25 November were 34 to 40 ns for the bitmap and 1.6 to 1.8 µs to copy a block,
with a second write to a delta file that these do not do.

## What is exact, checked against the disk

`scripts/equiv.sh` runs each arm through four checkpoints: after boot, after the five workloads,
after `guest-ops.sh files`, after `guest-ops.sh raw`. At a checkpoint the guest runs `sync`, the
computer pauses, the observer processes all it has seen, its shadow's listing is written, and the
disk is cloned. Two checks follow:

- the shadow's listing against `ckptread.py walk` of the clone, which replays the journal itself;
- the fold: the facts written since the last checkpoint, applied to the last checkpoint's walk,
  must give this checkpoint's walk exactly. A transaction's facts apply together; a directory
  renamed carries its subtree (`scripts/foldcheck.py`).

| Checkpoint | Paths | Tap: listing, fold | Marks: listing, fold |
|---|---|---|---|
| after boot | 232,633 | 0 differences | 0 differences |
| after the five workloads (about 383,000 facts in about 100 commits) | 232,634 | 0, 0 | 0, 0 |
| after `guest-ops.sh files` (76 facts) | 232,694 | 0, 0 | 0, 0 |
| after `guest-ops.sh raw` | 232,697 | 0, 0 | 0, 0 |

The cases of `guest-ops.sh files`, checked fact by fact by `scripts/expect.py`; all pass on the tap:

- a rename in place, one across directories, one over an existing file (and that file's delete),
  a directory renamed with its subtree (one fact, not one per file), and two files swapped within
  one commit: each a `rename` with the same inode and generation as the file's `create`;
- a hard link, a symbolic link, a `chmod`, a truncate, a delete;
- a file overwritten in place with the same size and blocks, its modification time put back with
  `os.utime`: a `write` fact, and no `change`;
- a file deleted and a new one made under the same name: a `delete` and a `create` with two
  identities;
- a directory made and removed before the next commit: never seen, as the decision says.

`guest-ops.sh raw` writes as root with `dd` past the filesystem: 4 KiB of random bytes to a free
block, and 4 KiB to a block of a 64 MiB file. The tap gives one `unowned` fact naming exactly that
free block, and a `write` to the file with no `change`. On the marks arm the same raw writes are
seen, but the mark also named 2 more blocks unowned.

These checks found bugs in the observers, each fixed before the numbers here:

- extent-tree blocks not kept when the copy is built;
- a name whose inode number went to a new file within one commit: the directory entry does not
  change, only the inode's generation, so a reader that compares directory entries alone misses
  the delete and the create (Git's checkout and containerd do this all the time);
- a directory whose inode number went to a file within one commit;
- open files with no name left: ext4 keeps their blocks until the last close, so they still own
  them;
- on a clean mount, Linux 7.0's jbd2 restarts the log at the superblock's `s_head` with
  sequence `s_sequence + 1`, not `s_sequence`; the marks waited for a transaction that never came;
- the orphan file's inode is at byte 0x280 of the superblock, not 0x290 (fixed after the
  benchmark; it only added a `write` of `<orphan 12>` now and then);
- a forged commit block stopped the tap (below, "Root writes into the journal's area"; fixed after
  the benchmark, which this does not touch: the hook is the same).

The last runs, with every fix: the tap's equivalence check above (`raw/equiv-tap/`) and the
hostile cases. The benchmark and the latency trial ran before the last two fixes.

### Blocks no file owns

A block written where no committed state ever put a file is not always a raw write. A file can be
given blocks, written back and freed again within one transaction (temporary files of `dockerd`,
`containerd` and `npm` around a `sync` do this): no commit ever shows it owned. Such a transaction
logs that block group's allocation bitmap, and a raw write by root does not. The observers call a
block `unowned` only when no transaction of the last two rounds logged its group's bitmap, and
count the others as `transient`, without a fact. Open files whose last name is gone keep their
blocks, as ext4 does.

- Tap, the five workloads: 276 blocks transient, 0 unowned. One block was unowned during boot,
  before the first checkpoint (block 1,605,604; not explained).
- Marks, the same: 49 transient; and 6,834 blocks of one 27 MB run unowned in the `files`
  phase, which the tap, on the same scenario, attributes. This was not traced further.
- In the benchmark's 8 tap boots: 828 to 833 transient blocks a boot; one unowned block during
  boot in 7 of them (block 1,605,604 or 1,603,403), and one during a Docker build in one of the
  120 workload runs (round 7).

## Delay from an operation to its fact

`scripts/latency.py`: the guest does one operation and prints its clock just before; the host
waits for the fact naming it. Each of the first five cases 10 times, after a random pause of 0 to
5 s. `raw/latency/`.

| Case | tap: median (min to max) | marks: median (min to max) |
|---|---|---|
| create | 5.76 s (5.29 to 6.16) | 8.89 s (6.46 to 10.64) |
| delete | 5.76 s (2.48 to 6.35) | 8.98 s (7.76 to 11.02) |
| rename | 5.93 s (5.35 to 6.45) | 8.23 s (6.06 to 10.99) |
| create, then `fsync` | 0.012 s (0.011 to 0.015) | 3.06 s (0.28 to 5.00) |
| `git commit` (the branch's ref) | 5.38 s (1.09 to 6.37) | 8.07 s (5.44 to 9.90) |
| overwrite in place, no sync (3 times) | mtime 5.50 s; the write 35.2 s | mtime 6.13 s; the write 33.8 s |
| overwrite in place, then `sync` (3 times) | 0.010 s | 2.07 s |
| `mmap` write, no `msync` (once) | mtime 6.19 s; the write 31.2 s | mtime 7.95 s; the write 33.0 s |
| `mmap` write, then `msync` (once) | 3.53 s | 2.38 s |

- jbd2 commits 5 s after a transaction starts, rounded up to the next whole second, so an
  operation on an idle filesystem shows 5 to 6.4 s later; one that joins a transaction already
  open shows sooner (the delete at 2.48 s).
- `git commit` does not `fsync` its ref by default, so it waits for the timer like a rename.
- A write in place changes no metadata but the time. The time reaches the record with the next
  commit; the bytes reach the disk when the guest writes its dirty pages back, after 30 s by
  default (`dirty_expire_centisecs`), and the `write` fact comes then.
- After `msync`, the tap has seen the block but names its owner at the next commit, 3.5 s later
  here. Naming it at once is a small change; not done.

## When the guest or the load works against them

`scripts/hostile.sh` (`raw/hostile/`). Each case ends on a checkpoint compared with
`ckptread.py` and a fold of the facts since the case began.

- **`mount -o remount,commit=3600`, then 200 files of 8 KiB** (tap, then marks). The creates
  still reached the record within 10 s: they joined a transaction opened before the remount,
  whose 5 s timer was already set. Their data, given blocks at writeback 30 s later, went into a
  new transaction that would wait an hour. Each arm wrote one clean `gap` within 45 s (the
  tap's at 36 s): `commits-stalled 400 blocks written, no commit for 30 s`. After a `sync` in the
  guest, the tap's 200 size changes reached the record within 0.04 s. The checkpoint after:
  listing exact, fold exact, both arms.
- **The tap's ring cut to 64 slots, then the 50,000 files and an `npm ci`.** The ring overflowed:
  20 `gap`s (`ring-full`), and the tap stopped writing facts. The checkpoint fallback (pause, read
  the disk, rebuild the copy, write the difference as facts) took 617 ms and wrote 131,761
  reconcile facts. The facts up to the gap and the reconcile facts folded to the checkpoint's walk
  exactly. After it, with the small ring and no burst, the cases of `guest-ops.sh files` were
  exact again: listing, fold, and 17 of 17 expectations.
- **The marks, three bursts in a row.** 2 gaps: a journal block already overwritten (checksum),
  then a directory block missing from the marks' own copy (`dir-block-unknown`). Each time they
  rebuilt from a full view (464 and 520 ms) without pausing the computer, and the listing at the
  checkpoint was exact. But the fold was not: 3,041 paths too many, files the marks named under
  directories they could not place (`<orphan 593113>/formatLong.cjs`) between the two gaps. The
  marks' stream is not exact across a rebuild; not traced further.
- **Root writes into the journal's area.** After `fsfreeze -f / && fsfreeze -u /` (which empties
  the journal), root wrote 4 KiB of random bytes at journal position 8000, and a forged commit
  block (sequence 0x7fffffff, random checksum) at 12000, then ran `guest-ops.sh files`. The first
  build of the tap followed the forged block's sequence, and then ignored every real commit: one
  `dd` stopped the stream until the next checkpoint. Fixed (a commit block moves the tap on only
  when its whole transaction's checksums hold; one far ahead of the expected sequence is not
  believed). Again with the fix: 1 commit block rejected, 0 gaps, listing exact, fold exact. The
  tap followed the journal through the `fsfreeze` flush.
- **What checksums cannot catch.** The jbd2 checksum seed is the journal's UUID, which root can
  read from its superblock. Root can therefore write a whole forged transaction with good
  checksums, and the tap would believe it. Only comparing a checkpoint with the stream catches
  that, as the decision has the retained checkpoints do.
- **`mmap`** is in the delays above: the write shows when its page is written back.

## Record volume

`scripts/volume.py` on the facts of 3 boots per arm (`raw/volume-run2-r1-3.txt`): the facts
between two runs' labels, as lines, bytes and zstd bytes; then with every fact under a
`node_modules` or `target` directory folded into one line per tree, commit and operation.
Medians of 9 runs. The marks' facts of a run can land in the next run's segment, so their
per-workload numbers are not given; per boot they wrote about 15% fewer lines than the tap.

| Workload, tap | lines | raw | zstd -19 | folded: lines | folded: zstd -19 |
|---|---|---|---|---|---|
| build | 3,298 | 0.50 MB | 46 KB | 3,298 | 46 KB |
| checkout | 3,848 | 0.58 MB | 61 KB | 3,848 | 61 KB |
| `npm ci` | 194,306 | 37.4 MB | 3.0 MB | 13 | 0.4 KB |
| Docker build | 27,636 | 5.8 MB | 379 KB | 27,636 | 379 KB |
| 50,000 small files | 150,376 | 22.0 MB | 1.7 MB | 150,376 | 1.7 MB |

- A boot of the benchmark wrote 1.14 million lines, 199 MB raw.
- A file that lives across commits costs three lines: its `create` (size 0), a `change` of size
  and blocks one commit later, when delayed allocation gives it blocks, and its `delete`. One
  third of the lines are those `change`s.
- Folding `node_modules` takes `npm ci` from 194,306 lines to 13. The Docker build's lines are
  layers under `/var/lib/containerd/…/snapshots/`, and the 50,000 files are under `~/sf`; no
  rule folds them.

## The hook to send to libkrun

`libkrun/0003` on top of the write log's `0001` (a fix any libkrun user needs) and `0002` (the
hook). Recommended as the API to upstream, with `0002` and `0003` sent as one commit:

```c
/* Before each write, write-zeroes and discard, on the block device's thread, with a range
 * already checked to lie inside the disk; its old bytes are still there.
 * kind: 0 write, 1 write-zeroes, 2 discard.
 * Returns 0: go on. 1: go on, and give me the bytes of this write once they land. Else: fail
 * the request with VIRTIO_BLK_S_IOERR, the disk unchanged. */
typedef int32_t (*krun_block_write_hook)(const void *user, uint32_t kind, uint64_t offset, uint64_t len);
/* After a write for which the hook returned 1 has landed, before the guest is told; same
 * thread; data valid only during the call. */
typedef void (*krun_block_written_hook)(const void *user, uint64_t offset, const uint8_t *data, uint64_t len);

KrunResult krun_block_device_set_write_hook(KrunBlockDevice, const void *hook, const void *user, KrunError *);
KrunResult krun_block_device_set_written_hook(KrunBlockDevice, const void *written, KrunError *);
```

In Rust: `trait BlockWriteHook { fn before_write(&self, kind: BlockChangeKind, offset: u64, len:
u64) -> io::Result<bool>; fn written(&self, offset: u64, data: &[u8]) {} }`, set with
`BlockDevice::set_write_observer(Arc<dyn BlockWriteHook>)`.

- **The hook decides, write by write, which bytes it wants.** libkrun keeps no table of ranges.
  Silo asks for the journal's 64 MiB; if the guest moves or resizes its journal, Silo changes its
  own table, and libkrun needs no new call.
- **libkrun copies only what is asked for.** Other writes keep the path with no copy. The copy
  costs 66 ns per 4 KiB (above); handing the guest's buffers themselves (`iovec`s) would save it,
  at the price of a harder contract. Not needed at these numbers.
- **The kind is needed.** Ubuntu mounts with `discard`: the guest discarded about 425 GB of free
  space over one session. Without the kind, a discard of free space looks like a write that no
  file owns.
- **What libkrun promises, and Silo depends on:** one worker thread changes the disk, one request
  at a time; `written` runs before the guest learns the write completed, so a commit block reaches
  the hook before the `fsync` that caused it returns; a failed write gives no bytes. 22 unit tests
  check these (19 of the block device, 3 of the C form), in debug and release, on this Mac. The
  C functions are exported (`nm` on the built `libkrun.dylib`), and the ffier JSON is regenerated.

## For the plan

Notes for the entries this bears on; nothing here is written in `plan/`.

- **`file-changes-from-outside`** (taken): the trial it asks for ran on Apple Silicon; the tap met
  the target, so by its own answer the tap ships directly. Two things for its notes: the cost of
  reading the journal is a thread at about 1% of a core and 150 to 490 ns per write on libkrun's
  block thread; compare-only marks every 5 s with a 64 MiB journal lose the stream under a burst of
  50,000 files (4 boots of 8), which a bigger journal or more frequent marks would need.
- **`file-changes-in-the-record`** (taken): a short-lived file costs three lines at commit grain
  (create, the size its blocks gave it one commit later, delete). About 1.1 million lines a boot
  here; folding `node_modules` takes `npm ci` from 194,306 lines to 13.
- **`record-overhead-limit`, `record-speed-cost`**: for a Linux computer on a Mac, the tap's
  overhead on a Git build, a checkout, `npm ci`, a Docker build and 50,000 files is within −0.5%
  to +0.1% each, with 95% upper bounds of 0.2% to 4.6%. Not measured: a macOS computer, and a
  parallel test suite.
- **`libkrun-patches`, `engine-patch-review`**: `libkrun/0003`, with the API above.
- **`purge-of-rebuildable-files`, `record-size-limit`**: the same idea of a rebuildable tree
  decides what folding can shrink; container layers under `/var/lib/containerd` were 27,636 lines
  a Docker build and no rule folds them.

What I would change, for polarzero to weigh:

- **"Blocks written that belong to no file, metadata or journal are shown"** (in
  `file-changes-from-outside`'s answer). As written, it fires on ordinary temporary files: 276 to
  828 blocks a boot here, from `dockerd`, `containerd` and `npm`, which allocate, write back and
  free within one transaction. Shown should mean: no transaction around the write logged that block
  group's allocation bitmap. With that test, the five workloads gave 0 such blocks after boot, and
  root's raw write was the only one named.
- **Silo's Linux image should mount with `commit=5`.** Ubuntu's cloud image ships `commit=30`,
  which makes every delay above up to six times longer.
- **A write in place reaches the record when the guest writes its pages back**, 30 s by default;
  its new time shows within a commit. If the record should name it sooner, the guest's
  `dirty_expire_centisecs` is the setting; it costs the guest more writes.

## What was not run, and what to know

- **Not run:** the macOS computer side (`nx_xid` commits on APFS, an NBD disk) of the decision;
  this is Linux in a Mac's virtual machine only. No Linux host with KVM.
- The observers are Rust, not Silo's Zig. Their CPU figures are for this code; Zig would do the
  same reads and copies. The Zig write log's own benchmark (`2026-11-25-write-log/writelog`)
  calls Linux system calls directly and does not build on macOS.
- The Mac was shared with other agents' work: load averages of 4 to 9. The arms were
  interleaved round by round, so the load fell on all three alike; it widens the spread.
- The latency trial ran in parallel with the first rounds of an earlier benchmark run, on a
  4-processor computer; its delays are seconds, so a few milliseconds of contention do not change
  them.
- The guest's clock is put on the host's by the fastest of 15 SSH round trips (6 to 8 ms); the
  delays carry that error.
- `docker build` uses the legacy builder (Ubuntu's `docker.io` has no `buildx`).
- Two earlier benchmark runs lost the `off` arm's numbers to bugs of the harness (its stats reply,
  then the recorder reading it). Their marks and tap runs are kept in
  `raw/bench-unpaired-rounds-1-4/` and `raw/bench-run2-off-not-recorded/`, and not used. The
  record volume comes from the second one's facts (rounds 1 to 3), which the bug did not touch.
- The marks arm's remaining faults (the unowned blocks of the `files` phase, the paths it wrote
  around a rebuild) were not traced. The tap is what this report recommends; the marks were
  built to be compared with it, not to ship.
- The commits carry an agent's `Signed-off-by`; libkrun's DCO needs the person who sends them.

## The folders

| Path | Holds |
|---|---|
| `libkrun/0003-…patch` | The hook change, on top of `2026-11-25-write-log/libkrun/0001` and `0002` |
| `observer/` | `silo-observe`: the launcher (libkrun's Rust API), both observers, the ext4 and jbd2 readers, the shadow, the facts, the hook microbenchmark |
| `scripts/` | `fetch-image.sh` and `linux-section.py` (the image), `vm.sh` (one computer), `guest-prep.sh` (the base disk), `guest-bench.sh` (the workloads), `guest-ops.sh`, `checkpoint.sh`, `equiv.sh`, `foldcheck.py`, `expect.py` (exactness), `bench.sh`, `record.py`, `analyze.py`, `volume.py` (speed and volume), `latency.sh`, `latency.py`, `hostile.sh`, `hypervisor.entitlements` |
| `raw/` | What the runs printed: `bench/` (`runs.jsonl`, one line a workload run; `boots.jsonl`; `analysis.txt`), `equiv-tap/` and `equiv-marks/` (logs, stats, the facts compressed, the diffs), `latency/`, `hostile/`, `volume-run2-r1-3.txt`, `hookbench-1.txt` (the drain thread spinning, superseded) and `hookbench-2.txt`, and the two benchmark runs not used |

## Run it

On a Mac with Rust, Go (for gvproxy, needed once for the guest's packages) and the Command Line
Tools, from this folder, with `B` a short folder for the images (Unix socket paths must stay under
104 bytes):

```
git clone https://github.com/libkrun/libkrun $B/libkrun && cd $B/libkrun && git checkout 715c1c98
git am ../../2026-11-25-write-log/libkrun/*.patch libkrun/0003-*.patch
ln -s $B/libkrun observer/libkrun-src
(cd observer && cargo build --release) && codesign -s - --entitlements scripts/hypervisor.entitlements -f observer/target/release/silo-observe
scripts/fetch-image.sh $B/img                    # Ubuntu 26.04 arm64, checked against its SHA256SUMS
# then the base disk: scripts/vm.sh's vm_seed, vm_net, vm_boot base off, guest-prep.sh over vm_ssh
scripts/equiv.sh tap raw/equiv-tap; scripts/bench.sh 8 3 raw/bench; scripts/latency.sh raw/latency 10
scripts/hostile.sh raw/hostile; observer/target/release/silo-observe hookbench $B/hb
```
