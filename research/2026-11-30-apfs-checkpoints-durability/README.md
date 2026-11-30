# Checkpoints, discards, the engine's log and helpers on this Mac's APFS

An agent's work, 30 November 2026. Every checkpoint number in the plan so far came from Linux (XFS,
Btrfs, ext4) or from a simulation (#365, #381). This folder measures the open questions on
polarzero's Mac instead, with a real Ubuntu computer on libkrun: a checkpoint by `clonefile` against
a checkpoint by libkrun's write hook, whether either holds a consistent disk, whether a discard in
the computer gives space back to the Mac, what a flush of the engine's log costs, and whether a
computer outlives a killed engine. It changes no verdict and writes nothing in `plan/`.

It bears on `checkpoint-per-system`, `fork-shares-disk-blocks`, `space-the-engine-keeps`,
`engine-saved-state` and `engine-takes-back-helpers`.

## The answers

- **On APFS, a clone of a disk being written holds its writes, and longer as the disk ages.** In an
  Ubuntu computer on libkrun, the write in flight at a live `clonefile` of its `disk.raw` waited 0.2
  to 0.4 s at 10,000 pieces, 0.6 to 0.7 s at 105,000 and 1.3 to 5.0 s at 279,000. On the host, a
  writer of 1,000 writes a second waited 0.75 to 0.87 s per clone at 10,000 to 70,000 pieces, 1.3 to
  2.5 s at 110,000 to 180,000, and 5.6 to 6.5 s, up to 14 s, at 500,000: APFS behaves as XFS did in
  #365. Deleting a clone costs about as much, and holds back a writer that flushes.
- **A pause does not make a clone cheap.** libkrun's `handle.pause()` only queues the pause, so a
  clone right after it runs while the computer still runs. With patch 0004 (`pause_wait()`), the
  computer stood still 0.2 to 2.9 ms at 10,000 pieces and up to 4.9 ms at 105,000, but its next
  write then waited 0.2 to 0.4 s and 0.6 to 0.8 s, as after a live clone; at 279,000 pieces it stood
  still 1.1 to 3.7 s and then waited 1.0 to 2.4 s.
- **Every checkpoint held a consistent disk.** All 160 checkpoints of four runs at three levels, by
  live clone, by either pause and by delta, held every synced record up to some n and none after,
  none torn, and `e2fsck` found nothing after the journal replay.
- **A delta on libkrun's write hook costs the computer milliseconds at every level.** Its moment is
  a swap of a pointer (under 1 µs, or as long as a hook call already copying, 23 ms at most here);
  the write in flight at it took 0 to 7 ms; the host's writer waited 4 to 13 ms per checkpoint at
  the median up to 500,000 pieces (30 ms at most, but once 1.5 s); each restored delta matched a
  paused `clonefile` of the same moment byte for byte. It pays instead in restores (0.7 to 8 s), a
  flush per checkpoint off the block thread, and a copy of whatever a discard names while a
  checkpoint holds it (1 GiB a second).
- **Discards give space back to the Mac with libkrun as it is.** It already calls
  `fcntl(F_PUNCHHOLE)` (through imago 0.2.6): `fstrim` gave back all 4 GiB of a deleted file in 1.0
  s, and the `discard` mount gave it back within 7 s with no `fstrim`. No patch was needed. Online
  discard cost `npm ci` 4% and the other workloads nothing measurable. While a clone of `disk.raw`
  shares the blocks, the volume gets nothing back.
- **The engine's log needs group commit under `F_FULLFSYNC`.** A flush takes 4 ms whatever it
  carries (240 records a second at one per flush, 15,573 at 64), and 0.1 to 4 s while another
  program writes. An overwrite of a preallocated log stays in place with no clone, and takes new
  space for every block while a clone shares it.
- **A helper outlives a killed engine on this Mac, and a restarted engine takes it back.** Six
  trials, a double fork with `setsid` or a launchd job of its own, the engine killed with SIGKILL or
  booted out of launchd: the computer kept running with no lost ping and no SSH gap beyond the Mac's
  noise, and a restarted engine got its authenticated status back in 0.5 to 5 ms.

## What ran

- **The Mac.** An M4 Max (16 cores, 64 GB), macOS 26.5 (25F71), its internal SSD, one APFS volume of
  926 GiB with about 147 GiB free. Three other agents ran their own benchmarks on it at the same
  time. Every timed loop here held the shared lock `/tmp/silo-bench-measure.lock`, so no two agents
  timed at once, and each `lock.log` under `raw/` gives the load average when the lock was taken
  (from 2.8 to 18). This study's own background work (cutting images into pieces) was stopped with
  SIGSTOP while it held the lock. The other agents' untimed work (builds, downloads) was not
  stopped, so every latency here includes some noise from them.
- **The computer.** Ubuntu 26.04's arm64 cloud image with its kernel 7.0.0-43-generic, booted by
  `launcher/` (`silo-ckpt`) on libkrun `main` of 23 November 2026 (715c1c98) with patches 0001 to
  0003 of `research/2026-11-25-write-log/libkrun` and `research/2026-11-29-jbd2-benchmark/libkrun`,
  and one patch of this study (`patches/0004`, below). 4 vCPUs and 4 GiB unless a part says
  otherwise. Its disk is a 24 GiB sparse `disk.raw` holding 4.2 GiB, an ext4 filesystem mounted
  `discard,commit=5`. SSH reaches it over vsock. libkrun's block device runs in its default mode:
  cached I/O, and a guest's flush becomes `fsync(2)` (its `SyncMode::Relaxed`, not `F_FULLFSYNC`).
- **Pieces.** A piece is a run of a file whose device addresses follow each other, as the Mac kit's
  test 03 counts them (`fcntl(F_LOG2PHYS_EXT)`). An image is cut into pieces the way checkpoints cut
  it: rounds of random 4 KiB overwrites, each round ended by a `clonefile`, the last 10 clones kept.
  The computer's own image is cut with each block written back with its own bytes, so its filesystem
  stays as it was.

## A clone of a disk being written, against a delta: on the host

`scripts/frag-host.sh` (with `bench/fragbench.c`) makes the case of #365 and the Mac kit's test 03
on APFS. A 24 GiB sparse `disk.raw` holds 8 GiB of data. A writer, standing in for the computer,
writes a random 4 KiB block inside the data 1,000 times a second, either left in the Mac's cache
(`cached`, as libkrun writes) or each followed by `fsync` (`flushed`, as a guest's flush reaches
libkrun). While it runs, 20 checkpoints are taken one second apart, in two ways:

- **clone:** `clonefile(2)` of `disk.raw`, then the clone deleted half a second later;
- **delta:** the writer copies a block's old 4 KiB into the open delta file before the first write
  to that block after the checkpoint's moment, and the moment swaps the open delta for a new one (a
  pointer, under a lock). This is what `silo-ckpt`'s `delta` arm does on libkrun's write hook.

The stall of a checkpoint is the writer's longest write from the checkpoint's start to 100 ms after
its end, or for a delta until the next moment. Images were cut first, with 10 clones of each kept
alive as checkpoints would be; the `unshared` image is a fresh write that nothing else shares.

| Pieces at the start (at the end) | Writer | clone: stall per checkpoint, p50 / max | the `clonefile` call, p50 | unlinking a clone, p50 / max | delta: stall per checkpoint, p50 / max | delta: restore of the oldest |
|---|---|---|---|---|---|---|
| 8,274, unshared (8,442) | cached | 188 ms / 593 ms | 188 ms | 162 / 210 ms | 4.4 / 19 ms | 4.1 s |
| 8,274, unshared (38,335) | flushed | 205 ms / 231 ms | 0.2 ms | 236 / 284 ms | 7.5 / 9.6 ms | 2.1 s |
| 10,575 (67,385) | cached | 753 ms / 1.04 s | 753 ms | 601 / 736 ms | 4.4 / 8.3 ms | 3.9 s |
| 10,575 (72,966) | flushed | 865 ms / 1.62 s | 547 ms | 0.2 / 879 ms | 9.8 / 19 ms | 2.4 s |
| 111,098 (171,969) | cached | 1.32 s / 2.60 s | 1.32 s | 1.10 / 2.10 s | 4.2 / 7.4 ms | 4.7 s |
| 111,098 (177,018) | flushed | 2.46 s / 2.67 s | 2.73 s | 1.31 / 1.42 s | 13 ms / 1.48 s | 3.2 s |
| 500,145 (509,889) | cached | 6.45 s / 8.42 s | 6.45 s | 5.98 / 7.99 s | 4.2 / 6.4 ms | 6.6 s |
| 500,145 (510,474) | flushed | 5.60 s / 9.36 s | 5.50 s | 5.42 / 7.28 s | 13 / 30 ms | 8.1 s |

Every row's writer had a median write of 0.02 to 0.2 ms outside checkpoints. Every delta restore (a
clone of the live file with all 20 deltas laid over it, oldest first) was byte for byte the
`clonefile` taken at the same moment with the writer held. All runs are in
`raw/frag-host/stall.jsonl`, and `scripts/analyze.py 1h` prints the full table.

- **A clone of a disk being written holds the writer for the whole clone, and longer as the disk has
  more pieces.** About 0.2 s for a disk no other clone shares, 0.75 to 0.87 s at 10,000 to 70,000
  pieces with ten checkpoints kept, 1.3 to 2.5 s at 110,000 to 180,000, and 5.6 to 6.5 s (up to 14
  s) at 500,000. That is APFS behaving as XFS did in #365 (9.2 to 11.8 s at 485,000). The same image
  took 1.2 to 2.2 s to clone right after a round of writes with no writer running: a writer that
  keeps going makes the clone slower still.
- **Where the writer waits depends on the cache, not the total.** With cached writes, `clonefile`
  first writes the file's dirty data out, and the writer waits inside it. With flushed writes,
  `clonefile` often returns in 0.2 ms, and the writer's next write waits as long instead.
- **Deleting a checkpoint costs about as much as taking one.** An unlink took 0.16 s unshared, 0.6
  to 1.3 s at 10,000 to 180,000 pieces and 5.4 to 6.0 s at 500,000, and a writer that flushes waited
  up to 1.1 to 1.4 s behind one at 10,000 to 180,000 pieces (`during_delete` in the raw data).
  Thinning checkpoints holds main back too.
- **A delta's moment is a swap of a pointer, under 0.2 µs, and its writer's longest write per
  checkpoint stays at 4 to 13 ms at the median at every level (at most 30 ms, once 1.5 s),** the
  time to copy the old blocks of the first writes after the moment. Its cost moves to the restore, 2
  to 8 s for the oldest of 20 checkpoints here: a clone of the live image and a few thousand random
  4 KiB writes, done while the computer is stopped anyway.
- At 500,000 pieces the reference `clonefile` that the check takes at the first delta moment held
  the writer for about 5 s, so the next 9 (cached) and 12 (flushed) moments had no write and are
  left out of the delta's figures.

## A clone of a running computer's disk, against a delta: in the computer

`scripts/l5.sh` runs the same comparison with a real computer and libkrun's real write path, and
checks every checkpoint for consistency (#381's L5, the Mac kit's test 48). Inside the computer,
`scripts/guest-writer.py` writes numbered 4 KiB records one after another into a 64 MiB file, each
with `O_DIRECT` and `O_DSYNC`, so a record is on the disk before the next one starts: about 8,000 to
12,000 records a second. Each record carries its number, its run and a CRC32. While it writes, the
host takes 10 checkpoints one second apart, in four ways, each in a run of its own:

- **live clone:** `clonefile` of `disk.raw` while the computer runs;
- **`pause()` as shipped:** libkrun's `handle.pause()`, `clonefile`, `handle.resume()`;
- **`pause_wait()`:** the same with patch 0004, which returns only once every vCPU is frozen;
- **delta:** `silo-ckpt`'s `delta` arm; the moment is the swap described above, done from the
  control socket while libkrun's block thread copies old blocks before each write. The tenth moment
  also takes a reference `clonefile` with the computer paused.

Then every checkpoint is read back: a clone is used as it is, and a delta is restored from the live
disk and the deltas. A checker computer attaches twelve images at a time as extra disks and runs,
for each, `e2fsck -fn` (no journal replay), the replay alone (`e2fsck -E journal_only`), and `e2fsck
-fn` again, whose exit 0 is a clean filesystem. It then reads the record file with `debugfs` and
checks that it holds every record of the newest run up to some n, none after n, and none torn. A
heartbeat over SSH (a line every millisecond, timestamped on the host) shows a stop of the computer
from outside, since libkrun hides a pause from the guest's clock.

"Write in flight" is the latency the guest measured for the records right after the last one the
checkpoint holds: what the checkpoint cost the computer's writer.

| Pieces of `disk.raw` | Live clone: `clonefile` ms, p50 / max | its write in flight, ms | `pause()` as shipped: `clonefile` ms | its write in flight | `pause_wait()`: computer stopped, ms | its write in flight | Delta: moment, longest | its write in flight | Consistent checkpoints |
|---|---|---|---|---|---|---|---|---|---|
| 9,927 | 197 / 358 | 197 / 358 | 0.1 / 1.1 | 219 / 542 | 0.2 / 2.9 | 231 / 414 | 0.25 µs | 0 / 1 | 40 of 40 |
| 105,123 | 601 / 741 | 686 / 741 | 0.2 / 1.0 | 591 / 747 | 0.3 / 4.9 | 659 / 824 | 23 ms | 0 / 7 | 40 of 40 |
| 279,464 | 2,328 / 3,910 | 2,452 / 4,957 | 1,363 / 1,642 | 1,045 / 2,368 | 1,239 / 3,722 | 1,046 / 2,413 | 17.5 µs | 0 / 0 | 40 of 40 |

(`raw/l5/fresh-r2`, `raw/l5/100000-r2`, `raw/l5/500000`; per mode in full with `scripts/analyze.py
1v`, and every run side by side with `scripts/analyze.py 1s`.) The delta's longest moment, 23 ms at
105,000 pieces, is the swap waiting for a hook call already copying. The computer's writer had a
median write of 0.07 to 0.10 ms and a 99th percentile of 0.11 to 0.25 ms in every run; outside
checkpoints its longest writes were 160 to 280 ms.

- **Every checkpoint held a consistent disk.** 160 images over four runs at the three levels, 40 by
  each way, and the first run's 33 that its check could read: after the journal replay, `e2fsck`
  found nothing, and the records were a clean prefix with nothing torn. Before the replay, `e2fsck
  -fn` reported errors on about half of them, which is what an unreplayed journal looks like. No
  pause is needed for consistency.
- **A live clone holds the computer's next write as long as the clone takes,** 0.2 to 0.4 s at
  10,000 pieces, 0.6 to 0.7 s at 105,000 (1.9 s once in the first run there) and 1.3 to 5.0 s at
  279,000, while the computer keeps running (the heartbeat never stopped longer than 52 ms).
- **libkrun's `pause()` does not bracket the clone.** It only queues the pause for libkrun's event
  loop and returns in 2 µs. At 10,000 pieces the three calls returned in 0.1 ms at the median, too
  soon for the pause to have landed, and the computer's next write still waited 0.2 to 0.5 s. When
  the clone is long, the pause does land during it: at 279,000 pieces the heartbeat saw the computer
  stopped for 1.6 s.
- **A real pause moves the cost; it does not remove it.** With `pause_wait()`, the clone of a
  computer whose writes are stopped took 0.2 to 2.9 ms at 10,000 pieces, and the computer stood
  still that long only. But its first write after `resume_wait()` waited 0.2 to 0.4 s, as long as
  after a live clone. At 279,000 pieces the clone itself took 1.1 to 3.7 s with the computer
  stopped, and its next write then waited 1.0 to 2.4 s more.
- **A delta holds the computer's writes for nothing measurable at its moment**: the write in flight
  took 0 to 7 ms at every level (53 ms once in the first run at 105,000). In the two calmer runs the
  hook copied 90,000 to 107,000 blocks in about 1 s of its thread's time, about 10 µs a block. Each
  restored delta was byte for byte the paused reference clone of the same moment. A restore took 0.7
  to 0.8 s at 10,000 pieces and 2.2 to 4.9 s at 279,000, mostly the clone of the live image.
- **What the delta still pays.** Each checkpoint's sealing `F_FULLFSYNC` of its delta file, off the
  block thread, took 12 to 83 ms at the median and up to 0.7 s. It may not be free for the computer:
  over the four delta runs, 7 of the 21 hook calls that took over 50 ms (each copying one 4 KiB
  block) overlapped a seal, while seals ran only 5 to 14% of the time (`slow-hooks.txt` against
  `helper-ctl-delta.log` in each run's folder). That is about four times chance, too few to be sure.
  Sealing with `F_BARRIERFSYNC`, or later in a batch, is the change to try. In the noisier runs
  single hook calls took up to 2.7 s at 105,000 pieces, copying one 4 KiB block
  (`raw/l5/100000/slow-hooks.txt`), and 5.4 s in the first run at 10,000, stalling the computer's
  write as long: APFS held a 4 KiB `pread` or `pwrite` that long, not the delta's logic. The delta
  did not make those stalls and does not avoid them.
- **Restoring a clone checkpoint is one `clonefile`,** 4.3 to 6.6 ms with the computer stopped.

## Discards: the space comes back to the Mac

libkrun `main` already gives a discarded range back to APFS. Its block device hands a
`VIRTIO_BLK_T_DISCARD` to imago 0.2.6, whose file storage calls `fcntl(fd, F_PUNCHHOLE)` on macOS
(`imago-0.2.6/src/file.rs`, `discard_to_zero_os_specific`, line 1050). The guest sees a discard
granularity of 4 KiB. No patch is needed, so none was written.

Measured in the computer on stock libkrun (`scripts/trim.sh`, `raw/trim/trim.jsonl`); the image's
space is `stat -f %b` × 512 of `disk.raw`:

| Step in the computer | Time | `disk.raw` on the Mac |
|---|---|---|
| write 4 GiB of random data, `conv=fsync` | 10.0 s | 4.52 → 8.82 GB |
| `rm` with the filesystem mounted `nodiscard`, `sync` | | 8.82 GB, nothing back |
| `fstrim -v /`: "4.1 GiB (4410224640 bytes) trimmed" | 1.04 s | 4.52 GB: 4,096 MiB back |
| mounted `discard`: write 4 GiB again, then `rm` and `sync` | 7 s (waited) | 8.82 → 4.52 GB: 4,096 MiB back with no `fstrim` |
| 1 GiB written, a clone of `disk.raw` taken (a checkpoint), then `rm` and `fstrim` | 1.16 s | the image falls by 1,024 MiB; the volume's free space by 8 MiB only |

So space follows the computer's deletions, in the 5 seconds of a journal commit with the `discard`
mount that Ubuntu's image ships. While a checkpoint shares the blocks, the image shrinks but the Mac
gets nothing back until that checkpoint goes, which is what `space-the-engine-keeps` assumes.

### A discard costs a delta checkpoint a copy

A clone checkpoint keeps a deleted file's blocks for free: the punched hole only drops the live
image's reference to them. A delta checkpoint has no reference to drop. The checkpoint still holds
the deleted file, so before the discard lands the hook must copy the blocks it names. On the `delta`
arm (`trim.sh`, second half), 1 GiB written, deleted, then `fstrim`:

| | `fstrim` of 1.1 GiB | Blocks copied into the delta | Longest hook call |
|---|---|---|---|
| no checkpoint holds the file | 0.06 s | 0 | – |
| an open checkpoint holds the file (its moment after the write) | 1.16 s | 262,183 (1.0 GiB, in 1.11 s) | 191 ms |

The computer's discard waits for that copy, about 1 GiB a second on libkrun's block thread. The hook
skips ranges that are holes in `disk.raw` (`lseek(SEEK_DATA)`), so discards of free space cost
nothing: ext4 here named 1.1 GiB of free space in 280 discards and the hook took 0 ms.

A discard leaves what the guest then reads unspecified (virtio's `DISCARD`, unlike `WRITE_ZEROES`).
So a hook that is allowed to drop a discard of blocks the open checkpoint still needs, instead of
copying them, would keep the checkpoint exact at no cost, and the space would come back when that
checkpoint is merged or removed, as with a clone. The hook cannot drop a change today (patch 0003
lets it refuse one, which fails the guest's request); that would be one more patch, not tried here.

### What online discard costs a workload

`scripts/gbench.sh` ran three of the workloads of `research/2026-11-29-jbd2-benchmark`'s
`guest-bench.sh` in one computer of 8 vCPUs and 8 GiB, mounted `discard` (each journal commit sends
what it freed, and libkrun punches it) against `nodiscard` (nothing sent), four rounds with the
order turned each round, all under the lock. The hook was on but empty, only counting. Its fourth
workload, `build`, stopped within 0.34 s in this computer (Git's build failed at once, its log was
not kept), so it is left out.

| Workload | `discard` median s | `nodiscard` median s | `discard` against `nodiscard`, median of the 4 rounds [min, max] | Discards per run | `disk.raw` per run, `discard` | `disk.raw` per run, `nodiscard` |
|---|---|---|---|---|---|---|
| `git checkout`, 4 switches | 0.840 | 0.828 | +0.3% [−0.6%, +8.9%] | 32 | −17 MiB | +13 MiB |
| `npm ci`, 62,555 files | 5.697 | 5.408 | +4.1% [+1.4%, +8.2%] | 6,811 | −25 MiB | +37 MiB |
| 50,000 small files, then `rm -rf` | 0.583 | 0.587 | −0.6% [−1.5%, +1.1%] | 8,482 | −48 MiB | +108 MiB |

`npm ci` was slower with `discard` in all four rounds, by 1.4% to 8.2%. The other two cannot be told
apart from `nodiscard`. Without discards the image only grows, here by 13 to 108 MiB a run, until
something runs `fstrim`. ext4 on this kernel names much more than it frees in its discards (the hook
counted 92 GiB named by one `npm ci`, on a 24 GiB disk): it discards whole free ranges again, and
punching a hole that is already a hole costs little. Ubuntu's own `fstrim.timer` (weekly) is the
cheaper default if `npm ci`'s few percent matter; the plan does not need to choose now.

## The engine's log: a flush per input costs 4 ms, and much more while the disk is busy

`bench/walbench.c` writes records of 4 or 64 KiB into a log and flushes after every 1, 8 or 64 of
them, as the engine's write-ahead log would (`engine-saved-state`). Three rounds, the order of the
flush calls turned each round, then one round while another program rewrites a 256 MiB file in 8 MiB
writes and flushes it in a loop, as a build or a copy does. Group latency is the time from the
group's first write to its flush's return: the time every record of the group waits for its
acknowledgement. All 300+ runs are in `raw/wal/runs.jsonl`, and every row in `raw/wal/summary.md`.

4 KiB records, the log preallocated and written in place, no clone; medians over the three rounds
(the "busy" column is one round):

| Flush | Records per flush | Records/s | p50 ms | p99 ms | max ms | While another program writes: records/s, p50, p99, max ms |
|---|---|---|---|---|---|---|
| `fsync` | 1 | 37,886 | 0.022 | 0.059 | 0.15 | 4,301; 0.2; 0.5; 0.6 |
| `fsync` | 64 | 450,509 | 0.135 | 0.253 | 1.0 | 82,569; 0.6; 8.5; 8.5 |
| `F_BARRIERFSYNC` | 1 | 1,778 | 0.43 | 2.6 | 21 | 196; 2.3; 97; 114 |
| `F_BARRIERFSYNC` | 8 | 20,906 | 0.35 | 1.2 | 9 | 1,369; 0.8; 378; 378 |
| `F_BARRIERFSYNC` | 64 | 102,778 | 0.58 | 1.5 | 4.5 | 630; 64; 684; 684 |
| `F_FULLFSYNC` | 1 | 243 | 4.0 | 8.0 | 8.7 | 9; 102; 476; 820 |
| `F_FULLFSYNC` | 8 | 1,908 | 4.1 | 10.1 | 22 | 30; 179; 3,963; 3,963 |
| `F_FULLFSYNC` | 64 | 15,573 | 4.0 | 5.5 | 6.0 | 279; 233; 856; 856 |

- **`F_FULLFSYNC` costs the same 4 ms whatever it carries.** 4 KiB or 64 KiB records, 1 or 64 of
  them, preallocated, appended or `F_PREALLOCATE`d: the median stays at 4.0 to 4.9 ms, except 64 ×
  64 KiB (4 MiB a flush) at 6 to 7 ms. So the records a second grow with the group: 243 at one per
  flush, 1,908 at 8, 15,573 at 64.
- **While another program writes, `F_FULLFSYNC` waits for the drive to take that program's data
  too.** The median flush took 102 to 233 ms and the slowest 0.8 to 4.0 s, about 9 to 30 records a
  second one per flush. `F_BARRIERFSYNC` fell to 0.2 to 1.4 thousand a second with a p99 of 0.1 to
  0.7 s. Plain `fsync` stayed under 9 ms, since it does not ask the drive to flush its cache.
- **`fsync` alone is no acknowledgement on a Mac.** It returns in 22 µs because it does not reach
  the drive's medium; the plan already writes `F_FULLFSYNC` for the engine's log.

**Does the log need group commit under `F_FULLFSYNC`? Yes.** One flush per input caps the engine at
about 240 inputs a second on a quiet Mac, and at about 10 a second, each waiting 0.1 to 0.8 s, while
a build writes. A flush that acknowledges everything that arrived while the previous flush ran costs
nothing on a quiet Mac (64 records still take 4 ms) and keeps the log's rate up when the disk is
busy (279 records a second at 64 per flush, against 9). The wait per input cannot fall under the
flush's own time, so under load an input waits 0.1 to 1 s whatever the grouping: the core should not
wait on it (`core-never-waits`), and a call should be answered after its flush, not before.

### An overwrite of a preallocated log takes new space while a clone shares it

`walbench` reads the device address of every 16th block of the log before and after the run
(`F_LOG2PHYS_EXT`), and the volume's free space (`statfs`):

| Log | No clone | An APFS clone of the log alive during the run |
|---|---|---|
| any record size, preallocated by writing zeroes or by `F_PREALLOCATE` | 0% of blocks moved | 100% of blocks moved |
| 256 MiB overwritten in full, 1 MiB a flush, three rounds | free space fell 0 to 1 MiB | free space fell 256 MiB each time |

So with no clone APFS overwrites the log in place, and a preallocated log never needs new space.
Once a clone shares it (a checkpoint of a disk holding it, or a backup), every overwritten block is
written elsewhere and takes new space, all of it. `engine-saved-state` asked "whether it does on a
Mac": it does. Preallocating is not enough while anything shares the file; the reserve of
`space-the-engine-keeps` is what keeps the engine writing. A local Time Machine snapshot shares
blocks the same way; whether it does for this file is the Mac kit's test 46, not run here.

## Helpers outlive the engine, and a restarted engine takes them back

`scripts/helpers.sh` ran six trials. In each, a stand-in engine (`scripts/engine.py`) starts a
helper, a computer running in `silo-ckpt` behind its own gvproxy (`scripts/helper.sh`). The engine
connects to the helper's control socket, checks the peer's uid (`getpeereid`), and both sides prove
they hold the computer's key with HMAC-SHA256 over a nonce of each. Then the engine is ended. A
restarted engine connects ten times. Meanwhile an SSH session from the harness over vsock prints a
line every millisecond, and the computer pings gvproxy's gateway every 50 ms. Two ways to detach the
helper:

- **spawn:** a double fork: the child calls `setsid()` and `posix_spawn`s the helper with
  `POSIX_SPAWN_SETSID`, then exits, so the helper's parent is launchd (pid 1);
- **launchd:** a launchd user agent of its own, loaded with `launchctl bootstrap gui/501`,
  `KeepAlive` false, `ProcessType` Interactive.

The engine was a plain process, or a launchd user agent of its own, and was ended by `kill -9` or by
`launchctl bootout` of its job. Every plist was removed and every job booted out at the end; no
`dev.silo.sb4` job was left loaded.

| Engine | Helper | Ended by | Helper alive after | Longest SSH gap near the end | Guest ping | Reconnects | Connect to status, p50 (min–max) | With Python's start, p50 |
|---|---|---|---|---|---|---|---|---|
| plain process | spawn | SIGKILL | yes | 19 ms | 273/273, 0% lost | 10/10 | 0.53 ms (0.45–3.5) | 30.7 ms |
| plain process | launchd | SIGKILL | yes | 21 ms | 274/274, 0% lost | 10/10 | 1.14 ms (0.81–6.6) | 31.4 ms |
| launchd agent | spawn | SIGKILL | yes | 27 ms | 274/274, 0% lost | 10/10 | 1.66 ms (0.64–9.5) | 31.1 ms |
| launchd agent | launchd | SIGKILL | yes | 28 ms | 274/274, 0% lost | 10/10 | 1.61 ms (0.72–8.4) | 31.6 ms |
| launchd agent | spawn | `launchctl bootout` | yes | 18 ms | 274/274, 0% lost | 10/10 | 4.93 ms (0.84–6.5) | 35.2 ms |
| launchd agent | launchd | `launchctl bootout` | yes | 24 ms | 270/270, 0% lost | 10/10 | 1.07 ms (0.61–7.5) | 30.7 ms |

- In all six the computer kept running: the guest's uptime went on, no ping was lost, and the SSH
  session opened before the end kept printing. Its longest gap within 2 s before and 5 s after the
  end (18 to 28 ms) equals its longest gap over the whole run (21 to 28 ms): the noise of a busy
  Mac, not the end of the engine.
- Every reconnection found the same helper (the same pid and boot id), passed both proofs, and got
  its status in 0.5 to 5 ms from connecting, or 30 to 35 ms counting Python's start. The helper's
  log names the new engine's pid for each.
- The helper refused a peer that asked for its status without the proof ("not authenticated"), and
  an engine holding a wrong key refused the helper ("the helper does not hold the key").
- A spawned helper's parent became launchd (pid 1), in its own process group and session
  (`raw/helpers/*/ps-after.txt`); `launchctl bootout` of the engine's job did not reach it.

So on a Mac a helper started by the engine is not ended with it, either way. The first build's spec
(each helper a launchd job of its own) works, and so does a double fork if launchd jobs per computer
prove awkward. Linux was not tried here.

## For the plan

Nothing here is written into `plan/`. What each entry can take from it:

- **`checkpoint-per-system`.** The answer already takes the list of written blocks where Silo
  carries the writes, and the clone only where it does not; this gives the Mac's numbers for both. A
  clone of a running Linux computer's `disk.raw` held its writes 0.2 to 0.4 s at 10,000 pieces and
  up to several seconds as the image ages (the host's image: 5.6 to 6.5 s at 500,000 pieces), as on
  XFS. A delta held them for milliseconds at every level and read back exact. Every checkpoint
  taken, by clone, paused clone or delta, held a consistent disk, so a Linux computer needs no pause
  for consistency on a Mac either. Three things the answer's notes do not have yet:
  - `handle.pause()` in libkrun only queues the pause, so "pause, copy, resume" copies while the
    computer still runs unless the caller waits (patch 0004). And a real pause does not remove the
    clone's cost: the first write after it waits instead. A pause is no way to make clones cheap.
  - A delta must copy what a discard names while a checkpoint holds it (1 GiB a second on libkrun's
    block thread). Letting the hook drop such a discard keeps the checkpoint exact for free; that is
    one more libkrun patch, not tried.
  - The note "The write in flight at a checkpoint's moment" is about a bitmap whose blocks are
    copied after the moment. With copy-before-write, the hook runs before each write lands and the
    swap falls between two hook calls, so a write the hook has seen belongs to the next checkpoint
    and nothing is lost. Every delta restored here matched a paused `clonefile` of the same moment.
- **`fork-shares-disk-blocks`.** A fork's disk is one `clonefile` of main's, so it costs main's
  writes what a clone checkpoint does, growing with main's pieces. Restoring a clone checkpoint (a
  `clonefile` of it, the computer stopped) took 4 to 6 ms. Removing a fork or a checkpoint is an
  unlink that took up to 6 s at 500,000 pieces and held back main's flushes meanwhile.
- **`space-the-engine-keeps`.** Space follows the computer's deletions on stock libkrun, by
  `F_PUNCHHOLE`, unless a checkpoint still holds the blocks. The engine's preallocated log takes new
  space for every block it overwrites while anything shares it, so the reserve is needed: this
  answers the entry's "whether it does on a Mac".
- **`engine-saved-state`.** "Whether writes have to be grouped": yes. `F_FULLFSYNC` takes 4 ms
  whatever it carries, 0.1 to 4 s while another program writes, so one flush acknowledging what
  arrived meanwhile is what keeps the log from capping the engine at about 240 inputs a second, or
  about 10 under load. The answer's "On a copy-on-write filesystem … an overwrite can still need new
  space": on a Mac it does whenever a clone or snapshot shares the log.
- **`engine-takes-back-helpers`.** "The trial must show that a helper started by the engine is not
  ended with it, on a Mac": shown, for both ways of detaching, with SIGKILL and with `launchctl
  bootout` of the engine's job, and a restarted engine took each helper back in 0.5 to 5 ms. Linux
  is still to try.

One caution for building `checkpoint-per-system`'s answer: it says a checkpoint's "blocks are copied
while the computer runs" and not where to. #365's `cbw` copied them into a clone of the last
checkpoint, taken while the computer runs. Whether cloning a file that shares blocks with the live
image holds the live image's writes on APFS was not measured here; the delta of this study clones
nothing while the computer runs, which is the way these numbers support. For a macOS computer, whose
writes Silo does not carry, the clone stays the way, at the cost measured above.

## What was not run, and what to know

- **A shared Mac.** Three other agents ran benchmarks and builds on it all along. The lock kept
  their timed loops apart from these, not their other work, and the load average when a timed part
  started ranged from 2.8 to 18. Medians and the per-checkpoint figures repeat across runs; single
  maxima of several seconds do not, and are reported as they came.
- **Runs set aside, and why.** The first computer run at about 10,000 pieces (`raw/l5/fresh`)
  checked its delta checkpoints with a check that counted the previous writer's records as missing:
  every writer run starts again at record 0 in the same file, and that run had not yet written over
  all 16,384 slots. Seven of its ten delta checkpoints read as "not a prefix" for that reason. The
  writer now marks each record with its run, and the rerun (`fresh-r2`) found all ten clean. The
  first run at 100,000 pieces (`raw/l5/100000`) began three minutes after this study deleted the
  host's 177,000-piece images, which APFS frees in the background, and had stalls of several
  seconds. The rerun (`100000-r2`) had none, and the same medians. Its delta restores were run
  without the measuring lock after 37 minutes of waiting for it, to check them only, and are not
  timed (`restore-untimed.jsonl`); the first run's restore times stand for that level. Both first
  runs stay in `raw/`.
- **The computer's highest level is 279,464 pieces, not 500,000.** Its disk holds only 4.2 GiB, and
  after 409 rounds of 8,000 overwrites the count stopped growing. The host's image (8 GiB written)
  reached 500,145.
- **The host's images drift while measured.** Each run of 20 clones cuts the image further: the
  level starting at 10,575 pieces ended its first run at 67,385. The tables give both counts.
- **How the levels were cut.** The 10,000-piece host image in rounds of 500 overwrites, the 100,000
  ones in rounds of 2,000, the 500,000 ones in rounds of 2,000 for about 26 minutes and then of
  8,000, as `prep-levels.sh` now does. A first host image at 10,000 pieces, cut in rounds of 2,000,
  overshot to 42,921 and was made again; a first host run at 4,653 pieces with 5 checkpoints, on an
  image the other levels were cloned from, is kept as `stall-shared-fresh-5reps.jsonl`.
- **The fragmenting logs' clone times are not measures.** They ran in the background without the
  lock and were stopped with SIGSTOP while this study measured, so a clone stopped in that way
  counts the stopped time.
- **libkrun's default flush.** A guest's flush reaches `disk.raw` as `fsync(2)`, which does not make
  the drive flush its cache. With `F_FULLFSYNC` per guest flush (its `SyncMode::Full`), every write
  of the computer's writer would cost about 4 ms more, and the stalls above would not change.
- **The guest's clock does not see a pause.** libkrun advances the guest's timer by the paused time,
  so a stop shows only in the heartbeat from outside, never in the guest's own latencies.
- **Not run here:** a Linux host (helpers, checkpoints), a macOS computer (NBD, ASIF), a local Time
  Machine snapshot sharing the engine's log (the Mac kit's test 46), and `build` of the discard
  workloads. The engine of the helpers' trials is a stand-in in Python, not Silo's engine.

## The folders

- `launcher/`: `silo-ckpt`, the helper: libkrun with the arms `off` and `delta`, the control socket,
  `restore`. Build it against libkrun 715c1c98 with patches 0001 to 0004 in `libkrun-src`.
- `patches/0004-vmm-let-a-pause-request-wait-until-the-vcpus-are-paused.patch`: `pause_wait` and
  `resume_wait` for libkrun's `VmmHandle`.
- `bench/`: `fragbench.c` (images in pieces, a writer during checkpoints, the host's delta) and
  `walbench.c` (the log's flushes).
- `scripts/`: one script per part (`frag-host.sh`, `l5.sh`, `trim.sh`, `gbench.sh`, `wal.sh`,
  `helpers.sh`), what they share (`lib.sh`, the measuring lock among them), the guest's writer and
  check (`guest-writer.py`), the checker computer (`check-snaps.sh`), the stand-in engine
  (`engine.py`, `helper.sh`), and `analyze.py`, which prints the tables from `raw/`.
- `raw/`: every run's output, one folder per part.

## Run it

On a Mac with Rust, Go, Python 3.14 (for the image's kernel) and the Command Line Tools, from this
folder, with `B` a short folder (Unix socket paths must stay under 104 bytes; the scripts use
`/tmp/sb4`):

```
git clone https://github.com/libkrun/libkrun $B/libkrun && cd $B/libkrun && git checkout 715c1c98
git am <repo>/research/2026-11-25-write-log/libkrun/*.patch \
       <repo>/research/2026-11-29-jbd2-benchmark/libkrun/0003-*.patch <this folder>/patches/0004-*.patch
ln -s $B/libkrun launcher/libkrun-src
(cd launcher && cargo build --release)
codesign -s - --entitlements ../2026-11-29-jbd2-benchmark/scripts/hypervisor.entitlements -f launcher/target/release/silo-ckpt
clang -O2 -o $B/bin/fragbench bench/fragbench.c && clang -O2 -o $B/bin/walbench bench/walbench.c
git clone --depth 1 --branch v0.8.7 https://github.com/containers/gvisor-tap-vsock $B/gvtv && (cd $B/gvtv && go build -o $B/bin/gvproxy ./cmd/gvproxy)
ssh-keygen -t ed25519 -N "" -f $B/key/id
../2026-11-29-jbd2-benchmark/scripts/fetch-image.sh $B/img    # Ubuntu 26.04 arm64, checked against SHA256SUMS
scripts/prep-base.sh                                          # first boot, packages, the workloads' material
scripts/prep-levels.sh &                                      # the images in pieces, in the background
scripts/wal.sh 3; scripts/helpers.sh; scripts/trim.sh; scripts/gbench.sh 4
for l in unshared 10000 100000 500000; do scripts/frag-host.sh $l; done
for l in fresh 100000 500000; do scripts/l5.sh $l; done
python3 scripts/analyze.py
```

`NOLOCK=1` runs a script without the measuring lock, for a functional run; `N=3 scripts/l5.sh smoke`
checks the whole path in a few minutes.
