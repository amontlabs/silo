# What carries a computer's network at the boundary

## The choice

An agent's part, 30 November 2026 (updated with M4 Max measurements). You start a Linux computer
on your Mac and want every packet subject to Silo's rules, secrets and record without slowing down
package installs or transfers.

The options:

- Silo's patched `gvproxy` stack from the start, with the property `nothing-inside-reaches-the-stack`
  (recommended). Verified on polarzero's M4 Max on 30 November 2026: blocked 37 of 37 hostile cases
  from root inside a live VM (Mac loopback, Wi-Fi/Ethernet/direct-link/Tailscale, router, peer
  machines, metadata ping, gvproxy API, unused gateway ports), survived root's 4-byte short frames
  once rebased onto upstream `#781`, survived 3 of 3 stack restarts over a helper-owned `socketpair`
  (`fd://` patch), fixed gVisor's 60 s `TIME_WAIT` drop bug (0 of 10,000 burst failures at 1 s),
  and carried 33.9 Gbit/s up / 16.5 down at MTU 65520 (29.1 / 12.1 Gbit/s through the PROXY v2
  hand-off to the boundary). It costs carrying a small, clean patch series on top of upstream
  `gvproxy`.
- Apple's NAT. Cannot enforce rules, hold secrets at the boundary, or record hosts, and exposes
  local-network and wildcard Mac services.
- Writing a custom user-space TCP/IP stack or using `passt`. `passt` has no macOS build, and
  profiling showed 76–78% of `gvproxy`'s CPU is macOS datagram syscalls while gVisor's TCP stack is
  only 3–5%, so a custom stack would pay the same per-frame syscall floor.

Recommended: Silo's patched `gvproxy` stack from the start, setting `nothing-inside-reaches-the-stack`.
For a closed or allowlist-only computer without raw UDP/ICMP, `#378`'s vsock `CONNECT` proxy stays
available as a clean fallback (8.2 / 6.9 Gbit/s measured).

## Earlier choice (25 November 2026)

An agent's part, 25 November 2026. The drafts disagree here, and the choice of the first build decides it.

The case: polarzero starts main for the first time. Stock gvproxy, the driver #352 proposes, serves an
API on the computer's gateway that opens ports on every interface of the Mac, with no flag to turn it
off: one `curl` from inside made it listen on `0.0.0.0:2299` (#358). It also reaches the Mac's
loopback and a service on its LAN address. #363's 64-line patch, `-sealed`, closes all three, and the
internet still works. gvproxy carried 1.4 Gbit/s at the usual frame size on Linux and 4.1 with large
frames, against 14.7 for the kernel (#366).

What each draft says:

- #352, #348, #364 and #370: the first build runs main on Apple's NAT until the sealed gvproxy passes
  the Mac kit's test 07, shown as open, not checked and not recorded, and in reach of services on
  your Mac that listen on every address. This answer would then read "never Apple's NAT once rules
  exist".
- #373 (option A): the first build records model calls and hosts, which are facts only when every
  packet passes the boundary, so main is on Silo's stack from its first start, as this answer
  already says, and test 07 and #358's fix come first.

The options:

- Silo's stack from main's first start, gvproxy only as the sealed copy (recommended if polarzero
  takes option A). It costs test 07 passing before main starts.
- Apple's NAT in the first build until test 07 passes (with option B, or if test 07 fails). It costs
  a first build whose main reaches your network unchecked, which the first run has to say.

Recommended: Silo's stack from the start, with the sealed gvproxy, since #373 recommends option A. If
polarzero takes option B, the second option and #364's wording apply instead. #358's proposed
property, that nothing inside reaches the stack's own services except name lookups
(`nothing-inside-reaches-the-stack`), goes with it; the hostile test of #363 checks it.

## The earlier choice

The choice as it stood before 25 November 2026. The answer it recommended is now an option of the choice above.

An agent's part, 22 November 2026. An agent in a macOS computer runs `npm install`, and the
computer's rules allow only registry.npmjs.org and github.com. Apple's virtualization comes with a
network of its own, which lets a computer out with no rule.

The options:

- Silo's own network (recommended). Every packet of the computer passes through Silo, on macOS
  computers as on Linux ones, so rules, holds and secrets kept outside all work there. If that part
  of Silo stops, the computer has no network until it is back, and nothing goes around it. It costs
  speed on network-heavy work against a plain machine. That cost is not measured yet, and it is
  measured before anything relies on it.
- Apple's network for macOS computers. Nothing of Silo sits between the computer and the internet.
  It costs every limit at the edge of a macOS computer: no rule, no hold, no secret kept outside,
  and no record of what was sent.

Recommended: Silo's own network. The limits on what leaves a computer are the reason it has a
boundary, and with Apple's network a macOS computer would have none.

## Notes

The record's table of what can be seen per system gives "Silo's network stack" for a Linux
computer, and for a macOS computer "The same. Never Apple's NAT." The first has no mark, the
second is marked Notes.

The same table puts model calls, secrets and budgets at the boundary on both systems. Those lines
have their homes in the parts `boundary` and `traffic`.

## gvproxy sealed, measured (24 November 2026)

An agent's part. PR #358 found that, with gvproxy's defaults, code inside a computer opens a port on
every interface of the Mac through gvproxy's API, and reaches the Mac's own loopback at
`192.168.127.254`. A 64-line patch, `-sealed`, removes the API from the gateway, maps no address to
the host, and refuses to dial loopback, private, link-local and the host's own addresses. It is in
`research/2026-11-24-red-team-fixes/network/`.

| From inside a computer | Stock | API behind a token | Sealed |
|---|---|---|---|
| The Mac's loopback through `192.168.127.254` | 6 ports | 6 ports | none |
| A port opened on the Mac's every interface | yes | no | no |
| A service on the Mac's LAN address | reached | reached | not reached |
| A host on the internet | reached | reached | reached |
| Silo opens a port from the Mac, on its own socket | works | works | works |

A suggestion for the answer: no address inside a computer reaches an API or a service of the stack,
except name lookups. That is the property `nothing-inside-reaches-the-stack` that #358 proposes, and
the hostile test above checks it.

## What a user-space stack costs, measured on Linux (24 November 2026)

An agent's part, 24 November 2026. No virtual machine: a network namespace stood for the computer
and another for the internet, and a small program played the virtual machine monitor, handing the
computer's frames to the stack over a unix socket as libkrun does. Three runs each, the median.
The scripts are in `research/2026-11-24-linux-host/`.

| Path | Computer to internet | Internet to computer | Round trip | New connections per second |
|---|---|---|---|---|
| The kernel, with an nftables allow-list | 14.7 Gbit/s | 14.3 Gbit/s | 36 µs | about 5,000 |
| passt | 1.3 to 3.0 Gbit/s | 13.3 Gbit/s | 102 µs | about 2,800 |
| gvproxy, MTU 1500 | 1.4 Gbit/s | 0.96 Gbit/s | 187 µs | about 1,580 |
| gvproxy, MTU 65520 | 4.1 Gbit/s | 3.0 Gbit/s | 193 µs | about 1,490 |

- The kernel path cannot be Silo's boundary: nftables sees addresses and ports, not a request or a
  secret. It shows what a user-space stack costs against a plain machine: 3 to 15 times the
  throughput and 3 to 5 times the round trip.
- An `npm install` or an image download rarely passes 1 Gbit/s, so it is not slowed. Two computers
  that exchange gigabytes through the boundary are.
- gvproxy at MTU 1500, the usual setting, was under 1 Gbit/s into the computer, and three times
  faster at MTU 65520. Silo's stack should take large frames from the start.
- These are a floor for Silo's stack, which also reads HTTP. Measured on a Linux container, not on
  a Mac.

## vmnet networks on macOS 27 (24 November 2026)

An agent's part, 24 November 2026. Read, not tried. Since macOS 26 a `vmnet` network object can be
made by an app, and on macOS 27 attached to a virtual machine with
`VZVmnetNetworkDeviceAttachment` ([session 224](https://developer.apple.com/videos/play/wwdc2026/224/)).
The app can "configure the DHCP settings for the network, or add rules to forward TCP or UDP host
ports to specific virtual machines", and pass the network to another process over XPC. So each
computer can have a network of its own, and a port of main can reach your Mac, without Apple's
shared NAT. It is still Apple's network, and the session shows no way for Silo to read or refuse a
packet on it, so it does not replace the stack this answer is about for the boundary. It could
carry a computer whose network is open and unread, or Silo's own way in to a computer.

## The first build's spec

Agent, 24 November 2026, from [the build specs of the first
build](../../../research/2026-11-24-first-build-specs/README.md). The specs run main on Apple's NAT
until a patched gvproxy passes the Mac kit's test 07 (#359), then on gvproxy, as #364 proposes.
Writing them showed one more cost of the NAT: a macOS computer with no network device has no SSH
either, so a closed main is possible only on gvproxy, which can carry SSH with no other traffic. On
the NAT, open also reaches your local network and services on your Mac that listen on every address,
and the first run says so. Whichever carries the network, only the helper's attachment changes; the
SSH entries stay the same.

## If the first build records model traffic

An agent's part, 24 November 2026, from [the comparison of first builds](../../../research/2026-11-24-first-build-and-the-record/README.md). #370's specs run main on Apple's NAT until a patched
gvproxy passes the Mac kit's test 07. If model calls and hosts are in the first build's record,
main is on Silo's stack from its first start, as this answer already says, because a host or a
call is a fact only when every packet passes the boundary. Test 07 and #358's fix for gvproxy's API
then come before main's first start.

## A closed network with no stack

Agent, 25 November 2026, from `research/2026-11-25-techniques-from-two-tools/`. A third option
for the first build, between Apple's NAT and a patched gvproxy: main gets a network card whose
other end, on the Mac, answers ARP for one router address and drops every other frame. Main has
no route and no name server. The only way out is a proxy at `127.0.0.1:3128` in main, carried over
vsock to Silo on the Mac, which checks each `CONNECT host:port` against the rules and looks the
name up itself. A packet that does not go to the proxy goes nowhere, so every packet that leaves
passes Silo, as the answer asks, with no stack to build or patch.

Measured on Linux with a Unix socket in place of vsock: Claude Code worked through the proxy, each
of its connections was logged by host name, and without the proxy settings it reached nothing.
What it gives up: a program that ignores proxy settings, UDP (QUIC, DNS), ICMP and raw TCP to other
ports get nothing, where Silo's stack would carry them under rules. An open-source tool already
runs macOS 27 guests this way; a macOS guest needs the ARP answer, or it stays offline.

Recommended for the first build over Apple's NAT: it is closed or allowlisted from the first day,
and it does not wait on #359's test 07. Silo's full stack stays the answer for later.

## gvproxy as Silo's stack, measured (25 November 2026)

An agent's part, 25 November 2026, from `research/2026-11-25-gvproxy-component/`. Run on Linux, in
network namespaces, with no virtual machine and no Mac.

- #363's `-sealed` patch filters TCP and UDP. gvproxy 0.9.0 added ping forwarding, so a sealed
  computer still pings the Mac's own address and every machine on the local network. It also
  refuses only private ranges, so a local network on public addresses, as in an office, stays in
  reach.
- A patch of about 330 lines adds five options to gvproxy: no API on the computer's gateway, no
  address that leads to the Mac's loopback, a list of destinations that no TCP, UDP or ping may
  reach, lookups sent to a server Silo names or refused, and a hand-off of every TCP connection to
  Silo's boundary, after a PROXY protocol v2 header, so that gvproxy dials nothing. In 23 cases
  from inside a computer, it reaches nothing of the Mac or the local network. Closed, it reaches
  nothing at all and SSH still gets in. With the boundary stopped, it reaches nothing.
- The options cost nothing measurable against stock gvproxy: 1.4 Gbit/s out and 1.1 Gbit/s in at
  MTU 1500, 4.3 and 3.1 at MTU 65520. The hand-off adds about 0.1 ms per round trip. Over the
  datagram socket a Mac uses, traffic into the computer at MTU 1500 was 0.28 to 0.90 Gbit/s, which
  the Mac kit should measure on a Mac.

What I would choose, with #378's card that leads nowhere as one of the paths:

- The first build: #378's card and proxy for a closed main and a main limited to a list, with no
  gvproxy.
- The boundary takes connections both from that proxy and from gvproxy's hand-off, from its first
  version.
- An open main with rules, where every program works unchanged: gvproxy with this patch, run as a
  fork pinned to an upstream commit, with the five options proposed upstream so that the fork ends
  if they merge. Proposing them is public, so it is polarzero's call.
- Silo writes no TCP/IP of its own until a measured need. The costs measured come from gVisor's
  TCP engine and the socket that carries frames, so a program of Silo's own on the same engine
  would be no faster.

The answer above stays as it is: every packet still passes Silo, and nothing goes around it when
Silo's part stops.

## Where the drafts of 25 November disagreed (integration)

An agent's part, 25 November 2026, written while merging every draft into one branch (`research/2026-11-25-integration-2/`).

- #370's step 2 says a closed main is not possible on Apple's NAT, because a macOS computer with no network device has no SSH, so closed waits for a patched gvproxy. #378 makes closed possible with no stack: a network card that leads nowhere, a proxy over vsock, and SSH carried by a relay over vsock. #380 agrees and keeps gvproxy for an open main with rules later. Recommended: #378's card for the first build, closed or limited to a list, and #370's step 2 table changed to say so. Test 07 then stops blocking option A, as #378 says.
- #363's `-sealed` patch was said to close the Mac's loopback, its addresses and the local network. #380 found that gvproxy 0.9.0 forwards ping, which `-sealed` does not filter, so a sealed computer still pings the Mac and the local network. Recommended: where gvproxy is used, #380's patch with `-outbound-deny` replaces #363's, and test 07 of the Mac kit adds a ping to the Mac's address and to a machine on the local network.
- #382 puts main on Apple's NAT for its first start, for about two minutes, because the relay that carries SSH over vsock has to be installed over SSH. That goes against this answer's "never Apple's NAT". It is its own open entry, `way-in-before-the-relay`, and its notes say what each way costs.

## The boundary end to end (25 November 2026)

An agent's part, 25 November 2026 (`research/2026-11-25-boundary-end-to-end`). One Zig boundary
took both ways in on Linux: #378's `CONNECT` and #380's hand-off. A request on a kept-alive
connection took 0.22 ms with no boundary, 0.53 ms by `CONNECT` and 0.71 ms by the hand-off. Three
faults came up between the drafts.

- #378's relay sets no `TCP_NODELAY`. A reply the boundary writes in two pieces then waits for a
  delayed acknowledgement: 44 ms on every kept-alive request and on the first byte of every stream.
  One line fixes it. The relay on the Mac needs the same.
- #380 runs the hand-off with `-outbound-deny private,host`, which drops `169.254.169.254` before
  the boundary sees it, so #379's metadata server is unreachable. gvproxy's `-ec2-metadata-access`
  does not help: at upstream `197eea05` it never reaches the stack's configuration. With the deny
  list cut to `host` and a one-line fix of the flag, the computer got its Google and Azure tokens.
- #374 tells computers apart by the address a connection comes from. Neither way in gives one: vsock
  has none, and every computer behind its own gvproxy is `192.168.127.2`. The boundary gave each
  computer its own socket on each way in, and its own port for lookups.

## Where the drafts disagreed, second pass (integration)

An agent's part, 25 November 2026, written while merging #390 and #392 to #396 onto #391 (`research/2026-11-25-integration-2/`).

- #380 runs gvproxy's hand-off with `-outbound-deny private,host,host-networks`, which drops `169.254.169.254` before the boundary sees it. #379 serves cloud credentials from a metadata server at that address. #395 found the two cannot both hold. Recommended: gvproxy hands the metadata address to the boundary like any other connection, so the boundary answers it, and the deny list keeps `host` and `host-networks`. This needs #395's one-line fix of `-ec2-metadata-access`, or the same rule in #380's patch.
- #374 tells computers apart by the address a connection comes from. Neither way in gives one: vsock has no address, and every computer behind its own gvproxy is `192.168.127.2`. Recommended, as #395 built it: one socket per computer on each way in, and one port per computer for lookups.
- #378's relay sets no `TCP_NODELAY`, which cost 44 ms on every kept-alive request in #395's run. A one-line fix in #378's relay and in the Mac end.

## A restart of the stack under a running computer (25 November 2026)

An agent's part, from `research/2026-11-25-network-link-restart/`. Run on Linux, in network
namespaces, with gvproxy v0.9.0; no virtual machine and no Mac.

The case: gvproxy crashes at 3 a.m., or is upgraded, while main runs. Handed straight to gvproxy's
socket, as silovm and vfkit do, main's network never comes back (#390). Three ways for the helper to
hold main's end of the link brought it back within 0.1 s of gvproxy being up again, with gvproxy as
the helper's child, one per computer:

- The helper keeps its own copy of the socket it gave Apple's framework, and connects it again to
  each new gvproxy. No patch, no copy of any frame.
- The helper starts gvproxy with one end of a socketpair as an inherited descriptor (a 28-line patch)
  and keeps a copy for the next one. No copy, and frames sent during the restart are not lost.
- The helper relays every frame. One copy of each; the only way that can also reset, in main, the
  connections the restart cut.

What a restart costs either way: every connection open at that moment is lost, because gvproxy
keeps its half in memory. A connection that sends is reset at once; one that only waits (a model's
streamed reply, a held reply) waits until its program's own timeout, or for ever. gvproxy's forwards
are lost too, so the helper opens Silo's way in again. A second `VFKT` reaching a gvproxy that
already has its computer cuts that computer off for good with nothing logged, so the helper says it
once per start.

Suggested, with the gvproxy fork #380 proposes: the socketpair hand-off, and the helper's own copy
re-connected where there is no fork. The stack is restarted on purpose only outside a night, and a
crash in a night is a fact in the record, with the connections it cut. Four questions go to the Mac
kit's test 36: whether the framework keeps using a socket connected again, keeps its card working
after a second of send errors, takes a socketpair end, and lets root inside send a 4-byte frame.

An agent's part, 25 November 2026 (`research/2026-11-25-boundary-conflicts`). Each of the three
faults above has a fix, and a test that fails without it.

- #378's relay inside the computer sets `TCP_NODELAY` on the program's connection. A boundary that
  writes a reply in two pieces then answers a kept-alive request in 1.5 ms instead of 44 ms. The
  relay is in the Linux computer on both systems, so this is one line in one place.
- In hand-off mode, gvproxy hands every TCP connection to the boundary before its own checks. Its
  deny list and its metadata check apply only when gvproxy dials out itself, which it never does in
  this mode. With #380's flags unchanged (`-outbound-deny private,host`) and with `-sealed`, the
  computer got its Google and Azure tokens from the boundary. A private address still reached
  nothing: the boundary refused it. Cutting the deny list to `host` was the other fix, but `-sealed`
  puts `private` back in. gvproxy's `-ec2-metadata-access` bug is a separate fix for upstream, with a
  test that fails on `197eea05`.
- The boundary knows a computer by the socket its connection arrives on: its own vsock listener by
  `CONNECT`, its own hand-off socket, its own port for lookups. This needs one gvproxy per computer,
  as #380 runs it. #374, which knows a computer by an address, skipped both its checks for a
  connection from an address no computer has: a key nobody was given reached the provider, and no
  budget applied. Patched, such a connection is refused with "this connection comes from no computer
  Silo knows".

An agent's part, 26 November 2026 (research `2026-11-25-gvproxy-upstream`). #380's patch to gvproxy
is now ten patches against upstream: nine written to be sent upstream as separate pull requests and
one, the `-sealed` and `-closed` shorthands, kept only by Silo. If the nine merge, Silo runs
upstream gvproxy with its own flags and keeps no fork. Three of the nine fix bugs that the stack
has today, each shown failing first: `-ec2-metadata-access` does nothing, so #395's metadata path
needs the fix; ping reaches 169.254.0.0/16, which TCP and UDP refuse; and a connection to a port of
the gateway where gvproxy serves nothing goes to the same address on the host's network. #380's
suite, extended, passes every case with the series in all seven settings Silo would use. Sending
anything upstream is polarzero's call.

## Settled in the consolidation (27 November 2026)

Settled, 27 November 2026, in the consolidation: the answer stands, and each point above is in it or in another entry. #378's card that leads nowhere, with the proxy and SSH over vsock, is one way in of Silo's stack, so a closed main needs no Apple's NAT. Where gvproxy is used, it is #380's patch (`-outbound-deny`), which hands the metadata address to the boundary. Computers are told apart by one socket per computer on each way in. The first start is `way-in-before-the-relay`'s.

## More research on this (27 November 2026)

An agent's part, 27 November 2026. These reports bear on this entry, and its notes did not point to them. The answer is unchanged.

- `research/2026-11-25-gvproxy-upstream/` (#430) holds the patches, the suite and the texts for upstream that the note of #430 above describes.
- `research/2026-11-25-red-team-round-two/` (#435), finding 1: on gvproxy v0.9.0, a frame shorter than an Ethernet header cut a computer's link for good or ended gvproxy. Upstream's `main` drops such a frame since, as read on 27 November 2026 at commit `e161590`, so a gvproxy built from it needs no patch for this. The report also finds that the helper cannot count on SIGTERM to stop gvproxy.

## Measured on this Mac (30 November 2026)

An agent's part, 30 November 2026, from
[`research/2026-11-30-network-stack-mac-benchmark/`](../../../research/2026-11-30-network-stack-mac-benchmark/README.md)
on polarzero's M4 Max (real Ubuntu 26.04 arm64 VM on libkrun, root inside, against the Mac's real
loopback services, Wi-Fi/Ethernet, direct link and Tailscale).

- **Hostile seal (`nothing-inside-reaches-the-stack`, `device-out-of-reach`):** `#430`'s `-sealed`,
  `-closed` and `-outbound-handoff` blocked **37 of 37** cases over TCP, UDP and macOS ICMP `ping`
  (loopback Postgres/T3 Code/AirPlay/SSH, Wi-Fi/Ethernet/direct-link/Tailscale, router, peer Linux
  host, `100.100.100.100`, `169.254.169.254` ping, gvproxy API, 1,031 unused gateway ports). Stock
  gvproxy and upstream `main` (`3711fba6`) failed all of them and let one guest `curl` open a
  LAN-reachable port on `0.0.0.0`. Note: under `-sealed` alone without `-closed`, `-dns-upstream`
  or hand-off, DNS on gateway port 53 still reaches the Mac's resolver, so Silo must bind DNS to
  its own boundary resolver or refuse it in closed mode. Also `host-networks` inspects interface
  masks, not tunnel routes (Tailscale `100.64.0.0/10` is covered by `private`; a VPN routing a
  public CIDR would need route inspection).
- **Short-frame fix requires rebasing `#430`:** `#430` pinned pre-`#781` commits (`197eea05` +
  `#750`), where 3 frames of 4 bytes from a guest kernel module killed the VM's network for good
  with nothing logged. Rebasing `#430`'s ten patches cleanly onto `main` `3711fba6` merged with
  `#750` survived every short frame.
- **Use libkrun datagram transport over a sized `socketpair`, never `unixstream`:**
  - On libkrun's `unixstream` transport, an empty frame from guest root panics libkrun's network
    thread (`unixstream/mod.rs:84`) and kills gvproxy.
  - On restart recovery (3 SIGKILL restarts of gvproxy), **only** `#425`'s `fd://` patch over a
    helper-owned datagram `socketpair` brought the VM's network back (3 of 3, instantly on restart).
    Connecting straight to gvproxy and `#425`'s no-patch re-connect both left libkrun's link dead
    (correcting the 25 November Linux-only note).
  - The helper must explicitly size both ends of the `socketpair` (65,550-byte send buffer and
    7 MiB receive buffer): libkrun leaves handed FDs at macOS's 2,048-byte default, which breaks
    every bulk transfer.
- **gVisor `TIME_WAIT` bug (mandatory fix):** Default 60 s `TIME_WAIT` dropped **18–23%** of a
  2,000-connection burst (1,643–2,331 of 10,000 across 5 rounds) and broke 4 ordinary HTTP runs
  when the guest reused an ephemeral source port after the server closed first. Setting `TIME_WAIT`
  to **1 s** hit 1,716 conn/s with **0 of 31,184** sequential failures and **0 of 10,000** burst
  failures (1.07 s wall time vs 10–15 s).
- **Throughput, latency and CPU profiling:**
  - `sample` profiling showed **76–78%** of gvproxy CPU is macOS syscalls (`sendto` with path
    lookup alone is 28% at MTU 1500) and only **3–5%** is gVisor TCP. `passt` has no macOS build.
  - Three small patches (connecting the vfkit socket once after `VFKT`, setting 8 MiB buffers on
    stream and hand-off Unix sockets to bypass macOS's 8 KB default, and 1 s `TIME_WAIT`) at MTU
    65520 reached **33.9 Gbit/s up / 16.5 down** (vs 27.5 / 12.0 unpatched) and **29.1 / 12.1
    Gbit/s** in `-outbound-handoff` mode (up from 6.7 / 5.4); at MTU 1500, connecting the socket
    doubled download speed (`2.05 -> 3.69 Gbit/s`) at half the CPU/GB. Kept-alive HTTP round trips
    added only 0.07–0.09 ms over native Mac loopback (0.11–0.13 ms vs 0.04 ms).
  - `#378`'s vsock `CONNECT` proxy reached 8.2 up / 6.9 down, 0.15 ms kept-alive, 2,190 conn/s.
- **128 concurrent dial cap:** Under `-sealed`, 200 stalled SYNs stalled new connections for >10 s
  (30 s timeout); one gvproxy per computer isolates that to the computer itself, and in hand-off
  mode the boundary enforces its own per-computer dial limit without stalling gvproxy.
- **Still to verify:** `VZFileHandleNetworkDeviceAttachment` large MTU and restart behavior on
  Apple's framework for macOS computers (Mac kit tests 36 and 42).

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-linux-vm-hostile-design-and-tla`,
`research/2026-12-01-vm-kernel-patches-exploit-audit`, `research/2026-12-01-vm-kernel-wave2-counter-audit`
and `research/2026-12-01-boundary-parsers-exploit-audit` (on their audit branches, not yet on
`main`). The build requirements are in `computers-linux-main-on-a-mac`'s audit notes.

- "a stack restart restores the computer's network" must also restore the mode: a gvproxy started
  again with its first arguments reopens a closed computer. Proposed: "gvproxy ends with its
  helper, and the helper starts it again with the mode the computer has now."
- The private-address rule is a list of addresses, and a VPN's networks are routes: a split-tunnel
  VPN's ranges were reachable. Proposed: "an open network leaves the Mac only through the interface
  of its default route, never through a tunnel's routes", and when the default route is a VPN, Silo
  says the network cannot be opened without going through it. Binding does not cover the Mac's own
  addresses and loopback, so the `private` and `host` deny lists stay.
- "only DNS on port 53 when enabled" reached the home router, mDNS and the VPN's resolver through
  the Mac's resolver. Proposed: "DNS when enabled is answered by Silo's resolver, which answers
  public names only", and `-sealed` does not start without it.
- What one computer may hold of the Mac's ports and sockets is not said; the UDP bound written so far
  is per computer, so 16 computers can take the Mac's 16,384 ports. Proposed: shares of one budget
  per Mac.
- The rule lives in gvproxy, and the boundary's own connections never pass gvproxy: in an open
  computer the boundary connected to the Mac's loopback on port 443. The same rule holds for every
  connection the boundary opens (the audit notes of `network-modes`).
