# Secrets the computer cannot read

## The choice

An agent's part, 22 November 2026. An agent in main needs your GitHub token. You type it in Silo's
own prompt. Main holds only a placeholder. An agent that prints its environment or posts it to
paste.rs sends the placeholder, and the real token goes out only on requests to api.github.com.

The options:

- Build it (recommended). The real value never enters the computer or the record. It costs two
  things. Silo has to open the encrypted connection to the hosts that get a secret, with a
  certificate the computer trusts. And a program that computes something from the secret inside the
  computer, such as the signature AWS asks for on each request, cannot work with a placeholder. How
  to serve those is to find out.
- Leave it out. You paste secrets into the computer as you do today. It costs the secret: every
  agent in the computer can read it and send it to any host the rules allow.

Recommended: build it. The secret is the private data an agent must not carry out, and keeping it
outside is the one way to be sure it does not.

## In MVP (28 November 2026)

An agent's part, on polarzero's direction. Moved into the `mvp` stage for plain values sent as-is
(such as API keys and tokens). In MVP you enter and attach secrets directly in the Swift Mac app's
prompt outside any chat; agent-initiated secret asks inside a computer (`secret-asked-mid-task`)
and non-swap secrets (`ssh-keys`, `exchanged-tokens`, `cloud-credentials`) stay after MVP.

## Audit notes (December 2026)

An agent's part, 2 December 2026. Two TLA+ trials of the vault and the policy, and three rounds of
attacks on the boundary prototype, found what follows
(`research/2026-12-01-boundary-secrets-links-tla-and-audit`,
`research/2026-12-01-boundary-oauth-tla-counter-audit`,
`research/2026-12-01-boundary-parsers-exploit-audit`, `research/2026-12-01-boundary-wave3-hardening`,
`research/2026-12-02-boundary-and-storage-wave5-counter-audit`). The reports are on their audit
branches, not yet on `main`.

**Where the values are kept.**

1. The engine keeps each value in the macOS Keychain and reads it back when it starts. Today the
   vault is in memory only: after a restart, a URL a computer asks to open goes into the record
   with a secret's value in it, and a test asserts that behaviour.
2. `secrets.add` writes the Keychain item first, then flushes the log, then fills the vault. In the
   other order, a crash between the two leaves a secret with no value anywhere, and nothing asks
   you for it.
3. Keychain item names never repeat: the history's 128-bit id with the secret's id, or a random id
   per secret. Named by the secret's id alone, a new history gives an old secret a new secret's
   value, and the helper sends it to the old secret's host (TLC, 17 states).
4. A value read from the Keychain is used only if its digest matches the row's `value_digest`.
5. At start, the engine reads every Silo item before it writes any text that came from a computer.
   Values with no row (deleted, of a lost history, of an add that crashed) are kept for searching
   only.
6. While a value is missing, links wait instead of being dropped, and the app names the secret and
   the call that gives it. "Locked" is tried again; "not found" asks you. Items go in the data
   protection keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and an access group,
   so that an engine restarting at 3 a.m. behind a locked screen reads them; both to measure.
7. A deleted secret is swapped no more, at once. Its value is still searched for until you say it is
   revoked: deleting it in Silo does not revoke it at GitHub. `secrets.delete` ends only once every
   helper that held the value applied a policy without it.

**What a reply can carry back.** A host allowed for a secret can send the value back to the
program. It did, nine ways, in the first prototype, and in new ways after each round of fixes. The
20 patches of the reports close every way found:

- Every byte the host sends after a request that carried the value is searched: 1xx heads (`100`,
  `101`, `103`), the stream after a `101`, every WebSocket frame (with a ping between two fragments,
  masked frames, RSV2 and RSV3), and trailers.
- No compressed byte is sent before what it decodes to was searched. A zstd block is held until it
  is whole; a reply whose coding stops before its body ends is cut; bytes a decoder skips (zstd
  skippable frames, a gzip name, comment or extra field, brotli metadata) are cut or written again
  without them. A 32 KB compressed reply that cost the boundary 2.1 GiB now costs 25 MiB.
- What one or two readers decode is searched: percent, JSON, JavaScript and HTML escapes as their
  standards read them (`&sol;`, `&#x00002F;`, `&#43` with no `;`), lines an event stream joins, and
  UTF-16. Before the last patches, 17 of 18 writer-and-mode pairs leaked on each path.
- A search for runs of 12 characters answers guesses: an API that stores and reads back what it is
  given gave back a 53-byte key in 1,143 echoes.

How far the search goes (one or two readers, base64 inside a longer base64 such as HTTP Basic
credentials, which a search for the value's own base64 misses two times in three, and hex) is
polarzero's to rule, under `secret-values`.

**The app's own logs.** `secret-never-written-down` covers the record, logs and events. The app's
trace and the `app.log` that `launch-traced.sh` saves are logs too. A trace field is a count, an id
or a name from the code, and a test in the real app types a known value into the secret field with
`--trace full`, then searches the trace and `app.log` for it
(`research/2026-12-01-apptracer-and-liquid-glass-audit`).

**Placeholders.** `secret-placeholder` gives each secret its own placeholder in each computer; the
built engine uses `silo-secret-<id>` in every computer. The two cost different things in a fork
(`forking-a-computer`'s audit notes). polarzero rules on which.

## Protocol model

An agent's part, 2 December 2026, on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with
`tools/tla/tlc -workers 4` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25.0.1 from Homebrew), deadlock
checking on, no `-deadlock`, `-simulate`, `-dfid` or `--allow-dead-actions` on the final run. The
spec is the counter-audit's `SiloBoundaryV2` (`research/2026-12-01-boundary-oauth-tla-counter-audit/`):
two computers sharing secrets, one Keychain, `secrets.add` as three durable steps a crash can fall
between, a Keychain that locks and loses items, and `engine/` lost (ids from 1 again) and put back.
The only change: `GLink`'s guard (the value is one you typed) moved inside `GLink`, so TLC's
coverage names it. The configuration lists the 30 actions on `\* ACTIONS:` lines. No `.tla` or
`.cfg` file is in the repository.

- **The final run.** `BFinalB.cfg`: one computer, two secrets, a history lost and put back, one
  fault, every rule (`KcFirst`, `KcUnique`, `DigestCheck`, `Tombstone`, `OrphanSearch`,
  `HoldLinks`, `AskValue`, `VaultGate`), eight invariants and five temporal properties
  (`LinksWritten`, `LinksNotLostIfNoFault`, `VaultCompletes`, `SwapsResume`, `Converges`):
  16,383,482 states generated, 2,571,146 distinct, graph depth 33, no error, in 38 min 29 s. The
  same numbers as the counter-audit's run.
- **Zero dead actions.** Each of the 30 actions besides `Init` fired. `HSwap` and `Rest` fire only
  into states already found (`HSwap` changes only the history variable `bad`, which stays empty).
- **Planted faults, each caught.**
  - `DigestCheck` and `KcUnique` off: `SwapOwnValue` in 17 states. History 1's secret 1 is added;
    `engine/` is lost; history 2's secret 1 is added and its Keychain write replaces item `1`;
    `engine/` is put back; the engine loads the item; the secret is attached and sent; the helper
    swaps history 2's value for history 1's secret. With every invariant checked, TLC stops first
    at `NeverRecorded`, 15 states (rule 3 off alone, the counter-audit's row).
  - Progress, an engine that drops every link while no fault has happened (`MaxAdds = 1`):
    `LinksNotLostIfNoFault` in 8 states, then a loop.
- **Not run here.** `BSafetyAsym.cfg` (two computers sharing one secret, symmetry): 501,115,461
  states generated in the counter-audit's run, too long for four workers on a shared machine. Its
  result stands from that report: no error, 51,323,906 distinct, depth 42, zero dead actions.

**Counterexamples found while designing.** None new: the spec passed as printed. The counter-audit's
counterexamples (K1 to K6) and the rule each led to stand.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `NeverRecorded` | safety | `zig build loop-sim`: `secret_never_written` in `sim/loop_sim.zig`, held across restarts, deletes and a rebuild (`sim/actions.zig`'s lost `engine/`), with a Keychain in `io.sim_sys` that keeps items across a rebuild |
| `SwapOwnValue` | safety | `loop/secret_vault.zig` unit test: a value whose digest is not the row's is refused at load; `zig build loop-sim`: a rebuild, an add, a put-back, then every value the world's helper is handed matches the world's `given` |
| `NoUnauthorizedSecretSwap`, `ValueWiped`, `HelperNotBehind`, `ToldIsLeased` | safety | `zig build helper-sim`: Wave 2D's laws, per computer, with two computers sharing a secret |
| `NoLinkDropped` | safety | `zig build loop-sim`: no `link_requested` is counted dropped; `zig build helper-sim`: the helper keeps a link until the engine takes it |
| `TypeOK` | safety | `core/invariants.zig` `checkState`, under `zig build sim` |
| `LinksNotLostIfNoFault`, `LinksWritten` | liveness | `zig build helper-sim`: law `a_link_is_written` in `sim/laws.zig`; planted fault: an engine that writes links only after a fault |
| `VaultCompletes`, `SwapsResume` | liveness | `zig build loop-sim`: after every restart every secret's value is back before the first word of a driver is applied, unless the simulated Keychain lost the item, and then once the simulated user answers the prompt |
| `Converges` | liveness | `zig build helper-sim`: `policy_converges`, with two computers |
| `UAdd`, `AddKc`, `AddKcRefused`, `AddLog`, `AddDone`, `ECrash`, `ERestart` | fault | `zig build loop-sim`: crash points between the Keychain write, the slot flush and `followAndRecord` |
| `ELoseState`, `EPutBack` | fault | `zig build loop-sim`: `sim/actions.zig`'s rebuild with the Keychain kept, and a put-back of an earlier `engine/` copy |
| `KcLock`, `KcUnlock`, `KcDelete`, `ELoadAll` | environment | A Keychain in `io.sim_sys` that refuses for a while and loses an item, under `zig build loop-sim` |
| `HCrash`, `HRestart`, `HRecvDup`, `HLink`, `GLink`, `HSwap` | fault, guest | `zig build helper-sim`: actions of `sim/actions.zig` in the helper world |
| `UAttach`, `UDetach`, `UDelete`, `USetValue` | input | `sim/gen.zig`'s random calls, under `zig build sim` and `zig build loop-sim` |
