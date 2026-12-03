# gvproxy

gvproxy is the network of a Linux computer on a Mac: one gvproxy per computer, holding the
computer's virtual network, its DNS server and the connections it opens on the Mac. Silo runs
[gvisor-tap-vsock](https://github.com/containers/gvisor-tap-vsock) with the patches here.

## Base

- `gvisor-tap-vsock` at `3711fba6d1383bfb3be5d600ae17ea9cd3ffd31b`,
- merged with the head of PR 750, `4f8f102b33d7d18cdb713deee3e415e462b65dd7` (an observer of the
  DNS server's upstream answers),
- then `patches/0001` to `0023` with `git am`, in order.

`./verify-patches.sh --test` does exactly that in a temporary clone, builds gvproxy for macOS and
Linux, and runs the tests of every package the series touches and of `egress/`. `--keep DIR`
leaves the patched tree in `DIR` for a build: `go build ./cmd/gvproxy`.

## The patches

| # | What |
|---|---|
| 0001 | `-ec2-metadata-access` reaches the virtual network |
| 0002 | No ping is forwarded to a link-local address |
| 0003 | `-no-gateway-api`: no HTTP API on the gateway's port 80 inside the network |
| 0004 | `-no-host-loopback`: no address of the network maps to the Mac's loopback |
| 0005 | `-dns-upstream`: names outside gvproxy's zones are asked of a resolver the embedder names, or of none |
| 0006 | No connection to the gateway's other ports |
| 0007 | `-outbound-deny`: addresses, CIDRs, `private`, `host`, `host-networks`, `all` |
| 0008 | An embedder may open the Mac side of TCP connections itself |
| 0009 | `-outbound-handoff`: every TCP connection goes to a unix socket after a PROXY v2 header; UDP and ICMP are dropped |
| 0010 | `-sealed` and `-closed`, the two shorthands Silo uses |
| 0011 | `-listen-vfkit fd://N`: the link is a datagram socket the parent hands over |
| 0012 | The link socket is connected to the VMM's address once known |
| 0013 | 8 MiB buffers on the stream and hand-off sockets |
| 0014 | `-tcp-time-wait`: the stack's TIME_WAIT |
| 0015 | Live UDP flows are bounded; `-sealed` refuses to start without `-dns-upstream` |
| 0016 | Pings in flight and DNS lookups are bounded |
| 0017 | `-sealed` and `-closed` leave only by the default route's interface, and send nothing when it is a tunnel |
| 0018 | `-max-udp-flows`, `-max-pings`, `-max-dns-lookups`, `-max-tcp-relays`: each bound is a flag |
| 0019 | Only a few hand-off connections at once get 8 MiB buffers |
| 0020 | NAT64, 6to4, `198.18.0.0/15` and `192.0.0.0/24` are refused in every mode; deny list gaps closed |
| 0021 | A dropped ping's packet goes back to the buffer pool |
| 0022 | `-sealed` drops IPv4 fragments and takes its link only as `fd://N` |
| 0023 | An `fd://N` link always has addresses: the switch no longer stops on a socketpair end with none |

0001 to 0014 are the series of `research/2026-11-30-vsock-soak-and-patches`, unchanged. 0015
to 0022 fix what `research/2026-12-01-vm-kernel-patches-exploit-audit` and
`research/2026-12-01-vm-kernel-wave2-counter-audit` found. 0023 fixes a startup panic seen when
running gvproxy on a real socketpair.

## What `-sealed` does

`-sealed` is `-no-gateway-api -no-host-loopback -outbound-deny private,host,host-networks`, plus:

- **Out by the default route only.** Every UDP, TCP and ping socket gvproxy opens on the Mac is
  bound to the interface of the Mac's default route (`IP_BOUND_IF`, `IPV6_BOUND_IF`), looked up
  when the socket is opened, so a route a VPN added, before or after, never carries the
  computer's traffic. When the default route is a tunnel (`utun`, `ipsec`, `ppp`, `gpd`, `tun`,
  `tap`, or any point-to-point interface: a full-tunnel VPN), nothing is sent. A ping the routing
  table would send by another interface is also refused before its socket is opened. Binding does
  not change what the Mac delivers to itself (`127.0.0.1`, its own addresses): the deny list
  covers those.
- **Silo's resolver only.** It refuses to start without `-dns-upstream`: a resolver the embedder
  names, or `none`. The Mac's resolver would send `.local` names to the local network, a VPN's
  domains to the VPN's resolver and PTR queries to the router.
- **No IPv4 fragments.** The stack reassembles fragments, and a SYN cut after 8 bytes of its TCP
  header is dialled while a reader of single frames sees no connection. Every IPv4 fragment is
  dropped before the stack. At the MTU Silo sets (65,520) a computer needs none.
- **Link from a descriptor only.** `-listen-vfkit unixgram://PATH` is refused: gvproxy would take
  the first process to send to the path as the computer's link.

`-closed` is `-sealed` with `-outbound-deny all` and `-dns-upstream none`.

In every mode, these are refused before and after NAT: `64:ff9b::/96` and `64:ff9b:1::/48`
(NAT64), `2002::/16` (6to4), `198.18.0.0/15` (proxy apps' fake-IP answers, benchmark networks),
`192.0.0.0/24` (NAT64 discovery at `192.0.0.170` and `.171`, other special uses).

Connection facts belong where packets are whole: the hand-off receives every TCP connection
after reassembly, with the computer's source address and port.

## What one computer holds on the Mac

Every computer on a Mac shares its 16,384 ephemeral ports and its socket memory. One gvproxy
serves one computer, so each bound is that computer's share, which the helper sets:

| Flag | Default | Bounds | Past it |
|---|---|---|---|
| `-max-udp-flows` | 1,024 | UDP flows holding a host socket (and an ephemeral port), each until 90 s idle | the datagram is dropped |
| `-max-pings` | 64 | pings waiting for a reply, each up to 5 s | the ping is dropped |
| `-max-dns-lookups` | 128 | DNS queries waiting on the upstream | answered SERVFAIL |
| `-max-tcp-relays` | 1,024 | TCP connections relayed or handed off | the connection is reset |
| `-handoff-large-buffers` | 4 | hand-off connections with 8 MiB socket buffers (the rest get 64 KiB) | 64 KiB buffers |

With the defaults, one computer's hand-off holds at most 4 × 16 MiB + 1,020 × 128 KiB of socket
buffers. The defaults are a single computer's; with several, the helper divides one budget per
Mac among them. The hand-off listener sizes its own end of each connection.

## `egress/`

The route lookup and socket binding of `-sealed` as a standalone Go package: the series'
`pkg/outbound/egress_darwin.go` and `egress_other.go` under the package name `egress`
(`verify-patches.sh` checks they match). Silo's boundary, which dials the handed-off TCP
connections, binds its sockets with the same `BindToDefault`.

```
cd egress && go test ./...
```

The tests read the routing table and connect UDP sockets, which picks a route and a source
address and sends nothing. Two of them need a split-tunnel VPN on the Mac and skip without one;
one needs the default route to be a tunnel and skips otherwise.
