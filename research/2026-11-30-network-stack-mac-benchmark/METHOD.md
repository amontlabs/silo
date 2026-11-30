# How this study ran, and how to run it again

The report is [`README.md`](README.md). This page says what ran and how to repeat it.

## The Mac and the computer

- polarzero's Mac: an M4 Max (12 performance and 4 efficiency cores, 64 GB), macOS 26.5. Three
  other agents ran their own benchmarks on it at the same time. Every timed loop took the shared
  measurement lock (`/tmp/silo-bench-measure.lock`, `scripts/lock.sh`) for one round at a time,
  boots included, and every run records the load average before and after it: between 3.7 and
  17.7 at the start of a run. A first attempt took the lock per cell and waited up to 464 s for it
  each time; it was stopped after two cells and its data dropped. A first run of
  `scripts/profile.sh`, which took the lock once per computer, was stopped at its first sample
  and dropped too; the one kept took the lock once. The functional runs (hostile,
  short frames, MTU, TIME_WAIT counts, restarts) took no lock.
- The computer: Ubuntu 26.04's arm64 cloud image with its own kernel (7.0.0-43-generic), 4 virtual
  processors and 4 GiB, booted by `sbnet` (`launcher/`) on libkrun `main` at `715c1c98`, with no
  patch, on Apple's Hypervisor framework. SSH reaches it over vsock, so the network card under test
  carries nothing else. Each run starts from a fresh APFS clone of one prepared disk.
- The network card is libkrun's virtio-net on one of its four Unix-socket transports:
  `unixgram` connected to a path with the `VFKT` greeting (what `-listen-vfkit` expects, and what
  silovm and vfkit use), `unixgram` on a handed descriptor, `unixstream` to a path (QEMU's framing,
  a 4-byte length before each frame, what `-listen-qemu` expects), and `unixstream` on a handed
  descriptor. The card offers the computer the offloads krunkit offers (checksums, TSO and UFO
  both ways), unless a cell says otherwise.

## The gvproxy builds

`scripts/build-gvproxy.sh` builds every one from `containers/gvisor-tap-vsock`:

| Build | What it is |
|---|---|
| `stock` | upstream `197eea05`, the commit #430's series is pinned to |
| `stocknow` | upstream `main` at `3711fba6` (27 November 2026), which has #781 (frames shorter than an Ethernet header are dropped) |
| `onmain` | `197eea05` and #430's five `patches/on-main` |
| `series` | upstream PR #750 at `4f8f102b` and #430's ten `patches/on-750`, exactly as #430 cites them |
| `seriesnow` | `3711fba6` merged with PR #750, and the same ten patches. They apply with no conflict |
| `*-fd` | the same, and `patches/gvproxy-fd.patch`: `-listen-vfkit fd://N`, #425's patch plus the socket buffers a vfkit socket gets |
| `tune` | `series` and `patches/gvproxy-stack-options-env.patch`: gVisor's TCP options (`SB_TIMEWAIT_MS`, `SB_SACK`, `SB_BUF_MB`, `SB_MODERATE`), the stream socket's buffers (`SB_STREAM_BUF_MB`), the hand-off socket's buffers (`SB_HANDOFF_BUF_MB`) and a connected vfkit socket (`SB_VFKIT_CONNECT`). Each is off unless its variable is set. For experiments only. The five rounds ran a build of the patch before `SB_VFKIT_CONNECT` was added; the `V` rounds ran the final one |

The stand-in boundary in `boundary/` is #430's, with two flags added for the bench: `-remap`
(a stand-in internet address is dialled at the bench server on the Mac's loopback) and `-buf-mb`.

## The tools

- `nb/`: one Go program for both sides. On the Mac it serves the bench (`serve`), plays #378's
  CONNECT proxy (`cproxy`), and listens as sentinels that log who reached them (`sentinel`). In the
  computer it measures (`bulk`, `rr`, `httprr`, `conn`, `burst`, `workload`) and is #378's relay
  from `127.0.0.1:3128` to vsock (`relay`, with `TCP_NODELAY`).
- `kmod/shortframe.c`: a kernel module root loads in the computer to hand the card frames that
  `AF_PACKET` refuses (shorter than 14 bytes, or empty).

## The runs, in about the order they ran

```sh
SB=/tmp/sb2   # scratch; macOS Unix socket paths must stay under 104 bytes
scripts/build-gvproxy.sh && scripts/build-launcher.sh
(cd nb && go build -o $SB/bin/nb . && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o $SB/bin/nb-linux .)
../2026-11-29-jbd2-benchmark/scripts/fetch-image.sh $SB/img   # see "Not verified" for its path bug
scripts/prep-base.sh && scripts/prep-kmod.sh
scripts/hostile.sh stock stocknow onmain sealed sealednow sealed-dnsup closed handoff boundary-down
# (run twice: raw/hostile-run1 with the first probes and order, raw/hostile with the final ones)
scripts/frames.sh          # short frames through the kernel module
scripts/mtu.sh             # the largest MTU per transport
python3 scripts/dgram-limits.py
scripts/timewait.sh series-default gvproxy-series
scripts/timewait.sh tune-timewait-1s gvproxy-tune SB_TIMEWAIT_MS=1000
scripts/restart.sh direct-gram direct-stream pair repoint pair-nobufs
scripts/bench.sh 5         # the head-to-head and the diagnostic cells, one lock hold per round
MEASURE=bulk BENCH_OUT=diag scripts/bench.sh 3 A-1500 V-1500 A-65520 V-65520 F-65520
TRANSPORTS=gram scripts/profile.sh   # the stream transport was not profiled
python3 scripts/analyze.py raw/bench > raw/bench/analysis.md
python3 scripts/hostile-summary.py raw/hostile > raw/hostile/summary.md
python3 scripts/restart-analyze.py raw/restart/*.jsonl > raw/restart/summary.md
```

## The bench cells

Every cell boots a fresh computer, then runs in this order:
the workload (on a computer with no connection state yet), one TCP stream each way for 5 s,
1-byte TCP round trips for 3 s, HTTP keep-alive requests for 3 s, new connections one after the
other for 3 s, and a burst of 2,000 connections 200 at a time. A connection not done in 5 s
counts as failed. Each round runs every cell once, in an order that moves by one cell each round.

| Cell | gvproxy | Transport | Where the computer connects |
|---|---|---|---|
| `native` | none: the bench client on the Mac | loopback | `127.0.0.1` |
| `A-stock-<mtu>` | `stock`, no flags | `unixgram`, `VFKT` | `192.168.127.254`, gvproxy's default NAT to the Mac's `127.0.0.1` |
| `A-<mtu>` | `series`, `-no-gateway-api -outbound-deny 10.0.0.0/8,172.16.0.0/12,100.64.0.0/10,169.254.0.0/16` | `unixgram`, `VFKT` | the same |
| `T-<mtu>` | `tune`, A's flags, gVisor's TIME_WAIT at 1 s | `unixgram`, `VFKT` | the same |
| `F-<mtu>` | `series-fd`, A's flags | `unixgram` on a socketpair the helper holds | the same |
| `B-<mtu>` | `series`, A's flags | `unixstream` | the same |
| `C-<mtu>` | `series`, `-no-gateway-api -no-host-loopback -outbound-deny private,host,host-networks -outbound-handoff` | `unixgram`, `VFKT` | `198.18.0.10`, which the stand-in boundary dials at `127.0.0.1` |
| `D` | none: no network card | vsock | `127.0.0.1` through #378's relay and CONNECT proxy |

Why A's flags and not `-sealed`: `-sealed` refuses every address of the Mac, loopback included
(`host-networks` holds `127.0.0.0/8`), so no bench server on this Mac can be reached through it.
A's flags keep the deny list's check on every connection and leave the Mac's loopback reachable
through the NAT. Throughput and round trips do not depend on the flags: the check runs once per
connection. C runs `-sealed`'s exact flags with the hand-off.

The diagnostic cells ran in each of the five rounds beside the others, measuring the two streams
and the round trips only; `V` ran afterwards, in 3 rounds of its own with A and F:

| Cell | What changes from A, B or C |
|---|---|
| `N-1500` | A with no offload offered: checksums only, no TSO or UFO |
| `S-<mtu>` | A on `tune`: TIME_WAIT 1 s, SACK, 8 MB buffers, receive-buffer auto-tuning |
| `G-65520` | A with `GOGC=400` |
| `Q-<mtu>` | B on `tune` with 8 MB buffers on gvproxy's end of the stream |
| `H-<mtu>` | C on `tune` with 8 MB buffers on both ends of the hand-off socket |
| `V-<mtu>` | A on `tune` with gvproxy's vfkit socket connected to libkrun's once, so each frame is a `send`, not a `sendto` with a path |
