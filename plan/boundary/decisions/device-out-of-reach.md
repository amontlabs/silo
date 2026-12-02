# Can a computer reach your device

## The choice

An agent's part, 22 November 2026. You run a model server on your Mac, on port 11434, and you want
an agent in main to use it. Another day an agent in main scans 192.168.1.x and finds the admin page
of your router.

The options:

- Out of reach unless a rule names it (recommended). An open network never includes your Mac, your
  local network or your VPN, so the scan finds nothing. A rule you set can open one address and
  port, such as the model server. It costs you that one service, which a hostile agent in that
  computer can then attack like any host you allowed.
- Out of reach, always. No rule can open anything on your Mac or your local network. It costs you
  the model server or the database on your Mac, which must move into a computer or onto a public
  host before an agent can use it.

Recommended: out of reach unless a rule names it. You already set the rules for every other
destination, and a model server or a database on the Mac is a common setup.

## Notes

The record's section 10 says the check is a hostile test "on the real boundary".

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-cli-and-engine-hardening-audit`,
`research/2026-12-01-vm-kernel-patches-exploit-audit`,
`research/2026-12-01-vm-kernel-wave2-counter-audit` and
`research/2026-12-02-engine-dir-flock-and-linux-ci` (on their audit branches, not yet on `main`).
The answer holds only with three things built:

- **A check after the lookup.** `validHost` checks text: it cannot see a public name that points at
  a local address (`127.0.0.1.nip.io`). The guarantee rests on the check at lookup time, and
  "private" means every range IANA marks as not reachable from the internet, after a lookup too, and
  `198.18.0.0/15`, where proxies in fake-IP mode answer on a Mac.
- **The default route.** A VPN's networks are routes, not addresses: with a VPN routing
  198.51.100.0/24 through its interface, the sealed network stack dialled 198.51.100.7. Proposed:
  "An open network leaves the Mac only through the interface of its default route, never through a
  tunnel's routes"; when the default route itself is a VPN, Silo says the network cannot be opened
  without going through it. Binding does not cover the Mac's own addresses and loopback, so the deny
  list's private and host ranges stay with it.
- **Local names.** `nas.home.arpa` can be allowed as a host and given a secret today, though the
  stack refuses the private address it names. Proposed: refuse a name of one label, `home.arpa` and
  `internal`, as `local` is refused. What a host is, is polarzero's choice.
