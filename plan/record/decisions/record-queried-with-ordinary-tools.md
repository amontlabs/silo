# Can the record be queried with ordinary tools

## The choice

An agent's part, 22 November 2026. You want every host main reached last week, sorted by bytes sent,
and the app has no such view.

The options:

- Through the `silo` command (recommended). It prints one line of JSON per fact or report, and you
  pipe it into grep, jq or a database. It costs a command between you and the files, slower on a
  very large record than reading them directly.
- Files in an open format. The record is kept as, say, a SQLite database that any tool opens. It
  costs a format Silo can no longer change, and a tool that reads while Silo writes can get it
  wrong.
- Export in named formats. Silo also writes the record in the formats other tools read, such as
  OpenTelemetry for the log tool your company already uses. It costs formats to follow as they
  change, for nobody who has asked yet.
- The app only. It costs every question the app did not foresee.

Recommended: through the `silo` command. It answers the question you have today without freezing how
the record is stored. One plain output that every tool reads also does the job of an export: a small
script or an extension turns it into what another tool reads.

## Notes

In the plan's notes, as an idea for later: "Export in a standard format is an idea for later."

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-wire-abi-codec-wave4-audit`,
`research/2026-12-01-cli-and-engine-hardening-audit` and
`research/2026-12-01-engine-dos-complexity-and-index-audit` (on their audit branches, not yet on
`main`). Three things the answer leaves unsaid, for polarzero:

- Every time in nanoseconds is past 2^53, as far as a double holds an integer exactly. `jq` 1.6
  prints `1764357641123456800` for a checkpoint created at `…789`; `jq` 1.7.1 prints it right and
  still rounds `.ended_ns - .started_ns`; a JavaScript reader rounds every one. Proposed: every time
  the command prints is also printed as RFC 3339 text, as record lines already write `time`; or the
  answer says the numbers are exact only to a reader of 64-bit integers.
- A line longer than a page cannot be read with ordinary tools. Either the record holds no such line,
  cut or refused when written, or a page may carry one long line in parts.
- What a page promises. Proposed: "a line handed out is one the engine wrote, checked against hashes
  it holds; damage elsewhere is found by `record.verify` and at the next start."
