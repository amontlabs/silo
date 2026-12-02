# File changes, seen from outside

## The choice

An agent's part, 29 November 2026 (updating the earlier 22 November choice after a four-judge review).
An agent runs a build with 8 jobs in a computer, then unpacks 50,000 small files, and edits
`~/.gitconfig` mid-turn. Two trials on 21 November ruled out serving work folders from the host, and
the 29 November review showed that comparing disks only at retained checkpoints couples file-fact
freshness to checkpoint cadence unnecessarily.

The options:

- Stream committed disk transactions / compare-only marks from the block write hook, reconciled at
  checkpoints (recommended). Silo already hooks every `virtio-blk` write in `libkrun` and reads
  checksum-verified ext4 `jbd2` journals. Copying write payloads for journal extents only (~2 to 5%
  of disk writes) lets a host thread emit file facts within seconds of each commit (and immediately
  on `fsync`), keyed by `(inode, generation)` so renames are exact, with checkpoints kept purely for
  going back and checking the stream. It costs extending the write hook before upstreaming, handling
  record volume on rebuildable trees (`node_modules`, `target`), and a paired Apple Silicon
  benchmark comparing live `jbd2` tapping against compare-only temporary disk marks.
- Compare only at retained checkpoints. Simpler, but file facts lag minutes or a whole turn,
  forcing checkpoint cadence to serve two conflicting jobs and freezing checkpoint-pair boundaries
  into `old-records-stay-readable`.
- Watch every file operation live through a host-served folder (`virtio-fs`). Every create, unlink
  and rename pays a synchronous VM exit and host APFS call, even with tuned caches; builds ran 1.6
  to 2.1 times slower and 50,000 small files 12.6 to 192 times slower, Docker `overlay2` cannot use
  APFS `virtio-fs` as an upper layer, and root can work outside the served folder.

Recommended: stream committed disk transactions from the block write hook (benchmarking live `jbd2`
tapping directly against compare-only marks on Apple Silicon right away), keeping the record schema
keyed by disk marks or commit ids from the first record written.

## Four-judge review and polarzero's direction (29 November 2026)

An agent's part, 29 November 2026. Four independent architecture reviews (Fable, Opus, GPT 6.2 Astra
and Neon XHigh) evaluated `virtio-fs`, locked-down guest kernels, hypervisor VMI, alternative guest
filesystems, compare-only temporary disk marks and live `jbd2` journal tapping:

- Unanimous: keep file facts on the virtual block disk, drop `virtio-fs` for work folders, keep
  guest-kernel telemetry as a `report` (never a `fact`), and decouple file facts from retained
  checkpoints before the first record freezes the format (`old-records-stay-readable`).
- Exact renames hold at commit or mark grain via `(inode, generation)` rather than inode numbers
  alone. Blocks written outside any file, metadata or journal are flagged so books balance at block
  level too.
- polarzero chose to benchmark the live `jbd2` commit tap right away alongside compare-only marks so
  Silo can ship the stronger option directly if it passes the overhead bar, paired with the built-in
  Linux kernel report ring (`processes-from-inside-linux`) to cover in-memory and short-lived files
  as reports.

## Apple Silicon benchmark: live jbd2 tap vs. compare-only marks (29 November 2026)

An agent's part, 29 November 2026, from
[`research/2026-11-29-jbd2-benchmark/`](../../../research/2026-11-29-jbd2-benchmark/README.md).
Measured on polarzero's M4 Max (macOS 26.5, load average 5.5 to 11.3) in a real Ubuntu 26.04 arm64
VM (8 vCPUs, 8 GiB, ext4 with 64 MiB `jbd2` journal, mounted `discard,commit=5`) booted through
patched `libkrun` on Apple's Hypervisor framework, 8 interleaved rounds × 3 reps (24 runs per cell)
across Git build (`-j8`), Git checkout, `npm ci` (62k files), Docker build, and 50,000 small files.

- **Verdict: ship the live `jbd2` commit tap directly in MVP.**
  - **Wall-time overhead (paired by round):** tap −0.0% combined (95% CI [−1.6%, +0.7%]); highest
    upper bound on any workload +4.6% (the 0.67 s 50k-file burst), within the 5% target.
  - **Host cost and reliability:** tap observer used 2.53 s CPU per ~4 min boot (~1% of one core),
    copied 378 MiB of journal writes with 0 MiB read back from disk, and had **0 gaps and 0 ring
    drops** over 8 boots (peaking at 5,384 / 16,384 slots). Compare-only marks used 4.13 s CPU,
    read back 341 MiB, and hit 5 gaps in 4 boots.
  - **Hook cost per 4 KiB write:** 46 ns for data writes; 218 ns (152 ns + 66 ns copy) for journal
    writes.
  - **Delay (operation → fact):** 5.8 s median (range 2.5–6.4 s) for create/delete/rename at
    `commit=5`; 10–30 ms after `fsync`/`sync`; 31–35 s for buffered or `mmap` in-place overwrites
    (Linux's 30 s dirty writeback default).
  - **Exactness and hostile cases:** 0 differences at all 4 checkpoints vs. independent
    `ckptread.py` walk; all 17 edge cases passed (including exact renames by `(inode, generation)`
    and raw `dd` to a free block). `remount,commit=3600` raised a clean `commits-stalled` gap and
    recovered on `sync`; a forced 64-slot ring overflow rebuilt exact state in 617 ms.
- **Final `libkrun` hook API (to upstream with 0002):** `before_write(user, kind, off, len)`
  returning `0` (proceed), `1` (proceed and hand bytes to `written`) or error, plus
  `written(user, off, data, len)` on the same thread before replying to the guest. Passing `kind`
  (`write`, `write-zeroes`, `discard`) is required because Ubuntu with `discard` issued ~425 GB of
  free-space discards in one session.
- **Three operational findings for implementation:**
  1. **Mount with `commit=5` explicitly:** Ubuntu 26.04 defaults to `commit=30`, which stretches
     delays sixfold. Note that `git commit` does not `fsync` refs by default, so it rides the 5 s
     commit timer.
  2. **Refine the unowned-block check:** Only flag a block when no nearby transaction logged that
     block group's allocation bitmap; without that filter, normal temp files (`dockerd`,
     `containerd`, `npm`) caused 276–828 false flags per boot, and with it false flags dropped to 0
     while root's raw `dd` was still caught.
  3. **Fold container layers alongside rebuildable trees:** `npm ci` dropped from 194k lines (37 MB
     raw, 3.0 MB zstd) to 13 lines when folding `node_modules`; Docker builds emitted 27.6k lines
     under `/var/lib/containerd` that should be folded the same way.
- **Bugs caught during the trial:** forged commit blocks must not advance `expected_seq` unless
  every checksum in the transaction verifies; a forged valid transaction using the journal seed is
  caught at retained checkpoints; inode-number reuse under the same name requires generation
  comparison; Linux 7.0 clean mounts restart at `s_head` with `s_sequence + 1`.
- **Implementation notes from report matching (30 November 2026):** (1) Emit in-place data-block
  `write` facts immediately at `fsync`/`msync`/mark rather than waiting for the next metadata
  commit, so synced-write mismatch checks in `matching-reports-to-facts` have a tight check point;
  (2) emit a `mark` line per committed transaction (plus pause, checkpoint and fixed interval).

## The earlier choice (22 November 2026)

An agent's part, 22 November 2026. An agent runs a build with 8 jobs in a computer, then unpacks
50,000 small files. Two trials on 21 November measured both ways of seeing those changes from
outside.

The options:

- Compare at each checkpoint (recommended). Nothing is slowed. The record learns of file changes at
  each checkpoint, not as they happen, and a file created and deleted between two checkpoints never
  appears. It costs the live view of files, and 3 to 22 seconds of comparing per checkpoint for
  200,000 files in the trials.
- Watch every file operation live. Every create and delete is seen as it happens, and none is lost.
  It costs a build 1.6 to 2.1 times slower, and the 50,000 files 12.6 to 192 times slower in the
  trials.

Recommended: compare at each checkpoint. A computer that builds twice as slowly will not be used.
Neither way has been measured on a macOS computer, which main is, so this is a lean until then.

## Notes

To find out, on Linux and on macOS computers. It is the main research question for the record.
What each route costs is part of it.

Two routes:

- **The engine serves the work folders itself.** Every file operation passes through it, live.
  The cost is speed, exactly where builds run. A folder served from outside the computer, or a
  filesystem layer, is measured before it is adopted, and a slowdown of eight times on parallel
  file work is the failure to avoid. (This last sentence is in the plan's notes; it is a
  proposal.)
- **The engine reads the disk at each checkpoint and compares.** Nothing is slowed while the
  computer runs. The result is only as fine as the checkpoints, and the engine has to read the
  computer's filesystem.

## Found

Two trials on 21 November 2026 measured both routes on Linux computers started with MicroSandbox.
Nothing that runs inside the computer was used as a source. The code is thrown away, as every
trial's code is.

- **The Linux machine:** Ryzen 7 2700X, Ubuntu 26.04.1, MicroSandbox 0.7.14. Each number is the
  median of 7 interleaved runs.
- **polarzero's Mac:** M4 Max, macOS 26.5, MicroSandbox 0.7.16. Each number is the median of 5
  interleaved runs. All of them were taken while other trials ran on the same Mac, at a load
  average of 46 to 184. Its ratios are worth more than its times.

### The engine serves the work folders itself

| | Linux machine | Mac |
|---|---|---|
| 50,000 small files unpacked then deleted, with 8 jobs | 12.6 times slower than on the computer's own disk | 192 times slower (77 to 912 under load; 174 in an earlier pass at a lower load) |
| A build with 8 jobs | 1.6 times slower (BusyBox) | 2.1 times slower (Git) |
| What the host sees | every create as it happens, none lost, through fanotify | every create and delete, none lost, through FSEvents |

- The failure to avoid, eight times slower on parallel file work, is passed on both machines.
- An event names the path and the computer. It never names the program inside the computer.
- On Linux, watching costs about 2%. A write the computer has not saved to its disk yet reaches
  the host at once.
- MicroSandbox has no setting that makes the served folder faster, and no hook to see each
  operation in its own file server. Both were read in its code, not measured.
- On the Mac, a program built in the served folder could not be run: "Permission denied". This is
  MicroSandbox's issue 2121, a regression of 0.7.16, open on 21 November 2026 with a fix proposed
  in its pull request 2125. The issue was reported on a Linux host. Nobody has reported it for
  macOS.

### The engine reads the disk at each checkpoint and compares

| | Linux machine | Mac |
|---|---|---|
| Taking a checkpoint | the computer pauses 3.1 s while 955 MiB of disk is copied | 1.6 to 1.9 s |
| Comparing two checkpoints of a tree of about 200,000 files | 3.3 to 3.9 s | about 22 s, or 15 s when the earlier list is kept |
| How the host reads the disk | it mounts a copy read-only, or reads it with `debugfs` without mounting | a second computer mounts both checkpoints read-only |

- The time follows the size of the tree: 10, 1,000 or 50,000 changed files cost the same.
- Every changed file was found.
- A file created and deleted between two checkpoints is missed.
- A file written and put back shows only through its change time, and root inside the computer
  can set the clock.
- What the computer has not saved to its disk yet is missed. On Linux, 1,000 such files were
  invisible after 5 s and visible after 40 s. Root inside the computer can delay that saving.
  Asking the computer to save first runs a program inside it, so the trials did not ask.
- A rename cannot be told from a delete and a create by the file's inode number, because ext4
  gives a deleted file's number to the next new file. On Linux, 4,939 of 10,000 deletes were
  taken for renames.

### A third route: the blocks written between two checkpoints

- On the Mac, each checkpoint adds a layer that holds exactly the disk blocks written since the
  last one. The host reads them in about 0.1 s with no computer running. Turning blocks into
  files is not built.
- On Linux, comparing two copies of the disk block by block took about 4.4 s. Naming the changed
  files then took 0.25 s for 10 of them and 32.5 s for 50,000. It sees no delete, and no change
  to a file's attributes alone.

### Not checked

- macOS computers: none exists on the Mac. On paper, Apple's Virtualization framework offers both
  routes: a shared folder (`VZVirtioFileSystemDeviceConfiguration`) and a disk image the host can
  copy and read (`VZDiskImageStorageDeviceAttachment`).
- The Mac's numbers on an idle machine.
- A faster way to serve a folder.
- The risk of the host mounting a disk that a hostile agent wrote.
- A checkpoint taken while the disk is busy.

## The first build's spec

Agent, 24 November 2026, from [the build specs of the first
build](../../../research/2026-11-24-first-build-specs/README.md). The spec of step 5 builds #352's
reader (files 09 and 11): Silo's own, never a mount, run in a process with no rights, comparing by
leaf address, and a gap for a disk it cannot read. It finds one more need: `silo look` and `silo
put-back` read file contents, with APFS's compression, which the metadata-only reader of #352 does
not. It writes a rename as a delete and a create, as `file-changes-in-the-record` says, with the
APFS object id on both lines so they can be joined later.

## ext4 needs its journal replayed

An agent's part, 25 November 2026, from [option B's specs](../../../research/2026-11-25-linux-main/README.md). Measured in a Linux container: copies of a mounted
ext4 disk taken 7 s and 30 s after a burst of changes showed none of them to a reader that ignores
the journal; at 120 s they all showed. A checkpoint is such a copy, so the last minutes before each
checkpoint would land in the next one. A trial reader that replays the journal in memory matched
the kernel exactly, on those copies and on Ubuntu 26.04's own image (107,853 paths). Proposed
sentence: "On a filesystem with a journal, such as ext4, the reader replays the journal in memory
before it reads, as the computer's kernel does at its next boot, and never writes it back."

## Reading only the blocks written, on ext4

An agent's part, 25 November 2026, from [the write log's research](../../../research/2026-11-25-write-log/README.md).
This answers two of the entry's "to find out" for a Linux computer, measured in a Linux container on
Ubuntu 26.04's own disk grown to about a million paths. Between two copies of the running disk,
1,000 files changed: 400 edited, 200 deleted, 100 renamed, 300 created. With the set of blocks
written between them, which the write log keeps, the comparer read 13 MiB and gave the same 1,362
lines as a full walk of both copies, which read 533 MiB. The journal of each copy was replayed with
its checksums checked (24,927 of them). A file rewritten in place, with the same size and extents,
shows only a changed mtime to a full walk; the write log names it, whatever its times say.

## A disk a hostile agent wrote, read from outside

An agent's part, 25 November 2026, from `research/2026-11-25-main-disk-from-outside/`. Root in
main can write any byte of main's disk, with valid APFS checksums. Measured on Linux with
dissect.apfs's test disks and Apple's open-source lzfse:

- #390's content reader crashed, or allocated without bound, at 10 faults on crafted disks: a huge
  extent offset, length or stream size, and keys or values too short for what is read from them.
  One crafted file stops the listing of every file. Six rules (lengths checked before use, no size
  from the disk decides an allocation, extents in order, the block table checked whole, decoder
  input padded and output of the exact size, a bounded walk) made the same fuzzing find nothing.
- Apple's lzfse reads up to 7 bytes past the end of a crafted LZFSE block. Eight zero bytes after
  every input are enough: 36.4 million fuzzed inputs found nothing more.
- A corrupted LZVN or LZFSE block decodes to wrong bytes of the right size in 64% to 69% of
  single-bit flips. APFS has no checksum of file data, so macOS reads the same wrong bytes. The
  reader's bar is the bytes macOS gives for that disk.
- On ext4 (option B), the reader must check the journal's checksums: with them, it refuses the 4
  disks with a planted checksum fault that the kernel refuses to mount, and matches the kernel on
  the others. Without them, #381's trial showed those 4 disks as if they were fine.

Not checked: a Mac, Apple's `libcompression`, and whether root in main can write a crafted
compressed file with SIP on.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-vm-kernel-wave2-counter-audit`,
`research/2026-12-01-vm-kernel-patches-exploit-audit`, `research/2026-12-01-linux-vm-hostile-design-and-tla`,
`research/2026-12-01-storage-parsers-wave3-hardening` and
`research/2026-12-02-boundary-and-storage-wave5-counter-audit` (on their audit branches, not yet on
`main`). The build requirements are in `file-changes-in-the-record`'s audit notes.

- "each checksum-verified jbd2 commit" is a fact only if root cannot write the journal. Root can,
  through `/dev/vda`, and can read the checksum seed: a forged commit at the journal's head became
  facts and the kernel's own commit was dropped with no gap, on Linux 7.0. With the root filesystem
  on the whole disk, `CONFIG_BLK_DEV_WRITE_MOUNTED=n` and the tap's two gap checks, the tap reads
  what reached the disk. Until all are in, its lines are reports. Proposed to add: "a journal block
  of a transaction already applied, or a metadata block written outside the journal with bytes no
  commit gave it, is a gap".
- Many guests' journals have no checksum (made before e2fsprogs 1.43, or with `^metadata_csum`).
  Proposed: "A journal without checksums is read the same way; its facts say that no checksum was
  checked." The other answer is a gap and checkpoint comparisons for such a computer, which takes
  commit grain away from it.
- A directory 5,000 levels deep is legal, and an export that lists every path in full grows with the
  square of its depth. Proposed: "A fact names a file's path from the root, up to 4,096 bytes; past
  that, from the deepest directory whose path fits, as `<deep INODE>/…`; a file with no path from
  the root is named by its inode."
- `parsers-fuzzed-and-compared` (after MVP) asks that a parser of a format another program reads
  refuse any input that program could read differently. This decision does not need it: a directory
  whose hashed index and linear entries disagree reads one way to the computer's kernel and another
  to Silo's reader (`research/2026-12-01-plan-and-threat-model-audit`).
