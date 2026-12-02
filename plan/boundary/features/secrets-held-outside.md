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
