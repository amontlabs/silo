# Which process does what for a synchronous precaution

- The record also says: "Silo keeps the limit of that wait outside the core and ends it itself."
  Whether that wait has a limit is `classifier-wait-limit`, in the part `boundary`. What the core
  does meanwhile is `core-never-waits`.
- If the recorder stops, a request that waits for a synchronous precaution still ends its wait at
  the helper's limit (the table of `processes`).

## Audit notes (December 2026)

An agent's part, 2 December 2026, from
`research/2026-12-02-wave4e-counter-and-recipes-security-audit` (on its audit branch, not yet on
`main`). You remove a guard that misbehaves and install its fixed version. A request was waiting for
the old guard, whose "go" arrives now; the helper applies it under the new guard, and the request
passes without the new guard being asked (TLC, 7 states). Proposed, added: "An opinion names the
precaution that asked for it. Under another precaution, the request waits for that one."
