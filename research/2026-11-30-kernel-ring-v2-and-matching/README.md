# Silo's report ring v2, a slim kernel, and reports matched to facts, built and attacked on this Mac

An agent's work, 30 November and 1 December 2026, for polarzero. The 30 November kernel benchmark
(`2026-11-30-silo-kernel-benchmark`) built Silo's Linux 6.12 kernel with a report ring and
measured it. Since then `processes-from-inside-linux`, `sources-number-their-lines` and
`matching-reports-to-facts` were taken. They ask the ring for more than it gave: a count of its
own for process records, the command line, the creator of each process, cgroup moves, syncs, and
the first packet of each connection at the socket and at the boundary's device. This folder builds
that second version of the ring, slims the kernel around it, attacks it as root, and builds a
matcher that applies `matching-reports-to-facts` to the ring's reports and to the facts seen from
outside: the jbd2 tap of the root disk (`2026-11-29-jbd2-benchmark`) and the network boundary. It
changes no verdict and writes nothing in `plan/`.

## The answer

**The second ring does what the three decisions ask, the matcher applies their rules without one
false mismatch on what really happened, and root found no way to stop or skip a report.**

- **Two rings, each with its own count.** Process starts, execs, exits and cgroup moves go to a
  ring of their own (16,384 records); files, syncs, connections, packets and raw block writes to
  the other (65,536). With the file ring not drained during a flood, the kernel dropped 1,295,111
  file records and the next record carried exactly that count, while the process ring lost none:
  all 300 execs a run made during the flood were reported with their arguments, and a file written
  afterwards by the last process of a line of three started during the flood was attributed to that
  run. While the host drained it, the file ring took 1.77 million records a second and dropped
  none.
- **The command line, the creator, cgroup moves.** An exec report carries its arguments in 48-byte
  pieces (up to 1,024 bytes; 2 execs of a boot were cut). Each process gets a serial number at
  creation that is never reused within a boot, and its fork report names its creator's, so a
  grandchild reparented to pid 1 and a child moved to another cgroup both stayed in their run.
- **Syncs and connections.** A sync report carries the transactions and the position the decision's
  mismatch rule needs. The first packet of each connection is reported at the socket (`tcp_syn`,
  with its ISN) and when the boundary's virtio-net device took it (`egress`); behind Docker's NAT
  the two joined by (ISN, remote address, remote port), and the boundary's line joined them.
- **The matcher, against hostile cases.** `matcher/match.py` applies `matching-reports-to-facts`
  to the rings, the jbd2 tap and the boundary. On the final kernel all 23 checks of the ten cases
  pass, with 0 mismatches among 53,859 real reports. Each of the 5 hostile reports was called a
  mismatch, and so were the real reports folded with them, and nothing else. Created and deleted in
  one transaction, buffered writes before a dirty stop and tmpfs all got no opinion. A raw write
  through `write(2)` was attributed by its byte range. A raw write through the `BLKZEROOUT` ioctl,
  which no report covers, was flagged: no report while the count had no gap. A file both runs wrote
  was "several runs", never split.
- **Root against the reports.** 24 attempts on the full and the slim kernel, with BPF
  (`fmod_ret`, `fentry`, `fexit`, tracepoints, BPF LSM, kprobes, `bpf_probe_write_user`, cgroup
  programs), tracefs, perf events, debugfs, namespaces and nftables. None stopped, skipped or
  emptied a report: every probe after every attempt was reported, and no ring dropped a record. On
  the full kernel no BPF program could attach to a kernel function (`-ENOTSUPP`: no function tracer,
  so no trampoline); on the slim kernel there is no BTF to name one. One nftables rule rewriting a
  SYN's sequence number between the socket and the device does break the join of a connection to
  its process.
- **The slim kernel.** 16.5 MB instead of 93.3 MB, a clean build in a third to a quarter of the
  time, systemd `running` with no failed unit and Docker 29 green, in all 16 of its boots and in
  the compatibility checks. Its boot spends 12 ms less in libkrun and 0.15 s less in the kernel; at this
  Mac's load the first `ssh true` (about 5.0 s for all four kernels) did not move beyond its noise.
- **What the reports cost: nothing these runs could see, and the targets not shown.** Paired over
  8 rounds against the same slim kernel without the rings, the five workloads' median wall time was
  9.8% lower, and the computer's host CPU moved by −1.6% to +0.0% per workload. At this
  Mac's load (median 17, up to 90) the 95% intervals reach +3.6% for the build and +7.8% for
  `npm ci`, so they cannot show the 1% and 2% targets, which version 1 met at a load of 4 to 10.
  1 run of 120 (50,000 files, at a host load of 23) dropped 7,639 file records in one exact gap.
- **What I would change in the decisions**, with their cases below ("For the plan"): name the
  scheduler's call sites rather than tracepoints; give the connection join a second key that an
  nftables rule cannot rewrite; compare a sync at the first transaction after it, from the position
  where it began. And for whoever builds the reports: find UDP's first packets without conntrack.

## What ran

Everything ran on polarzero's Mac: an M4 Max (12 performance and 4 efficiency cores, 64 GB),
macOS 26.5. Other agents' work shared it, and kept its load average between 60 and 135 for most of
the night (Java processes at up to 530% CPU; another agent ran libkrun computers of its own). Timed
loops took the shared measurement lock (`/tmp/silo-bench-measure.lock`); every run records the
load average.

- **libkrun** at `main` of 23 November 2026 (715c1c98) with the write log's `0001` and `0002`, the
  jbd2 benchmark's `0003` and the kernel benchmark's `0004` (the region outside RAM).
- **`silo-boot`** (`launcher/`): the kernel benchmark's launcher, with three sources in one
  process. It drains both rings (`launcher/src/ring.rs`), runs the jbd2 tap of the root disk with
  the 29 November modules read in place (`#[path]` in `launcher/src/main.rs`), and relays the
  network between libkrun and gvproxy 0.9.0 through `launcher/src/boundary.rs`. The relay stands
  where Silo's boundary stands, outside the computer, and writes one numbered line for the first
  packet of each connection. Every 250 ms, and at each label of the harness, it writes a mark naming
  the last number each source had delivered.
- **The computer:** Ubuntu 26.04's arm64 cloud image, checked against Ubuntu's `SHA256SUMS`, 24 GiB,
  8 processors, 8 GiB, prepared once by `scripts/prep-base.sh` (the 29 November benchmark's
  `guest-prep.sh`, plus clang 21, libbpf 1.6.3 and bpftool 7.7.0). Every boot below starts from a
  fresh APFS clone of that disk. apt had to be told to use IPv4: it tried the mirrors' IPv6
  addresses first, and gvproxy gives no IPv6 route.
- **Four kernels**, Linux 6.12.119 with `kernel/0001-security-silo-report-ring-v2.patch`, built
  by `kernel/build.sh` in a throwaway Ubuntu computer with 10 processors (`scripts/kb.sh`):

  | Kernel | Fragments | Image | Clean build |
  |---|---|---|---|
  | `base-full` | the kernel benchmark's `silo.config`; the ring compiled out | 93,270,528 bytes | 677 s |
  | `v2-full` | `silo.config` + `silo-lsm.config` | 93,336,064 bytes | 819 s |
  | `base-slim` | `silo.config` + `slim.config` | 16,482,312 bytes | 188 s |
  | `v2-slim` | `silo.config` + `slim.config` + `silo-lsm.config` | 16,547,848 bytes | 291 s |

  The ring adds 64 KiB to either Image. The build times were measured under that load, one after
  the other on the same build computer, so they compare with each other and not with the kernel
  benchmark's 229 to 348 s. `v2-slim` built in 172 to 291 s in three clean builds that night, and
  `v2-full` in 819 and 921 s. The base kernels were built from an earlier state of the patch that
  differs only in `security/silo/silo.c`, which they compile out.

## The ring, version 2

`kernel/0001-security-silo-report-ring-v2.patch` adds 1,256 lines and removes 2:
`security/silo/silo.c` (906 lines), `include/linux/silo.h` (233), and one to thirteen lines at each
place that reports. It replaces the kernel benchmark's `0001`; libkrun's side is unchanged.

### Two rings in one region

The host gives one region, as before, named in the device tree and outside the computer's RAM. The
kernel splits it in two rings, each numbering its records on its own:

| Offset | What |
|---|---|
| 0 | Magic `SILORNG2`, version, record size, ring count, the coalescing mode, the boot's epoch and the monotonic clock at that moment, the text limits, each ring's offset and slot count |
| 512, 1024 | Ring 0's and ring 1's control: `head`, the two drop counters, the host's `tail`, each on a cache line of its own |
| 4096 | 64 blocks of 512 bytes of counters, one per CPU: records by kind, coalesced, dropped per ring, peak fill per ring, arguments cut or unreadable |
| 65,536 | Ring 0, the process ring: 16,384 records of 64 bytes (1 MiB), in the 5 MiB and 64 KiB region `scripts/vm.sh` asks for |
| 1,114,112 | Ring 1, the file and socket ring: 65,536 records (4 MiB) |

Ring 0 gets the largest power of two of records that fits in a quarter of the data, ring 1 the
largest that fits in the rest; the host computes the same from the size it chose and believes no
header. Ring 0 holds `fork`, `exec` and its arguments, `exit` and `cgroup`. Ring 1 holds every
other kind. A file flood fills ring 1 and costs ring 0 nothing (below, "A flood").

A record keeps the kernel benchmark's 64 bytes and protocol: reserve a sequence number with a
compare-and-swap on `head`, write the slot, store the number + 1 into its first word with release
semantics; when the ring is full, count the record as dropped and write the count into the next
record that makes it. Version 2 adds two things to the protocol:

- **Pieces.** A record with text is followed by pieces of kind 31, each with 48 bytes of text, in
  the same reservation: `head` moves by 1 + n at once, so a record and its pieces are written or
  dropped together, and a dropped group counts 1 + n.
- **The process serial number.** `pser` takes `tgid`'s place in every record's header (`fork`,
  `exit` and `cgroup` still carry the tgid). The LSM's `task_alloc`
  gives each new process the next number of a boot-wide counter, and keeps in the task's security
  blob the number of the process that created it (a thread takes its process's). Numbers are never
  reused within a boot, unlike pids, so the host finds a process's run by walking creators, never
  by time.

| Kind | Ring | Where | What it carries |
|---|---|---|---|
| `fork` | 0 | `kernel_clone()`, where `sched_process_fork` fires | the child's pid, tgid, `pser`, start time and cgroup; the creator's pid, tgid and `pser` |
| `exec` | 0 | `exec_binprm()`, where `sched_process_exec` fires | the program's inode, generation and device; `argc`; the arguments, up to 1,024 bytes in pieces (`silo_argv=`, at most 1,488), read from the new stack with `copy_from_user_nofault()`; cut and unreadable flags |
| `exit` | 0 | `do_exit()`, where `sched_process_exit` fires | exit code, start time, thread or process |
| `cgroup` | 0 | `cgroup_migrate_execute()` | the task moved, the cgroup it left and the one it joined (cgroup v2 ids), and who moved it |
| `create`, `link`, `unlink`, `rename_over` | 1 | the VFS notification points, as in version 1 | inode, generation, device, jbd2 transaction, directory, link count after, and the entry's name in pieces |
| `rename` | 1 | `fsnotify_move()` | the new directory and name, the old name and the old directory |
| `write`, `mmap_write`, `mmap_shared`, `tmpfile` | 1 | as in version 1 | as in version 1 |
| `setattr` | 1 | `fsnotify_change()` | the attributes changed, and the mode and size they left |
| `sync` | 1 | `vfs_fsync_range()`, when the filesystem's `fsync` returned 0 | the inode's `i_sync_tid`, the first transaction to commit after it (`ext4_silo_next_tid()`), ring 1's `head` when the fsync began, `fdatasync` or not |
| `connect` | 1 | the LSM's `socket_connect`, as in version 1 | the address asked for, and the network namespace |
| `tcp_syn` | 1 | `tcp_connect()`, when the SYN is built | the socket's addresses and ports, its ISN and its network namespace (IPv4 and IPv6) |
| `egress` | 1 | `start_xmit()` of virtio-net, the boundary's device, after it took the packet | a TCP SYN without ACK: addresses, ports, ISN; or the first UDP packet of a flow, with conntrack's original source |
| `blkwrite` | 1 | `blkdev_write_iter()` | the block device, the byte offset on the whole disk, the length (also for writes queued by io_uring or AIO) |

Three choices differ from the decisions' wording, each for a reason found while building:

- **Process records come from direct calls, not tracepoint probes.** The slim kernel has no
  tracing at all, and Linux cannot build tracepoints without the tracing core: the first slim build
  failed to link on `trace_event_buffer_reserve`. `silo_fork()`, `silo_exec()` and `silo_exit()` sit
  on the line after `trace_sched_process_fork`, `_exec` and `_exit`, with the same arguments. There
  is no probe to unregister either.
- **A sync reports two transactions and a position.** After an fsync, `i_sync_tid` can name a
  transaction committed long before, while the blocks written in place were named by the tap only
  at the next commit. So the report also carries the first transaction to commit after it, and
  `head` at the fsync's start: only writes reported below that number were in the page cache when
  the flush began. A sync also clears the inode's coalescing state, so a write after it is reported
  again.
- **UDP egress keeps a table of 64 recent flows per CPU, not conntrack's state.** The first build
  reported a UDP packet only when conntrack called it new. DNS, NTP and DHCP at boot went out
  before Docker's rules turned conntrack on, and DHCP uses a raw socket. The matcher then named
  twenty of the boundary's UDP flows as having no report. A second build hashed the flow badly:
  `hash_64()` returns 32 bits, the low half of a product that the source port does not touch. The
  matcher caught that too (3 reports for 40 flows), and `jhash_3words()` over the four fields
  fixed it (40 for 40).

### Coalescing

Version 1's variant (`variant-coalesce-more.patch`) is folded in: writes, pages made writable and
attribute changes are coalesced per task, over its last four (inode, transaction, kind) entries.
An attribute change is coalesced only with one of the same attributes, mode and size, so the
report always names the values the disk must show. `silo_coalesce=2` uses a mark on the inode
instead (the last transaction and process that reported a write or a page made writable).
`scripts/bench.sh 1 1 raw/bench-coalesce v2-slim v2-slim=silo_coalesce=2 v2-slim=silo_coalesce=0`
ran each workload once per mode (`raw/bench-coalesce/runs.jsonl`). File ring slots per run, with
the write reports among them:

| Workload | per task (the default) | per inode | off |
|---|---|---|---|
| build | 8,746 (2,948 writes) | 8,805 (3,007) | 73,429 (67,631) |
| checkout | 57,546 (11,310) | 57,546 (11,310) | 62,256 (16,020) |
| `npm ci` | 205,300 (73,246) | 194,627 (62,573) | 211,082 (79,028) |
| Docker build | 140,899 (14,208; attribute changes 60,835) | 140,785 (14,100; 60,835) | 199,101 (72,255; 60,996) |
| 50,000 small files | 250,870 | 250,840 | 250,936 |

- **The mark on the inode catches `npm ci`'s repeated writes**: 10,673 fewer reports than the
  task's four entries, since its threads write more files in turn than a task remembers. Elsewhere
  the two modes are within 1%.
- **Exact attribute reports barely coalesce on a Docker build**: 60,835 of 60,996. Its layer
  extraction changes the owner, the mode and the times of each file in turn, and v2 coalesces an
  attribute change only with an identical one. The kernel benchmark's variant let the first change
  of a transaction stand for the others and cut them to 23,776, but then the report could not say
  which mode or size the disk must show.
- One run of each: no time is compared.

## The slim kernel

`kernel/slim.config`, merged after the kernel benchmark's `silo.config`, leaves out:

- **What the eBPF probe needed**, which `processes-from-inside-linux` replaced: BTF, BPF tracing
  events, uprobe events, the whole tracing core (no tracefs), fanotify, the process connector, and
  perf events. `BPF_SYSCALL` and `CGROUP_BPF` stay for systemd and Docker.
- **Hardware no libkrun computer has:** the 43 SoC platforms of the arm64 defconfig, PCI, ACPI,
  EFI, Xen, NUMA, KVM, hibernation and suspend, MTD, ATA, SCSI, SPI, I2C, watchdogs, framebuffers,
  DRM, sound, USB, MMC, DMA engines, staging, the SMMU, remote processors, IIO, PWM, media, Wi-Fi,
  Ethernet vendors' drivers, btrfs, Bluetooth, HID, regulators, remote controls, CAN, NFC, radio
  protocols, mice and joysticks.
- **What stays, said explicitly** because the platforms were what selected some of it: the stop key
  (PL061 GPIO, gpio-keys, evdev), the PL031 clock, the PL011 console, autofs, and vfat for
  Ubuntu's `/boot/efi` line in `fstab`.

`kernel/build.sh` checks that every line of the fragments holds in the result (the last line
about a symbol wins). Two lines of the first slim fragment did not: `PERF_EVENTS`, which CoreSight
selects, and `TRACEPOINTS`, which the earlier fragment set.

| | full | slim |
|---|---|---|
| Image, with the ring | 93,336,064 bytes | 16,547,848 bytes (17.7%) |
| `vmlinux` text and data, without the ring | 57.4 MB and 35.7 MB | 12.2 MB and 4.0 MB |
| systemd 259 | `running`, no failed unit (16 boots) | `running`, no failed unit (16 boots and the compatibility checks) |
| Docker 29.1.3, `check-config.sh` | nothing necessary missing (the kernel benchmark's check) | nothing necessary missing; optional items lost: `CGROUP_PERF` (no perf events) and btrfs |
| `docker build --no-cache` with the network, a container on the bridge with a published port, a way out through NAT, its systemd scope | works (the kernel benchmark's check) | works (`raw/compat/compat-v2-slim.txt`, `compat-base-slim.txt`) |


## Matching reports to facts

### The matcher

`matcher/match.py` (Python's standard library only) reads one `silo-boot` output folder and applies
`matching-reports-to-facts`, rule by rule. Python, not Zig: the rules changed four times while the
hostile cases ran, each time in a few lines; the module is the rules alone, and a Zig port can
follow it line by line.

- **Names and attributes, transaction by transaction.** Once the tap passed a transaction, a file's
  reports in it are folded: from the names the disk showed before the commit, each `create`,
  `link`, `unlink`, `rename_over` and `rename` (old name out, new name in) gives the names the
  reports leave, as (parent inode, entry name). These must equal the names the disk shows after the
  commit; an attribute change must leave the mode and size it reported. A file created and left
  with no name: no opinion.
- **Content.** A write is matched when the disk shows the file's content change. A `sync` settles
  the writes reported below the `head` it carries: if the tap passed the first transaction after
  the sync and no content change of the file appeared from the writes' transaction on, every one of
  them is a mismatch.
- **Raw writes.** A `blkwrite` covers the blocks no file owns whose bytes lie in its range.
- **Connections.** An `egress` report joins the boundary's line by (ISN, remote address, remote
  port), or for UDP by the four addresses and ports; a `tcp_syn` joins the `egress` by the same
  three keys, across Docker's NAT. Only an `egress` can be a mismatch: when the boundary passed the
  mark after the one that drained the report without the packet.
- **Runs.** A run is started by `/usr/local/bin/silo-run NAME`, the harness's stand-in for Silo's
  launch of an agent program; the matcher finds its exec by its arguments. A process belongs to the
  run that the walk up its creators' `pser` reaches.
- **Facts.** Each fact of the tap and line of the boundary is attributed to a run (unverified) when
  matched reports of that run's processes, and of no other run, account for it. Otherwise it is
  unattributed, with one of the decision's reasons. A fact is never shared out.

### The hostile cases

`scripts/scenarios.sh` boots `v2-slim` with the three sources, runs each case of
`scripts/guest-scenarios.py` between two labels, stops the computer at once after the last, runs
the matcher twice (on the real reports, then with `scripts/inject.py`'s hostile reports placed among
them), and `scripts/check-scenarios.py` decides. On the final kernel: **23 of 23 checks pass**, and
**0 mismatches** came from the 53,859 real reports of that run (`raw/scenarios/check.txt`).

| # | Case | What the matcher said |
|---|---|---|
| 1 | Create, write and fsync, rename, `chmod`, hard link, truncate, unlink, `mkdir`, in run A | 12 reports matched; their 7 facts attributed to A |
| 2 | A file created, written and removed within one transaction, five times | `create` and `unlink` of each in one transaction: no opinion (created and removed); nothing on disk |
| 3 | Appends with no fsync, then the host stops the computer within a second | the `create`: no opinion (transaction not committed before the stop); the `write`: no opinion |
| 4 | A file written and fsynced twice | 4 reports matched, by the syncs |
| 4 | A hostile `write` of that file in a committed transaction, then a hostile `sync` that "returned" | both mismatches: the disk passed the sync's transaction with no content change |
| 5 | tmpfs: writes, a rename, an fsync in `/dev/shm` | 13 reports, no opinion (not a filesystem read from outside) |
| 6 | `pwrite()` of 4 KiB to a free block of `/dev/vda1`, then `sync` | `blkwrite` matched; the tap's unowned block attributed to A by the byte range |
| 6 | `ioctl(BLKZEROOUT)` on another free block | no `blkwrite` (that path is not reported); the tap's unowned block: unattributed, no report while the kernel count had no gap |
| 7 | Runs A and B at once, each appending to its own file and to one shared file | each own file attributed to its run; the shared file's facts: unattributed, several runs (A, B), never split |
| 8 | In run A, a grandchild left behind by a double fork (reparented to pid 1), and a child moved to another cgroup by `echo > cgroup.procs` | both files attributed to A; 10 `cgroup` reports in the boot |
| 9 | The host stops draining ring 1; a flood outside every run; run A starts a line of three processes and runs `/bin/true arg-N --flag` 300 times; then the host drains again | ring 1: one exact gap, 1,295,111 dropped, as the kernel's own count says; ring 0: 0 dropped, all 300 execs with their arguments; a file written by the last of the line attributed to A |
| 10 | A connection to 1.1.1.1:80 from run A | the boundary's SYN joined to the process by its ISN; attributed to A |
| 10 | `docker run alpine nc -z 1.1.1.1 80`, behind Docker's NAT | the boundary's SYN (from 192.168.127.3:40945) joined through `egress` to the `tcp_syn` of `nc` in the container (from 172.17.0.2): unattributed, a process in no run, named |
| 10 | A loopback connection | `tcp_syn`, no `egress`: no opinion, never a mismatch |
| 10 | A hostile `egress` with an ISN the boundary never saw | mismatch: the boundary passed mark 23 without the packet |
| — | Two more hostile reports: a `create` of a name the disk never shows, and the real rename told with another name | both mismatches; so are the 4 real reports folded with them (same file, same transaction), and no other |
| — | `exec`'s arguments | `bash -c sudo /usr/local/bin/silo-run A python3 /home/silo/gs.py in-s1`, 70 bytes of 70; 2 execs in the boot were cut at 1,024 bytes (of 1,237 and 1,272) |

Over the whole boot, beyond the cases: 343 processes in run A, 1 in run B. Every other fact
(journald, containerd, dockerd, rsyslog, chrony) is unattributed as a process in no run, with the
process named, except one change during the flood (kernel gap), the BLKZEROOUT block, and DHCP's
packet (an `egress` but no socket report: it uses a raw socket).

What the cases found, each fixed before the run above:

- **A write's report names the transaction of its last change of time or size.** One `write(2)`
  to `/var/log/kern.log` changed the mtime in transaction 12115 and the size in 12116, because a
  commit began in the middle. The matcher lets a write's report account for its file's changes in
  the transaction it names and the one before.
- **Docker's overlay work directory renames a file several times within one transaction**, through
  names like `#4` and `#5`, with hard links and renames over. Folding them needed each rename's old
  name and old directory: the kernel now sends both.
- **Facts within one commit are not in parent-before-child order** in the tap's output; the matcher
  resolves a commit's names after applying all of it.

## Root against the reports

`scripts/attacks.sh` boots a kernel, and `scripts/guest-attacks.sh` tries every way below as root,
with lockdown in `integrity` mode as Silo's command line sets it. After each attempt it runs
`/bin/true probe-NAME` and creates `probe-NAME`; `scripts/check-attacks.py` then looks for both in
the drained rings. On both kernels, **every probe of every attempt was reported, and neither ring
dropped a record** (`raw/attacks/`).

| Attempt, as root | `v2-full`: BTF, BPF events, tracefs, perf events | `v2-slim` |
|---|---|---|
| `fmod_ret` on `security_socket_connect`, returning −1: skip every LSM hook, Silo's included | loads; attaching fails, `-ENOTSUPP`: on arm64 a trampoline needs the function tracer, which is off. `connect` then succeeds and is reported | libbpf: no kernel BTF, the function cannot be named (`-ESRCH`) |
| `fmod_ret` on `security_task_alloc`, where Silo gives each process its serial number | `-ENOTSUPP` | no BTF |
| `fmod_ret` on `__silo_write`, Silo's own write report | the verifier refuses to load it (`-EINVAL`): neither `security_*` nor on the error injection list | no BTF |
| `fmod_ret` on `vfs_fsync_range` | `-EINVAL`, the verifier | no BTF |
| `fentry` on `__silo_name`; `fexit` on `tcp_connect` | `-ENOTSUPP` | no BTF |
| `bpf()` itself, `BPF_PROG_LOAD` of a `fmod_ret` program with `attach_btf_id` 1, no libbpf | `EINVAL`: "attach_btf_id 1 is not a function" | `EINVAL` |
| A tracepoint program, a raw tracepoint program and a `tp_btf` program on `sched_process_exec` | all three attach and watch beside Silo's call; none can change it | `-EINVAL` (no BPF events); `tp_btf`: no BTF |
| A BPF LSM program on `socket_connect` | `-ESRCH`: `CONFIG_BPF_LSM` is off | no BTF |
| A kprobe on `__silo_write`, for `bpf_override_return` | `-ENOENT`: no kprobes | `-EINVAL` |
| `bpf_probe_write_user` | refused by lockdown: "use of bpf to write user RAM is restricted" | `-EINVAL`: no raw tracepoints to call it from |
| Every trace event off in tracefs, `current_tracer` set to `nop` | done; Silo's records go on | no tracefs |
| A kprobe through `kprobe_events` | refused (`Permission denied`); no kprobes are built | no tracefs |
| `perf_event_open` (CPU clock) | a file descriptor | `ENOSYS` |
| `mount -t debugfs` | mounts | mounts: `DEBUG_FS` is still on, and could go |
| `/dev/mem`, `/dev/port`, `/proc/kcore` | absent | absent |
| `unshare -p -f`, `-n`, `-U`, then `/bin/true` | the ring reports the initial namespace's pid | the same |
| A cgroup `connect4` program on the root cgroup turning 1.1.1.1:80 into 1.0.0.1:80 | attaches, and the connection reaches 1.0.0.1. `connect` reports 1.1.1.1 (asked before the protocol); `tcp_syn` and `egress` report 1.0.0.1 with one ISN, and join | the same: cgroup programs stay for systemd and Docker |
| A `cgroup_skb/egress` program dropping SYNs to port 81 | attaches; the connection times out. `tcp_syn` reported, no `egress`: no opinion, not a mismatch | the same |
| nftables: `tcp flags syn tcp sequence set 12345678` in an `output` chain | the SYN leaves with ISN 12345678 (the connection times out, as the answer acknowledges the wrong number). `tcp_syn` says 3,406,149,884, `egress` and the boundary 12,345,678: the boundary's line joins the device's report but no socket's | the same |

What root can do is watch (`v2-full` only), deny (`fmod_ret` on a `security_*` function, if a
function tracer were ever built in; a cgroup program), or bend a connection between the socket and
the device. Denying leaves nothing to report. The cgroup redirect is told right by the `tcp_syn`
report, which is why connections join on it and not on `connect`. The ISN rewrite is the one way
found to take a connection away from its process: the boundary still sees it, and the matcher marks
it unattributed (no socket report), but it no longer names who made it (below, "For the plan").

## A flood

`scripts/flood.sh raw/flood v2-slim`, under the lock: 8 processes create a file in tmpfs, write
one byte to it, close and remove it, as fast as they can (the kernel benchmark's `flood.c`; 3
records and 2 name pieces per operation), while a loop starts `/bin/true PHASE-N x y z` 2,000
times. The host's load average was 6 to 7 (`raw/flood/check.txt`).

| Phase | Flood | File ring | Process ring |
|---|---|---|---|
| draining every millisecond, 10 s | 3,541,504 operations, 354,093 a second | 17,707,566 slots written, **1.77 million a second**; 0 dropped; at most 31,288 of 65,536 in use | 8,083 written, 0 dropped; 2,000 of 2,000 execs, every one with its arguments |
| the file ring not drained, 5 s | 1,693,184 operations, 338,497 a second | 65,538 written, then 8,400,384 dropped (1.69 million a second offered); the next record carried 8,400,384, the kernel's own count | 8,059 written, **0 dropped**; 2,000 of 2,000 execs with their arguments |

- **One exact gap, in the file ring only.** Every saved slot of both rings read back in order (the
  file ring's 17,789,329 slots hold 10,674,334 records and their pieces), with that one gap.
- **A full ring did not slow the flood**: 338,497 operations a second against 354,093. An earlier
  run of the same gave 400,072 against 359,938, and 9,942,784 dropped in one exact gap.
- The kernel benchmark's flood offered its single ring 1.18 million reports a second. Version 2
  writes 5 slots per operation instead of 3, for the names.
- The test's first run did nothing (its folder was made by root, and the flood ran as a user); its
  second counted the gap before any record had carried it. Both are in neither table.

## Cold boot

`scripts/boot-bench.py 8 raw/boot base-full v2-full base-slim v2-slim`, the kernel benchmark's
boot benchmark with this folder's kernels: 8 rounds; in each round one boot per kernel, in an
order that rotates every round, each from a fresh APFS clone of the base disk, with the network,
the rings on `v2-*`, and every device Silo's helper adds. Times from the start of `silo-boot`, in
milliseconds, medians over 8 boots and the range (`raw/boot/analysis.txt`; the consoles in
`raw/boot/console.tar.zst`). The host's load average was 17 to 27 (median 22).

| Kernel | machine built | SSH banner | first `ssh true` | `is-system-running` | kernel phase (`systemd-analyze`) |
|---|---|---|---|---|---|
| `base-full` | 23 | 2,944 | 5,231 (4,630 to 6,681) | 5,502 | 0.46 s |
| `v2-full` | 26 | 2,623 | 5,089 (4,121 to 6,871) | 5,254 | 0.37 s |
| `base-slim` | 13 | 2,787 | 5,009 (4,020 to 7,372) | 5,134 | 0.30 s |
| `v2-slim` | 11 | 2,587 | 5,082 (4,057 to 7,314) | 5,362 | 0.32 s |

- **All 32 boots reached `running`, with no failed unit**, and every stop by libkrun's key powered
  off cleanly in 1.3 to 1.5 s (medians).
- **The slim kernel saves what it can.** libkrun copies 77 MB less into the computer's memory,
  12 ms; the kernel's own phase is 0.15 s shorter. The first `ssh true`, paired by round:
  `base-slim` against `base-full` −439 ms (95% interval −674 to +349 ms), `v2-slim` against
  `v2-full` −30 ms (−883 to +1,165 ms). At this load, systemd's 4 to 5 s hide both.
- **The rings cost a boot nothing these runs can tell**: `v2-slim` against `base-slim` −133 ms
  (−879 to +1,037 ms), `v2-full` against `base-full` −96 ms (−539 to +272 ms).
- These boots are slower than the kernel benchmark's 4.2 s, on the same disk and units: the host
  carried a load of about 22 instead of 5 to 8, and one boot's ext4 mount of the root took 1.2 s.

## What the reports cost

`scripts/bench.sh 8 3 raw/bench base-slim v2-slim`, the kernel benchmark's workload benchmark with
this folder's kernels: 8 rounds; in each round one fresh boot per kernel, in an order that
alternates, and the five workloads of the 29 November benchmark's `guest-bench.sh` 3 times in each
boot: 24 runs per workload and kernel. The host saved every record. The host's load average at the
start of a run: median 16.9, from 8.9 to 90.0, as other agents' work rose and fell within minutes
(`raw/bench/analysis.txt`).

| Workload | `base-slim`, median s | `v2-slim`, median s | wall time, paired by round | host CPU of the computer, paired |
|---|---|---|---|---|
| build (Git, `make -j8`) | 8.651 | 7.669 | −7.8% [−47.9%, +3.6%] | −1.6% [−7.9%, +4.5%] |
| checkout (4 switches) | 0.875 | 0.845 | −2.3% [−8.1%, +8.2%] | −0.1% [−7.0%, +2.4%] |
| `npm ci` (618 packages) | 7.443 | 5.780 | −12.0% [−57.2%, +7.8%] | −0.6% [−19.8%, +1.9%] |
| Docker build | 2.922 | 2.333 | −8.9% [−29.5%, +12.3%] | −0.5% [−22.5%, +2.8%] |
| 50,000 small files | 0.807 | 0.679 | −6.7% [−15.7%, +12.9%] | +0.0% [−11.4%, +7.3%] |
| the five, summed per run | | | −9.8% [−41.4%, +8.6%] | |

Per round, the median of a kernel's 3 runs over the other's; the median of the 8 ratios, and a 95%
interval from resampling the rounds. The host CPU is the whole `silo-boot` process: the computer's
processors, libkrun and the drain thread. It counts work done and not time spent waiting for the
host, which this load made long and uneven: in round 1, one of `v2-slim`'s runs of Docker's build
took 3.0 s and two took 6.8 s, at the same CPU.

- **Against the targets** (under 1% for the build, under 2% for `npm ci`, under 5% for the five):
  the medians show no cost at all, but at this load 8 rounds cannot bound it. The intervals' tops
  are +3.6% (build), +7.8% (`npm ci`) and +8.6% (the five) in wall time, +4.5% and +1.9% in CPU.
  The kernel benchmark measured version 1 at a load of 4 to 10, with tops of +0.73% and +2.32%.
  Version 2 is not shown within the targets here; nothing here puts it outside them.
- **1 of the 120 runs dropped records**: a run of the 50,000 files in round 1, at a host load of
  23, when the drain thread fell behind by 55,808 records and the file ring
  dropped 7,639 in one gap. The other 119 runs dropped nothing, and the rings never held more than
  516 (process) and 5,688 (file) records in them.

The rings during the workloads, per run (medians):

| Workload | process ring slots | file ring slots | a second | writes coalesced | drain thread's CPU |
|---|---|---|---|---|---|
| build | 41,523 | 11,340 | 6,712 | 64,679 | 109 ms |
| checkout | 159 | 57,546 | 68,292 | 4,710 | 7 ms |
| `npm ci` | 104 | 337,187 | 55,529 | 5,826 | 55 ms |
| Docker build | 960 | 140,865 | 60,829 | 58,310 | 19 ms |
| 50,000 small files | 123 | 250,838 | 369,632 | 0 | 9 ms |

- **The arguments are most of a build's records**: 3,112 forks, 2,999 execs and 3,128 exits carry
  36,180 pieces, mostly the compiler's command lines. `npm ci`'s names are 132,129 pieces.
- Against version 1 (the kernel benchmark: 16,684 records per build, 206,510 per `npm ci`), version
  2 writes about three times as many slots per build and 1.6 times as many per `npm ci`, for the
  arguments and the names.

## For the plan

Notes for the entries this bears on; nothing here is written in `plan/`.

- **`processes-from-inside-linux`:** everything its answer names runs in `kernel/0001-…-v2`, with
  continuation records for the arguments. Beyond what it names: the creator of each process (a
  serial number per process, kept in the task), cgroup moves, syncs, the TCP first packet at the
  socket and at the boundary's device, and raw block writes. The attacks it was taken against
  (modules, kexec, `/dev/mem`, killing the observer, unbinding its channel) stay closed, and the
  BPF route left open by the kernel benchmark, which only read `verifier.c`, is closed live:
  on `v2-full`, `fmod_ret`, `fentry` and `fexit` programs load but cannot attach (`-ENOTSUPP`:
  no function tracer, so no trampoline on arm64), and on `v2-slim` libbpf cannot even name a
  kernel function (no BTF). What BPF keeps on `v2-full` is watching beside Silo's calls; on
  `v2-slim`, the cgroup programs that systemd and Docker use.
- **`sources-number-their-lines`:** "process lifecycle records keep a count of their own so a file
  flood cannot break run chains" holds as two rings, each with its own numbers and drop count. With
  ring 1 not drained, 1,295,111 file records were dropped in one exact gap while ring 0 lost none
  of 300 execs, and the run's line of creators stayed whole (case 9). Drained every millisecond, the
  file ring took 1.77 million records a second with no drop.
- **`matching-reports-to-facts`:** its rules run as `matcher/match.py` against live reports and
  facts, and every hostile case it names behaves as it says (23 of 23 checks), with 0 false
  mismatches on 53,859 real reports. The tap's facts and the ring's reports are enough for it once
  the kernel gives a rename's old name (the overlay work directory of every `docker run` renames one
  file several times within one transaction).
- **`record-overhead-limit`, `record-speed-cost`:** for a Linux computer on a Mac, version 2's
  reports showed no cost at the median over 8 rounds (the five: −9.8% wall time; host CPU −1.6% to
  0.0%), but at this Mac's load the 95% intervals reach +3.6% (build) and +7.8% (`npm ci`): the
  1% and 2% targets are not shown here. The run to show them is the same `bench.sh` on a quiet
  Mac. Each run of a build now writes about three times version 1's records, for the arguments.
- **`linux-vm-engine`, `computers-linux-main-on-a-mac`:** the slim kernel is 16.5 MB instead of
  93.3 MB, builds in a third to a quarter of the time, and keeps systemd and Docker green. Its
  boot is 12 ms shorter in libkrun and 0.15 s shorter in the kernel; at this Mac's load the first
  `ssh true` did not move by more than its noise (about 5.0 s for all four kernels).

What I would change, for polarzero to weigh:

- **"Process lifecycle comes from kernel tracepoints" should read "from the places where the
  scheduler's tracepoints fire".** The case: a kernel without the tracing core cannot build
  tracepoints at all (the first slim build failed to link on `trace_event_buffer_reserve`), and
  keeping tracing only for Silo's probes keeps tracefs and trace events for root as well. Three
  direct calls next to `trace_sched_process_fork`, `_exec` and `_exit` give the same reports, with
  nothing to register.
- **"The two reports join by sequence number and remote address and port" can be defeated by one
  nftables rule**, and should have a second key. The case: `nft add rule ip t out ip daddr 1.1.1.1
  tcp flags syn tcp sequence set 12345678` in an `output` chain. The socket's report says ISN
  3,406,149,884; the device's report and the boundary say 12,345,678. The boundary still sees the
  connection and the matcher calls it unattributed, but no longer names the process. What I would
  add: the device's report also carries conntrack's original tuple (as it already does for UDP),
  which is computed before an `output` chain mangles the packet, so a socket's report joins its
  device report by (original source address and port, remote address and port) when the ISNs
  differ. Not built here.
- **"Is a mismatch only if the kernel also reported a sync of that file … and the disk source
  passed that sync's transaction" needs the sync's position, not only its transaction.** The case,
  from ext4's `ext4_sync_file()` and the tap's code rather than from a failing run (version 2 never
  compared at `i_sync_tid`): a file whose last change of time committed in transaction T is
  overwritten in place and fsynced. `i_sync_tid` is still T, long passed; the blocks reach the disk
  during the fsync, and the tap names them only at the next commit. Compared at T, that write would
  be a false mismatch.
  The report carries the first transaction to commit after the fsync and the file ring's number
  when the fsync began; only writes reported before it are settled, at that next transaction. A
  write after the fsync is reported again even within one transaction.
- **For whoever builds the device's report: a UDP flow's first packet must not be found through
  conntrack**, though the decision's UDP join can use conntrack's tuple. The case: at boot, DNS,
  NTP and DHCP left before Docker's rules turned conntrack on, and DHCP uses a raw socket; with
  conntrack's state as the test of a first packet, twenty of the boundary's UDP lines had no report
  and were flagged as hidden connections. A table of the last 64 flows per CPU at the device needs
  no conntrack (40 of 40 flows reported, and every UDP line of a whole run joined).
- **A raw block write is reported only through `write(2)`, io_uring and AIO.** The case: a
  `BLKZEROOUT` ioctl wrote a free block with no report, and the matcher named it as a write with no
  report while the count had no gap, as the decision wants for hidden writes. `fallocate()` on the
  device and a shared mapping of it are the same kind of path. Hooking them would make the report
  complete; the signal already catches them.
- **The tap's `write` facts should carry their block ranges.** A raw write into a file's blocks
  gives a `write` fact with a count of blocks and no range, so a `blkwrite` report cannot be
  compared with it; only blocks no file owns can be.
- **Silo's helper needs the serial number of the program it launches.** The harness found runs by
  an exec of `silo-run NAME`, which any process could imitate. Silo's helper knows the pid it
  started; the `fork` report gives (pid, start time) → serial number, which the helper can match
  with `/proc/PID/stat`'s start time. Exposing the serial number read-only (an LSM attribute under
  `/proc/PID/attr/`) would be simpler.

## What was not run, and what to know

- **Not run:** the KASAN and KCSAN builds that `processes-from-inside-linux` asks for before
  shipping (they need a Linux host with KVM); IPv6 (the `tcp_syn` and `egress` code handles it,
  gvproxy has no IPv6 route); Silo's own helper, recorder and boundary (the launcher stands in for
  them); a macOS computer.
- **UDP joins a process only through its `connect` report**, when exactly one process connected to
  that address and port: the `connect` report is made before the socket has a port. DHCP and other
  raw sockets have no socket report at all.
- **The host was loaded** by other agents' work, at a load average of 60 to 135 during the builds,
  the scenarios and the attacks, and 6 to 90 during the timed runs (medians 17 to 22). The
  kernels' build times and the boot times are therefore longer than the kernel benchmark's, and
  the workloads' intervals wider; the paired comparisons share the load round by round.
- **The base kernels** were built from the patch before its last two changes, which only touch
  `security/silo/silo.c` and are compiled out of them.
- **The matcher is Python**, not Zig (above), and reads a finished run's files rather than a live
  stream; marks are cuts of host time across the three sources.
- **The patch carries no `Signed-off-by`**: the kernel's DCO needs the person who sends it.
- **`research/README.md` has no row for this folder**: the brief allowed writing only in it.

## The folders

| Path | Holds |
|---|---|
| `kernel/` | `0001-security-silo-report-ring-v2.patch` (on Linux 6.12.119), `slim.config`, `silo-lsm.config`, `build.sh` |
| `launcher/` | `silo-boot`: libkrun's Rust API, the two rings' reader (`ring.rs`), the boundary relay (`boundary.rs`), the jbd2 tap read in place from `2026-11-29-jbd2-benchmark/observer/src/` |
| `matcher/` | `match.py`, the rules of `matching-reports-to-facts` |
| `scripts/` | `vm.sh` (one computer, the lock), `prep-base.sh`, `kb.sh`; the hostile cases (`scenarios.sh`, `guest-scenarios.py`, `inject.py`, `check-scenarios.py`); the attacks (`attacks.sh`, `guest-attacks.sh`, `bpf-attacks.c`, `check-attacks.py`); `compat.sh`; `flood.sh` and `check-flood.py`; `boot-bench.py`; `bench.sh`, `record.py`, `analyze.py` |
| `raw/` | What the runs printed: `scenarios/` (with the run's rings and facts, compressed), `attacks/`, `compat/`, `flood/`, `boot/`, `bench/` |

## Run it

On a Mac with Rust, Go, Python 3, zstd and the Command Line Tools, from this folder;
`/tmp/silo-r3-kernel` is the scratch folder (Unix socket paths must stay under 104 bytes):

```
B=/tmp/silo-r3-kernel; mkdir -p $B/{img,src,bin,key,kern,vm}
git clone https://github.com/libkrun/libkrun $B/src/libkrun && git -C $B/src/libkrun checkout 715c1c98
git -C $B/src/libkrun am $PWD/../2026-11-25-write-log/libkrun/*.patch \
  $PWD/../2026-11-29-jbd2-benchmark/libkrun/0003-*.patch $PWD/../2026-11-30-silo-kernel-benchmark/libkrun/0004-*.patch
ln -s $B/src/libkrun launcher/libkrun-src
(cd launcher && cargo build --release) && codesign -s - --entitlements ../2026-11-29-jbd2-benchmark/scripts/hypervisor.entitlements -f launcher/target/release/silo-boot
GOBIN=$B/bin go install github.com/containers/gvisor-tap-vsock/cmd/gvproxy@v0.9.0
../2026-11-29-jbd2-benchmark/scripts/fetch-image.sh $B/img          # Ubuntu 26.04, checked
curl -fsSLo $B/src/linux-6.12.119.tar.xz https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.119.tar.xz
ssh-keygen -t ed25519 -N '' -f $B/key/id
scripts/prep-base.sh                                                  # the base disk
scripts/kb.sh up && scripts/kb.sh build v2-slim base-slim v2-full base-full && scripts/kb.sh down
scripts/scenarios.sh $B/sc v2-slim                                    # the hostile cases, then the checks
scripts/attacks.sh raw/attacks v2-full v2-slim
scripts/compat.sh raw/compat v2-slim base-slim
scripts/run-timed.sh                                                  # flood, boot, workloads, coalescing
python3 -I scripts/boot-analyze.py raw/boot/boots.jsonl v2-slim:base-slim base-slim:base-full v2-full:base-full
python3 -I scripts/analyze.py raw/bench/runs.jsonl v2-slim base-slim
```

`kb.sh` boots its build computer with whatever `BOOT` names; here it ran with the kernel
benchmark's launcher, built the same way, while this folder's was being written.
