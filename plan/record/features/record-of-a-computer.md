# The record of a computer

## The choice

An agent's part, 22 November 2026. An agent worked in main all night. In the morning you ask what it
reached, what it spent and what it changed, and you want an answer the agent could not have
rewritten.

The options:

- Build it (recommended). Silo writes down, outside main, what it saw and what programs inside told
  it. Each line is written once, with its time and where it came from. It costs disk on your Mac and
  some speed in main, each with a limit.
- Leave it out. Silo runs computers and takes checkpoints, with no account of what happened in them.
  It costs nearly everything else: fifteen features read the record, receipts and rules among them.

Recommended: build it. The record is the centre of Silo.

## Audit notes (December 2026)

An agent's part, 2 December 2026. The reports named below are on their audit branches, not yet on
`main`.

- **The source fixes `is`, in the code too.** `kinds-of-lines` says a line is a fact or a report by
  its source. The recorder's `append(time, is, kind, source, fields)` takes `is` from its caller, so
  any caller can write a fact whose source is `probe`, and the app shows a fact whenever `is` says
  so; its own test fixture does exactly that. `append` takes the source and derives `is`: an engine
  event, the boundary and the disk tap write facts, a probe and the kernel ring write reports. The
  source type's `outside` variant names a probe `{"outside":"probe"}`: outside the engine, where the
  plan's word means outside the computer. It is renamed. (`research/2026-12-01-plan-and-threat-model-audit`,
  `research/2026-12-01-engine-wave3-counter-and-integration`,
  `research/2026-12-01-mac-app-wave2-deep-audit`)
- **One failed allocation stops the engine.** Under memory pressure, writing an input's record line
  returned `OutOfMemory` and the engine exited, dropping every caller; one failed request in a
  `register` did it 3 times in 4. Writing an input's record lines allocates nothing once the engine
  runs (buffers sized at start), or the record catches up from the last event it acknowledged.
  (`research/2026-12-01-server-socket-oom-and-cross-stack-audit`)
- **A read costs what it hands out.** Before the index of
  `research/2026-12-01-engine-dos-complexity-and-index-audit`, one `checkpoints.list` on a record of
  80,000 lines took 290 ms and 330 to 365 MiB, and 16 reads sent at once held the engine's thread
  for about 4.7 s. A page now reads only its blocks. Still open: an export of a large span holds
  about 22 times the span, and a start reads every record ever written.
- **What ordinary tools can read.** A line longer than a page cannot be read with ordinary tools: the
  record holds no such line, or a page carries it in parts. Times in nanoseconds are past 2^53:
  `jq` 1.6 prints `1764357641123456800` for a time ending in `789`, and a JavaScript reader rounds
  every one. Times are also printed as RFC 3339 text, or `record-queried-with-ordinary-tools` says
  the numbers need a reader of 64-bit integers. (`research/2026-12-01-cli-and-engine-hardening-audit`,
  `research/2026-12-01-wire-abi-codec-wave4-audit`)
- **Lost lines.** A start that finds lines lost stops with `record_lines_lost`. A user who deleted a
  scope to free space then has an engine that does not start. A way to go on has to exist and be
  named (`losses-show`), and a scope cut short is not seen yet.
  (`research/2026-12-01-engine-crypto-sim-sourcecheck-audit`,
  `research/2026-12-01-engine-wave3-counter-and-integration`)
- **Text written before its value was a secret.** A checkpoint labelled `deploy tok-9f3a2b7c11d04e`,
  then `secrets.add` of `tok-9f3a2b7c11d04e`: the label is already in the record and the events.
  The engine checks every answer and every event it hands out for the values it holds, whenever the
  text was written. The two lists that missed it are fixed; the follower and snapshot paths are not
  tested yet. (`research/2026-12-02-wave5a-engine-index-counter-audit`)
