# The MVP API contract (v2)

## The choice

An agent's part, 1 December 2026. After `mvp-api` was taken on 28 November 2026, two later decisions
changed the contract (`computers-are-peers` removed the special main role, and
`agent-summary-beside-receipt` was dropped), and building the Mac app surfaced three missing engine
capabilities (receipts across forks, span export, and engine-wide record queries) plus client
history pinning.

The options:

- Replace `mvp-api` with the settled v2 contract (recommended). Keep stored record lines at `v = 1`
  (`old-records-stay-readable`), bump the wire protocol, C JSON replies and receipt exports to
  `v = 2` (`formats-carry-versions`), and keep checkpoint ownership checks in the driver catalog
  rather than `core.State`. It costs one version bump while nothing outside the repository speaks v1.
- Keep v1 wording in `mvp-api` and patch around it in clients. It costs stale documentation and
  drift between the plan and the built engine and Mac app.

Recommended: replace `mvp-api` with the settled v2 contract.

## Transport and C interface

- **Host Unix socket (`run/engine.sock`):** Only local processes running as your macOS user may
  connect (`getpeereid` checked before reading a byte). Every frame carries a 64-byte header
  (`magic` `SILO`, `version` `u16` = 2, `kind` `u16`, `body_size` `u32` capped at 64 KiB, `body_crc`
  `u32` CRC-32C, `session` `u64`, `number` `u64`, 32 reserved zero bytes) and a body. Any malformed
  frame closes the connection before reaching the core.
- **No computer socket in MVP:** Computers cannot reach `run/engine.sock`. The `computer` caller
  scope exists in the protocol types so scoped tools inside computers can be added after MVP
  without changing the wire layout.
- **C interface (`libsilo_client` / `silo_client.h`):**
  - `silo_client_init` and `silo_client_deinit` manage library lifetime.
  - Handles are opaque numeric ids checked on every call (`invalid_handle`, `handle_closed`) and
    pinned to the engine history they opened on (`history_changed` once the engine starts a new
    history; an already-sent call interrupted by a rebuild returns `outcome_unknown` and latches the
    handle).
  - Owned buffers are freed through `silo_buf_free` on the Zig side; results returned to Swift are
    owned copies.
  - Every function returns a status struct `{ code, message }` rather than a global error slot.
  - Swift stays reactive with zero logic by calling `silo_engine_snapshot` (full state at
    `history_id` and `event_seq = N`) and then `silo_engine_follow` from `(history_id, N)`. Both
    follow the engine stream and are not pinned to one history; when `N` leaves the engine's ring or
    `history_id` changes, `follow` delivers `resync`, and Swift takes a fresh snapshot or closes and
    reopens the handle on a new history.
- **Command line (`silo <group> <action> [--json]`):** Links the same Zig client. Default output is
  plain text for a person; `--json` prints one versioned JSON object per line (`"v":2`). Exit codes
  are `0` done, `1` refused with named error, `2` wrong arguments, `3` engine unreachable.

## Operations

Names follow `one-name-per-concept` and `mechanism-not-use`: the same group and action name is used
in Zig, in the C interface (`silo_<group>_<action>`), in the Swift app and in
`silo <group> <action>`, named by mechanism rather than by one use.

| Group | Action | Kind | Inputs -> Output | Main refusals |
|---|---|---|---|---|
| `engine` | `status` | read | -> `{ version, history_id, event_seq, recorder_acked_seq, recorder_state, computers_count }` | `engine_unreachable` |
| | `snapshot` | read | -> full state at `{ history_id, event_seq }` | `engine_unreachable` |
| | `follow` | stream | `{ history_id, after_seq }` -> numbered `Event` stream or `resync` | `version_unsupported` |
| `computers` | `setup` | granting | `{ name, network_mode }` -> `{ computer_id, op_id }` | `invalid_input`, `disk_too_small` |
| | `list`, `get` | read | `[computer_id]` -> `Computer` rows (`id`, `name`, `state`, `network_mode`, `ssh_alias`, `last_checkpoint`, `parent_computer`, `parent_checkpoint`) | `unknown_computer` |
| | `start`, `stop`, `pause`, `resume` | protective / control | `{ computer_id }` -> `{ op_id }` | `unknown_computer`, `invalid_state`, `operation_under_way` |
| | `drop` | destructive | `{ computer_id }` -> `{ op_id }` | `unknown_computer`, `computer_running` |
| | `ssh_info` | read | `{ computer_id }` -> `{ ssh_alias, user, config_installed, ssh_command }` | `unknown_computer` |
| `network` | `set_mode` | granting (widening) / protective (narrowing) | `{ computer_id, mode: open\|limited\|closed }` -> `{ op_id }` | `unknown_computer`, `invalid_input` |
| | `allow_host`, `revoke_host` | granting / protective | `{ computer_id, host }` -> `{ op_id }` | `unknown_computer`, `invalid_host` |
| | `list_hosts` | read | `{ computer_id }` -> `{ allowed[], seen[], denied[] }` | `unknown_computer` |
| `secrets` | `add` | granting (host-only) | `{ name, value_bytes, allowed_hosts[] }` -> `{ secret_id, name, allowed_hosts[] }` | `duplicate_secret_name`, `empty_hosts`, `invalid_host` |
| | `list` | read | -> `[{ secret_id, name, allowed_hosts[], attached_computers[] }]` | |
| | `attach`, `detach` | granting / protective | `{ secret_id, computer_id, env_var }` -> `{ placeholder }` (on attach) | `unknown_secret`, `unknown_computer`, `invalid_input` |
| | `delete` | destructive | `{ secret_id }` -> `{ op_id }` | `unknown_secret` |
| `checkpoints` | `create` | protective | `{ computer_id, label? }` -> `{ checkpoint_id, op_id }` | `unknown_computer`, `disk_too_small` |
| | `list` | read | `{ computer_id }` -> `[{ checkpoint_id, created_at, trigger, label, parent_id }]` | `unknown_computer` |
| | `restore` | destructive | `{ computer_id, checkpoint_id }` -> `{ op_id }` | `unknown_computer`, `unknown_checkpoint`, `operation_under_way` |
| | `fork` | granting | `{ computer_id, checkpoint_id, name }` -> `{ fork_computer_id, op_id }` | `unknown_computer`, `unknown_checkpoint`, `table_full`, `disk_too_small` |
| | `diff` | read | `{ computer_id, from_checkpoint_id, to_checkpoint_id }` -> `[{ path, kind, size_before, size_after }]` | `unknown_computer`, `unknown_checkpoint` |
| `links` | `list_pending` | read | -> `[{ link_id, computer_id, url, callback_port?, requested_at }]` | |
| | `approve`, `deny` | granting / protective | `{ link_id }` -> `{ op_id, port_id? }` | `unknown_link`, `port_busy`, `expired` |
| `ports` | `list` | read | `[computer_id]` -> `[{ port_id, computer_id, guest_port, host_port, kind: oneshot_callback\|forward, state }]` | `unknown_computer` |
| | `open` | granting | `{ computer_id, guest_port, kind }` -> `{ port_id, host_port, op_id }` | `unknown_computer`, `port_busy`, `not_supported_in_mvp` (for `forward`) |
| | `close` | protective | `{ port_id }` -> `{ op_id }` | `unknown_port` |
| `record` | `query` | read (stream) | `{ computer_id?, since?, until?, kinds[]?, is?, limit? }` (omitted / `0` in C: engine's own record) -> JSONL lines (`v = 1`) | `unknown_computer`, `invalid_input` |
| | `head` | read | `{ computer_id? }` (omitted / `0` in C: engine's own record) -> `{ seq, hash, time }` | `unknown_computer` |
| | `verify` | read | `{ computer_id? }` (omitted / `0` in C: engine's own record) -> `{ ok, checked_lines, first_bad_seq? }` | `unknown_computer` |
| `receipts` | `list` | read | `{ computer_id, since?, until? }` -> `[ReceiptSummary]` | `unknown_computer` |
| | `get` | read | `{ receipt_id }` or `{ computer_id, from_checkpoint_id, to_checkpoint_id }` (including across forks from an ancestor checkpoint) -> `Receipt` | `unknown_computer`, `unknown_checkpoint`, `unknown_receipt` |
| | `export` | read | `{ receipt_id }` or `{ computer_id, from_checkpoint_id, to_checkpoint_id }`, plus `format: markdown\|jsonl\|bundle`, `include_record`, `include_diffs`, `dest_path?` (`silo_receipts_export` / `silo_receipts_export_between`) -> owned text or written path | `unknown_computer`, `unknown_checkpoint`, `unknown_receipt`, `invalid_input`, `write_failed` |

## Cross-cutting rules

- **Idempotency (`call-ids`):** Every mutating call carries `(session, number)`. Repeating the same
  `(session, number)` returns the first reply without running the action again; reusing a number
  with different content fails with `content_differs`.
- **Shared refusals:** Any call may return `engine_unreachable`, `version_unsupported`,
  `unauthenticated`, `invalid_input`, `session_evicted`, `number_too_low`, `content_differs`,
  `source_full`, `table_full`, `record_behind`, `outcome_unknown` or `not_allowed`. Client-side
  handles also return `history_changed` once the engine starts a new history.
- **Checkpoint ownership:** `core.State` checks only that a checkpoint id exists and is not being
  made or recently failed; per-computer lineage ownership stays in the driver's on-disk catalog so
  `core.State` remains small and bounded.
- **Self-sufficient events:** Each v2 event carries what it means without the events before it:
  `computer_checkpoint` carries `taken` and `label`, and `link_resolved`, `port_state`,
  `port_closed` and `operation_finished` carry their `computer`. `label` is null for a checkpoint
  asked for without one or gone back to, and `operation_finished.computer` is null for an
  operation about no computer, such as `secrets.delete`. A record line holds its event's fields,
  so the engine's own record names each event's computer too.
- **Links and ports separation (`mechanism-not-use`):** `links` is the computer-to-Mac channel for
  asking your Mac's browser to open a URL (`BROWSER` / `xdg-open`). `ports` is the Mac-to-computer
  channel for exposing a computer's TCP port on your Mac. Approving a link that carries a loopback
  `redirect_uri` atomically opens a `oneshot_callback` port that forwards one response without
  recording the callback query or code and then closes. Persistent `forward` ports wait for
  `ports-reached-from-your-mac` and its isolated preview browser after MVP, keeping the same `ports`
  API shape.
- **Secret handling (`secret-values`):** `secrets.add` sends secret bytes directly over the
  authenticated host socket and zeroes the caller buffer before waiting on the engine. The real
  value never enters `State`, the engine log, any `Event`, the record, a receipt or an export.
  `secrets.list` returns only names, allowed hosts and attached computer ids.
- **Receipt and export format (`receipts.export`):** Built in Zig so the Swift app's Copy and
  Export buttons and `silo receipts export` produce identical output. Every export carries `"v":2`,
  the computer id and checkpoint/time bounds, and outside facts (model calls, tool calls read from
  traffic, file changes between checkpoints, hosts reached and bytes sent, any gaps or missing
  sources), keeping facts apart from any unverified reports so a person or agent reading the export
  can tell Silo's facts from claims made inside a computer.

## polarzero's words, 1 December 2026

polarzero asked to fix the stale v1 wording in `mvp-api` (including removing references to agent
summaries) and agreed to keep checkpoint ownership in the driver catalog rather than moving it into
`core.State`.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-boundary-secrets-links-tla-and-audit`,
`research/2026-12-01-mac-app-adversarial-audit`, `research/2026-12-01-mac-app-wave5-counter-and-dos-audit`,
`research/2026-12-01-swift-ffi-bundle-wave3-audit`, `research/2026-12-01-server-capi-export-wave2-audit`,
`research/2026-12-01-wire-abi-codec-wave4-audit`, `research/2026-12-01-engine-dos-complexity-and-index-audit`
and `research/2026-12-01-unified-engine-torture-test` (on their audit branches, not yet on `main`).

- **The one-shot port.** "atomically opens a `oneshot_callback` port that forwards one response …
  and then closes" gave three counterexamples: the browser may reach the port before Silo holds it,
  a favicon takes the one forward, and "then closes" hands the port, and the browser's retry with
  the same code, to the next program that binds it. Proposed: "Approving a link that carries a
  loopback `redirect_uri` first opens a `oneshot_callback` port, then opens the link in your
  browser. The port forwards the one request to the `redirect_uri` path that carries the link's
  `state`, never records its query, answers every other request without forwarding it, and closes
  at its time limit or when the computer stops."
- **`record.query` by line number.** Its inputs are `{ computer_id?, since?, until?, kinds[]?, is?,
  limit? }`, and `silo_record_query` takes those. The engine also takes `after_seq`, and the command
  uses it; the app cannot. Proposed: `after_seq` named in the table and added to the C function (a
  `SiloOptU64`), which changes its signature.
- **A line the client cannot decode** needs a word: handed on as its stored text and number, shown
  apart (`mac-app`'s audit notes).
- **A close and a follower.** The header says a close wakes a call under way; `c.zig` cannot wake a
  follower that is still connecting. Either the header says so, or the follower is made cancellable
  before it connects. And if no caller needs `silo_client_deinit` while calls run, the simpler rule
  is to stop the library only once every call has returned.
- **A peer that ends its side** between frames still gets every answer it is owed, then the
  connection closes.
- **One value, two names**: `secret_name` in the C interface's JSON, `name` in the protocol and in
  `silo --json`.
- **A receipt's span** is bounded, or its export is written as it is read: today an export holds
  about 22 times the span.
- **A full engine** closes a busy connection to admit a new one; refusing the newcomer would lose
  nothing already sent. polarzero's to rule.
