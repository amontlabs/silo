# Network modes (v3)

An agent's part, 2 December 2026 (ruling taken under polarzero's delegation after the `feat/phase2-boundary` review challenge). Replaces `network-modes-v2`.

## Why this replaces `network-modes-v2`

`network-modes-v2` refused the ECH extension (`0xfe0d`) unconditionally in limited mode. Chromium/Playwright sends a GREASE `0xfe0d` extension even without an ECH configuration, which would needlessly break TLS-terminated (`.read`) hosts.

- On **passed-through (`.pass`)** connections in limited mode, Silo relies on the outer SNI to enforce the host allowlist, so `0xfe0d` remains refused.
- On **TLS-terminated (`.read`)** connections, Silo terminates TLS itself and inspects the decrypted request directly; a genuine ECH client aborts itself with `ech_required`, while GREASE ECH proceeds cleanly.

Every other rule of `network-modes-v2` is unchanged.
