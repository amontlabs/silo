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

An agent's part, 2 December 2026.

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

## Protocol model

An agent's trial, 2 December 2026, on polarzero's Mac (16 cores, 64 GB), TLC 1.7.4 through
`tools/tla/tlc -workers 4` (deadlock checking on; dead-action gate passed). Spec `SiloRecordCounts`
(`sources-number-their-lines-v2`): one outside source and the recorder. The source numbers its lines
in a count the recorder gives, keeps each until acknowledged, drops under a flood so the number
shows, sends its last number when it has nothing new, ends its count with its final number, and
crashes and restarts. The recorder writes to a tail in memory, flushes it to a durable log,
acknowledges and answers a hello only from the durable log, writes exact gaps, unknown-size gaps,
silences (an explicit timer) and open and end marks, notices the source's death, and crashes and
restarts from its log. The link loses, repeats and reorders frames and breaks. Bounds: 2 lines,
1 fault (loss, repeat, reorder, flood or source crash), 1 recorder crash, 1 connection break.

372,614 distinct states (1,170,433 generated), graph depth 37, 6 min 55 s. Zero dead actions
(30). Invariants `NoDuplicateSeq`, `AckImpliesDurable`, `NoSilentLoss`, `RestartNeverConfuses`,
`SilenceSettles`; properties `LogAppendOnly`, `EveryBufferedEventuallyAccounted` (L1),
`LinesDurableIfNoFault`, `SilenceEventuallySettled` (L2), `DeadCountsClose` (L3).

Planted faults caught:
- Acknowledge on receipt, before the flush: `AckImpliesDurable` in 8 states (the answer for line
  1 is on the link while line 1 is only in memory); with the weaker "the recorder still holds every
  acknowledged number", 10 states: the source takes the answer and drops line 1, the recorder
  crashes, line 1 is gone.
- The source resumes from its own next number, not from the recorder's last held + 1 (no fault
  allowed, a recorder crash and a break only): liveness broken by a 22-state lasso; lines 1 and 2
  are never resent and the source reconnects for ever.
- A silence taken as final: with no fault, each quiet interval ends the count with an unknown-size
  gap and a new count (25 states, out of count ids).

Counterexamples found during design, and the rules they added:
- A hello arriving again before its answer (a break, or a recorder crash after the open mark was
  durable) closed the count just opened with an unknown-size gap and opened another: a gap with no
  loss (`LinesDurableIfNoFault`, 25 states, no fault). Rule: the open mark names the source process
  that asked; the same process asking again while the open count holds nothing gets that count
  back.
- Every flush sent an acknowledgement, and repeated ones filled the link. Rule: a flush
  acknowledges only what it added (a higher last number, or the end).

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `NoDuplicateSeq` | safety | `recorder`: bounded exhaustive test over send, drop, repeat, reorder, restart, heartbeat, end and death at every recorder crash point (`engine/src/recorder/recorder.zig`) |
| `AckImpliesDurable` | safety | `recorder` crash tests: an acknowledgement only after the head is durable; `loop-sim` (`engine/sim/loop_sim.zig`) once the helper channel is in the simulated runtime |
| `NoSilentLoss` (each number 1..last a line or exact gap, an unclean end an unknown gap, a clean end at the last number produced) | safety | `recorder` exhaustive test; `laws.zig` law on the record |
| `RestartNeverConfuses` (ids opened once; a restarted source takes only a fresh count) | safety | `recorder` exhaustive test; `fuzz_test.zig` hostile frames (stale count, forged numbers) |
| `SilenceSettles` | safety | `recorder` exhaustive test |
| `LogAppendOnly` | step | `recorder`'s verification of the chain, as today |
| `EveryBufferedEventuallyAccounted` (L1) | liveness | `laws.zig`, with its number: once faults stop, every number produced is a line or in a gap within N steps |
| `LinesDurableIfNoFault` | liveness | `loop-sim`: with recorder crashes and breaks only, no gap and every line acknowledged |
| `SilenceEventuallySettled` (L2), `DeadCountsClose` (L3) | liveness | `laws.zig`, with their numbers |
| `RecCrash`, `RecRestart`, `SrcCrash`, `SrcRestart`, `NoticeDeath` | fault | `recorder` crash points; `loop-sim` crashes at every call |
| `LoseToR/S`, `RepeatToR/S`, `SwapToR/S`, `Disconnect`, `SrcTimeout` | fault | `recorder` exhaustive test; `fuzz_test.zig`; Linux live ring-overflow test for `Flood` |
