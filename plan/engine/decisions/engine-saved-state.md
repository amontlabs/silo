# What the engine saves of its own state

The suggested choice is the state plus the inputs since the last save. It is still open.

What you can do with your computers while a damaged save keeps the engine from starting is part of
another choice. The question is put to polarzero in `when-the-engine-stops`, under "The choice".

## The first build's spec

Agent, 24 November 2026, from [the build specs of the first
build](../../../research/2026-11-24-first-build-specs/README.md). The specs build #352's proposed
text (file 02): a log of 4,096 slots, two places for the state, `F_FULLFSYNC` on a Mac, a stop on
any failed write, and a check against the recorder at start. The byte layout is in `formats.md`
there. Under the other option, a save of the whole state after each input, the log goes and nothing
else in the specs moves.

## The alternatives, and the check (27 November 2026)

An agent's part. A second agent, as judge, read this entry on its own and found it is about how
Silo is built, so agents may take it once the entries it needs are taken (`owners-part-on-engine`).

- The whole state saved after each input. It costs a full write and flush per input.
- SQLite or LMDB. It costs a dependency and the file of fixed size made in advance.
- Nothing saved, the state rebuilt from the drivers at start. It costs call ids and event numbers across a restart.
- Check: the simulator crashes at every step and restarts to the same state and the same event numbers, with fault tests for a torn tail and a failed write.
- Found by the judge: the answer and the first build's spec in these notes disagree on which failed write stops the engine. The answer also says what the engine starts from and what a newer engine does with an older format, which belong to `when-the-engine-stops` and `formats-carry-versions`.

## Measured on this Mac (30 November 2026)

An agent's part, 30 November 2026, from
[`research/2026-11-30-apfs-checkpoints-durability/`](../../../research/2026-11-30-apfs-checkpoints-durability/README.md)
on polarzero's M4 Max (APFS internal SSD):

- **Group commit is required under `F_FULLFSYNC`:** Each `F_FULLFSYNC` took ~4.0 ms regardless of
  batch size (1–64 records of 4 KiB). Flushing per input caps the engine at **243 records/s**
  quiet and drops to **9 records/s** (p50 102 ms, max 820 ms) while another process writes heavily.
  Batching up to 64 records per flush reached **15,573 records/s** quiet (4.0 ms p50) and
  **279 records/s** under heavy disk load. Keep the core non-blocking (`core-never-waits`) and
  acknowledge each call only after its group's `F_FULLFSYNC` completes. Plain `fsync` (22 µs) does
  not flush the drive cache on macOS.
- **APFS copy-on-write on a preallocated log:** With no APFS clone sharing the log, 0% of blocks
  moved on overwrite (0–1 MiB volume delta across 256 MiB overwritten). With an active APFS clone
  alive, **100% of blocks moved** and consumed 256 MiB of new free space every round. This answers
  the open question in the entry and confirms the reserve file in `space-the-engine-keeps`.
