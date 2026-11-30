# libkrun 2.0 on this Mac: the Zig helper, memory given back, disk speed, cold forks

An agent's work, 30 November 2026, for polarzero. `linux-vm-engine` chose libkrun and asks for
five measurements before it holds. This folder takes four of them on Apple silicon: a Zig helper
that boots Ubuntu through libkrun's C header (1), a cold fork from a running disk (2), systemd and
Docker (3), memory given back when idle (4) and the disk's speed (5). It adds Apple's
Virtualization framework as a second arm for memory. It changes no verdict and writes nothing in
`plan/`.

## The answers

- **1 and 3, the helper, systemd and Docker: they work on this Mac.** A Zig helper of 328
  lines, on libkrun's C header (`main` at 715c1c98 with Silo's three patches), boots Ubuntu 26.04
  to SSH over vsock in 4 to 5 s (37 s the first time, with cloud-init). systemd says `running`
  with no failed unit. Docker builds an image whose `RUN` reaches the internet, and runs containers
  on its bridge with a published port. libkrun's stop request powers the guest off through
  `HandleRebootKey=poweroff`: 34 stops took 1.09 to 2.53 s (median 1.37 s), and none needed a kill.
- **4, memory given back: only in libkrun's `replace` mode, and only what the guest has freed.**
  When the guest freed 4 GiB, the helper gave back 4,058 MiB within 5 s. libkrun's default mode,
  and no balloon at all, gave back nothing in 3 minutes. After a build and `npm ci`, `replace`
  gave back about 800 MiB in 5 idle minutes and still held 3.8 GiB, against 1.66 GiB idle: the
  guest keeps the build's files as page cache, and the rest of what it freed is in blocks smaller
  than 2 MiB. A reclaim inside the guest brought it to 2.0 GiB. Apple's Virtualization framework
  gave nothing back, and when the Mac drove its balloon, it ended up holding the whole 8 GiB.
- **5, the disk: as safe as the Mac's, a third of its speed for large writes, faster for many
  small files.** Under sync mode `full`, synced 4 KiB writes ran at the drive's flush rate, as on
  the Mac (219 against 232 a second). 1 GiB written and flushed ran at 0.36 of the Mac's speed.
  Against the Mac's own APFS, the computer's build took 1.05 times as long, Git's checkouts 0.41,
  50,000 small files 0.10, and `npm ci` 1.6 (with an older npm). `full` cost 83% on `docker
  build` against `relaxed`, and nothing measurable on the other workloads.
- **2, a cold fork from a running, dirty disk: 5.4 to 5.5 s to the first SSH command.** The
  APFS clone of the source's disk took 0.1 to 104 ms while a writer ran in it (one that writes
  226 MiB/s). Every fork booted with a new machine-id, hostname, MAC and SSH host key, and had
  every write the source had synced before the request (35 of 35 over both runs). The worst of
  the 21 forks of the second run took 5.82 s. Two SSH connections over vsock, of about 230, hung
  for 60 s.

What the plan should change follows in "For the plan". Nothing here was run on a Linux host, and
the kernel is Ubuntu's with its initrd, not Silo's own.

## What ran

Everything ran on polarzero's Mac: an M4 Max (12 performance and 4 efficiency cores, 64 GB),
macOS 26.5 (25F71), with three other benchmark agents sharing it. Every timed block held the
shared lock `/tmp/silo-bench-measure.lock`, so no two agents timed at once; their builds and
functional checks ran beside it. The 1-minute load average is recorded before every run.

- **libkrun** `main` at 715c1c98 (23 November 2026) with the write log's patches 0001 and 0002
  (`2026-11-25-write-log/libkrun/`) and the jbd2 benchmark's 0003
  (`2026-11-29-jbd2-benchmark/libkrun/`), built with `cargo build --release -p libkrun --features
  blk,net,ffi` into `libkrun.2.dylib` (install name changed to `@rpath/libkrun.2.dylib`, SHA-256
  `1e8b724f…e467e8`).
- **The helper**, `helper/`: 328 lines of Zig 0.17.1. It imports `include/libkrun.h` with
  translate-c, links the dylib, and is signed with `com.apple.security.hypervisor`. It builds the
  machine with the calls of the spec's table (`2026-11-25-linux-main/2-main-runs.md`) and runs it
  in its own process on the main thread; a second thread serves a control socket for
  `krun_vmm_handle_shutdown`, `pause` and `resume`. No Rust is involved on the caller's side.
- **The computer**: Ubuntu 26.04's arm64 cloud image (`cf3b8472…`), its kernel 7.0.0-43-generic
  (`f6fee5a2…`) and initrd (`f5ab8a41…`), each checked against Ubuntu's `SHA256SUMS` by
  `2026-11-29-jbd2-benchmark/scripts/fetch-image.sh`. 8 vCPUs and 8 GiB. The root disk is a 24 GiB
  raw file on APFS; the first boot attaches the cloud-init seed read-only and the network
  (gvproxy 0.8.7 over a unixgram socket). The base disk was then prepared once
  (`scripts/prep-base.sh`: Docker 29.1.3, GCC 15, Node.js 22, the jbd2 benchmark's workloads,
  background timers off, ext4 `commit=5`), and every later boot starts from a fresh APFS clone of
  it.
- **Apple's Virtualization framework**, `avf/main.swift`: the same kernel, initrd, command line
  and disk (a clone), `VZLinuxBootLoader`, virtio-blk with synchronization `full`, vsock, virtio-rng
  and `VZVirtioTraditionalMemoryBalloonDeviceConfiguration`. Its guest runs in the framework's
  XPC process (`com.apple.Virtualization.VirtualMachine`), which is the process measured.

## 1 and 3: the helper boots Ubuntu, systemd runs, Docker runs, the stop request works

`scripts/functional.sh` boots a fresh clone of the base disk through `bench-helper` with every
device of the spec's table: the console, the root disk (sync mode `full`), vsock with TSI off and
guest port 22 mapped to a Unix socket the helper listens on, the unixgram network device to
gvproxy with the vfkit flag and a MAC address of its own, virtio-balloon with free page reporting
(`replace`, below), virtio-rng, and `krun_vmm_builder_shutdown_support(true)`. The seed disk was
attached read-only on the first boot (`prep-base.sh`), where cloud-init set up the user and SSH
on vsock. Everything below is in `raw/functional/functional.txt`.

| Check | Result |
|---|---|
| First boot, with seed and network, to SSH over vsock | 37 s (cloud-init's first boot) |
| A later boot to SSH over vsock | 4 and 5 s here; 4.7 to 4.9 s to sshd's banner over 21 forks (section 2) |
| `systemctl is-system-running --wait` | `running`; `systemctl --failed`: 0 units |
| Devices the guest sees | `virtio_console`, `virtio_blk`, `vmw_vsock_virtio_transport`, `virtio_net`, `virtio_balloon`, `virtio_rng`, and the `gpio-keys` input on `/dev/gpiochip0` |
| Balloon features the guest took | bits 1 (stats), 3 (free page hint) and 5 (free page reporting); `page_reporting_order` 9, 2 MiB blocks |
| The disk as the guest sees it | write cache `write back`, no FUA: a guest flush reaches libkrun as a flush |
| `docker build` with a `RUN` that reaches the internet | built (Docker 29.1.3, overlayfs, cgroup v2, legacy builder) |
| `docker run` on the default bridge | the container got `172.17.0.2/16`, route via `172.17.0.1`, and fetched a page from the internet |
| `docker run -p 8080:80`, then `curl 127.0.0.1:8080` in the guest | `hello-from-container` |
| `pause` (krun_vmm_handle_pause) | SSH gave no answer for 4 s; after `resume` it answered at once |
| Stop: `krun_vmm_handle_shutdown` | the helper exited 1.19 and 1.20 s after the request in this check; over all 34 stops of this folder's runs, 1.09 to 2.53 s (median 1.37 s), none needing a kill |
| What the guest did on that stop, read from its journal at the next boot | `systemd-logind: Reboot key pressed short.` then `Powering off...`, then `Reached target poweroff.target` |

Three things the spec should know:

- **The guest's clock stays behind after a pause by the time spent paused.** After a 4 s pause,
  the guest read 10:13:06 when the Mac read 10:13:10. libkrun's resume adds the paused time to
  the virtual timer's offset (`src/libkrun/src/vmm/mod.rs`, `resume`), so the guest does not see
  the pause at all; its wall clock is late until something sets it (timesyncd through the network,
  which a closed computer does not have). `pause-every-computer` should say how the clock is set
  again after a resume.
- **The console does not reach a file the way the spec says.** With no terminal among the
  descriptors, `krun_console_builder_add_default_console` sends hvc0 to libkrun's own log, on
  stderr, as lines prefixed `init_or_kernel` at level ERROR; the file passed as stdout stayed
  empty. A named port of `krun_console_builder_add_inout_port` is a separate virtio-console port
  (`/dev/vport…`), not hvc0: a trial with one got no kernel output at all. The helper must either
  give the default console a pseudo-terminal and copy from it into `console.log`, or keep libkrun's
  log as the console (not tried).
- **libkrun logs `unexpected dgram pkt: 3` once a minute** (`krun_devices::virtio::vsock::muxer`)
  in every boot of Ubuntu 26.04: something in the guest sends vsock datagrams, which libkrun does
  not support. Harmless here, but it fills the log.

## 2: a cold fork of a running, dirty disk

`scripts/fork.py` boots a source computer from the base disk, with the network, and starts a
writer in it: 64 files of 1 MiB rewritten in a loop without fsync, an fsync every tenth, and
small files made and removed. It writes 226 MiB/s to its disk (`raw/fork-source.log`: the same
source and writer booted again, since the fork runs printed a wrong rate, read from the wrong
field of `/sys/block/vda/stat`). While it writes, each fork, in alternating order, either clones
its disk at once (`live`) or pauses it, clones, and resumes it (`paused`), with `clonefile()`
called from the harness. Before each fork request the source writes a marker file and syncs it.
The fork then boots with a fresh identity:

- **machine-id** and **hostname** from the kernel's command line (`systemd.machine_id=`,
  `systemd.hostname=`), which systemd applies before anything reads them;
- **MAC address**, a new locally administered one, on its own gvproxy;
- **SSH host key**: `silo-fork-identity.service`, a unit of the base disk ordered before sshd,
  deletes the host keys and makes a new ed25519 one when the command line carries a
  `silo.fork=` token the disk has not seen. This is the fastest way found: nothing writes into the
  ext4 disk from the Mac (macOS cannot), and the unit took 8 to 21 ms of the boot.

The second run (`raw/fork/forks.jsonl`, 10 live and 11 paused forks, load average 4.3 to 5.2), in
milliseconds from the fork request. With 10 or 11 forks, p95 and p99 are the slowest fork.

| Step | live: median | live: p95 = p99 = max | paused: median | paused: p95 = p99 = max |
|---|---|---|---|---|
| Source paused (request queued, then its CPU time stopped) | | | 12.6 | 12.7 |
| `clonefile()` of the 24 GiB disk done | 0.8 | 80.5 | 13.6 | 16.0 |
| Source resumed | | | 13.7 | 16.1 |
| The fork's helper started (its gvproxy first) | 13.9 | 94.5 | 26.5 | 28.9 |
| sshd's banner on the fork's vsock socket | 4,794 | 4,925 | 4,771 | 4,862 |
| **The first command's output over SSH (`echo ready`)** | **5,500** | **5,816** | **5,442** | **5,689** |

The first run (`raw/fork/forks-run1.jsonl`, 7 and 7, stopped by the hang below) gave the same
clone and banner times (median 4,878 and 4,771 ms to the banner), with the command timed
differently (below).

- **Every fork had a fresh identity** (21 of 21, and 14 of 14 in the first run): a new
  machine-id, the new hostname, the new MAC, an SSH host key that differs from the source's.
  **The marker synced before the request was in every fork** (35 of 35). systemd reached
  `running` in every fork that answered.
- **The boot is the cost.** From the fork request to the first command's output over SSH:
  median 5.44 s paused and 5.50 s live, 5.82 s at worst. The clone and the helper's start take
  14 to 118 ms of it (both runs). The guest's
  own count, `systemd-analyze`, is 5.2 to 5.8 s: 0.18 s of kernel, 2.0 s of initrd and 3.1 s of
  userspace. The spec's computers have no initrd (`2-main-runs.md`), which should take most of the
  2.0 s off; sshd answers 0.6 to 0.7 s before the first command's output (the login and
  `pam_systemd` starting the user's manager).
- **A live clone is as good as a paused one here, and faster.** `clonefile()` of the 24 GiB disk
  took 0.1 to 1 ms, except 5 of 17 live clones that took 75 to 104 ms, presumably while a write was
  in flight. Pausing costs 12.6 ms more: libkrun's `krun_vmm_handle_pause` only queues the request
  and returns, and the helper has no way to learn that the vCPUs stopped, so the harness waited
  for the source's CPU time to stop growing. Both are crash-consistent copies: the guest's
  journal replays what was in flight. The kernel's log of no fork mentions ext4 recovery; the
  initrd's fsck may have replayed the journal before the kernel mounted it (not checked).
- **Two SSH connections over vsock hung** (`raw/fork/failure-i7-paused.txt`, and fork 0 paused of
  the second run): in each, a fork that had just answered one SSH command got no answer to the
  next connection for 60 s, while the next connection after that answered at once. That is 2 of
  about 230 fresh SSH connections the fork runs opened (5 to each fork, the rest to the source),
  both to a fork a few seconds after its first answer, both in the `paused` way. libkrun
  logged `deferring proxy removal` around them. Not traced further; the spec's way in (vsock port
  22 to a Unix socket) should be soak-tested against this before it ships.
- **The first run's command time (10.4 s) was the harness's, not the computer's.** Python
  waited for the stderr pipe of `ssh`, which its ProxyCommand (`nc -U`) held open until libkrun
  closed the vsock connection, about 5 s after the guest had answered. The guest's own journal
  shows the command finished 0.6 s after sshd answered (`raw/boot-probe/boot-0.txt`). The second
  run reads the command's output instead; `raw/fork/forks-run1.jsonl` keeps the first.

## 4: memory an idle computer gives back

`scripts/memory.sh` boots a fresh clone of the base disk (8 vCPUs, 8 GiB, no network) once per
arm and scenario, waits 60 s, then samples the helper's memory on the Mac and the guest's
`/proc/meminfo`. Every number below is the kernel's `phys_footprint` for the process that holds
the guest's memory (`proc_pid_rusage`, `scripts/mem.py`): the helper for libkrun, the
framework's XPC process for Apple's. `ps` RSS is in brackets where it differs.

The arms:

- `off`: no balloon device.
- `default`: `krun_balloon_device_new` with free page reporting in its default mode, which
  `madvise(MADV_FREE)`s the pages the guest reports.
- `replace`: the same with `krun_balloon_device_set_free_page_reporting_mode(REPLACE)`: libkrun
  maps guest RAM in 2 MiB blocks and replaces each reported block with fresh memory
  (`map_fresh_blocks` in `src/libkrun/src/vmm/macos/vstate.rs`, upstream since 1 November 2026).
- `avf`: Apple's Virtualization framework with `VZVirtioTraditionalMemoryBalloonDeviceConfiguration`,
  the only balloon it has, left alone.
- `avfballoon`: the same, and the Mac sets the balloon's target to 2 GiB 5 s after the free (or
  at the end of the work), as a host that drives the balloon would.

The scenarios:

- `touch`: the guest writes every page of 4 GiB of anonymous memory, holds it 10 s, frees it.
- `touchdrop`: the same, with `sync; echo 3 > drop_caches` right after the free.
- `work`: Git's `make -j8` then `npm ci --offline` of 618 packages, then idle with no
  `drop_caches`, sampled at 0, 10, 30, 60, 180 and 300 s; then `drop_caches` and samples 10, 30
  and 60 s after it. This is the measure `memory-given-back` defines.

Every figure is a median MiB of `phys_footprint`; `ps` RSS in brackets where it differs by
more than a few MiB. `raw/analysis-memory.txt` has every sample, by round; the load average
before the samples was 2.7 to 17.0 (median 5.6).

**4 GiB touched and freed**, one boot per arm and scenario (round 1):

| Arm | Idle | 4 GiB held | 5 s after the free | 60 s | 180 s | Given back at 60 s |
|---|---|---|---|---|---|---|
| `off` | 1,845 | 5,868 | 5,868 | 5,868 | 5,868 | 0 |
| `default` | 1,778 | 5,776 | 5,777 | 5,777 | 5,715 [2,076] | 0 |
| `replace` | 1,709 | 5,770 | **1,712** | 1,712 | 1,712 | **4,058** |
| `avf` | 1,359 [1,831] | 5,389 [5,859] | 5,389 [5,859] | 5,389 | 5,389 | 0 |
| `avfballoon` | 1,339 [1,808] | 5,383 [5,850] | 5,383, then the target set to 2 GiB | 7,234 [4,656] | 7,234 [4,658] | −1,851 |
| `off`, with `drop_caches` | 1,825 | 5,861 | 5,863 | 5,866 | 5,866 | 0 |
| `default`, with `drop_caches` | 1,746 | 5,764 | 5,767 | 5,768 | 5,770 | 0 |
| `replace`, with `drop_caches` | 1,668 | 5,728 | 2,153 | 1,644 | 1,646 | 4,084 |

**Git `make -j8` and `npm ci`, then idle**, two boots per libkrun arm (round 1 / round 2), one per
framework arm:

| Arm | Idle before | End of the work | 10 s | 60 s | 300 s | 60 s after `drop_caches` |
|---|---|---|---|---|---|---|
| `off` | 1,831 / 1,845 | 4,771 / 4,760 | 4,771 / 4,760 | 4,771 / 4,761 | 4,771 / 4,761 | 4,772 / 4,763 |
| `default` | 1,746 / 1,786 | 4,602 / 4,712 | 4,602 / 4,712 | 4,602 / 4,712 | 4,602 / 4,712 | 4,604 / 4,714 |
| `replace` | 1,659 / 1,655 | 4,651 / 4,609 | 3,913 / 3,886 | 3,831 / 3,812 | **3,832 / 3,812** | 2,450 / 2,240 |
| `avf` | 1,358 [1,829] | 3,324 [4,077] | 3,324 | 3,324 | 3,324 [4,077] | 3,324 [4,080] |
| `avfballoon` | 1,365 [1,841] | 3,321 [4,083], then the target set to 2 GiB | 8,207 [8,967] | 8,207 | 8,208 [8,970] | 8,208 [8,974] |

At 300 s every guest had 6.2 GiB free and 1,172 MiB of page cache. The build took 7.8 s in each
libkrun arm in round 2 (load 5.3 to 7.3); round 1's 15.4 s for `default` and 9.6 s for `replace`
ran at loads of 16.7 and 6.4.

What the numbers say:

- **Only `replace` gives memory back.** 5 s after the guest freed 4 GiB, the helper's footprint
  was back at its idle level: 4,058 MiB of the 4,061 MiB the guest had taken (4,084 MiB with `drop_caches`) given back. `default` and `off` gave back nothing
  in 180 s, with or without `drop_caches`. The spec's table calls `krun_balloon_device_new` "with
  free page reporting" and stops there: on a Mac that is `default`, which does nothing. The call
  `krun_balloon_device_set_free_page_reporting_mode(KRUN_FREE_PAGE_REPORTING_MODE_REPLACE)` must
  be in it. `L2`'s target (3 GiB back within a minute of freeing 4 GiB) is met with `replace`, not
  without it.
- **Why `default` fails.** It calls `madvise(MADV_FREE)` on the reported pages
  (`src/devices/src/virtio/balloon/macos.rs`). On macOS that leaves the pages charged to the
  process: macOS takes them only under memory pressure, and even then the footprint did not
  move (`default` at 180 s: footprint 5,715 MiB while `ps` RSS fell to 2,076 MiB). libkrun's own
  test says so (`MADV_FREE clears the modified state of the pages without marking them as
  reusable`). `MADV_FREE_REUSABLE`, which macOS's malloc uses, would lower the footprint, but
  needs `MADV_FREE_REUSE` before each page is used again, which a VMM cannot know for a guest's
  pages; it was not tried. `replace` swaps each reported 2 MiB block for a fresh mapping
  instead, which frees it at once.
- **After real work, most of what the guest freed stays on the Mac.** With `replace`, the build and `npm ci` raised the footprint from
  1,657 MiB to 4,630 MiB; after 300 idle seconds it held 3,822 MiB (3,832 and 3,812 in the two
  rounds): about 800 MiB given back, while the guest had 6.2 GiB free. Free page
  reporting returns only memory the guest holds free, in whole 2 MiB blocks. After a build,
  Linux keeps what it read and wrote as page cache, which is not free (1,039 MiB of it in the
  diagnostic run below), and what it did free is partly in blocks smaller than 2 MiB. Dropping the
  guest's caches brought `replace` down to 2,450 and 2,240 MiB, still 600 to 800 MiB above its idle level; `off` and `default` gave back nothing
  even then. So `memory-given-back`'s measure (a build, then five idle minutes, then the memory
  held) depends on a policy in the guest, not on the balloon alone.
- **The idle floor is about 1.7 GiB for an 8 GiB computer with 7.2 GiB free.** `scripts/mem-gap.sh`
  (`raw/memory-gap/mem-gap.txt`) took it apart, with `replace`, 60 s after boot: footprint
  1,671 MiB. In it: 156.5 MiB of the helper's heap, the guest's 277 MiB that Linux reserves
  (8,192 MiB less its `MemTotal`), the 685 MiB the guest uses (page cache 334 MiB and
  anonymous memory 189 MiB among it), and 108 MiB of free memory in blocks smaller than 2 MiB.
  About 440 MiB is not accounted for by these. Compacting the guest's memory changed nothing (1,666
  MiB); dropping its caches and compacting gave 1,555 MiB.
- **libkrun keeps a copy of the kernel and the initrd in the helper's heap.** The 156.5 MiB is
  exactly the kernel (69.4 MiB) and the initrd (87.1 MiB): libkrun reads each into a `Vec` and
  copies it into guest RAM (`src/libkrun/src/vmm/builder.rs`), then frees it, and macOS's malloc
  keeps the freed large blocks in its cache, dirty (`vmmap`: `MALLOC_LARGE (empty)` 156.5M
  resident, 156.5M dirty). `malloc_zone_pressure_relief` gave back 0 bytes (`--relieve-malloc`).
  The spec's target for the helper's own memory is under 64 MB. With Silo's kernel and no
  initrd the copy is the kernel's size; a patch that reads both straight into guest memory
  would remove it.
- **A guest-side reclaim closes most of the gap.** In the diagnostic run, after the same build
  and `npm ci`, the footprint was 3,542 MiB; `echo 3G > /sys/fs/cgroup/memory.reclaim` (which
  reclaimed what it could and returned an error for the rest) and `compact_memory` brought it to
  1,972 MiB within 20 s, 300 MiB above the idle floor.
- **Apple's framework gives nothing back, and driving its balloon made it hold everything.**
  Left alone, its process stayed at 5,389 MiB 180 s after the free, and at 3,324 MiB 5 minutes
  after the work. When the Mac set the balloon's target to 2 GiB, the footprint rose to 7,234 MiB
  (after the free) and to 8,207 MiB (after the work: the whole 8 GiB) and stayed there for 3 and
  5 minutes. The guest's balloon driver takes the pages it hands to the balloon from its free
  memory, Ubuntu's kernel zeroes every page it allocates (`mem auto-init: stack:all(zero), heap
  alloc:on`, read from the guest), so each of them is touched, and the framework did not give
  them back to macOS in that time. Its balloon has no free page reporting: of the balloon's
  own feature bits, the guest saw only 0 (must tell host) and 2 (deflate on out of memory)
  (`raw/memory/balloon-avf*.txt`).
- **The two VMMs do not count alike.** The framework's process holds less idle (1,339 to 1,365
  MiB, RSS 1,808 to 1,841, against libkrun's 1,655 to 1,845) and grew less during the same work
  (+1,966 MiB of footprint and +2,248 of RSS, against +2,920 to +2,990 for libkrun). Its RSS is
  above its footprint, so part of its guest memory is not charged to that ledger. This report did
  not find why libkrun's process grew more for the same guest work.
- **Measure `phys_footprint`, not RSS and not `footprint`'s summary.** `ps` RSS leaves out
  compressed pages and moved without the footprint (above); `footprint -p` printed
  `Footprint: 1425 MB` for the helper while the kernel's ledger, which the same command prints
  as `phys_footprint`, said 3,699 MB: its walk of the regions misses guest memory mapped into the
  hypervisor.

## 5: the computer's disk against the Mac's APFS

`scripts/disk.sh` runs, each round, one fresh boot per libkrun sync mode and one run on the Mac,
in an order that rotates every round, and in each, twice: the two microbenchmarks of
`scripts/disk.py` (the same Python in the computer and on the Mac) and the jbd2 benchmark's
workloads (`guest-bench.sh` in the computer, `scripts/host-bench.sh` on the Mac). 6 rounds, so 12 runs of each benchmark per arm.
The 1-minute load average before the runs was 4.4 to 15.1 (median 7.0 to 8.1 per arm; every run's
is in `raw/disk/runs.jsonl`). `scripts/analyze.py disk` prints every figure below
(`raw/analysis-disk.txt`).

The sync modes are libkrun's `krun_block_device_set_sync_mode` (`include/libkrun.h`), and do on a
Mac (`imago` 0.2.6, `src/file.rs`):

| Mode | What a guest flush does on the Mac | Survives |
|---|---|---|
| `full` (the spec's) | `fcntl(F_FULLFSYNC)`: the drive writes its cache to flash | a power cut |
| `relaxed` (libkrun's default) | `fsync()`: the data reaches the drive, which may still hold it in its cache | a crash of the helper or of macOS; not a power cut |
| `none` | nothing: the device does not offer flushes, so the guest never sends one | a crash of the helper only once macOS has written the pages on its own |

The benchmarks:

- `seq`: 1 GiB in 1 MiB writes of random data, then one sync. In the computer with `O_DIRECT`
  and `fsync`; on the Mac with `F_NOCACHE` and either `fsync` or `F_FULLFSYNC`.
- `rand4k`: 2,000 writes of 4 KiB at random places in a 256 MiB file written beforehand, each
  synced. In the computer with `O_DSYNC` (ext4 sends the disk a flush after each); on the Mac
  with `fsync` or `F_FULLFSYNC` after each.
- `build` (Git `make -j8`; GCC 15 in the computer, Apple clang 21 on the Mac), `checkout` (four
  switches between Git v2.0.0 and v2.47.0), `npmci` (`npm ci --offline`, 618 packages: npm 9 on
  Node.js 22 in the computer, npm 11 on Node.js 26 on the Mac), `smallfiles` (8 jobs make 50,000
  files of 1 to 3 KiB, `sync`, `rm -rf`, `sync`) and `docker` (`docker build --no-cache` of a
  2,689-file context, the computer only). Each ends with `sync`, inside the time. On the Mac,
  `sync` does not send `F_FULLFSYNC`; in the computer under `full`, it does.

Medians over 12 runs, with the worst run in brackets. With 12 runs, the nearest-rank p95 and
p99 are the worst run, so they are not repeated. Throughput: higher is better; seconds: lower is
better.

| Benchmark | `full` | `relaxed` | `none` | Mac |
|---|---|---|---|---|
| `seq`, MB/s | 1,104 (757) | 1,488 (728) | 5,907 (304) | 3,115 (1,625) with `F_FULLFSYNC`; 3,553 (953) with `fsync` |
| `rand4k`, writes/s | 219 (211) | 10,788 (2,894) | 20,480 (5,489) | 232 (104) with `F_FULLFSYNC`; 24,882 (4,419) with `fsync` |
| `build`, s | 7.85 (8.10) | 7.94 (11.82) | 7.94 (8.44) | 7.41 (7.72) |
| `checkout`, s | 0.94 (1.08) | 1.00 (1.25) | 0.95 (1.10) | 2.21 (4.40) |
| `npmci`, s | 5.96 (6.92) | 5.93 (8.33) | 5.65 (6.16) | 3.72 (4.03) |
| `smallfiles`, s | 0.78 (0.99) | 0.75 (1.11) | 0.63 (0.84) | 7.65 (8.53) |
| `docker`, s | 4.47 (5.02) | 2.46 (3.66) | 2.26 (2.58) | not run |

The computer against the Mac, paired by round (the round's median in the computer over the
round's median on the Mac; the median of the 6 ratios, then the lowest and highest). For seconds,
above 1 is slower in the computer; for MB/s and writes/s, below 1 is slower.

| Computer | Mac | `full` | `relaxed` | `none` |
|---|---|---|---|---|
| `seq` | `seq` with `F_FULLFSYNC` | 0.36 [0.34, 0.40] | 0.44 [0.27, 0.58] | 1.62 [0.62, 3.03] |
| `rand4k` | `rand4k` with `F_FULLFSYNC` | 0.94 [0.93, 1.34] | 46 [20, 52] | 88 [27, 112] |
| `rand4k` | `rand4k` with `fsync` | 0.01 [0.00, 0.04] | 0.35 [0.14, 1.92] | 0.81 [0.45, 3.82] |
| `build` | `build` | 1.05 [1.02, 1.07] | 1.06 [1.03, 1.45] | 1.07 [1.02, 1.08] |
| `checkout` | `checkout` | 0.41 [0.30, 0.49] | 0.44 [0.29, 0.48] | 0.41 [0.29, 0.49] |
| `npmci` | `npmci` | 1.61 [1.51, 1.75] | 1.63 [1.56, 2.10] | 1.53 [1.48, 1.59] |
| `smallfiles` | `smallfiles` | 0.11 [0.09, 0.11] | 0.10 [0.09, 0.12] | 0.09 [0.07, 0.10] |

- **Under `full`, a synced write costs what it costs on the Mac.** 219 synced 4 KiB writes a
  second in the computer against 232 with `F_FULLFSYNC` on the Mac (0.94): each waits for the
  drive's flush, about 4.3 ms, and libkrun adds almost nothing. Against plain `fsync` on the Mac,
  which does not flush the drive, the computer is 100 times slower; that is the price of
  durability, not of the virtual machine.
- **Large writes are about a third of the Mac's.** 1 GiB with `O_DIRECT` and one flush ran at
  1,104 MB/s under `full` against 3,115 MB/s on the Mac (0.36). `none` reaches 5,907 MB/s only
  because nothing is flushed: the data is still in macOS's cache when the time stops.
- **The workloads do not care about the sync mode, except Docker.** Paired by round, `full`
  against `relaxed`: build 0.99, checkout 1.01, `npm ci` 0.99, small files 1.07, and `docker
  build` 1.83 (4.47 s against 2.46 s): Docker's layer commits sync, and each sync costs a drive
  flush under `full`.
- **Against the Mac's own APFS, the computer is faster at metadata and slower at `npm ci`.** Git's
  four checkouts took 0.41 of the Mac's time and the 50,000 small files 0.10: the Mac took 7.65 s
  to create, sync, delete and sync them on APFS, the computer 0.78 s on ext4 (this report did not
  split APFS's share from `sync`'s). `npm ci` took 1.6
  times the Mac's; the two do not run the same npm (9 on Node.js 22 against 11 on Node.js 26), so
  part of that is npm, not the disk. The build took 1.05 times the Mac's with a different
  compiler (GCC 15 against Apple clang 21). These four compare a developer's task on each, not the
  disks alone.
- **The spec's `full` costs nothing measurable on the work except Docker's builds.** Its cost is
  in synced writes (219 a second), which a database or a package manager that syncs each file
  would feel. `relaxed`, libkrun's default, keeps the data through a crash of the helper or of
  macOS but not a power cut.

## For the plan

Nothing here was written in `plan/`. What the owner may want to change, each with the case that
shows it:

- **`2-main-runs.md`'s table of calls must set the balloon's mode.** It lists
  `krun_balloon_device_new` "with free page reporting". On a Mac that alone gives nothing back
  (`default`: 0 MiB of 4 GiB in 3 minutes). Add
  `krun_balloon_device_set_free_page_reporting_mode(KRUN_FREE_PAGE_REPORTING_MODE_REPLACE)`, and
  a check in the helper's log that RAM was mapped in 2 MiB blocks (libkrun falls back to
  `default` with a warning if it cannot). `linux-vm-engine`'s note "since v1.19.8, reclaimed
  memory is returned to macOS" holds only in that mode on libkrun 2.0's `main` (1.19.8 was not
  tried).
- **`memory-given-back` cannot be met by the balloon alone.** Its measure is a build, then five
  idle minutes. With `replace`, that leaves 3.8 GiB held for an 8 GiB computer that idles at
  1.66 GiB, because the guest keeps the build's files as page cache. Proposed: when a Linux
  computer has been idle for some minutes, Silo runs a reclaim inside it,
  `echo <bytes> > /sys/fs/cgroup/memory.reclaim` then `echo 1 > /proc/sys/vm/compact_memory`. In
  the diagnostic run, that took the footprint from 3,542 to 1,972 MiB within 20 s. Its cost (the
  next build reads its files from the disk again) is to be measured with the target.
- **Silo's libkrun patches should load the kernel (and an initrd) straight into guest memory.**
  libkrun reads each into a heap buffer, frees it, and macOS keeps it charged to the helper: 156.5
  MiB per computer here, against the spec's target of under 64 MB for the helper beyond its
  guest. Asking malloc to give it back did not work.
- **The console goes to a pseudo-terminal, not a file.** `2-main-runs.md` says hvc0 goes to
  `console.log`. With a file, libkrun writes hvc0 into its own log instead; the helper should open
  a pseudo-terminal for the default console and copy from it.
- **A resume should set the guest's clock.** After a pause, the guest's wall clock is late by the
  pause's length (4 s late after a 4 s pause), and a closed computer has no network time.
- **Forks can clone the live disk.** A live `clonefile()` took 0.1 to 80 ms and every fork booted
  with what the source had synced. Pausing first adds 13 ms, and libkrun gives no signal that the
  pause took effect (`krun_vmm_handle_pause` only queues it), which a memory snapshot later will
  need. The fork's identity on the kernel's command line plus a unit for the host key costs 8 to
  21 ms of the boot. The fork's time is the boot (5.3 s, 2.0 s of it Ubuntu's initrd, which Silo's
  kernel does without).
- **The way in over vsock needs a soak test.** 2 of about 230 fresh SSH connections hung for
  60 s, both just after a fork's first answer. A computer whose SSH hangs looks dead to an agent.
- **Keep sync mode `full`.** It is what makes a synced write survive a power cut, and it cost
  nothing measurable on the build, Git, `npm ci` or the small files; it costs `docker build` 83%
  and limits synced writes to the drive's flush rate (219 a second), as on the Mac. libkrun's
  default is `relaxed`; the helper must set `full` explicitly, as the spec says.
- **Measure memory with `phys_footprint`.** `ps` RSS and `footprint`'s summary each gave a wrong
  answer here (above). The memory benchmark of `memory-handling-measured` should read
  `proc_pid_rusage`.
- **Apple's framework is no way out for memory.** It gave nothing back, and driving its balloon
  made it hold the computer's whole memory with Ubuntu's kernel.

## What was not verified

- **Silo's own kernel.** Ubuntu's kernel and initrd were used, with `root=LABEL=cloudimg-rootfs`;
  the spec's kernel has no initrd and no modules. What the guest needed here (Docker's kernel
  features, the GPIO stop key) came from Ubuntu's kernel and its modules.
- **A Linux host.** Measurements 1 to 5 on the Linux test machine with KVM were not run.
- **Silo's gvproxy and the boundary.** gvproxy was upstream v0.8.7, used only for the guest's
  network; nothing was filtered.
- **Measurement 1's stub network stack.** The guest's traffic went to gvproxy, not to a stub.
- **The pseudo-terminal console, `MADV_FREE_REUSABLE`, and a guest without `init_on_alloc`** were
  not tried.
- **Why about 440 MiB of the idle footprint is not accounted for**, and why libkrun's process grew
  about 1 GiB more than the framework's for the same work.
- **Whether a fork's journal was replayed.** No fork's kernel log mentions an ext4 recovery; the
  initrd's fsck may have replayed it.
- **Repetition.** The memory runs are one boot per arm and scenario (two for libkrun's `work`).
  The disk and fork runs have 12, and 10 or 11, per arm: their p95 and p99 are the worst run.
- **A quiet Mac.** Three other agents' builds ran beside every measure; the shared lock kept their
  timed runs apart from these, and each run's load average (2.7 to 17.0) is in its raw line.
- **What did not go to plan.** The first fork run stopped at its 15th fork on the first SSH hang;
  a session restart stopped the second after 3 forks, and it was continued from fork 2
  (`fork-cont`). The first disk run waited 5 to 8 minutes for the lock before each boot; it was
  stopped after round 1 and resumed with one hold of the lock per round. After round 2 another
  agent took the lock again within milliseconds of each release, and rounds 3 to 6 ran once the
  wait polled every 2 ms. Round 1 of the memory step was stopped twice while it waited for the
  lock (once to move it out of a shell with a time limit, once while another agent kept the
  lock), and its remaining scenarios ran later (`memory-rest`, `memory-off-work`). The peaks
  during round 1's `work` were not recorded (a bug fixed for round 2). The first fork run's
  command time was the harness's (above). No run was repeated to replace a result.

## The folders

| Path | Holds |
|---|---|
| `helper/` | `bench-helper`, the Zig helper on libkrun's C header (`zig build --release -Dlibkrun=DIR`) |
| `avf/` | `avf-runner`, the same computer on Apple's Virtualization framework (Swift), and its entitlement |
| `scripts/` | `prep-base.sh`, `guest-setup.sh` (the base disk), `vm.sh` (one computer), `lock.sh` (the shared lock), `functional.sh` (1, 3), `memory.sh`, `mem.py`, `guest-mem.sh`, `mem-gap.sh` (4), `disk.sh`, `disk.py`, `host-bench.sh` (5), `fork.py`, `boot-probe.py` (2), `analyze.py` (the tables), `run-all.sh` (the steps, in the order they ran) |
| `raw/` | What the runs printed: `setup/` (the image's hashes, the first boot), `functional/`, `memory/samples.jsonl` (one line per sample) and `memory/balloon-*.txt`, `memory-gap/`, `disk/runs.jsonl` (one line per run), `fork/forks.jsonl` and `forks-run1.jsonl` (one line per fork) and `failure-i7-paused.txt`, `fork-source.log`, `boot-probe/`, the log of each step, and `analysis-*.txt` (what `analyze.py` prints) |

## Run it

On an Apple-silicon Mac with Rust, Zig 0.17.1, Go, Swift and Homebrew's Python 3.14, from this
folder, with `B=/tmp/sb1` (Unix socket paths must stay under 104 bytes; the scripts use
`/tmp/sb1`):

```
R=$(pwd); B=/tmp/sb1
git clone https://github.com/libkrun/libkrun $B/libkrun && cd $B/libkrun && git checkout 715c1c98
git am $R/../2026-11-25-write-log/libkrun/000[12]-*.patch $R/../2026-11-29-jbd2-benchmark/libkrun/0003-*.patch
cargo build --release -p libkrun --features blk,net,ffi
mkdir -p $B/lib && cp target/release/libkrun.dylib $B/lib/libkrun.2.dylib && cp include/libkrun.h $B/lib/
install_name_tool -id @rpath/libkrun.2.dylib $B/lib/libkrun.2.dylib && codesign -s - -f $B/lib/libkrun.2.dylib
ln -s libkrun.2.dylib $B/lib/libkrun.dylib && cd $R
(cd helper && zig build --release -Dlibkrun=$B/lib --prefix $B/helper-out)
codesign -s - --entitlements ../2026-11-29-jbd2-benchmark/scripts/hypervisor.entitlements -f $B/helper-out/bin/bench-helper
mkdir -p $B/avf-out && swiftc -O -o $B/avf-out/avf-runner avf/main.swift
codesign -s - --entitlements avf/virtualization.entitlements -f $B/avf-out/avf-runner
GOBIN=$B/bin go install github.com/containers/gvisor-tap-vsock/cmd/gvproxy@v0.8.7
../2026-11-29-jbd2-benchmark/scripts/fetch-image.sh $B/img
scripts/prep-base.sh
# The Mac's side of the disk step needs npmproj/package.json and package-lock.json from the
# base disk (~/npmproj) in $B/host/npmproj before:
scripts/host-bench.sh prep
scripts/run-all.sh functional memory gap fork probe disk avf memory2
python3 -I scripts/analyze.py memory raw/memory; python3 -I scripts/analyze.py disk raw/disk; python3 -I scripts/analyze.py fork raw/fork
```

`run-all.sh` also holds the steps that resumed runs stopped by this session's restarts or by the
lock (`memory-rest`, `memory-off-work`, `fork-cont`, `disk-rest`, `disk-rest2`, `avf-short`,
`memory2-work`); what ran is in `raw/run-all*.log`.
