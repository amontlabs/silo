# Processes from inside, on Linux

## The choice

An agent's part, 29 November 2026. An agent runs `npm ci` inside main (29,000 file events), edits a
file via `mmap`, or accidentally or intentionally kills background processes as root.

The options:

- Built-in Silo LSM and tracepoints over a kernel-only lockless virtio ring (recommended). Silo
  already compiles and ships its own Linux 6.12 kernel (`linux-vm-engine`). Moving process,
  live file-mutation (`VFS` + `mmap` + `link`, including `tmpfs` and short-lived files) and socket
  emission into the kernel over a shared-memory ring cuts guest CPU from 4.6% on `npm ci` down to
  under 1–2%, removes `kill -9` and userspace vsock spoofing, catches `mmap` writes that `fanotify`
  misses, and stamps `(inode, generation)` and ext4 `jbd2` transaction ids directly. It costs
  maintaining a small, strictly non-blocking kernel LSM across LTS upgrades and gating it with
  KASAN/KCSAN tests.
- Userspace `fanotify` + eBPF probe over vsock, as the earlier answer proposed. It already measured
  4.6% guest CPU on `npm ci` (nearly hitting the 5% `record-overhead-limit`), misses `mmap` writes,
  and can be stopped or spoofed by root (even accidentally).

Recommended: built-in Silo LSM + lockless virtio ring, staying strictly a **report**
(`source: "kernel:<computer>"`, never a `fact`), because `root` with `CAP_SYS_ADMIN`, `bpf()` and
`nf_tables` can still reach kernel bugs and macOS computers cannot run a Silo-compiled kernel.

## polarzero's direction (29 November 2026)

polarzero chose the built-in Linux kernel LSM + lockless virtio ring over the userspace `fanotify`
probe (too much overhead and too easily killed, even accidentally) and asked to bring
`processes-in-the-record` into MVP so live process and in-memory file reports ship beside the
outside disk facts.

## Kernel implementation details for builders

- **Kernel build:** Silo's Linux 6.12 LTS kernel built with `CONFIG_MODULES=n`, `kexec` off,
  `/dev/mem` off, `lockdown=integrity`, and Docker/systemd dependencies built in
  (`CONFIG_CGROUP_BPF`, overlayfs, namespaces, bridge, veth, nftables, binfmt_misc, fuse, loop).
- **Hooks:** Built-in Silo LSM + tracepoints covering fork/exec/exit (on its own kernel ring count
  so file floods cannot break run attribution), VFS mutations (create, unlink, rename, link, write,
  `O_TMPFILE`+`linkat`, plus raw `/dev/vda` device writes with byte range), `mmap` dirtying
  (`file_modified` / `page_mkwrite`), and socket first-transmit + boundary NIC egress
  (`net_dev_xmit`, carrying TCP ISN; `tcp_v4_connect` is too early). For ext4 metadata/name ops,
  read the `jbd2` transaction id from the `jbd2_handle_start` tracepoint in the same task rather
  than `current->journal_info` (which is `NULL` in VFS LSM and fsnotify hooks); for `fsync`, read
  the committed `i_datasync_tid`/`i_sync_tid`. Record cgroup moves and `ptrace` as `process`
  reports; use systemd scopes for per-run CPU/memory totals only, not run membership.
- **Transport:** Kernel-only lockless shared-memory virtio ring drained by `silo-helper` (never
  blocking inside VFS/LSM locks; drops on full increment an atomic drop counter and emit a `gap`).
  Never use synchronous hypercalls per file event.
- **Raw block writes:** Do not rely on `CONFIG_BLK_DEV_WRITE_MOUNTED=n` (whole-disk `/dev/vda`
  writes still bypass it and ext4 maintainers advise against it in production); the outside
  `virtio-blk` write hook catches raw disk writes.
- **Hostile test list:** `kill -9`, `mmap`+`close`+mutate, `io_uring`, `O_TMPFILE`+`linkat`, raw
  `/dev/vda` writes, and multi-threaded `tmpfs` ring floods.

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
