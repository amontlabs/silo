# libkrun

libkrun is the virtual machine monitor of a Linux computer on a Mac: it runs the guest kernel on
Hypervisor.framework and gives it its disk, its network link, its consoles and its vsock
connections to the Mac. Silo runs [libkrun](https://github.com/libkrun/libkrun) with the patches
here.

## Base

- `libkrun` at `715c1c9857576c7a1e2057abcaf4a782ba527f97` (main, 2026-11-23),
- then `patches/0001` to `0024` with `git am`, in order.

`./verify-patches.sh --test` does exactly that in a temporary clone and runs the tests of
`krun-utils`, `krun-devices` (features `blk,net`) and `libkrun` (features `blk,net`). `--keep DIR`
leaves the patched tree in `DIR` for a build.

## The patches

| # | What |
|---|---|
| 0001 | virtio-blk refuses writes, discards and write-zeroes outside the disk |
| 0002 | A hook is called before each change to the disk |
| 0003 | The hook gets the kind of each change and, on request, its bytes |
| 0004 | `pause_wait` and `resume_wait`: a pause or resume that returns once the vCPUs are paused or running |
| 0005 | aarch64: a shared ring outside the guest's RAM, described in the device tree |
| 0006 | The C API exports the shared ring and the waited pause and resume |
| 0007 | A raw external kernel and its initrd are read straight from their files |
| 0008 | The write hook may drop a discard |
| 0009 | virtio-net drops an empty frame on the unixstream backend instead of failing |
| 0010 | virtio-net sizes a unixgram socket the caller hands over |
| 0011 | vsock: the reaper keeps a removal's deadline |
| 0012 | vsock: `SO_NOSIGPIPE` on the host unix ports |
| 0013 | vsock: the host side's half-close reaches the guest as a shutdown, not a reset |
| 0014 | vsock: a host unix port listens with the system's largest backlog |
| 0015 | vsock: a guest's reset of a datagram is logged at debug level |
| 0016 | virtio-blk: the write hook gets the bytes written, copied once from the guest into a bounce buffer of at most 1 MiB |
| 0017 | The device tree gives the guest kernel a fresh `kaslr-seed` and `rng-seed` |
| 0018 | Console output: control characters are escaped, and what a guest's console logs is bounded (1 MiB, then 16 KiB/s) |
| 0019 | macOS: removing a descriptor from the event queue removes each of its filters |
| 0020 | vsock: a send to a host socket never blocks the device thread; a half-closed host connection ends at the host's close |
| 0021 | vsock: the warnings a guest causes are logged within a budget |
| 0022 | A waited pause or resume that timed out is withdrawn and never happens later |
| 0023 | On macOS each vCPU has 1 s to answer a pause or resume, as on Linux |
| 0024 | virtio-blk: the write hook is told when each change ends, with whether it succeeded (`krun_block_device_set_done_hook`) |

0001 to 0015 are the series as first built; 0016 to 0024 harden it.

## What the hardening holds

**Pause and stop are never held by a guest's connection.** What the guest sends on a vsock
connection to a Mac socket is sent without blocking (0020). What the Mac side does not read yet
waits in the connection, within the credit the guest was given (8 MiB), and the socket is polled
for room. A guest that sends past its credit is reset. So the device thread, and the event loop
that carries out pauses, never waits for a Mac client that stopped reading
(`ssh computer 'cat /dev/zero' | sleep 600`).

**A pause that timed out does not happen later** (0022). `pause_wait` and `resume_wait` send one
request whose state is under a lock: `Pending`, then `Cancelled` if the caller's timeout comes
first (the event loop then skips it), or `Executing` then `Done` if the event loop takes it first.
Once taken, the caller waits for its outcome to the end, past its timeout: a pause under way
cannot be called back, so an error saying it timed out always means the VM was not changed.

**A pause or resume under way ends** (0023). That end is bounded on both systems: each vCPU has
one second to answer. On macOS, a pause a vCPU does not answer in time is undone (every vCPU
asked is resumed, its vtimer unchanged so the vCPUs stay in step) and its error says the VM was
left running. A resume cannot be undone: its error says the late vCPUs run again when they answer.
Each vCPU handle counts the answers it still owes, so a late answer is never read as the answer
to the next pause or resume.

**A half-closed connection ends** (0020). After the Mac side's end of stream, the guest may still
answer, so the connection stays open. Its socket stays polled, edge-triggered for room, for the
Mac side's full close, which then ends the connection for the guest too.

**The bytes the write hook gets are the bytes written** (0016). Each piece of a write is copied
once from the guest's memory into a bounce buffer, written to the disk from there and handed to
the hook from there: a guest that rewrites its buffers during the request cannot make the two
differ.

**Every change the write hook let through ends** (0024). `before_write` starts a write, a
write-zeroes or a discard; `after_change(kind, offset, len, ok)` ends it, once, on the worker's
thread and before the guest is told, with `ok` false when the operation failed. A change
`before_write` refused, and a discard it dropped, never ends. An embedder that waits for the
changes in flight to land is not held by a write-zeroes, a discard or a failed write.

**What a guest makes the Mac log is bounded** (0018, 0021): console lines, refused connections
and unknown operations.

## Tests

Each rule above has a test in the series:

- `unix_proxy::unix::stream_tests`: random guest sends, Mac reads and room events, against a model
  of the bytes; no send blocks and the Mac side reads every byte in order; a guest past its credit
  is reset; a Mac close after its end of stream ends the connection.
- `macos::epoll::tests`: a removed write filter reports nothing; an edge-triggered write filter
  reports room once, then the peer's close.
- `vmm::waited_ctl_tests`: exactly one of the event loop and the caller's timeout wins a request;
  a withdrawn request never runs; a request the event loop took, then was held up on past the
  timeout, is waited for and nothing changes the VM after the call returns; a failed or abandoned
  request reports an error.
- `macos::vstate::tests`: a late Paused and Resumed are dropped before the next answer is read,
  and a late Paused is not taken for a resume's answer; a vCPU's exit is never dropped.
- `muxer::guest_warning_tests`: a guest connecting 1,000 times to a Mac port is refused each time,
  with at most 21 warnings logged.
- `block::worker` and `fdt` tests for 0016, 0017 and 0024 (a change that lands, fails, is refused or is dropped ends with the right outcome, or not at all), `log_budget` and console tests for 0018.
