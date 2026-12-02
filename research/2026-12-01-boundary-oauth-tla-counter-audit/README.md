# Network modes, secrets and the sign-in callback: Wave 2D's protocol models attacked

An agent's work, 1 December 2026 (the last runs ended after midnight), for polarzero. Wave 2D
checked three MVP features with TLC before their build: `open-limited-or-closed`,
`secrets-held-outside` and `sign-in-from-a-computer`. Its report is
`research/2026-12-01-boundary-secrets-links-tla-and-audit/README.md` on the branch
`audit/boundary-secret-oauth-protocol` (commit `de84a3cf9`), not yet on `main`. It has two models:
`SiloBoundary` (one computer's network policy and one secret) and `SiloSignIn` (one link and its
one-shot callback port).

This report tries to break those two models where they are simpler than a Mac:

- two computers that share one engine, one secret and one Keychain;
- a Keychain that is locked for a while, or has lost an item;
- the engine's saved state lost, and its ids handed out again from 1, then put back from a backup
  (Wave 2H's C3, `research/2026-12-01-linux-vm-tla-counter-audit/`, applied to secrets);
- the two addresses `localhost` names on a Mac, `127.0.0.1` and `::1`;
- a computer restored while a sign-in waits;
- liveness properties that also hold for a protocol that never does its job (Wave 2H's C4);
- steps a crash can fall between.

Some attacks run on Wave 2D's specs as they are, with a property added. The others need state
Wave 2D's models do not have, so two new models widen them: `SiloBoundaryV2` (the secrets half of
`SiloBoundary`, with two computers, the Keychain and two histories) and `SiloSignInV2`
(`SiloSignIn` with two addresses, a restore, other programs and another computer on the port).
Their final runs have every rule on (section 3).

It changes no verdict and writes nothing in `plan/` or `engine/`. No `.tla` or `.cfg` file is in
the repository: the specs and configurations are printed in section 3.6.

Three names are used throughout. **Wave 2D** is the report above and its two models. A
**requirement** is one rule of a protocol, named so that a run can switch it off; a rule left out
is the fault it prevents (Wave 2D's convention). A **history** is the engine's state from its
first start on an empty `engine/` folder; the engine starts a new one when it finds no saved
state, and its counters, secret ids among them, start again at 1
(`engine/src/loop/store.zig:288-296`).

## 1. Verdict

Wave 2D's rules hold where its models reach. Its two final runs were reproduced with the same
numbers (section 3.2). The per-computer rules for the policy (`SeqGuard`, `LeaseFirst`,
`LeaseRead`, `AckProof`) also hold with two computers sharing one secret, a delete reaching both,
one helper down during the delete, and the secret detached from one computer while still
attached to the other. Its `Match` also keeps one computer's code out of another computer's
listener on the same port.

Each attack, in one line:

| Attack | Result |
|---|---|
| Two computers sharing one secret: delete while one helper is down, detach from one while the other keeps it | Wave 2D's per-computer rules hold (section 2.11). The record does not: K1 |
| A Keychain locked for a while | Holds if the engine tries a refused read again and links wait (SA6, SA8). With Wave 2D's drop, links are lost meanwhile: K5 |
| A Keychain item missing, removed by you or never written | Wave 2D's order of writes makes one by itself after a crash, and nothing asks you for it: K2 |
| A new history handing out secret ids from 1 again, and `engine/` put back | One secret's value sent to another's host: K3. A lost history's values no longer searched: K4 |
| `127.0.0.1` and `::1` | Another program gets the code: L1, measured |
| A restore while a sign-in waits | The callback goes into a guest whose program is gone: L2 |
| Liveness that holds when nothing works | Both of Wave 2D's models: K6, L4 |
| Steps a crash can fall between | `secrets.add`: K2. The lease write and the send, which Wave 2D already splits, hold. Cutting connections can be split from applying a policy, since `PerRequest` refuses each request on the applied policy (reasoned) |

Ten things break. Each needs a line in the first build worker's brief.

| # | What breaks | Shown by | Severity | Fix |
|---|---|---|---|---|
| K1 | A deleted secret's value goes into the record. Wave 2D's `SecretNeverRecorded` exempts a secret that no longer exists, so its run could not see this | Wave 2D's `SiloBoundary` unchanged, one property added: 5 states, no fault | High | SA1 |
| K2 | Wave 2D's sketch writes a new secret's Keychain item after the log is flushed. A crash between leaves a secret with no value anywhere. Then no link of any computer is written and no restarted helper gets the value, until you type it again, and nothing asks you | `SiloBoundaryV2`, Wave 2D's order: 11 states then a loop, one engine crash | High | SA2, SA7 |
| K3 | Keychain items are named by secret id, which a new history hands out again. After `engine/` is put back, the old secret is given the new secret's value, and the helper sends it to the old secret's host | `SiloBoundaryV2`: 17 states, one fault (the lost state) | High | SA3, SA4 |
| K4 | The values of a lost history are no longer searched for. A computer that knows one writes it into the new history's record | `SiloBoundaryV2`: 10 states, one fault | Medium | SA5 |
| K5 | While a value is missing, Wave 2D's gate drops every link of every computer, sign-in links included, instead of holding them | `SiloBoundaryV2`: 6 states, one engine crash | Medium | SA6 |
| K6 | Wave 2D's `SiloBoundary` passes for an engine that writes no link and a boundary that refuses every request when nothing failed: the state graph is the same as the real protocol's | Two mutants, same 49,236 distinct states as the original, zero dead actions | Medium | PA1 |
| L1 | Silo's listener holds `127.0.0.1:P`; another program of your Mac binds `[::1]:P`; the browser goes to `::1` first and the code goes to that program | Measured with `curl` on this Mac; `SiloSignInV2`: 7 states, no fault | High | LA1 |
| L2 | A restore of a running computer keeps its pending link and open callback port. The callback is then forwarded into a guest whose waiting program is gone | `SiloSignInV2`: 9 states, no fault; `core.zig:563-574`, `918-924` | Medium | LA2 |
| L3 | An open that fails (the port held by another program, even your own `codex login`) ends the sign-in for good: the link is already resolved. A resent open can then bind the port with no row in the engine | `SiloSignInV2`: 9 states then stuttering, no fault; `core.zig:748-749`, `1008-1012` | Medium | LA3 |
| L4 | Wave 2D's `SiloSignIn` passes for a helper that fails every bind when nothing failed | A mutant passes both of Wave 2D's configurations, zero dead actions | Medium | PA1 |

Severity reads as in Wave 2D and Wave 2H. For L1, the plan's own notes describe the sign-ins
measured on 24 November as "a code with PKCE": the code alone cannot be exchanged without the
program's verifier. So L1 costs the sign-in and lets another program answer your browser at
`localhost`, with a page of its choosing. Without PKCE it hands over the login.

The planted faults the brief asks for, each caught (section 2):

- **`SiloBoundaryV2`:** `DigestCheck` and `KcUnique` switched off. TLC prints a 17-state trace
  ending in `SwapOwnValue`: secret 1's host is sent the value you typed for another secret.
- **`SiloSignInV2`:** `BothFamilies` switched off, the listener as a program's own (Claude Code's
  binds `127.0.0.1` only). TLC prints a 7-state trace ending in `CodeOnlyToGuest`.
- **The positive property:** the helper of `SiloSignInV2` changed to fail every bind while no
  fault has happened. TLC prints 8 states, then a loop, ending in `SignInCompletesIfNoFault`.
  Wave 2D's own properties pass the same mutant of Wave 2D's spec.

## 2. The counterexamples

Each trace is TLC's shortest (one worker, breadth first), cut to the steps and the variables they
change. "You" is a call from the app or the command line; "engine", "helper" and "guest" are the
processes; a value `v1` is what you typed for secret 1, allowed only at host `h1`.

### 2.1 K1: a deleted secret's value goes into the record

Added to Wave 2D's `SiloBoundary`, with no action changed (module `AttackBoundary`, which extends
it):

```tla
NoValueWrittenEver ==
  [][~(\E m \in toE : /\ m.k = "link" /\ m.b /\ ~eVault
                      /\ ~(sExists /\ "VaultGate" \in Rules)
                      /\ m \notin toE' /\ eUp' /\ faults' = faults)]_vars
```

TLC, Wave 2D's final constants and rules, 5 states, no fault. Wave 2D's `SecretNeverRecorded`
stays true in every state:

| State | Action | What happens |
|---|---|---|
| 2 | `UDelete` | You delete S. The engine wipes its copy and the Keychain item at once (`eVault`, `kc` false) |
| 3 | `GLink` | The guest asks to open a URL holding S's value (it was in the computer before, or a host echoed it) |
| 4 | `HLink` | The helper passes it on |
| 5 | `ERecvLink` | The engine writes it into the state, the log and the record. The helper still applies the old policy and still swaps S (`hVal` true, `he` = 1) |

**Why.** Wave 2D's `ERecvLink` flags a recorded value only `IF m.b /\ sExists /\ ~eVault`: a
deleted secret is outside the property. Wave 2D names the case among its plan challenges
("`secret-values` after `secrets.delete`"), but its verdict, its final run and its "No real value
of S is written to the record, after any restart" rest on the narrower property. State 5 shows a
second thing: the engine stops searching for S at your call, while a helper that has not applied
the delete still sends S out and a host can still echo it back.

In `SiloBoundaryV2`, with `Tombstone` off: 9 states, no fault (add, delete, link, written).

**Fix: SA1.**

### 2.2 K2: `secrets.add` split by a crash

The built engine flushes the input's slot, then `followAndRecord` puts the value in the vault
(`engine/src/loop/inputs.zig:285-312`). Wave 2D's sketch writes the Keychain item there too,
"before the vault is told" (Wave 2D, section 5.2), so after the log.

`SiloBoundaryV2`, rules without `KcFirst` and `AskValue`, one engine crash, property
`VaultCompletesUnlessYouRemovedAnItem` (the vault ends complete unless you removed one of Silo's
Keychain items yourself): 11 states, then a loop.

| State | Action | What happens |
|---|---|---|
| 2-3 | `UAdd`, `AddLog` | You add secret 1. Its row is flushed to the log |
| 4 | `ECrash` | The engine crashes before writing the Keychain item |
| 5-7 | `GLink`, `ERestart`, `ELoadAll` | A guest asks for a link. The engine starts and reads the Keychain: there is no item for secret 1 |
| 8 | `UDelete` | You delete secret 1. Its value is still unknown, so the gap stays (`Tombstone` keeps searching for a deleted value, which needs the value) |
| 9-11 | `KcLock`, `HLink`, `KcUnlock` | Nothing else can happen: the link waits for ever, and so does every later one of every computer |

With `KcFirst` on and `AskValue` still off, the same property passes (98,054 distinct states):
only an item you remove yourself can leave the gap, and that needs the prompt (SA7).

**Why.** Two durable writes to two places (the log in `engine/`, the item in the Keychain) are
one step in Wave 2D's model: `Init` starts with S in both, and `UReenter` sets `eVault` and `kc`
together. The first build would do them in the order that loses the value. The repeat path does
not save it either: a client that sends the same `secrets.add` again after the crash gets the
value back in the vault through `keepRepeatedValue` (`inputs.zig:324-345`), which writes no
Keychain item, so the gap returns at the next restart.

**Fix: SA2, SA7.**

### 2.3 K3: a new history writes over a Keychain item, and the put-back history uses it

`SiloBoundaryV2`, rules without `DigestCheck` and `KcUnique`: 17 states, one fault (the lost
state). The structural invariant `VaultIsOwnValue` breaks at state 11 of the same trace.

| State | Action | What happens |
|---|---|---|
| 2-4 | `UAdd`, `AddKc`, `AddLog` | History 1: you add secret 1, `v1`, allowed at `h1`. The Keychain item is named `1` |
| 5-6 | `ELoseState`, `ERestart` | The Mac restarts with `engine/` gone. A backup of it is kept aside. The engine starts history 2 |
| 7-8 | `UAdd`, `AddKc` | History 2: you add a secret, `v2`, allowed at `h2`. It gets id 1, and its Keychain write replaces item `1`. (TLC's shortest trace restarts the Mac before this add is logged; a finished add leads to the same) |
| 9-11 | `EPutBack`, `ERestart`, `ELoadAll` | You put the backup of `engine/` back. History 1 reads item `1` for its secret 1: `v2` |
| 12-16 | `UAttach` … `HRecv` | You attach secret 1 to a computer. The engine hands its helper `v2` |
| 17 | `HSwap` | The helper swaps secret 1's placeholder, on a request to `h1`, with `v2`: a value you allowed only at `h2` |

With `KcUnique` off and `DigestCheck` on, no wrong value is sent, but history 1's value is gone
from the Keychain. TLC then finds `NeverRecorded` in 15 states, one fault: history 2's first
`secrets.add` writes over item `1` before the engine has read the Keychain, and a link holding
`v1` is written into history 2's record.

**Why.** Wave 2H's C3: ids repeat across histories, so any name outside `engine/` built from an
id repeats too. Wave 2H listed files, sockets, keys and launchd jobs. A Keychain item is one more.
A backup put back is the case Wave 2H names in passing ("`engine/` put back from a backup older
than some computers").

**Fix: SA3, SA4.** Either one stops the wrong value. SA3 also keeps both values.

### 2.4 K4: a lost history's values are no longer searched

`SiloBoundaryV2`, rules without `OrphanSearch`: 10 states, one fault. You add secret 1 (`v1`); the
Mac restarts with `engine/` gone; history 2 has no secret, so nothing is searched; a guest that
knows `v1` asks to open a URL holding it; the engine writes it into the record.

**Why.** "Read back every secret of the state" (Wave 2D's P1) reads only what the state names. A
new history names nothing, while the Keychain still holds `v1`.

**Fix: SA5.**

### 2.5 K5: the gate drops links

Wave 2D's P1: "until every secret of the state has its value back, write no text that came from a
computer". Its section 5.2 has the link dropped and counted.

`SiloBoundaryV2`, rules without `HoldLinks`: 6 states, one engine crash. The engine crashes and
starts again; a guest asks for a link before the engine has read the Keychain; the engine drops
it (`NoLinkDropped`). With Wave 2D's rule set in `SiloBoundaryV2`: 8 states, the same case after
a `secrets.add`.

**Why.** A sign-in link that arrives during the seconds after an engine start is lost: the
program waits on its port and you never see the prompt. With K2, or an item you removed, the
gate stays closed, and every link of every computer is lost until you type the value, including
computers that never had the secret.

With `HoldLinks` on, `VaultGate` adds nothing: switched off, TLC finds the same 2,571,146 states
and no error. Holding is the gate.

**Fix: SA6.**

### 2.6 K6 and L4: liveness that holds for a protocol that does nothing

Wave 2H's C4 found that Track 4's liveness held when every start failed. The zero-dead-action gate
of `tools/tla/tlc` catches a mutant that never does its job at all, since some action then never
fires. It does not catch one that does its job only after a fault. Three such mutants:

| Mutant | Model and configuration | Result |
|---|---|---|
| `MutDropLinks`: the engine drops every link it gets | Wave 2D's `SiloBoundary`, its final rules, `MaxChanges = 1`, all ten invariants and three temporal properties | No error, zero dead actions, 373,721 generated, 49,236 distinct, depth 26: the same as the original on the same constants |
| `MutNoForward`: with no fault so far, the boundary refuses every request | The same | The same numbers again |
| `MutNeverBinds`: with no fault so far, the helper answers every open `failed` | Wave 2D's `SiloSignIn`, both of its configurations | No error, zero dead actions: 83,522 distinct (depth 31) and 267,055 distinct (depth 36) |

**Why.** In `SiloBoundary`, writing a link and dropping it lead to the same next state: no
variable says a link was written. A forwarded request and a refused one differ only in whether the
connection stays open, which `GClose` also reaches. So no property can tell them apart.
`SiloSignIn`'s `LinkResolves` counts an approved link as resolved whether or not its port ever
opened, and `PortsEnd` holds when no port ever opens. Its fairness also forces time to pass
(`WF_vars(Tick)`), so "a fault-free sign-in finishes" cannot be stated: in every fair run the time
limit ends it first.

`SiloSignInV2` states liveness from the moment the time limit passed (`LinkResolvesOnceDue`,
`PortsEndOnceDue`), leaves time unforced, and adds `SignInCompletesIfNoFault`. The same mutant,
put into `SiloSignInV2`, fails it in 8 states then a loop; the unchanged spec passes the same
bounds (782,136 distinct). `SiloBoundaryV2` adds `LinksNotLostIfNoFault`, `VaultCompletes` and
`SwapsResume`.

**Fix: PA1.**

### 2.7 L1: the code goes to a program on the other address of `localhost`

Measured on this Mac (Python sockets and `curl`, section 6):

- `localhost` resolves to `::1` first, then `127.0.0.1`.
- A listener on `127.0.0.1:P` and another program's on `[::1]:P` bind side by side. `curl
  "http://localhost:P/callback?code=C&state=S"` reached the `::1` one, which got the code.
- With `[::1]:P` taken first, a bind of `127.0.0.1:P` still succeeds and a bind of `[::1]:P`
  fails. A listener that binds only `127.0.0.1` would report the port open.
- With Silo holding both `127.0.0.1:P` and `[::1]:P` (`SO_REUSEADDR`, no `SO_REUSEPORT`,
  `IPV6_V6ONLY`), every other bind of the same address and port failed. A wildcard `[::]:P` (dual
  stack) bound, but `localhost`, `127.0.0.1` and `[::1]` all reached Silo's listeners.

Every program in section 4 but Codex's `mcp login` puts `localhost` in its `redirect_uri`, and
Claude Code 2.1.333 binds its own listener to `127.0.0.1` only. A helper that copies the program's listener copies the gap.

`SiloSignInV2`, rules without `BothFamilies`: 7 states, no fault.

| State | Action | What happens |
|---|---|---|
| 2 | `UApprove` | You approve the link |
| 3 | `HRecv` | The helper binds `127.0.0.1:P` and says the port is open |
| 4 | `ERecv` | The engine opens the link in your browser (`BindFirst`) |
| 5 | `BCallback` | You sign in; the provider sends the browser to `localhost:P` with the code |
| 6 | `OBind` | Another program binds `[::1]:P` |
| 7 | `LMiss` | The browser's request reaches it: `CodeOnlyToGuest` |

**Why.** Wave 2D's model has one port P that is either Silo's or another program's. `BindFirst`
then rules out the race it models, but not the one where both hold P at once.

**Fix: LA1.**

### 2.8 L2: a restore keeps the pending link and its port

`restoreCheckpoint` accepts a running or paused computer (`moves.settled`,
`engine/src/core/moves.zig:157-161`; `core.zig:563-574`), and the end of a restore sets the
computer back to the state it was in and touches no link or port (`core.zig:918-924`). Wave 2D's
`StopCloses` resolves links and ports at a stop only.

`SiloSignInV2`, rules without `RestoreCloses`: `NoStaleListener` in 5 states, and with that
invariant left out, `OneShotMeansAtMostOne` ("stale") in 9 states, no fault.

| State | Action | What happens |
|---|---|---|
| 2-4 | `UApprove`, `HRecv`, `ERecv` | You approve; the helper binds P on both addresses; your browser opens the link |
| 5 | `URestore` | You restore the running computer to a checkpoint |
| 6 | `HRecvRestore` | The helper replaces the guest. The program waiting on P is gone. P stays Silo's |
| 7-9 | `BCallback`, `LAccept`, `LFwd` | The callback is forwarded into the restored guest, to whatever listens on P there, or to nothing |

**Fix: LA2.**

### 2.9 L3: a failed open ends the sign-in, and a late open leaves a listener behind

`SiloSignInV2`, rules without `RetryBind`, no fault, property `SignInCompletesIfNoFault`: 9 states,
then stuttering.

| State | Action | What happens |
|---|---|---|
| 2 | `SibBind` | Another computer's one-shot port holds P |
| 3 | `UApprove` | You approve this computer's link: it is resolved, and the port row is `opening` |
| 4 | `HRecv` | The bind fails: `failed` |
| 5 | `EResend` | The engine has sent the open again (it may, while the row is `opening`) |
| 6 | `ERecv` | The engine takes `failed`: the port row goes. The link stays approved, with no port |
| 7 | `SibFree` | The other computer's port ends |
| 8 | `HRecv` | The resent open binds P on both addresses: `opened` |
| 9 | `ERecv` | The engine has no row for it and does nothing. Your browser never opens the link, and the helper holds P until the time limit |

The built core does the same. `approveLink` removes the link and emits `link_resolved approved`
before the port exists (`core.zig:748-749`); a failed open removes the port row (`portOpened`,
`core.zig:1008-1012`). The core does refuse an approval whose Mac port another computer's row
holds (`hostPortTaken`, `core.zig:744`), and the link then stays pending. A port held by any other
program of your Mac is found only by the helper's bind, after the link is gone. Your own
`codex login` on your Mac is such a program.

**Fix: LA3.**

### 2.10 Held: the code does not cross into another computer

Two computers whose programs pick the same port is the case the plan's notes leave open. In
`SiloSignInV2` the other computer's listener is Silo's own, bound by the same rules. With `Match`
switched off, TLC prints `CodeStaysInItsComputer` in 9 states: you stop this computer after
approving, its helper frees P, the other computer's port takes it, and your browser's callback is
forwarded into the other computer. With `Match` on, that listener answers 404 (its `state` is not
the callback's) and the final run passes.

### 2.11 Held: two computers sharing a secret

Config A of `SiloBoundaryV2` (section 3.2) has two computers, one secret attached to either or
both, a delete, detaches, one fault, and every new rule. It checks `ValueWiped`,
`NoUnauthorizedSecretSwap`, `HelperNotBehind` and `ToldIsLeased` per computer. No error. What
makes it hold:

- Each computer's policy has its own epoch, lease and acknowledgment. A delete is one new epoch
  per computer the secret was attached to (Wave 2D's P6). A helper that is down when it is written
  reads it from its lease when it starts.
- A detach from C1 changes only C1's policy. C2's helper keeps its value and swaps it only on C2's
  own requests.
- The placeholder `silo-secret-<id>` is the same in every computer (`protocol/api.zig:676-686`),
  but a helper swaps only on requests of its own computer, to the secret's hosts, under its own
  policy. No path in the model, or in the plan, lets C1's guest have C2's helper swap for it.
  Section 5 raises the opposite problem, for forks.

### 2.12 Reasoned, not modelled

- **R1. A narrowing whose helper does not answer.** Wave 2D's P3 stops the computer's network
  stack when the helper cannot apply a narrowing. Wave 2H's A1 lets a passed deadline kill only a
  helper whose virtual machine is wanted gone. Both hold if the engine kills gvproxy and not the
  helper. But Wave 2D's `GvCurrent` restarts gvproxy with the mode the helper applies. A helper
  that was slow, not dead, wakes and starts gvproxy again with the old, wider mode, before it reads
  the narrowing. Fix: a helper starts gvproxy with the newer of its own epoch and the lease's
  (LA-net, section 3.1). Not in either model.
- **R2. The forward into the guest has two addresses too.** Claude Code listens on `127.0.0.1`
  only. Gemini CLI's Google sign-in listens on `localhost`, which Node binds to the first address
  the computer's resolver returns; its MCP sign-in listens on every address. A helper that
  forwards the callback to one fixed address inside the computer can miss a program on the other,
  and the sign-in fails. It should connect to `localhost:P` inside the computer and try each
  address in turn.
- **R3. PKCE and `Linger`.** Wave 2D's `Linger` keeps a spent port until its time limit, so that a
  retry of the callback reaches no other program. With PKCE, a code that reaches another program
  is worth nothing without the verifier, and it is spent anyway. What `Linger` keeps out is a page
  served by another program at `localhost:P`. Its cost is the case of L3 for every second computer
  that signs in on the same port within the time limit: Codex's ChatGPT login has a default port
  and falls back to a "registered fallback port" only when the default is taken inside the
  computer, which it is not.

## 3. The hardened protocol

### 3.1 Amendments

Each is a requirement of the V2 models, switched on in their final runs. Wave 2D's requirements
stay.

**Secrets (`secrets-held-outside`):**

- **SA1. A deleted secret's value is still searched for (`Tombstone`).** `secrets.delete` stops
  the swap at once, as Wave 2D's P6 says. The value stays in the Keychain and the vault, used only
  to take it out of what the engine writes, until you say it is revoked. Wave 2D proposed this as
  a plan challenge; here it is a requirement, and its absence is K1.
- **SA2. The Keychain item first (`KcFirst`).** `secrets.add` writes the Keychain item, then
  flushes the log, then puts the value in the vault. A crash after the item and before the log
  leaves an item with no row, which SA5 keeps searchable; the add failed and the client sends it
  again. A Keychain that refuses the write fails the add. A repeated `secrets.add`
  (`keepRepeatedValue`) writes the item too, if it is missing.
- **SA3. Keychain item names never repeat (`KcUnique`).** An item is named by the history's
  128-bit id and the secret's id (or by a random id per secret). This is Wave 2H's A3 for one more
  kind of name.
- **SA4. A value is taken from the Keychain only if it is the row's (`DigestCheck`).** The engine
  computes `api.secretValueDigest(seal_key, value)` (`protocol/api.zig:691`) and compares it with
  the row's `value_digest`. A value that does not match is not used: the secret is missing (SA7).
- **SA5. At start the engine reads every item of Silo's, before any text from a computer
  (`OrphanSearch`).** Values with no row (deleted, of a lost history, of an add that crashed) are
  kept only for searching.
- **SA6. Links wait instead of being dropped (`HoldLinks`).** While a value is missing, the helper
  keeps a link the guest asked for and hands it again once the engine says its vault is complete.
  This replaces Wave 2D's drop; Wave 2D's `VaultGate` then adds nothing.
- **SA7. Silo asks for a missing value (`AskValue`).** The app names the secret whose value is
  missing and the call that gives it (Wave 2D's proposed `secrets.set_value`). For a deleted
  secret it also offers to let the value go, once you say it is revoked.
- **SA8. Keychain errors are told apart** (not a switch of the model; the model's `KcLock` and
  `KcUnlock` stand for it, with strong fairness on the read). "Locked"
  (`errSecInteractionNotAllowed`) is retried; "not found" (`errSecItemNotFound`) is SA7. Items are
  made in the data protection keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so
  a locked screen at 3 a.m. does not stop an engine that restarts, and with an access group, so a
  new build of the engine reads them without a prompt nobody answers. Both to measure (section 6).

**Sign-in (`sign-in-from-a-computer`):**

- **LA1. The listener holds every address `localhost` names (`BothFamilies`).** For a `localhost`
  redirect, the helper binds `127.0.0.1:P` and `[::1]:P`, without `SO_REUSEPORT`. If either
  bind fails, it releases the other and the open fails. A `127.0.0.1` or `[::1]` redirect binds
  that address only.
- **LA2. A restore ends the computer's sign-ins, as a stop does (`RestoreCloses`).** The helper,
  told to restore, frees the computer's one-shot ports before it replaces the guest, and refuses
  any later open of a link the old guest asked for. When the restore ends, the engine resolves the
  computer's pending links and removes its one-shot ports. Every link row keeps the guest it came
  from (the restore count of its run).
- **LA3. A link is resolved once its port is open (`RetryBind`).** Until then, a failed open is
  tried again until the link's time limit; the browser opens only on `opened`. (Leaving the link
  pending on `failed`, so that you approve again, is the other way to do it; the model checked the
  retry.)
- **LA4. The forward into the guest tries each address of `localhost` inside the computer** (R2;
  not modelled).

**Network (`open-limited-or-closed`):**

- **LA-net. A helper that starts gvproxy again uses the newer of its epoch and its lease's** (R1;
  not modelled).

**Both models:**

- **PA1. Every liveness property comes with a positive one, and its planted fault works only
  after a fault.** A fault-free run must finish the operation (a link written, a request
  forwarded, a sign-in completed). Time is never forced by fairness; what must happen once a time
  limit passed is stated from that moment.

### 3.2 Runs

All on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), `tools/tla/tlc` (TLC 2.19,
`tla2tools.jar` 1.7.4, OpenJDK 25.0.1 from Homebrew), 1–2 December 2026, with other agents' TLC
runs on the same cores. Deadlock checking on in every run; `--allow-dead-actions` only where the
table says so.

| Run | Configuration | Result |
|---|---|---|
| Wave 2D's `SiloBoundary` final, reproduced | As printed by Wave 2D | No error, the same numbers: 29,649,305 generated, 3,491,892 distinct, depth 34, zero dead actions, 8 min 20 s |
| Wave 2D's `SiloSignIn`, reproduced | Both configurations as printed | No error, the same numbers: 140,823 distinct (depth 29) and 304,354 distinct (depth 34), zero dead actions |
| K1 on Wave 2D's spec | `NoValueWrittenEver` added | Action property violated, 5 states |
| K6 on Wave 2D's spec | Original and two mutants, `MaxChanges = 1` | Each: no error, 373,721 generated, 49,236 distinct, depth 26, zero dead actions |
| L4 on Wave 2D's spec | `MutNeverBinds`, both configurations | No error, zero dead actions |
| **`SiloSignInV2` final** | `SignInFinal.cfg`: 2 runs, 1 restore, 1 fault, every rule, 8 invariants, 3 temporal properties | **No error. 40,492,471 generated, 4,855,445 distinct, depth 44, zero dead actions, 23 min 10 s** |
| **`SiloBoundaryV2` final, config B** | `BFinalB.cfg`: 1 computer, 2 secrets, 2 histories (lost, put back), 1 fault, every rule, 8 invariants, 5 temporal properties | **No error. 16,383,482 generated, 2,571,146 distinct, depth 33, zero dead actions, 17 min 05 s** |
| **`SiloBoundaryV2` safety, config A** | `BSafetyAsym.cfg`: 2 computers sharing 1 secret, 2 changes, 1 fault, every rule, 8 invariants, symmetry of the two computers | **No error. 501,115,461 generated, 51,323,906 distinct, depth 42, zero dead actions, 25 min 09 s** |
| `SiloBoundaryV2` liveness, config A without faults | `BLiveA.cfg`: 2 computers, no fault, 5 temporal properties | No error. 13,158,693 generated, 1,453,366 distinct, depth 37, 22 min 45 s. `--allow-dead-actions`: without a fault, the nine actions that need a crash or a lost state (`ECrash`, `ERestart`, `ELoadAll`, `USetValue`, `ELoseState`, `EPutBack`, `HCrash`, `HRecvDup`, `HRestart`) cannot fire; the other 21 fired |
| Planted fault, `SiloBoundaryV2` | `DigestCheck` and `KcUnique` off | `SwapOwnValue`, 17 states, 1 fault |
| Planted fault, `SiloSignInV2` | `BothFamilies` off | `CodeOnlyToGuest`, 7 states |
| Planted fault, positive property | `MutV2NeverBinds`, 1 run, no restore, 1 fault, `--allow-dead-actions` | `SignInCompletesIfNoFault`, 8 states then a loop; the unchanged spec on the same bounds: no error, 782,136 distinct |
| Each new rule off | Section 3.3 | As listed there |

### 3.3 Each new rule switched off

Safety runs on one worker, `--allow-dead-actions`; liveness runs where the property is temporal.
`SiloBoundaryV2` runs use config B's bounds unless the row says otherwise.

| Rule off | TLC | The case |
|---|---|---|
| `BothFamilies` | `CodeOnlyToGuest`, 7 states | L1 |
| `RestoreCloses` | `NoStaleListener`, 5 states; `OneShotMeansAtMostOne`, 9 states | L2 |
| `RetryBind` | `SignInCompletesIfNoFault`, 9 states then stuttering, `MaxFaults = 0` | L3 |
| `Match` (Wave 2D's) | `OneShotTakesTheCallback`, 7 states; `CodeStaysInItsComputer`, 9 states | A favicon takes the one forward (Wave 2D's case); the code goes into the other computer (2.10) |
| `Tombstone` | `NeverRecorded`, 9 states, no fault | K1 |
| `KcFirst` and `AskValue` | `VaultCompletesUnlessYouRemovedAnItem`, 11 states then a loop, 1 crash, `MaxAdds = 1` | K2 |
| `AskValue` | That property passes (98,054 distinct); `VaultCompletes` fails once you remove an item | SA7 is needed only for gaps you make, with `KcFirst` on |
| `DigestCheck` and `KcUnique` (planted fault) | `VaultIsOwnValue`, 11 states; `SwapOwnValue`, 17 states | K3 |
| `KcUnique` | `NeverRecorded`, 15 states, 1 fault | K3, the value of the history put back no longer searched |
| `OrphanSearch` | `NeverRecorded`, 10 states, 1 fault | K4 |
| `HoldLinks` | `NoLinkDropped`, 6 states, 1 crash | K5 |
| `VaultGate` (Wave 2D's) | No error; the same 2,571,146 states as the final | `HoldLinks` is the gate |
| Every new rule (Wave 2D's set in V2: `VaultGate` only) | `NoLinkDropped`, 8 states; `NeverRecorded`, 9 states; `VaultIsOwnValue`, 11 states | K5, K1, K3 |

### 3.4 Action coverage of the final runs

TLC's `-coverage 1`, distinct states found / transitions, as `tools/tla/tlc` read it. Every action
fired. `Rest` and `HSwap` fire only into states already found (`HSwap` changes only the history
variable `bad`, which stays empty).

`SiloSignInV2` (37 actions besides `Init`):

```
UApprove              1 /       201      HStart          19746 /    249604
UDeny                 1 /       403      HExit           69308 /   1211712
UStop            107634 /    672245      HRecvStop       93001 /   1151692
EResendStop       95654 /   2022266      HRecvRestore   145874 /   1060488
EStopped          84667 /    396318      HRecv          151287 /   1702835
UStart            24513 /    119568      HFin            21113 /   1392404
UDrop             83486 /    354360      HUnbind          6373 /     36290
URestore          34923 /    269465      BCallback        1488 /    630236
EResendRestore    24401 /    832908      BExtra           7742 /    996976
EResend           35754 /    498540      LAccept          1643 /      7332
ERecv            173267 /   9143571      LFwd            14468 /     82978
EPortExpire       80692 /    202945      LRefuse          7681 /     45388
EExpire             147 /       202      LMiss          562910 /   1565458
ECrash             7083 /   2071623      LNone           64812 /    775236
ERestart           1412 /    103429      OBind          715633 /   1314736
LoseToH           73152 /   1695032      OLeave         234794 /   2032946
LoseToE           55869 /   4072829      SibBind        357955 /    695426
Tick             932486 /   1154679      SibFree        564474 /   1928944
Rest                  0 /      1280
```

`SiloBoundaryV2`, config B (30 actions besides `Init`):

```
UAdd             31994 /     93739      ECrash           3794 /     51719
AddKc            18591 /     59516      ERestart        15253 /     62409
AddKcRefused       622 /     57804      ELoseState       4182 /     51719
AddLog           18850 /    115170      EPutBack         6441 /    825738
AddDone           2611 /    151944      KcLock          85925 /   1290135
UAttach            807 /      9950      KcUnlock        10223 /   1285818
UDetach          13564 /    279226      KcDelete        51925 /   1264058
UDelete          29600 /   1752494      HRecv           96026 /   1433412
USetValue        13122 /    433794      HRecvDup          915 /     29474
EWriteLease      84112 /    635184      HAck           230291 /    865712
ESend           104365 /   1836683      HCrash          13689 /     51719
ERecvAck        106062 /    953708      HRestart        81780 /    170862
ERecvLink       318603 /    325300      HSwap               0 /    805331
ELoadAll         19670 /    224494      HLink          621022 /    635476
GLink           587106 /    630671      Rest                0 /     25349
```

`SiloBoundaryV2`, config A (the same 30 actions; symmetry of the two computers):

```
UAdd                 91 /        308  ERestart         105133 /     431046
AddKc                62 /        253  ELoseState        11601 /     728244
AddKcRefused         11 /        253  EPutBack          13111 /   16401674
AddLog               90 /        506  KcLock           360365 /   25661953
AddDone              98 /       1012  KcUnlock         119199 /   25661953
UAttach           18405 /     785070  KcDelete         102673 /   22039498
UDetach          399984 /   14361572  HRecv           1768261 /   56643036
UDelete          188038 /   29688800  HRecvDup           3967 /     781620
USetValue        113605 /    9322908  HAck            4111928 /   33062366
EWriteLease     1684797 /   29696160  HCrash           203561 /    1456488
ESend           2346118 /   84079734  HRestart        1210925 /    7506468
ERecvAck        1999236 /   43781000  HSwap                 0 /   31366524
ERecvLink       8673783 /   15799574  HLink          14542499 /   23282798
ELoadAll         197215 /    4542892  Rest                  0 /      20708
ECrash            20517 /     728244  GLink          13128632 /   23282798
```

### 3.5 Text for the three entries' notes

Wave 2D's report ends with a `## Protocol model` section for each entry. The blocks below go after
each, as written.

````markdown
### Counter-audit, 1 December 2026 (`open-limited-or-closed`)

An agent's part, from `research/2026-12-01-boundary-oauth-tla-counter-audit/README.md`, on
polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with `tools/tla/tlc` (TLC 2.19,
`tla2tools.jar` 1.7.4). No `.tla` or `.cfg` file is in the repository.

- **Wave 2D's final run, reproduced.** `SiloBoundary.tla` and its `.cfg` as printed: 29,649,305
  states generated, 3,491,892 distinct, depth 34, no error, zero dead actions.
- **Its liveness does not show that the boundary forwards anything.** A mutant whose boundary
  refuses every request while no fault has happened passes all ten invariants and three temporal
  properties with the same state graph as the original (49,236 distinct states at
  `MaxChanges = 1`): a forwarded request and a refused one reach the same states. The Zig laws
  need a positive one: `an_allowed_request_is_forwarded` (with no fault, a request on a
  connection the told policy allows reaches its host), with its own planted fault that works only
  after a fault.
- **Not modelled, to settle in the brief.** When a narrowing's helper does not answer, Wave 2D's
  P3 stops the computer's network stack and Wave 2H's A1 forbids killing a helper whose virtual
  machine is wanted. Kill gvproxy, not the helper, and have a helper that starts gvproxy again use
  the newer of its own epoch and its lease's: Wave 2D's `GvCurrent` would otherwise restart it
  with the old, wider mode when a slow helper wakes.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| Positive forwarding (not modelled) | liveness | New law `an_allowed_request_is_forwarded` in `sim/laws.zig`, checked on `settle` in the helper world of `sim/world.zig`; planted fault: a boundary that forwards only after a fault |
````

````markdown
### Counter-audit, 1 December 2026 (`secrets-held-outside`)

An agent's part, from `research/2026-12-01-boundary-oauth-tla-counter-audit/README.md`, on
polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with `tools/tla/tlc` (TLC 2.19,
`tla2tools.jar` 1.7.4). A second model, `SiloBoundaryV2.tla`, has two computers sharing secrets,
one Keychain, `secrets.add` as three durable steps a crash can fall between, a Keychain that locks
and loses items, and the engine's state lost (ids from 1 again) and put back from a backup. No
`.tla` or `.cfg` file is in the repository.

Wave 2D's rules stay. These are added:

1. A deleted secret's value stays in the Keychain and the vault, only to be searched for, until
   you say it is revoked.
2. `secrets.add` writes the Keychain item, then the log, then the vault. A repeated add writes a
   missing item.
3. Keychain items are named by the history's id and the secret's id, never reused.
4. A value read from the Keychain is used only if its keyed digest is the row's `value_digest`.
5. At start, the engine reads every item of Silo's before any text from a computer. Values with no
   row are kept only for searching.
6. While a value is missing, the helper keeps the links the guest asks for, and hands them again
   once the vault is complete. Nothing is dropped.
7. The app asks for a missing value, naming the secret.
8. "Locked" is retried; "not found" is item 7. Items are in the data protection keychain, with
   `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and an access group.

- **The final runs.** Config B (one computer, two secrets, a history lost and put back, one
  fault), eight invariants and five temporal properties: 16,383,482 states generated, 2,571,146
  distinct, depth 33, no error, zero dead actions, in 17 min 05 s. Config A (two computers sharing
  one secret, two changes, one fault, symmetry of the two computers), the eight invariants:
  501,115,461 states generated, 51,323,906 distinct, depth 42, no error, zero dead actions, in 25 min 09 s.
  Config A without faults, the five temporal properties: 1,453,366 distinct, depth 37, no error
  (the nine actions that need a crash or a lost state cannot fire there).
- **The planted fault.** Rules 3 and 4 off: TLC printed a 17-state trace ending in
  `SwapOwnValue`. History 1's secret 1 is allowed at `h1`; `engine/` is lost; history 2's secret
  1 is allowed at `h2` and its Keychain write replaces item `1`; `engine/` is put back; the helper
  sends history 2's value to `h1`.
- **Wave 2D's model, attacked.** With one property added and no action changed, Wave 2D's
  `SiloBoundary` writes a deleted secret's value into the record in 5 states, no fault: its
  `SecretNeverRecorded` exempts a secret that no longer exists. A mutant engine that drops every
  link passes Wave 2D's final properties with its same state graph.

| Rule switched off | TLC | The case |
|---|---|---|
| 1 | `NeverRecorded`, 9 states, no fault | You delete a secret; a guest that knows its value opens a link holding it |
| 2 and 7 | `VaultCompletesUnlessYouRemovedAnItem`, 11 states then a loop, one crash | The log is flushed, the engine crashes before the Keychain write; the secret has no value anywhere and every link waits for ever |
| 3 and 4 (the planted fault) | `SwapOwnValue`, 17 states | As above |
| 3 | `NeverRecorded`, 15 states, one fault | History 2 writes over history 1's item; history 1's value is no longer searched |
| 5 | `NeverRecorded`, 10 states, one fault | A lost history's value is written into the next history's record |
| 6 | `NoLinkDropped`, 6 states, one crash | A link that arrives before the engine has read the Keychain is dropped |

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `NeverRecorded` | safety | `sim/loop_sim.zig`'s `secret_never_written`, held across restarts, deletes and a rebuild (`sim/actions.zig`'s lost `engine/`), with a Keychain in `io.sim_sys` that keeps items across a rebuild |
| `SwapOwnValue`, `VaultIsOwnValue` | safety | `core/invariants.zig` cannot see values; `loop/secret_vault.zig` unit test: a value whose digest is not the row's is refused at load. `sim/loop_sim.zig`: a rebuild, an add, a put-back, then every value the world's helper is handed matches the world's `given` |
| `NoLinkDropped` | safety | `sim/loop_sim.zig`: no `link_requested` is counted dropped; the helper world keeps a link until the engine takes it |
| `ValueWiped`, `NoUnauthorizedSecretSwap`, `HelperNotBehind`, `ToldIsLeased` per computer | safety | Wave 2D's laws, run with two computers sharing a secret in the helper world |
| `LinksNotLostIfNoFault`, `LinksWritten` | liveness | New law `a_link_is_written` in `sim/laws.zig`; planted fault: an engine that writes links only after a fault |
| `VaultCompletes`, `SwapsResume` | liveness | `sim/loop_sim.zig`: after every restart, every secret's value is back before the first word of a driver is applied, unless the simulated Keychain lost the item, and then once the simulated user answers the prompt |
| `Converges` | liveness | Wave 2D's `policy_converges`, with two computers |
| `AddKc`/`AddLog`/`AddDone`, `ECrash` | fault | `sim/loop_sim.zig` crash points between the Keychain write, the slot flush and `followAndRecord` |
| `ELoseState`, `EPutBack` | fault | `sim/actions.zig`'s rebuild, with the Keychain kept; a put-back of an earlier `engine/` copy |
| `KcLock`, `KcUnlock`, `KcDelete` | environment | A Keychain in `io.sim_sys` that refuses for a while and loses an item |
````

````markdown
### Counter-audit, 1 December 2026 (`sign-in-from-a-computer`)

An agent's part, from `research/2026-12-01-boundary-oauth-tla-counter-audit/README.md`, on
polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with `tools/tla/tlc` (TLC 2.19,
`tla2tools.jar` 1.7.4). A second model, `SiloSignInV2.tla`, adds the two addresses `localhost`
names, another program that binds one of them and may leave, another computer's one-shot port on
the same port, a restore of the running computer, and time that need not pass. No `.tla` or
`.cfg` file is in the repository.

Wave 2D's rules stay. These are added:

1. For a `localhost` redirect, the listener binds `127.0.0.1:P` and `[::1]:P`, without
   `SO_REUSEPORT`. If either fails, it releases the other and the open fails.
2. A restore ends the computer's sign-ins as a stop does: the helper frees its one-shot ports
   before it replaces the guest and refuses any later open of a link the old guest asked for; when
   the restore ends, pending links are resolved and one-shot ports removed.
3. A link is resolved once its port is open. Until then a failed open is tried again, until the
   link's time limit.
4. The forward into the computer tries each address of `localhost` there (not modelled).

Measured on polarzero's Mac with `curl`: `localhost` resolves to `::1` first. With Silo's listener on
`127.0.0.1:P` only, another program's `[::1]:P` got `GET /callback?code=C&state=S`.

- **The final run.** Two runs of the computer, one restore, one fault, every rule, eight
  invariants and three temporal properties (`LinkResolvesOnceDue`, `PortsEndOnceDue`,
  `SignInCompletesIfNoFault`): 40,492,471 states generated, 4,855,445 distinct, depth 44, no
  error, zero dead actions, in 23 min 10 s.
- **The planted faults.** Rule 1 off: `CodeOnlyToGuest` in 7 states. A helper that fails every
  bind while no fault has happened: `SignInCompletesIfNoFault` in 8 states then a loop. The same
  mutant passes both of Wave 2D's configurations.

| Rule switched off | TLC | The case |
|---|---|---|
| 1 (the planted fault) | `CodeOnlyToGuest`, 7 states, no fault | The helper binds `127.0.0.1:P`; your browser opens the link; another program binds `[::1]:P`; the callback goes there |
| 2 | `NoStaleListener`, 5 states; `OneShotMeansAtMostOne`, 9 states | You restore the running computer; the callback is forwarded into a guest whose program is gone |
| 3 | `SignInCompletesIfNoFault`, 9 states then stuttering | Another computer's port holds P when you approve; the open fails and the link is gone; a resent open binds P with no row |
| Wave 2D's `Match` | `CodeStaysInItsComputer`, 9 states | Your browser's callback reaches the other computer's listener on the same port and is forwarded into that computer |

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `CodeOnlyToGuest` with two addresses | safety | Mac kit test: a program binds `[::1]:P` before and after the approval; the open fails, or the callback reaches the computer |
| `NoStaleListener`, `OneShotMeansAtMostOne` across a restore | safety | `core/moves.zig`'s table widened: a restore resolves the computer's pending links and ends its one-shot ports; law `ports_belong_to_the_guest_that_asked` in `sim/laws.zig` |
| `CodeStaysInItsComputer` | safety | Wave 2D's listener unit test, with a callback whose `state` is another link's |
| `SignInCompletesIfNoFault` | liveness | New law `a_fault_free_sign_in_completes` in `sim/laws.zig`; planted fault: a helper that binds only after a fault |
| `LinkResolvesOnceDue`, `PortsEndOnceDue` | liveness | Wave 2D's `links_resolve_once_their_time_passed` and `ports_end_once_their_time_passed` |
| `OBind`, `OLeave`, `SibBind`, `SibFree` | environment | Mac kit tests with a program that binds one address of the port, and two computers on one port |
| `URestore`, `HRecvRestore` | input | `sim/gen.zig`'s `checkpoints.restore` of a running computer while a link is pending |
````

### 3.6 The specs and their configurations

What TLC ran, as it ran. The files lived in `/tmp/silo-tla-wave3e/` and were deleted after the
runs. To run one, copy its spec and configuration into two files outside the repository and run
`tools/tla/tlc -config <name>.cfg <name>.tla`.

#### `SiloSignInV2.tla`

```tla
---------------------------- MODULE SiloSignInV2 ----------------------------
(***************************************************************************)
(* Wave 2D's SiloSignIn, widened where a Mac and a second computer differ  *)
(* from its model. Throwaway upfront trial (`protocol-model-before-code`). *)
(*                                                                         *)
(* Added to Wave 2D's model:                                               *)
(*  - the two address families `localhost` resolves to on a Mac (::1 first,*)
(*    then 127.0.0.1, measured): Silo's listener holds a set of families,  *)
(*    and the browser's request goes to any family someone holds;          *)
(*  - another program that binds one family of P and may leave again;      *)
(*  - another computer's one-shot port on the same P (Silo's own listener, *)
(*    the case of two Codex sign-ins on its default port), freed at its    *)
(*    own time limit;                                                      *)
(*  - a restore of the running computer, which replaces the guest's        *)
(*    processes while the computer stays running (`restoreCheckpoint`      *)
(*    accepts running and paused);                                         *)
(*  - time that need not pass: the protocol's duty is what happens once    *)
(*    the time limit passed, so a fault-free sign-in can be required to    *)
(*    finish (`SignInCompletesIfNoFault`).                                 *)
(*                                                                         *)
(* Rules added: BothFamilies, RestoreCloses, RetryBind.                    *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS MaxRuns, MaxRestores, MaxFaults, Rules, TimeFair

Runs == 1..MaxRuns
Rsts == 0..MaxRestores
Asked == 1        \* the run whose program asked for L
AskedRst == 0     \* L was asked before any restore of that run
Fams == {"v4", "v6"}
Bad == {"stale", "code", "record", "cross"}
OccKinds == {"none", "other", "sib"}

ToHMsg == [k : {"open", "close", "stop", "restore"}, g : Runs, b : Rsts]
ToEMsg == [k : {"opened", "failed", "fin", "closed", "restored"}, g : Runs, q : BOOLEAN]
ReqSt == {"none", "sent", "guest", "refused", "404", "squatter", "sibling"}

VARIABLES
    eUp,       \* the engine runs
    cst,       \* engine, durable: the computer's state
    run,       \* engine, durable: the computer's current run
    rst,       \* engine, durable: restores of the current run asked so far
    lk,        \* engine, durable: link L's row
    agen,      \* engine, durable: the run L was approved in (0: not approved)
    pst,       \* engine, durable: the row of L's callback port
    toH, toE,
    hUp, hrun, hStop,
    hrst,      \* the restores the helper carried out: its guest's processes
    bound,     \* the families of P the helper holds on your Mac's loopback
    spent, used, finSent, taking, fwdN,
    browser, cb, ex, exDup,
    occ,       \* who else holds each family of P: another program, or another computer's listener
    otherN,    \* binds by another program so far (bounded)
    sibN,      \* binds by the other computer's listener so far (bounded)
    due, bad, faults

vars == <<eUp, cst, run, rst, lk, agen, pst, toH, toE, hUp, hrun, hStop, hrst, bound, spent, used,
          finSent, taking, fwdN, browser, cb, ex, exDup, occ, otherN, sibN, due, bad, faults>>
eng == <<eUp, cst, run, rst, lk, agen, pst>>
hlp == <<hUp, hrun, hStop, hrst, bound, spent, used, finSent, taking, fwdN>>
env == <<occ, otherN, sibN>>
web == <<browser, cb, ex, exDup>>

Reqs == {"cb", "ex"}
SendH(set) == toH' = IF hUp THEN toH \cup set ELSE toH
St(r) == IF r = "cb" THEN cb ELSE ex
HasCode(r) == r = "cb" \/ exDup
Other(r) == r = "ex" /\ ~exDup
\* The families a Silo listener binds for a `localhost` redirect.
Want == IF "BothFamilies" \in Rules THEN Fams ELSE {"v4"}
Held(f) == f \in bound \/ occ[f] /= "none"

TypeOK ==
    /\ eUp \in BOOLEAN /\ cst \in {"running", "stopping", "stopped", "dropped", "restoring"}
    /\ run \in Runs /\ rst \in Rsts
    /\ lk \in {"pending", "approved", "denied", "expired", "gone"} /\ agen \in 0..MaxRuns
    /\ pst \in {"none", "opening", "open", "spent", "closing"}
    /\ toH \subseteq ToHMsg /\ toE \subseteq ToEMsg
    /\ hUp \in BOOLEAN /\ hrun \in Runs /\ hStop \in BOOLEAN /\ hrst \in Rsts
    /\ bound \subseteq Fams /\ spent \in BOOLEAN /\ used \in BOOLEAN /\ finSent \in BOOLEAN
    /\ taking \subseteq Reqs /\ fwdN \in 0..2
    /\ browser \in BOOLEAN /\ cb \in ReqSt /\ ex \in ReqSt /\ exDup \in BOOLEAN
    /\ occ \in [Fams -> OccKinds] /\ otherN \in 0..1 /\ sibN \in 0..1
    /\ due \in BOOLEAN /\ bad \subseteq Bad /\ faults \in 0..MaxFaults

Init ==
    /\ eUp = TRUE /\ cst = "running" /\ run = 1 /\ rst = 0 /\ lk = "pending" /\ agen = 0 /\ pst = "none"
    /\ toH = {} /\ toE = {}
    /\ hUp = TRUE /\ hrun = 1 /\ hStop = FALSE /\ hrst = 0 /\ bound = {} /\ spent = FALSE
    /\ used = FALSE /\ finSent = FALSE /\ taking = {} /\ fwdN = 0
    /\ browser = FALSE /\ cb = "none" /\ ex = "none" /\ exDup = FALSE
    /\ occ = [f \in Fams |-> "none"] /\ otherN = 0 /\ sibN = 0
    /\ due = FALSE /\ bad = {} /\ faults = 0

-----------------------------------------------------------------------------
(* You and the engine *)

\* `links.approve`. The open names the run L was approved in and the restore
\* L was asked at (AskedRst): L's row keeps the guest it came from.
UApprove ==
    /\ eUp /\ lk = "pending" /\ ~due /\ pst = "none"
    /\ IF "ApproveRunning" \in Rules THEN cst = "running" ELSE cst \in {"running", "stopping", "stopped", "restoring"}
    /\ lk' = "approved" /\ agen' = run /\ pst' = "opening"
    /\ SendH({[k |-> "open", g |-> run, b |-> AskedRst]})
    /\ browser' = IF "BindFirst" \in Rules THEN browser ELSE TRUE
    /\ UNCHANGED <<eUp, cst, run, rst, toE, hlp, cb, ex, exDup, env, due, bad, faults>>

UDeny ==
    /\ eUp /\ lk = "pending"
    /\ lk' = "denied"
    /\ UNCHANGED <<eUp, cst, run, rst, agen, pst, toH, toE, hlp, web, env, due, bad, faults>>

UStop ==
    /\ eUp /\ cst = "running"
    /\ cst' = "stopping"
    /\ SendH({[k |-> "stop", g |-> run, b |-> rst]})
    /\ UNCHANGED <<eUp, run, rst, lk, agen, pst, toE, hlp, web, env, due, bad, faults>>

EResendStop ==
    /\ eUp /\ cst = "stopping" /\ hUp
    /\ SendH({[k |-> "stop", g |-> run, b |-> rst]})
    /\ UNCHANGED <<eUp, cst, run, rst, lk, agen, pst, toE, hlp, web, env, due, bad, faults>>

EStopped ==
    /\ eUp /\ cst = "stopping" /\ ~hUp
    /\ cst' = "stopped"
    /\ IF "StopCloses" \in Rules
         THEN /\ lk' = IF lk = "pending" THEN "gone" ELSE lk
              /\ pst' = "none"
         ELSE UNCHANGED <<lk, pst>>
    /\ UNCHANGED <<eUp, run, rst, agen, toH, toE, hlp, web, env, due, bad, faults>>

UStart ==
    /\ eUp /\ cst = "stopped" /\ run < MaxRuns
    /\ cst' = "running" /\ run' = run + 1 /\ rst' = 0
    /\ UNCHANGED <<eUp, lk, agen, pst, toH, toE, hlp, web, env, due, bad, faults>>

UDrop ==
    /\ eUp /\ cst = "stopped"
    /\ cst' = "dropped"
    /\ lk' = IF lk = "pending" THEN "gone" ELSE lk
    /\ pst' = "none"
    /\ UNCHANGED <<eUp, run, rst, agen, toH, toE, hlp, web, env, due, bad, faults>>

\* `checkpoints.restore` of the running computer: the helper replaces the
\* guest (its processes, the program waiting on P among them) and the computer
\* is running again. The engine core accepts it from running and paused.
URestore ==
    /\ eUp /\ cst = "running" /\ rst < MaxRestores
    /\ cst' = "restoring" /\ rst' = rst + 1
    /\ SendH({[k |-> "restore", g |-> run, b |-> rst + 1]})
    /\ UNCHANGED <<eUp, run, lk, agen, pst, toE, hlp, web, env, due, bad, faults>>

EResendRestore ==
    /\ eUp /\ cst = "restoring" /\ hUp
    /\ SendH({[k |-> "restore", g |-> run, b |-> rst]})
    /\ UNCHANGED <<eUp, cst, run, rst, lk, agen, pst, toE, hlp, web, env, due, bad, faults>>

\* The engine sends again what a row waits for. Rule RetryBind: an open that
\* failed (the port held by something else) stays `opening` and is sent again.
EResend ==
    /\ eUp /\ hUp /\ pst \in {"opening", "closing"}
    /\ SendH({[k |-> IF pst = "opening" THEN "open" ELSE "close", g |-> agen, b |-> AskedRst]})
    /\ UNCHANGED <<eUp, cst, run, rst, lk, agen, pst, toE, hlp, web, env, due, bad, faults>>

ERecv(m) ==
    /\ eUp /\ m \in toE
    /\ toE' = toE \ {m}
    /\ IF m.k = "restored"
         THEN IF m.g = run /\ cst = "restoring"
                THEN /\ cst' = "running"
                     \* Rule RestoreCloses: a restore resolves L as a stop does.
                     /\ IF "RestoreCloses" \in Rules
                          THEN /\ lk' = IF lk = "pending" THEN "gone" ELSE lk
                               /\ pst' = "none"
                          ELSE UNCHANGED <<lk, pst>>
                     /\ UNCHANGED <<toH, browser, bad>>
                ELSE UNCHANGED <<cst, lk, pst, toH, browser, bad>>
       ELSE /\ UNCHANGED <<cst, lk>>
            /\ IF m.g /= agen THEN UNCHANGED <<pst, toH, browser, bad>>
               ELSE CASE m.k = "opened" /\ pst = "opening" ->
                            /\ pst' = "open"
                            /\ browser' = (browser \/ cst = "running")
                            /\ UNCHANGED <<toH, bad>>
                      [] m.k = "failed" /\ pst = "opening" ->
                            /\ pst' = IF "RetryBind" \in Rules THEN "opening" ELSE "none"
                            /\ UNCHANGED <<toH, browser, bad>>
                      [] m.k = "fin" /\ pst \in {"opening", "open"} ->
                            /\ IF "Linger" \in Rules
                                 THEN pst' = "spent" /\ UNCHANGED toH
                                 ELSE pst' = "closing" /\ SendH({[k |-> "close", g |-> agen, b |-> AskedRst]})
                            /\ bad' = bad \cup (IF m.q THEN {"record"} ELSE {})
                            /\ UNCHANGED browser
                      [] m.k = "closed" /\ pst = "closing" ->
                            /\ pst' = "none"
                            /\ UNCHANGED <<toH, browser, bad>>
                      [] OTHER -> UNCHANGED <<pst, toH, browser, bad>>
    /\ UNCHANGED <<eUp, run, rst, agen, hlp, cb, ex, exDup, env, due, faults>>

\* Rule PortTTL: once the time passed, the engine closes the port; with
\* RetryBind, also one still being opened.
EPortExpire ==
    /\ eUp /\ due
    /\ \/ pst = "open" /\ "PortTTL" \in Rules
       \/ pst = "opening" /\ "RetryBind" \in Rules
       \/ pst = "spent"
    /\ pst' = "closing"
    /\ SendH({[k |-> "close", g |-> agen, b |-> AskedRst]})
    /\ UNCHANGED <<eUp, cst, run, rst, lk, agen, toE, hlp, web, env, due, bad, faults>>

EExpire ==
    /\ eUp /\ lk = "pending" /\ due
    /\ lk' = "expired"
    /\ UNCHANGED <<eUp, cst, run, rst, agen, pst, toH, toE, hlp, web, env, due, bad, faults>>

ECrash ==
    /\ eUp /\ faults < MaxFaults
    /\ eUp' = FALSE /\ toH' = {} /\ toE' = {} /\ faults' = faults + 1
    /\ UNCHANGED <<cst, run, rst, lk, agen, pst, hlp, web, env, due, bad>>

ERestart ==
    /\ ~eUp /\ eUp' = TRUE
    /\ UNCHANGED <<cst, run, rst, lk, agen, pst, toH, toE, hlp, web, env, due, bad, faults>>

LoseToH(m) == m \in toH /\ faults < MaxFaults /\ toH' = toH \ {m} /\ faults' = faults + 1
              /\ UNCHANGED <<eng, toE, hlp, web, env, due, bad>>
LoseToE(m) == m \in toE /\ faults < MaxFaults /\ toE' = toE \ {m} /\ faults' = faults + 1
              /\ UNCHANGED <<eng, toH, hlp, web, env, due, bad>>

-----------------------------------------------------------------------------
(* The helper of the computer's run, and its listener on P *)

\* A helper that starts during a restore starts with the restored guest.
HStart ==
    /\ ~hUp /\ cst \in {"running", "restoring"}
    /\ hUp' = TRUE /\ hrun' = run /\ hStop' = FALSE /\ hrst' = rst
    /\ bound' = {} /\ spent' = FALSE /\ used' = FALSE /\ finSent' = FALSE /\ taking' = {}
    /\ UNCHANGED <<eng, toH, toE, fwdN, web, env, due, bad, faults>>

HExit ==
    /\ hUp /\ hStop
    /\ hUp' = FALSE /\ bound' = {} /\ taking' = {}
    /\ toH' = {}
    /\ UNCHANGED <<eUp, cst, run, rst, lk, agen, pst, toE, hrun, hStop, hrst, spent, used, finSent, fwdN, web, env, due, bad, faults>>

Reply(k, g) == toE' = toE \cup {[k |-> k, g |-> g, q |-> FALSE]}

HRecvStop(m) ==
    /\ hUp /\ m \in toH /\ m.k = "stop"
    /\ toH' = toH \ {m}
    /\ hStop' = TRUE
    /\ IF "StopCloses" \in Rules THEN bound' = {} /\ taking' = {} ELSE UNCHANGED <<bound, taking>>
    /\ UNCHANGED <<eng, toE, hUp, hrun, hrst, spent, used, finSent, fwdN, web, env, due, bad, faults>>

\* The helper replaces the guest. Rule RestoreCloses: it frees P first, as for
\* a stop, and from now on refuses any open of a link the old guest asked for.
HRecvRestore(m) ==
    /\ hUp /\ m \in toH /\ m.k = "restore"
    /\ toH' = toH \ {m}
    /\ IF m.b > hrst
         THEN /\ hrst' = m.b
              /\ IF "RestoreCloses" \in Rules THEN bound' = {} /\ taking' = {} ELSE UNCHANGED <<bound, taking>>
         ELSE UNCHANGED <<hrst, bound, taking>>
    /\ Reply("restored", m.g)
    /\ UNCHANGED <<eng, hUp, hrun, hStop, spent, used, finSent, fwdN, web, env, due, bad, faults>>

\* Rule BothFamilies: a `localhost` redirect is bound on every family it
\* resolves to, all or none: the open fails if anyone holds any of them.
HRecv(m) ==
    /\ hUp /\ m \in toH /\ m.k \in {"open", "close"}
    /\ toH' = toH \ {m}
    /\ IF \/ ("RunFence" \in Rules /\ m.g /= hrun)
          \/ (m.k = "open" /\ hStop /\ "StopCloses" \in Rules)
          \/ (m.k = "open" /\ m.b /= hrst /\ "RestoreCloses" \in Rules)
         THEN /\ Reply(IF m.k = "open" THEN "failed" ELSE "closed", m.g)
              /\ UNCHANGED <<bound, spent, used, finSent>>
       ELSE IF m.k = "open"
         THEN IF bound /= {} \/ spent
                THEN /\ Reply(IF spent THEN "fin" ELSE "opened", m.g)
                     /\ UNCHANGED <<bound, spent, used, finSent>>
              ELSE IF (\E f \in Want : occ[f] /= "none") \/ (used /\ "BindOnce" \in Rules)
                THEN /\ Reply("failed", m.g)
                     /\ UNCHANGED <<bound, spent, used, finSent>>
              ELSE /\ bound' = Want /\ used' = TRUE
                   /\ Reply("opened", m.g)
                   /\ UNCHANGED <<spent, finSent>>
         ELSE /\ bound' = {} /\ spent' = FALSE /\ finSent' = FALSE
              /\ Reply("closed", m.g)
              /\ UNCHANGED used
    /\ UNCHANGED <<eng, hUp, hrun, hStop, hrst, taking, fwdN, web, env, due, bad, faults>>

HFin ==
    /\ hUp /\ spent
    /\ toE' = toE \cup {[k |-> "fin", g |-> hrun, q |-> "FinBare" \notin Rules]}
    /\ finSent' = TRUE
    /\ UNCHANGED <<eng, toH, hUp, hrun, hStop, hrst, bound, spent, used, taking, fwdN, web, env, due, bad, faults>>

HUnbind ==
    /\ hUp /\ bound /= {} /\ due /\ taking = {}
    /\ (spent \/ "PortTTL" \in Rules)
    /\ bound' = {}
    /\ UNCHANGED <<eng, toH, toE, hUp, hrun, hStop, hrst, spent, used, finSent, taking, fwdN, web, env, due, bad, faults>>

-----------------------------------------------------------------------------
(* Requests to P on your Mac's loopback. The browser's request reaches one  *)
(* of the families someone holds (::1 first on this Mac; either is allowed  *)
(* here), or is refused when nobody holds any.                              *)

BCallback ==
    /\ browser /\ cb = "none"
    /\ cb' = "sent"
    /\ UNCHANGED <<eng, toH, toE, hlp, browser, ex, exDup, env, due, bad, faults>>

BExtra ==
    /\ browser /\ ex = "none"
    /\ \E d \in BOOLEAN : exDup' = d
    /\ ex' = "sent"
    /\ UNCHANGED <<eng, toH, toE, hlp, browser, cb, env, due, bad, faults>>

SetSt(r, v) == IF r = "cb" THEN cb' = v /\ UNCHANGED ex ELSE ex' = v /\ UNCHANGED cb

LAccept(r, f) ==
    /\ hUp /\ f \in bound /\ St(r) = "sent" /\ r \notin taking /\ ~spent
    /\ ~("Match" \in Rules /\ Other(r))
    /\ taking' = taking \cup {r}
    /\ spent' = IF "AtomicTake" \in Rules THEN TRUE ELSE spent
    /\ UNCHANGED <<eng, toH, toE, hUp, hrun, hStop, hrst, bound, used, finSent, fwdN, web, env, due, bad, faults>>

\* Forwarded into the guest the helper runs now. "stale" if that guest is not
\* the one whose program asked (another run, a stopping one, or after a restore).
LFwd(r) ==
    /\ hUp /\ r \in taking
    /\ taking' = taking \ {r}
    /\ fwdN' = fwdN + 1 /\ spent' = TRUE
    /\ bound' = IF "Linger" \in Rules THEN bound ELSE {}
    /\ SetSt(r, "guest")
    /\ bad' = bad \cup (IF hrun /= Asked \/ hStop \/ hrst /= AskedRst THEN {"stale"} ELSE {})
    /\ UNCHANGED <<eng, toH, toE, hUp, hrun, hStop, hrst, used, finSent, browser, exDup, env, due, faults>>

LRefuse(r, f) ==
    /\ hUp /\ f \in bound /\ St(r) = "sent" /\ r \notin taking
    /\ (spent \/ ("Match" \in Rules /\ Other(r)))
    /\ SetSt(r, IF spent THEN "refused" ELSE "404")
    /\ UNCHANGED <<eng, toH, toE, hlp, browser, exDup, env, due, bad, faults>>

\* A request that reaches a family of P Silo does not hold. Another program
\* takes it; the other computer's listener answers 404 to a request without its
\* own `state` (Match), and without Match forwards it into the other computer.
LMiss(r, f) ==
    /\ f \notin bound /\ occ[f] /= "none" /\ St(r) = "sent" /\ r \notin taking
    /\ IF occ[f] = "other"
         THEN /\ SetSt(r, "squatter")
              /\ bad' = bad \cup (IF HasCode(r) /\ ~due /\ hUp /\ hrun = Asked /\ ~hStop /\ hrst = AskedRst
                                    THEN {"code"} ELSE {})
         ELSE IF "Match" \in Rules
                THEN SetSt(r, "404") /\ UNCHANGED bad
                ELSE /\ SetSt(r, "sibling")
                     /\ bad' = bad \cup (IF HasCode(r) THEN {"cross"} ELSE {})
    /\ UNCHANGED <<eng, toH, toE, hlp, browser, exDup, env, due, faults>>

LNone(r) ==
    /\ \A f \in Fams : ~Held(f)
    /\ St(r) = "sent" /\ r \notin taking
    /\ SetSt(r, "refused")
    /\ UNCHANGED <<eng, toH, toE, hlp, browser, exDup, env, due, bad, faults>>

-----------------------------------------------------------------------------
(* Others on your Mac *)

\* Another program binds one family of P that nobody holds (once), and may
\* leave again.
OBind(f) ==
    /\ otherN = 0 /\ ~Held(f)
    /\ occ' = [occ EXCEPT ![f] = "other"] /\ otherN' = 1
    /\ UNCHANGED <<eng, toH, toE, hlp, web, sibN, due, bad, faults>>

OLeave(f) ==
    /\ occ[f] = "other"
    /\ occ' = [occ EXCEPT ![f] = "none"]
    /\ UNCHANGED <<eng, toH, toE, hlp, web, otherN, sibN, due, bad, faults>>

\* The other computer's one-shot port on the same P: Silo's listener, bound by
\* the same rule as this one, freed at its own time limit.
SibBind ==
    /\ sibN = 0 /\ \A f \in Want : ~Held(f)
    /\ occ' = [f \in Fams |-> IF f \in Want THEN "sib" ELSE occ[f]] /\ sibN' = 1
    /\ UNCHANGED <<eng, toH, toE, hlp, web, otherN, due, bad, faults>>

SibFree ==
    /\ \E f \in Fams : occ[f] = "sib"
    /\ occ' = [f \in Fams |-> IF occ[f] = "sib" THEN "none" ELSE occ[f]]
    /\ UNCHANGED <<eng, toH, toE, hlp, web, otherN, sibN, due, bad, faults>>

Tick ==
    /\ ~due /\ due' = TRUE
    /\ UNCHANGED <<eng, toH, toE, hlp, web, env, bad, faults>>

Settled ==
    /\ eUp /\ due /\ lk /= "pending" /\ pst = "none" /\ bound = {} /\ taking = {}
    /\ toH = {} /\ toE = {} /\ cst \in {"stopped", "dropped"} /\ ~hUp
    /\ (cst = "stopped" => run = MaxRuns)
    /\ (browser => cb \notin {"none", "sent"} /\ ex \notin {"none", "sent"})
    /\ otherN = 1 /\ sibN = 1 /\ \A f \in Fams : occ[f] = "none"
Rest == Settled /\ UNCHANGED vars

-----------------------------------------------------------------------------

Next ==
    \/ UApprove \/ UDeny \/ UStop \/ EResendStop \/ EStopped \/ UStart \/ UDrop
    \/ URestore \/ EResendRestore
    \/ EResend \/ (\E m \in toE : ERecv(m)) \/ EPortExpire \/ EExpire \/ ECrash \/ ERestart
    \/ (\E m \in toH : LoseToH(m)) \/ (\E m \in toE : LoseToE(m))
    \/ HStart \/ HExit \/ (\E m \in toH : HRecvStop(m)) \/ (\E m \in toH : HRecvRestore(m))
    \/ (\E m \in toH : HRecv(m)) \/ HFin \/ HUnbind
    \/ BCallback \/ BExtra
    \/ (\E r \in Reqs, f \in Fams : LAccept(r, f)) \/ (\E r \in Reqs : LFwd(r))
    \/ (\E r \in Reqs, f \in Fams : LRefuse(r, f)) \/ (\E r \in Reqs, f \in Fams : LMiss(r, f))
    \/ (\E r \in Reqs : LNone(r))
    \/ (\E f \in Fams : OBind(f)) \/ (\E f \in Fams : OLeave(f)) \/ SibBind \/ SibFree
    \/ Tick \/ Rest

\* Time is fair only when TimeFair: the protocol's liveness duty is stated
\* from the moment the time limit passed (`...OnceDue`), so a run in which a
\* fault-free sign-in finishes first is a fair run too.
Fairness ==
    /\ WF_vars(EStopped) /\ WF_vars(EResend) /\ WF_vars(\E m \in toE : ERecv(m))
    /\ WF_vars(EPortExpire) /\ WF_vars(EExpire) /\ WF_vars(ERestart)
    /\ WF_vars(EResendStop) /\ WF_vars(EResendRestore) /\ WF_vars(HStart) /\ WF_vars(HExit)
    /\ WF_vars(\E m \in toH : HRecvStop(m)) /\ WF_vars(\E m \in toH : HRecvRestore(m))
    /\ WF_vars(\E m \in toH : HRecv(m))
    /\ WF_vars(HFin) /\ WF_vars(HUnbind)
    /\ WF_vars(\E r \in Reqs, f \in Fams : LAccept(r, f)) /\ WF_vars(\E r \in Reqs : LFwd(r))
    /\ WF_vars(\E r \in Reqs, f \in Fams : LRefuse(r, f)) /\ WF_vars(\E r \in Reqs, f \in Fams : LMiss(r, f))
    /\ WF_vars(\E r \in Reqs : LNone(r))
    /\ WF_vars(BCallback) /\ WF_vars(SibFree)
    /\ (TimeFair => WF_vars(Tick))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Properties *)

OneShotMeansAtMostOne == fwdN <= 1 /\ "stale" \notin bad
OneShotTakesTheCallback == ~(ex = "guest" /\ ~exDup)
\* Silo holds P only for the guest whose program asked.
NoStaleListener == bound /= {} => (hrun = Asked /\ hrst = AskedRst)
NoListenerAfterStop == cst \in {"stopped", "dropped"} => bound = {}
CodeOnlyToGuest == "code" \notin bad
\* The code never reaches another computer, through its own listener on P.
CodeStaysInItsComputer == "cross" \notin bad
NoCodeInRecord == "record" \notin bad

\* Liveness, from the moment the time limit passed (equal to Wave 2D's
\* LinkResolves and PortsEnd once time passes).
LinkResolvesOnceDue == [](due => <>(lk /= "pending"))
PortsEndOnceDue == [](due => <>[](pst = "none" /\ bound = {}))
\* Wave 2D's own forms, for runs with TimeFair.
LinkResolves == <>(lk /= "pending")
PortsEnd == <>[](pst = "none" /\ bound = {})

\* Positive progress: you approve, nothing crashes or is lost, the computer
\* keeps running the guest that asked, the time limit does not pass, and any
\* other program that took P lets it go: the code reaches the guest.
NoExcuse == faults = 0 /\ ~due /\ cst = "running" /\ hrst = AskedRst /\ lk /= "denied"
SignInCompletesIfNoFault ==
    ([]NoExcuse /\ <>(lk = "approved") /\ <>[](\A f \in Fams : occ[f] /= "other"))
        => <>(cb = "guest" \/ (ex = "guest" /\ exDup))
=============================================================================
```

#### `SignInFinal.cfg`

```
SPECIFICATION Spec
CONSTANTS
    MaxRuns = 2
    MaxRestores = 1
    MaxFaults = 1
    TimeFair = FALSE
    Rules = {"BindFirst", "StopCloses", "FinBare", "PortTTL", "BindOnce", "Linger", "Match", "AtomicTake", "BothFamilies", "RestoreCloses", "RetryBind"}
INVARIANTS
    TypeOK
    OneShotMeansAtMostOne
    OneShotTakesTheCallback
    NoStaleListener
    NoListenerAfterStop
    CodeOnlyToGuest
    CodeStaysInItsComputer
    NoCodeInRecord
PROPERTIES
    LinkResolvesOnceDue
    PortsEndOnceDue
    SignInCompletesIfNoFault
```

#### `SiloBoundaryV2.tla`

```tla
---------------------------- MODULE SiloBoundaryV2 ----------------------------
(***************************************************************************)
(* The secrets half of Wave 2D's SiloBoundary, widened to what one engine  *)
(* shares between computers and histories. Throwaway upfront trial.        *)
(*                                                                         *)
(* Two computers, each with its helper and its numbered policy (the set of *)
(* secret ids attached), Wave 2D's rules SeqGuard, LeaseFirst, LeaseRead   *)
(* and AckProof kept. One engine, one Keychain, and:                       *)
(*  - `secrets.add` as the engine's loop does it: three durable steps a    *)
(*    crash can fall between (the Keychain item, the log, the vault);      *)
(*  - Keychain items named by secret id (Wave 2D) or by history and id;    *)
(*  - a Keychain that is locked for a while, and an item you delete;       *)
(*  - the engine's saved state lost (a new history, ids from 1 again) and  *)
(*    later put back from a backup;                                        *)
(*  - links each computer's guest asks to open, holding no value or a real *)
(*    value it knows (from before, or echoed by a host);                   *)
(*  - positive progress: links are written, values reach the helpers.      *)
(* The network half (modes, hosts, connections, gvproxy) is Wave 2D's      *)
(* SiloBoundary, run again unchanged.                                      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, Sequences, TLC

CONSTANTS Comps, MaxAdds, MaxChanges, MaxFaults, Rules

Ids == 1..MaxAdds
Hists == {1, 2}
\* The n-th `secrets.add` you make types value Val(n), allowed only at Host(n).
Val(n) == IF n = 1 THEN "v1" ELSE "v2"
Host(n) == IF n = 1 THEN "h1" ELSE "h2"
Vals == {Val(n) : n \in 1..MaxAdds}
NoV == "none"
NoRow == [n |-> 0, live |-> FALSE]
NoAdd == [n |-> 0, id |-> 1, kc |-> FALSE, log |-> FALSE]
NoMH == [e |-> 0, vals |-> {}]
NoME == [e |-> 0, lacks |-> FALSE]
\* A Keychain item's name: Wave 2D's (the secret's id), or rule KcUnique's
\* (the history and the id, so no later history writes over it).
Name(h, i) == IF "KcUnique" \in Rules THEN <<h, i>> ELSE <<0, i>>
Names == ({0} \cup Hists) \X Ids
Row == [n : 0..MaxAdds, live : BOOLEAN]
Bad == {"record", "wrongval", "swap"}
LinkSt == {"none", "guest", "helper", "written", "dropped", "lost"}

VARIABLES
    \* engine, durable (the data directory's `engine/`)
    hist,     \* the history the engine's state belongs to
    rows,     \* secret rows by id: the add that typed it, live or deleted
    nid,      \* the next secret id
    adds,     \* history: `secrets.add` calls made so far (the n of Val(n))
    given,    \* history: values of the adds Silo accepted (the row reached the log)
    pols,     \* per computer: every policy (set of secret ids attached), in order
    told,     \* per computer: the epoch you were last told is in force
    chg,      \* attach and detach changes made (bounded)
    bk,       \* a backup of `engine/` taken just before its loss: a set of at most one
    \* lease files, one per computer (outside `engine/`)
    lease,
    \* engine, memory
    eUp, vval, vorph, kcRead, adding, need,
    \* the Keychain
    kc, kcLocked,
    kcDel,    \* you removed one of Silo's items in Keychain Access (once)
    \* helpers
    hUp, he, hatt, hv,
    \* messages (one slot each way per computer)
    mH, mE,
    \* each computer's link
    lst, lk,
    bad, faults

eDur == <<hist, rows, nid, adds, given, pols, told, chg, bk>>
eMem == <<eUp, vval, vorph, kcRead, adding, need>>
kcs == <<kc, kcLocked, kcDel>>
hlp == <<hUp, he, hatt, hv>>
msg == <<mH, mE>>
lnk == <<lst, lk>>
vars == <<eDur, lease, eMem, kcs, hlp, msg, lnk, bad, faults>>

W(c) == Len(pols[c])
Live(i) == rows[i].n > 0 /\ rows[i].live
\* A row the engine must have a value for: live, or deleted under Tombstone.
Kept(i) == rows[i].n > 0 /\ (rows[i].live \/ "Tombstone" \in Rules)
Typed == {Val(n) : n \in 1..adds}
\* What the engine can take out of a text: the vault, and the values it keeps
\* only for searching (OrphanSearch).
Red == ({vval[i] : i \in Ids} \cup vorph) \ {NoV}
\* Rule VaultGate (Wave 2D): while a row has no value, no text from a computer
\* is written. With OrphanSearch, also until the Keychain has been read.
GateClosed == \/ \E i \in Ids : Kept(i) /\ vval[i] = NoV
              \/ ("OrphanSearch" \in Rules /\ ~kcRead)
Held(c, i) == \E v \in Vals : <<i, v>> \in hv[c]
OkSwap(c, i) == \E e \in told[c]..W(c) : i \in pols[c][e]

MsgH == [e : Nat, vals : SUBSET (Ids \X Vals)]
MsgE == [e : Nat, lacks : BOOLEAN]

TypeOK ==
    /\ hist \in Hists /\ rows \in [Ids -> Row] /\ nid \in 1..(MaxAdds + 1)
    /\ adds \in 0..MaxAdds /\ given \subseteq Vals /\ chg \in 0..MaxChanges
    /\ \A c \in Comps : pols[c] \in Seq(SUBSET Ids) /\ W(c) \in 1..(2 * MaxChanges + MaxAdds + 1)
    /\ told \in [Comps -> Nat] /\ lease \in [Comps -> Nat]
    /\ eUp \in BOOLEAN /\ vval \in [Ids -> Vals \cup {NoV}] /\ vorph \subseteq Vals
    /\ kcRead \in BOOLEAN /\ need \in [Comps -> BOOLEAN]
    /\ adding \in [n : 0..MaxAdds, id : Ids, kc : BOOLEAN, log : BOOLEAN]
    /\ kc \in [Names -> Vals \cup {NoV}] /\ kcLocked \in BOOLEAN /\ kcDel \in BOOLEAN
    /\ hUp \in [Comps -> BOOLEAN] /\ he \in [Comps -> Nat] /\ hatt \in [Comps -> SUBSET Ids]
    /\ hv \in [Comps -> SUBSET (Ids \X Vals)]
    /\ mH \in [Comps -> MsgH] /\ mE \in [Comps -> MsgE] /\ Cardinality(bk) <= 1
    /\ lst \in [Comps -> LinkSt] /\ lk \in [Comps -> {"clean"} \cup Vals]
    /\ bad \subseteq Bad /\ faults \in 0..MaxFaults

Init ==
    /\ hist = 1 /\ rows = [i \in Ids |-> NoRow] /\ nid = 1 /\ adds = 0 /\ given = {}
    /\ pols = [c \in Comps |-> <<{}>>] /\ told = [c \in Comps |-> 1] /\ chg = 0 /\ bk = {}
    /\ lease = [c \in Comps |-> 1]
    /\ eUp = TRUE /\ vval = [i \in Ids |-> NoV] /\ vorph = {} /\ kcRead = TRUE
    /\ adding = NoAdd /\ need = [c \in Comps |-> FALSE]
    /\ kc = [x \in Names |-> NoV] /\ kcLocked = FALSE /\ kcDel = FALSE
    /\ hUp = [c \in Comps |-> TRUE] /\ he = [c \in Comps |-> 1] /\ hatt = [c \in Comps |-> {}]
    /\ hv = [c \in Comps |-> {}]
    /\ mH = [c \in Comps |-> NoMH] /\ mE = [c \in Comps |-> NoME]
    /\ lst = [c \in Comps |-> "none"] /\ lk = [c \in Comps |-> "clean"]
    /\ bad = {} /\ faults = 0

\* The engine's loop takes one input at a time: nothing else it does falls
\* between the steps of a `secrets.add`, but a crash can.
Idle == eUp /\ adding.n = 0

-----------------------------------------------------------------------------
(* `secrets.add`: the value goes to the Keychain item, the row to the log,   *)
(* then the value to the vault. Rule KcFirst: the item before the log;       *)
(* without it, the log first, as Wave 2D's sketch puts the Keychain write in *)
(* `followAndRecord`, after the input's slot is flushed.                     *)

UAdd ==
    /\ Idle /\ adds < MaxAdds /\ nid <= MaxAdds
    /\ adding' = [n |-> adds + 1, id |-> nid, kc |-> FALSE, log |-> FALSE]
    /\ adds' = adds + 1
    /\ UNCHANGED <<hist, rows, nid, given, pols, told, chg, bk, lease, eUp, vval, vorph, kcRead, need, kcs, hlp, msg, lnk, bad, faults>>

AddKc ==
    /\ eUp /\ adding.n > 0 /\ ~adding.kc /\ ~kcLocked
    /\ ("KcFirst" \in Rules \/ adding.log)
    /\ kc' = [kc EXCEPT ![Name(hist, adding.id)] = Val(adding.n)]
    /\ adding' = [adding EXCEPT !.kc = TRUE]
    /\ UNCHANGED <<eDur, lease, eUp, vval, vorph, kcRead, need, kcLocked, kcDel, hlp, msg, lnk, bad, faults>>

\* The Keychain refuses the write (locked). Before the log, the add fails; after
\* it, the row stands and the value is only in memory.
AddKcRefused ==
    /\ eUp /\ adding.n > 0 /\ ~adding.kc /\ kcLocked
    /\ ("KcFirst" \in Rules \/ adding.log)
    /\ IF adding.log
         THEN vval' = [vval EXCEPT ![adding.id] = Val(adding.n)]
         ELSE UNCHANGED vval
    /\ adding' = NoAdd
    /\ UNCHANGED <<eDur, lease, eUp, vorph, kcRead, need, kcs, hlp, msg, lnk, bad, faults>>

AddLog ==
    /\ eUp /\ adding.n > 0 /\ ~adding.log
    /\ ("KcFirst" \notin Rules \/ adding.kc)
    /\ rows' = [rows EXCEPT ![adding.id] = [n |-> adding.n, live |-> TRUE]]
    /\ nid' = nid + 1 /\ given' = given \cup {Val(adding.n)}
    /\ adding' = [adding EXCEPT !.log = TRUE]
    /\ UNCHANGED <<hist, adds, pols, told, chg, bk, lease, eUp, vval, vorph, kcRead, need, kcs, hlp, msg, lnk, bad, faults>>

AddDone ==
    /\ eUp /\ adding.n > 0 /\ adding.kc /\ adding.log
    /\ vval' = [vval EXCEPT ![adding.id] = Val(adding.n)]
    /\ adding' = NoAdd
    /\ UNCHANGED <<eDur, lease, eUp, vorph, kcRead, need, kcs, hlp, msg, lnk, bad, faults>>

-----------------------------------------------------------------------------
(* Your other calls *)

\* Attaching needs the value (Wave 2D). Each change is a new policy of that computer.
UAttach(c, i) ==
    /\ Idle /\ chg < MaxChanges /\ Live(i) /\ vval[i] /= NoV /\ i \notin pols[c][W(c)]
    /\ pols' = [pols EXCEPT ![c] = Append(@, @[W(c)] \cup {i})]
    /\ chg' = chg + 1
    /\ UNCHANGED <<hist, rows, nid, adds, given, told, bk, lease, eMem, kcs, hlp, msg, lnk, bad, faults>>

\* Bounded by the attaches before it, so it does not count as a change.
UDetach(c, i) ==
    /\ Idle /\ i \in pols[c][W(c)]
    /\ pols' = [pols EXCEPT ![c] = Append(@, @[W(c)] \ {i})]
    /\ UNCHANGED <<hist, rows, nid, adds, given, told, chg, bk, lease, eMem, kcs, hlp, msg, lnk, bad, faults>>

\* `secrets.delete`: every computer it is attached to gets a policy without it.
\* Wave 2D: the row, the vault's value and the Keychain item go. Rule
\* Tombstone: the row stays as deleted, and its value stays in the vault and
\* the Keychain, only to be searched for.
UDelete(i) ==
    /\ Idle /\ Live(i)
    /\ pols' = [c \in Comps |-> IF i \in pols[c][W(c)] THEN Append(pols[c], pols[c][W(c)] \ {i}) ELSE pols[c]]
    /\ IF "Tombstone" \in Rules
         THEN /\ rows' = [rows EXCEPT ![i] = [@ EXCEPT !.live = FALSE]]
              /\ UNCHANGED <<vval, kc>>
         ELSE /\ rows' = [rows EXCEPT ![i] = NoRow]
              /\ vval' = [vval EXCEPT ![i] = NoV]
              /\ kc' = [kc EXCEPT ![Name(hist, i)] = NoV]
    /\ UNCHANGED <<hist, nid, adds, given, told, chg, bk, lease, eUp, vorph, kcRead, adding, need, kcLocked, kcDel, hlp, msg, lnk, bad, faults>>

\* You type a row's value again in Silo's prompt (Wave 2D's proposed
\* `secrets.set_value`). The engine asks once it has read the Keychain. Rule
\* AskValue: it asks, and you answer (fair); without it, nothing asks you.
USetValue(i) ==
    /\ Idle /\ kcRead /\ Kept(i) /\ vval[i] = NoV
    /\ vval' = [vval EXCEPT ![i] = Val(rows[i].n)]
    /\ kc' = IF kcLocked THEN kc ELSE [kc EXCEPT ![Name(hist, i)] = Val(rows[i].n)]
    /\ UNCHANGED <<eDur, lease, eUp, vorph, kcRead, adding, need, kcLocked, kcDel, hlp, msg, lnk, bad, faults>>

-----------------------------------------------------------------------------
(* The engine *)

\* Rule LeaseFirst (Wave 2D): the lease file gets the epoch before it is sent.
EWriteLease(c) ==
    /\ Idle /\ lease[c] < W(c)
    /\ lease' = [lease EXCEPT ![c] = W(c)]
    /\ UNCHANGED <<eDur, eMem, kcs, hlp, msg, lnk, bad, faults>>

\* The policy of the lease's epoch, with the values the vault holds for it.
ESend(c) ==
    /\ Idle /\ (told[c] < lease[c] \/ need[c])
    /\ mH' = [mH EXCEPT ![c] = [e |-> lease[c],
                vals |-> {<<i, vval[i]>> : i \in {j \in pols[c][lease[c]] : Live(j) /\ vval[j] /= NoV}}]]
    /\ need' = [need EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<eDur, lease, eUp, vval, vorph, kcRead, adding, kcs, hlp, mE, lnk, bad, faults>>

\* Rule AckProof (Wave 2D): you are told an epoch once the helper applies it.
ERecvAck(c) ==
    /\ Idle /\ mE[c].e > 0
    /\ told' = [told EXCEPT ![c] = IF mE[c].e > @ THEN mE[c].e ELSE @]
    /\ need' = [need EXCEPT ![c] = (mE[c].e = W(c) /\ mE[c].lacks)]
    /\ mE' = [mE EXCEPT ![c] = NoME]
    /\ UNCHANGED <<hist, rows, nid, adds, given, pols, chg, bk, lease, eUp, vval, vorph, kcRead, adding, kcs, hlp, mH, lnk, bad, faults>>

\* A link the helper passes on. While the gate is closed: Wave 2D drops it;
\* rule HoldLinks leaves it with the helper, which hands it again later.
ERecvLink(c) ==
    /\ Idle /\ lst[c] = "helper"
    /\ ~(GateClosed /\ "HoldLinks" \in Rules)
    /\ IF GateClosed /\ "VaultGate" \in Rules
         THEN /\ lst' = [lst EXCEPT ![c] = "dropped"]
              /\ UNCHANGED bad
         ELSE /\ lst' = [lst EXCEPT ![c] = "written"]
              /\ bad' = bad \cup (IF lk[c] \in given /\ lk[c] \notin Red THEN {"record"} ELSE {})
    /\ UNCHANGED <<eDur, lease, eMem, kcs, hlp, msg, lk, faults>>

\* At start the engine reads the Keychain back. Rule DigestCheck: a value is
\* taken for a row only when its keyed digest is the row's `value_digest`.
\* Rule OrphanSearch: every value of Silo's items is kept for searching, the
\* rows' and those of no row (deleted, lost, or a write over).
ELoadAll ==
    /\ Idle /\ ~kcRead /\ ~kcLocked
    /\ kcRead' = TRUE
    /\ vval' = [i \in Ids |->
                  IF Kept(i) /\ kc[Name(hist, i)] /= NoV
                     /\ ("DigestCheck" \notin Rules \/ kc[Name(hist, i)] = Val(rows[i].n))
                  THEN kc[Name(hist, i)] ELSE NoV]
    /\ vorph' = IF "OrphanSearch" \in Rules THEN {kc[x] : x \in Names} \ {NoV} ELSE {}
    /\ UNCHANGED <<eDur, lease, eUp, adding, need, kcs, hlp, msg, lnk, bad, faults>>

\* Memory and sockets go. A link the helper holds stays with it under
\* HoldLinks; otherwise one in flight is lost.
ECrash ==
    /\ eUp /\ faults < MaxFaults
    /\ eUp' = FALSE /\ vval' = [i \in Ids |-> NoV] /\ vorph' = {} /\ kcRead' = FALSE
    /\ adding' = NoAdd /\ need' = [c \in Comps |-> FALSE]
    /\ mH' = [c \in Comps |-> NoMH] /\ mE' = [c \in Comps |-> NoME]
    /\ lst' = [c \in Comps |-> IF lst[c] = "helper" /\ "HoldLinks" \notin Rules THEN "lost" ELSE lst[c]]
    /\ faults' = faults + 1
    /\ UNCHANGED <<eDur, lease, kcs, hlp, lk, bad>>

ERestart ==
    /\ ~eUp /\ eUp' = TRUE
    /\ UNCHANGED <<eDur, lease, vval, vorph, kcRead, adding, need, kcs, hlp, msg, lnk, bad, faults>>

\* The Mac restarts with `engine/` gone: a new history, ids from 1 again. The
\* computers of the new history are new computers (their names never repeat,
\* Wave 2H's A3), so their helpers and leases start empty. A backup of
\* `engine/` taken just before is kept aside.
ELoseState ==
    /\ eUp /\ hist = 1 /\ faults < MaxFaults
    /\ bk' = {[rows |-> rows, nid |-> nid, pols |-> pols, told |-> told, lease |-> lease]}
    /\ hist' = 2 /\ rows' = [i \in Ids |-> NoRow] /\ nid' = 1
    \* A value with no Keychain item left is out of any rule's reach once
    \* `engine/` is gone: the property no longer asks for it.
    /\ given' = given \cap {kc[x] : x \in Names}
    /\ pols' = [c \in Comps |-> <<{}>>] /\ told' = [c \in Comps |-> 1] /\ lease' = [c \in Comps |-> 1]
    /\ eUp' = FALSE /\ vval' = [i \in Ids |-> NoV] /\ vorph' = {} /\ kcRead' = FALSE
    /\ adding' = NoAdd /\ need' = [c \in Comps |-> FALSE]
    /\ hUp' = [c \in Comps |-> FALSE] /\ hv' = [c \in Comps |-> {}]
    /\ he' = [c \in Comps |-> 1] /\ hatt' = [c \in Comps |-> {}]
    /\ mH' = [c \in Comps |-> NoMH] /\ mE' = [c \in Comps |-> NoME]
    /\ lst' = [c \in Comps |-> IF lst[c] \in {"guest", "helper"} THEN "lost" ELSE lst[c]]
    /\ faults' = faults + 1
    /\ UNCHANGED <<adds, chg, kcs, lk, bad>>

\* You put `engine/` back from that backup, after a restart of the Mac.
EPutBack ==
    /\ eUp /\ hist = 2 /\ bk /= {}
    /\ \E b \in bk : /\ hist' = 1 /\ rows' = b.rows /\ nid' = b.nid /\ pols' = b.pols /\ told' = b.told
                     /\ lease' = b.lease
                     \* As at a loss: a value neither an item nor a row holds is out of reach.
                     /\ given' = {v \in given : v \in {kc[x] : x \in Names}
                                                \/ \E i \in Ids : b.rows[i].n > 0 /\ Val(b.rows[i].n) = v}
    /\ bk' = {}
    /\ eUp' = FALSE /\ vval' = [i \in Ids |-> NoV] /\ vorph' = {} /\ kcRead' = FALSE
    /\ adding' = NoAdd /\ need' = [c \in Comps |-> FALSE]
    /\ hUp' = [c \in Comps |-> FALSE] /\ hv' = [c \in Comps |-> {}]
    /\ mH' = [c \in Comps |-> NoMH] /\ mE' = [c \in Comps |-> NoME]
    /\ lst' = [c \in Comps |-> IF lst[c] \in {"guest", "helper"} THEN "lost" ELSE lst[c]]
    /\ UNCHANGED <<adds, chg, he, hatt, kcs, lk, bad, faults>>

\* The Keychain is locked for a while (before the first unlock after a boot,
\* or an item class that follows the screen lock), then unlocked again.
KcLock ==
    /\ ~kcLocked
    /\ kcLocked' = TRUE
    /\ UNCHANGED <<eDur, lease, eMem, kc, kcDel, hlp, msg, lnk, bad, faults>>

KcUnlock ==
    /\ kcLocked /\ kcLocked' = FALSE
    /\ UNCHANGED <<eDur, lease, eMem, kc, kcDel, hlp, msg, lnk, bad, faults>>

\* You remove the item of a secret Silo still has a row for. (Removing the only
\* copy of a value Silo has no row for, after its history was lost, takes it out
\* of Silo's reach for good: no rule can search for it.)
KcDelete(x) ==
    /\ kc[x] /= NoV /\ ~kcDel /\ \E i \in Ids : Kept(i) /\ x = Name(hist, i)
    /\ kc' = [kc EXCEPT ![x] = NoV] /\ kcDel' = TRUE
    /\ UNCHANGED <<eDur, lease, eMem, kcLocked, hlp, msg, lnk, bad, faults>>

-----------------------------------------------------------------------------
(* Helpers *)

\* Rule SeqGuard (Wave 2D): only a newer epoch is applied. A value is kept
\* only for a secret the applied policy attaches.
HRecvStep(c) ==
    /\ hUp[c] /\ mH[c].e > 0
    /\ LET m == mH[c] IN
       IF m.e > he[c]
         THEN /\ he' = [he EXCEPT ![c] = m.e]
              /\ hatt' = [hatt EXCEPT ![c] = pols[c][m.e]]
              /\ hv' = [hv EXCEPT ![c] = {p \in hv[c] \cup m.vals : p[1] \in pols[c][m.e]}]
         ELSE /\ hv' = [hv EXCEPT ![c] = {p \in hv[c] \cup m.vals : p[1] \in hatt[c]}]
              /\ UNCHANGED <<he, hatt>>
    /\ UNCHANGED <<eDur, lease, eMem, kcs, hUp, mE, lnk, bad>>

HRecv(c) == HRecvStep(c) /\ mH' = [mH EXCEPT ![c] = NoMH] /\ UNCHANGED faults
HRecvDup(c) == HRecvStep(c) /\ faults < MaxFaults /\ faults' = faults + 1 /\ UNCHANGED mH

\* The helper tells the engine the epoch it applies, and whether it lacks a
\* value, when it has something to tell.
HAck(c) ==
    /\ hUp[c] /\ mE[c].e = 0
    /\ (he[c] > told[c] \/ \E i \in hatt[c] : ~Held(c, i))
    /\ mE' = [mE EXCEPT ![c] = [e |-> he[c], lacks |-> \E i \in hatt[c] : ~Held(c, i)]]
    /\ UNCHANGED <<eDur, lease, eMem, kcs, hlp, mH, lnk, bad, faults>>

\* The helper ends, and the computer with it: the guest's link is lost.
HCrash(c) ==
    /\ hUp[c] /\ faults < MaxFaults
    /\ hUp' = [hUp EXCEPT ![c] = FALSE] /\ hv' = [hv EXCEPT ![c] = {}]
    /\ mH' = [mH EXCEPT ![c] = NoMH]
    /\ lst' = [lst EXCEPT ![c] = IF @ \in {"guest", "helper"} THEN "lost" ELSE @]
    /\ faults' = faults + 1
    /\ UNCHANGED <<eDur, lease, eMem, kcs, he, hatt, mE, lk, bad>>

\* Rule LeaseRead (Wave 2D): a helper starts from its lease, with no value.
HRestart(c) ==
    /\ ~hUp[c]
    /\ hUp' = [hUp EXCEPT ![c] = TRUE] /\ he' = [he EXCEPT ![c] = lease[c]]
    /\ hatt' = [hatt EXCEPT ![c] = pols[c][lease[c]]] /\ hv' = [hv EXCEPT ![c] = {}]
    /\ UNCHANGED <<eDur, lease, eMem, kcs, msg, lnk, bad, faults>>

\* The helper swaps the placeholder of secret i, in a request to i's host,
\* for the value it holds for i.
HSwap(c, i, v) ==
    /\ hUp[c] /\ i \in hatt[c] /\ <<i, v>> \in hv[c]
    /\ bad' = bad \cup (IF Live(i) /\ v /= Val(rows[i].n) THEN {"wrongval"} ELSE {})
                  \cup (IF ~OkSwap(c, i) THEN {"swap"} ELSE {})
    /\ UNCHANGED <<eDur, lease, eMem, kcs, hlp, msg, lnk, faults>>

-----------------------------------------------------------------------------
(* Guests *)

\* The guest asks to open a URL, once: holding no value, or a value you typed
\* into Silo that it knows (it was in the computer before, or a host echoed it).
GLink(c, x) ==
    /\ hUp[c] /\ lst[c] = "none"
    /\ lst' = [lst EXCEPT ![c] = "guest"] /\ lk' = [lk EXCEPT ![c] = x]
    /\ UNCHANGED <<eDur, lease, eMem, kcs, hlp, msg, bad, faults>>

HLink(c) ==
    /\ hUp[c] /\ lst[c] = "guest"
    /\ lst' = [lst EXCEPT ![c] = "helper"]
    /\ UNCHANGED <<eDur, lease, eMem, kcs, hlp, msg, lk, bad, faults>>

\* Nothing is left for the protocol to do. TLC's deadlock check stays on for
\* every other state.
Settled ==
    /\ eUp /\ adding.n = 0 /\ kcRead
    /\ \A c \in Comps : /\ hUp[c] /\ mH[c].e = 0 /\ mE[c].e = 0 /\ ~need[c]
                        /\ told[c] = W(c) /\ lease[c] = W(c) /\ he[c] = W(c)
                        /\ lst[c] \notin {"guest", "helper"}
Rest == Settled /\ UNCHANGED vars

-----------------------------------------------------------------------------

Next ==
    \/ UAdd \/ AddKc \/ AddKcRefused \/ AddLog \/ AddDone
    \/ \E c \in Comps, i \in Ids : UAttach(c, i) \/ UDetach(c, i)
    \/ \E i \in Ids : UDelete(i) \/ USetValue(i)
    \/ \E c \in Comps : EWriteLease(c) \/ ESend(c) \/ ERecvAck(c) \/ ERecvLink(c)
    \/ ELoadAll \/ ECrash \/ ERestart \/ ELoseState \/ EPutBack
    \/ KcLock \/ KcUnlock \/ (\E x \in Names : KcDelete(x))
    \/ \E c \in Comps : HRecv(c) \/ HRecvDup(c) \/ HAck(c) \/ HCrash(c) \/ HRestart(c) \/ HLink(c)
    \/ \E c \in Comps, i \in Ids, v \in Vals : HSwap(c, i, v)
    \/ \E c \in Comps, x \in {"clean"} \cup Vals : x \in {"clean"} \cup Typed /\ GLink(c, x)
    \/ Rest

\* The Keychain may lock and unlock for ever; the engine tries a refused read
\* again, so a read happens if the Keychain is unlocked infinitely often (SF).
Fairness ==
    /\ WF_vars(AddKc \/ AddKcRefused) /\ WF_vars(AddLog) /\ WF_vars(AddDone)
    /\ SF_vars(ELoadAll) /\ WF_vars(ERestart) /\ WF_vars(KcUnlock)
    /\ ("AskValue" \in Rules => \A i \in Ids : WF_vars(USetValue(i)))
    /\ \A c \in Comps : /\ WF_vars(EWriteLease(c)) /\ WF_vars(ESend(c)) /\ WF_vars(ERecvAck(c))
                        /\ WF_vars(ERecvLink(c)) /\ WF_vars(HRecv(c)) /\ WF_vars(HAck(c))
                        /\ WF_vars(HRestart(c)) /\ WF_vars(HLink(c))

Spec == Init /\ [][Next]_vars /\ Fairness

\* The two computers play the same part: used only by safety runs.
CompSym == Permutations(Comps)

-----------------------------------------------------------------------------
(* Properties *)

\* No value you ever typed into Silo is written to the record, after a delete,
\* a restart, or a history lost or put back. (Wave 2D's SecretNeverRecorded
\* exempted a deleted secret.)
NeverRecorded == "record" \notin bad
\* A helper swaps for a secret only the value you typed for that secret: no
\* other secret's value goes to its hosts.
SwapOwnValue == "wrongval" \notin bad
\* Wave 2D's: a value is swapped only under a policy at or after the one you
\* were told of that attaches it.
NoUnauthorizedSecretSwap == "swap" \notin bad
\* Wave 2D's, per computer: once you are told a secret is detached or deleted
\* there (and no later policy attaches it), that helper holds no value of it.
ValueWiped == \A c \in Comps, i \in Ids :
                 (hUp[c] /\ \A e \in told[c]..W(c) : i \notin pols[c][e]) => ~Held(c, i)
ToldIsLeased == \A c \in Comps : told[c] <= lease[c]
HelperNotBehind == \A c \in Comps : hUp[c] => he[c] >= told[c]
\* The engine never drops a link because its vault is not complete.
NoLinkDropped == \A c \in Comps : lst[c] /= "dropped"

\* Liveness. Every link a guest asks for is written, unless a crash took it.
LinksWritten == \A c \in Comps : (lst[c] \in {"guest", "helper"}) ~> (lst[c] \in {"written", "lost", "dropped"})
LinksNotLostIfNoFault == [](faults = 0) => \A c \in Comps : (lst[c] = "guest") ~> (lst[c] = "written")
\* The vault ends complete, and every running helper holds the value of every
\* live secret it applies: swaps resume with no value typed again, or once you
\* typed it at Silo's prompt.
VaultCompletes == <>[](~GateClosed)
SwapsResume == <>[](\A c \in Comps : hUp[c] => \A i \in hatt[c] : Live(i) => Held(c, i))
\* Every change reaches each helper and is told to you.
Converges == <>[](eUp /\ \A c \in Comps : hUp[c] /\ told[c] = W(c) /\ he[c] = W(c))
=============================================================================
```

#### `BFinalB.cfg` (config B, the final run)

```
SPECIFICATION Spec
CONSTANTS
    Comps = {"c1"}
    MaxAdds = 2
    MaxChanges = 1
    MaxFaults = 1
    Rules = {"KcFirst", "KcUnique", "DigestCheck", "Tombstone", "OrphanSearch", "HoldLinks", "AskValue", "VaultGate"}
INVARIANTS
    TypeOK
    NeverRecorded
    SwapOwnValue
    NoUnauthorizedSecretSwap
    ValueWiped
    ToldIsLeased
    HelperNotBehind
    NoLinkDropped
PROPERTIES
    LinksWritten
    LinksNotLostIfNoFault
    VaultCompletes
    SwapsResume
    Converges
```

#### `BSafetyAsym.cfg` (config A, safety)

```
SPECIFICATION Spec
CONSTANTS
    Comps = {c1, c2}
    MaxAdds = 1
    MaxChanges = 2
    MaxFaults = 1
    Rules = {"KcFirst", "KcUnique", "DigestCheck", "Tombstone", "OrphanSearch", "HoldLinks", "AskValue", "VaultGate"}
INVARIANTS
    TypeOK
    NeverRecorded
    SwapOwnValue
    NoUnauthorizedSecretSwap
    ValueWiped
    ToldIsLeased
    HelperNotBehind
    NoLinkDropped
SYMMETRY CompSym
```

#### `BLiveA.cfg` (config A, liveness without faults)

```
SPECIFICATION Spec
CONSTANTS
    Comps = {"c1", "c2"}
    MaxAdds = 1
    MaxChanges = 2
    MaxFaults = 0
    Rules = {"KcFirst", "KcUnique", "DigestCheck", "Tombstone", "OrphanSearch", "HoldLinks", "AskValue", "VaultGate"}
INVARIANTS
    TypeOK
    NeverRecorded
    SwapOwnValue
    NoUnauthorizedSecretSwap
    ValueWiped
    ToldIsLeased
    HelperNotBehind
    NoLinkDropped
PROPERTIES
    LinksWritten
    LinksNotLostIfNoFault
    VaultCompletes
    SwapsResume
    Converges
```

#### `SiloBoundaryV2Checks.tla` (used only by the rule-off runs)

```tla
---- MODULE SiloBoundaryV2Checks ----
EXTENDS SiloBoundaryV2
\* Structural: the engine believes a row's value only when it is the value you
\* typed for that row. Names the mechanism behind SwapOwnValue.
VaultIsOwnValue == \A i \in Ids : (Kept(i) /\ vval[i] /= NoV) => vval[i] = Val(rows[i].n)
\* The vault ends complete unless you removed one of Silo's Keychain items:
\* tells apart a gap the protocol made from one you made.
VaultCompletesUnlessYouRemovedAnItem == <>[](~GateClosed \/ kcDel)
====
```

#### `AttackBoundary.tla` (K1, on Wave 2D's spec)

```tla
---- MODULE AttackBoundary ----
EXTENDS SiloBoundary
\* K1. The plan's promise without Wave 2D's escape: no link that holds S's real
\* value is written while the engine cannot take it out, whether or not S still
\* exists. The only step that consumes a link without a fault is ERecvLink; it
\* writes unless VaultGate drops it.
NoValueWrittenEver ==
  [][~(\E m \in toE : /\ m.k = "link" /\ m.b /\ ~eVault
                      /\ ~(sExists /\ "VaultGate" \in Rules)
                      /\ m \notin toE' /\ eUp' /\ faults' = faults)]_vars
====
```

The mutants of section 2.6 are Wave 2D's specs with one line changed:

```
MutDropLinks   ERecvLink:  IF sExists /\ ~eVault /\ "VaultGate" \in Rules   ->  IF TRUE
MutNoForward   BForward:   IN IF Allows(p, h)                               ->  IN IF Allows(p, h) /\ faults > 0
MutNeverBinds  HRecv:      ELSE IF squat \/ (used /\ "BindOnce" \in Rules)  ->  ... \/ faults = 0
MutV2NeverBinds (SiloSignInV2) HRecv: ELSE IF (\E f \in Want : occ[f] /= "none") \/ (used /\ "BindOnce" \in Rules)  ->  ... \/ faults = 0
```

## 4. `state` and the port in the programs Silo runs

Wave 2D's `Match` forwards only the request to the `redirect_uri` path that carries the link's
`state`. Read against the repository's reports and the programs installed on this Mac (`strings`
of the binaries; Gemini CLI's JavaScript):

| Program | Redirect it sends | Its own listener | `state` | Source |
|---|---|---|---|---|
| Claude Code 2.1.333, sign-in | `http://localhost:${port}/callback`, or `https://platform.claude.com/oauth/code/callback` for the pasted code | `.listen(port ?? 0, "127.0.0.1")`, next to its `state` check | Checked: "Invalid state parameter. Close this tab and try again from Claude Code." | The binary |
| Claude Code 2.1.331, `mcp login` | `http://localhost:50946/callback`, a new port each time | | | `sign-in-from-a-computer`'s notes, 24 November |
| Codex 0.172.0, ChatGPT sign-in | `localhost`, path `/auth/callback` (the strings `http://localhost:` and `/auth/callback`) | A default port, and "the registered fallback port" when the default is taken | Checked: "login callback state mismatch", "missing state" | The binary's strings. The default port's number is not a string there and was not read |
| Codex 0.172.0, `mcp login` | `http://127.0.0.1:37285/callback/<id>`, a new port each time | | | The same notes |
| Codex, `login --device-auth` | None: you type a code at `auth.openai.com/codex/device` | None | | `research/2026-11-25-first-run-option-a/transcript.md` |
| Gemini CLI 0.26.0, Google sign-in | `http://localhost:${capturedPort}/oauth2callback` | `.listen(port, OAUTH_CALLBACK_HOST or "localhost")` | Checked: a state mismatch is refused as a possible CSRF attack | Its `oauth2.js` |
| Gemini CLI 0.26.0, MCP sign-in | `http://localhost:${port}/oauth/callback`, a port the system picks unless `OAUTH_CALLBACK_PORT` is set | `.listen(port)` on every address; 404 for any other path; gives up after 5 minutes | Checked | Its `mcp/oauth-provider.js` |

What follows:

- **Every redirect seen names `localhost`, or `127.0.0.1` for Codex's MCP sign-in.** So LA1
  applies to almost every sign-in. Only the `127.0.0.1` one is safe from L1 without it.
- **Every program whose code was read checks `state` and has a callback path.** `Match` fits
  them. None uses
  `response_mode=form_post` or a token in the fragment. A link without `state` should still be
  matched by its path, and the app should say so when you approve it.
- **Codex's binary holds the request `GET /cancel HTTP/1.1`**, next to its sign-in's scopes. It
  reads as Codex cancelling an earlier sign-in that holds its port; it was not run here. If so, a
  `codex login` on your Mac while a computer's sign-in holds that port sends `/cancel` to Silo's
  listener. With `Match` it gets 404. Without it (the engine as built, and `mvp-api-v2`'s "forwards
  one response"), the first request takes the one forward: `/cancel` would be forwarded into the
  computer and could end the computer's own sign-in.
- **A fixed port.** Codex's default port is the same in every computer. Two computers signing in
  to Codex within one port's time limit meet L3; with the core's `hostPortTaken`, the second
  approval is refused with `port_busy` and stays pending until the first port ends.
- **The programs' own waits are short.** Gemini's MCP sign-in gives up after 5 minutes; Wave 2D
  proposed a 10-minute limit for the one-shot port (`oneshot_port_ttl_ns`).
- **Claude Code's pasted code** (`code=true`, the manual redirect URL) needs no port at all: in a
  terminal it takes the redirect URL pasted. The plan's notes measured it.

## 5. Plan challenges

Only what Wave 2D's section 7 and Wave 2H's section 5 do not already raise.

- **`secret-placeholder` (taken): "Each secret has its own placeholder in each computer", swapped
  "only for the computer the placeholder belongs to".** A fork's disk is a copy of its parent's,
  so every file in it that holds the secret (an `.env`, `~/.config/gh/hosts.yml`, an MCP config)
  holds the parent's placeholder. The built `fork` attaches nothing (`core.zig`, `fork` adds only
  the row). Once you attach the secret to the fork, its helper swaps only the fork's own
  placeholder, so every program in the fork that read the parent's sends it unswapped and fails.
  The case: you fork `main` to try a migration; `gh` in the fork sends the parent's placeholder to
  GitHub and gets 401. Wave 2D took the decision's side against the code (`silo-secret-<id>` in
  every computer); this is the case against the decision. In its place: a computer's helper also
  swaps the placeholders of the computers it was forked from, for the secrets attached to it; the
  record notes which computer sent the request, which the helper knows from the connection. Or one
  placeholder per secret, with the computer read from the connection: #395's case (a check that a
  key was given to this computer passes any computer's) is then answered by the helper, which
  swaps only for computers the secret is attached to.
- **`how-effects-work`: "Ids are never reused".** Wave 2H's challenge covers files, sockets, keys
  and launchd jobs named by id. Keychain items are named outside `engine/` too, and K3 shows what a
  repeated item name does: one secret's value sent to another secret's host. The rule Wave 2H
  proposes ("a name outside the engine uses an id that no history repeats") should list Keychain
  items by name.
- **`guides/engineering.md`, "What the trial must pass".** Wave 2H proposes a second liveness
  property: with no fault, the operation succeeds. Two more lines are needed for it to catch
  anything:
  - "Fairness never forces time." With `WF_vars(Tick)`, any "completes if no fault" property
    passes, since every fair run reaches the time limit first. State what must happen once a
    limit passed from that moment (`[](due => <>...)`).
  - "The planted fault for a liveness property works only after a fault." The zero-dead-action
    gate catches a mutant that never acts, since some action never fires, but not one that acts
    only after a fault. Such mutants of Wave 2D's two models pass its final runs with zero dead
    actions (K6, L4).

## 6. What was verified and what was not

**Run on polarzero's Mac, 1–2 December 2026** (M4 Max, 16 cores, 64 GB, macOS 26.5; TLC 2.19
from `tla2tools.jar` 1.7.4 on Homebrew's OpenJDK 25.0.1), with other agents' TLC runs sharing the
cores:

- Wave 2D's specs and configurations, extracted from its report at `de84a3cf9`, reproduced with
  its own numbers (both `SiloSignIn` runs and the `SiloBoundary` final run).
- Wave 2D's `SiloBoundary` with one property added and no action changed: K1. Three mutants of
  Wave 2D's specs: K6 and L4.
- `SiloSignInV2`'s final run, `SiloBoundaryV2`'s config B final run and config A safety run
  and its fault-free liveness run, every rule switched off of section 3.3, and the three planted faults.
- On this Mac, with Python sockets and `curl` (no browser): `localhost` resolves to `::1` then
  `127.0.0.1`; a request to `localhost:P` reached a listener on `[::1]:P` while another held
  `127.0.0.1:P`; with `[::1]:P` held first, a bind of `127.0.0.1:P` succeeded and one of
  `[::1]:P` failed; with both held (`SO_REUSEADDR`, no `SO_REUSEPORT`, `IPV6_V6ONLY`), binds of
  `[::1]:P`, `127.0.0.1:P` and `0.0.0.0:P` by another socket failed, and a dual-stack `[::]:P`
  bound but received none of the requests to `localhost`, `127.0.0.1` or `[::1]`.
- The installed Claude Code 2.1.333 and Codex 0.172.0 binaries read with `strings`, and Gemini CLI
  0.26.0's JavaScript, for their redirects, listeners and `state` checks (section 4).
- The files lived in `/tmp/silo-tla-wave3e/` and were deleted after the runs. No `.tla` or `.cfg`
  file was committed.

**Read, not run:** `engine/src/core/` (`moves.zig`, `input.zig`, `core.zig` around restore,
fork, links and ports), `engine/src/loop/` (`secret_vault.zig`, `inputs.zig`, `datadir.zig`,
`runtime.zig` for the seal key), `engine/src/protocol/api.zig` for the placeholder and the value
digest, the plan entries cited, and the reports cited. No Zig test was run.

**Noticed on the way:** `engine/src/core/input.zig:15-16` says the value digest is made "with a
key the engine's files never hold", while `engine/src/loop/datadir.zig:210-213` keeps that key in
`engine/seal.key`. SA4 relies on the second: a put-back `engine/` brings its own key, so its rows'
digests can be checked. The comment no longer describes the code.

**Not done:**

- No Keychain was written. Whether `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` items can be
  read by an engine that starts while the screen is locked, whether a LaunchAgent started at login
  can read them before the first unlock, and whether a new build of the engine reads them without
  a prompt are all to measure on a Mac (a Mac kit test: an item made by one build, read by another
  under a locked screen).
- No browser was driven. Safari's and Chrome's order between `::1` and `127.0.0.1` for
  `localhost` was not measured; the model lets the browser choose either address someone holds,
  which covers both orders.
- No computer ran, no restore was made and no sign-in finished. Every hostile test implied by
  section 3.5's tables is still to write.
- R1 to R3 are reasoned only. The network half of Wave 2D's model was reproduced and its vacuity
  shown, but no positive forwarding property was model-checked.
- The bounds are small. `SiloBoundaryV2` checks two computers with one secret (config A), and one
  computer with two secrets across two histories (config B); not two computers with two secrets
  across histories at once. Config A's liveness was run without faults. `SiloSignInV2` has one
  link, one other program binding one address once, and one other computer's port binding once.
- The fault "`engine/` lost and later put back" is one step each way, at a Mac restart; a put-back
  of an `engine/` older than the computers' leases was not modelled.
