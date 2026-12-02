# A computer's network: open, limited or closed

## The choice

An agent's part, 22 November 2026. An agent in main installs a package. Its install script tries to
send your files to paste.rs and to open 192.168.1.10, the storage box on your home network.

The options:

- Build it (recommended). Main is limited to github.com and crates.io, so both attempts are denied,
  and you can close main's network in one step. Even an open computer never reaches your Mac, your
  local network or your VPN. It costs you a list of hosts to keep for work that needs the network.
  It also costs the work that needs a server on your Mac or a service behind your VPN, which does
  not run in a computer.
- Leave it out. A computer has the network your Mac has. It costs every other limit Silo sets at the
  edge of a computer, since secrets, the hosts in the record and the age of packages all need it.

Recommended: build it. Full access inside a computer is only acceptable when what leaves it is
decided outside it, and this is where that starts.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-boundary-secrets-links-tla-and-audit`,
`research/2026-12-01-boundary-parsers-exploit-audit`, `research/2026-12-01-boundary-wave3-hardening`,
`research/2026-12-01-linux-vm-hostile-design-and-tla`, `research/2026-12-01-cli-and-engine-hardening-audit`,
`research/2026-12-02-engine-dir-flock-and-linux-ci` and
`research/2026-12-01-plan-and-threat-model-audit`. The reports are on their audit branches, not yet
on `main`.

**The policy, checked with TLC.**

- Each computer has one numbered policy: its mode, its allowed hosts and its attached secrets. It
  is written to the computer's lease file before it is sent, applied only when it is newer, told to
  you only once the helper and gvproxy apply it, and read again by a helper or a gvproxy that
  starts. Today mode, host and secret changes go to the helper one by one, unnumbered, and the core
  ends a change on any "done" from the driver.
- A narrowing is in force from your call. The engine sends it again until the helper applies it,
  and stops the computer's network stack when it cannot. Today a driver failure leaves the computer
  wider than you asked.
- Applying a policy cuts every connection it no longer allows before the helper acknowledges it,
  and the boundary decides each request on the policy it applies now. Case: you revoke a host, the
  guest opens a connection to it before the helper applies the change, you are told it is revoked,
  and the next request on that connection reaches it (12 steps).

**Every connection Silo opens is held to the private-address rule.** The prototype resolved the
name a program gave and connected wherever it pointed, so an open computer reached the Mac's
loopback and the networks the Mac reaches, on port 443. The address is checked after the lookup,
for every connection Silo opens on a computer's behalf, by address or by name, on the `CONNECT` way
and for IPv6. `validHost` checks text only: it cannot see `127.0.0.1.nip.io`. Also refused in every
mode: `64:ff9b::/96`, `198.18.0.0/15`, `192.0.0.170` and 6to4 addresses. Traffic leaves only
through the default route's interface (`computers-linux-main-on-a-mac`'s audit notes).

**In an open computer, the fact is the address.** The boundary connects to the address the computer
asked for, which gvproxy already checked, and records the name as the program gave it. Otherwise
`curl --connect-to github.com:443:<own server>:443` is recorded as `github.com`, and no alert fires.

**For polarzero to rule** (each case is in the reports):

- UDP in an open computer: in hand-off mode UDP and ping are dropped, so no QUIC, NTP or WebRTC;
  without the hand-off, UDP leaves through gvproxy unrecorded.
- A limited computer is limited by the name in its ClientHello. An allowed host behind a shared CDN
  can serve another customer's site (domain fronting). The audits propose to keep refusing ECH, and
  to say that a host on a shared front opens the front.
- Names: `validHost` refuses `.local` but accepts `.home.arpa`, `.internal` and names of one label,
  which a search domain completes into a local name. `network.allow_host 1.2.3.4` is accepted,
  though a limited computer refuses bare addresses.
- Proxy tools such as Surge and ClashX answer every lookup on the Mac with an address in
  `198.18.0.0/15`. If Silo asks the Mac's resolver, those users lose the network; if it asks its
  own upstream, the user's proxy is bypassed (`name-lookups`).
