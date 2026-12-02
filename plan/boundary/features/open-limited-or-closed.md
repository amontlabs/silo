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
`research/2026-12-01-plan-and-threat-model-audit`.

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

## Protocol model

An agent's part, 2 December 2026, on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with
`tools/tla/tlc -workers 4` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25.0.1 from Homebrew), deadlock
checking on, no `-deadlock`, `-simulate`, `-dfid` or `--allow-dead-actions` on the final run. Other
agents' TLC runs shared the cores (load 20 to 40). The spec is Wave 2D's `SiloBoundary`
(`research/2026-12-01-boundary-secrets-links-tla-and-audit/`) with three things added: the narrowing
deadline, the gvproxy restart from the lease, and a positive forwarding property. No `.tla` or
`.cfg` file is in the repository.

What was added to Wave 2D's spec:

- **`GvKill`.** A narrowing is in the lease and not yet acknowledged, and its deadline passes: the
  engine kills gvproxy, never the helper (Wave 2H's A1). Every connection goes with gvproxy's TCP
  state. A deadline passes only when the helper is slow, so `GvKill` draws from the fault budget.
- **Rule `GvLease` (the counter-audit's LA-net).** A helper that starts gvproxy again starts it with
  the newer of the epoch it applies and its lease file's.
- **Invariant `KillHolds`.** Once a deadline killed gvproxy for lease epoch k, gvproxy never runs a
  mode more open than every policy from k on.
- **Progress witness `ForwardsIfNoFault` (PA1).** With no fault so far and no change asked since, a
  request on a connection that every policy from the helper's epoch to the wanted one allows is
  forwarded. A history variable `fwd` records which connection's last request was forwarded;
  `GSend` clears it. The boundary's forward is weakly fair.
- **The guest closes a connection only with no request waiting.** Bytes written before a FIN are
  still read and decided by the boundary. Without this, a guest that closes after writing would
  make the witness fail on the real protocol.
- **Named actions.** The eight `\E` over a message set are named actions (`ERecvAck`, `ERecvLink`,
  `LoseToE`, `HRecv`, `HRecvDup`, `LoseToH`, `GvRecv`, `HGvConfirm`), so TLC's coverage names each
  one. The configuration lists the 29 actions on `\* ACTIONS:` lines.

- **The final run.** One computer, hosts `h1` and `h2`, one kept-alive connection, two changes, one
  fault (engine, helper or gvproxy crash, a narrowing deadline, a message lost or repeated, a
  Keychain refusal), eleven invariants and four temporal properties (`Converges`, `VaultRefills`,
  `SwapsResume`, `ForwardsIfNoFault`) under weak fairness: 70,597,729 states generated, 8,832,680
  distinct, graph depth 35, no error, in 1 h 33 min.
- **Zero dead actions.** Each of the 29 actions besides `Init` fired; `GvKill` 272,150 times (14,348 new states). `ELoadKc` and `ERecvLink` fire only into states already found, as in Wave 2D.
- **Planted faults, each caught** (`MaxChanges = 1`, otherwise the final run's bounds):
  - Safety, `PerRequest` and `Teardown` off: `NoPostRevocationTraffic` in 12 states. You revoke
    `h2`; gvproxy crashes and starts again; the guest opens a connection to `h2` and writes a
    request while the helper still applies the old epoch; the helper applies the revocation without
    cutting it, acknowledges, and you are told; the boundary forwards the request to `h2` by the
    connection's old policy. With `ConnsCut` checked too, TLC stops first at `ConnsCut`, 6 states.
  - Progress, a boundary that refuses every request while no fault has happened:
    `ForwardsIfNoFault` in 16 states, then a loop. The guest opens a connection to `h1`, every
    policy allows it, its request is refused and the connection cut, and so on for ever.
  - `GvLease` off: `KillHolds` in 5 states. You close the computer; the lease holds it; the
    deadline kills gvproxy; the helper, still at epoch 1, starts gvproxy again `limited`.

**Counterexamples found while designing, and what changed.** One, of the spec: the first
`GvKill` guard read the narrowing the wrong way round (the lease's policy wider than the one you
were told of). The dead-action gate reported `GvKill` fired 0 times; with the comparison turned,
it fires. No protocol rule had to change: Wave 2D's rules with `GvLease` pass.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `TypeOK` | safety | `core/invariants.zig` `checkState`: a computer's `policy_epoch` and `acked_epoch` classed; run by `zig build sim` |
| `ToldIsLeased` | safety | `zig build loop-sim` (`sim/loop_sim.zig`): a crash between a policy change's slot and the lease write, then no `operation_finished` names an epoch the lease does not hold |
| `NoPostRevocationTraffic` | safety | `zig build helper-sim` (new): law `no_request_after_a_narrowing_is_told` in `sim/laws.zig`, over a world of a helper, its connections and gvproxy in `sim/world.zig`, searched by `sim/explore.zig`; Mac kit tests N1 and N2 |
| `NoModeRegressionOnRestart`, `HelperNotBehind` | safety | `zig build helper-sim`: Track 4's law `applied_mode_never_goes_back`, widened to hosts, attachments and gvproxy restarts; `zig build sim`: `core/invariants.zig` `acked_epoch <= policy_epoch` |
| `ConnsCut` | safety | `zig build helper-sim`: law `no_connection_outlives_its_policy`; a unit test of the helper's policy apply |
| `GvBeliefSound` | safety | Unit test of the helper's gvproxy client: a confirmation carries its epoch, one from a gvproxy that ended is dropped with its socket |
| `KillHolds` | safety | `zig build helper-sim`: law `gvproxy_restarts_no_wider_than_the_lease`, with a narrowing deadline and a slow helper among the world's actions; a unit test of the helper's gvproxy start reading the lease |
| `NoUnauthorizedSecretSwap`, `ValueWiped`, `SecretNeverRecorded` | safety | See `secrets-held-outside` |
| `Converges` | liveness | `zig build helper-sim`: law `policy_converges`, with its number (`liveness-has-a-number`), checked on `settle` in `sim/world.zig` |
| `ForwardsIfNoFault` | liveness | `zig build helper-sim`: law `an_allowed_request_is_forwarded`, checked on `settle`; planted fault: a boundary that refuses while no fault has happened |
| `ECrash`, `ERestart` | fault | `zig build loop-sim`: a crash at every call the runtime makes, the lease write among them |
| `HCrash`, `HRestart`, `GvCrash`, `GvRestart` | fault | `zig build helper-sim`: actions of `sim/actions.zig` in the helper world, with Track 4's lock and lease |
| `GvKill` | fault | `zig build helper-sim`: the engine's narrowing deadline as an action of `sim/actions.zig`; it kills gvproxy only, and the world checks that no helper is killed while its machine is wanted |
| `LoseToH`, `LoseToE`, `HRecvDup`, reordering | fault | `zig build helper-sim`: the transport between the world's engine and helper in `sim/world.zig`, driven by `sim/actions.zig` |
| `UChange`, `UDelete`, `UReenter` | input | `sim/gen.zig`'s random calls and `sim/explore.zig`'s bounded search, under `zig build sim` |
