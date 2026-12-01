# SSH over vsock that stalled for 60 s, and Silo's libkrun and gvproxy patches, on this Mac

An agent's work, 30 November to 1 December 2026, for polarzero. `linux-vm-engine` says SSH over
vsock must pass a soak test before Silo ships, because 2 of about 230 SSH connections of
`2026-11-30-libkrun-mac-benchmark` got no answer for 60 s. This folder finds why, fixes it in
libkrun and soaks the fix. It also puts every libkrun and gvproxy patch Silo's studies wrote into
one ordered series each, builds them, and drives each libkrun feature from a Zig helper through
libkrun's C header. Nothing in `plan/` changed, no verdict, nothing sent upstream.

## The answers

- **The 60 s were libkrun's reaper losing its deadline, not SSH.** libkrun keeps a closed vsock
  connection's proxy, and its socket on the Mac, for 5 s before a reaper thread removes it. The
  reaper computes its next wake-up from the largest time elapsed among pending removals, and
  sleeps with no deadline when that is zero. On Apple silicon the clock moves in 41.67 ns steps,
  so a removal the reaper checks in the same tick it was queued reads as zero elapsed. When it is
  the only one pending, the reaper then sleeps until another connection closes. The original
  harness ran `ssh` with ProxyCommand `nc -U` and SIGHUP ignored (as under nohup; each of its
  commands took 5 s longer than the guest needed, which shows it): `nc` then outlives ssh and
  waits for libkrun to close its socket, and the harness waited for `nc`. On stock libkrun
  715c1c98, 3 of 345 such lone removals stalled until the next connection closed (15 s in the
  trials, 60 s in the original harness).
  With the fix (`libkrun-patches/0011`), 0 of 400 did, and every one closed at 5.00 to 5.07 s.
- **Why the client waited at all is a second bug, fixed too (`0013`).** When the Mac side of a
  connection shuts down its sending side (what `nc -U` does when ssh exits), libkrun reset the
  guest's end at once, losing the guest's answer, and left the Mac's socket open until the
  reaper ran. With the fix the guest is told as TCP would tell it, its answer arrives, and the Mac
  sees the end within milliseconds. An SSH command through `nc -U` with SIGHUP ignored went from
  5.35 s to 0.28 s (median of 10).
- **The soak found three more vsock faults on stock libkrun, each fixed and checked:** a Mac
  client that closes while the guest writes ended the whole helper with SIGPIPE (`0012`); 55 of
  64 connections opened at once were refused, the listen queue holding 5 (`0014`); and the
  `unexpected dgram pkt: 3` error once a minute is the guest refusing libkrun's own clock
  datagram on port 123, now logged at debug level (`0015`).
- **One fault is found and not fixed: a Mac client that stops reading freezes the computer's
  vsock, and libkrun's event loop with it.** libkrun writes what the guest sends to the Mac
  socket with a blocking `send()` on its main thread. While one client read nothing of a 64 MiB
  transfer, 0 of 30 other connections answered; they all worked again once it read. A fix tried
  here ended the freeze but made 54 of 806 later connections stall, so it is not in the series.
  Until libkrun sends without blocking, the engine must keep reading every vsock connection it
  holds.
- **The soak: no stall in about 18,000 connections with each build.** 12,000 raw vsock
  connections of eight kinds, 1, 8 and 32 at a time, 2,000 SSH connections, and 20 cold forks of a
  running source each followed by 5 SSH commands and 200 raw connections. Stock libkrun refused
  47 connections at 32 at a time (the queue of 5); the stack refused none. The stack's helper
  went back to its starting 112 open descriptors 7 s after 12,000 connections. Stock libkrun did
  not stall here either: these clients do not wait on libkrun to close their socket. Run the
  original's way, with SIGHUP ignored, 200 SSH commands one after the other took 5.14 s each on
  stock libkrun (5 s of it waiting for the reaper) and 88 ms with the stack; none stalled in
  either, which at the trials' rate happens about one time in six.
- **libkrun: 15 patches on `715c1c98` that apply with no conflict, each of which builds alone.**
  The five Silo patches of the earlier studies, the C interface the ring and the waiting pause
  lacked, kernel and initrd read straight into guest memory (the helper's 156.5 MiB copy is
  gone), a write hook that may drop a discard, two network fixes, and the five vsock patches.
  A Zig 0.17.1 helper calls each through `include/libkrun.h` in a running Ubuntu guest.
- **gvproxy: 14 patches on upstream `3711fba6` merged with PR #750.** #430's ten, unchanged,
  then `fd://`, the vfkit socket connected once, 8 MiB stream and hand-off buffers, and
  `-tcp-time-wait`. `-sealed` kept every Mac and local address out of reach of root in the
  guest, where stock gvproxy reached all of them. Short frames from root left the network up,
  where #430's original pin lost it for good. A gvproxy killed with SIGKILL and started again on
  the same socketpair carried the guest's HTTP again within 0.13 s.

## The 60-second stall

### What the original run showed

`2026-11-30-libkrun-mac-benchmark/raw/fork/failure-i7-paused.txt` has the helper's warnings for
the fork that stalled. The proxy ids decode as guest port 22 and a random host port:

```
12:25:22.212 WARN deferring proxy removal: 97428913923   (the banner probe closed)
12:25:22.853 WARN deferring proxy removal: 97006983521   (ssh true: nc half-closed when ssh exited)
12:25:27.949 WARN deferring proxy removal: 95332124392   (the identity read, 96 ms after it began)
12:26:43.088 WARN deferring proxy removal: 96452210623   (a new connection, 73 s later)
```

Read from the timestamps: the harness of that run waited for ssh's stderr, so it started the
identity read when the previous `nc` exited, which is when the reaper closed that socket, 5 s
after 22.853. The identity read's own half-close is the warning at 27.949, 96 ms later, a whole
SSH session on a warm computer. Its proxy was not removed at 32.949.
The harness's `subprocess.run(..., capture_output=True, timeout=60)` waited for `nc`, which held
ssh's stderr and waited for libkrun to close its socket. At 60 s the harness stopped. The next
connection's removal at 12:26:43 woke the reaper, which removed the stalled proxy at once: "the
next connection after that answered at once".

### The code

`src/devices/src/virtio/vsock/reaper.rs` at 715c1c98:

```rust
fn check_expiration(&mut self) -> Duration {
    let mut highest_elapsed = Duration::ZERO;
    ...
    for (id, exptime) in self.released_map.iter() {
        let elapsed = now.duration_since(*exptime);
        if elapsed >= TIMEOUT { expired.push(*id); }
        else if elapsed > highest_elapsed { highest_elapsed = elapsed; }
    }
    ...
    let mut timeout = Duration::MAX;
    if highest_elapsed > Duration::ZERO { timeout = TIMEOUT - highest_elapsed; }
    timeout
}

fn work(&mut self) {
    loop {
        let timeout = self.check_expiration();
        if let Ok(id) = self.receiver.recv_timeout(timeout) {
            self.released_map.insert(id, Instant::now());
        }
    }
}
```

A removal is queued with `Instant::now()`, and the next `check_expiration` reads `Instant::now()`
again a few dozen nanoseconds later. When both reads fall in the same 41.67 ns step of the Mac's
clock, the only pending removal has an elapsed time of zero, and `recv_timeout(Duration::MAX)`
blocks until another removal arrives. `scripts/instant-tick.rs` shows the clock's step on this Mac
(41 to 42 ns) and that the same sequence in a loop reads zero often; inside libkrun it happened
about once in a hundred lone removals.

### Made visible on stock libkrun

`scripts/reaper-repro.py` reproduces the original client: connect to the guest's echo port, send
16 bytes, read them back, shut down the write side as `nc -U` does, and wait for libkrun to close
the socket. Each trial waits 6 s first, so the removal is the only one pending. Four computers ran
the trials at once.

| libkrun | Lone removals | Stalled (no close within 15 s) | Close after the half-close, when not stalled |
|---|---|---|---|
| stock 715c1c98 | 160 | 1 | 5.00 to 7.73 s |
| stock plus one log line in the reaper (no fix) | 185 | 2 | 5.00 to 5.08 s |
| stock plus `0011` only | 400 | 0 | 5.00 to 5.07 s |

Each stalled trial then opened and closed one more connection, as the original harness did by hand.
The stalled socket closed 1 to 7 ms after that. The diagnostic build's log shows the reaper's state
at that moment (`raw/diag-lone-removals/stalls-libkrun.log`):

```
22:08:04.890857 WARN muxer_thread deferring proxy removal: 21478740780716
22:08:04.892795 INFO muxer        deferring proxy removal: 21478740780716
22:08:04.895307 WARN reaper       reaper: sleeping with no deadline while 1 proxies wait for removal: [(21478740780716, 0ns)]
22:08:19.928598 INFO muxer        deferring proxy removal: 21484350277081
22:08:19.937574 DEBUG reaper      removing proxy: 21478740780716
```

The unit test of `0011` fails on the old logic (`raw/unit-tests/reaper-before.txt`: a pending
removal at zero elapsed gets `18446744073709551615.999999999s`) and passes with the fix.

### The fix

`0011` keeps the elapsed time of the oldest pending removal as an `Option`, so any pending removal
sets a deadline, and passes the current time to `check_expiration` so tests can fix it. It
changes 25 lines of the reaper and adds four tests.

### Why a client waited on the reaper

On stock libkrun, when the Mac side shut down its sending side, `recv()` returned 0 and the unix
proxy reset the guest's end of the connection. It did not close or shut down the Mac's socket:
that happened when the reaper dropped the proxy, 5 s later, or never when the reaper stalled. The
TSI stream proxy in the same muxer already handles the same event correctly, by sending the guest
a vsock `SHUTDOWN` with the "send" flag. `0013` does the same in the unix proxy. It also shuts
down the Mac's socket as soon as the connection is over, and shuts it down one direction at a
time: on macOS, `shutdown(SHUT_RDWR)` on a socket whose peer already shut down its own sending
side fails with `ENOTCONN` and shuts nothing down, which stock libkrun's `do_shutdown` hit.

`scripts/vsock-checks.py`, on stock libkrun and on the stack (`raw/vsock-checks/`):

| Check | stock 715c1c98 | the stack |
|---|---|---|
| Send 16 bytes, SHUT_WR at once, read: the guest's echo arrives | 1 of 20 | 20 of 20 |
| Time until the Mac sees the end of the stream | 5.02 s median | 0.8 ms median, 18 ms max |
| `ssh … echo hi` through `nc -U` with SIGHUP ignored, until ssh's pipes close | 5.35 s median | 0.28 s median |
| 64 connections opened at once to one port | 55 refused | 64 answered |
| 500 connections that close while the guest still writes, helper not ignoring SIGPIPE | the helper died with SIGPIPE after 3 | the helper lives |

`ssh` sends SIGHUP to its ProxyCommand when it exits, so `nc` normally dies at once and none of
this shows. Under `nohup`, or any parent that ignores SIGHUP, `nc` inherits that, outlives ssh,
and waits for the socket.

## The soak

`scripts/soak.py`, driven by `scripts/soak-all.sh`. The guest runs `scripts/guest-vsock-server.py`
on five vsock ports, and the helper maps each, and port 22, to a Unix socket on the Mac. A raw
connection is one of eight kinds, in turn: `echo` (send 1 B to 16 KiB, read it back), `banner`
(the guest speaks first, as sshd does), `gclose` (the guest closes first), `bulk` (64 KiB to 2 MiB
from the guest, every byte checked), `abort` (close before the guest answers), `abortrx` (send,
then close without reading), `slow` (the banner 30 ms late) and `sshbanner` (read sshd's banner and
close, the original probe). A connection not done within 10 s (raw) or 30 s (SSH) counts as a
stall, and the harness saves what the helper and the guest hold then. Each phase held the shared
measuring lock; the load average when it took the lock is in its log.

Every number below is from `raw/soak/` (`scripts/soak-table.py` prints them). The load average
when each phase took the lock was 56 to 111, so the latencies are mostly the Mac's other work: the
two builds' percentiles move with the load, not with the patches.

**Raw connections** (all eight kinds; the latency is of `echo`, milliseconds from the connect to
the end):

| Build | At once | Connections | Stalled | Refused | echo p50 | p95 | p99 | max |
|---|---|---|---|---|---|---|---|---|
| stock | 1 | 4,000 | 0 | 0 | 0.8 | 2.0 | 4.7 | 12 |
| stock | 8 | 4,000 | 0 | 0 | 2.3 | 24 | 88 | 153 |
| stock | 32 | 4,000 | 0 | 47 | 21 | 87 | 136 | 182 |
| the stack | 1 | 4,000 | 0 | 0 | 0.8 | 2.7 | 10 | 19 |
| the stack | 8 | 4,000 | 0 | 0 | 2.2 | 15 | 47 | 162 |
| the stack | 32 | 4,000 | 0 | 0 | 19 | 88 | 256 | 369 |

**SSH connections** (`ssh … echo ok` through `nc -U`, ms from the start of ssh to its end):

| Build | At once | Connections | Stalled | p50 | p95 | p99 | max |
|---|---|---|---|---|---|---|---|
| stock | 1 | 1,000 | 0 | 105 | 279 | 372 | 472 |
| stock | 4 | 1,000 | 0 | 209 | 589 | 836 | 1,075 |
| the stack | 1 | 1,000 | 0 | 230 | 419 | 546 | 781 |
| the stack | 4 | 1,000 | 0 | 160 | 857 | 1,261 | 1,744 |

**Cold forks** of a running source whose writer rewrites 64 files, live and paused in turn, as
`2026-11-30-libkrun-mac-benchmark` made them: the banner probe loop every 20 ms, `ssh echo
ready`, four more SSH commands (the original's), then 200 raw connections.

| Build | Forks | sshd's banner, median | First command, median | SSH connections | Stalled | Raw connections | Stalled |
|---|---|---|---|---|---|---|---|
| stock | 20 | 10.0 s | 12.1 s | 100 | 0 | 4,000 | 0 |
| the stack | 20 | 6.9 s | 8.4 s | 100 | 0 | 4,000 | 0 |

The fork times are the load's (the earlier study measured 4.8 s to the banner at a load of 5).

**The helper's descriptors and memory.** During a burst of 8 at a time, the helper held about
3,000 open descriptors: each closed connection keeps its socket for the reaper's 5 s, so about 600
connections a second hold about 3,000. Seven seconds after the last connection, both builds were
back at 112 (they started at 114), with no leak (`raw/fds/`). The stack's `phys_footprint` stayed
between 1,156 and 1,243 MiB over the raw and SSH phases; stock's between 1,315 and 1,516 MiB,
about 150 MiB more throughout, which is `0007`.

**SIGHUP ignored, as in the original run** (`scripts/ssh-nohup.sh`, `raw/nohup/`): 200 SSH
commands one after the other, each through an `nc -U` that inherits an ignored SIGHUP, so each
command ends when libkrun closes `nc`'s socket.

| Build | Commands | Stalled | p50 | p95 | p99 | max | All 200 |
|---|---|---|---|---|---|---|---|
| stock | 200 | 0 | 5,137 ms | 5,355 ms | 5,467 ms | 5,516 ms | 1,036 s |
| the stack | 200 | 0 | 88 ms | 97 ms | 113 ms | 119 ms | 18 s |

Stock libkrun added the reaper's 5 s to every command. None of the 200 stalled: at the rate of the
trials above (3 in 345), 200 lone removals miss the stall about one time in six. The trials, not
this run, are the evidence for the stall.

## Other vsock findings

- **SIGPIPE ended the helper (`0012`).** macOS has no `MSG_NOSIGNAL`. libkrun sets
  `SO_NOSIGPIPE` on the sockets it creates, but not on the listening socket of a mapped port, so
  the accepted ones had none. A guest that writes to a connection whose Mac client just closed
  raised SIGPIPE in the helper. Rust programs ignore SIGPIPE; a Zig, C or Swift helper does not,
  and Silo's helper is Zig. `0012` sets `SO_NOSIGPIPE` on the listening socket: macOS copies it
  to each accepted socket, also to one whose client is already gone, on which `setsockopt` itself
  fails with `EINVAL`. The first version of the patch set it on each accepted socket, and
  `vsock-checks.py` caught a helper dying anyway for that reason.
- **A listen queue of 5 (`0014`).** 21 of 2,000 connections opened 32 at a time were refused
  with `ECONNREFUSED` on stock libkrun. `0014` listens with `SOMAXCONN`.
- **`unexpected dgram pkt: 3` (`0015`).** On macOS, libkrun's timesync thread sends the guest a
  datagram on vsock port 123 once a minute. Ubuntu runs nothing there, so the guest answers with
  a reset (vsock operation 3), and libkrun logged that as an error. The debug log shows each
  `send_dgram_pkt: src_port=123 dst_port=123` followed by the error, 60 s apart
  (`raw/vsock-checks/stock-timesync-reset.log`).
- **A Mac client that stops reading freezes vsock and the event loop (not fixed).**
  `scripts/stalled-reader.py`: one client asks the guest's bulk port for 64 MiB and reads nothing.
  For 30 s, a new echo connection every second got no answer: 0 of 30. When the client read, it
  got all 64 MiB, and new connections answered again. macOS's `sample` of the helper during the
  stall shows its main thread, where libkrun's `krun_vmm_run` serves the devices, in
  `Vsock::process_stream_tx` → `unix_proxy::sendmsg` → `__sendto` for all 1,490 samples of 2 s
  (`raw/stalled-reader/`). A first run of the same check (`run1.json`) got only 256 KiB after the
  client read again, and new connections did not answer for 10 s more; why was not traced.

  A fix was tried and is not in the series (`raw/stalled-reader/nonblocking-attempt/`). It sends
  without blocking, keeps what the socket does not take (at most the 8 MiB the guest may send
  ahead), polls for room, counts only what the socket took toward the guest's credit, and finishes
  a shutdown or a close only once that is written. Two things came out of it:
  - On macOS, `MSG_DONTWAIT` does not stop a `send()` to a blocking unix stream socket from
    waiting for room: with the flag alone, the sample still showed the main thread in `__sendto`.
    The socket itself must be non-blocking, and libkrun's `switch_to_connected` makes it blocking.
  - With the socket non-blocking, the stalled client no longer stopped anything: 30 of 30 other
    connections answered during the stall, in 0.4 to 0.7 ms, and the client then read all 64 MiB.
    But in the raw soak, 54 of the first 806 connections stalled for 10 s, in every kind where
    the guest sends to the Mac, while with libkrun's debug log on, 300 in a row did not. That race
    was not found, so the change stays out until it is.
- **Not shown: stale header fields.** libkrun does not set `fwd_cnt` and `flags` in the
  connection request it writes into the guest's receive buffer. A guest kernel that does not zero
  new buffers could read a stale `fwd_cnt` and believe it has no credit. Ubuntu booted with
  `init_on_alloc=0` showed no failure in 640 connections where the guest speaks first, so no patch
  was written. Silo's own kernel (the arm64 defconfig) does not zero allocations; it was not run
  here.

## libkrun: the consolidated series

`libkrun-patches/`, on libkrun `main` at `715c1c98`. `git am` applies all fifteen with no
conflict. Each commit builds alone (`cargo build --release -p libkrun --features blk,net,ffi`;
`0005` without `ffi`, which it breaks until `0006`). At the top, the 45 tests of the `libkrun`
crate pass, and 161 of the 162 of `krun-devices`. The one that fails,
`legacy::rtc_pl031::tests::test_rtc_read_write_and_event`, fails the same way on stock
`715c1c98` (two runs on each tree), in code no patch touches. It asserts that a second reading of
the host clock is later than the first, which on this Mac it may not be.

| Patch | What | From | Checked here |
|---|---|---|---|
| 0001 | virtio-blk refuses writes, discards and write-zeroes outside the disk | `2026-11-25-write-log` | unit tests |
| 0002 | the write hook, called before each change to the disk | `2026-11-25-write-log` | the Zig helper |
| 0003 | the hook gets each change's kind and, on request, its bytes | `2026-11-29-jbd2-benchmark` | journal payloads, below |
| 0004 | `pause_wait` and `resume_wait` | `2026-11-30-apfs-checkpoints-durability`, plus a test match it forgot | the Zig helper |
| 0005 | the `silo,ring` shared region, named in the device tree | `2026-11-30-silo-kernel-benchmark` | the guest's device tree |
| 0006 | the ring and the waiting pause and resume in the C interface; header regenerated | new | the Zig helper |
| 0007 | a raw kernel and the initrd read straight into guest memory | new | footprint, below |
| 0008 | the write hook may drop a discard (`2` in C) | new | unit tests, `fstrim` in a guest |
| 0009 | an empty frame on the unixstream backend is dropped instead of panicking | new | unit test, failing first |
| 0010 | a unixgram socket handed over gets the buffers of one libkrun opens | new | unit test, failing first |
| 0011 | the reaper keeps its deadline (the stall) | new | trials and unit test above |
| 0012 | `SO_NOSIGPIPE` on the listening unix ports | new | `vsock-checks.py` |
| 0013 | the Mac side's half-close passed to the guest; the Mac side ended at once | new | `vsock-checks.py` |
| 0014 | listen with `SOMAXCONN` | new | `vsock-checks.py` |
| 0015 | a guest's reset of a datagram logged at debug level | new | the log |

Notes on some of them:

- **`0006`.** With `ffi` on, libkrun did not build once `0005` was applied: ffier cannot read
  `Vmm::silo_ring`'s tuple return even when told to skip it. The earlier studies used the Rust
  API, so it did not show. The C header now has `krun_vmm_builder_silo_ring`,
  `krun_vmm_silo_ring_address`, `krun_vmm_silo_ring_size`, `krun_vmm_handle_pause_wait` and
  `krun_vmm_handle_resume_wait`, generated by libkrun's own `make gen-libkrun-bindings` recipe
  (`ffier-gen-c-header` v0.3.0). `0008` regenerates it again for the hook's new return value.
- **`0007`.** After booting the same guest twice each with Ubuntu's kernel (69.4 MiB) and
  initrd (87.1 MiB): the helper's `phys_footprint` was 1,392 and 1,362 MiB with stock libkrun and
  1,195 and 1,217 MiB with `0007`. `vmmap` shows `MALLOC_LARGE (empty) 156.5M` with stock libkrun
  and no `MALLOC_LARGE` region with `0007` (`raw/kernel-load-mem/`).
- **Payload capture for registered byte ranges needs no new libkrun call.** `0003`'s hook already
  answers `1` to get the bytes of a write once it lands. The engine keeps its ranges (the ext4
  journal's extents) on its side, where it can change them while the computer runs, and answers
  `1` for writes that touch them. The Zig helper does exactly that (`helper/src/silo.zig`): it
  registered the root filesystem's journal (one 64 MiB extent, read with `debugfs` in the guest),
  and during 200 small files written with `fsync` and 64 MiB written with `conv=fsync`, it asked
  for 406 writes, received 6.8 MiB, all inside the journal, and 406 of the 4 KiB blocks began
  with jbd2's magic number (`0xC03B3998`). A write that spans a range's edge comes whole; the
  engine keeps the part it needs.
- **`0008`, the discard drop.** In the guest, 512 MiB written, removed and trimmed gave the Mac
  back 512 MiB of `disk.raw` (3,135 to 2,623 MiB allocated) with the hook answering `0`, and
  nothing (3,135 to 3,135 MiB) with the hook answering `2` to the 33 discards. A `2` for a write
  or a write-zeroes fails the request, since those must land.
- **`0009` and `0010`** are the two faults `2026-11-30-network-stack-mac-benchmark` found: the
  unit tests fail on stock libkrun (`raw/unit-tests/`). A handed socket also needs its peer's
  receive buffer sized on macOS; gvproxy's `fd://` does that for its end.

### The Zig helper, through the C interface

`helper/` builds `soak-helper` with Zig 0.17.1 against `include/libkrun.h` and the dylib
(`zig build --release -Dlibkrun=DIR`); `-Dsilo=true` adds the calls of the patches
(`helper/src/silo.zig`). `scripts/silo-ffi-check.py` boots Ubuntu with all of them
(`raw/silo-ffi/silo-ffi.json`):

| Feature | C calls | In the guest |
|---|---|---|
| shared ring | `krun_vmm_builder_silo_ring`, `krun_vmm_silo_ring_address`, `_size` | 4 MiB mapped in the helper; `/proc/device-tree/silo-ring@1c0000000` reads `silo,ring` |
| waiting pause | `krun_vmm_handle_pause_wait`, `_resume_wait` | returned in 20 and 13 ms; the helper used 0.000 CPU-seconds a second while paused (0.017 running); SSH answered after |
| write hook, payloads | `krun_block_device_set_write_hook`, `_set_written_hook` | 406 journal writes captured, as above |
| discard drop | the hook's `2` | as above |
| network on a socketpair | `krun_net_device_new_unixgram_fd`, gvproxy `fd://3` | HTTP 200; gvproxy killed with SIGKILL, started again: HTTP 200 after 0.32 s |
| kernel straight into memory | (inside `krun_vmm_builder_build`) | no `MALLOC_LARGE` in the helper |

## gvproxy: the consolidated series

`gvproxy-patches/`, on upstream `main` at `3711fba6` merged with PR #750's head `4f8f102b`
(`git merge` makes no conflict). `git am` applies all fourteen with no conflict; each builds for
macOS, Linux and Windows, and `go test` passes for the packages they touch.

| Patch | What |
|---|---|
| 0001–0010 | #430's ten (`2026-11-25-gvproxy-upstream/patches/on-750`): identical to them except for hunk offsets |
| 0011 | `-listen-vfkit fd://N`: a datagram socket handed by the parent, with the buffers a vfkit socket gets; not on Windows |
| 0012 | the vfkit socket connected to the VMM's address once it is known (send instead of sendto with a path) |
| 0013 | 8 MiB buffers on the `-listen-qemu` connection and on each hand-off connection |
| 0014 | `-tcp-time-wait` (and the stack's `tcpTimeWait` key): gVisor's TIME_WAIT, 60 s by default |

`fd://` as `2026-11-30-network-stack-mac-benchmark/patches/gvproxy-fd.patch` wrote it broke
gvproxy's Windows build (`syscall.SetsockoptInt` takes a handle there); `0011` keeps it in a file
built everywhere but Windows. `0012` to `0014` turn the study's environment switches
(`gvproxy-stack-options-env.patch`) into a default and a flag.

`scripts/gvproxy-check.py`, with the consolidated libkrun and the Zig helper holding the
socketpair (`raw/gvproxy-check/`):

| From root in the computer | consolidated, `-sealed`, `fd://` | stock gvproxy 3711fba6 |
|---|---|---|
| The Mac's loopback through 192.168.127.254 (a listener on 127.0.0.1) | not reached | reached, logged by the listener |
| The Mac's LAN address (a listener on every address) | not reached | reached, logged by the listener |
| gvproxy's API on 192.168.127.1:80 | not reached | reached |
| ping 192.168.127.254; the router: TCP 80 and ping | not reached | reached |
| 169.254.169.254, TCP | not reached | not reached |
| DNS; an internet host over HTTP | reached | reached |

- **Short frames.** Three 4-byte frames, then three empty ones, sent on libkrun's end of the
  socketpair (what libkrun passes on from a guest's root). The consolidated gvproxy kept the
  guest's HTTP working. #430's series as it pinned it (PR #750's head, without upstream's #781),
  with `0011` for `fd://`, lost the network for good while gvproxy kept running.
- **SIGKILL and a new gvproxy, three times**, on the same socketpair end: the guest's next HTTP
  request succeeded 0.12, 0.13 and 0.11 s after the new gvproxy started.

`scripts/gvproxy-timed.py`, with the network study's `nb` on both sides: a server on the Mac's
loopback reached through 192.168.127.254 (so no `-sealed`), MTU 65,520, two rounds per arm under
the lock (`raw/gvproxy-timed/timed.jsonl`):

| Arm | Load | 2,000 connections, 200 at a time: failed | Took | One TCP stream, up / down, Gbit/s |
|---|---|---|---|---|
| stock 3711fba6, unixgram path, TIME_WAIT 60 s | 67, 82 | 404, 8 | 45.1, 15.1 s | 11.1, 13.6 / 5.6, 6.9 |
| consolidated, unixgram path, `-tcp-time-wait 1s` | 93, 99 | 0, 0 | 1.09, 1.13 s | 25.5, 14.0 / 8.9, 7.1 |
| consolidated, `fd://`, `-tcp-time-wait 1s` | 56, 57 | 0, 0 | 1.09, 1.07 s | 23.0, 16.5 / 8.0, 7.9 |
| consolidated, `fd://`, TIME_WAIT 60 s | 64, 111 | 423, 69 | 45.1, 15.1 s | 15.0, 13.4 / 7.6, 5.9 |

- **TIME_WAIT.** With `-tcp-time-wait 1s`, none of 8,000 connections in four bursts failed, and
  each burst took about 1.1 s. With gVisor's 60 s, 904 of 8,000 waited out their 15 s and failed,
  and the connections made one after the other right after each burst timed out too.
- **Speed.** At these loads the streams vary by a factor of two between rounds of the same arm,
  so they do not rank the arms; the network study measured the same changes on a calm Mac (load
  6): the connected socket a quarter faster, as `0012`'s message says.

## For the plan

Nothing here was written into `plan/`. What each entry may want, each with its case:

- **`linux-vm-engine`.** Its answer says "SSH over vsock must pass a soak test before shipping".
  With `0011` to `0014` it passes: no stall in about 18,000 connections, and none in the
  original's way of waiting, where each command took 88 ms instead of 5.1 s. The cause of the
  original 60 s was libkrun's
  reaper, not SSH and not the fork. Two things for its notes:
  - Silo's libkrun patches are fifteen, not four; the answer's list ("the block write hook,
    synchronous pause/resume, the device-tree report ring, and direct-to-guest-RAM kernel
    loading") leaves out the vsock and network fixes, and that the ring and the waiting pause
    need `0006` to reach a C caller at all.
  - **Challenge:** a Mac client that stops reading freezes the computer's vsock and libkrun's
    device loop, for as long as it does not read. The case: an agent's terminal paused while
    `ssh` prints a long log; the engine relays it and stops reading the vsock socket to apply
    backpressure; every other session of that computer, and the engine's own, stops. Until
    libkrun sends without blocking, the engine must read every vsock connection continuously and
    buffer on its side, and the helper must not rely on libkrun's buffers for flow control.
- **`network-stack`.** Its answer holds as written. `-tcp-time-wait 1s` is now a flag, the vfkit
  socket connects once by default, and `fd://` is unix-only. The helper that starts gvproxy on a
  socketpair must also stop it: in the Zig helper's check, the gvproxy it had started outlived
  it until the harness killed it.
- **`file-changes-from-outside`.** Its answer says the write hook is to be "extended before
  upstreaming to pass write payloads for registered byte ranges". **Challenge:** `0003` already
  passes a write's bytes when the hook asks for them, and the ranges are better kept in the engine,
  which can change them while the computer runs. Shown capturing jbd2 blocks of the journal above.
  Proposed wording: "the write hook, whose answer asks for the bytes of the writes that touch the
  ranges the engine follows (the journal's extents)".
- **`checkpoint-per-system`.** The discard drop that `2026-11-30-apfs-checkpoints-durability`
  named as "one more patch, not tried" is `0008`, tested above.
- **`libkrun-patches`** (open) asks that every patch Silo carries have an upstream pull request
  aimed at removing it. `0006` to `0015` are written for that: each message says what failed and
  how, and each but `0006` has a test or a run that failed first on stock libkrun. None was sent:
  that is polarzero's call, and none carries the `Signed-off-by` libkrun's DCO needs.
- **`engine-patch-review`** (open) asks that a patch reading values the computer controls bring a
  hostile test or a fuzz target. Of the new ones, `0009` (a frame's length) has its hostile unit
  test; `0008` reads the guest's discard ranges only after the existing range check, and its unit
  tests cover a drop asked for a write; `0013` reads the guest's shutdown flags and data, and has
  only the soak's abrupt-close kinds and the half-close check, no fuzz target. That review is
  still to do.

## What was not verified

- **A quiet Mac.** Other agents' work held the load average between 56 and 111 during the soak
  and the gvproxy measures (one ran a kernel build in a VM at 700% CPU). The lock kept their timed
  loops apart from these, not their builds. Latencies and speeds here are noisier and lower than
  `2026-11-30-network-stack-mac-benchmark`'s.
- **Linux.** Nothing ran on a Linux host. The reaper bug needs two readings of the clock a few
  dozen nanoseconds apart to be equal; whether that happens on a Linux host was not tried. The fix
  does not depend on it.
- **Silo's own kernel.** Ubuntu's 7.0.0-43 kernel and initrd were used throughout.
- **The engine's own client.** The soak's clients are `ssh` through `nc -U` and Python; the
  engine's way of speaking to the vsock socket was not written yet.
- **The stalled reader's fix**, and why its first run recovered only partly.

## What did not go to plan

- The first fork-pattern run on stock libkrun stopped at its 24th fork on a harness bug
  (`os.killpg` after asyncio had reaped ssh). No stall had shown in its 23 forks, about 115 lone
  removals; at the rate above, that happens about one time in three. The harness now signals a
  process group only while it has a process in it.
- A second trial run reused the first's folder names while the first still ran; both were
  stopped. The diagnostic run's helper logs were lost; its two stalls had been printed and are
  kept (`raw/diag-lone-removals/stalls-libkrun.log`), and its trials are kept up to the overlap.
- The half-close patch first used `shutdown(SHUT_RDWR)`, which macOS refuses after the peer's own
  half-close; `vsock-checks.py` caught it, and the patch shuts down one direction at a time.
- The first timed gvproxy run stopped on its first burst: the harness kept 200 characters of each
  SSH command's output, and `nb burst`'s line is longer. It was run again whole; its computer,
  left running by the crash, was stopped by hand.
- The soak's stock raw phase sampled the helper's descriptors 0.3 s after its last connection,
  before the reaper's 5 s were over; a second pair of runs, one per build, sampled them again 7 s
  later (`raw/fds/`).

## The folders

| Path | Holds |
|---|---|
| `libkrun-patches/` | the 15 libkrun patches, `git am` on `715c1c98` |
| `gvproxy-patches/` | the 14 gvproxy patches, `git am` on `3711fba6` merged with `4f8f102b` |
| `helper/` | `soak-helper`, the Zig helper on libkrun's C header; `-Dsilo=true` adds the patches' calls |
| `scripts/` | `vm.sh`, `prep-base.sh`, `guest-setup.sh`, `guest-vsock-server.py` (the computer); `soak.py`, `soak-all.sh`, `soak-table.py`, `ssh-nohup.sh` (the soak); `reaper-repro.py`, `instant-tick.rs` (the stall); `vsock-checks.py`, `stalled-reader.py`, `kernel-load-mem.py`, `silo-ffi-check.py`, `gvproxy-check.py`, `gvproxy-timed.py` |
| `raw/` | what each run printed, one folder per check: `stock-lone-removals/`, `diag-lone-removals/`, `fix-lone-removals/` (the stall's trials), `unit-tests/` (each test's output before and after its fix), `vsock-checks/`, `soak/` (per build and phase: `summary.json`, the helper's samples, every connection in `conns.jsonl.gz`), `fds/`, `nohup/`, `stalled-reader/` (with the non-blocking attempt's diff), `kernel-load-mem/`, `silo-ffi/`, `gvproxy-check/`, `gvproxy-timed/`, `builds/` (each patch built alone; test suites) |

## Run it

On an Apple-silicon Mac with Rust, Go, Zig 0.17.1 and Python 3.14, from this folder, with
`B=/tmp/silo-r1-vsock` (Unix socket paths must stay under 104 bytes):

```
R=$(pwd); B=/tmp/silo-r1-vsock; E=$R/../2026-11-29-jbd2-benchmark/scripts/hypervisor.entitlements
git clone https://github.com/libkrun/libkrun $B/libkrun && git -C $B/libkrun checkout 715c1c98
git -C $B/libkrun am $R/libkrun-patches/*.patch
(cd $B/libkrun && cargo build --release -p libkrun --features blk,net,ffi)
mkdir -p $B/lib-silo && cp $B/libkrun/target/release/libkrun.dylib $B/lib-silo/libkrun.2.dylib
cp $B/libkrun/include/libkrun.h $B/lib-silo/ && ln -sf libkrun.2.dylib $B/lib-silo/libkrun.dylib
install_name_tool -id @rpath/libkrun.2.dylib $B/lib-silo/libkrun.2.dylib && codesign -s - -f $B/lib-silo/libkrun.2.dylib
(cd helper && zig build --release -Dsilo=true -Dlibkrun=$B/lib-silo --prefix $B/soak-silo)
codesign -s - --entitlements $E -f $B/soak-silo/bin/soak-helper
# the same with no patch into $B/lib-base and $B/soak-base (without -Dsilo) for the stock arm
git clone https://github.com/containers/gvisor-tap-vsock $B/gvtv && cd $B/gvtv
git fetch origin pull/750/head:pr750 && git checkout 3711fba6 && git merge --no-edit pr750
git am $R/gvproxy-patches/*.patch && go build -o $B/bin/gvproxy-silo ./cmd/gvproxy && cd $R
git -C $B/gvtv worktree add $B/gvstock 3711fba6 && (cd $B/gvstock && go build -o $B/bin/gvproxy-stock ./cmd/gvproxy)
../2026-11-29-jbd2-benchmark/scripts/fetch-image.sh $B/img      # use an absolute path to it
GVPROXY=$B/bin/gvproxy-stock HELPER=$B/soak-base/bin/soak-helper scripts/prep-base.sh
HELPER=$B/soak-base/bin/soak-helper HELPER_ARGS=--ignore-sigpipe python3 -I scripts/reaper-repro.py $B/runs/stock 4 40
HELPER=$B/soak-silo/bin/soak-helper python3 -I scripts/vsock-checks.py $B/runs/checks silo
scripts/soak-all.sh $B/runs/soak
HELPER=$B/soak-silo/bin/soak-helper python3 -I scripts/silo-ffi-check.py $B/runs/ffi
python3 -I scripts/gvproxy-check.py $B/runs/gvcheck; python3 -I scripts/gvproxy-timed.py $B/runs/gvtimed 2
```
