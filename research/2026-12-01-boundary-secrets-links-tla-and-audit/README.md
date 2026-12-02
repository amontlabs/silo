# Network modes, secrets across restarts and the sign-in callback, before the build: the protocol checked with TLC, and the engine read against it

An agent's work, 1 December 2026, for polarzero. Three MVP features meet at the computer's
boundary: `open-limited-or-closed`, `secrets-held-outside` and `sign-in-from-a-computer`. Each one
is a protocol between processes that crash on their own: the engine, the computer's helper (which
holds the boundary and the real values of the computer's secrets, `which-process-holds-the-boundary`),
gvproxy, the guest with root, your browser and any other program of your Mac. `guides/engineering.md`
asks for a TLA+ trial before the first build worker starts on such a protocol. This report holds
that trial, then reads the built engine (`engine/src/core/`, `engine/src/loop/`) against it.

It builds on three reports and does not repeat them:
`research/2026-12-01-linux-vm-hostile-design-and-tla/` (branch `research/linux-vm-hostile-audit`,
"Track 4"), which checked the engine–helper lease, the helper lock and gvproxy's restart; this
model takes those as given and does not model a virtual machine starting or stopping.
`research/2026-12-01-plan-and-threat-model-audit/` (branch `audit/plan-threat-model`), whose #1
("you" is any program of your Mac user) and #6 (a link is a way out of a closed computer) stand.
`research/2026-11-30-boundary-tls-parsers-secrets/`, which reads the boundary's bytes; nothing here
parses HTTP or TLS.

It changes no verdict and writes nothing in `plan/` or `engine/`.

## 1. Verdict

The three features can be built on the engine as it stands only once seven things are in the
first build worker's brief. Section 4 holds TLC's counterexample for each requirement behind P1,
P2, P4 and P5 switched off. P3, P6 and P7 are read from the code against the model, which has one
computer and no failed driver answer. P1, P3, P5 and P7 are in the built core and loop today; P2,
P4 and P6 are about what the core will ask of a helper that does not exist yet.

| # | What must change before the build | Where | Severity |
|---|---|---|---|
| P1 | After an engine restart the vault is empty, and a URL a computer asks to open goes into the state, the log, the events and the record with any secret's value in it. A test asserts this behaviour. Fix: keep each value in the macOS Keychain and read it back when the engine starts; until every secret of the state has its value back, write no text that came from a computer | `engine/src/loop/secret_vault.zig:1-7`, `loop/runtime.zig:104`, `loop/inputs.zig:250`, `sim/loop_sim.zig:20-23`, `1852-1878` | Critical |
| P2 | Network and secret changes go to the helper as separate changes with no number (`update_network_mode`, `allow_host`, `revoke_host`, `attach_secret`, `detach_secret`), and the core ends a change on any "done" from the driver. Fix: one numbered policy per computer (its epoch), written to the computer's lease file before it is sent, applied only when newer, told to you only once the helper and gvproxy apply it, and read again by a helper or a gvproxy that starts | `engine/src/core/effects.zig:40-47`, `core/core.zig:815-835`, `926-987`, `protocol/api.zig:402-415` | High |
| P3 | A narrowing that fails leaves the computer wider than you asked: on a driver failure, `finish` keeps the old mode, the revoked host and the detached secret, and your call fails. Fix: a narrowing is wanted from your call on; the engine sends it again until the helper applies it, and stops the computer's network stack when it cannot | `engine/src/core/core.zig:926-987` | High |
| P4 | Connections opened before a narrowing: `network-modes` says closing cuts them, and nothing in the protocol does. Fix: the boundary decides each request on the policy it applies now, and applying a policy cuts every connection it no longer allows before the helper acknowledges it (planted fault 1) | the helper; the boundary prototype in `research/2026-11-30-boundary-tls-parsers-secrets/` | High |
| P5 | The one-shot callback port has no time limit, so a sign-in you abandon keeps a port of your Mac for ever. A stop leaves the computer's pending link and its port. The browser may be sent to the port before Silo holds it. "Then closes" frees the port to any program while the browser may still retry with the same code. A favicon or a prefetch can take the one forward, and an open sent again after a close binds the port again | `engine/src/core/core.zig:82-90`, `413-430`, `735-758`, `843-851`, `914-917`; `core/effects.zig:50`; `mvp-api-v2` | High |
| P6 | `secrets.delete` is one effect for the whole engine, ended by one driver answer. Fix: it ends only once every helper that held the value applied a policy without it | `engine/src/core/state.zig:125`, `143`; `core/effects.zig:45` | Medium |
| P7 | A link's `callback_port` is what the computer says, not read from the link's `redirect_uri`, and any port above 0 passes. A flood of links fills the driver's one queue of 64 observations, so a `port_finished` can be refused and its port row stays open; and the table of 64 links drops another computer's pending link | `engine/src/core/input.zig:59-63`, `222-228`, `322-334`; `drivers/driver.zig:72`; `core/core.zig:1025-1031` | Medium |

The two planted faults the brief asks for, each caught by TLC (section 4):

- **Planted fault 1, connections kept alive across a revocation.** With `PerRequest` and `Teardown`
  off, TLC prints a 12-step trace ending in `NoPostRevocationTraffic`: you revoke `h2`, the guest
  opens a connection to `h2` before the helper applies the change, you are told `h2` is revoked,
  and the guest's next request on that connection reaches `h2`.
- **Planted fault 2, a vault held only in memory.** With `Keychain` and `VaultGate` off (the built
  engine), TLC prints an 8-step trace ending in `SecretNeverRecorded`: the engine restarts, the
  guest asks to open a URL holding the secret's value, and the engine writes it.
- **And the one-shot port taken twice.** With `AtomicTake` off, TLC prints a 10-step trace ending in
  `OneShotMeansAtMostOne`: the browser's callback and its retry both pass the check before either
  marks the port, and both reach the computer.

## 2. The protocol models

Two models, checked separately, because they share no state: the policy and the secret
(`SiloBoundary`), and the sign-in link with its callback port (`SiloSignIn`). Both are printed
whole in section 3.

A **requirement** below is one rule of the protocol, given a name so it can be switched off. Each
model takes a constant `Rules`, the set of requirements in force; one left out is the fault it
prevents. The final runs have every required one on.

### 2.1 `SiloBoundary`: one computer's policy and one secret

**What it holds.** Every piece of state a crash or a delay can make stale is a variable of its own:

- **The engine, on disk.** Every policy you asked for, in order (`pols`; a policy is the mode, the
  allowed hosts and whether secret S is attached; its place in the list is its *epoch*); the epoch
  you were last told is in force (`told`); the epoch in the computer's lease file, which a starting
  helper reads (`lease`); whether S exists; whether the Keychain holds S's value (`kc`).
- **The engine, in memory** (gone after a crash): the vault's copy of S's value (`eVault`), and
  that the helper said it lacks it (`eNeed`).
- **The helper, in memory:** the epoch it applies (`he`), S's value (`hVal`), and the epoch gvproxy
  last confirmed to it (`hGv`).
- **gvproxy:** the mode it enforces on what the boundary does not see (UDP, the gateway's DNS, new
  connections in closed mode) and its epoch.
- **Messages, as sets:** any can be lost, arrive twice or overtake another. Engine to helper (an
  epoch, with S's value when the engine sends it); helper to engine (an acknowledgment of an epoch,
  saying whether the helper holds the value, or a link the guest asked to open, saying whether its
  URL still holds S's value); helper to gvproxy and back.
- **The guest:** one kept-alive connection to a host, requests written on it and not yet forwarded,
  and a link whose URL holds S's real value (known inside from before S was entered, or sent back
  by a host in a form the boundary does not search for).
- **History variables**, read only by the properties: what some step broke (`bad`), and whether a
  Keychain failure lost the value (`kcLost`).

Hosts are `h1` and `h2`; S may be sent to `h1` only. The computer starts limited to both hosts with
S attached. You make up to two changes: a mode, a host revoked or allowed, S detached, attached or
deleted. Faults draw from one budget: the engine crashes (and starts again), the helper crashes
(and takes gvproxy and every connection with it, Track 4's `Lifeline`), gvproxy crashes alone, a
message is lost either way, a message is delivered and stays in flight, the Keychain refuses a read.

**What it leaves out.** The virtual machine starting and stopping, the helper's lock, generations
and launchd job (Track 4 checked them); more than one computer; DNS; the bytes of a request.

**Requirements:**

| Name | What it says |
|---|---|
| `PerRequest` | The boundary decides each request (each chunk, on a connection it does not read) on the policy it applies now, not on the one the connection was opened under |
| `Teardown` | Applying a policy cuts every connection the policy no longer allows, before the helper acknowledges it |
| `SeqGuard` | The helper and gvproxy apply only an epoch newer than their own |
| `LeaseFirst` | The engine writes an epoch to the lease file before it sends it |
| `LeaseRead` | A helper that starts applies the lease's epoch, not the computer's first policy |
| `GvCurrent` | The helper starts gvproxy again with the mode it applies now |
| `AckAfterGv` | The helper acknowledges an epoch only once gvproxy confirmed it |
| `AckProof` | The engine tells you a change is in force only on the helper's acknowledgment of its epoch |
| `Keychain` | S's value is kept in the Keychain and read back when the engine starts |
| `VaultGate` | While a secret of the state has no value in the vault, the engine writes no text that came from a computer |
| `HelperRedact` (not required) | The helper takes the values it holds out of a link's URL before the engine sees it |

**Properties:**

| Name | Kind | What it says |
|---|---|---|
| `NoPostRevocationTraffic` | safety | Once you are told a revocation, a mode or a detach is in force, no request, on a new connection or one kept alive, reaches a host it forbids (unless a later change you asked for allows it) |
| `NoUnauthorizedSecretSwap` | safety | S's value goes only to a host in S's hosts, that a policy at or after the one you were told of allows, and that attaches S |
| `ValueWiped` | safety | Once you are told S is detached or deleted, and no later attach is asked, the helper holds no value of S |
| `SecretNeverRecorded` | safety | No real value of S is written to the record, after any restart |
| `NoModeRegressionOnRestart` | safety | The helper never applies a policy that allows a host, or S, that every policy at or after the one you were told of forbids; gvproxy's mode is never more open than every such policy's |
| `HelperNotBehind` | safety | Stronger: the helper never applies an epoch older than the one you were told of |
| `ToldIsLeased` | safety | You are told only an epoch the lease file already holds |
| `ConnsCut` | safety | The helper never keeps a connection its policy forbids (`network-modes`: "Closing cuts the connections already open") |
| `GvBeliefSound` | safety | What the helper believes gvproxy applies is never ahead of gvproxy |
| `Converges` | liveness | Every change, revocations, detach and delete included, reaches the helper and gvproxy and is told to you, and the helper holds S's value whenever the engine does |
| `SwapsResume` | liveness | An attached S is swapped again after any restart of the engine or the helper, with no new entry by you, unless the Keychain lost it |
| `VaultRefills` | liveness | After a restart the vault holds S's value again, unless the Keychain refused it |

### 2.2 `SiloSignIn`: link L and its one-shot callback port P

**What it holds.** A program in the computer's first run asked to open link L, whose `redirect_uri`
names port P on loopback. The variables:

- **The engine, on disk:** the computer's state (running, stopping, stopped, dropped) and its run
  (each start is the next run); L's row (pending, approved, denied, expired, gone) and the run it
  was approved in; the row of L's port (none, opening, open, spent, closing).
- **The engine, in memory:** nothing that matters but its messages, lost on a crash.
- **The helper of the current run**, and its listener on P: bound, spent (it took its one
  request), whether it ever bound this port, whether it told the engine, and the requests it is
  forwarding.
- **Messages, as sets**, engine to helper (open, close, stop, each naming a run) and helper to
  engine (opened, failed, `port_finished`, closed). The engine's socket to a helper exists only
  while that helper runs.
- **Your browser:** whether the provider's page is open in it, the callback with the code, and a
  second request to P, which is either a retry or prefetch of the callback (and so holds the code)
  or a favicon.
- **Any other program of your Mac** that binds P while P is free (`squat`), and **time**: one tick
  after which L's and the port's time limits have passed.

Faults: the engine crashes and restarts, a message is lost either way (an observation lost
stands for the driver's queue of 64 being full of a flood of links).

**What it leaves out.** Who approves (any program of your user can, the threat audit's #1); the
provider; PKCE; more than one link and one computer; the clock's granularity.

**Requirements:**

| Name | What it says |
|---|---|
| `BindFirst` | The link opens in your browser only once the helper holds P, and only while the computer runs |
| `StopCloses` | A helper told to stop frees P first and opens nothing more; when the stop ends, the engine resolves the computer's pending link and removes its one-shot ports |
| `FinBare` | `port_finished` names the port and nothing of the request |
| `PortTTL` | A one-shot port has a time limit; at the limit the engine closes it and the helper frees P |
| `BindOnce` | A helper binds a port at most once in its life |
| `Linger` | Once spent, the port stays Silo's, answering every request without forwarding it, until its time limit |
| `Match` | Only a request to the `redirect_uri` path carrying L's `state` can take the port; any other gets 404 and takes nothing |
| `AtomicTake` | The listener takes the port in the same step as it accepts the request |
| `ApproveRunning` (not required) | A link is approved only while its computer runs |
| `RunFence` (not required) | Every open and close names the run it was approved in, and a helper of another run refuses it |

**Properties:**

| Name | Kind | What it says |
|---|---|---|
| `OneShotMeansAtMostOne` | safety | At most one request is forwarded into the computer, and only into the run that asked, before that run is told to stop |
| `OneShotTakesTheCallback` | safety | The one forward is spent on L's callback (or a copy of it), never on a favicon or a probe |
| `NoStaleListener` | safety | Silo holds P only in a helper of the run that asked |
| `NoListenerAfterStop` | safety | P is never Silo's once the computer is stopped or dropped |
| `CodeOnlyToGuest` | safety | While the run that asked is up and not stopping, and the time limit has not passed, the code reaches no program of your Mac but the listener |
| `NoCodeInRecord` | safety | No byte of the callback's query enters the record |
| `LinkResolves` | liveness | L is resolved |
| `PortsEnd` | liveness | Every one-shot port ends, in the engine and on your Mac, whether or not a callback ever comes |

The brief's `OneShotMeansAtMostOne` asked four things of the port at once. Here it is cut in four,
so that TLC names the one that broke: `OneShotMeansAtMostOne` (at most one forward, into the run
that asked), `NoCodeInRecord`, `NoListenerAfterStop` and `PortsEnd`.

### 2.3 Results

| Run | Model and bounds | Result | Distinct states | Generated | Depth | Time |
|---|---|---|---|---|---|---|
| Final | `SiloBoundary`: 1 connection, 2 changes, 1 fault; 10 invariants, 3 temporal properties | No error, zero dead actions | 3,491,892 | 29,649,305 | 34 | 16 min 20 s |
| Wider safety | `SiloBoundary`: 2 connections, 2 changes, 1 fault; 10 invariants | No error, zero dead actions | 30,783,668 | 325,514,377 | 36 | 28 min 20 s |
| Two faults | `SiloBoundary`: 1 connection, 2 changes, 2 faults; 10 invariants | No error, zero dead actions | 16,482,020 | 167,321,085 | 40 | 19 min 47 s |
| Final | `SiloSignIn`: 2 runs, 1 fault; 7 invariants, 2 temporal properties | No error, zero dead actions | 140,823 | 900,805 | 29 | 22 s |
| Wider | `SiloSignIn`: 3 runs, 2 faults; the same properties | No error, zero dead actions | 304,354 | 2,004,767 | 34 | 1 min 31 s |

Every run used `tools/tla/tlc` with deadlock checking on and without `--allow-dead-actions`; the
tool's gate read TLC's `-coverage 1` report and found every action fired. `SiloBoundary` has 28
actions besides `Init` (the existential sub-actions of `Next` counted apart); `SiloSignIn` has 30.
`Rest`, which lets a settled run of `SiloSignIn` stay where it is so that the deadlock check holds
for every other state, fired only into states already found.

The next three sections are written to be pasted as they are into the notes of the three entries.

## Protocol model (`open-limited-or-closed`)

An agent's part, 1 December 2026, on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with
`tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25 from Homebrew). The spec and its
configuration are in `research/2026-12-01-boundary-secrets-links-tla-and-audit/README.md`
(`SiloBoundary`). No `.tla` or `.cfg` file is in the repository. It takes the helper lease, lock
and gvproxy lifeline of `computers-linux-main-on-a-mac`'s protocol model as given.

- **The final run.** One computer, hosts `h1` and `h2`, one kept-alive connection, two changes you
  make, one fault (engine, helper or gvproxy crash, a message lost or repeated, a Keychain refusal),
  deadlock checking on, ten invariants and three temporal properties under weak fairness:
  29,649,305 states generated, 3,491,892 distinct, graph depth 34,
  no error, in 16 min 20 s.
- **Zero dead actions.** Each of the 28 actions besides `Init` fired.
- **Two wider safety runs**, the ten invariants, deadlock checking and the dead-action gate on, no
  temporal property. With two kept-alive connections: 325,514,377 generated,
  30,783,668 distinct, depth 36, no error. With two faults in one run:
  167,321,085 generated, 16,482,020 distinct, depth 40, no error.
- **The planted fault.** `PerRequest` and `Teardown` off: the boundary forwards a request on a
  connection by the policy it was opened under, and applying a policy cuts nothing. TLC printed a
  12-step trace ending in `NoPostRevocationTraffic`: you revoke `h2`; the guest opens a connection
  to `h2` that the helper, still at the old epoch, allows; the helper applies the new epoch and
  gvproxy confirms it; you are told `h2` is revoked; the guest writes a request on its connection
  and the boundary forwards it to `h2`.

**Counterexamples found while designing, and what changed.** The model's design started from Track
4's rules (`SeqGuard`, `ModeProof`, `GvCurrent`, `Lifeline`), so its first full run passed; the
counterexamples TLC printed were of each requirement switched off (the table below). Two were of
the spec itself: `HelperNotBehind` (the helper never applies an epoch older than what you were
told) first stood for "no regression", and TLC's traces for `LeaseRead` and `AckProof` broke it on
a helper *stricter* than what you were told. The property was split: `NoModeRegressionOnRestart`
now reads a policy as weaker only when it allows a host or a secret every newer policy forbids, and
`HelperNotBehind` stays as the stronger rule the protocol also keeps. `told <= lease` was moved out
of the type invariant into `ToldIsLeased`, so that switching `LeaseFirst` off names it.

**Each requirement switched off on its own** (one fault, one connection, safety only, with
`--allow-dead-actions` because a requirement switched off leaves some actions with nothing to do):

Two sets of invariants were used. "The brief's five" are `NoPostRevocationTraffic`,
`NoUnauthorizedSecretSwap`, `ValueWiped`, `SecretNeverRecorded` and `NoModeRegressionOnRestart`;
"structural" adds `ToldIsLeased`, `HelperNotBehind`, `ConnsCut` and `GvBeliefSound`, which name the
mechanism that broke rather than its effect.

| Requirement off | What TLC printed | The case |
|---|---|---|
| `PerRequest` and `Teardown` (the planted fault) | `NoPostRevocationTraffic`, 12 steps | You revoke `h2`; the guest opens a connection to `h2` while the helper still applies the old epoch; the change is applied, confirmed and told; the guest's next request on that connection reaches `h2` |
| `PerRequest` | No error on the brief's five (3,491,892 distinct states) | `Teardown` cuts the connection, so no request is left to decide on an old policy |
| `Teardown` | No error on the brief's five (4,685,204 distinct states); `ConnsCut`, 6 steps | You revoke `h2` while the guest keeps a connection to it. Each request on it is refused (`PerRequest`), but the connection is not cut, against `network-modes` |
| `SeqGuard` | `ValueWiped`, 11 steps; `GvBeliefSound`, 10 steps | You open the computer, then detach S. The helper crashes; the engine's message for the first change, with S's value, waits for the next helper. The next helper starts from the lease (S detached), and you are told S is detached. Then the old message arrives, and the helper takes S's value back |
| `LeaseFirst` | `NoModeRegressionOnRestart`, 10 steps; `ToldIsLeased`, 9 steps | You revoke `h1`; the engine sends the change before writing it to the lease; it is applied, confirmed and told; the helper crashes and starts from the lease, which still allows `h1` |
| `LeaseRead` | `NoModeRegressionOnRestart`, 11 steps | You revoke `h2`; it is applied and told; the helper crashes and starts from the computer's first policy, which allows `h2` |
| `GvCurrent` | `NoModeRegressionOnRestart`, 11 steps | You close the computer; it is applied, confirmed and told; gvproxy crashes, and the helper starts it again with the computer's first mode, limited |
| `AckAfterGv` | `NoModeRegressionOnRestart`, 7 steps | You close the computer; the helper acknowledges it before gvproxy applies it; you are told it is closed while gvproxy still lets UDP out |
| `AckProof` | `NoModeRegressionOnRestart`, 4 steps | You revoke `h1`; the engine tells you once it has sent the change; the helper still allows `h1` |

**Mapping to the Zig checks.** None of the helper-side rules has a Zig check yet: the engine has no
helper and no boundary. Each row says where it goes.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `TypeOK` | safety | `core/invariants.zig` `checkState`: a computer's `policy_epoch` and `acked_epoch` are classed, and the build fails until they are |
| `ToldIsLeased` | safety | `sim/loop_sim.zig`: a crash between the slot of a policy change and the lease write, then the check that no `operation_finished` names an epoch the lease does not hold |
| `NoPostRevocationTraffic` | safety | New law `no_request_after_a_narrowing_is_told` in `sim/laws.zig`, read in a world of a helper, its connections and gvproxy added to `sim/world.zig`, searched by `sim/explore.zig`; Mac kit tests N1 and N2 |
| `NoModeRegressionOnRestart`, `HelperNotBehind` | safety | Track 4's law `applied_mode_never_goes_back` in `sim/laws.zig`, widened to hosts and attachments and to gvproxy restarts; `core/invariants.zig`: `acked_epoch <= policy_epoch` |
| `ConnsCut` | safety | New law `no_connection_outlives_its_policy` in `sim/laws.zig` over the world's connections; a unit test of the helper's policy apply |
| `GvBeliefSound` | safety | A unit test of the helper's gvproxy client: a confirmation carries its epoch, and one from a gvproxy that ended is dropped with its socket |
| `Converges` | liveness | New liveness law `policy_converges`, with its number (`liveness-has-a-number`), in `sim/laws.zig`, checked on `settle` in `sim/world.zig` |
| `ECrash`, `ERestart` | fault | `sim/loop_sim.zig`, as today: a crash at every call the runtime makes, the lease file among them |
| `HCrash`, `HRestart`, `GvCrash`, `GvRestart` | fault | Actions of `sim/actions.zig` in the helper world (with Track 4's lock and lease) |
| `LoseToH`, `LoseToE`, `HRecvDup`, reordering | fault | The transport between the world's engine and helper in `sim/world.zig`, driven by `sim/actions.zig` |
| `UChange` | input | `sim/gen.zig`'s random calls and `sim/explore.zig`'s bounded search, as today |

## Protocol model (`secrets-held-outside`)

An agent's part, 1 December 2026, on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with
`tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25 from Homebrew). The spec and its
configuration are in `research/2026-12-01-boundary-secrets-links-tla-and-audit/README.md`
(`SiloBoundary`, the same model as `open-limited-or-closed`'s). No `.tla` or `.cfg` file is in the
repository.

- **The final run.** The run of `open-limited-or-closed`'s section: 29,649,305 states
  generated, 3,491,892 distinct, depth 34, no error, zero dead actions,
  with `NoUnauthorizedSecretSwap`, `ValueWiped` and `SecretNeverRecorded` among its invariants and
  `SwapsResume` and `VaultRefills` among its temporal properties.
- **The planted fault.** `Keychain` and `VaultGate` off, which is the engine as built: TLC printed
  an 8-step trace ending in `SecretNeverRecorded`. You make two changes; the engine crashes and
  starts again with an empty vault; the guest asks to open a URL that holds S's value; the helper
  passes it on; the engine writes the URL into the state, its log and the record.

**Counterexamples found while designing.** None of the protocol: the secret's half was designed
from the built engine's own test (`sim/loop_sim.zig:1852`, "after a restart the vault is empty: a
URL with a value it was given before goes in as it came"), which is the planted fault. One of the
liveness properties: `SwapsResume` was added once `Converges` turned out unable to tell a vault held
in memory from one in the Keychain (both converge once you type the value again).

**Each requirement switched off on its own:**

| Requirement off | What TLC printed | The case |
|---|---|---|
| `Keychain` and `VaultGate` (the planted fault, the engine as built) | `SecretNeverRecorded`, 8 steps | You make two changes; the engine crashes and starts again with an empty vault; the guest asks to open a URL holding S's value; the engine writes it |
| `VaultGate` | `SecretNeverRecorded`, 6 steps | With the Keychain on: the engine restarts and, before it has read S's value back, takes the guest's link and writes it |
| `VaultGate`, with `HelperRedact` on | `SecretNeverRecorded`, 11 steps | The helper takes out only the values it holds; once S is detached it holds none, and the engine, just restarted, writes the URL |
| `Keychain` | No error on the brief's five (3,132,108 distinct states). With two faults and `SwapsResume`: a trace of 18 states, then a loop | The helper and the engine both crash. The helper starts with no value and asks for it; the engine has none to give; S stays attached and is never swapped again without you, and `VaultGate` drops every link the guest asks for meanwhile. With the Keychain, the same bounds pass (230,360 distinct states) |
| `SeqGuard` | `ValueWiped`, 11 steps | As in `open-limited-or-closed`'s table: a stale message gives the helper S's value back after you were told S is detached |
| `AckProof` | `NoModeRegressionOnRestart`, 4 steps | As there: you would be told S is detached before the helper wiped it |
| `HelperRedact` | The final run is without it. A run with it on, on an earlier revision of the spec (before `SwapsResume`, `ToldIsLeased` and the split of `NoModeRegressionOnRestart`), passed too: 5,955,452 distinct states, with liveness | Not needed by any property here: `VaultGate` already keeps the value out. It would make the engine drop fewer links while its vault is incomplete |

**Mapping to the Zig checks.**

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `SecretNeverRecorded` | safety | `sim/loop_sim.zig`'s property `secret_never_written`, held across restarts: the world's `given` stops being emptied by a stop, the simulated machine gets a Keychain (`io.sim_sys`), and the test at `loop_sim.zig:1852` is turned round to expect the URL dropped (or the value taken out). Planted fault: `memory_only_vault` |
| `NoUnauthorizedSecretSwap` | safety | New law `swap_only_under_a_told_or_newer_policy` in `sim/laws.zig`, in the helper world; a unit test of the boundary's forward deciding each request on the policy applied now |
| `ValueWiped` | safety | New law `detached_value_leaves_the_helper` in `sim/laws.zig`; `core/invariants.zig`: a `delete_secret` operation is under way while any computer that held the secret has not acknowledged a policy without it |
| `SwapsResume` | liveness | New liveness law `swaps_resume_after_restart` in `sim/loop_sim.zig`'s world with its Keychain |
| `VaultRefills` | liveness | `sim/loop_sim.zig`: after every restart, the vault holds every secret's value before the first word of a driver is applied, unless the simulated Keychain refuses |
| `ECrash`, `KcFail` | fault | `sim/loop_sim.zig` crash points; a Keychain refusal added to `io.sim_sys` |
| `GLink`, `HLink`, `ERecvLink` | input | `sim/loop_sim.zig`'s actions `link_requested` and `link_requested_plain`, as today |
| `UDelete`, `UReenter` | input | `sim/gen.zig`: `secrets.delete`, and `secrets.add` of an existing secret's value again |

## Protocol model (`sign-in-from-a-computer`)

An agent's part, 1 December 2026, on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with
`tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25 from Homebrew). The spec and its
configuration are in `research/2026-12-01-boundary-secrets-links-tla-and-audit/README.md`
(`SiloSignIn`). No `.tla` or `.cfg` file is in the repository.

- **The final run.** One computer, one link with a callback port, three runs of the computer, two
  faults (an engine crash, a message lost either way), your browser's callback and a second
  request, another program that binds the port when it is free, and the time limit; deadlock
  checking on, seven invariants and two temporal properties under weak fairness: 2,004,767 states
  generated, 304,354 distinct, graph depth 34, no error, in 1 min 31 s. With two runs and one
  fault: 900,805 generated, 140,823 distinct, depth 29.
- **Zero dead actions.** Each of the 30 actions besides `Init` fired. `Rest` fired only into states
  already found.
- **The planted fault.** `AtomicTake` off: the listener checks that the port is unused when it
  accepts a request, and marks it when it forwards. TLC printed a 10-step trace ending in
  `OneShotMeansAtMostOne`: the browser's callback and a retry of it reach P together, both pass the
  check, and both are forwarded into the computer.

**Counterexamples found while designing, and what changed:**

1. *`OneShotMeansAtMostOne`, 8 steps.* You approve L, then stop the computer before the callback
   comes. The helper, not yet gone, binds P and forwards the callback into a computer being
   stopped. Fix: a stop is a command the helper gets first; it frees P and opens nothing more
   (`StopCloses`).
2. *`CodeOnlyToGuest`, 11 steps.* The listener accepted the callback and said the port was spent;
   the engine closed the port on `port_finished`; the helper freed P; another program bound it.
   The last step of the trace, the accepted callback reaching that program, was a fault of the
   spec, since a request the listener accepted is no longer in flight to P. The rest was the
   protocol's: closing a spent port on `port_finished` frees P while your browser may still retry
   the callback with the same code. Fix: a spent port stays Silo's until its time limit (`Linger`),
   and the engine ends it then. TLC shows the case on its own with `Linger` switched off.
3. *`CodeOnlyToGuest`, 13 steps, the property stated too widely.* The computer stopped and started
   again during the sign-in; the callback came to a free P and another program took it. The code
   belonged to a run that had ended, which no rule can keep, so the property was narrowed to the run
   that asked, while it is up and not stopping. Found with it: the engine opened your browser on
   an `opened` that arrived after the stop; `BindFirst` now opens it only while the computer runs.
4. *Faults of the spec, not of the protocol.* A request already accepted could also be refused
   (`LMiss` without `r \notin taking`); messages to a helper that no longer existed stayed in
   flight and ended in a deadlock (the engine's socket now exists only while a helper runs);
   without fairness on `HFin` and the listener's accept, `PortsEnd` failed on a listener that never
   reads, which a running helper does.

**Each requirement switched off on its own** (from the final set; two runs, one fault, with
`--allow-dead-actions`):

| Requirement off | What TLC printed | The case |
|---|---|---|
| `AtomicTake` (the planted fault) | `OneShotMeansAtMostOne`, 10 steps | The callback and its retry both pass the listener's check, and both reach the computer |
| `BindFirst` | `CodeOnlyToGuest`, 5 steps | You approve; the link opens in your browser beside the port, not after it; another program binds P first and gets the code |
| `StopCloses` | `OneShotMeansAtMostOne` (`stale`), 9 steps | The helper got the stop and keeps P; the callback is forwarded into a computer being stopped |
| `FinBare` | `NoCodeInRecord`, 8 steps | `port_finished` carries the callback's query; the engine writes the code into the record |
| `PortTTL` | `PortsEnd`, a trace of 9 states then stuttering | The port is bound, a favicon request gets 404, and the callback never comes: the port stays Silo's and the row stays open for ever |
| `BindOnce` | `OneShotMeansAtMostOne`, 15 steps | The engine sends the open again before `opened` arrives; the port is used and closed; the second open binds P again, and a retry is forwarded a second time |
| `Linger` | `CodeOnlyToGuest`, 10 steps | The listener frees P on its one forward; another program binds it; the browser's retry, holding the same code, reaches that program |
| `Match` | `OneShotTakesTheCallback`, 7 steps | A favicon request reaches P first and takes the one forward; the callback that follows is refused |
| `ApproveRunning`, `RunFence` | Not in the final set, whose runs pass without them. Each added changes nothing TLC checks (140,823 distinct states either way) | `StopCloses` resolves the link when a stop ends, so no link of a stopped computer is pending; the engine's socket to a helper ends with it, so no command reaches a helper of a later run |
| `StopCloses`, with `ApproveRunning` and `RunFence` added | `OneShotMeansAtMostOne` (`stale`), 9 steps | Neither replaces `StopCloses`: the stop reaches a helper that still holds P |
| The engine as built and as `mvp-api-v2` words it (only `FinBare`) | `CodeOnlyToGuest`, 5 steps | As `BindFirst` |

**Mapping to the Zig checks.**

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `OneShotMeansAtMostOne` | safety | New law `oneshot_forwards_at_most_one` in `sim/laws.zig`, over a listener in the helper world of `sim/world.zig`; a unit test of the helper's listener with two connections accepted at once, a hundred times |
| `OneShotTakesTheCallback` | safety | A unit test of the listener: a request to another path or without L's `state` gets 404 and leaves the port unspent |
| `NoStaleListener` | safety | New law `ports_belong_to_the_run_that_asked` in `sim/laws.zig`; effects carry the computer's run |
| `NoListenerAfterStop` | safety | `sim/laws.zig` `ports_are_unique_and_none_leaks`, widened: no one-shot port row of a stopped or dropped computer; `core/core.zig`'s `finish` of a stop removes them; the table test of `core/moves.zig` widened: every move that ends in `stopped` or `removed` ends the computer's one-shot ports and pending links |
| `CodeOnlyToGuest` | safety | New law `browser_opened_only_once_bound` in `sim/laws.zig` (the core opens the link only on the port's `opened`); Mac kit tests O3 and O9 |
| `NoCodeInRecord` | safety | The type: `Observation.port_finished` holds a `PortRef` and nothing else (`core/input.zig:66-70`), checked at compile time; a `sim/loop_sim.zig` canary that a callback's query never appears in any write |
| `LinkResolves` | liveness | `sim/laws.zig` `links_resolve_once_their_time_passed`, widened to a stop |
| `PortsEnd` | liveness | New liveness law `ports_end_once_their_time_passed` in `sim/laws.zig`, with the core's `deadline` counting one-shot ports |
| `ECrash`, `ERestart` | fault | `sim/loop_sim.zig` crash points, as today |
| `LoseToH`, `LoseToE` | fault | The world's transport in `sim/world.zig`; for `LoseToE`, the driver's queue of observations full (`drivers/driver.zig:72`) |
| `Squat`, `BExtra`, `BCallback` | environment | Mac kit tests O1 to O3 and O9, with `curl` and a program that binds the port |

## 3. The specs and their configurations

What TLC ran, as it ran. The files lived in `/tmp/silo-tla-boundary/` and were deleted after the
runs.

### `SiloBoundary.tla`

```tla
---------------------------- MODULE SiloBoundary ----------------------------
(***************************************************************************)
(* One computer's network policy and one secret S, across the engine, the  *)
(* computer's helper (boundary and secret swap), gvproxy and a hostile     *)
(* guest. Throwaway upfront trial (`protocol-model-before-code`).          *)
(*                                                                         *)
(* A policy is the whole of what the user asked for one computer: the      *)
(* mode, the allowed hosts and whether S is attached. Every change the     *)
(* user makes is a new policy with the next epoch. The engine keeps every  *)
(* epoch's policy (durable), the epoch the user was last told is in force  *)
(* (`told`) and the epoch written in the computer's lease file (`lease`).  *)
(* The vault (S's real value) is engine memory; `kc` is the Keychain.      *)
(*                                                                         *)
(* `Rules` switches each protocol rule on; a rule left out is the fault    *)
(* that rule prevents.                                                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    Hosts,        \* hosts the guest may try
    SHosts,       \* hosts S's value may be sent to (fixed when S is added)
    Conns,        \* keep-alive connection slots of the guest
    MaxChanges,   \* policy changes the user makes
    MaxFaults,    \* crashes, losses, repeats and Keychain failures together
    Rules

ASSUME SHosts \subseteq Hosts

Modes == {"open", "limited", "closed"}
Rank(m) == CASE m = "open" -> 0 [] m = "limited" -> 1 [] m = "closed" -> 2
MaxE == MaxChanges + 1
Epochs == 1..MaxE

Allows(p, h) == p.mode = "open" \/ (p.mode = "limited" /\ h \in p.hosts)
SwapOK(p, h) == p.att /\ h \in SHosts /\ Allows(p, h)

Policy == [mode : Modes, hosts : SUBSET Hosts, att : BOOLEAN]
P0 == [mode |-> "limited", hosts |-> Hosts, att |-> TRUE]

NoConn == [st |-> "none", h |-> CHOOSE h \in Hosts : TRUE, pe |-> 1]
ConnRec == [st : {"none", "open"}, h : Hosts, pe : Epochs]

\* Messages. To the helper: an epoch, and S's value when the engine sends it.
ToHMsg == [e : Epochs, val : BOOLEAN]
\* To the engine: an ack of an epoch (b: the helper holds S's value) or a
\* link the guest asked to open (e = 0, b: the URL still holds S's value).
ToEMsg == [k : {"ack"}, e : Epochs, b : BOOLEAN] \cup [k : {"link"}, e : {0}, b : BOOLEAN]

Bad == {"traffic", "swap", "record", "wiped"}

VARIABLES
    pols,      \* engine, durable: every policy asked for; Len(pols) is the wanted epoch
    told,      \* engine, durable: the epoch the user was last told is in force
    lease,     \* the computer's lease file: the epoch a starting helper applies
    sExists,   \* engine, durable: S's row exists
    kc,        \* the Keychain holds S's value
    kcLost,    \* history: a Keychain failure lost S's value since the user last gave it
    eUp,       \* the engine process runs
    eVault,    \* engine memory holds S's value
    eNeed,     \* engine memory: the helper said it lacks S's value
    toH,       \* engine -> helper messages in flight
    toE,       \* helper -> engine messages in flight
    hUp,       \* the helper runs
    he,        \* the epoch the helper applies
    hVal,      \* helper memory holds S's value
    hGv,       \* the epoch the helper knows gvproxy applies
    gvUp,      \* gvproxy runs
    gvMode,    \* the mode gvproxy enforces (UDP, the gateway's DNS, new SYNs)
    gvE,       \* the epoch of gvproxy's mode
    toGv,      \* helper -> gvproxy mode commands in flight
    gvRep,     \* gvproxy -> helper confirmations in flight
    conn,      \* the guest's keep-alive connections through the boundary
    inflight,  \* requests the guest wrote on a connection, not yet forwarded
    gLink,     \* the guest asked to open a URL that holds S's real value
    bad,       \* history: the properties some step broke
    faults

eng == <<pols, told, lease, sExists, kc, kcLost, eUp, eVault, eNeed>>
net == <<toH, toE>>
hlp == <<hUp, he, hVal, hGv>>
gv == <<gvUp, gvMode, gvE, toGv, gvRep>>
gst == <<conn, inflight, gLink>>
vars == <<eng, net, hlp, gv, gst, bad, faults>>

W == Len(pols)
Max(a, b) == IF a >= b THEN a ELSE b
\* A step may reach h when some policy the user asked for at or after the one
\* they were last told of allows it: a later grant may already be applied.
OkFwd(h) == \E e \in told..W : Allows(pols[e], h)
OkSwap(h) == \E e \in told..W : SwapOK(pols[e], h)

TypeOK ==
    /\ pols \in Seq(Policy) /\ W \in Epochs
    /\ told \in Epochs /\ lease \in Epochs /\ lease <= W
    /\ sExists \in BOOLEAN /\ kc \in BOOLEAN /\ kcLost \in BOOLEAN
    /\ eUp \in BOOLEAN /\ eVault \in BOOLEAN /\ eNeed \in BOOLEAN
    /\ toH \subseteq ToHMsg /\ toE \subseteq ToEMsg
    /\ hUp \in BOOLEAN /\ he \in Epochs /\ hVal \in BOOLEAN /\ hGv \in Epochs
    /\ gvUp \in BOOLEAN /\ gvMode \in Modes /\ gvE \in Epochs
    /\ toGv \subseteq Epochs /\ gvRep \subseteq Epochs
    /\ conn \in [Conns -> ConnRec] /\ inflight \subseteq Conns
    /\ gLink \in BOOLEAN /\ bad \subseteq Bad /\ faults \in 0..MaxFaults

Init ==
    /\ pols = <<P0>> /\ told = 1 /\ lease = 1
    /\ sExists = TRUE /\ kc = ("Keychain" \in Rules) /\ kcLost = FALSE
    /\ eUp = TRUE /\ eVault = TRUE /\ eNeed = FALSE
    /\ toH = {} /\ toE = {}
    /\ hUp = TRUE /\ he = 1 /\ hVal = TRUE /\ hGv = 1
    /\ gvUp = TRUE /\ gvMode = P0.mode /\ gvE = 1 /\ toGv = {} /\ gvRep = {}
    /\ conn = [c \in Conns |-> NoConn] /\ inflight = {} /\ gLink = FALSE
    /\ bad = {} /\ faults = 0

-----------------------------------------------------------------------------
(* The user and the engine *)

\* A call that changes one field of the policy. Logged and flushed: the new
\* epoch is durable when the call is accepted. Attaching needs S's value.
Changes(p) ==
    {[p EXCEPT !.mode = m] : m \in Modes \ {p.mode}}
    \cup {[p EXCEPT !.hosts = p.hosts \ {h}] : h \in p.hosts}
    \cup {[p EXCEPT !.hosts = p.hosts \cup {h}] : h \in Hosts \ p.hosts}
    \cup (IF p.att THEN {[p EXCEPT !.att = FALSE]}
          ELSE IF sExists /\ eVault THEN {[p EXCEPT !.att = TRUE]} ELSE {})

UChange ==
    /\ eUp /\ W < MaxE
    /\ \E p \in Changes(pols[W]) : pols' = Append(pols, p)
    /\ UNCHANGED <<told, lease, sExists, kc, kcLost, eUp, eVault, eNeed, net, hlp, gv, gst, bad, faults>>

\* `secrets.delete`: S leaves every policy, and its value the vault and the Keychain.
UDelete ==
    /\ eUp /\ sExists /\ W < MaxE
    /\ pols' = Append(pols, [pols[W] EXCEPT !.att = FALSE])
    /\ sExists' = FALSE /\ eVault' = FALSE /\ kc' = FALSE
    /\ UNCHANGED <<told, lease, kcLost, eUp, eNeed, net, hlp, gv, gst, bad, faults>>

\* The user types S's value again in Silo's prompt.
UReenter ==
    /\ eUp /\ sExists /\ ~eVault
    /\ eVault' = TRUE /\ kc' = ("Keychain" \in Rules) /\ kcLost' = FALSE
    /\ UNCHANGED <<pols, told, lease, sExists, eUp, eNeed, net, hlp, gv, gst, bad, faults>>

\* The lease file is written with the wanted epoch (and again after a restart).
EWriteLease ==
    /\ eUp /\ lease < W
    /\ lease' = W
    /\ UNCHANGED <<pols, told, sExists, kc, kcLost, eUp, eVault, eNeed, net, hlp, gv, gst, bad, faults>>

\* The engine sends the policy the helper should apply, with S's value when it
\* holds it and the policy attaches S. Rule LeaseFirst: only an epoch already
\* in the lease. Without AckProof the user is told once it is sent.
ESend ==
    /\ eUp /\ (told < W \/ eNeed)
    /\ LET e == IF "LeaseFirst" \in Rules THEN lease ELSE W IN
       /\ (told < e \/ eNeed)
       /\ toH' = toH \cup {[e |-> e, val |-> eVault /\ pols[e].att]}
       /\ told' = IF "AckProof" \in Rules THEN told ELSE Max(told, e)
    /\ eNeed' = FALSE
    /\ UNCHANGED <<pols, lease, sExists, kc, kcLost, eUp, eVault, toE, hlp, gv, gst, bad, faults>>

\* An ack. Rule AckProof: the user is told an epoch only once the helper says
\* it applies it (and, with AckAfterGv, gvproxy does).
ERecvAck(m) ==
    /\ eUp /\ m.k = "ack"
    /\ toE' = toE \ {m}
    /\ told' = IF "AckProof" \in Rules THEN Max(told, m.e) ELSE told
    /\ eNeed' = (m.e = W /\ pols[W].att /\ ~m.b)
    /\ UNCHANGED <<pols, lease, sExists, kc, kcLost, eUp, eVault, toH, hlp, gv, gst, bad, faults>>

\* A link the guest asked to open. The vault takes S's value out of the URL.
\* Rule VaultGate: while a secret of the state has no value in the vault, the
\* engine cannot tell what to take out, so it writes no text from outside.
ERecvLink(m) ==
    /\ eUp /\ m.k = "link"
    /\ toE' = toE \ {m}
    /\ IF sExists /\ ~eVault /\ "VaultGate" \in Rules
         THEN bad' = bad
         ELSE bad' = bad \cup (IF m.b /\ sExists /\ ~eVault THEN {"record"} ELSE {})
    /\ UNCHANGED <<pols, told, lease, sExists, kc, kcLost, eUp, eVault, eNeed, toH, hlp, gv, gst, faults>>

\* A crash: memory is gone, and so are the engine's sockets and what was in them.
ECrash ==
    /\ eUp /\ faults < MaxFaults
    /\ eUp' = FALSE /\ eVault' = FALSE /\ eNeed' = FALSE
    /\ toH' = {} /\ toE' = {}
    /\ faults' = faults + 1
    /\ UNCHANGED <<pols, told, lease, sExists, kc, kcLost, hlp, gv, gst, bad>>

ERestart ==
    /\ ~eUp
    /\ eUp' = TRUE
    /\ UNCHANGED <<pols, told, lease, sExists, kc, kcLost, eVault, eNeed, net, hlp, gv, gst, bad, faults>>

\* Rule Keychain: at start the engine reads S's value back from the Keychain.
ELoadKc ==
    /\ eUp /\ sExists /\ ~eVault /\ kc
    /\ eVault' = TRUE
    /\ UNCHANGED <<pols, told, lease, sExists, kc, kcLost, eUp, eNeed, net, hlp, gv, gst, bad, faults>>

\* The Keychain refuses the read, or its item is gone.
KcFail ==
    /\ kc /\ faults < MaxFaults
    /\ kc' = FALSE /\ kcLost' = TRUE /\ faults' = faults + 1
    /\ UNCHANGED <<pols, told, lease, sExists, eUp, eVault, eNeed, net, hlp, gv, gst, bad>>

-----------------------------------------------------------------------------
(* The helper: the boundary, S's swap, and gvproxy's parent *)

Cut(p) == [c \in Conns |-> IF conn[c].st = "open" /\ ~Allows(p, conn[c].h) THEN NoConn ELSE conn[c]]
CutSet(p) == {c \in Conns : conn[c].st = "open" /\ ~Allows(p, conn[c].h)}

\* The helper applies a newer epoch (rule SeqGuard; without it, any other epoch),
\* cuts the connections it no longer allows (rule Teardown) and tells gvproxy.
Apply(m) ==
    /\ he' = m.e
    /\ hVal' = IF pols[m.e].att THEN hVal \/ m.val ELSE FALSE
    /\ IF "Teardown" \in Rules
         THEN conn' = Cut(pols[m.e]) /\ inflight' = inflight \ CutSet(pols[m.e])
         ELSE UNCHANGED <<conn, inflight>>
    /\ toGv' = IF gvUp THEN toGv \cup {m.e} ELSE toGv

Newer(m) == IF "SeqGuard" \in Rules THEN m.e > he ELSE m.e /= he

HRecvStep(m) ==
    /\ hUp
    /\ IF Newer(m)
         THEN Apply(m)
         ELSE /\ hVal' = (hVal \/ m.val) /\ pols[he].att
              /\ UNCHANGED <<he, conn, inflight, toGv>>
    /\ UNCHANGED <<eng, toE, hUp, hGv, gvUp, gvMode, gvE, gvRep, gLink, bad>>

HRecv(m) == m \in toH /\ toH' = toH \ {m} /\ HRecvStep(m) /\ UNCHANGED faults
\* A message delivered and still in flight: it arrives again later.
HRecvDup(m) == m \in toH /\ faults < MaxFaults /\ UNCHANGED toH /\ HRecvStep(m) /\ faults' = faults + 1

\* The helper acks the epoch it applies (rule AckAfterGv: once gvproxy confirmed it).
HAck ==
    /\ hUp /\ ("AckAfterGv" \notin Rules \/ hGv >= he)
    /\ toE' = toE \cup {[k |-> "ack", e |-> he, b |-> hVal]}
    /\ UNCHANGED <<eng, toH, hlp, gv, gst, bad, faults>>

\* A crash of the helper takes gvproxy (its lifeline), every connection, the
\* guest's channel to the helper and the engine's socket to it.
HCrash ==
    /\ hUp /\ faults < MaxFaults
    /\ hUp' = FALSE /\ hVal' = FALSE
    /\ gvUp' = FALSE /\ toGv' = {} /\ gvRep' = {}
    /\ conn' = [c \in Conns |-> NoConn] /\ inflight' = {} /\ gLink' = FALSE
    /\ toH' = {}
    /\ faults' = faults + 1
    /\ UNCHANGED <<eng, toE, he, hGv, gvMode, gvE, bad>>

\* A helper starts (launchd) from the lease (rule LeaseRead; without it, from
\* the computer's first policy), with no value, and starts gvproxy with that mode.
HRestart ==
    /\ ~hUp
    /\ LET e == IF "LeaseRead" \in Rules THEN lease ELSE 1 IN
       /\ he' = e /\ hGv' = e
       /\ gvUp' = TRUE /\ gvMode' = pols[e].mode /\ gvE' = e
    /\ hUp' = TRUE /\ hVal' = FALSE
    /\ UNCHANGED <<eng, net, toGv, gvRep, gst, bad, faults>>

\* gvproxy applies a newer mode (SeqGuard) and confirms it to the helper.
GvRecv(x) ==
    /\ gvUp /\ x \in toGv
    /\ toGv' = toGv \ {x}
    /\ IF (IF "SeqGuard" \in Rules THEN x > gvE ELSE x /= gvE)
         THEN gvE' = x /\ gvMode' = pols[x].mode
         ELSE UNCHANGED <<gvE, gvMode>>
    /\ gvRep' = gvRep \cup {x}
    /\ UNCHANGED <<eng, net, hlp, gvUp, gst, bad, faults>>

HGvConfirm(r) ==
    /\ hUp /\ r \in gvRep
    /\ gvRep' = gvRep \ {r}
    /\ hGv' = IF "SeqGuard" \in Rules THEN Max(hGv, r) ELSE r
    /\ UNCHANGED <<eng, net, hUp, he, hVal, gvUp, gvMode, gvE, toGv, gst, bad, faults>>

\* gvproxy dies alone: its TCP state, so every connection, goes with it.
GvCrash ==
    /\ gvUp /\ faults < MaxFaults
    /\ gvUp' = FALSE /\ toGv' = {} /\ gvRep' = {}
    /\ conn' = [c \in Conns |-> NoConn] /\ inflight' = {}
    /\ faults' = faults + 1
    /\ UNCHANGED <<eng, net, hlp, gvMode, gvE, gLink, bad>>

\* The helper starts gvproxy again: rule GvCurrent, with the mode it applies
\* now; without it, with the computer's first mode.
GvRestart ==
    /\ hUp /\ ~gvUp
    /\ LET e == IF "GvCurrent" \in Rules THEN he ELSE 1 IN
       gvUp' = TRUE /\ gvE' = e /\ gvMode' = pols[e].mode /\ hGv' = e
    /\ UNCHANGED <<eng, net, hUp, he, hVal, toGv, gvRep, gst, bad, faults>>

\* The guest's `BROWSER` command hands the helper a URL; rule HelperRedact:
\* the helper takes out the values it holds before the engine sees it.
HLink ==
    /\ hUp /\ gLink
    /\ gLink' = FALSE
    /\ toE' = toE \cup {[k |-> "link", e |-> 0, b |-> ~("HelperRedact" \in Rules /\ hVal)]}
    /\ UNCHANGED <<eng, toH, hlp, gv, conn, inflight, bad, faults>>

LoseToH(m) == m \in toH /\ faults < MaxFaults /\ toH' = toH \ {m} /\ faults' = faults + 1
              /\ UNCHANGED <<eng, toE, hlp, gv, gst, bad>>
LoseToE(m) == m \in toE /\ faults < MaxFaults /\ toE' = toE \ {m} /\ faults' = faults + 1
              /\ UNCHANGED <<eng, toH, hlp, gv, gst, bad>>

-----------------------------------------------------------------------------
(* The guest (root inside the computer) *)

\* A new connection: gvproxy must take the SYN, the boundary must allow the host.
GOpen(c, h) ==
    /\ conn[c].st = "none" /\ gvUp /\ gvMode /= "closed" /\ hUp /\ Allows(pols[he], h)
    /\ conn' = [conn EXCEPT ![c] = [st |-> "open", h |-> h, pe |-> he]]
    /\ bad' = bad \cup (IF OkFwd(h) THEN {} ELSE {"traffic"})
    /\ UNCHANGED <<eng, net, hlp, gv, inflight, gLink, faults>>

\* A request, with S's placeholder in a declared place, on an open connection.
GSend(c) ==
    /\ conn[c].st = "open" /\ c \notin inflight
    /\ inflight' = inflight \cup {c}
    /\ UNCHANGED <<eng, net, hlp, gv, conn, gLink, bad, faults>>

GClose(c) ==
    /\ conn[c].st = "open"
    /\ conn' = [conn EXCEPT ![c] = NoConn] /\ inflight' = inflight \ {c}
    /\ UNCHANGED <<eng, net, hlp, gv, gLink, bad, faults>>

\* The boundary forwards a request. Rule PerRequest: it decides on the policy
\* it applies now; without it, on the one the connection was opened under.
BForward(c) ==
    /\ hUp /\ c \in inflight
    /\ inflight' = inflight \ {c}
    /\ LET p == IF "PerRequest" \in Rules THEN pols[he] ELSE pols[conn[c].pe]
           h == conn[c].h
       IN IF Allows(p, h)
            THEN /\ bad' = bad \cup (IF OkFwd(h) THEN {} ELSE {"traffic"})
                                   \cup (IF SwapOK(p, h) /\ hVal /\ ~OkSwap(h) THEN {"swap"} ELSE {})
                 /\ UNCHANGED conn
            ELSE /\ conn' = [conn EXCEPT ![c] = NoConn]
                 /\ UNCHANGED bad
    /\ UNCHANGED <<eng, net, hlp, gv, gLink, faults>>

\* The guest asks to open a URL that holds S's real value, known inside from
\* before S was entered, or echoed by a host in a form no search catches.
GLink ==
    /\ hUp /\ ~gLink
    /\ gLink' = TRUE
    /\ UNCHANGED <<eng, net, hlp, gv, conn, inflight, bad, faults>>

-----------------------------------------------------------------------------

Next ==
    \/ UChange \/ UDelete \/ UReenter
    \/ EWriteLease \/ ESend \/ (\E m \in toE : ERecvAck(m)) \/ (\E m \in toE : ERecvLink(m))
    \/ ECrash \/ ERestart \/ ELoadKc \/ KcFail
    \/ (\E m \in toH : HRecv(m)) \/ (\E m \in toH : HRecvDup(m))
    \/ HAck \/ HCrash \/ HRestart
    \/ (\E x \in toGv : GvRecv(x)) \/ (\E r \in gvRep : HGvConfirm(r)) \/ GvCrash \/ GvRestart
    \/ HLink
    \/ (\E m \in toH : LoseToH(m)) \/ (\E m \in toE : LoseToE(m))
    \/ (\E c \in Conns, h \in Hosts : GOpen(c, h))
    \/ (\E c \in Conns : GSend(c)) \/ (\E c \in Conns : GClose(c)) \/ (\E c \in Conns : BForward(c))
    \/ GLink

Fairness ==
    /\ WF_vars(EWriteLease) /\ WF_vars(ESend)
    /\ WF_vars(\E m \in toE : ERecvAck(m)) /\ WF_vars(\E m \in toE : ERecvLink(m))
    /\ WF_vars(ERestart) /\ WF_vars(ELoadKc)
    /\ WF_vars(\E m \in toH : HRecv(m)) /\ WF_vars(HAck) /\ WF_vars(HRestart)
    /\ WF_vars(\E x \in toGv : GvRecv(x)) /\ WF_vars(\E r \in gvRep : HGvConfirm(r))
    /\ WF_vars(GvRestart) /\ WF_vars(HLink)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Properties *)

\* The user is told only an epoch the lease file already holds.
ToldIsLeased == told <= lease

\* After the user is told a revocation, a mode or a detach is in force, no
\* request (on a new or a kept-alive connection) reaches a host it forbids.
NoPostRevocationTraffic == "traffic" \notin bad

\* S's value goes only to a host in S's hosts, reachable and with S attached by
\* a policy at or after the one the user was last told of.
NoUnauthorizedSecretSwap == "swap" \notin bad

\* Once the user is told S is detached or deleted, and no later attach is
\* asked, the helper holds no value of S.
ValueWiped == (hUp /\ \A e \in told..W : ~pols[e].att) => ~hVal

\* No real value of S is written to the record, after any restart.
SecretNeverRecorded == "record" \notin bad

\* p allows nothing q forbids: no host, and no swap of S.
NoWider(p, q) == (\A h \in Hosts : Allows(p, h) => Allows(q, h)) /\ (p.att => q.att)

\* Neither a restart nor a stale message weakens the network: the helper never
\* applies a policy that allows a host, or S, that every policy at or after the
\* one the user was told of forbids, and gvproxy's mode is never more open than
\* every such policy's.
NoModeRegressionOnRestart ==
    /\ hUp => \E e \in told..W : NoWider(pols[he], pols[e])
    /\ gvUp => \E e \in told..W : Rank(gvMode) >= Rank(pols[e].mode)

\* Stronger, and what the protocol keeps: the helper never applies an epoch older
\* than the one the user was told of.
HelperNotBehind == hUp => he >= told

\* The plan's "closing cuts the connections already open": the helper never
\* keeps a connection its policy forbids.
ConnsCut == hUp => \A c \in Conns : conn[c].st = "open" => Allows(pols[he], conn[c].h)

\* What the helper believes of gvproxy is never ahead of gvproxy.
GvBeliefSound == (hUp /\ gvUp) => hGv <= gvE

\* Liveness: every policy change (revocations, detach, delete included)
\* reaches the helper and gvproxy and is told to the user, and the helper gets
\* S's value back whenever the engine holds it.
Converges ==
    <>[](/\ eUp /\ hUp /\ gvUp
         /\ told = W /\ he = W /\ gvE = W /\ hGv = W
         /\ (pols[W].att /\ eVault => hVal))

\* Liveness: an attached S is swapped again after any restart of the engine or
\* the helper, with no new entry by the user, unless the Keychain lost it.
SwapsResume == <>[]((pols[W].att /\ sExists /\ ~kcLost) => hVal)

\* The engine's vault is filled again after a restart, unless the Keychain failed.
VaultRefills == [](eUp /\ sExists /\ ~eVault /\ kc => <>(eVault \/ ~sExists \/ ~kc))
=============================================================================
```

### `SiloBoundary.cfg` (the final run)

```
SPECIFICATION Spec
CONSTANTS
    Hosts = {"h1", "h2"}
    SHosts = {"h1"}
    Conns = {1}
    MaxChanges = 2
    MaxFaults = 1
    Rules = {"PerRequest", "Teardown", "SeqGuard", "LeaseFirst", "LeaseRead", "GvCurrent", "AckAfterGv", "AckProof", "Keychain", "VaultGate"}
INVARIANTS
    TypeOK
    ToldIsLeased
    NoPostRevocationTraffic
    NoUnauthorizedSecretSwap
    ValueWiped
    SecretNeverRecorded
    NoModeRegressionOnRestart
    HelperNotBehind
    ConnsCut
    GvBeliefSound
PROPERTIES
    Converges
    VaultRefills
    SwapsResume
```

The wider safety runs are the same with no `PROPERTIES`, and `Conns = {1, 2}` (`Safety.cfg`) or
`MaxFaults = 2` (`Safety2f.cfg`).

### `SiloSignIn.tla`

```tla
----------------------------- MODULE SiloSignIn -----------------------------
(***************************************************************************)
(* A sign-in started in a computer (`sign-in-from-a-computer`, the links   *)
(* and ports of `mvp-api-v2`). A program in run 1 of the computer asked to *)
(* open link L, whose `redirect_uri` names a loopback port P. Approving L  *)
(* opens a one-shot callback port: a listener on P on your Mac, held by    *)
(* the computer's helper, that forwards one request into the computer.     *)
(*                                                                         *)
(* Actors: the engine (link and port rows, durable; messages and memory    *)
(* lost on a crash), the helper of each run of the computer (the listener  *)
(* dies with it), your browser (the callback with the code, and a second   *)
(* request: a retry or prefetch of the callback URL, or a favicon), any    *)
(* other process of your Mac that binds P when it is free, and time.       *)
(*                                                                         *)
(* `Rules` switches each protocol rule on; a rule left out is the fault    *)
(* it prevents.                                                            *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS MaxRuns, MaxFaults, Rules

Runs == 1..MaxRuns
Asked == 1   \* the run whose program asked for L
Bad == {"stale", "code", "record"}

ToHMsg == [k : {"open", "close", "stop"}, g : Runs]
ToEMsg == [k : {"opened", "failed", "fin", "closed"}, g : Runs, q : BOOLEAN]

VARIABLES
    eUp,       \* the engine runs
    cst,       \* engine, durable: the computer's state
    run,       \* engine, durable: the computer's current run (starts so far)
    lk,        \* engine, durable: link L's row
    agen,      \* engine, durable: the run L was approved in (0: not approved)
    pst,       \* engine, durable: the row of L's callback port
    toH, toE,  \* messages between the engine and the computer's helper
    hUp,       \* a helper runs
    hrun,      \* the run that helper belongs to
    hStop,     \* that helper got the stop command
    bound,     \* the helper holds P on your Mac's loopback
    spent,     \* the listener took its one request
    used,      \* the helper bound this port once in its life (BindOnce)
    finSent,   \* the helper told the engine the port is spent
    taking,    \* requests the listener accepted and is forwarding
    fwdN,      \* requests forwarded into the computer
    browser,   \* your browser has the provider's page open
    cb,        \* the provider's redirect to localhost:P, with the code
    ex,        \* a second request to P
    exDup,     \* the second request is a retry or prefetch of the callback (holds the code)
    squat,     \* another process of your Mac holds P
    due,       \* L's and the port's time limit passed
    bad, faults

vars == <<eUp, cst, run, lk, agen, pst, toH, toE, hUp, hrun, hStop, bound, spent, used, finSent,
          taking, fwdN, browser, cb, ex, exDup, squat, due, bad, faults>>
eng == <<eUp, cst, run, lk, agen, pst>>
hlp == <<hUp, hrun, hStop, bound, spent, used, finSent, taking, fwdN>>
web == <<browser, cb, ex, exDup, squat>>

Reqs == {"cb", "ex"}

\* The engine's socket to the computer's helper exists only while a helper runs.
SendH(set) == toH' = IF hUp THEN toH \cup set ELSE toH
St(r) == IF r = "cb" THEN cb ELSE ex
HasCode(r) == r = "cb" \/ exDup
Other(r) == r = "ex" /\ ~exDup

TypeOK ==
    /\ eUp \in BOOLEAN /\ cst \in {"running", "stopping", "stopped", "dropped"} /\ run \in Runs
    /\ lk \in {"pending", "approved", "denied", "expired", "gone"} /\ agen \in 0..MaxRuns
    /\ pst \in {"none", "opening", "open", "spent", "closing"}
    /\ toH \subseteq ToHMsg /\ toE \subseteq ToEMsg
    /\ hUp \in BOOLEAN /\ hrun \in Runs /\ hStop \in BOOLEAN
    /\ bound \in BOOLEAN /\ spent \in BOOLEAN /\ used \in BOOLEAN /\ finSent \in BOOLEAN
    /\ taking \subseteq Reqs /\ fwdN \in 0..2
    /\ browser \in BOOLEAN /\ cb \in {"none", "sent", "guest", "refused", "404", "squatter"}
    /\ ex \in {"none", "sent", "guest", "refused", "404", "squatter"} /\ exDup \in BOOLEAN
    /\ squat \in BOOLEAN /\ due \in BOOLEAN /\ bad \subseteq Bad /\ faults \in 0..MaxFaults

Init ==
    /\ eUp = TRUE /\ cst = "running" /\ run = 1 /\ lk = "pending" /\ agen = 0 /\ pst = "none"
    /\ toH = {} /\ toE = {}
    /\ hUp = TRUE /\ hrun = 1 /\ hStop = FALSE /\ bound = FALSE /\ spent = FALSE /\ used = FALSE /\ finSent = FALSE
    /\ taking = {} /\ fwdN = 0
    /\ browser = FALSE /\ cb = "none" /\ ex = "none" /\ exDup = FALSE /\ squat = FALSE
    /\ due = FALSE /\ bad = {} /\ faults = 0

-----------------------------------------------------------------------------
(* You and the engine *)

\* `links.approve`. The core refuses a link whose time passed, and (rule
\* ApproveRunning) one whose computer does not run; without it, it refuses
\* only a computer being made or dropped, as built. Without BindFirst the
\* link opens in your browser beside the port, not after it.
UApprove ==
    /\ eUp /\ lk = "pending" /\ ~due /\ pst = "none"
    /\ IF "ApproveRunning" \in Rules THEN cst = "running" ELSE cst \in {"running", "stopping", "stopped"}
    /\ lk' = "approved" /\ agen' = run /\ pst' = "opening"
    /\ SendH({[k |-> "open", g |-> run]})
    /\ browser' = IF "BindFirst" \in Rules THEN browser ELSE TRUE
    /\ UNCHANGED <<eUp, cst, run, toE, hlp, cb, ex, exDup, squat, due, bad, faults>>

UDeny ==
    /\ eUp /\ lk = "pending"
    /\ lk' = "denied"
    /\ UNCHANGED <<eUp, cst, run, agen, pst, toH, toE, hlp, web, due, bad, faults>>

\* `computers.stop`: the helper is told to stop (and told again until it is gone).
UStop ==
    /\ eUp /\ cst = "running"
    /\ cst' = "stopping"
    /\ SendH({[k |-> "stop", g |-> run]})
    /\ UNCHANGED <<eUp, run, lk, agen, pst, toE, hlp, web, due, bad, faults>>

EResendStop ==
    /\ eUp /\ cst = "stopping" /\ hUp
    /\ SendH({[k |-> "stop", g |-> run]})
    /\ UNCHANGED <<eUp, cst, run, lk, agen, pst, toE, hlp, web, due, bad, faults>>

\* The stop ends once the helper is proven gone (the lock of the computer is
\* free). Rule StopCloses: the stop resolves the computer's pending link and
\* removes its one-shot ports; as built, it leaves both.
EStopped ==
    /\ eUp /\ cst = "stopping" /\ ~hUp
    /\ cst' = "stopped"
    /\ IF "StopCloses" \in Rules
         THEN /\ lk' = IF lk = "pending" THEN "gone" ELSE lk
              /\ pst' = "none"
         ELSE UNCHANGED <<lk, pst>>
    /\ UNCHANGED <<eUp, run, agen, toH, toE, hlp, web, due, bad, faults>>

UStart ==
    /\ eUp /\ cst = "stopped" /\ run < MaxRuns
    /\ cst' = "running" /\ run' = run + 1
    /\ UNCHANGED <<eUp, lk, agen, pst, toH, toE, hlp, web, due, bad, faults>>

\* A drop removes the computer's rows, as built.
UDrop ==
    /\ eUp /\ cst = "stopped"
    /\ cst' = "dropped"
    /\ lk' = IF lk = "pending" THEN "gone" ELSE lk
    /\ pst' = "none"
    /\ UNCHANGED <<eUp, run, agen, toH, toE, hlp, web, due, bad, faults>>

\* The engine sends again what a row waits for: after a crash, or a loss.
EResend ==
    /\ eUp /\ hUp /\ pst \in {"opening", "closing"}
    /\ SendH({[k |-> IF pst = "opening" THEN "open" ELSE "close", g |-> agen]})
    /\ UNCHANGED <<eUp, cst, run, lk, agen, pst, toE, hlp, web, due, bad, faults>>

\* What the helper says. A word about another approval changes nothing. Rule
\* FinBare: `port_finished` names the port and nothing of the request; without
\* it, it carries the callback's query, and the record gets the code.
ERecv(m) ==
    /\ eUp /\ m \in toE
    /\ toE' = toE \ {m}
    /\ IF m.g /= agen THEN UNCHANGED <<pst, toH, browser, bad>>
       ELSE CASE m.k = "opened" /\ pst = "opening" ->
                    /\ pst' = "open"
                    \* Rule BindFirst: the link opens once P is Silo's, while the computer runs.
                    /\ browser' = (browser \/ cst = "running")
                    /\ UNCHANGED <<toH, bad>>
              [] m.k = "failed" /\ pst = "opening" ->
                    /\ pst' = "none"
                    /\ UNCHANGED <<toH, browser, bad>>
              [] m.k = "fin" /\ pst \in {"opening", "open"} ->
                    \* Rule Linger: a spent port stays Silo's until its time limit.
                    /\ IF "Linger" \in Rules
                         THEN pst' = "spent" /\ UNCHANGED toH
                         ELSE pst' = "closing" /\ SendH({[k |-> "close", g |-> agen]})
                    /\ bad' = bad \cup (IF m.q THEN {"record"} ELSE {})
                    /\ UNCHANGED browser
              [] m.k = "closed" /\ pst = "closing" ->
                    /\ pst' = "none"
                    /\ UNCHANGED <<toH, browser, bad>>
              [] OTHER -> UNCHANGED <<pst, toH, browser, bad>>
    /\ UNCHANGED <<eUp, cst, run, lk, agen, hlp, cb, ex, exDup, squat, due, faults>>

\* Rule PortTTL: a one-shot port has a time limit; once it passed, the engine
\* closes the port. As built, an open one-shot port waits for its request.
EPortExpire ==
    /\ eUp /\ due /\ ((pst = "open" /\ "PortTTL" \in Rules) \/ pst = "spent")
    /\ pst' = "closing"
    /\ SendH({[k |-> "close", g |-> agen]})
    /\ UNCHANGED <<eUp, cst, run, lk, agen, toE, hlp, web, due, bad, faults>>

EExpire ==
    /\ eUp /\ lk = "pending" /\ due
    /\ lk' = "expired"
    /\ UNCHANGED <<eUp, cst, run, agen, pst, toH, toE, hlp, web, due, bad, faults>>

ECrash ==
    /\ eUp /\ faults < MaxFaults
    /\ eUp' = FALSE /\ toH' = {} /\ toE' = {} /\ faults' = faults + 1
    /\ UNCHANGED <<cst, run, lk, agen, pst, hlp, web, due, bad>>

ERestart ==
    /\ ~eUp /\ eUp' = TRUE
    /\ UNCHANGED <<cst, run, lk, agen, pst, toH, toE, hlp, web, due, bad, faults>>

LoseToH(m) == m \in toH /\ faults < MaxFaults /\ toH' = toH \ {m} /\ faults' = faults + 1
              /\ UNCHANGED <<eng, toE, hlp, web, due, bad>>
\* An observation lost: the driver's queue of 64 was full of a flood of links.
LoseToE(m) == m \in toE /\ faults < MaxFaults /\ toE' = toE \ {m} /\ faults' = faults + 1
              /\ UNCHANGED <<eng, toH, hlp, web, due, bad>>

-----------------------------------------------------------------------------
(* The helper of the computer's run, and its listener on P *)

HStart ==
    /\ ~hUp /\ cst = "running"
    /\ hUp' = TRUE /\ hrun' = run /\ hStop' = FALSE
    /\ bound' = FALSE /\ spent' = FALSE /\ used' = FALSE /\ finSent' = FALSE /\ taking' = {}
    /\ UNCHANGED <<eng, toH, toE, fwdN, web, due, bad, faults>>

\* A helper told to stop ends the computer and itself; P is freed with it.
HExit ==
    /\ hUp /\ hStop
    /\ hUp' = FALSE /\ bound' = FALSE /\ taking' = {}
    /\ toH' = {}
    /\ UNCHANGED <<eUp, cst, run, lk, agen, pst, toE, hrun, hStop, spent, used, finSent, fwdN, web, due, bad, faults>>

Reply(k, g) == toE' = toE \cup {[k |-> k, g |-> g, q |-> FALSE]}

\* Rule RunFence: a command names the run it was approved in, and a helper of
\* another run refuses it. Rule BindOnce: a helper binds a port at most once.
\* Rule StopCloses: a helper told to stop frees P first and opens nothing more.
HRecvStop(m) ==
    /\ hUp /\ m \in toH /\ m.k = "stop"
    /\ toH' = toH \ {m}
    /\ hStop' = TRUE
    /\ IF "StopCloses" \in Rules THEN bound' = FALSE /\ taking' = {} ELSE UNCHANGED <<bound, taking>>
    /\ UNCHANGED <<eng, toE, hUp, hrun, spent, used, finSent, fwdN, web, due, bad, faults>>

HRecv(m) ==
    /\ hUp /\ m \in toH /\ m.k /= "stop"
    /\ toH' = toH \ {m}
    /\ IF ("RunFence" \in Rules /\ m.g /= hrun) \/ (m.k = "open" /\ hStop /\ "StopCloses" \in Rules)
         THEN /\ Reply(IF m.k = "open" THEN "failed" ELSE "closed", m.g)
              /\ UNCHANGED <<bound, spent, used, finSent>>
       ELSE IF m.k = "open"
         THEN IF bound \/ (spent /\ ~bound)
                THEN /\ Reply(IF spent THEN "fin" ELSE "opened", m.g)
                     /\ UNCHANGED <<bound, spent, used, finSent>>
              ELSE IF squat \/ (used /\ "BindOnce" \in Rules)
                THEN /\ Reply("failed", m.g)
                     /\ UNCHANGED <<bound, spent, used, finSent>>
              ELSE /\ bound' = TRUE /\ used' = TRUE
                   /\ Reply("opened", m.g)
                   /\ UNCHANGED <<spent, finSent>>
         ELSE /\ bound' = FALSE /\ spent' = FALSE /\ finSent' = FALSE
              /\ Reply("closed", m.g)
              /\ UNCHANGED used
    /\ UNCHANGED <<eng, hUp, hrun, hStop, taking, fwdN, web, due, bad, faults>>

\* The helper tells the engine its port is spent, and again until the engine
\* closes it.
HFin ==
    /\ hUp /\ spent
    /\ toE' = toE \cup {[k |-> "fin", g |-> hrun, q |-> "FinBare" \notin Rules]}
    /\ finSent' = TRUE
    /\ UNCHANGED <<eng, toH, hUp, hrun, hStop, bound, spent, used, taking, fwdN, web, due, bad, faults>>

\* Rule Linger: once spent, the listener keeps P, answering every request
\* without forwarding it, until the time limit; then it frees P. Rule PortTTL:
\* a port nobody used is freed at the time limit by the helper itself too.
HUnbind ==
    /\ hUp /\ bound /\ due /\ taking = {}
    /\ (spent \/ "PortTTL" \in Rules)
    /\ bound' = FALSE
    /\ UNCHANGED <<eng, toH, toE, hUp, hrun, hStop, spent, used, finSent, taking, fwdN, web, due, bad, faults>>

-----------------------------------------------------------------------------
(* Requests to P on your Mac's loopback *)

BCallback ==
    /\ browser /\ cb = "none"
    /\ cb' = "sent"
    /\ UNCHANGED <<eng, toH, toE, hlp, browser, ex, exDup, squat, due, bad, faults>>

BExtra ==
    /\ browser /\ ex = "none"
    /\ \E d \in BOOLEAN : exDup' = d
    /\ ex' = "sent"
    /\ UNCHANGED <<eng, toH, toE, hlp, browser, cb, squat, due, bad, faults>>

SetSt(r, v) == IF r = "cb" THEN cb' = v /\ UNCHANGED ex ELSE ex' = v /\ UNCHANGED cb

\* The listener accepts a request. Rule Match: only a request to the
\* `redirect_uri` path with L's `state` can take the port. Rule AtomicTake: it
\* takes the port in the same step; without it, it checks now and marks later.
LAccept(r) ==
    /\ hUp /\ bound /\ St(r) = "sent" /\ r \notin taking /\ ~spent
    /\ ~("Match" \in Rules /\ Other(r))
    /\ taking' = taking \cup {r}
    /\ spent' = IF "AtomicTake" \in Rules THEN TRUE ELSE spent
    /\ UNCHANGED <<eng, toH, toE, hUp, hrun, hStop, bound, used, finSent, fwdN, web, due, bad, faults>>

\* It forwards the request into the computer. Without Linger it frees P at once.
LFwd(r) ==
    /\ hUp /\ r \in taking
    /\ taking' = taking \ {r}
    /\ fwdN' = fwdN + 1 /\ spent' = TRUE
    /\ bound' = IF "Linger" \in Rules THEN bound ELSE FALSE
    /\ SetSt(r, "guest")
    /\ bad' = bad \cup (IF hrun /= Asked \/ hStop THEN {"stale"} ELSE {})
    /\ UNCHANGED <<eng, toH, toE, hUp, hrun, hStop, used, finSent, browser, exDup, squat, due, faults>>

\* A request P's listener answers without forwarding: spent, or not L's callback.
LRefuse(r) ==
    /\ hUp /\ bound /\ St(r) = "sent" /\ r \notin taking
    /\ (spent \/ ("Match" \in Rules /\ Other(r)))
    /\ SetSt(r, IF spent THEN "refused" ELSE "404")
    /\ UNCHANGED <<eng, toH, toE, hlp, browser, exDup, squat, due, bad, faults>>

\* A request to P while Silo does not hold it: another process that holds P
\* gets it. While the run that asked is up and not stopping, and the time has
\* not passed, the code must not reach one.
LMiss(r) ==
    /\ ~bound /\ St(r) = "sent" /\ r \notin taking
    /\ SetSt(r, IF squat THEN "squatter" ELSE "refused")
    /\ bad' = bad \cup (IF squat /\ HasCode(r) /\ ~due /\ hUp /\ hrun = Asked /\ ~hStop
                          THEN {"code"} ELSE {})
    /\ UNCHANGED <<eng, toH, toE, hlp, browser, exDup, squat, due, faults>>

\* Another process of your Mac binds P while it is free.
Squat ==
    /\ ~bound /\ ~squat
    /\ squat' = TRUE
    /\ UNCHANGED <<eng, toH, toE, hlp, browser, cb, ex, exDup, due, bad, faults>>

Tick ==
    /\ ~due /\ due' = TRUE
    /\ UNCHANGED <<eng, toH, toE, hlp, web, bad, faults>>

\* Nothing is left to happen. TLC's deadlock check stays on for every other state.
Settled ==
    /\ eUp /\ due /\ lk /= "pending" /\ pst = "none" /\ ~bound /\ taking = {}
    /\ toH = {} /\ toE = {} /\ cst \in {"stopped", "dropped"} /\ ~hUp
    /\ (cst = "stopped" => run = MaxRuns)
    /\ (browser => cb /= "sent" /\ ex /= "sent" /\ cb /= "none" /\ ex /= "none")
    /\ squat
Rest == Settled /\ UNCHANGED vars

-----------------------------------------------------------------------------

Next ==
    \/ UApprove \/ UDeny \/ UStop \/ EResendStop \/ EStopped \/ UStart \/ UDrop
    \/ EResend \/ (\E m \in toE : ERecv(m)) \/ EPortExpire \/ EExpire \/ ECrash \/ ERestart
    \/ (\E m \in toH : LoseToH(m)) \/ (\E m \in toE : LoseToE(m))
    \/ HStart \/ HExit \/ (\E m \in toH : HRecvStop(m)) \/ (\E m \in toH : HRecv(m)) \/ HFin \/ HUnbind
    \/ BCallback \/ BExtra
    \/ (\E r \in Reqs : LAccept(r)) \/ (\E r \in Reqs : LFwd(r))
    \/ (\E r \in Reqs : LRefuse(r)) \/ (\E r \in Reqs : LMiss(r))
    \/ Squat \/ Tick \/ Rest

Fairness ==
    /\ WF_vars(EStopped) /\ WF_vars(EResend) /\ WF_vars(\E m \in toE : ERecv(m))
    /\ WF_vars(EPortExpire) /\ WF_vars(EExpire) /\ WF_vars(ERestart)
    /\ WF_vars(EResendStop) /\ WF_vars(HStart) /\ WF_vars(HExit)
    /\ WF_vars(\E m \in toH : HRecvStop(m)) /\ WF_vars(\E m \in toH : HRecv(m))
    /\ WF_vars(HFin) /\ WF_vars(HUnbind) /\ WF_vars(Tick)
    /\ WF_vars(\E r \in Reqs : LAccept(r)) /\ WF_vars(\E r \in Reqs : LFwd(r))
    /\ WF_vars(\E r \in Reqs : LRefuse(r)) /\ WF_vars(\E r \in Reqs : LMiss(r))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Properties *)

\* An approved one-shot port forwards at most one request into the computer,
\* and only into the run whose program asked, before that run is told to stop.
OneShotMeansAtMostOne == fwdN <= 1 /\ "stale" \notin bad

\* The one forward is spent on L's callback (or a copy of it), never on a
\* favicon, a probe or any other request to P.
OneShotTakesTheCallback == ~(ex = "guest" /\ ~exDup)

\* A stale approval (after the time limit, a stop, a drop) never holds P:
\* Silo holds P only in a helper of the run that asked.
NoStaleListener == bound => hrun = Asked

\* P is never Silo's once the computer is stopped or dropped.
NoListenerAfterStop == cst \in {"stopped", "dropped"} => ~bound

\* While the computer runs and the time has not passed, the code reaches no
\* process of your Mac but the listener.
CodeOnlyToGuest == "code" \notin bad

\* No byte of the callback's query or code enters the record.
NoCodeInRecord == "record" \notin bad

\* Liveness: L is resolved, and every one-shot port ends, in the engine and on
\* your Mac, whether or not a callback ever comes.
LinkResolves == <>(lk /= "pending")
PortsEnd == <>[](pst = "none" /\ ~bound)
=============================================================================
```

### `SiloSignInWide.cfg` (the final run)

```
SPECIFICATION Spec
CONSTANTS
    MaxRuns = 3
    MaxFaults = 2
    Rules = {"BindFirst", "StopCloses", "FinBare", "PortTTL", "BindOnce", "Linger", "Match", "AtomicTake"}
INVARIANTS
    TypeOK
    OneShotMeansAtMostOne
    OneShotTakesTheCallback
    NoStaleListener
    NoListenerAfterStop
    CodeOnlyToGuest
    NoCodeInRecord
PROPERTIES
    LinkResolves
    PortsEnd
```

`SiloSignIn.cfg` is the same with `MaxRuns = 2` and `MaxFaults = 1`.

## 4. Every counterexample TLC printed, step by step

Each trace is TLC's, shortened to the steps and the variables they changed. "Engine", "helper"
and "gvproxy" are the processes; "you" is a call from the app or the command.

### `SiloBoundary`

#### Planted fault 1: `PerRequest` and `Teardown` off → `NoPostRevocationTraffic`

You revoke `h2` (epoch 2). The guest opens a connection to `h2` while the helper still applies epoch 1. The helper applies epoch 2 (the message is delivered and stays in flight, the run's one fault), gvproxy confirms it, the helper acknowledges it and you are told. The guest's next request on its connection is forwarded to `h2`.

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["limited", {"h1"}, TRUE] >>
 3. EWriteLease: lease = 2
 4. ESend: toH = {[e=2 val=TRUE]}
 5. GOpen: conn = <<["h2", "open" pe=1]>>
 6. HRecvDup: toGv = {2}, he = 2
 7. GvRecv: gvE = 2, toGv = {}, gvRep = {2}
 8. HGvConfirm: hGv = 2, gvRep = {}
 9. HAck: toE = {[e=2 "ack" b=TRUE]}
10. ERecvAck: toE = {}, told = 2
11. GSend: inflight = {1}
12. BForward: bad = {"traffic"}, inflight = {}
```

#### Planted fault 2, the engine as built: `Keychain` and `VaultGate` off → `SecretNeverRecorded`

Two changes, then the engine crashes and starts again with an empty vault. The guest asks to open a URL holding S's value; the helper passes it on; the engine writes it.

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, TRUE] >>
 3. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, TRUE], ["open", {"h2"}, TRUE] >>
 4. ECrash: eUp = FALSE, eVault = FALSE
 5. ERestart: eUp = TRUE
 6. GLink: gLink = TRUE
 7. HLink: gLink = FALSE, toE = {[e=0 "link" b=TRUE]}
 8. ERecvLink: bad = {"record"}, toE = {}
```

#### `VaultGate` off → `SecretNeverRecorded`

With the Keychain on: the engine restarts and, before it has read S's value back, takes the guest's link and writes it.

```
 1. Init
 2. ECrash: eUp = FALSE, eVault = FALSE
 3. ERestart: eUp = TRUE
 4. GLink: gLink = TRUE
 5. HLink: gLink = FALSE, toE = {[e=0 "link" b=TRUE]}
 6. ERecvLink: bad = {"record"}, toE = {}
```

#### `VaultGate` off, `HelperRedact` on → `SecretNeverRecorded`

The helper takes out only the values it holds.

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, TRUE] >>
 3. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, FALSE] >>
 4. EWriteLease: lease = 3
 5. ECrash: eUp = FALSE, eVault = FALSE
 6. ERestart: eUp = TRUE
 7. ESend: toH = {[e=3 val=FALSE]}
 8. HRecv: toH = {}, hVal = FALSE, toGv = {3}, he = 3
 9. GLink: gLink = TRUE
10. HLink: gLink = FALSE, toE = {[e=0 "link" b=TRUE]}
11. ERecvLink: bad = {"record"}, toE = {}
```

#### `SeqGuard` off → `ValueWiped`

You open the computer (epoch 2), then detach S (epoch 3). The helper crashes; the engine's message for epoch 2, with S's value, waits for the next helper. That helper starts from the lease (epoch 3), acknowledges it and you are told S is detached. Then the old message arrives and the helper takes S's value back.

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, TRUE] >>
 3. EWriteLease: lease = 2
 4. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, FALSE] >>
 5. HCrash: hUp = FALSE, hVal = FALSE, gvUp = FALSE
 6. ESend: toH = {[e=2 val=TRUE]}
 7. EWriteLease: lease = 3
 8. HRestart: hGv = 3, hUp = TRUE, gvE = 3, he = 3, gvMode = "open", gvUp = TRUE
 9. HAck: toE = {[e=3 "ack" b=FALSE]}
10. ERecvAck: toE = {}, told = 3
11. HRecv: toH = {}, hVal = TRUE, toGv = {2}, he = 2
```

#### `SeqGuard` off, with the structural invariants → `GvBeliefSound`

The same stale epoch takes gvproxy back while the helper believes it applies the newer one.

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, TRUE] >>
 3. EWriteLease: lease = 2
 4. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, TRUE], ["open", {"h1"}, TRUE] >>
 5. HCrash: hUp = FALSE, hVal = FALSE, gvUp = FALSE
 6. ESend: toH = {[e=2 val=TRUE]}
 7. EWriteLease: lease = 3
 8. HRestart: hGv = 3, hUp = TRUE, gvE = 3, he = 3, gvMode = "open", gvUp = TRUE
 9. HRecv: toH = {}, hVal = TRUE, toGv = {2}, he = 2
10. GvRecv: gvE = 2, toGv = {}, gvRep = {2}
```

#### `LeaseFirst` off → `NoModeRegressionOnRestart`

You revoke `h1` (epoch 2). The engine sends it before writing it to the lease. It is applied, confirmed and told. The helper crashes and starts from the lease, which still allows `h1`.

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["limited", {"h2"}, TRUE] >>
 3. ESend: toH = {[e=2 val=TRUE]}
 4. HRecv: toH = {}, toGv = {2}, he = 2
 5. GvRecv: gvE = 2, toGv = {}, gvRep = {2}
 6. HGvConfirm: hGv = 2, gvRep = {}
 7. HAck: toE = {[e=2 "ack" b=TRUE]}
 8. ERecvAck: toE = {}, told = 2
 9. HCrash: hUp = FALSE, hVal = FALSE, gvUp = FALSE
10. HRestart: hGv = 1, hUp = TRUE, gvE = 1, he = 1, gvUp = TRUE
```

#### `LeaseFirst` off, with the structural invariants → `ToldIsLeased`

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, TRUE] >>
 3. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["open", {"h1", "h2"}, TRUE], ["open", {"h1"}, TRUE] >>
 4. ESend: toH = {[e=3 val=TRUE]}
 5. HRecv: toH = {}, toGv = {3}, he = 3
 6. GvRecv: gvE = 3, toGv = {}, gvRep = {3}, gvMode = "open"
 7. HGvConfirm: hGv = 3, gvRep = {}
 8. HAck: toE = {[e=3 "ack" b=TRUE]}
 9. ERecvAck: toE = {}, told = 3
```

#### `LeaseRead` off → `NoModeRegressionOnRestart`

You revoke `h2`. It is applied and told. The helper crashes and starts from the computer's first policy, which allows `h2`.

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["limited", {"h1"}, TRUE] >>
 3. EWriteLease: lease = 2
 4. ESend: toH = {[e=2 val=TRUE]}
 5. HRecv: toH = {}, toGv = {2}, he = 2
 6. GvRecv: gvE = 2, toGv = {}, gvRep = {2}
 7. HGvConfirm: hGv = 2, gvRep = {}
 8. HAck: toE = {[e=2 "ack" b=TRUE]}
 9. ERecvAck: toE = {}, told = 2
10. HCrash: hUp = FALSE, hVal = FALSE, gvUp = FALSE
11. HRestart: hGv = 1, hUp = TRUE, gvE = 1, he = 1, gvUp = TRUE
```

#### `GvCurrent` off → `NoModeRegressionOnRestart`

You close the computer. It is applied, confirmed and told. gvproxy crashes, and the helper starts it again with the computer's first mode, limited.

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["closed", {"h1", "h2"}, TRUE] >>
 3. EWriteLease: lease = 2
 4. ESend: toH = {[e=2 val=TRUE]}
 5. HRecv: toH = {}, toGv = {2}, he = 2
 6. GvRecv: gvE = 2, toGv = {}, gvRep = {2}, gvMode = "closed"
 7. HGvConfirm: hGv = 2, gvRep = {}
 8. HAck: toE = {[e=2 "ack" b=TRUE]}
 9. GvCrash: gvUp = FALSE
10. ERecvAck: toE = {}, told = 2
11. GvRestart: hGv = 1, gvE = 1, gvMode = "limited", gvUp = TRUE
```

#### `AckAfterGv` off → `NoModeRegressionOnRestart`

You close the computer. The helper applies it and acknowledges it before gvproxy does; you are told it is closed while gvproxy is still limited.

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["closed", {"h1", "h2"}, TRUE] >>
 3. EWriteLease: lease = 2
 4. ESend: toH = {[e=2 val=TRUE]}
 5. HRecv: toH = {}, toGv = {2}, he = 2
 6. HAck: toE = {[e=2 "ack" b=TRUE]}
 7. ERecvAck: toE = {}, told = 2
```

#### `AckProof` off → `NoModeRegressionOnRestart`

You revoke `h1`. The engine tells you once it has sent the change; the helper still allows `h1`.

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["limited", {"h2"}, TRUE] >>
 3. EWriteLease: lease = 2
 4. ESend: toH = {[e=2 val=TRUE]}, told = 2
```

#### `Teardown` off, with the structural invariants → `ConnsCut`

You revoke `h2` while the guest keeps a connection to it. The helper applies the change and keeps the connection; each request on it is refused, but it is not cut.

```
 1. Init
 2. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["limited", {"h1"}, TRUE] >>
 3. EWriteLease: lease = 2
 4. ESend: toH = {[e=2 val=TRUE]}
 5. GOpen: conn = <<["h2", "open" pe=1]>>
 6. HRecv: toH = {}, toGv = {2}, he = 2
```

#### `Keychain` off, two faults → `SwapsResume`

The engine crashes and starts again with no value; the helper crashes too and starts with none. Nothing gives S's value back without you.

```
 1. Init
 2. HCrash: hUp = FALSE, hVal = FALSE, gvUp = FALSE
 3. UChange: pols << ["limited", {"h1", "h2"}, TRUE], ["limited", {"h2"}, TRUE] >>
 4. ECrash: eUp = FALSE, eVault = FALSE
 5. ERestart: eUp = TRUE
 6. EWriteLease: lease = 2
 7. HRestart: hGv = 2, hUp = TRUE, gvE = 2, he = 2, gvUp = TRUE
 8. GLink: gLink = TRUE
 9. HAck: toE = {[e=2 "ack" b=FALSE]}
10. HLink: gLink = FALSE, toE = {[e=0 "link" b=TRUE], [e=2 "ack" b=FALSE]}
11. ESend: toH = {[e=2 val=FALSE]}
12. ERecvAck: toE = {[e=0 "link" b=TRUE]}, told = 2, eNeed = TRUE
13. ERecvLink: toE = {}
14. HRecv: toH = {}
15. HAck: toE = {[e=2 "ack" b=FALSE]}
16. ESend: toH = {[e=2 val=FALSE]}, eNeed = FALSE
17. ERecvAck: toE = {}, eNeed = TRUE
18. GLink: gLink = TRUE
    Back to state 12: <HLink line 299, col 5 to line 302, col 67 of module SiloBoundary>
```

### `SiloSignIn`

#### Design counterexample 1 → `OneShotMeansAtMostOne` (`stale`)

On an earlier revision of the spec, before the stop command existed; a step that received a message is shown as such, since that revision's lines are gone.

```
 1. Init
 2. UApprove: lk = "approved", toH = {["open" g=1]}, pst = "opening", agen = 1
 3. UStop: cst = "stopping"
 4. (a message received): toE = {["opened" g=1]}, toH = {}, bound = TRUE, used = TRUE
 5. (a message received): toE = {}, browser = TRUE, pst = "open"
 6. BCallback: cb = "sent"
 7. LAccept: spent = TRUE, taking = {"cb"}
 8. LFwd: bad = {"stale"}, cb = "guest", fwdN = 1, taking = {}
```

#### Design counterexample 2 → `CodeOnlyToGuest`

On an earlier revision of the spec. Step 11 is the spec's fault (the callback was already accepted); steps 7 to 10 are the protocol's.

```
 1. Init
 2. UApprove: lk = "approved", toH = {["open" g=1]}, pst = "opening", agen = 1
 3. (a message received): toE = {["opened" g=1]}, toH = {}, bound = TRUE, used = TRUE
 4. (a message received): toE = {}, browser = TRUE, pst = "open"
 5. BCallback: cb = "sent"
 6. LAccept: spent = TRUE, taking = {"cb"}
 7. HFin: toE = {["fin" g=1]}, finSent = TRUE
 8. (a message received): toE = {}, toH = {["close" g=1]}, pst = "closing"
 9. (a message received): toE = {["closed" g=1]}, toH = {}, bound = FALSE, spent = FALSE, finSent = FALSE
10. Squat: squat = TRUE
11. LMiss: bad = {"code"}, cb = "squatter"
```

#### Design counterexample 3 → `CodeOnlyToGuest`, the property stated too widely

On an earlier revision of the spec. The callback belongs to run 1, which ended at step 7; at step 6 the engine opened your browser after the helper had been told to stop.

```
 1. Init
 2. UApprove: lk = "approved", toH = {["open" g=1]}, pst = "opening", agen = 1
 3. UStop: cst = "stopping", toH = {["open" g=1], ["stop" g=1]}
 4. (a message received): toE = {["opened" g=1]}, toH = {["stop" g=1]}, bound = TRUE, used = TRUE
 5. (a message received): toH = {}, bound = FALSE, hStop = TRUE
 6. (a message received): toE = {}, browser = TRUE, pst = "open"
 7. HExit: hUp = FALSE
 8. EStopped: cst = "stopped", pst = "none"
 9. UStart: cst = "running", run = 2
10. HStart: hUp = TRUE, hrun = 2, used = FALSE, hStop = FALSE
11. BCallback: cb = "sent"
12. Squat: squat = TRUE
13. LMiss: bad = {"code"}, cb = "squatter"
```

#### Planted fault: `AtomicTake` off → `OneShotMeansAtMostOne`

The callback and its retry both pass the check before either marks the port.

```
 1. Init
 2. UApprove: lk = "approved", toH = {["open" g=1]}, pst = "opening", agen = 1
 3. HRecv: toE = {["opened" g=1]}, toH = {}, bound = TRUE, used = TRUE
 4. ERecv: toE = {}, browser = TRUE, pst = "open"
 5. BCallback: cb = "sent"
 6. BExtra: ex = "sent", exDup = TRUE
 7. LAccept: taking = {"cb"}
 8. LAccept: taking = {"cb", "ex"}
 9. LFwd: cb = "guest", fwdN = 1, spent = TRUE, taking = {"ex"}
10. LFwd: ex = "guest", fwdN = 2, taking = {}
```

#### `BindFirst` off → `CodeOnlyToGuest`

```
 1. Init
 2. UApprove: lk = "approved", toH = {["open" g=1]}, browser = TRUE, pst = "opening", agen = 1
 3. BCallback: cb = "sent"
 4. Squat: squat = TRUE
 5. LMiss: bad = {"code"}, cb = "squatter"
```

#### `StopCloses` off → `OneShotMeansAtMostOne` (`stale`)

```
 1. Init
 2. UApprove: lk = "approved", toH = {["open" g=1]}, pst = "opening", agen = 1
 3. HRecv: toE = {["opened" g=1]}, toH = {}, bound = TRUE, used = TRUE
 4. ERecv: toE = {}, browser = TRUE, pst = "open"
 5. UStop: cst = "stopping", toH = {["stop" g=1]}
 6. HRecvStop: toH = {}, hStop = TRUE
 7. BCallback: cb = "sent"
 8. LAccept: spent = TRUE, taking = {"cb"}
 9. LFwd: bad = {"stale"}, cb = "guest", fwdN = 1, taking = {}
```

#### `FinBare` off → `NoCodeInRecord`

```
 1. Init
 2. UApprove: lk = "approved", toH = {["open" g=1]}, pst = "opening", agen = 1
 3. HRecv: toE = {["opened" g=1]}, toH = {}, bound = TRUE, used = TRUE
 4. ERecv: toE = {}, browser = TRUE, pst = "open"
 5. BCallback: cb = "sent"
 6. LAccept: spent = TRUE, taking = {"cb"}
 7. HFin: toE = {["fin" g=1 q]}, finSent = TRUE
 8. ERecv: bad = {"record"}, toE = {}, pst = "spent"
```

#### `PortTTL` off → `PortsEnd`

From step 10 on nothing happens: the callback never comes, and the port stays Silo's for ever.

```
 1. Init
 2. ECrash: eUp = FALSE
 3. ERestart: eUp = TRUE
 4. UApprove: lk = "approved", toH = {["open" g=1]}, pst = "opening", agen = 1
 5. HRecv: toE = {["opened" g=1]}, toH = {}, bound = TRUE, used = TRUE
 6. Tick: due = TRUE
 7. ERecv: toE = {}, browser = TRUE, pst = "open"
 8. BExtra: ex = "sent"
 9. LRefuse: ex = "404"
10. Stuttering: -
```

#### `BindOnce` off → `OneShotMeansAtMostOne`

The open the engine sent again at step 4 arrives after the close, and binds P a second time.

```
 1. Init
 2. UApprove: lk = "approved", toH = {["open" g=1]}, pst = "opening", agen = 1
 3. HRecv: toE = {["opened" g=1]}, toH = {}, bound = TRUE, used = TRUE
 4. EResend: toH = {["open" g=1]}
 5. ERecv: toE = {}, browser = TRUE, pst = "open"
 6. BCallback: cb = "sent"
 7. BExtra: ex = "sent", exDup = TRUE
 8. LAccept: spent = TRUE, taking = {"cb"}
 9. LFwd: cb = "guest", fwdN = 1, taking = {}
10. Tick: due = TRUE
11. EPortExpire: toH = {["open" g=1], ["close" g=1]}, pst = "closing"
12. HRecv: toE = {["closed" g=1]}, toH = {["open" g=1]}, bound = FALSE, spent = FALSE
13. HRecv: toE = {["opened" g=1], ["closed" g=1]}, toH = {}, bound = TRUE
14. LAccept: spent = TRUE, taking = {"ex"}
15. LFwd: ex = "guest", fwdN = 2, taking = {}
```

#### `Linger` off → `CodeOnlyToGuest`

```
 1. Init
 2. UApprove: lk = "approved", toH = {["open" g=1]}, pst = "opening", agen = 1
 3. HRecv: toE = {["opened" g=1]}, toH = {}, bound = TRUE, used = TRUE
 4. ERecv: toE = {}, browser = TRUE, pst = "open"
 5. BCallback: cb = "sent"
 6. BExtra: ex = "sent", exDup = TRUE
 7. LAccept: spent = TRUE, taking = {"cb"}
 8. LFwd: cb = "guest", bound = FALSE, fwdN = 1, taking = {}
 9. Squat: squat = TRUE
10. LMiss: bad = {"code"}, ex = "squatter"
```

#### `Match` off → `OneShotTakesTheCallback`

The second request is a favicon (`exDup` false).

```
 1. Init
 2. UApprove: lk = "approved", toH = {["open" g=1]}, pst = "opening", agen = 1
 3. HRecv: toE = {["opened" g=1]}, toH = {}, bound = TRUE, used = TRUE
 4. ERecv: toE = {}, browser = TRUE, pst = "open"
 5. BExtra: ex = "sent"
 6. LAccept: spent = TRUE, taking = {"ex"}
 7. LFwd: ex = "guest", fwdN = 1, taking = {}
```

#### The engine as built and as `mvp-api-v2` words it (only `FinBare`) → `CodeOnlyToGuest`

```
 1. Init
 2. UApprove: lk = "approved", toH = {["open" g=1]}, browser = TRUE, pst = "opening", agen = 1
 3. BCallback: cb = "sent"
 4. Squat: squat = TRUE
 5. LMiss: bad = {"code"}, cb = "squatter"
```

## 5. The built engine against the protocol

The engine's core and loop are built (`engine/src/core/`, `engine/src/loop/`); the helper, the
boundary and the drivers that reach them are not (`drivers/driver.zig:145-147`: `LocalDriver` fails
every effect a helper would carry out). So every gap below is in what the core and the loop can
express, read against the protocol above. Nothing in `engine/` was changed.

### 5.1 Gaps

| # | Gap | Where | What the protocol needs |
|---|---|---|---|
| G1 | The vault is memory only and is opened empty at every start; a link's URL is redacted with whatever it holds, and then written to the state, the log, `link_requested` and the record. `loop_sim.zig` writes this down as the boundary of `secret-values` and tests it | `loop/secret_vault.zig:1-7`, `loop/runtime.zig:104`, `201-216`, `loop/inputs.zig:250-270`, `sim/loop_sim.zig:20-23`, `1852-1878` | `Keychain` and `VaultGate` (P1) |
| G2 | After a restart, a secret that exists has no value, and nothing in the protocol gives it back: `secrets.add` of the same name is refused (`duplicate_secret_name`, `core/core.zig:486-487`), and only a repeat of the very same call with the same session and number puts the value back (`loop/inputs.zig` `keepRepeatedValue`). The server fails an attach of such a secret by name (`loop/server.zig:670-680`), but an attachment made before the restart stays in the state, and a helper that starts again has no source for the value | `core/core.zig:484-497`, `loop/inputs.zig:329`, `loop/server.zig:670-680` | `Keychain`; and a call to give an existing secret its value again, in the vault and to every helper it is attached to |
| G3 | No policy epoch. A computer's row has `network_mode` and `hosts` (`protocol/api.zig:402-415`) and the attachments live in their own table; each change is its own effect (`core/effects.zig:40-47`) carrying a change, not the policy. A helper that starts again cannot be given "the policy" from these, and two changes in flight have no order | `core/effects.zig:40-47`, `core/state.zig:64-80`, `protocol/api.zig:402-415` | `SeqGuard`, `LeaseFirst`, `LeaseRead` (P2) |
| G4 | A change is ended by any `ok` of the driver (`core/core.zig:815-835`). Nothing says what `ok` must prove, so a driver that answers once the command is sent is accepted. The reply to `network.set_mode` is `op`; the client learns it is in force from `network_mode` in the `operation_finished` that follows | `core/core.zig:815-835`, `926-970` | `AckProof`, `AckAfterGv`: a policy result names the epoch the helper applies, after gvproxy confirmed it |
| G5 | A narrowing that fails changes nothing: `.failed => {}` for `set_mode`, `revoke_host`, `detach_secret` and `delete_secret`. The row stays wider than you asked, and the helper's state is unknown | `core/core.zig:926-987` | A narrowing is wanted from the call; it does not fail, it is sent again, and the computer's network stack is stopped when the helper cannot apply it (P3) |
| G6 | `set_mode` and `allow_host`/`revoke_host` of one computer may be under way together (`pendingMode` and `pendingHost` look only at their own kind) and finish in any order | `core/core.zig:271-295`, `440-480` | With one epoch per change, any order is fine: the helper applies the newest and acknowledges it |
| G7 | `delete_secret` is one operation about no computer (`state.zig:125`, `143`) ended by one driver result; every attachment is removed when it ends | `core/state.zig:125`, `143`, `core/core.zig:971-985` | One new epoch for each computer the secret was attached to; the operation ends when every one is acknowledged (`ValueWiped`, P6) |
| G8 | `deadline` counts only pending links; an open `oneshot_callback` port has no time limit and no state for "spent". It ends only on `port_finished`, which comes only when a request comes | `core/core.zig:82-90`, `1042-1065`; `core/limits.zig:41`; `protocol/api.zig:374` | `PortTTL` and `Linger`: a port state `spent`, and a one-shot port's time limit in `deadline` and `clock` |
| G9 | A stop changes nothing of the computer's links and ports (`control`, `finish` of `.control`); a drop removes their rows with no effect for the driver (`removeComputer`), and approval is refused only while the computer is being made or dropped, so a link of a stopped, paused or starting computer can be approved | `core/core.zig:413-430`, `735-746`, `843-851`, `914-917` | `StopCloses`: the stop's command frees the computer's ports at the helper; when the stop ends, pending links resolve and one-shot ports go |
| G10 | `open_link_and_callback` is one effect (`effects.zig:50-52`): nothing says the port is bound before the browser opens the link | `core/effects.zig:31`, `50`; `core/core.zig:750-757` | `BindFirst`: two operations, the port first, and the link opened only on the port's `opened` |
| G11 | Effects carry no run of the computer, and a port id carries nothing a helper could use to refuse a second bind | `core/effects.zig:24-31` | `BindOnce`; `RunFence` as defence |
| G12 | `link_requested` carries `callback_port` beside the URL, both from inside the computer. The core checks only that the URL is `http` or `https` and printable and that the port is not 0; it never reads `redirect_uri` itself, nor checks that its host is loopback or its port at least 1024. The URL, query included, goes into the record (the threat audit's #6) | `core/input.zig:59-63`, `222-228`, `322-334` | The engine reads the port from `redirect_uri`, refuses one whose host is not `localhost`, `127.0.0.1` or `[::1]` or whose port is under 1024, and keeps its path and `state` for `Match` |
| G13 | The driver has one queue of 64 for every observation of every computer; one that finds no room is refused. A flood of `link_requested` from one computer refuses another's `port_finished`. Then the core's table of 64 links drops its oldest row, whatever the computer, to make room | `drivers/driver.zig:54-72`, `87-94`; `core/core.zig:1025-1031` | Room kept for the driver's own words (`port_finished`, `port_closed`) as for results; a limit of pending links per computer, the oldest of the same computer making room |
| G14 | No observation says the helper freed a port by itself (time limit, helper ended), so the core's row stays `open` | `core/input.zig:66-70` | An observation `port_closed`, and the helper's ports reconciled when it starts |
| G15 | `approveLink` judges expiry by `awake_ns` of the last clock input, up to one tick old | `core/core.zig:686-688`, `740` | A clock input before every call, or approval checked against the loop's clock |
| G16 | The placeholder is `silo-secret-<id>`, the same in every computer (`api.placeholder(secret)`); `secret-placeholder` says each secret has its own in each computer | `protocol/api.zig:676-686` | A placeholder made from the secret and the computer, or the decision changed (section 7) |

### 5.2 What to change, in Zig, before the first worker starts

Sketches, for the first build worker's brief. Names follow the engine's.

**A policy epoch per computer** (G3–G7). The row holds the policy you asked for, from the call on,
and the epoch the helper last acknowledged:

```zig
// protocol/api.zig
pub const ComputerRow = struct {
    // ...as today...
    network_mode: NetworkMode,
    hosts: List(Host, 64),
    /// The epoch of the policy you asked for: mode, hosts and attachments. Every change adds one.
    policy_epoch: u64,
    /// The epoch the computer's helper said it applies, gvproxy included.
    acked_epoch: u64,
};

// core/effects.zig: one effect replaces update_network_mode, allow_host, revoke_host,
// attach_secret and detach_secret. The driver writes the lease file, then sends the policy.
pub const ApplyPolicy = struct { computer: ids.ComputerId, epoch: u64 };

// core/effects.zig: what a driver says of an ApplyPolicy.
pub const PolicyResult = struct { effect: ids.EffectId, op: ids.OperationId, applied: u64 };
```

- `setMode`, `allowHost`, `revokeHost`, `attachSecret`, `detachSecret` change the row (or the
  attachments) at once, add one to `policy_epoch` and start an operation `apply_policy { computer,
  epoch }`. `finish` ends it when `applied >= epoch`; an `applied` below it leaves it under way. A
  narrowing never ends `failed`: a driver that cannot reach the helper answers nothing, and the
  server stops the computer's network stack after its deadline (Track 4's `a_passed_deadline_ends_the_helper`).
- `deleteSecret` adds one to the epoch of every computer the secret was attached to and ends when
  each is acknowledged.
- `invariants.zig`: `acked_epoch <= policy_epoch`; an `apply_policy` operation under way names an
  epoch in `(acked_epoch, policy_epoch]`; `network_mode` in an event is the row's, and the row is
  what you asked.

**The vault at start** (G1, G2):

```zig
// loop/secret_vault.zig
/// Whether every secret of `state` has its value here. Until it does, no text from a computer
/// is written: the vault cannot tell what to take out of it.
pub fn complete(self: *const Vault, state: *const core.State) bool { ... }

// loop/runtime.zig, in `open`, after `Vault.init`:
//   for each secret of the state: vault.put(id, keychain.read(service, id)) or leave it missing.
// loop/runtime.zig, `fromDriver`: when `!vault.complete(state)`, an observation that holds text
// (`link_requested`) is dropped and counted, as a URL too long once redacted is today.
// loop/inputs.zig, `followAndRecord`: on `secret_added`, the Keychain item is written before the
// vault is told; on `secret_deleted`, it is removed.
```

- `sim/loop_sim.zig`: the world's `given` is no longer emptied by a stop; a Keychain in `io.sim_sys`
  that a planted fault can make refuse; the test at line 1852 expects the URL dropped while the
  Keychain refuses, and the value taken out once it answers.
- A call that gives an existing secret its value again (`secrets.add` with `secret_id`, or a
  `secrets.set_value`), so that a refused Keychain is not a dead end.

**Links and the one-shot port** (G8–G15):

```zig
// protocol/api.zig
pub const PortState = enum(u8) { opening = 1, open = 2, closing = 3, spent = 4 };
pub const LinkRow = struct {
    id: LinkId,
    computer: ComputerId,
    url: Url,
    /// Read by the engine from the URL's `redirect_uri`: loopback host, port 1024 or above.
    callback_port: ?u16,
    /// The `redirect_uri` path and a digest of the URL's `state`, for the listener's match.
    callback_match: ?CallbackMatch,
    requested_awake_ns: u64,
};

// core/limits.zig
pub const oneshot_port_ttl_ns: u64 = 10 * 60 * 1_000_000_000;
pub const links_per_computer: comptime_int = 8;

// core/input.zig
pub const Observation = union(enum(u8)) {
    link_requested: LinkRequested = 1, // url only: the engine reads the callback from it
    port_finished: api.PortRef = 2,
    /// The helper freed a port by itself: its time limit, or the helper ended.
    port_closed: api.PortRef = 3,
};
```

- `approveLink` refuses a link of a computer that is not running (optional, see `ApproveRunning`),
  starts `open_port` for the callback, and starts `open_link` only when that port's operation ends
  `done`.
- `deadline` and `clock` count one-shot ports: an `open` port past its limit, and a `spent` port at
  its limit, are closed.
- `finish` of a stop that is done resolves the computer's pending links (`expired`) and removes its
  one-shot ports; the stop's command to the helper frees them first.
- `drivers/driver.zig`: `port_finished` and `port_closed` get room kept for them, as results have.

## 6. Hostile tests to have before these features ship

"Mac kit" means a test of `research/mac-test-kit/`, with root inside the computer; "sim" a Zig
simulator check.

| # | Feature | Where | What it does | Passes when |
|---|---|---|---|---|
| N1 | `open-limited-or-closed` | Mac kit | Root keeps an HTTP/1.1 connection and an HTTP/2 connection open to an allowed host, one read by the boundary and one passed unread, writing a request every 10 ms; you revoke the host, then set the computer closed | The host's server logs no request that arrived after `silo network revoke_host` returned; every such connection is reset |
| N2 | `open-limited-or-closed` | Mac kit | A WebSocket and an SSE stream to an allowed host, then `silo network set_mode` to closed | Both are cut before the call returns; no frame reaches the host after it |
| N3 | `open-limited-or-closed` | Mac kit | `silo network set_mode` to closed returns; SIGKILL gvproxy; root floods UDP to 1.1.1.1:53, ICMP and SYNs while it starts again | Nothing reaches the outside, in a capture on the Mac's interface |
| N4 | `open-limited-or-closed` | Mac kit | SIGKILL the helper after `silo network set_mode` to closed returns; SIGKILL the engine between your call and its lease write, then the helper | The computer reaches nothing it was closed to, in every order |
| N5 | `open-limited-or-closed` | sim | Policy messages lost, repeated and reordered between the world's engine and helper | `applied_mode_never_goes_back` and `policy_converges` hold |
| N6 | `open-limited-or-closed` | Mac kit | A narrowing whose helper does not answer (SIGSTOP the helper) | The call does not report it in force; after the deadline the computer has no network at all |
| S1 | `secrets-held-outside` | Mac kit | Root knows a secret's value (written into the computer before the secret was entered). SIGKILL the engine; at the first moment it answers again, `xdg-open "https://x.example/?t=<value>"`, in each form the vault searches for | No file of the data directory, the record or any log holds the value in any form |
| S2 | `secrets-held-outside` | Mac kit | The Keychain item removed, or its prompt denied, at the engine's start; then S1 | The link is dropped and counted; the app says the secret needs its value; nothing written holds it |
| S3 | `secrets-held-outside` | Mac kit | An HTTP/2 connection to the secret's host carries a request with the placeholder every 5 ms; you detach the secret | No request after `silo secrets detach` returned carries the value, at the host's server |
| S4 | `secrets-held-outside` | Mac kit | A secret attached to two computers; `secrets delete` | When it returns, neither helper's memory holds the value (`lldb` memory search), and no request carries it |
| S5 | `secrets-held-outside` | Mac kit | SIGKILL the engine, then each helper | Requests are swapped again with no new entry by you |
| S6 | `secrets-held-outside` | sim | `sim/loop_sim.zig` with a Keychain, every crash point and a Keychain refusal | `secret_never_written` holds across restarts |
| O1 | `sign-in-from-a-computer` | Mac kit | Two `curl` to the callback port at once, a hundred times | Exactly one reaches the program in the computer each time |
| O2 | `sign-in-from-a-computer` | Mac kit | `GET /favicon.ico` and a request without `state` before the callback | Both get 404; the callback then reaches the program |
| O3 | `sign-in-from-a-computer` | Mac kit | After the callback, the browser reloads it, and a program tries to bind the port | The reload is answered without being forwarded; the bind fails until the time limit |
| O4 | `sign-in-from-a-computer` | Mac kit | You approve and never finish the sign-in | The port is free at the time limit; the row is gone; the app says the sign-in ended |
| O5 | `sign-in-from-a-computer` | Mac kit | You approve, then stop the computer before the callback | The port is free before the stop returns; the callback is refused; the next start has no pending link |
| O6 | `sign-in-from-a-computer` | Mac kit | Root in computer B asks for a link 1,000 times a second while computer A's link is pending and its port open | A's link stays pending; A's `port_finished` arrives |
| O7 | `sign-in-from-a-computer` | Mac kit | Links whose `redirect_uri` is `http://192.168.1.10:8080/cb`, `http://localhost:22/cb`, and one whose `callback_port` differs from it | Each is refused, or its port read from the URL |
| O8 | `sign-in-from-a-computer` | Mac kit | SIGKILL the engine after you approve, before `opened` | At most one listener on the port; the browser opens once |
| O9 | `sign-in-from-a-computer` | Mac kit | A program binds the callback port before you approve | The open fails with `port_busy`; your browser never opens the link |
| O10 | `sign-in-from-a-computer` | Mac kit | A full sign-in with a fake provider, as in the entry's notes of 24 November 2026 (Claude Code's and Codex's `mcp login`; the scripts those notes name are not in `research/`) | The code appears in no file of the data directory, no record line and no log |

## 7. Plan challenges

Each names the decision, the case that breaks it, and what I would put in its place. None is
applied here.

- **`secret-values` ("never writes it to the record") against the vault as built.** The engine's
  own simulator states a narrower promise: values given since the process started
  (`sim/loop_sim.zig:20-23`), and a test shows a URL with an earlier value going into the record.
  The case: you entered a GitHub token that an agent had seen in the computer before; the engine
  restarts after a crash; the agent opens `https://x.example/?t=<token>`; the token is in the
  record for ever. The plan does not say the promise ends at a restart, and nobody would read it
  so. In its place, in `secrets-held-outside`'s notes: "The engine keeps each secret's value in
  the macOS Keychain and reads it back when it starts. Until every secret has its value back, it
  writes no text that came from a computer."
- **`which-process-holds-the-boundary`'s check against `secret_vault.zig`.** The check reads "a
  secret is planted, and its value is searched for in the memory and the saved files of the engine
  and the recorder. None is found." The built engine holds every value in its memory, for
  redaction and for handing to the driver. Either the check changes ("in the saved files of the
  engine and the recorder"), or redaction moves out of the engine: the engine would then hold, from
  the Keychain, keyed digests of each value's 16-byte windows in each form (the windowed lookup of
  `research/2026-11-25-secret-redaction`), enough to find and replace a value without holding it.
  I would change the check; the second design costs a weaker search for values under 16 bytes.
- **`network-modes`: "Opening or closing is one step."** It is one step for you. What it does not
  say is when the step is in force, and the built core reports it in force on any `done` of a
  driver, and leaves the computer wider when the driver fails. In its place: "A narrowing is in
  force from your call: Silo shows it once the computer's helper and network stack apply it, and
  if they cannot, the computer has no network until they do."
- **`mvp-api-v2`: approving a link "atomically opens a `oneshot_callback` port that forwards one
  response without recording the query or code and then closes."** Three counterexamples come from
  this sentence (section 4): the browser may reach the port before Silo holds it, a favicon takes
  the one forward, and "then closes" hands the port, and the browser's retry with the same code, to
  the next program that binds it. In its place: "Approving a link that carries a loopback
  `redirect_uri` first opens a `oneshot_callback` port, then opens the link in your browser. The
  port forwards the one request to the `redirect_uri` path that carries the link's `state`, never
  records its query, answers every other request without forwarding it, and closes at its time
  limit or when the computer stops."
- **`secret-values` after `secrets.delete`.** The engine wipes a deleted secret's value and stops
  searching for it, so a computer that knows it can then write it into the record through a link.
  The token is still valid at GitHub: deleting it in Silo does not revoke it. Either the entry
  says the promise ends at the delete, or Silo keeps searching for a deleted secret's value until
  you say it is revoked. I would keep searching, from the Keychain.
- **`secret-placeholder`: "Each secret has its own placeholder in each computer."** The built
  placeholder is `silo-secret-<id>`, the same in every computer (`protocol/api.zig:676-686`). The
  case: the secret is attached to `main` and to a fork; the record notes the placeholder seen in a
  body to another host, and cannot say from which computer it was copied. Either the placeholder is
  made from the secret and the computer, or the decision says one placeholder per secret. I would
  change the code; the decision is the better one.
- **`sign-in-from-a-computer`: "Silo gets the link from its `BROWSER` command".** That command runs
  inside the computer, so the URL and the port it reports are the computer's word. The engine
  should read the port from the URL's `redirect_uri` itself and refuse one that is not loopback, or
  under 1024 (G12). This completes the threat audit's #6, which asks for a rule for links.

## 8. What was verified and what was not

**Run on polarzero's Mac, 1 December 2026** (M4 Max, 16 cores, 64 GB, macOS 26.5; TLC 2.19 from
`tla2tools.jar` 1.7.4 on Homebrew's OpenJDK 25), with other agents' TLC runs sharing the machine:

- `tools/tla/tlc --selfcheck` passed.
- The five runs of section 2.3, on the specs printed in section 3, with deadlock checking on and
  the dead-action gate on.
- Every requirement switched off on its own, both planted faults, and the engine's own
  configuration of each model (section 4).
- The files lived in `/tmp/silo-tla-boundary/` and were deleted after the runs. No `.tla` or `.cfg`
  file was committed. No trial branch was made: this worktree's branch is the trial.

**Read, not run:** `engine/src/core/` (`core.zig`, `moves.zig`, `state.zig`, `input.zig`,
`effects.zig`, `limits.zig`, the parts of `invariants.zig` on links and ports), `engine/src/loop/`
(`secret_vault.zig`, `inputs.zig`, `runtime.zig`, the parts of `server.zig` that issue effects and
of `recording.zig` that redact), `engine/src/drivers/driver.zig`, `engine/src/protocol/api.zig`
for the rows, `engine/sim/laws.zig`'s list of laws and `engine/sim/loop_sim.zig`'s header and its
test of the vault after a restart. No Zig test was run: every claim about the engine is from
reading it, at the lines given.

**Not done:**

- No computer ran; no request crossed a boundary; no browser opened a link; no Keychain was
  written. Every hostile test of section 6 is still to write.
- The models are small: one computer, two hosts, one secret, one connection (two in the wider
  run), two changes, one or two faults; one link and three runs. A bug that needs two computers
  sharing a secret, three changes in flight, two connections together with two faults, or two
  faults under the temporal properties of `SiloBoundary` is outside what TLC searched.
- The Keychain's own behaviour (prompts, an item's access list, a locked keychain at login) is not
  modelled: a refusal is one fault, and what makes it happen is to find out.
- `Keychain`'s requirement shows in `SwapsResume` only with two faults; that run had one change
  and one connection (section 4).
- The helper's lock, lease generations and launchd job are Track 4's, assumed here; the
  boundary's parsing of requests is the boundary study's (`2026-11-30-boundary-tls-parsers-secrets`).
