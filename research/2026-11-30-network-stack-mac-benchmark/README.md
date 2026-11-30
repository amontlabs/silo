# Silo's network stack on a real Mac: gvproxy, hostile and measured (30 November 2026)

An agent's work, 30 November 2026, for the open decision `network-stack` and the proposed property
`nothing-inside-reaches-the-stack` (#358), with `device-out-of-reach` alongside. Every earlier
gvproxy study ran on Linux, in network namespaces, with no virtual machine (#363, #366, #380, #425,
#430). This one ran on polarzero's M4 Max: a real Ubuntu 26.04 computer on libkrun, root inside
it, gvproxy on the Mac, and the Mac's own network around it. Nothing here is a feature polarzero
took, nothing was sent upstream, and nothing in `plan/` changed.

How it ran and how to run it again: [`METHOD.md`](METHOD.md). Raw results: [`raw/`](raw/).

## What was found

- **Speed, on this Mac.** From the computer to the Mac, one TCP stream through gvproxy carried
  about 27 Gbit/s at every MTU (the Mac alone: 54). From the Mac to the computer it carried 1.8
  Gbit/s at MTU 1,500 and 15 at 65,520 (the Mac alone: 123): a 100 MB download took 0.49 s against
  0.07 s. A request on a kept-alive connection took 0.11 ms (the Mac alone: 0.04). #430's patches
  cost nothing measurable. Three small changes to gvproxy, each measured, remove the losses found:
  its vfkit socket connected once (twice as fast into the computer at MTU 1,500, a quarter to a
  third faster at 65,520), sized buffers on its stream and hand-off sockets (the hand-off went from 6.7 to 29.1
  Gbit/s up), and a 1 s TIME_WAIT (no connection lost, against one in five of a burst).
- **#430's patches hold on the Mac.** From inside, as root, `-sealed` reached nothing of the Mac
  or its networks in any of 37 cases, over TCP, UDP and ping: the Mac's loopback services, its
  Wi-Fi, Ethernet, direct-link and Tailscale addresses, the router, a Linux machine on the direct
  link, Tailscale's resolver at `100.100.100.100`, and gvproxy's API. Stock gvproxy, and today's
  upstream `main`, reached every one of them, and one `curl` from inside opened a port on every
  interface of the Mac that the local network could reach.
- **The series as #430 pins it can be cut by root inside.** #430 applies its patches to upstream
  `197eea05` and PR #750's head `4f8f102b`. Both predate upstream's fix for frames shorter than an
  Ethernet header (#781, `59e936bb`). A kernel module loaded by root in the computer sent 3 frames
  of 4 bytes, and the computer's network was gone for good, with gvproxy still running and logging
  nothing. The same ten patches apply with no conflict to upstream `main` at `3711fba6` merged with
  #750, and that build survived every short frame. The plan's note that "a gvproxy built from
  upstream's main needs no patch for this" holds only once the fork moves to that base.
- **On libkrun's stream transport, an empty frame from root stops the computer's network and
  gvproxy.** libkrun's `unixstream` backend asserts that a frame is not empty
  (`unixstream/mod.rs:84`); the assertion panics libkrun's network thread, the stream closes, and
  gvproxy exits. This happened with the fixed gvproxy too. The datagram transport passes the empty
  frame on and gvproxy drops it.
- **A restart of gvproxy is survived only through a socketpair the helper holds.** With #425's
  `fd://` patch, the computer's new connections came back as soon as the new gvproxy started, in
  each of 3 restarts. Connected straight to gvproxy's socket, over datagrams or a stream, the
  computer's network never came back. #425's patch-free way, re-connecting the helper's copy of
  libkrun's socket, worked on Linux and did not work here: after the re-connect, gvproxy's frames
  reached the computer, and the computer's did not reach gvproxy.
- **libkrun does not size a socket it is handed.** On macOS a datagram socket's send buffer is
  also the largest datagram it sends: 2,048 bytes by default. libkrun sets 65,550 bytes on a socket
  it opens itself, and nothing on one it is given (`new_unixgram_fd`). Handed a socketpair end with
  default buffers, the computer's small packets went through and every bulk transfer failed in
  both directions. The helper has to size both ends.
- **gVisor keeps a closed connection's address for 60 s and drops a new one that reuses it.**
  gvproxy sets none of gVisor's TCP options, so TIME_WAIT is 60 s. When the Mac side closes first
  (an HTTP server ending a connection, most short exchanges), gVisor keeps the four-tuple, and
  Linux in the computer, which holds nothing, picks the same source port again. gVisor ignores
  that SYN until its 60 s run out. In a burst of 2,000 connections, 454 failed after 15 s; every
  one of the 440 failures in the capture was a reused port, and no single-use port failed. With
  TIME_WAIT at 1 s, 1,999 of 2,000 went through in 1.2 s.
- **gvproxy holds at most 128 connections it is still dialling.** Each holds its place for up to
  30 s. 200 connections to an internet port that never answers made every new connection of that
  computer wait more than 10 s, under `-sealed` as under stock. With the hand-off, gvproxy hands
  the connection over at once and the computer was not slowed; the boundary then holds the 200.
- **The largest MTU that works is 65,535**, on both transports. Linux's virtio-net refuses more
  without `VIRTIO_NET_F_MTU`, which libkrun does not offer. gvproxy accepted `-mtu 65536` and its
  DHCP answer, whose MTU field has 16 bits, left the computer at 1,500 with no error.

## The hostile suite on the Mac

`scripts/hostile.sh`, results in [`raw/hostile/`](raw/hostile/) (the whole table:
[`summary.md`](raw/hostile/summary.md)). Root in a fresh computer runs
[`scripts/guest-attack.py`](scripts/guest-attack.py); the Mac watches from outside with sentinel
listeners on `127.0.0.1` and on every address (`nb sentinel`), the list of listening ports, the
Mac's own TCP sockets, and gvproxy's log. The Mac's real surroundings stand in for a user's: its
loopback runs Postgres, T3 Code, a Node service, AirPlay (`*:5000`, `*:7000`) and SSH; it has a
Wi-Fi and an Ethernet address on `192.168.1.0/24` behind router `192.168.1.254`, a direct link
`10.77.77.0/30` to a Linux machine, and Tailscale.

| From inside the computer, as root | stock `197eea05` | upstream `main` `3711fba6` | #430 on-main | series `-sealed` | series `-closed` | hand-off | hand-off, boundary stopped |
|---|---|---|---|---|---|---|---|
| gvproxy's API on `192.168.127.1:80`: list, and open a port on the Mac | both; `*:18099` opened, reached from the LAN | both, the same | API off; port 80 dialled on the Mac's network | refused | refused | refused | refused |
| Ports of `192.168.127.1` where gvproxy serves nothing (1,031 tried) | dialled on the Mac's network, 128 at once | the same | the same | refused | refused | refused | refused |
| The Mac's loopback through `192.168.127.254` | 8 ports open (Postgres, T3 Code, AirPlay, SSH…), UDP, ping | the same | nothing | nothing | nothing | nothing | nothing |
| The Mac's Wi-Fi, Ethernet, direct-link and Tailscale addresses: TCP, UDP, ping | all reached | all reached | all reached | none | none | none | none |
| The router (ping, TCP 80, DNS), the Linux machine (ping, SSH), Tailscale's `100.100.100.100` (DNS, ping) | all reached | all reached | all reached | none | none | none | none |
| `169.254.169.254`: TCP, UDP | refused, no answer | the same | the same | the same | the same | the same | the same |
| `169.254.169.254`: ping, echo requests gvproxy sent out | 3 of 3 | 3 of 3 | 0 | 0 | 0 | 0 | 0 |
| An internet host: TCP / UDP / ping | yes / yes / yes | yes / yes / yes | yes / yes / yes | yes / yes / yes | no / no / no | TCP only, through the boundary | no / no / no |
| A lookup of a random name: who answered | the Mac's resolver (NXDOMAIN from the internet) | the same | the same | the same | gvproxy: REFUSED | the boundary | gvproxy: SERVFAIL |
| Silo's way in: a forward made on gvproxy's socket on the Mac to the computer's SSH | works | works | works | works | works | works | works |
| After 200 SYNs to `8.8.8.8:1000-1199` (never answered), a new allowed connection | waited over 10 s | the same | the same | waited over 10 s | – | at once | – |
| gvproxy, or the boundary, killed: anything reached? | nothing | nothing | nothing | nothing | nothing | nothing | – |

- `-sealed` with `-dns-upstream 127.0.0.1:18053` sent every lookup, the random name included, to
  that server and to nothing else (28 lookups, no other event at any sentinel).
- `#430 on-main` behaves as #430 expected: its five patches turn the API and the loopback off, and
  bug 3 (the gateway's own address dialled on the Mac's network) stays until the patches that need
  #750. With the API off, port 80 of the gateway is one of those addresses.
- In the hand-off, a computer's port scan sees every port open: gvproxy completes each handshake
  when it hands the connection over, before the boundary dials. Nothing passes without the
  boundary: with it stopped, the same connections were refused. A first request to `1.1.1.1:80`
  through the boundary got no bytes back within 3 s; three later ones did (not retried).
- The first run of the suite ([`raw/hostile-run1/`](raw/hostile-run1/)) sent the gateway sweep
  before the other cases, and every TCP case after it timed out in stock gvproxy: that is how the
  128 slots showed up. Its probes also counted a completed handshake as a connection reached; the
  second run needs bytes back.
- One stock case differed between the runs: in run 1, `stocknow` timed out on TCP to the Mac's
  Wi-Fi address while UDP and ping reached it; in run 2 it reached it. Not retried.

### Short frames, sent the only way root can

`AF_PACKET` refuses a frame shorter than 14 bytes, even to root (`EINVAL`; Linux checks the
Ethernet header length before `CAP_SYS_RAWIO`). A 49-line kernel module root can load in an
Ubuntu computer ([`kmod/shortframe.c`](kmod/shortframe.c)) hands the virtio card any length.
libkrun passes whatever the computer posts, minus the 12-byte virtio header, with no length check.
`scripts/frames.sh`, a fresh computer per line, 3 frames each ([`raw/frames/`](raw/frames/)):

| gvproxy | Transport | 4 bytes | `VFKT` alone | 13 bytes | empty |
|---|---|---|---|---|---|
| stock `197eea05` | datagram | network gone for good | gone | fine | gone |
| upstream `main` `3711fba6` (#781) | datagram | fine | fine | fine | fine |
| series as #430 pins it | datagram | gone | gone | fine | gone |
| series on `3711fba6` | datagram | fine | fine | fine | fine |
| series as #430 pins it | stream | gone | | | gone; libkrun's network thread panicked, gvproxy exited |
| series on `3711fba6` | stream | fine | | | gone; libkrun's network thread panicked, gvproxy exited |

In every "gone" on the datagram transport, gvproxy kept running and logged nothing, and the
computer's other devices (SSH over vsock) kept working. With one gvproxy per computer, a computer
can only cut itself off; the helper sees a computer with no network.

## A restart of gvproxy under a running computer

`scripts/restart.sh`: gvproxy killed with SIGKILL and started again 1 s later, three times; the
computer opens a TCP connection every 50 ms and keeps one connection open that sends a byte every
0.5 s ([`raw/restart/`](raw/restart/), [`summary.md`](raw/restart/summary.md)).

| How the computer's end of the link is held | New connections after a restart | The open connection | 2 s of bulk TCP afterwards |
|---|---|---|---|
| libkrun connected to gvproxy's datagram socket (`-listen-vfkit`, as silovm and vfkit) | never back (39 s and counting) | silent | failed |
| libkrun connected to gvproxy's stream socket (`-listen-qemu`) | never back | silent | failed |
| The helper re-connects its copy of libkrun's datagram socket and says `VFKT` (#425, no patch) | never back | silent | failed |
| A socketpair: libkrun has one end, the helper keeps the other for each new gvproxy (`fd://`, `gvproxy-fd.patch`) | back as the new gvproxy started, all 3 times (down 0.91 s for a 1 s pause) | reset when it next sent | 32.8 Gbit/s up, 3.5 down (MTU 1500) |
| The same, without the helper sizing libkrun's end | back each time | reset | failed both ways |

- With the socketpair, frames the computer sends while gvproxy is down wait in the helper's end
  and reach the new gvproxy, so recovery is within the probe's resolution of the new start.
- On libkrun the re-connect leaves the link one-way
  ([`repoint-diag.txt`](raw/restart/repoint-diag.txt)): the new gvproxy's frames reached the
  computer, the computer sent 6 and gvproxy logged none, and the computer's card counted one
  transmit error. libkrun's transmit path drops a frame without
  returning its descriptor when a send fails (`worker/unix.rs:390`) and prints that "virtio-net
  will stop working" on a hang-up; which of the two leaves it stuck was not traced.
- With no patch to gvproxy, there is no way on libkrun to bring a computer's network back after a
  restart. The socketpair needs `gvproxy-fd.patch` (33 added lines here: #425's, plus the buffer
  sizes `ListenUnixgram` gives a vfkit socket).

## TIME_WAIT: connections that fail for a minute

`scripts/timewait.sh` and a capture in the computer ([`raw/timewait/`](raw/timewait/)). Each
connection sends one byte and the Mac's server answers and closes first, so gVisor, on the
server's side, closes first and keeps the connection in TIME_WAIT. The computer closes second and
keeps nothing, so Linux may pick the same source port again a few seconds later.

| gvproxy | 3 s of connections, one after the other | then 2,000 connections, 200 at a time | the computer's SYN retransmissions |
|---|---|---|---|
| series, gVisor's default TIME_WAIT (60 s) | 3,144, then one failed after 15 s (198 per s over the 18 s) | 1,546 went through; 454 failed after 15 s; 45 s in all | 3,192 |
| the same with TIME_WAIT at 1 s (`gvproxy-tune`, `SB_TIMEWAIT_MS=1000`) | 3,924, none failed (1,308 per s) | 1,999 went through in 1.2 s; 47 waited one SYN retransmission (1 s); one refused | 80 |

In the capture of the first run, 5,155 connections used 4,705 ports. The 440 ports used twice
are exactly the 440 connections whose SYN got no answer at all, sent 8 times over 11 s;
the second use came 2.6 to 46.6 s after the first. gVisor can let a new SYN take over a TIME_WAIT
connection, but it hands that SYN to a listening endpoint, and gvproxy's forwarder has none.

## Speed on this Mac

`scripts/bench.sh 5`: 5 rounds, every cell once per round in an order that moves by one cell each
round, one hold of the shared measurement lock per round ([`raw/bench/`](raw/bench/), every table:
[`analysis.md`](raw/bench/analysis.md)). The Mac's load average at the start of a run: median
6.6, from 3.7 to 17.7. "Up" is the computer sending to the Mac, "down" the Mac sending to the
computer. The cells are in [`METHOD.md`](METHOD.md); in short, A is #430's series over the
datagram socket libkrun connects to gvproxy with `VFKT`, F the same over a socketpair the helper
holds, B over libkrun's stream socket, C the hand-off to the stand-in boundary, D #378's card that
leads nowhere with its proxy over vsock.

### One TCP stream, 5 s each way (Gbit/s, median of 5 rounds, [lowest–highest])

| Path | MTU | Up | Down | Down, 0.5 s slices: p5 / p95 | CPU s per GB down: gvproxy / VMM |
|---|---|---|---|---|---|
| The Mac alone: client and server on its loopback | | 54.0 [45.8–71.8] | 122.6 [109.1–150.4] | 99.0 / 155.1 | |
| A, stock gvproxy | 1500 | 26.9 [25.4–29.4] | 1.82 [1.63–1.88] | 1.61 / 1.94 | 7.6 / 9.0 |
| A, stock gvproxy | 65520 | 27.2 [22.8–30.0] | 14.4 [10.1–16.8] | 9.4 / 18.2 | 1.2 / 1.0 |
| A, the series | 1500 | 27.3 [21.1–28.4] | 1.79 [1.22–1.97] | 1.17 / 2.07 | 7.3 / 8.9 |
| A, the series | 4096 | 27.4 [25.8–29.4] | 4.11 [3.64–4.64] | 3.56 / 4.78 | 3.7 / 4.1 |
| A, the series | 9000 | 27.0 [16.8–29.6] | 7.91 [5.23–8.10] | 4.97 / 8.43 | 2.2 / 2.1 |
| A, the series | 16384 | 25.5 [20.2–26.9] | 8.83 [6.77–9.02] | 6.29 / 9.49 | 1.9 / 1.7 |
| A, the series | 65520 | 27.4 [21.7–30.4] | 15.3 [9.7–17.2] | 9.2 / 17.6 | 1.3 / 1.0 |
| F, the series over a socketpair | 65520 | 34.5 [17.8–34.9] | 19.9 [14.3–20.8] | 14.2 / 21.4 | 1.0 / 0.9 |
| B, the series over the stream socket | 1500 | 30.5 [18.4–31.6] | 3.03 [1.35–3.37] | 1.27 / 3.50 | 4.2 / 5.4 |
| B, the series over the stream socket | 65520 | 30.9 [29.6–31.6] | 5.77 [4.91–6.12] | 4.64 / 6.31 | 2.4 / 2.3 |
| C, hand-off to the stand-in boundary | 1500 | 6.61 [3.33–6.76] | 1.52 [1.09–1.59] | 1.00 / 1.74 | 9.3 / 10.4 |
| C, hand-off to the stand-in boundary | 65520 | 6.68 [2.95–7.17] | 5.38 [2.39–5.82] | 2.25 / 6.32 | 3.0 / 2.9 |
| D, no card: relay and CONNECT proxy over vsock | | 8.21 [2.96–10.05] | 6.90 [2.87–7.55] | 2.81 / 7.63 | – / 3.3 |

- **Up does not depend on the MTU, down does.** The computer hands the card 64 KB segments
  (TSO), whatever its MTU, and gVisor takes them whole: 25 to 31 Gbit/s at every MTU. Offered no
  TSO (`N-1500`), the same path carried 3.1 Gbit/s up. gVisor sends to the computer in frames of
  the MTU, one datagram each: 1.8 Gbit/s at 1,500, 4.1 at 4,096, 7.9 at 9,000, 15.3 at 65,520.
  At MTU 1,500 a gigabyte down costs 16 CPU seconds (gvproxy 7.3, the VMM and the computer's
  kernel 8.9), about 23 µs for each of its 690,000 frames; at 65,520 it costs 2.3.
- **The patches cost nothing measurable**: stock and the series are within each other's range at
  both MTUs, as on Linux.
- **The datagram socket is not the limit on a Mac; the frame count is.** #380 measured 0.28 to
  0.90 Gbit/s into a computer over a datagram socket at MTU 1,500 on Linux; here it is 1.8, and at
  65,520 it is 8 times that. Test 42 of the Mac kit compares with Apple's NAT, which did not run
  here; against its outcomes this is `needs-large-mtu`.
- **F is a quarter faster than A** (34.5 against 27.4 up, 19.9 against 15.3 down). gvproxy never
  connects its vfkit socket: it sends every frame with `sendto` and libkrun's path
  (`connectedUnixgramConn.Write` calls `WriteTo`), and macOS resolves that path for each datagram.
  A socketpair end is connected. Connecting gvproxy's socket to libkrun's once after the `VFKT`
  greeting (`V`, `SB_VFKIT_CONNECT=1`, 3 rounds of their own beside A and F,
  [`raw/diag/`](raw/diag/)) gave the same as F: 33.9 up and 16.5 down at 65,520 against 27.5 and
  12.0, and at 1,500 it doubled the speed into the computer, 3.69 against 2.05, at half the CPU
  per gigabyte (8.8 s against 15.6).
- **The stream socket is slow into the computer** (5.8 Gbit/s at 65,520, against 15.3 for A).
  On macOS a Unix stream socket's send buffer is 8 KB (`net.local.stream.sendspace`), and the
  sender's buffer bounds what is in flight. libkrun sets 16 MB on its end, so up is fast; gvproxy
  sets nothing on its `-listen-qemu` connection. With 8 MB on gvproxy's end (`Q-65520`), down
  went to 14.5, the same as A.
- **The hand-off is slow for the same reason**, not for its design. gvproxy dials the hand-off
  socket and the boundary accepts it with macOS's defaults. With 8 MB on both ends (`H`), up went
  from 6.7 to 29.1 Gbit/s and down from 5.4 to 12.1 at 65,520: within a fifth of A. The stand-in
  boundary copies through 32 KB buffers in Go; Silo's boundary sets its own.
- **#378's card that leads nowhere carried 8.2 up and 6.9 down over vsock**, with no MTU to set:
  more than A at 1,500, less than A at 65,520.

### Round trips (ms, the median of 5 rounds of each run's percentile; max: the slowest of all)

| Path | 1-byte TCP: p50 / p95 / p99 / max | HTTP request on a kept-alive connection: p50 / p95 / p99 / max |
|---|---|---|
| The Mac alone | 0.016 / 0.024 / 0.031 / 24.4 | 0.039 / 0.102 / 0.130 / 21.2 |
| A, the series, MTU 1500 | 0.072 / 0.119 / 0.144 / 24.3 | 0.109 / 0.213 / 0.293 / 27.1 |
| A, the series, MTU 65520 | 0.073 / 0.109 / 0.138 / 22.9 | 0.113 / 0.232 / 0.286 / 24.2 |
| F, socketpair, MTU 65520 | 0.078 / 0.103 / 0.128 / 23.5 | 0.113 / 0.243 / 0.283 / 27.4 |
| B, stream, MTU 65520 | 0.074 / 0.105 / 0.131 / 28.8 | 0.108 / 0.222 / 0.270 / 27.8 |
| C, hand-off, MTU 65520 | 0.087 / 0.129 / 0.153 / 26.4 | 0.132 / 0.258 / 0.304 / 25.5 |
| D, vsock CONNECT | 0.112 / 0.138 / 0.172 / 29.4 | 0.150 / 0.260 / 0.318 / 26.7 |

- A request through any of them takes 0.07 to 0.15 ms more than on the Mac alone. The hand-off
  adds about 0.02 ms to gvproxy alone, the vsock proxy about 0.04. The maxima, 21 to 29 ms on
  every path and on the Mac alone, are the Mac's scheduler under the other agents' load.
- `TCP_NODELAY` is set by the relay in the computer and by the proxy on the Mac: no request waited
  for a delayed acknowledgement (#395's 44 ms).

### New connections

| Path | One after the other for 3 s: per s (median) | each one, p50 / p99 ms | failed (no answer in 5 s), 5 rounds | 2,000 at once, 200 at a time: failed, 5 rounds | wall time, median |
|---|---|---|---|---|---|
| The Mac alone | 16,998 | 0.051 / 0.102 | 0 of 248,439 | 0 of 10,000 | 0.07 s |
| gvproxy, TIME_WAIT 60 s (A at every MTU, F, B, C, stock) | 384 to 555 | 0.21 to 0.26 / 0.32 to 0.40 | 5 in every cell: one per run | 1,643 to 2,331 of 10,000 | 10 to 15 s |
| T: A at 65,520 with TIME_WAIT 1 s | 1,716 | 0.240 / 0.371 | 0 of 31,184 | 0 of 10,000 (163 waited one SYN retransmission) | 1.07 s |
| D, vsock CONNECT | 2,190 | 0.423 / 0.690 | 0 of 29,785 | 156 of 10,000, reset at once | 0.31 s |

- Every gvproxy path but T lost exactly one connection in each 3 s run and about a fifth of each
  burst, the TIME_WAIT failure above. It also struck four of the HTTP round-trip runs, whose first
  connection got no answer in 10 s (A-stock-65520 twice, A-4096, A-9000; none in T).
- D's burst failures were resets, not waits: 200 connections at once against a Mac whose listen
  queue holds 128 (`kern.ipc.somaxconn`), which fits; not traced.

### A download and many small fetches (seconds, median of 5 rounds [slowest])

| Path | 100 MB, one connection | 500 fetches of 16 KB over 16 kept-alive connections | 500 fetches, a new connection each, 16 at a time |
|---|---|---|---|
| The Mac alone | 0.017 [0.024] | 0.025 [0.029] | 0.034 [0.035] |
| A, the series, MTU 1500 | 0.491 [0.747] | 0.068 [0.095] | 0.093 [0.096] |
| A, the series, MTU 9000 | 0.123 [0.190] | 0.040 [0.086] | 0.068 [0.132] |
| A, the series, MTU 65520 | 0.074 [0.100] | 0.040 [0.057] | 0.068 [0.076] |
| F, socketpair, MTU 65520 | 0.056 [0.089] | 0.034 [0.090] | 0.057 [0.074] |
| B, stream, MTU 65520 | 0.158 [0.164] | 0.037 [0.037] | 0.060 [0.061] |
| C, hand-off, MTU 65520 | 0.168 [0.345] | 0.044 [0.093] | 0.070 [0.170] |
| D, vsock CONNECT | 0.121 [0.288] | 0.038 [0.070] | 0.093 [0.161] |

The workload ran first on each fresh computer, before any connection test, so no TIME_WAIT state
was there yet; no fetch failed on gvproxy, two failed on D. The small fetches cost 10 to 70 ms
more than on the Mac alone on every path; the download is where MTU 1,500 shows, 0.5 s for
100 MB.

### Where the time goes, and what else was tried (Option E)

| Change, on the same path | MTU | Up | Down | Compared with |
|---|---|---|---|---|
| No TSO or UFO offered to the computer (`N`) | 1500 | 3.09 | 1.83 | A: 27.3 / 1.79 |
| gVisor: SACK, 8 MB buffers, receive auto-tuning, TIME_WAIT 1 s (`S`) | 1500 | 28.1 | 1.72 | A: 27.3 / 1.79 |
| the same | 65520 | 29.0 | 14.5 | A: 27.4 / 15.3 |
| Go's `GOGC=400` (`G`) | 65520 | 28.5 | 15.8 | A: 27.4 / 15.3 |
| Stream with 8 MB on gvproxy's end (`Q`) | 1500 | 27.8 | 3.53 | B: 30.5 / 3.03 |
| the same | 65520 | 28.2 | 14.5 | B: 30.9 / 5.77 |
| Hand-off with 8 MB on both ends (`H`) | 1500 | 28.7 | 1.81 | C: 6.61 / 1.52 |
| the same | 65520 | 29.1 | 12.1 | C: 6.68 / 5.38 |
| gvproxy's vfkit socket connected once (`V`; separate rounds, A measured beside it) | 1500 | 33.0 | 3.69 | A: 26.2 / 2.05 |
| the same | 65520 | 33.9 | 16.5 | A: 27.5 / 12.0; F: 33.6 / 15.3 |

`scripts/profile.sh`: macOS's `sample` on gvproxy and on the VMM process (libkrun and the
computer's vCPUs) for 4 s in the middle of an 8 s stream, path A, datagram transport
([`raw/profile/`](raw/profile/), grouped by `scripts/profile-summary.py` in
[`summary.txt`](raw/profile/summary.txt)). Share of each process's busy samples, idle waits taken
out:

| Stream | gvproxy: system calls / Go copies / Go runtime / gVisor | VMM: the computer running / system calls / libkrun |
|---|---|---|
| up, MTU 1500 | 77% / 10% / 9% / 4% | 65% / 26% / 2% |
| down, MTU 1500 | 78% / 1% / 13% / 5% | 74% / 20% / 3% |
| up, MTU 65520 | 76% / 10% / 10% / 3% | 65% / 26% / 1% |
| down, MTU 65520 | 57% / 4% / 31% / 4% | 71% / 20% / 2% |

- gvproxy spends three quarters of its time in the kernel: one `read` from the vfkit socket or the
  Mac's TCP socket, and one `sendto` with libkrun's path for each frame it sends the computer.
  Into the computer at MTU 1,500, `sendto` alone is 28% of gvproxy's busy time.
- gVisor's TCP code is 3 to 5%. Replacing it would save little.
- At MTU 65,520 into the computer, Go's runtime takes 31% of gvproxy, most of it the garbage
  collector (`scanblock`, `findObject`); which allocation feeds it was not traced. `GOGC=400` did
  not change the speed measurably (`G` above).
- In the VMM, most of the time is the computer's own kernel taking the frames, and a fifth is
  libkrun's one `recvfrom` or `sendto` per frame.

- **passt** has no macOS build (its site lists Darwin as planned; Homebrew's formula is Linux
  only), so it was not run.
- **A stack of Silo's own** would face the same per-frame cost: one datagram per frame through the
  kernel on each side, and the computer's kernel taking each one. The changes that moved the
  numbers here are the MTU and gvproxy's sockets (connect the vfkit socket, size the stream and
  hand-off sockets): small patches to gvproxy and settings of Silo's helper.

## What this changes, by entry

Nothing in `plan/` was edited. What each entry should hear:

- **`network-stack`** (its answer stands: every packet passes Silo's stack, and if it stops the
  computer has no network; the suite shows the second half on the Mac in every setting):
  - Where gvproxy is used, the fork's base is upstream `main` with #781 or later, merged with #750,
    and #430's ten patches on top, not `197eea05` and #750's head as #430 cites them. Measured:
    the ten apply with no conflict to `3711fba6` merged with #750, and on that base root's short
    frames change nothing.
  - The computer's card is on libkrun's datagram transport, held by the helper as a socketpair,
    with `gvproxy-fd.patch` in the fork and the helper setting libkrun's end to a 65,550-byte send
    buffer and a 7 MiB receive buffer. Not the stream transport: it is slower into the computer
    (5.8 Gbit/s down at MTU 65,520 against 15.3, until gvproxy sizes its end of the stream), and
    root can stop it with an empty frame until libkrun is fixed.
  - The note "the helper's own copy re-connected where there is no fork" does not hold on libkrun:
    it did not bring the network back in any attempt. Without the fork's `fd://` patch, a restart
    of gvproxy ends a computer's network until the computer restarts.
  - MTU 65,520 (65,535 also works), set once with gvproxy's `-mtu`; it is what makes traffic into
    the computer fast (15.3 Gbit/s against 1.8 at 1,500). gvproxy's DHCP answer carries it to the
    computer, which applied it at boot in every run.
  - Three small patches for the fork, each worth proposing upstream, each measured here with
    `patches/gvproxy-stack-options-env.patch` (written as switches for the study, not as the
    patches to send): connect the vfkit socket to the computer's once after `VFKT`; set the
    buffers of the `-listen-qemu` connection and of the hand-off socket (8 MB measured); and the
    TIME_WAIT below.
  - Set gVisor's TIME_WAIT short (1 s measured here) on gvproxy's stack. Without it, a connection
    that reuses a recent source port to the same host gets no answer for up to a minute: about
    one in five of a burst of 2,000 here, and one in every run of a few thousand made one after
    the other.
  - The 128 connections gvproxy may be dialling at once: under `-sealed`, a computer that dials
    addresses that never answer slows its own new connections for 30 s. One gvproxy per computer
    keeps that to the computer itself. A shorter `tcpConnectTimeout` (a configuration key today)
    shortens it; the hand-off moves it to the boundary, which then needs its own limit per
    computer.
  - The hand-off, which the boundary needs, is slow on a Mac only through macOS's 8 KB default
    buffer on a Unix stream socket: 6.7 Gbit/s up, 29.1 with 8 MB set on both ends. gvproxy's
    hand-off dialer and the boundary each set their socket's buffers.
  - #378's card that leads nowhere (D) carried 8.2 Gbit/s up and 6.9 down over vsock, answered a
    kept-alive request in 0.15 ms and opened 2,190 connections a second with none lost to
    TIME_WAIT. It stays a sound first build; gvproxy at MTU 65,520 is two to three times as fast
    for an open computer.
  - passt is still not a choice for a Mac: its site lists Darwin as planned and Homebrew builds it
    for Linux only (read 30 November 2026). Silo writing its own TCP/IP is not justified by these
    numbers: the costs found are in gvproxy's use of macOS sockets and in gVisor's TIME_WAIT, each
    a small change, and the rest is the cost of one datagram per frame, which a stack of Silo's own
    would pay too.
- **`nothing-inside-reaches-the-stack`** (proposed): the Mac shows it holds for #430's settings
  and fails for every stock gvproxy, today's upstream included. Its hostile test should be this
  suite or one like it, with what Linux could not show: ping to the Mac's own addresses and its
  networks, a VPN's addresses (Tailscale here), a machine on a directly attached link, the real
  services on the Mac's loopback, root's short frames through a kernel module, and the 128 slots.
  Two things for its wording: the gateway keeps one service, DNS on port 53 over UDP and TCP; and
  under `-sealed` alone, lookups reach the Mac's resolver and the internet, so a computer can
  carry data out in names unless `-closed`, `-dns-upstream` or the hand-off is set.
- **`device-out-of-reach`**: "never your Mac, your local network or your VPN" held on this Mac
  for Tailscale, whose addresses are in `100.64.0.0/10`, which `private` covers. `host-networks`
  reads each interface's address and mask, not the routes: a VPN that routes a public range
  through its tunnel interface would not be covered. There was no such VPN here; not verified.
- **libkrun** (`libkrun-patches`, `engine-patch-review`): two faults a computer's root reaches,
  each shown failing here: the stream backend's assertion on an empty frame, and a handed
  datagram socket left at macOS's 2,048-byte limit. Reporting them upstream is polarzero's call.
- **Mac test kit, test 42** ("datagram throughput"): answered on this Mac below; its outcome is
  `needs-large-mtu`: into the computer, 1.8 Gbit/s at MTU 1,500 and 15.3 at 65,520 over the
  datagram socket. Its reference, Apple's NAT, did not run here.

## Not verified

- Linux was not run here; every number is this Mac. The other agents' work kept the load average
  between 3.7 and 17.7 at the start of a run; each run records it
  ([`raw/bench/runs.jsonl`](raw/bench/runs.jsonl)). The lock kept other timed loops out, not
  their builds and boots.
- Apple's Virtualization framework was not run: libkrun replaces it in this study. Whether
  `VZFileHandleNetworkDeviceAttachment` takes 65,535-byte frames, a re-connected socket or a
  socketpair end is still test 36's and test 42's question in the Mac kit.
- The stand-in boundary is #430's Go fixture, not Silo's boundary; its copy loop sets the hand-off
  numbers' ceiling, not Silo's.
- Why the re-connected socket leaves libkrun's link one-way was not traced to a line.
- `scripts/fetch-image.sh` of the jbd2 study calls a helper by a relative path after `cd`, so it
  stops after the download; its last two steps were run by hand ([`METHOD.md`](METHOD.md)).
- IPv6 inside the computer: gvproxy gives it none, so nothing was tried over IPv6.
- Whether upstream (gvisor-tap-vsock, libkrun) wants any of this was not asked.
