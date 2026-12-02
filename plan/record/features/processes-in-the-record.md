# Processes in the record

## The choice

An agent's part, 22 November 2026. At 3 in the morning main's processor is at full use. You want to
know which command it is, what started it, and how it ended.

The options:

- Build it (recommended). The commands a Linux computer ran—plus live file mutations (including
  `tmpfs` and short-lived files) and socket events—are in the record from Silo's built-in kernel
  ring (`processes-from-inside-linux`), each with parent, sampled processor and memory use, exit
  status and exact keys to join outside facts. They remain reports (unverified, never read by
  rules), and macOS computers get Endpoint Security reports after MVP (`processes-from-inside-macos`,
  `macos-ships-facts-first`). It costs maintaining the built-in Linux kernel emitter and ring.
- Leave it out. The record holds files and connections with no command behind them. It costs knowing
  which run did what, stopping a run, and the timeline: nine features need it.

Recommended: build it. Files and connections with no command behind them answer only half of what
happened.

## An agent's notes (21 November 2026)

From polarzero's list of smaller features, where most are extensions (`what-ships-with-silo`).

- For `stopping-a-run`, `memory-and-cpu-per-run` and `stuck-run-alert`, the record needs, per run,
  the tree of processes it started and the memory and CPU each used over time. The command and
  parent are here, and so is the use over time, sampled. Without it these can only be guesses, and
  extensions that others write cannot build them.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-vm-kernel-patches-exploit-audit`,
`research/2026-12-01-vm-kernel-wave2-counter-audit` and
`research/2026-12-01-plan-and-threat-model-audit`.

- Process serials are 32 bits, and wrap after 12 hours at 100,000 forks a second, though
  `processes-from-inside-linux` says they are never reused within a boot. They become a 64-bit
  count. A process past the limit gets no serial, and its chain of creators shows a gap.
- A process chooses its own name and arguments (`exec -a "npm test"`). The app shows a command line
  as what the process said, never as the name of what ran.
- One run's process can act through another run's. Root attaches with `ptrace`, writes its memory
  with `process_vm_writev` or `/proc/PID/mem`, or writes a page of a shared mapping that is already
  dirty, which takes no fault and makes no report. Every report then names the other run. The audit
  proposes that the kernel report `ptrace` attaches and remote memory writes, and that the matcher
  call a touched process's later facts unverified. Not tested.
- Nothing bounds how much a computer makes the Mac record. Reports get a budget per computer.
- Whether a line is a fact or a report is fixed by its source in the code too
  (`record-of-a-computer`'s audit notes).

## Protocol model

Checked in `reports-matched-to-facts`'s trial (spec `MatcherRing`, 2 December 2026): the reports a
process makes carry its run and are counted per boot and per restore (a restore opens a new count
once the ring is drained); a report the full ring drops still takes a number, so the gap shows.
352,042 distinct states, depth 19, zero dead actions. Planted faults caught: one count across a
restore (`HonestAttributed`, 13 states); an opinion before the ring drained (4 states). The walk
up fork creators to a run's launch is not modeled: each act carries its run.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `Emit` (a dropped report still takes a number), `gaps` exact | fault | `matcher-sim`: ring capacity a parameter; Linux live ring-overflow test |
| `RestoreCommit` (new count after the ring is drained) | step | `moves.zig`, `matcher-sim` planted one-count fault |
| `HonestAttributed` | safety | `matcher-sim` |
