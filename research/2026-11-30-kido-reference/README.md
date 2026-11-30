# Reference notes from kido

Research of 30 November 2026, by an agent, for polarzero.
[kido](https://github.com/kido-sh/kido) (Apache-2.0) boots open-source Darwin micro-VMs on Apple
Silicon Macs and ARM64 Linux hosts. This note records what kido actually runs, why it does not
replace a macOS computer for Silo, and two VMM techniques from its source that are worth checking
when Silo revisits Linux forks or Apple's Virtualization framework.

Everything below was read in source on 30 November 2026 (`kido-sh/kido` commit `8e598c95` of
29 November 2026, and `kido-sh/darwin` `README.md` and `LICENSING.md`). Nothing was installed or
run on a Mac. This report changes no verdict in `plan/`.

## In short

- **kido does not run macOS.** It runs [KidoDarwin](https://github.com/kido-sh/darwin), an
  open-source Darwin system built from PureDarwin and Apple's open-source XNU, packaged by
  `xnu-loader` as an ARM64 Linux kernel image (`0x644d5241`) over an ext4 root disk. On a Mac,
  `vmm/kido-vmm.m` boots it with `VZLinuxBootLoader` and `VZGenericPlatformConfiguration`, never
  `VZMacOSBootLoader`. It cannot run Xcode, `CoreSimulator`, GUI apps, AppKit, UIKit or Apple's
  proprietary frameworks, so it does not replace a macOS computer in Silo.
- **Concurrent live forks under `Virtualization.framework` (Linux-style VMs only).**
  `vmm/kido-vmm.m`, `internal/runtime/snapshot.go` and `vmm/nat_proxy.c` restore multiple concurrent
  forks from one `saveMachineStateToURL:` file under `VZGenericPlatformConfiguration` and
  `VZLinuxBootLoader`. Each fork clones `vm.vzsave`, `machine.id` and `disk.img` on APFS and places
  a stateless 1:1 L2/L3 NAT translator in front so sibling forks keep their frozen guest IP and MAC
  without colliding on `vmnet`. On macOS 27 it implements that translator as a `VZCustomVirtioDevice`
  (`KidoVirtioNet`) with `supportsSaveRestore = YES`. This applies to Linux-style guests only and
  was not run on a Mac here.
- **ARM64 KVM snapshot reference and post-fork checks.** `vmm-linux/src/snapshot.rs` and
  `vmm-linux/src/virtio/cow.rs` (Rust, Apache-2.0) implement ARM64 KVM vCPU, vGIC, PCI and virtio
  state capture and restore with copy-on-write disk overlays. `benchmarks/fork_bench` runs five
  post-fork checks across sibling forks that apply directly once Silo forks running Linux computers.

## 1. Why KidoDarwin does not replace a macOS computer

kido boots a Darwin VM in about a second from a ~30 to 40 MB image, runs on ARM64 Linux KVM, and
avoids Apple's two-VM limit on macOS. It gets those properties because it does not boot macOS.

- **Boot path.** `xnu-loader` wraps Apple's open-source XNU kernel (`xnu-12377.121.6`) with an
  ARM64 Linux `Image` header (`ARM64_IMAGE_MAGIC = 0x644d5241`, `vmm-linux/src/boot.rs`) alongside
  an `initrd.cpio` kernel collection and an ext4 root disk (`docs/usage.md`). On macOS,
  `vmm/kido-vmm.m` passes those files to `VZLinuxBootLoader` on `VZGenericPlatformConfiguration`.
  To Apple's framework and to Linux KVM, the guest is a Linux-style VM running an open-source XNU
  kernel.
- **What is inside.** Apple's open-source XNU, `launchd`, `dyld`, `libSystem`, `objc4`,
  `libdispatch`, `IOKitUser`, parts of `Security` and `SystemConfiguration`,
  `swift-corelibs-foundation`, `toybox`, `zsh`, `LibreSSL`, `sqlite3`, `libcurl`, clean-room
  `Metal.framework` and `QuartzCore` shims over a custom `virtio-metal` device, and optional `kl`
  packages (`python3`, `swift-runtime`, `accelerate`, and an open-source `darwin-sdk` with stub
  `xcrun` and `xcode-select`).

### What is missing for Silo's macOS main

- No Xcode, no `xcodebuild`, no iOS Simulator (`CoreSimulator`), and no Apple SDKs or Keychain
  signing stack.
- No macOS desktop, WindowServer, AppKit, UIKit or SwiftUI. kido's README states that GUI apps do
  not run, which rules out `agents-drive-the-screen`.
- Incomplete binary compatibility. kido's README notes that tools still stop at launch with
  `Symbol not found` or `image not loaded`. Apple's proprietary binaries do not run, and there is
  no Rosetta for `x86_64`.
- Unaudited guest cryptography. `docs/security.md` and `kido-sh/darwin`'s `LICENSING.md` warn that
  the guest's `corecrypto` (used for kernel early RNG, `arc4random_buf`, `libSystem` symmetric
  primitives and `Security.framework` TLS certificate checks) is an unaudited fork with LLM-written
  changes and must not be relied on to protect anything.

Silo's macOS main (`main-on-macos-first`, `xcode-in-a-computer`, `computer-image`) exists so agents
can build and test Mac and iOS software with Xcode, simulators and real apps. For non-Apple work,
Silo already uses Ubuntu on `libkrun` (`mvp-scope`, `containers-on-macos`), which avoids Apple's
two-VM cap and macOS licence restrictions (`shared-host-system`) while running Docker, systemd and
standard Linux developer tools.

## 2. Concurrent live forks under `Virtualization.framework` (Linux-style guests)

Section 4 of `plan/engine/decisions/linux-vm-engine.md` (19 November 2026) noted that no evidence
was found for restoring one `Virtualization.framework` saved state as a second, separate VM.
kido's source implements that path for `VZGenericPlatformConfiguration` with `VZLinuxBootLoader`.

- **Save.** `vmm/kido-vmm.m` pauses the VM over `control.sock`, calls `saveMachineStateToURL:` to
  write `vm.vzsave`, and copies `machine.id`, the host/agent keys, `kernel`, `initrd.cpio` and
  `disk.img` (cloned on APFS). Live `virtio-fs` shares and active GPUs must be absent or detached
  before saving.
- **Restore and fork.** `internal/runtime/snapshot.go` (`vzRestore`) copies `machine.id`, clones
  `vm.vzsave` and `disk.img` on APFS, and starts `kido-vmm --restore-state vm.vzsave` with the
  original guest MAC and `--net-proxy ORIG_IP:ORIG_GW:ORIG_MASK:EXT_IP:EXT_GW`.
- **Avoiding network collisions across sibling forks.** Because `Virtualization.framework` requires
  a matching machine identifier and device layout on restore, every fork wakes up with the
  snapshot's frozen IP and MAC. `vmm/nat_proxy.c` translates Ethernet, ARP and IPv4/TCP/UDP headers
  (with RFC 1624 incremental checksum updates) between the frozen guest address and a unique
  external address per fork on `vmnet`.
- **macOS 27 custom virtio device with save and restore.** On macOS 27, `vmm/kido-vmm.m`
  (`KidoVirtioNet`) implements a VirtIO 1.0 network device through
  `VZCustomVirtioDeviceConfiguration` with `supportsSaveRestore = YES`
  (`customVirtioDeviceSaveStateForRestore:` and `customVirtioDeviceShouldRestore:saveState:`),
  replacing `VZFileHandleNetworkDeviceAttachment`. On earlier macOS versions it falls back to
  `VZFileHandleNetworkDeviceAttachment` over a Unix datagram socket pair
  (`startNatProxyAttachment`).

### Limits for Silo

- This path uses `VZGenericPlatformConfiguration` and `VZLinuxBootLoader`. It does not enable live
  forks of real macOS guests (`VZMacPlatformConfiguration` and `VZMacOSBootLoader`).
- It does not change the `libkrun` choice on its own. `Virtualization.framework` still runs only on
  a Mac (so a Linux host would still need a second engine), still lacks `libkrun`'s free page
  reporting back to macOS, and Silo routes every guest packet through its own boundary network
  stack (`network-stack`) rather than `vmnet`.
- If Silo ever reopens `Virtualization.framework` for Linux guests on a Mac, or needs a custom
  virtio device on macOS 27 that survives `saveMachineStateToURL:`, `vmm/kido-vmm.m` and
  `vmm/nat_proxy.c` are a direct Apache-2.0 reference to verify on a Mac first.

## 3. ARM64 KVM snapshot reference and post-fork checks

On ARM64 Linux hosts (`vmm-linux/`), kido runs its own Apache-2.0 Rust KVM VMM with live memory
snapshots and forks.

- **Snapshot implementation (`vmm-linux/src/snapshot.rs`, `vmm-linux/src/virtio/cow.rs`).**
  Captures and restores ARM64 vCPU registers, vGIC v2/v3 state, PL011/PL031, PCI and virtio queues
  into a versioned binary format (`KIDOSNP1`) with CRC32C checks, plus a hot-page prefault set
  (`KIDOHOT1`), ephemeral in-RAM or persistent CoW disk overlays (`MemCowDisk` / `KIDOCOW2`), and a
  daemon pool of pre-warmed empty slots (`kido-d`).
- **Five post-fork checks (`benchmarks/fork_bench/README.md`).** Every benchmark run checks five
  invariants across forked guests.
  1. Distinct 32-byte `/dev/random` outputs across 10 concurrent forks (zero collisions).
  2. Rotated host and guest credentials, with rejection of the snapshot's old tokens.
  3. Distinct MAC addresses, monotonic timer progression and synced UTC wall clock.
  4. CoW root disk write isolation between sibling forks.
  5. Hard disk-quota `ENOSPC` enforcement with clean VMM recovery.

When memory-snapshot forks land for Silo's Linux computers (`forks-of-running-linux`,
`checkpoints-with-memory`), this list gives a concrete test checklist beside the clock and
randomness notes already in `checkpoints-with-memory`.

## What this changes in the plan

Notes added, each "Agent, 30 November 2026":

| Entry | The note |
|---|---|
| `linux-vm-engine` | Updates Section 4 on `Virtualization.framework` live forks for Linux-style guests, noting kido's `saveMachineStateToURL:` + `nat_proxy` / macOS 27 `VZCustomVirtioDevice` path (read in source, not run on a Mac) and why it leaves `libkrun` unchanged |
| `forks-of-running-linux` | Adds kido's ARM64 KVM snapshot code and five post-fork checks as a reference for when memory-snapshot forks arrive on Linux |
| `main-on-macos-first` | Records why open-source Darwin (`KidoDarwin` under `VZLinuxBootLoader`) does not replace a real macOS computer |

## Not verified

- kido was not installed or run on a Mac. Live `vzRestore` forking across concurrent VMs,
  `VZCustomVirtioDevice` save/restore on macOS 27, and `fork_bench` numbers were read in source
  only.

## Sources

- `github.com/kido-sh/kido` at commit `8e598c9543cd24b09aa60d1cdc3cac6b189174ec` (29 November
  2026): `README.md`, `docs/usage.md`, `docs/security.md`, `docs/kl.md`, `vmm/kido-vmm.m`,
  `vmm/nat_proxy.h`, `vmm/nat_proxy.c`, `internal/runtime/snapshot.go`, `internal/runtime/vz.go`,
  `vmm-linux/src/boot.rs`, `vmm-linux/src/snapshot.rs`, `benchmarks/fork_bench/README.md`.
- `github.com/kido-sh/darwin` (`main`, read 30 November 2026): `README.md`, `LICENSING.md`.
