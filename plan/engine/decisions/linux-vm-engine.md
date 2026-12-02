# Which virtual machine monitor runs Linux computers

## The choice

An agent's part, 30 November 2026 (updated with M4 Max measurements). You run Linux computers on
your Mac, and later the same computers on a Linux host. Something has to run the virtual machine.

The options:

- libkrun 2.0, with Silo's own patches (recommended). One library on a Mac and on Linux, led by
  Red Hat with several regular maintainers. Verified on polarzero's Mac on 30 November 2026: a
  328-line Zig helper on libkrun's C interface boots Ubuntu 26.04 with systemd and Docker, accepts
  Silo's network stack over a socketpair, gives idle memory back to macOS (in `replace` mode plus
  guest idle reclaim), matches native `F_FULLFSYNC` disk durability, and runs each computer in its
  own helper process. It costs live memory forks for now (a Linux fork starts with a cold boot in
  2.8 s on a trimmed disk with Silo's initrd-free kernel, until memory snapshots land upstream or
  Silo adds them) and building the Mac window for `linux-screen`.
- MicroSandbox. It forks a running computer today, on a Mac and on Linux. It costs what the old
  Silo already paid: 24 patches and regressions at each upgrade, no way to plug in Silo's network
  stack, no idle memory returned on a Mac, and a copy of libkrun 653 commits behind upstream.
- Apple's Virtualization framework on the Mac, another virtual machine monitor on Linux. Measured
  on polarzero's Mac on 30 November 2026: it returned 0 MiB of idle memory, and driving its
  traditional balloon made it hold the entire 8 GiB guest RAM (8,208 MiB) because Ubuntu zeroes
  newly allocated balloon pages. It also requires maintaining a second engine on Linux hosts.

Recommended: libkrun 2.0 with Silo's patches. Every Apple Silicon check passed on 30 November
2026; the remaining gates are a soak test of SSH over vsock before shipping and the Linux-host KVM
check before `linux-server-host`.

## Notes

The answer is polarzero's view, given on 19 November 2026, and not yet taken. polarzero also said
it is decided when the time comes. In polarzero's words: everything is open source, and patches
are cheap to write with agents; what Silo would add is mostly convenience: snapshots, the screen,
smoother use.

The research, with its sources and dates, is at the end of these notes. The facts below are as of
19 November 2026.

## Why libkrun rather than MicroSandbox

- libkrun runs on a Mac and on a Linux host, which `engine-on-linux` needs. Apple's framework runs
  only on a Mac, and Firecracker and Cloud Hypervisor only on Linux, so each would mean a second
  Linux engine.
- MicroSandbox is built on libkrun. What it adds on top (the network stack and its rules, secrets,
  images, checkpoints) is what Silo's design builds itself. What Silo needs is the VM library
  underneath.
- libkrun takes Silo's network stack through a socket, returns freed memory on a Mac since
  1.19.8, runs a VM in the process that calls it (the helper of `processes`), and has a C
  interface for the Zig engine. MicroSandbox does none of the four.
- libkrun is led by Red Hat with several regular maintainers. MicroSandbox rests on two founders
  and one new committer, and its own copy of libkrun is 653 commits behind upstream.
- Most of what broke in MicroSandbox for the earlier code of Silo was in its snapshot store and
  disk layers, which Silo would replace.

## What libkrun lacks

- Memory snapshots and forks of a running computer. MicroSandbox has them working, on a Mac and on
  Linux: this is the strongest point in its favour. Upstream has one pull request, for the Mac
  only, wanted by the maintainers and put off until after libkrun 2.0. 2.0 is not out and has no
  date, the pull request has had no commit since 15 July, copy-on-write restore (which forking
  needs) is not written, and nothing exists for Linux hosts. Nobody has given a date; getting it
  sooner means Silo doing the work.
- A window for the screen: `linux-screen`.

## Measured before deciding

To find out:

1. A Zig helper boots the Ubuntu image on libkrun through its C interface, with its traffic sent
   to a stub network stack over a socket, on a Mac and on the Linux test machine.
2. How long a fork takes from a cloned disk with a cold boot.
3. Whether systemd and Docker run in that image.
4. How much memory an idle computer gives back on a Mac.
5. How fast the work folders are, against the budget of `speed-budgets`.

## The research

Research of 19 November 2026. Every fact is dated by its source; facts change, so check the date
before relying on one.

The question: which engine runs Silo's Linux computers, on a Mac now and on a Linux host later.
The candidates that matter are MicroSandbox, libkrun (which MicroSandbox is built on), Apple's
virtualization framework, and, for Linux hosts only, Firecracker and Cloud Hypervisor.

### 1. What Silo needs from it

From the design (sections 3, 6 and 9):

- Every computer's traffic goes through Silo's own network stack, never a built-in NAT or a
  built-in policy layer.
- Disk checkpoints and forks that share blocks; memory checkpoints and forks of a running computer
  later.
- Memory given back to the host when a computer is idle.
- One helper process per computer, so that the engine can restart without stopping computers.
- A full Ubuntu with systemd and Docker inside.
- A Linux desktop that an agent drives and the user watches in a native window.
- Fast work folders, measured before adoption (an 8x slowdown on parallel file work is the
  failure to avoid).
- An interface the engine, written in Zig, can link through C.
- The same engine on a Mac (Apple Silicon, arm64 guests) and on a Linux host (Decided:
  `engine-on-linux`), and later on a shared server or a cloud (Decided: `where-it-runs`).

What Silo does not need from an engine, because the design builds it: a network policy layer,
secret substitution, an OCI image pipeline, a catalog database, SDKs, a cloud.

### 2. MicroSandbox

[superradcompany/microsandbox](https://github.com/superradcompany/microsandbox), Apache-2.0,
Rust. Each sandbox is a libkrun VM run by the company's own copy of libkrun,
[superradcompany/libkrun](https://github.com/superradcompany/libkrun), published as `msb_krun`.

**Activity and team** (GitHub API, 19 November 2026)

- 9,136 stars (8,620 on 9 October), 80 contributors, 112 open issues.
- Nine releases from v0.7.8 (9 October) to v0.7.16 (18 November). Still pre-1.0.
- 122 commits on `main` from 10 October to 19 November: the two founders 73, one new regular
  committer 17, the rest from occasional contributors. The GitHub organisation lists two members.
- Of the newest 100 issues (8 October to 19 November), 97 were opened by people outside the core
  team, and a core maintainer commented on 26 of them (median first comment 5.4 hours). The other
  71 had no maintainer comment.
- npm downloads: 700,716 in September, 897,442 in October
  ([npm API](https://api.npmjs.org/downloads/range/2026-10-01:2026-10-31/microsandbox)).
- The hosted cloud is still a private beta. No blog post since 1 June 2026.

**Security advisories**
([list](https://github.com/superradcompany/microsandbox/security/advisories)): 14 in total, 10
published since September, 2 critical. They sit in the volume and copy API, snapshot import and
capture, the root-disk journal, the catalog database and the network policy layer. None is a
VM escape.

**What it offers Silo**

- Memory snapshots and live forks of a running VM with copy-on-write memory, on macOS, Linux and
  Windows, since v0.7.0 (16 September 2026). This is its main advantage: no other open-source
  engine found offers it for Linux guests on a Mac.
- A detached VM survives the program that created it and can be reattached by name
  (`docs/sandboxes/lifecycle.mdx`).
- It boots a raw or qcow2 disk image, so a full Ubuntu is possible; systemd as the first process
  works with `--init auto`, with open bug
  [#1676](https://github.com/superradcompany/microsandbox/issues/1676).

**Where it falls short for Silo**

- **No way to plug in Silo's network stack.** Its network stack (smoltcp) is built into the
  runtime; no SDK or C option takes a socket or raw frames.
- **Memory is not given back on a Mac.** Open issue
  [#1938](https://github.com/superradcompany/microsandbox/issues/1938) (25 October): free page
  reporting does nothing on macOS. Upstream libkrun fixed this on 20 October
  ([libkrun#931](https://github.com/libkrun/libkrun/pull/931)); `msb_krun` has not taken it.
- **Its copy of libkrun drifts.** 146 commits ahead of upstream and 653 behind, with no common
  commit since 27 February 2026. No upstreaming pull requests from the company were found.
- **No stable C interface.** The only one is the Go SDK's FFI layer (`microsandbox_go_ffi.h`,
  about 200 functions), shaped for Go and not promised stable.
- **No screen yet.** A maintainer says virtio-gpu is planned for 0.8.x
  ([#1805](https://github.com/superradcompany/microsandbox/issues/1805)).
- **Silo already pays for it.** The old Silo carried 24 patches and about 16,600 lines on top of
  MicroSandbox, and each upgrade brought regressions (plan notes, tag `plan-2026-11-18`,
  `vm-runtime`). Most of the pull requests sent upstream fix its snapshot store, disk layers and
  compaction, which are the parts Silo's design would replace.

**How its snapshots are built.** In two layers:

- In `msb_krun`: capture and restore of every virtual device, the processors and memory, per
  platform (`src/vmm/src/{device_state,memory_state,execution_state,memory_capture}.rs`,
  `src/vmm/src/{macos,linux,windows}/vstate.rs`). It is a Rust interface; the C header exports no
  snapshot function. In all, the copy adds about 65,000 lines to the upstream commit it started from, tests included.
- In MicroSandbox itself: about 64,000 lines of checkpoint and snapshot code in the runtime and
  the SDK, tied to its disk layout (EROFS layers in a VMDK) and its catalog database.

### 3. libkrun

[libkrun/libkrun](https://github.com/libkrun/libkrun) (formerly `containers/libkrun`),
Apache-2.0, Rust with a generated C interface. Led by Sergio Lopez (Red Hat). Runs on KVM (Linux),
HVF (macOS on Apple Silicon) and WHP (Windows).

**Activity** (GitHub API, 19 November 2026)

- 2,930 stars. Releases v1.19.6 (29 September), v1.19.7 (22 October), v1.19.8 (6 November).
- More than 100 commits since 1 October. Top contributors by commits: 732, 292, 174, 163.
- `main` is libkrun 2.0, which breaks the 1.x interface; production use is told to take the
  newest `stable-*` branch. The new native Rust interface with a generated C interface was merged
  on 11 September ([#718](https://github.com/libkrun/libkrun/pull/718)). On 1 September a
  maintainer expected 2.0 in about four weeks; no 2.0 tag exists on 19 November.

**Against Silo's needs**

- **Own network stack: yes.** `krun_net_device_new_unixgram_fd` and its stream and path variants
  connect the VM's network card to a socket, with raw frames
  ([`include/libkrun.h`](https://github.com/libkrun/libkrun/blob/main/include/libkrun.h)). TSI,
  the mode that bypasses a network stack, is a flag on the vsock device and can be left off.
- **Memory given back: yes, on a Mac too.** Free page reporting; since v1.19.8, reclaimed memory
  is returned to macOS.
- **One process per VM: yes.** libkrun runs the VM in the process that calls it, which is the
  design's helper per computer.
- **Disk images:** raw, qcow2, VMDK. Forks that share blocks are Silo's to build (APFS clones on
  a Mac, reflinks on Linux).
- **Memory snapshots and forks: not yet.** Upstream has none. An outside contributor's pull
  request ([#762](https://github.com/libkrun/libkrun/pull/762), about 3,200 lines) saves and
  restores a running VM on HVF; lazy copy-on-write restore is planned
  ([RFC #748](https://github.com/libkrun/libkrun/issues/748)). The maintainers want snapshots for
  2.x and, on 1 September, put the review off until after 2.0, then expected in about four
  weeks. On 19 November:
  - 2.0 is not out, and no newer date was found.
  - The pull request's last commit is from 15 July and its last activity from 24 September. It
    may need rework against the new interface.
  - Restore loads all of memory up front. Copy-on-write restore, which forking needs, is planned
    but not written.
  - Nothing exists for KVM: one person offered on 24 September to start it.
  - No date has been given by anyone. Getting it sooner means doing the work.
- **Screen: the plumbing, not the window.** A virtio-gpu device (with Venus for GPU drawing), a
  display interface the host program implements (configure a screen, receive each frame and its
  changed area), and an input interface the host program feeds
  ([`src/display/libkrun_display.h`](https://github.com/libkrun/libkrun/blob/main/src/display/libkrun_display.h)).
  The only viewer upstream is a GTK example for Linux. For Silo, the Swift app would draw the
  frames.
- **Full Ubuntu with systemd:** not established by this research.
- **Work folders:** virtio-fs with a DAX window and cache options. No speed numbers found.

**A screen on a Mac: what exists outside upstream.**
[fxgl/steamac](https://github.com/fxgl/steamac) (Apache-2.0, started 4 October 2026) runs
SteamOS on libkrun on Apple Silicon and carries
[patches](https://github.com/fxgl/steamac/tree/main/host/libkrun/patches) against upstream.
Against what Silo's issue [#1805](https://github.com/superradcompany/microsandbox/issues/1805)
asks for:

| Wanted | Upstream libkrun, 19 November 2026 |
|---|---|
| The screen in a window, with keyboard and mouse | The interfaces exist; the Mac window is Silo's to write |
| A hardware cursor | No: the display interface has none |
| Resolution follows the window | No: steamac patch 0012 |
| Sound | Upstream removed its built-in sound device for a vhost-user one; steamac's CoreAudio backend (0014) is not upstream |
| GPU frames shown directly | Not upstream: steamac patches 0007 to 0009 |

steamac's input fixes (0004, 0005) and the scanout fix (0006) are upstream since 28 September.

### 4. Apple's virtualization framework, for Linux guests

Closed, Apple. Silo uses it for macOS computers (Decided).

- **Own network stack: yes.** `VZFileHandleNetworkDeviceAttachment` carries raw frames over a
  datagram socket
  ([docs](https://developer.apple.com/documentation/virtualization/vzfilehandlenetworkdeviceattachment)).
- **No count limit for Linux guests.** The two-VM limit applies to macOS guests only (Apple
  developer support, [September 2026](https://developer.apple.com/forums/thread/845455)).
- **Memory save and restore:** macOS 14 and later. Restore needs a matching configuration and the
  same machine identifier, and a file from a newer macOS is refused
  ([forum](https://developer.apple.com/forums/thread/782007)). Tart shipped suspend and resume for
  Linux VMs on 17 November 2026 ([PR](https://github.com/openai/tart/pull/1297)). Restoring one
  saved state as a second, separate VM: no evidence found. No live fork.
- **Memory given back:** a traditional balloon only. Apple's `container` documentation says freed
  guest memory is not returned to the host
  ([technical overview](https://github.com/apple/container/blob/main/docs/technical-overview.md)).
- **Screen:** native, `VZVirtioGraphicsDeviceConfiguration` shown in `VZVirtualMachineView`.
- **macOS 27** (WWDC 2026, [session 224](https://developer.apple.com/videos/play/wwdc2026/224/)):
  DiskImageKit with copy-on-write overlay layers, USB passthrough, Secure Boot for Linux.
- **Runs only on a Mac**, so a Linux host would need a second engine.

### 5. For Linux hosts and a cloud only

- **Firecracker** (Apache-2.0, AWS; v1.18.0 on 9 November 2026): full and diff snapshots,
  copy-on-write memory from the snapshot file, userfaultfd restore, free page reporting
  ([snapshots](https://github.com/firecracker-microvm/firecracker/blob/main/docs/snapshotting/snapshot-support.md)).
  E2B, Fly and Vercel run on it. No macOS.
- **Cloud Hypervisor** (Apache-2.0 and BSD-3; v54.1 on 11 November 2026): snapshot and restore
  with copy, on-demand and copy-on-write memory, live migration
  ([docs](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/docs/snapshot_restore.md)).
  Modal's VM sandboxes run on it. No macOS.

Either would mean a second engine beside the one on the Mac.

### 6. Others considered

- **Apple `container` and Containerization** (Apache-2.0): Apple's own NAT-style network,
  memory not returned, no checkpoints, Swift only.
- **smolvm** (Apache-2.0, libkrun): claims memory snapshots and copy-on-write branches; one
  developer has 2,042 of its commits.
- **Docker Sandboxes:** closed, a command-line tool, not embeddable.
- **Tart:** now under the `openai` organisation on GitHub, under FSL-1.1-ALv2, which bars
  competing use.
- **OrbStack:** closed, paid for business use.

### 7. Building on libkrun with Silo's own patches

What it would take, from the facts above:

- **Silo builds** disk checkpoints and forks, a small guest agent or SSH, the network stack (planned
  anyway), and the Mac window for the screen.
- **Silo gives up for a while** memory snapshots and forks of a running computer, until they land
  upstream or Silo carries them. The design already starts Linux checkpoints with the disk only
  (9.7).
- **This is MicroSandbox's strongest point.** It has memory snapshots and forks of a running
  computer working today, on a Mac and on Linux. With libkrun, Silo either goes without them for
  an unknown time or builds them.
- **Two ways to get memory snapshots.** Port them from `msb_krun` into Silo's own copy, or help
  [#762](https://github.com/libkrun/libkrun/pull/762) land upstream. The first means carrying
  thousands of lines of device and memory state code against an upstream in the middle of its 2.0
  rewrite, the way `msb_krun` fell 653 commits behind. The second leaves nothing to carry once
  merged. Both copies are Apache-2.0, so `msb_krun`'s code can serve as a reference with credit.
- **Patches to the engine are boundary code.** Snapshot, device and display code runs in the
  helper process, which is what a hostile guest attacks: guest-controlled state is read back on
  restore. Most of MicroSandbox's 2026 advisories were in exactly these convenience layers
  (snapshot capture and import, the disk journal, file copy).

### 8. To measure before deciding

1. A Zig helper boots the Ubuntu image on libkrun through its C interface, with traffic going to
   a stub network stack over a socket, on a Mac and on the Linux test machine.
2. How long a fork takes from a cloned disk with a cold boot.
3. Whether systemd and Docker run in that image.
4. How much memory an idle computer gives back on a Mac.
5. Work folder speed against the 8x budget.

## From Guillotine

Agent, 22 November 2026. Lessons from Guillotine and guillotine-mini (evmts) that apply to this
entry, for
whoever builds it.

- **Pin and verify what is fetched.** Keep a content hash for every fetched dependency, image or
  parameter set, and check it when it is fetched. Kernels, base images and libkrun builds that make
  a computer are checked by hash before use.
  ([source](https://github.com/evmts/guillotine-mini/blob/edafd394bc0aa48a9691b037da36b6f36525121a/build.zig.md?plain=1#L494))

## On a Linux host (24 November 2026)

An agent's part, 24 November 2026, from each project's documentation; the full table is in
`research/2026-11-24-linux-host/README.md`. It does not change the answer.

- **What libkrun keeps on Linux.** One engine for both systems (`macos-and-linux-consistent`), and
  the computer's frames handed to Silo's network stack over a unix socket, the same route as on
  the Mac. libkrun's 2.0 interface on its main branch can also pause and resume a computer and
  check for nested virtualization. Firecracker takes a tap device only, which puts the kernel's network between the
  computer and Silo's stack, and reads raw disks only, which rules out qcow2 on ext4.
- **What it costs there.** A fork of a running computer, which matters most on a server (the case
  of `linux-server-host`). Cloud Hypervisor has memory snapshots today, reads qcow2, and can hand
  frames to a user-space stack through vhost-user, so Silo's boundary could stay in front. It
  costs a second engine to build on and keep alike.
- **A case to bring back to polarzero.** If libkrun's memory snapshots
  ([#762](https://github.com/libkrun/libkrun/pull/762)) have not landed when `linux-server-host`
  is built, the choice is between cold forks on servers and Cloud Hypervisor on Linux hosts only.
- **Measurement 1 above needs a machine with `/dev/kvm`.** The Linux cloud containers agents work
  in have none (the one of 24 November 2026 had KVM's modules in its kernel, without the device),
  so it needs a rented dedicated server or a cloud instance with nested virtualization.

## If main is a Linux computer

An agent's part, 25 November 2026, from [option B's specs](../../../research/2026-11-25-linux-main/README.md). Each of the five measurements above is a test of the
kit written for a Linux host with KVM (K01, K06, K02) or for the Mac (L2, L3), with the outcome that
keeps or reopens the choice. Read again on 25 November 2026: libkrun's `main` is still the untagged
2.0 interface, which has pause and resume, an orderly stop on an arm64 Mac, an external kernel and
a generic vhost-user device (Linux only); the newest release is 1.19.8, which has no pause. A
helper for a Linux main would pin a commit of `main`. Two patches are proposed on top: a hook in
the block device (extended before upstreaming to pass write payloads for registered byte ranges such
as ext4 journal extents alongside the dirty-block log, for cheap checkpoints and decoupled live
file facts) and a kernel-only lockless virtio ring for Silo's built-in Linux kernel reports
(`processes-from-inside-linux`). They are the first entries for `libkrun-patches` and
`engine-patch-review`.

## Live forks on Apple's framework for Linux-style guests (30 November 2026)

Agent, 30 November 2026, from
[`research/2026-11-30-kido-reference/`](../../../research/2026-11-30-kido-reference/README.md).
Section 4 above says no evidence was found for restoring one `Virtualization.framework` saved state
as a second, separate VM. [kido](https://github.com/kido-sh/kido) (Apache-2.0, commit `8e598c95`)
implements concurrent live forks from one `saveMachineStateToURL:` file under
`VZGenericPlatformConfiguration` and `VZLinuxBootLoader` (`vmm/kido-vmm.m`,
`internal/runtime/snapshot.go`, `vmm/nat_proxy.c`). Each fork clones `vm.vzsave`, `machine.id` and
`disk.img` on APFS, and puts a stateless 1:1 L2/L3 NAT translator in front so sibling forks keep
their frozen guest IP and MAC without colliding on `vmnet`. On macOS 27 it implements that
translator with `VZCustomVirtioDevice` (`supportsSaveRestore = YES`).

This was read in source only and not run on a Mac. It applies to Linux-style guests under
`VZGenericPlatformConfiguration`, not to macOS guests (`VZMacPlatformConfiguration`). It does not
change the `libkrun` choice on its own because Apple's framework still runs only on a Mac and still
does not return freed guest memory to macOS as `libkrun` does. It is worth checking on a Mac only
if one of `libkrun`'s five measurements fails or if Silo ever needs a save/restore-capable
`VZCustomVirtioDevice` on macOS 27.

## Measured on this Mac (30 November 2026)

An agent's part, 30 November 2026, from
[`research/2026-11-30-libkrun-mac-benchmark/`](../../../research/2026-11-30-libkrun-mac-benchmark/README.md),
[`research/2026-11-30-silo-kernel-benchmark/`](../../../research/2026-11-30-silo-kernel-benchmark/README.md)
and [`research/2026-11-30-apfs-checkpoints-durability/`](../../../research/2026-11-30-apfs-checkpoints-durability/README.md)
on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5). Stale measurement 5 ("how fast the work
folders are") no longer applies because `device-not-shared` forbids shared host folders; the
computer's own virtual disk was measured against native Mac APFS instead.

- **Zig C-FFI helper, systemd, Docker and orderly stop:** A 328-line Zig helper importing
  `include/libkrun.h` (`libkrun` `main` `715c1c98` + Silo patches) booted Ubuntu 26.04 arm64 with
  systemd `running` (0 failed units across all boots), Docker 29 building images and running
  bridged containers with published ports, and 34 of 34 orderly shutdowns via
  `krun_vmm_handle_shutdown` in 1.09–2.53 s (median 1.37 s).
- **Silo's custom Linux 6.12.119 kernel (no initrd):** Built reproducibly (bit-identical `Image`),
  booted straight from `/dev/vda1` with 0.19 s kernel time (down from 1.15 s after disabling
  `RAID6_PQ_BENCHMARK` and `MD_AUTODETECT`), reached SSH banner in 2,268 ms vs 4,556 ms for
  Ubuntu+initrd, answered `ssh true` in 2.79 s on a trimmed Ubuntu disk (4.23 s untrimmed vs 5.01 s
  Ubuntu), ran 5 workloads 3.5% faster than Ubuntu's 7.0 kernel, and blocked `modprobe`, `kexec`,
  `/dev/mem`, `/dev/port`, `/proc/kcore` and `/boot` overwrite.
- **Idle memory on Apple Silicon (critical config findings):**
  - `libkrun`'s default free-page reporting uses `madvise(MADV_FREE)` and returns **0 MiB** on
    macOS (`5,776 -> 5,715 MiB` after freeing 4 GiB). The helper **must** call
    `krun_balloon_device_set_free_page_reporting_mode(KRUN_FREE_PAGE_REPORTING_MODE_REPLACE)`,
    which returned **4,058 MiB** (`5,770 -> 1,712 MiB`) within 5 s.
  - After realistic work (Git `make -j8` + `npm ci`) and 300 s idle, `replace` alone still held
    3,822 MiB because Linux keeps page cache and sub-2 MiB fragments. Guest idle reclaim
    (`memory.reclaim` + `compact_memory`) dropped `3,542 -> 1,972 MiB` within 20 s.
  - Apple's Virtualization framework returned 0 MiB left alone, and driving its traditional balloon
    to 2 GiB inflated footprint to **8,208 MiB** (full 8 GiB guest RAM) because Ubuntu zeroes pages
    on allocation.
  - `libkrun` currently reads the kernel/initrd into host heap buffers that macOS keeps dirty
    (156.5 MiB here); Silo's patches should load the kernel straight into guest RAM.
  - Measure with `phys_footprint` (`proc_pid_rusage`), not `ps` RSS or `footprint`'s summary.
- **Virtual disk vs native Mac APFS (`full` = `F_FULLFSYNC`):** Synced 4 KiB writes ran at 0.94×
  native (219 vs 232 writes/s), Git build 1.05× (7.85 vs 7.41 s), Git checkouts 0.41× (0.94 vs
  2.21 s), 50k small files 0.10× (0.78 vs 7.65 s), 1 GiB sequential `O_DIRECT` 0.36× (1,104 vs
  3,115 MB/s). Sync mode `full` cost nothing measurable except +83% on `docker build`; the helper
  must set `full` explicitly (libkrun defaults to `relaxed`). Stock libkrun (`imago 0.2.6`) already
  punches APFS holes via `F_PUNCHHOLE` (4,096 MiB reclaimed in 1.04 s with `fstrim`); online
  `mount -o discard` slowed `npm ci` by +4.1% across all 4 rounds, so use `nodiscard` + periodic
  `fstrim`.
- **Cold forks from a live dirty disk:** Live APFS `clonefile()` took 0.8 ms median (80.5 ms max)
  with 35/35 synced markers preserved and fresh identity (`systemd.machine_id=`,
  `systemd.hostname=`, MAC, 8–21 ms SSH host-key unit). Pausing adds no consistency benefit for
  disk-only forks, and `krun_vmm_handle_pause` is asynchronous unless patched (`pause_wait()` in
  `2026-11-30-apfs-checkpoints-durability/patches/0004`).
- **Implementation catches to fix before shipping:**
  1. Give the default console a pseudo-terminal and copy from it into `console.log` (passing a
     plain file sends hvc0 to libkrun's stderr log instead).
  2. Reset the guest wall clock on resume (`libkrun` hides paused time from the virtual timer).
  3. Soak-test SSH over vsock: 2 of ~230 fresh post-fork connections hung 60 s around libkrun's
     `deferring proxy removal` log.
  4. Size both ends of any `socketpair` passed to `krun_net_device_new_unixgram_fd` (macOS defaults
     to 2,048-byte datagram send buffer), and do not use libkrun's `unixstream` transport (an empty
     frame from guest root panics its network thread).
- **Still to verify:** Linux-host KVM run before `linux-server-host`.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-vm-kernel-patches-exploit-audit`,
`research/2026-12-01-vm-kernel-wave2-counter-audit` and
`research/2026-12-01-linux-vm-hostile-design-and-tla` (on their audit branches, not yet on `main`).
The list of Silo's libkrun patches gains three changes:

- Patch `0003` copies each written piece once into a bounce buffer of at most 1 MiB, instead of
  reading the guest's buffer again after the write. Root rewrote the buffer in between and made the
  hook record bytes not on the disk in 192 of 300 writes; the same code sized a host buffer at
  64 MiB for a computer with 1 MiB of memory.
- A device-tree seed (`kaslr-seed`, `rng-seed`), so the kernel gets KASLR.
- A timeout for half-closed connections in patch `0013`.

The notes should also say that the vsock freeze, where one SSH client that stops reading freezes
libkrun's event loop, stalls `pause_wait` too, and that a pause that times out in patch `0004` stays
queued and lands later.
