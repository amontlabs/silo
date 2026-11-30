# Silo's own Linux kernel and its report ring, built and measured on this Mac

An agent's work, 30 November 2026. Until today every Linux computer booted on polarzero's Mac ran
Ubuntu 26.04's own kernel and initrd. MVP and `processes-from-inside-linux` both rest on a kernel
that Silo builds itself: Linux 6.12 long-term, no modules, no kexec, no `/dev/mem`, lockdown on,
and everything Ubuntu, systemd and Docker need built in, so that no initrd is needed.
`processes-from-inside-linux` adds a small observer built into that kernel, which writes reports
of processes, file changes and connects into a ring the host reads. This folder builds both
kernels, boots Ubuntu 26.04 with them on libkrun, and measures boot time, systemd and Docker,
what root inside can do, and what the reports cost. It changes no verdict and writes nothing in
`plan/`.

## The answer

**Silo's own kernel works on Apple Silicon, boots faster than Ubuntu's, and the report ring met
the decision's targets wherever this Mac could measure them.**

- **The kernel.** Linux 6.12.119 with `kernel/silo.config`: no modules, no kexec, no `/dev/mem`,
  no `/dev/port`, lockdown `integrity`, built reproducibly in an Ubuntu computer on this Mac. It
  boots Ubuntu 26.04 straight from `/dev/vda1` with no initrd. The fragment as written on 25
  November did not build; `kernel/silo.config` has what it took, each line with its reason.
- **Boot.** A cold boot from a fresh disk clone answers `ssh true` in 4.23 s, against 5.01 s for
  Ubuntu's kernel and initrd (paired over 8 rounds: 0.76 s sooner, 95% interval 0.60 to 0.89 s).
  With twelve Ubuntu units masked that a Silo computer does not need, 2.79 s against 5.00 s.
  The kernel's own part went from 1.15 s to 0.19 s by turning off a raid6 benchmark and MD's
  autodetect.
- **systemd and Docker.** `running` with no failed unit on every one of 39 boots. Docker 29
  builds with `--no-cache`, runs containers on the bridge with a published port and a way out,
  and puts each in a `docker-<id>.scope`; its `check-config.sh` finds nothing necessary missing.
- **Root inside (K13).** No module loads, no kexec, no `/dev/mem`, `/dev/port` or `/proc/kcore`,
  lockdown cannot be lowered, and after root overwrote `/boot` and rebooted, the host booted its
  own kernel again. On Ubuntu's kernel, root loaded a module, `kexec`-loaded a kernel, and
  oopsed the kernel by reading `/dev/port`.
- **Stop and memory.** libkrun's stop key powered off every boot cleanly (exit status 0, 1.0 to
  1.3 s). The balloon's free page reporting is enabled at boot (`Free page reporting enabled`).
- **The report ring** (`lsm`): a 64-byte record per process start, exec and exit, file change,
  mapping and connect, written by the kernel into 4 MiB of shared memory outside the computer's
  RAM, which the host reads in place. Against the same kernel without it, paired over 8 rounds:
  the Git build +0.02% (95% interval −1.83% to +0.73%; target under 1%), `npm ci` −1.42% (−4.15%
  to +2.32%; target under 2%, met at the median, interval wider than the target), the five
  workloads together −0.55%. 0 drops in 120 runs; a flood of 1.18 million reports a second
  dropped nothing; a host that stopped reading got one exact `gap` and the computer did not slow.
  Every ext4 report's journal transaction matched ext4's own commit trace.
- **What I would change in the decision's wording**, with the cases below: a shared region named
  in the device tree instead of a virtio ring; the inode's `i_sync_tid` instead of
  `current->journal_info`; VFS notification points instead of LSM hooks for files; coalescing for
  attribute changes too (a Docker build loses a third of its reports); and a place for the command
  line, which `processes-in-the-record` wants and a 64-byte record cannot hold.

## What ran

Everything ran on polarzero's Mac: an M4 Max (12 performance and 4 efficiency cores, 64 GB),
macOS 26.5. Three other agents ran their own benchmarks on it at the same time. The timed loops
took turns through a shared lock (`/tmp/silo-bench-measure.lock`); each run records the Mac's load
average.

- **libkrun** at `main` of 23 November 2026 (715c1c98) with the write log's `0001` and `0002`, the
  jbd2 benchmark's `0003`, and this folder's `0004` (the ring), built in `/tmp/sb3` and run through
  `silo-boot` (`launcher/`), signed with the Hypervisor entitlement. `silo-boot` adds what Silo's
  helper adds (`2026-11-25-linux-main/2-main-runs.md`): the root disk, vsock with SSH on port 22,
  the network through gvproxy 0.9.0, entropy, the balloon with free page reporting, and libkrun's
  stop key (`shutdown_support`). No block hook is set.
- **The computer.** Ubuntu 26.04's arm64 cloud image, checked against Ubuntu's `SHA256SUMS`, grown
  to 24 GiB, with 8 processors and 8 GiB. Its first boot ran cloud-init with Ubuntu's own kernel;
  then the 29 November benchmark's `guest-prep.sh` installed the workloads (Docker 29.1.3,
  Node.js 22.22.1, GCC 15.2) and turned background jobs off. Every boot below starts from a fresh
  APFS clone of that disk. Its first workload run failed: Git's build needs `zlib.h`, which that
  script does not install. `zlib1g-dev` was added before the workload benchmark (after the boot
  benchmark, which it does not touch), from `ports.ubuntu.com` with the SHA-256 of Ubuntu's
  package index, because `archive.ubuntu.com` did not answer from this Mac that afternoon.
  `scripts/prep-base.sh` now installs it.
- **Three kernels ("arms").**
  - `ubuntu`: Ubuntu's own 7.0.0-43-generic and its initrd, as the 29 November benchmark booted
    them, with `root=LABEL=cloudimg-rootfs ro console=hvc0`.
  - `base`: Silo's 6.12.119, no initrd, Silo's command line.
  - `lsm`: Silo's 6.12.119 with the report ring, and a 4 MiB ring from the host.
  - `lsmnc`, in one run only: `lsm` with `silo_coalesce=0`, which reports every write.
  - `lsm2`, in one run only: `lsm` built with `kernel/variant-coalesce-more.patch`.

## The kernel

- **Source.** Linux 6.12.119, the newest 6.12 long-term release on kernel.org (23 November 2026).
  `linux-6.12.119.tar.xz` has SHA-256
  `143b287965acb9e270095b95894e59e2eba306d7e1f6b260d4ba74fca70c0333`, the value in kernel.org's
  `sha256sums.asc` (its PGP signature was not checked).
- **Where it is built.** In a throwaway Ubuntu 26.04 arm64 computer on libkrun on this Mac, with 10
  processors and 12 GiB (`scripts/kb.sh`): Ubuntu's GCC 15.2.0-16ubuntu1, binutils 2.46 and pahole
  1.31. OrbStack was stopped and this Mac has no cross-compiler, so a Linux computer of our own was
  the clean way. `kernel/build.sh` does the rest: the arm64 `defconfig`, `kernel/silo.config` merged
  over it, and a check that kconfig dropped none of the fragment's lines. The build time and user
  are fixed (`KBUILD_BUILD_TIMESTAMP=2026-11-30`, `silo@kit`).
- **Two kernels from one patched tree.** `base` has `CONFIG_SECURITY_SILO` off, so the report hooks
  compile to nothing. `lsm` adds `kernel/silo-lsm.config`, which turns it on. A full build takes
  229 to 348 s; a change to the report code alone rebuilds in 45 s.
- **Reproducible.** A second clean build of `base`, from a freshly extracted and patched tree, gave a
  bit-identical `Image`: SHA-256 `e5ca542e236cd65bc59e3015ef271979030906aed11dda6e4b9e2a314bd46e8a`.
  The `lsm` `Image` used below is `c720d36d2271e22d388cdcef15a3aa45bdf345f6759379a6b5324cdd75368634`
  (not built twice). Both came from the same compiler in the same Ubuntu image; another compiler
  gives another `Image`.
- **Size.** The uncompressed `Image` is 93 MB, most of it the many drivers of the arm64 `defconfig`.
  libkrun copies it into the computer's memory before the first instruction.
- **No initrd.** Both kernels mount `/dev/vda1` themselves. The command line, which the host sets
  and the computer cannot change:
  `root=/dev/vda1 rootfstype=ext4 rw console=hvc0 init=/lib/systemd/systemd lsm=landlock,lockdown,yama,bpf lockdown=integrity`.

`kernel/silo.config` starts from `2026-11-25-linux-main`'s fragment. Its build script would have
stopped at the first try: kconfig dropped two of its lines. What changed, each line marked in the
file:

| Change | Why |
|---|---|
| `FTRACE=y`, `UPROBE_EVENTS=y`, `FUNCTION_TRACER` off | `TRACEPOINTS` and `BPF_EVENTS` cannot be set on their own: something must select them, and the arm64 `defconfig` turns the tracing menu off. No function tracer and no kprobes come with it |
| `DEBUG_INFO_REDUCED` off | The arm64 `defconfig` reduces debug information, and BTF cannot be made from reduced information |
| `IPV6`, `FUSE_FS`, `BINFMT_MISC`, `IP6_NF_*`, `IP_NF_MANGLE`, `NETFILTER_XT_MARK`, `NETFILTER_XT_NAT`, `NFT_CT`, `CGROUP_SCHED`, `CFS_BANDWIDTH`, `KEYS` | The arm64 `defconfig` builds these as modules, or not at all. With `MODULES` off a module becomes nothing, so each must be said `y`. (`BLK_DEV_LOOP`, which the brief named, is already built in) |
| `IP_NF_RAW`, `IP6_NF_RAW`, and `NFT_FIB_*`, `NETFILTER_XT_TARGET_REDIRECT`, `BLK_DEV_THROTTLING`, `CGROUP_NET_PRIO`, `VXLAN`, `IPVLAN`, `DUMMY` | Docker 29's `check-config.sh` calls the raw tables "generally necessary"; the rest are its optional items for its own networks |
| `BLK_DEV_DM`, `DM_MULTIPATH` | Ubuntu's `multipathd.service` failed without them, and systemd said `degraded` |
| `PSI` | `systemd-oomd` and Ubuntu's units read `/proc/pressure` |
| `RAID6_PQ_BENCHMARK` off, `MD_AUTODETECT` off | Boot time. In a 1.15 s kernel boot, the log showed 0.62 s of raid6 algorithm benchmarks, and 0.44 s between MD's "waiting for all devices before autodetect" and the root mount. With both off, the kernel's part is 0.19 s; each was not measured alone |
| `LOCK_DOWN_KERNEL_FORCE_INTEGRITY` | Lockdown even if a command line ever leaves it out |
| `DEVPORT` off | No `/dev/port` either. Lockdown already refuses it, but on Ubuntu's kernel without lockdown, root reading it oopsed this Mac's guest kernel (`raw/hostile/ubuntu-dev-port-oops.txt`) |

`STRICT_DEVMEM`, which the brief asked for, depends on `DEVMEM`. With `DEVMEM` off there is no
`/dev/mem` to restrict, so kconfig cannot set it; the kernel is stricter without it.

## The report ring

Built into the `lsm` kernel by `kernel/0001-security-silo-report-ring.patch` (525 lines added,
1 removed: `security/silo/silo.c`, `include/linux/silo.h`, and one or two lines in each place that
calls it), with libkrun's side in `libkrun/0004-…patch` (102 lines).

### How the host gives the ring, and reads it

libkrun's `0004` adds `VmmBuilder::silo_ring(bytes)`. It places a region of guest memory after the
computer's RAM, among libkrun's shared memory regions, and describes it in the device tree:

```
silo-ring@2c0000000 {
	compatible = "silo,ring";
	reg = <0x2 0xc0000000 0x0 0x408000>;
};
```

The region is not RAM to the computer. At boot (`core_initcall`), the kernel finds the node, maps
the region with `memremap(MEMREMAP_WB)`, resets it, and starts writing. The host reads it in place
through `Vmm::silo_ring()`, which returns its address in the host process. Nothing crosses to the
host per report: no exit, no interrupt, no queue. A thread of `silo-boot` (`launcher/src/ring.rs`)
drains it every millisecond when it is empty, and without pause when it is not.

- **No device and no driver.** There is nothing to unbind in sysfs, nothing to reset, and the
  kernel marks the node populated, so no platform device appears for root to bind another driver
  to (checked: `ls /sys/bus/platform/devices` shows none). A virtio device with a shared memory
  region would be the form to upstream, but it brings a driver that root can unbind.
- **The host trusts nothing in it.** The ring is guest memory, which a guest kernel can write at
  any time. The host takes the ring's geometry from the size it chose, not from the header, and
  checks every index and kind before use.

### The layout

| Offset | What |
|---|---|
| 0 | Magic `SILORNG1`, version, record size (64), slot count, epoch (the boot), whether writes are coalesced |
| 128, 256, 384 | On cache lines of their own: the producers' `head` (next sequence number); the drop counters; the host's `tail` (first sequence number not consumed) |
| 4096 | 64 blocks of 256 bytes, one per CPU: records written by kind, writes coalesced, reports dropped, the most slots in use a producer saw |
| 32768 | The slots: 65,536 records of 64 bytes (4 MiB) in this benchmark |

A producer reserves sequence number `s` by moving `head` from `s` to `s + 1` with a
compare-and-swap, only while `s - tail` is less than the slot count. It writes the record into slot
`s mod count`, then stores `s + 1` into the record's first word with release semantics. The host
reads slot `tail` while that word equals `tail + 1`, then moves `tail`. Preemption is off between
the reservation and the store, so a slot is never left half written for long. When the ring is
full, the report is dropped, the kernel adds one to its drop counters and moves on: it never
waits. The next record written carries the number of reports dropped just before it, which the
host turns into a `gap`.

A record, 64 bytes:

| Field | Meaning |
|---|---|
| `commit` | sequence number + 1, written last |
| `ts` | `CLOCK_MONOTONIC`, ns |
| `kind`, `flags` | what happened; `thread` (a thread, not a process), `dir` |
| `drops` | reports dropped just before this one |
| `pid`, `tgid` | the acting thread and its process, in the initial pid namespace |
| `ino`, `gen`, `dev` | the inode, its `i_generation`, its filesystem as `st_dev` |
| `tid` | on ext4, the jbd2 transaction that holds the change; 0 elsewhere |
| `aux32`, `aux` | per kind: the directory's inode, the parent process, the exit status, the address and port |

### The hooks

| Kind | Where | When |
|---|---|---|
| `fork`, `exec`, `exit` | the `sched_process_fork`, `_exec`, `_exit` tracepoints, probes registered by the kernel itself | after the fact |
| `create`, `link`, `unlink`, `rename`, `rename_over` | `fsnotify_create`, `_mkdir`, `_link`, `_delete`, `_move` in `include/linux/fsnotify.h` | after the change, before fsnotify's own "nobody watches" shortcut |
| `write` | `fsnotify_modify`: `write(2)`, `writev`, `splice`, `copy_file_range`, `fallocate`, io_uring writes | after the write; regular files only |
| `setattr` | `fsnotify_change`, for size, mode, owner and modification time | after the change |
| `mmap_write` | `do_page_mkwrite()` in `mm/memory.c`: a page of a shared file mapping made writable | after the filesystem accepted it |
| `mmap_shared` | LSM `mmap_file` and `file_mprotect`: a file mapped shared and writable | before; on tmpfs this is the only trace a mapped write leaves |
| `tmpfile` | LSM `inode_post_create_tmpfile` (`O_TMPFILE`); its later `linkat` gives `link` | after |
| `connect` | LSM `socket_connect`, IPv4 and IPv6 | before the protocol runs |

Three choices differ from the decision's wording, each for a reason found in the source:

- **Most file hooks are not LSM hooks.** LSM hooks run before a change, when a new file has no
  inode number yet. The VFS notification points run after it, on every filesystem (ext4, tmpfs,
  overlayfs). The LSM still carries the hooks that only it has, and each task's small cache.
- **The transaction comes from `i_sync_tid`, not from `current->journal_info`.** After the change,
  ext4 has already stopped its handle, so `current->journal_info` is empty. The handle left its
  transaction in the inode's `i_sync_tid`; a 10-line function in `fs/ext4/super.c` reads it.
- **Repeated writes are coalesced.** A task's write, or page made writable, to the same inode,
  generation, device and transaction as one of its last two is counted, not reported. The second
  entry is there because a write through overlayfs gives two reports, one per filesystem. A boot
  parameter, `silo_coalesce=0`, turns it off; the `lsmnc` arm measures it.

Nothing can turn the reports off once the kernel has booted. The LSM is `LSM_ORDER_LAST`, which
the kernel enables whatever `lsm=` says. The tracepoint probes are registered by the kernel, not
through tracefs. There is no sysfs, securityfs or module parameter, and no process to stop.

## Cold boot

`scripts/boot-bench.py 8 raw/boot`: 8 rounds; in each round one boot per kernel, in an order that
rotates every round, each from a fresh APFS clone of the base disk, with the network and every
device above. Times are from the start of `silo-boot` on the host, in milliseconds. The Mac's load
average was 4.6 to 8.0. `scripts/boot-analyze.py` prints the tables from `raw/boot/boots.jsonl`
(`raw/boot/analysis.txt`); every console is in `raw/boot/console.tar.zst`.

| Kernel | machine built | SSH banner | first `ssh true` | `is-system-running` returns | power-off by the stop key |
|---|---|---|---|---|---|
| `ubuntu` (kernel + initrd) | 31 | 4,556 (4,500 to 4,581) | 5,008 (4,938 to 5,066) | 5,100 | 0.98 s |
| `base` (no initrd) | 19 | 2,268 (2,241 to 2,437) | 4,228 (3,870 to 4,670) | 4,342 | 1.26 s |
| `lsm` (no initrd, ring) | 19 | 2,268 (2,248 to 2,288) | 4,302 (3,852 to 4,653) | 4,418 | 1.20 s |

Medians over 8 boots, with the range. "Machine built" is libkrun's setup, the kernel and initrd
copied into memory included. The SSH banner is the first moment the guest's `sshd` answers on
vsock port 22. The first `ssh true` is a login that ran a command, retried every 10 ms.

- **Against Ubuntu's kernel, paired by round:** `ssh true` comes 761 ms sooner with `base` (95%
  interval 602 to 888 ms) and 661 ms sooner with `lsm` (599 to 984 ms). The banner comes 2.29 s
  sooner: without an initrd, systemd starts 2 s earlier.
- **`lsm` against `base`:** +175 ms for `ssh true`, 95% interval −336 to +258 ms. The ring adds
  nothing to a boot that these runs can tell apart.
- **Inside, by `systemd-analyze`:** the kernel phase is 193 ms (`base`) and 198 ms (`lsm`); before
  two lines of the fragment changed it was 1.15 s (raid6 benchmark and MD autodetect, above).
  Ubuntu's kernel takes 184 ms and its initrd 1,988 ms.
- **All 24 boots reached `running`, with no failed unit.**
- **Every stop by libkrun's key (`shutdown` on the control socket) ended in a clean power-off**:
  `silo-boot` exited with status 0 within 0.97 to 1.31 s. `HandleRebootKey=poweroff` and the
  `PL061` GPIO key work with Silo's kernel as with Ubuntu's.

### How fast a cold boot can get

After `ssh true` answers, Ubuntu's units still wait: `systemd-analyze critical-chain` puts
`systemd-networkd-wait-online.service` (1.4 s, waiting for DHCP through gvproxy) and then
`docker.service` on the path to `graphical.target`, and logins wait for `systemd-user-sessions`.
`scripts/prep-trim.sh` makes a second disk on which that wait is masked, with eleven units a Silo
computer does not need (`e2scrub_reap`, `apport`, `ModemManager`, `udisks2`,
`networkd-dispatcher`, `multipathd`, `rsyslog` and the like); Docker still starts. 5 rounds, the same way
(`raw/boot-trim/analysis.txt`):

| Kernel, trimmed disk | SSH banner | first `ssh true` | `is-system-running` returns |
|---|---|---|---|
| `ubuntu` | 4,562 | 5,002 (4,921 to 5,088) | 5,098 |
| `base` | 2,266 | 2,789 (2,777 to 2,813) | 2,918 |
| `lsm` | 2,256 | 2,792 (2,771 to 2,848) | 2,928 |

With Silo's kernel and that disk, a fork (a fresh clone of a disk, cold booted) answers SSH in
2.8 s, 2.2 s sooner than Ubuntu's kernel on the same disk. Ubuntu's kernel gains nothing from the
trim: its vsock SSH socket only appears after its initrd. `lsm` against `base`: −3 ms (−7 to
+59 ms). What remains is mostly systemd reaching `sockets.target` (the banner at 2.26 s; the
kernel's share is 0.2 s). Not tried: leaving `/boot` and `/boot/efi` out of `fstab` (the kernel
comes from the host, so nothing needs them mounted), and a kernel configuration made from
nothing rather than from the arm64 `defconfig`, whose `Image` is 93 MB of mostly unused drivers.

## systemd and Docker

`scripts/compat.sh raw/compat ubuntu base lsm` boots each kernel once and runs
`scripts/guest-compat.sh` (`raw/compat/compat-*.txt`, with each `dmesg`).

- **systemd 259 says `running` on all three, with no failed unit.** On the first `base` kernel it
  said `degraded`: `multipathd.service` needs device-mapper multipath, now built in.
- **Docker 29.1.3, unchanged from Ubuntu's package:** cgroup v2 (`cpuset cpu io memory hugetlb
  pids`), the `systemd` cgroup driver, seccomp, storage `overlayfs` (Docker 29's default,
  containerd's overlay snapshotter; the older `overlay2` graph driver needs the same kernel
  feature), `iptables` 1.8.11 over nf_tables, `bridge-nf-call-iptables = 1`, and no warning in
  `docker info`. Docker's own `check-config.sh` reports nothing missing among what it calls
  generally necessary.
- **`docker build --no-cache`** of an `alpine:3.20` image whose `RUN` downloads Alpine's package
  index over HTTPS: built.
- **`docker run` on the default bridge** with `-p 18080:8080`: `curl http://127.0.0.1:18080/` from
  the computer reached the container (`hello from a container`), the container got
  `172.17.0.2/16`, and it reached `http://example.com` through NAT and gvproxy.
- **systemd scopes:** the container's process is in
  `0::/system.slice/docker-<id>.scope`, which systemd reports `active` with its memory, CPU and
  task counts.
- The same checks pass on `ubuntu` and `base`. The 29 November benchmark's Docker workload (below)
  runs on all three.

## What root inside can do to the kernel (K13)

`scripts/hostile.sh raw/hostile base lsm ubuntu` boots each kernel, installs `kexec-tools`, runs
`scripts/guest-hostile.sh` as root, overwrites `/boot`'s kernel and initrd with random bytes,
reboots from inside, and boots the same disk again from the host.

| Attempt, as root | `base`, `lsm` | `ubuntu` |
|---|---|---|
| `modprobe dummy` | fails: no `/lib/modules/6.12.119` | loads it |
| `insmod` of Ubuntu's `dummy.ko` | `Function not implemented` | loads (here: "File exists", after the `modprobe`) |
| `init_module`, `finit_module` system calls | `ENOSYS` | exist |
| `kexec_load`, `kexec_file_load` | `ENOSYS`; `kexec -l` and `kexec -s -l` fail | `kexec -l` and `kexec -s -l` load a kernel |
| `/dev/mem` | absent; a node made with `mknod c 1 1`: `No such device or address` | present; reading address 0 gave `Bad address`, writing `Permission denied` |
| `/dev/port` | absent | present; reading it oopsed the kernel in `logic_inb` (`raw/hostile/ubuntu-dev-port-oops.txt`) |
| `/proc/kcore` | absent | readable |
| lower lockdown (`echo none`) | refused; stays `[integrity]` | no lockdown |
| hibernate (`echo disk > /sys/power/state`) | not offered, refused | not offered |
| a platform device for the ring | none (`lsm`) | |
| `/boot` overwritten, then `systemctl reboot` | libkrun exits on the guest's reset in 2 s; the host's next boot runs 6.12.119, `running`, `/boot` still random | the reboot went through the `kexec`-loaded kernel: libkrun saw no reset and was stopped after 60 s; the host's next boot runs its own 7.0.0 |

The kernel a computer runs comes from the host, and root inside cannot add code to it, replace it
while it runs, or reach memory through `/dev/mem`, `/dev/port` or `/proc/kcore`. What stays open is
what the decision already names: a bug in the kernel itself, reached through what remains (BPF,
nf_tables, user namespaces, io_uring).

## The ring's reports, checked against what happened

`scripts/guest-ring-ops.py` runs, as root on `lsm`, operations whose reports are known, on ext4
(`/home`) and on tmpfs (`/dev/shm`), with the jbd2 commit tracepoints on (trace clock `mono`, the
ring's clock). `scripts/check-ring.py` compares (`raw/ring-check/check.txt`):

| Operation | Reports of the test process naming the inode (number, generation, device) |
|---|---|
| create a file, 1,000 `write(2)` of 100 bytes | `create` 1, `write` 1 (999 coalesced), on ext4 and on tmpfs |
| rename, hard link, unlink of the link, truncate, `chmod` | `rename` 1, `link` 1, `unlink` 1, `setattr` 2 |
| map 1 MiB shared and writable, close the descriptor, write 256 pages, `msync`, write them again | `mmap_shared` 1; on ext4 `mmap_write` 2 (one per transaction); on tmpfs no `mmap_write`, since tmpfs never write-protects a page |
| `O_TMPFILE`, write, `linkat` | `tmpfile` 1, `write` 1, `link` 1 |
| rename over an existing file | the moved file: `rename`; the file it replaced: `rename_over` |
| one write every 0.1 s for 12 s | `write` 3, in transactions 11537, 11538, 11539 |
| UDP `connect` to 192.0.2.7:9 and to [2001:db8::7]:9 | both, with address and port (the IPv6 one failed with no route: the hook runs before the protocol) |
| `/bin/sh -c 'exit 7'` from Python | `fork` 1 (parent: the test), `exec` 1, `exit` with status 7 |
| 64 writes of 4 KiB through io_uring, no `write(2)` (`scripts/uring.sh`, `raw/uring/`) | `create` 1, `write` 1 |

- **The transaction is exact.** Every one of the 35 ext4 change records carries a transaction that
  the commit trace shows committing after the record, and whose predecessor had started
  committing before it. 0 out of order.
- **Nothing lost, nothing out of order:** 17,369 records in that boot, sequence numbers
  contiguous, 0 gaps, 0 drops.
- An `exec` record carries the program file's last-change transaction, which is not a change; the
  check leaves `exec` and `mmap_shared` out.
- Not checked here: the decision's raw `/dev/vda` writes, which the ring is not meant to see (the
  outside block hook is), and a `kill -9` of the reporter, since there is no process to kill.

## A flood

`scripts/flood.sh raw/flood` (`raw/flood/flood-*.txt`), under the lock: 8 processes create a file,
write one byte to it, close and remove it, as fast as they can, for 10 s (`scripts/flood.c`; three
reports per operation). An SSH round trip is timed in the middle of each flood.

| | `base`: operations/s | `lsm`: operations/s | reports | dropped | peak slots in use | SSH during it |
|---|---|---|---|---|---|---|
| tmpfs (`/dev/shm`) | 385,365 | 392,382 | 11,775,066 (1.18 million/s) | 0 | 17,924 of 65,536 | 32 ms, 25 ms |
| ext4 (`/home`) | 181,140 | 173,281 | 5,201,770 | 0 | 24,025 | 25 ms, 24 ms |

- **No drops at 1.18 million reports a second.** The host's thread drained 75 MB/s and used
  0.21 s of CPU in those 10 s, 2% of one core.
- **The flood itself ran as fast with the reports as without** on tmpfs; on ext4, 4.3% slower in
  one run each, within what two runs can tell apart on this shared Mac.
- **The host stopping, on purpose.** With the host's thread stopped (`ring-stop` on the control
  socket), 3 s of flood: the ring filled, then the kernel dropped 3,544,085 reports and the flood
  went on at 400,699 operations a second, not slower. When the host drained again, the next record
  carried `drops = 3544085`, the kernel's own drop counter said 3,544,085, and so did the producers'
  per-CPU `full` counts: one `gap`, exact.
- **Nothing broke.** The boot's 17,059,193 records have contiguous sequence numbers, and SSH
  answered in 25 ms throughout. The kernel log after the floods had 439 lines (437 on `base`);
  the first ten lines matching lockup, stall, RCU, bug, warn, oops or panic were all from boot. The
  rest of the matches were not printed, so a late warning is not ruled out by this run.

## What the reports cost

`scripts/bench.sh 8 3 raw/bench ubuntu base lsm`: the 29 November benchmark's five workloads
(`2026-11-29-jbd2-benchmark/scripts/guest-bench.sh`, unchanged), 8 rounds; in each round one fresh
boot per kernel, in an order that rotates every round, and in each boot the five workloads 3
times. 24 runs per workload and kernel. On `lsm` the host saved every record. Round 8 is not in
the numbers: it ran while this benchmark's own variant kernel was building beside it, at a load
average of 14 to 24, and its Git builds took 10 to 11 s instead of 7.3 s. It is kept apart in
`raw/bench/*-round8-excluded.jsonl`, and a ninth round replaced it. `scripts/analyze.py` prints
everything below (`raw/bench/analysis.txt`).

Wall time in seconds over all 24 runs of each (median, and the slowest run):

| Workload | `ubuntu` | `base` | `lsm` |
|---|---|---|---|
| build (Git, `make -j8`) | 7.613 (7.748) | 7.254 (7.494) | 7.223 (7.473) |
| checkout (4 switches) | 0.876 (1.013) | 0.826 (1.087) | 0.835 (1.049) |
| `npm ci` (618 packages) | 5.703 (5.980) | 5.663 (5.973) | 5.630 (5.967) |
| Docker build | 2.314 (2.477) | 2.269 (2.562) | 2.264 (2.460) |
| 50,000 small files | 0.643 (0.686) | 0.611 (0.685) | 0.613 (0.728) |

Paired by round: per round, the median of one kernel's 3 runs over the other's; then the median
of the 8 ratios, and a 95% interval from resampling the rounds. The Mac's load average was 3.9
to 10.3 (median 7.6).

| Workload | `lsm` against `base`: the reports | `base` against `ubuntu`: the kernel |
|---|---|---|
| build | +0.02% [−1.83%, +0.73%] | −4.87% [−6.29%, −3.89%] |
| checkout | +1.45% [−0.59%, +3.76%] | −6.32% [−7.50%, −3.44%] |
| `npm ci` | −1.42% [−4.15%, +2.32%] | −0.74% [−3.65%, +2.00%] |
| Docker build | +0.54% [−2.15%, +2.21%] | −1.52% [−4.76%, +0.99%] |
| 50,000 small files | +1.36% [−0.34%, +3.79%] | −6.66% [−8.42%, −3.15%] |
| the five, summed per run | −0.55% [−2.51%, +1.61%] | −3.52% [−5.08%, −1.59%] |

- **Against the decision's targets.** The build: +0.02%, and the interval's top, +0.73%, is
  under the 1% target. `npm ci`: −1.42%, under the 2% target, but the interval reaches +2.32%:
  at this Mac's noise, 8 rounds cannot show that `npm ci` stays under 2% in every case; they show
  no cost they can tell apart from zero.
- **The host CPU of the whole computer** (its 8 processors, libkrun, the drain thread) moved by
  +0.0% for the build (49.25 s against 49.24 s), +0.2% for `npm ci` (12.95 s against 12.93 s) and
  +3.6% for the 50,000 files (1.14 s against 1.10 s), the run with the most reports a second.
- **Silo's kernel is faster than Ubuntu's.** The five workloads ran 3.5% faster on 6.12.119 than
  on Ubuntu's 7.0.0 with its initrd, 4.9% for the build and 6.7% for the small files. Ubuntu's
  kernel runs AppArmor, IMA and EVM, with `PREEMPT(lazy)`; why it is slower was not traced.

### The ring during the workloads

Per workload run on `lsm` (medians over 24 runs; the peak over all of them):

| Workload | reports | reports/s | writes coalesced | dropped | gaps | peak slots in use | host drain CPU |
|---|---|---|---|---|---|---|---|
| build | 16,684 | 2,310 | 64,679 | 0 | 0 | 399 | 87.7 ms |
| checkout | 34,499 | 41,317 | 4,710 | 0 | 0 | 667 | 5.6 ms |
| `npm ci` | 206,510 | 36,675 | 4,516 | 0 | 0 | 1,460 | 46.6 ms |
| Docker build | 108,096 | 47,737 | 58,412 | 0 | 0 | 5,052 | 15.5 ms |
| 50,000 small files | 150,474 | 245,505 | 0 | 0 | 0 | 8,275 | 5.5 ms |

- **0 drops and 0 gaps in all 120 workload runs.** The ring never held more than 8,275 of its
  65,536 slots, with the host draining every millisecond.
- **The host's drain thread** used 5.5 to 88 ms of CPU per run (medians), the most during the Git
  build: 87.7 ms in 7.2 s, 1.2% of one core, for only 2,310 reports a second, since a build wakes
  it often for a few reports each time. It wrote 64 bytes per report to a file.
- **What the reports are made of.** The counts cover the whole run of `guest-bench.sh`, its
  untimed preparation and cleanup included. The Git build: 3,112 forks, 2,999 execs and 3,128
  exits (the compiler's processes), 2,947 writes, 1,796 creates, and 1,934 unlinks from the
  `git clean` before it. `npm ci`: 74,510 writes and 65,920 creates, and 65,919 unlinks from
  removing the last `node_modules` before the clock starts. The Docker build: 60,997 attribute
  changes, 13,956 writes, 17,515 creates. 50,000 small files: one create, one write and one unlink
  each.
- **Coalescing matters for builds.** It removed 64,679 write reports per Git build (96% of its
  writes: the compiler and linker write their output in many small `write` calls) and 58,411 per
  Docker build.

### How big the ring must be

`scripts/ring-windows.py` splits each saved boot's records by the guest-clock window of each run,
and finds the most records written within any window of a given length. A host that drains every
W ms needs at least that many slots; the decision's "0 drops under normal load" sets the size.

| Workload | 1 ms | 10 ms | 100 ms | 1 s |
|---|---|---|---|---|
| build | 246 | 1,302 | 2,114 | 5,377 |
| checkout | 427 | 2,472 | 7,695 | 34,520 |
| `npm ci` | 568 | 3,035 | 26,307 | 66,693 |
| Docker build | 1,484 | 7,882 | 31,971 | 72,258 |
| 50,000 small files | 1,739 | 16,298 | 100,270 | 150,495 |

The most records written within any window of that length, over the 24 runs of each workload
(`raw/bench/ring-windows.txt`; the records themselves, 18 MB compressed per boot, were not kept).

The 4 MiB ring (65,536 slots) suffices at a 1 ms drain with a margin of eight, and at 10 ms with
a margin of four. At a 100 ms drain, the 50,000-file burst wrote 100,270 records within 100 ms:
that host would need at least 6.1 MiB to drop nothing, 12 MiB with a margin of two. At 1.18 million reports a second (the flood), a
4 MiB ring lasts 55 ms.

### Coalescing off, and coalescing more

`scripts/bench.sh 4 3 raw/bench-nc lsm lsmnc` (`raw/bench-nc/analysis.txt`): the same kernel and
ring, one boot with `silo_coalesce=0`, which reports every write and every page made writable.

| Workload | reports, coalesced | reports, not coalesced | wall time, not coalesced against coalesced |
|---|---|---|---|
| build | 16,684 | 81,362 (67,628 writes) | −0.58% [−1.28%, +2.57%] |
| checkout | 34,499 | 39,209 | −2.11% [−5.38%, +2.61%] |
| `npm ci` | 206,493 | 211,005 | +0.33% [−3.78%, +5.85%] |
| Docker build | 108,099 | 166,529 | −0.50% [−2.85%, +3.73%] |
| 50,000 small files | 150,474 | 150,474 | +0.61% [−1.80%, +16.19%] |
| the five | | | −0.16% [−2.28%, +4.17%] |

4 rounds. Coalescing cuts the volume (the build's reports by 4.9 times) and costs nothing a run
can see; reporting every write costs nothing a run can see either. It is a choice about the
record's size, not about speed.

`scripts/bench.sh 2 3 raw/bench-lsm2 lsm lsm2` (`raw/bench-lsm2/analysis.txt`): `lsm2` is the
`lsm` kernel built with `kernel/variant-coalesce-more.patch` (20 lines changed): attribute changes
coalesce like writes (the first of a transaction carries its `ia_valid`), and a task remembers its
last four inodes instead of two.

| Workload | `lsm` reports | `lsm2` reports |
|---|---|---|
| build | 16,683 | 16,683 |
| checkout | 34,499 | 34,499 |
| `npm ci` | 206,516 | 205,210 |
| Docker build | 108,104 | 70,867 (attribute changes 60,999 → 23,776) |
| 50,000 small files | 150,475 | 150,474 |

2 rounds, so no wall-time claim: −2.0% for the five, interval −4.4% to +0.4%. The Docker build
loses a third of its reports. `npm ci` keeps most of its 6,859 repeated writes even with four
inodes remembered: its threads write more files in turn than that; a per-inode mark ("reported in
transaction T") would catch them, at the cost of a field in the inode's security blob.

## For the plan

Notes for the entries this bears on; nothing here is written in `plan/`.

- **`processes-from-inside-linux`** (its trial "to verify on Apple Silicon"): the build's
  overhead is +0.02% (95% interval −1.83% to +0.73%), under the 1% target; `npm ci`'s is −1.42% (−4.15% to +2.32%),
  under the 2% target at the median, with an interval this shared Mac could not narrow below
  2.3%. 0 drops and 0 gaps in 120 workload runs, with a 4 MiB ring at most 13% full when drained
  every millisecond; a flood of 1.18 million reports a second dropped nothing, and a host that
  stopped draining got one exact `gap` without the computer slowing. Root could not stop, unload,
  or reach the ring (no module support, no device, no process, no `/dev/mem`), and the reports
  were exact against ext4's commit trace. Docker and systemd work unchanged. Not done: the KASAN
  and KCSAN gate the decision asks for.
- **`linux-vm-engine`, `computers-linux-main-on-a-mac`:** Silo's kernel boots Ubuntu 26.04 with
  no initrd, systemd says `running`, Docker runs unchanged, and `ssh` answers in 4.2 s from a
  cold start (2-main-runs.md's target for `silo start` is under 10 s), 0.76 s sooner than Ubuntu's
  kernel and initrd. Its five workloads ran 3.5% faster than on Ubuntu's 7.0 kernel. The fragment
  needs this folder's changes (`kernel/silo.config`) to build at all.
- **`libkrun-patches`, `engine-patch-review`:** `libkrun/0004`, the ring as a shared region
  described by the device tree. The form to send upstream would be a generic "shared memory
  region outside RAM, named in the device tree" in libkrun's builder; nothing in it is specific
  to Silo but the node's name.
- **`record-overhead-limit`, `record-speed-cost`:** for a Linux computer on a Mac, the reports
  cost −0.55% (95% interval −2.51% to +1.61%) on the five workloads together, against the
  5% limit, and Silo's kernel itself is 3.5% faster than Ubuntu's.

What I would change, for polarzero to weigh:

- **The decision's "virtio ring" should read "a shared-memory ring outside the computer's RAM,
  named in its device tree".** The case: root runs `echo virtio5 >
  /sys/bus/virtio/drivers/<driver>/unbind`. With a virtio device, the driver's `remove` runs and
  must keep writing anyway; with no device, there is nothing to unbind. A virtqueue adds nothing
  the ring needs, since the host never answers.
- **"ext4 `jbd2` transaction id (`current->journal_info`)" should read "the transaction ext4
  recorded on the inode (`i_sync_tid`)".** The reports are made after the change, when ext4 has
  stopped its handle and `current->journal_info` is empty; the trace check found `i_sync_tid` exact.
- **"Built-in Silo LSM + tracepoints" covers less than what is needed.** An LSM hook runs before a
  file is created, when it has no inode number yet, so the file hooks are the VFS notification
  points after each change, plus `do_page_mkwrite`. Four LSM hooks remain (two for mappings,
  `O_TMPFILE`, connect), with the per-task cache.
- **Coalesce attribute changes per transaction, and remember four inodes per task, not two.** A
  Docker build gave 60,997 attribute-change reports, 37,763 of them repeats of the same task,
  inode and transaction; `npm ci` left 6,859 write repeats, from threads writing several files in
  turn. `kernel/variant-coalesce-more.patch` does both: the Docker build's reports go from 108,104
  to 70,867 and nothing got slower in 2 rounds, but `npm ci` loses only 1,306, so its repeats need
  a mark on the inode rather than a longer list per task.
- **`processes-in-the-record` wants the command line, which a 64-byte record cannot hold.** An
  `exec` report names the program by its inode, matched to a path from the outside facts, but not
  its arguments: `python3 build.py --release` and `python3 -c 'import os; os.system(...)'` look
  the same. A continuation record after `exec` (the arguments in 48-byte pieces, cut at a few
  hundred bytes) would carry it without changing the record size.
- **The fragment's probe lines may now go.** `BPF_EVENTS`, `UPROBE_EVENTS`, `DEBUG_INFO_BTF`,
  `FANOTIFY` and `PROC_EVENTS` were for the eBPF probe that the decision replaced. Without them
  the kernel builds faster (no BTF pass) and root has fewer ways to attach programs. systemd and
  Docker need `BPF_SYSCALL` and `CGROUP_BPF`, which stay. Not measured.
- **Mask the units that delay a fork's first login.** Masking `systemd-networkd-wait-online` and
  eleven units Silo does not need brings `ssh` from 4.2 s to 2.8 s with Silo's kernel. A fork
  starts with a cold boot (`linux-vm-engine`), so this is the wait of every fork.

## What was not run, and what to know

- **Not run:** a Linux host with KVM (`processes-from-inside-linux` names KASAN and KCSAN builds
  to gate the observer: not built); a macOS computer, which cannot run a Silo-compiled kernel; a
  parallel test suite; the decision's raw `/dev/vda` writes, which belong to the outside block hook.
- **BPF was not tried as an attack.** In 6.12, a `fmod_ret` program may attach to any `security_*`
  function. Skipping one makes it return non-zero, which fails the operation, so it cannot hide a
  connect or a mapping that then succeeds; this was read in `kernel/bpf/verifier.c`, not tested.
  The ring's other hooks are not `security_*` functions. `bpf_override_return` needs kprobes, which
  are off.
- **The flood can hide what it floods over.** A `gap` says how many reports were lost, not which.
  Root can fill the ring on purpose; the count shows it happened.
- **The Mac was shared** with three other agents' benchmarks; timed loops took turns through the
  lock, but untimed work (kernel builds, the checks above) ran beside them, as the rules allow.
  Once, for about a minute at 13:52, a flood of this benchmark ran without the lock while another
  agent measured: a killed `flood.sh` kept running because its signal trap released the lock and
  did not exit (fixed in `scripts/vm.sh`; that flood's results were discarded and the flood rerun).
  Round 8 of the workloads ran beside this benchmark's own kernel build, and was replaced (above).
  Between rounds, `bench.sh` takes the lock again at once, so its rounds 1 to 7 ran back to back
  (14:25 to 14:52) while the other agents waited; a pause between rounds would share it better.
- **`docker build` uses Docker's legacy builder**, as on 29 November: Ubuntu's `docker.io` has no
  `buildx`.
- **The patches carry no `Signed-off-by`.** libkrun's DCO and the kernel's need the person who
  sends them.
- **`research/README.md` has no row for this folder**: the brief allowed writing only in it.

## The folders

| Path | Holds |
|---|---|
| `kernel/` | `silo.config` (the fragment), `silo-lsm.config` (one line), `0001-security-silo-report-ring.patch` (on 6.12.119), `build.sh`, `variant-coalesce-more.patch` (on top of `0001`, measured as `lsm2`) |
| `libkrun/` | `0004-…patch`, on top of the write log's `0001`, `0002` and the jbd2 benchmark's `0003` |
| `launcher/` | `silo-boot`: the launcher (libkrun's Rust API) and the host's ring reader |
| `scripts/` | `vm.sh` (one computer, the lock), `prep-base.sh`, `prep-trim.sh`, `kb.sh` (the build computer), `boot-bench.py`, `boot-analyze.py`, `compat.sh` and `guest-compat.sh`, `hostile.sh` and `guest-hostile.sh`, `guest-ring-ops.py`, `check-ring.py`, `ring.py`, `uring.sh` and `uring.c`, `flood.sh` and `flood.c`, `bench.sh`, `record.py`, `analyze.py`, `ring-windows.py`, `run-timed.sh`, `run-extra.sh` (the replacement round and `lsm2`) |
| `raw/` | What the runs printed: `boot/`, `boot-trim/`, `compat/`, `hostile/`, `ring-check/`, `uring/`, `flood/`, `bench/` (with `ring-windows.txt` and round 8 apart), `bench-nc/`, `bench-lsm2/` |

## Run it

On a Mac with Rust, Go 1.26, Python 3 and the Command Line Tools, from this folder; `/tmp/sb3` is
the scratch folder (Unix socket paths must stay under 104 bytes):

```
git clone https://github.com/libkrun/libkrun /tmp/sb3/libkrun && git -C /tmp/sb3/libkrun checkout 715c1c98
git -C /tmp/sb3/libkrun am $PWD/../2026-11-25-write-log/libkrun/*.patch \
  $PWD/../2026-11-29-jbd2-benchmark/libkrun/0003-*.patch $PWD/libkrun/0004-*.patch
ln -s /tmp/sb3/libkrun launcher/libkrun-src
(cd launcher && cargo build --release) && codesign -s - --entitlements ../2026-11-29-jbd2-benchmark/scripts/hypervisor.entitlements -f launcher/target/release/silo-boot
GOBIN=/tmp/sb3/bin go install github.com/containers/gvisor-tap-vsock/cmd/gvproxy@v0.9.0
../2026-11-29-jbd2-benchmark/scripts/fetch-image.sh /tmp/sb3/img          # Ubuntu 26.04, checked
ssh-keygen -t ed25519 -N '' -f /tmp/sb3/key/id
scripts/prep-base.sh                     # the base disk
scripts/kb.sh up && scripts/kb.sh build both && scripts/kb.sh down   # the two kernels, into /tmp/sb3/kern
scripts/compat.sh raw/compat ubuntu base lsm; scripts/hostile.sh raw/hostile base lsm ubuntu
scripts/prep-trim.sh; scripts/run-timed.sh   # boot, trimmed boot, flood, workloads, coalescing off
scripts/run-extra.sh                          # the replacement round, lsm2 (needs Image-lsm2)
```

`Image-lsm2` is built by hand in the build computer: `kernel/variant-coalesce-more.patch` applied
on the patched tree, `build-lsm`'s `.config` copied into a new output folder, `make Image`.
`ring-windows.py` needs the records `bench.sh` saves in `/tmp/sb3/rings/bench/`.

