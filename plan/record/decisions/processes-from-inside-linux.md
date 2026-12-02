# Processes from inside, on Linux

## The choice

An agent's part, 30 November 2026 (updated with M4 Max measurements). An agent runs `npm ci` inside
a Linux computer, edits a file via `mmap`, or accidentally or intentionally kills background
processes as root.

The options:

- Built-in Silo kernel observer over a device-tree shared-memory ring (recommended). Silo already
  compiles and ships its own Linux 6.12 kernel (`linux-vm-engine`). Verified on polarzero's Mac on
  30 November 2026: +0.02% overhead on Git build (under 1% target), −1.42% median on `npm ci`,
  −0.55% combined across five workloads (against 4.6% for the old userspace probe), 0 drops across
  120 runs and at 1.18M reports/s flood, exact `gap` accounting when drain pauses, 35/35 exact ext4
  `i_sync_tid` transaction matches, catches `mmap` and `io_uring` writes, and exposes no process or
  virtio driver for root to kill or unbind. It costs maintaining a small (~525-line), strictly
  non-blocking kernel patch across LTS upgrades and gating it with KASAN/KCSAN on Linux KVM.
- Userspace `fanotify` + eBPF probe over vsock, as the earlier answer proposed. Measured 4.6% guest
  CPU on `npm ci` (nearly hitting the 5% `record-overhead-limit`), misses `mmap` writes, and can be
  stopped or spoofed by root (even accidentally).

Recommended: built-in Silo kernel observer over a device-tree shared-memory ring, staying strictly
a **report** (`source: "kernel:<computer>"`, never a `fact`), because `root` with `CAP_SYS_ADMIN`,
`bpf()` and `nf_tables` can still reach kernel bugs and macOS computers cannot run a Silo-compiled
kernel.

## polarzero's direction (29 November 2026)

polarzero chose the built-in Linux kernel observer over the userspace `fanotify` probe (too much
overhead and too easily killed, even accidentally) and asked to bring `processes-in-the-record`
into MVP so live process and in-memory file reports ship beside the outside disk facts.

## Measured on this Mac (30 November 2026)

An agent's part, 30 November 2026, from
[`research/2026-11-30-silo-kernel-benchmark/`](../../../research/2026-11-30-silo-kernel-benchmark/README.md)
on polarzero's M4 Max (reproducible Linux 6.12.119 arm64 kernel with no initrd on libkrun).

- **Overhead (8 paired rounds, 24 runs per workload, `lsm` vs `base`):**
  - Git `make -j8`: **+0.02%** (`[-1.83%, +0.73%]`, meets `<1%` target even at 95% upper bound).
  - `npm ci`: **−1.42%** (`[-4.15%, +2.32%]`, meets `<2%` target at median; interval reflects shared
    Mac noise).
  - Checkout: +1.45%; Docker build: +0.54%; 50k small files: +1.36%; all five combined: **−0.55%**
    (`[-2.51%, +1.61%]`). And `base` itself ran 3.5% faster than Ubuntu's 7.0 kernel.
- **Drops, floods and gaps:** **0 drops / 0 gaps** across all 120 workload runs (peak 8,275 of
  65,536 slots = 13% of a 4 MiB ring at 1 ms drain; 100 ms drain would need 12 MiB). Sustained
  1.18M reports/s tmpfs flood had **0 drops** (host drain thread used 2% of one core). Pausing host
  drain for 3 s cleanly dropped 3,544,085 reports without slowing the guest and emitted one exact
  `gap` matching the kernel's counters.
- **Exactness and compatibility:** 35/35 ext4 mutation records matched ext4's own `jbd2` commit
  trace (0 out of order). Covered `write`, `io_uring`, `mmap_shared`/`mmap_write`, `O_TMPFILE` +
  `linkat`, `rename_over`, `fork`/`exec`/`exit`, IPv4/IPv6 `connect`. `systemctl is-system-running`
  returned `running` (0 failed units across 39 boots); Docker 29 `check-config.sh`, `docker build`,
  bridged `docker run -p` and `docker-<id>.scope` all passed.
- **Hostile root checks (K13):** `modprobe`, `insmod`, `init_module`, `kexec_load`, `/dev/mem`,
  `/dev/port`, `/proc/kcore`, lowering lockdown, hibernate, and `/boot` overwrite + reboot all
  blocked or cleanly ignored; no platform/virtio device appeared in sysfs for the ring.

## Kernel implementation details for builders

Updated 30 November 2026 to match the verified prototype (`kernel/silo.config`,
`kernel/0001-security-silo-report-ring.patch`, `kernel/variant-coalesce-more.patch`,
`libkrun/0004`):

- **Kernel build:** Silo's Linux 6.12 LTS kernel (`kernel/silo.config`) built with
  `CONFIG_MODULES=n`, `kexec` off, `/dev/mem` and `/dev/port` off,
  `LOCK_DOWN_KERNEL_FORCE_INTEGRITY`, `RAID6_PQ_BENCHMARK=n`, `MD_AUTODETECT=n`, and Docker/systemd
  dependencies built in (`CONFIG_CGROUP_BPF`, overlayfs, namespaces, bridge, veth, nftables,
  `IP_NF_RAW`/`IP6_NF_RAW`, `BLK_DEV_DM`/`DM_MULTIPATH`, `PSI`, binfmt_misc, fuse, loop). Drop the
  legacy eBPF-probe options (`BPF_EVENTS`, `UPROBE_EVENTS`, `DEBUG_INFO_BTF`, `FANOTIFY`,
  `PROC_EVENTS`) once built without them — they are no longer needed and shrink attack surface and
  build time.
- **Transport (changed from virtio ring):** A dedicated shared-memory region outside guest RAM,
  named in the device tree (`compatible = "silo,ring"`), mapped via `memremap(MEMREMAP_WB)` at
  `core_initcall` with the node marked populated so no platform or virtio device appears in sysfs
  for root to unbind. Zero VM exits or interrupts per report; host drains locklessly every 1 ms
  (4 MiB = 65,536 slots of 64 bytes), validating geometry and bounds from host-owned config rather
  than trusting the shared header.
- **Hooks (refined from pure LSM):**
  - Process lifecycle: kernel-registered `sched_process_fork`, `_exec`, `_exit` tracepoints (not
    via tracefs). Emit 48-byte continuation records after `exec` to carry command-line arguments
    (`processes-in-the-record`), capped at a few hundred bytes, without changing the 64-byte slot
    size.
  - File mutations: VFS notification points (`fsnotify_create`/`_mkdir`/`_link`/`_delete`/`_move`/
    `_modify`/`_change`) run *after* the operation (when new files already have an inode number,
    unlike pre-op LSM hooks) across ext4, tmpfs and overlayfs, plus `do_page_mkwrite()` in
    `mm/memory.c` for ext4 shared-mmap dirtying.
  - Four built-in LSM hooks (`LSM_ORDER_LAST`): `mmap_file` and `file_mprotect` (shared writable
    mappings, the only trace tmpfs mmap leaves), `inode_post_create_tmpfile` (`O_TMPFILE`), and
    `socket_connect`.
  - Ext4 transaction id: read `i_sync_tid` on the inode via a small helper in `fs/ext4/super.c`
    (post-op, ext4 has already stopped its handle so `current->journal_info` is `NULL`).
  - Coalescing: coalesce repeated writes *and* attribute changes (`setattr`) per task, inode and
    transaction (4-entry per-task cache cut Docker build reports by a third, `108,104 -> 70,867`,
    with zero measured slowdown; a per-inode mark can catch multi-thread `npm ci` repeats if
    needed).
- **Raw block writes:** Caught by the outside `virtio-blk` write hook rather than
  `CONFIG_BLK_DEV_WRITE_MOUNTED=n`.
- **Remaining gate before shipping:** Run KASAN and KCSAN kernel builds on Linux KVM to verify
  memory safety and lockless ring concurrency, plus check `fmod_ret` BPF attachment behavior.

## Earlier notes

To find out, with how far a hostile agent can interfere with each means.

- Linux has the means: the process tree, accounting per group of processes, file events that name
  the process. Which to use, and what a hostile agent can do to each, has to be established.
- On Linux the kernel can come from outside the computer's disk. If it also refuses changes, its
  word is worth much more than a program's. It is still a report, and a rule still never reads it.
  (To find out)

## polarzero's question (20 November 2026)

Whether designing this can change the ground the films stand on. If it cannot, it belongs to the
Workshop stage.

## One means, read in the source (20 November 2026)

Where the engine serves a folder to the computer over virtio-fs, each file request already
arrives outside with the number of the process that made it, as the computer's kernel states it.
libkrun's `Context` carries `uid`, `gid` and `pid` (`src/devices/src/virtio/fs/filesystem.rs`),
and MicroSandbox serves host folders this way (`crates/filesystem/lib/backends/passthroughfs`).
The operation is seen from outside. The process number is the kernel's word.

Not checked: whether a write the kernel delays still carries its writer, and which means the
computer's kernel is built with (file events that name the process, groups of processes). Its
configuration is not on this machine.

## polarzero's direction (20 November 2026)

polarzero accepts that this research belongs to the Workshop stage, with one direction for it: as
many facts as possible, which cannot be tampered with, and as few reports as possible. A report is
used only for what can be known only from inside the computer.

## What eBPF on the process tracepoints costs (24 November 2026)

An agent's part, 24 November 2026. A probe on the `sched_process_fork`, `sched_process_exec` and
`sched_process_exit` tracepoints (BTF tracepoints, into a ring buffer) loaded in a cloud container
on Linux 6.18, without a kernel built for it. On `go build -a std`, with 2 500 forks, 680 execs and
690 exits, its reader used 0.08 s of processor time against 60 s for the build, 0.1 %. The build's
own time did not move beyond the noise of the runs. The details are in `record-speed-cost`. The
cost of the process connector and of fanotify's FID mode alone was not measured.

## In a first build with a Linux main

An agent's part, 25 November 2026, from [option B's specs](../../../research/2026-11-25-linux-main/README.md). Its step 7 builds the probe as this answer says, on a
kernel of Silo's own configuration (eBPF on tracepoints, BTF, the process connector; no modules,
no kexec, no `/dev/mem`). Under polarzero's direction of 20 November, it proposes one sentence
more: "Before the probe is relied on, a report of each exec and exit made by Silo's own kernel
through a call to the helper is measured against the same target; it cannot be stopped by root
inside without a kernel exploit, and where it meets the target it replaces the probe for starts and
exits." The case: an agent with root stops the probe, then deletes a folder; the record has a
silent source and file facts with no process behind them.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-vm-kernel-patches-exploit-audit` and
`research/2026-12-01-vm-kernel-wave2-counter-audit` (on their audit branches, not yet on `main`).

- Process serials "never reused within a boot" hold for 2^32 processes: 12 hours at 100,000 forks a
  second. Proposed: "a 64-bit count; a process past 2^32 - 1 gets no serial, and its chain of
  creators shows a gap".
- The notes say raw block writes are "caught by the outside virtio-blk write hook rather than
  `CONFIG_BLK_DEV_WRITE_MOUNTED=n`". The hook sees every raw write, but the tap cannot tell root's
  journal or metadata blocks from jbd2's: a rename by a directory block rewritten in place left no
  fact. Proposed: set the option, and boot from a filesystem on the whole disk, since the option
  leaves `/dev/vda` writable when the root is `/dev/vda1` (shown on Linux 7.0). `computer-image`
  then keeps one filesystem as the computer's disk.
