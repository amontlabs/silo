# How much memory an idle computer gives back

## The choice

An agent's part, 22 November 2026. A build in main takes 6 GB of memory, then main sits idle all
night. A macOS computer beside it does the same after an Xcode build. How much of that memory each
one gives back to your Mac decides how many computers fit.

The options:

- Measured at each release, against a target set first (recommended). One benchmark runs a build,
  waits five minutes and reads what each kind of computer still holds, on a Mac and on a Linux host.
  The numbers are published, and a kind of computer that misses its target or gives nothing back
  comes back to you. It costs a run of the benchmark at each release. Until its first run nobody
  knows whether a macOS computer gives anything back, so `idle-memory`, which polarzero took, is not shown
  to hold there.
- Measured once, before the first release. It costs what changes later: an update of macOS, or of
  what runs Linux computers, can stop memory coming back, and nothing would show it.

Recommended: measured at each release. A Mac holds a few computers, not fifty, and memory given back
is what lets them share it, so the number has to stay true.

## Notes

To find out.

| | Linux computer | macOS computer |
|---|---|---|
| Memory given back when idle | libkrun returns freed memory on a Mac since 1.19.8; MicroSandbox does not. | To find out. |

Source: the research on the virtual machine monitor for Linux computers, 19 November 2026
([the research in the notes of `linux-vm-engine`](../../engine/decisions/linux-vm-engine.md)). How much an idle computer
gives back on a Mac is one of its five measurements, in `linux-vm-engine`.

The taken decision `idle-memory` rests on the answer.

## Measured on this Mac (30 November 2026)

An agent's part, 30 November 2026, from
[`research/2026-11-30-libkrun-mac-benchmark/`](../../../research/2026-11-30-libkrun-mac-benchmark/README.md)
on polarzero's M4 Max (8 vCPU, 8 GiB Ubuntu 26.04 arm64 VM, measured via `proc_pid_rusage`
`phys_footprint`):

- **`libkrun` `replace` mode is mandatory:** Default free-page reporting (`madvise(MADV_FREE)`)
  returned **0 MiB** in 180 s (`5,776 -> 5,715 MiB` after freeing 4 GiB). With
  `KRUN_FREE_PAGE_REPORTING_MODE_REPLACE`, the helper returned **4,058 MiB** (`5,770 -> 1,712 MiB`)
  within 5 s.
- **Balloon alone is not enough after real work:** After Git `make -j8` + `npm ci` and 300 s idle,
  `replace` alone still held 3,822 MiB (idle floor 1,657 MiB) because Linux retains build page
  cache and sub-2 MiB fragments. Guest-side idle reclaim (`echo 3G > /sys/fs/cgroup/memory.reclaim`
  followed by `compact_memory`) brought footprint from 3,542 MiB down to **1,972 MiB** within 20 s.
- **Helper heap overhead:** `libkrun` kept 156.5 MiB of dirty host heap (`MALLOC_LARGE (empty)`)
  from loading kernel + initrd via host `Vec`; loading the kernel straight into guest RAM removes
  it.
- **Apple Virtualization.framework (Linux guest):** Returned 0 MiB left alone; driving its
  traditional balloon to 2 GiB inflated footprint to **8,208 MiB** (full 8 GiB) because Ubuntu
  zeroes allocated balloon pages.
- **Measurement rule:** Always read `phys_footprint` (`proc_pid_rusage`). `ps` RSS omits compressed
  pages and diverges from footprint; `footprint -p` summary misses HVF-mapped guest memory.
