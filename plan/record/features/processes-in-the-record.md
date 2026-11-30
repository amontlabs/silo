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
