# The `silo` command

## The choice

An agent's part, 24 November 2026. In the morning you run `silo`. It says main ran all night, took
96 checkpoints and changed 1,240 files. `silo changes 02:40 03:10` lists them, `silo restore 02:40`
puts main back. Nothing of it needs the app.

The options:

- The command first, the app's places later (recommended). Each feature comes with its command, and
  the app reads the same thing when it arrives. It costs the first build a window: there is none.
- The app first, as `app-as-text` orders it today, since it needs `now-in-the-app`. It costs the
  first build months of app work before anything can be used.

Recommended: the command first. `silo-command-reads-the-app` is taken, and the record's own entry
already prints JSON lines (`record-queried-with-ordinary-tools`).

## Notes

Agent, 24 November 2026. Every command and its output on one night are in draft #354
(`details/cli.md`).

An agent's part, 28 November 2026. On polarzero's direction, `silo` runs on your Mac in MVP while
the Swift Mac app (`mac-app`) drives the same API so you do not have to touch the command line.
Scoped `silo` tools inside a computer come after MVP.

An agent's part, 1 December 2026. Built on `mvp-api-v2`, in `engine/src/command/`.

- A read opens no session. `silo` reads through a read client: it connects, stays pinned to the
  history the engine welcomed it with, and never registers a session. Only a call that changes
  the state opens one. A script that runs `silo computers list` in a loop takes none of the
  sessions the engine holds (64, or 4 with the tiny limits), so it never evicts the app's.
- The exit codes are 0 when done, 1 when the call was refused with a named error or a check
  failed (`record verify` found a damaged line), 2 on wrong arguments or a failure on the way, 3
  when no engine answers, and 4 (`cut_line`) when `engine follow` stops with stdout ending mid-line
  or held. An engine rebuilt with a new history while the command ran is a failure on the way:
  `history_changed`, exit 2.
- Every wall-clock timestamp field (`*_ns`, excluding monotonic `awake` fields) in `--json` output
  is accompanied by a companion RFC 3339 text field (same name without `_ns`), matching the `--llms`
  schema and conventions so `jq` and JavaScript readers do not lose precision past 2^53.
- An input the engine's validation refuses whatever its state is refused with the engine's own
  name and exit 1, as `mvp-api-v2` lists it, even though `silo` finds it before it connects and
  before it asks for a secret's value: `silo network allow_host 1 192.168.1.10 --json` prints
  `"error":"invalid_host","exit":1`, and a computer's name, a secret's name, an environment
  variable or a label the engine refuses gives `invalid_input`. Exit 2 is kept for a wrong
  command line, which is said first when a command line is wrong as well.
- A value is typed at the prompt as one line. The prompt turns terminal signals (`ISIG`,
  `IEXTEN`) and flow control (`IXON`) off and asks the terminal to mark a paste, and after the
  line ends it reads what still comes, with the echo off, until the terminal is quiet for 100 ms
  (2 s at most): a paste of several lines or control bytes is refused, and none of it is shown or
  left for the shell. Ctrl-C and Ctrl-\ outside a paste still cancel once quiet, and Ctrl-Z does
  not stop the prompt. `SIGPIPE` restores the terminal and ends the command silently (exit 141).
- Each line `--json` prints carries `"v":2`, the protocol's version, as the C interface's answers
  do. `silo record query --json` prints the record's lines as the record stores them, each with
  its own `"v":1`, and the schema `--llms` gives a record line says `"v":1` too.

## From Uphill

Agent, 30 November 2026. Lessons from Uphill (wevm/uphill) that apply to this entry, for whoever
builds it.

- **Self-describing agent discovery and distinct exit codes.** Expose a machine-readable command
  manifest (`--llms` or `--schema` returning JSON Schema for a command's arguments and flags) so
  agents can drive `silo` from the binary itself rather than stale prompt text. Keep exit codes
  distinct between a failed check or refused action (`1`) and a usage, configuration or runtime
  error (`2`).
  ([--llms](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/docs/reference/cli.md#L357),
  [exit status](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/docs/reference/cli.md#L384))

## Protocol model

An agent's part, 1 December 2026. No trial: none of the four triggers of `guides/engineering.md`
applies, because the command adds no message, no state of the engine and no transition of a
client. A read client sends the same frames a client sent before, and the engine, its frames and
its table of sessions are as they were; what changed is that a read client never sends
`register`, which takes an action out of the model the trial `client-history-pinning` checked
(see `mac-app`) and adds none. That trial already holds a read to the history it was opened on
through crashes, dropped connections, evictions and rebuilds. No liveness property applies: a
command runs once and ends. Checked on Apple Silicon macOS.

The property this feature adds is that a read registers no session. It is checked in Zig. A
planted fault, a read client that sends `register` when it connects, failed both tests that hold
it: the engine's last event went from 10 to 43 over the reads, and an app's session was evicted
at event 69.

| Property or fault | Zig check |
|---|---|
| A read registers no session, and leaves the engine's events and its record as they were | `engine/test/command_test.zig`: "a read registers no session: the engine's events and its record stay as they were" |
| As many reads as the engine holds sessions, and one more, evict no session of the app's | `engine/test/command_test.zig`: "as many reads as the engine holds sessions, and one more, evict no session" |
| `NoCrossHistoryReadCommit`: a read client reads only in the history it opened on | `engine/src/client/client.zig`: "a read client opens no session, and is pinned to the history it opened on" |
| Dropped connections, evictions and rebuilds, at random, against a read client | `engine/src/client/client.zig`: "a read client reads through drops, and never in a rebuilt engine, random drops and rebuilds" |
| `NoCrossHistoryMutation`: a call is carried out only in the history its client opened on | `engine/src/client/client.zig`: "a client never carries out a call or reads in a history it was not opened on, random drops, evictions and rebuilds" |
| An engine rebuilt while the command runs: `history_changed`, exit 2 | `engine/src/command/failure.zig`: "every refusal of the engine exits with 1, but those that never reached it or whose outcome is unknown" |

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-plan-and-threat-model-audit`,
`research/2026-12-01-macos-security-and-apfs-live-probes`,
`research/2026-12-01-wire-abi-codec-wave4-audit`, `research/2026-12-01-cli-and-engine-hardening-audit`,
`research/2026-12-01-server-capi-export-wave2-audit` and `research/2026-12-01-unified-engine-torture-test`. The command is built; these are what
its next changes have to handle.

- **Any program of your Mac user is "you".** A compromised editor's remote server, or an agent
  program on your Mac, runs `silo links approve 7` and `silo network set-mode c1 open`. The command
  files both as granting, and the engine takes both as yours. No signature check can tell `silo`
  run by you from `silo` run by an agent: it is the same signed file. The threat model proposes that
  a call that grants or destroys is answered only in the app or with Touch ID, and from any other
  program is a request for your answer (`who-can-call-the-engine`, `agents-may-do-and-who-answers`).
  polarzero's to rule.
- **A repeated call in a new session runs twice.** Each `silo` command opens its own client, so
  `silo checkpoints restore` run again after a timeout restores twice, and saves first twice.
- **Numbers past 2^53** lose precision in `jq` 1.6 and in every JavaScript reader
  (`record-of-a-computer`'s audit notes). Resolved on `main` (`0e5f808e3`): `--json` prints a
  companion RFC 3339 text field alongside every wall-clock `*_ns` field, documented in `--llms`.
- **One value, two names.** An accepted call's details name the secret `secret_name` in the C
  interface and `name` in the protocol and in `silo --json`. `mvp-api-v2` should say which a program
  reads, or both become `name` at the next version of the C interface's JSON.
- **`engine follow` after a signal.** Resolved on `main` (`0e5f808e3`): `engine follow` exits 4
  (`cut_line`) when stdout ends mid-line or a write is held, and exits 0 only on a clean stop/EOF.
- **Under a full engine.** With 156 peers, the engine closed 277,223 connections in 120 seconds, and
  31 healthy calls failed: 26 with `EngineUnreachable` and 5 with `OutcomeUnknown`. Closing a busy
  connection loses work already sent; refusing the newcomer loses nothing, and
  `engine_unreachable` (exit 3) is safe to retry where `outcome_unknown` (exit 2) is not. Which the
  engine does is polarzero's to rule.
- **Export** replaces a directory it takes for an earlier bundle by its file names
  (`receipts-of-work`'s audit notes).
