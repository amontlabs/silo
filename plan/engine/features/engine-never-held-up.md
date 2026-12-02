# An engine the record and classifiers never hold up

## The choice

An agent's part, 22 November 2026. An agent runs a build in main that changes 40,000 files. At the
same moment you ask for a fork, and in another fork a classifier takes thirty seconds over one tool
call.

The options:

- Build it (recommended). The fork starts at once: what the build writes to the record travels on a
  path of its own and does not queue in front of your ask. In the other fork only that tool call
  waits, and if the classifier crashes or runs long, the engine carries on. It costs a second path
  to build and keep. When the build outruns the record, the record gets a gap that says so, and the
  engine is not slowed.
- Leave it out. Everything goes through one queue, which is simpler. It costs waiting: a large build
  or a slow classifier delays every ask to Silo, for every computer.

Recommended: build it. Large builds are what agents do all day, and Silo should not get slow because
of them.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

It may say again what `precaution-on-a-waiting-call` says about a request that waits for a classifier.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-engine-dos-complexity-and-index-audit`,
`research/2026-12-01-unified-engine-torture-test` and
`research/2026-12-01-server-socket-oom-and-cross-stack-audit`. The reports are on their audit
branches, not yet on `main`.

- **Reads are the nearer problem.** The loop bounds frames per turn, not work: 16 reads from each of
  64 connections can run in one turn. Before the record's index, 16 `checkpoints.list` sent at once
  on a record of 80,000 lines held the engine's thread for about 4.7 s; with it, 16 exports of the
  whole record still hold it for about 11 s. A read costs what it hands out, not what the record
  holds, and the loop shares its time between connections by work done.
- **A full engine.** With nearly every connection busy, the engine closes a busy connection to admit
  a new one, which loses work already sent (`silo-command`'s audit notes). Refusing the newcomer
  loses nothing; its cost is that 64 connections that stay busy keep callers out for up to 10
  minutes. polarzero's to rule.
- **Memory.** One failed allocation while an input's record line is written stops the engine
  (`record-of-a-computer`'s audit notes).
