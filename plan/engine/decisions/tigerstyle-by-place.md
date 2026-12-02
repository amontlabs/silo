# Which rules of TigerStyle hold where

## The choice

An agent's part, 28 November 2026 (revised from 22 November 2026). The core manages live control
state (`computers`, `secrets`, `sessions`, `links`, `ports`, active `effects`, the event ring),
while a daily-driver Mac also accumulates thousands of checkpoints and record segments over months.

The options:

- Strict TigerStyle in the core for live control state, bounded on-disk storage for growing
  history, and quotas omitted (recommended). Keeps deterministic replay, checked arithmetic,
  bounded loops, no recursion, named errors and fixed tables where counts are naturally small,
  without cramming growing checkpoint catalogs into an in-memory fixed struct or writing dummy
  assertions to satisfy line-count quotas. It costs defining and enforcing a separate check list
  for each directory.
- Fixed in-memory tables for everything, including checkpoint history. Forces arbitrary low caps on
  checkpoint count or brittle memory-dump persistence across upgrades.
- Informal style guidelines without directory checks. Leads to silent error swallowing (`catch {}`),
  as Guillotine's codebase showed.

Recommended: strict core rules for live control state, bounded on-disk storage for growing history,
and directory-level checks without line or assertion quotas.

## Notes

Agent, 22 November 2026, from Guillotine and guillotine-mini (evmts), two Zig codebases by one
maintainer.

- `engine-shape` takes TigerStyle "in full in the core, where it fits in drivers" without saying
  which rules. This entry names them.
- Guillotine's maintainer calls its style "housecat": TigerStyle, skipping the rules you do not
  like. Its code shows where that leads: rules that are only written down become 26 `catch {}`.
  Hence one list per directory, enforced by the check, not by taste.
- The quotas are left out because an agent meets a quota with assertions that cannot fail, which
  `check-must-catch-a-fault` then has to find.
- Tracer hooks and a ring of recent operations, which the maintainer recommends, belong in the
  helper and the drivers. The core needs none: its inputs are already the trace, and they replay.

## polarzero's words, 28 November 2026

polarzero agreed to keep fixed in-memory tables in the core for live control state while keeping
growing catalogs such as checkpoints and record segments in bounded on-disk storage.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from
`research/2026-12-01-server-socket-oom-and-cross-stack-audit`,
`research/2026-12-01-engine-crypto-sim-sourcecheck-audit` and
`research/2026-12-01-engine-unified-hardening-and-counter-4a-4c` (on their audit branches, not yet
on `main`). Three points:

- With the recorder allowed to allocate under a cap, one failed allocation while writing an input's
  record line stops the engine for every client, against `inputs-never-stop-the-engine`. Proposed:
  the record's buffers and per-computer tables are sized at start, as the core's are.
- The source check lets through `x.?`, which is `x orelse unreachable` written short, and `<<` on
  runtime values, which drops high bits as `*%` would. Either the rule says why they differ from
  `unreachable` and `*%`, or the check refuses them outside `checked.zig`.
- The check lists what the core may not reach in `std`, and each audit found more ways round it: 66
  planted files, then 84, 97 and 100. `@field(std, "deb" ++ "ug")` passed all of the first 97.
  Proposed: a list of the parts of `std` the core may use (`mem`, `math`, `meta`, `crypto` and a few
  more), with every other access refused, and so every access whose name the check cannot read.
