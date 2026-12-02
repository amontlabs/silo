# In which language the engine's checks are written, and when a throwaway TLA+ model comes before code

## The choice

An agent's part, 29 November 2026, revising `engine-checks-in-zig`, which polarzero took on 21 November 2026.

The case: the engine crashes midway through forking a computer while a helper keeps running, then restarts and reconnects while a client retries its call. In another case, a request waits at the boundary for your approval while a hold timer expires, a rule is removed and the program inside the computer disconnects. In both cases the hardest defects sit in implicit state between processes (in-flight messages, stale helper state, racing timers) and in temporal liveness cycles (reconciliation loops that flap instead of settling). The real Zig core and simulator (`engine/src/core/` and `engine/sim/`) now total over 15,000 lines, which is right for verifying code with zero drift, and too heavy to use as a design sketchpad before choosing the protocol.

The options:

- Keep all permanent checks in Zig, and require a throwaway TLA+ model run through `tools/tla/tlc` on a trial branch before coding any multi-actor, crash-recovery, racing-actor or temporal-liveness protocol (recommended). The exact four triggers, TLC coverage and planted-fault bar, and handoff mapping to Zig checks live in [`guides/engineering.md`](../../../guides/engineering.md). It costs a short design trial before building triggered protocols, and adds no second language or CI dependency to the shipped repository.
- Keep `engine-checks-in-zig` as worded ("Nothing describes what the engine does in a second language") and model every protocol directly in Zig. It avoids running TLC altogether. It costs discovering protocol-level races and livelock cycles only after building the multi-process loop, helper and boundary wiring in Zig, when redesigning the protocol is expensive.
- Maintain a permanent TLA+ or Quint specification beside the Zig core. Already rejected in `model-tool` and `model-of-access-first`: a maintained second model drifts from the code and costs trace-validation glue on every change.

Recommended: permanent checks in Zig, plus mandatory throwaway TLA+ trials before code for triggered protocols.

## Notes

- `model-tool` and `model-of-access-first` stay in force: there is still no permanent second model of access or of the core, and no CI check runs TLC.
- `tools/tla/tlc` runs TLC from a pinned `tla2tools.jar` (v1.7.4) with deadlock checking on, `-coverage 1` enforced against zero-transition (dead) actions, and a sandbox-safe temporary directory.
- On 29 November 2026 polarzero agreed to this direction in conversation and took the entry on the text above.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-linux-vm-tla-counter-audit`,
`research/2026-12-01-boundary-oauth-tla-counter-audit`,
`research/2026-12-01-tools-governance-ci-keychain-audit` and
`research/2026-12-01-governance-workshop-wave3-counter-audit` (on their audit branches, not yet on
`main`). Four gaps in what a trial must pass, each found on a real trial:

- "Every operation ends" passed for a protocol that fails every start. Add a second liveness
  property: with no fault, the operation succeeds.
- With weak fairness on the clock, any "completes if no fault" property passes, since every fair run
  reaches the time limit first. State what must happen once a limit passed, from that moment.
- A planted fault for a liveness property must act only after a fault. The zero-dead-action gate
  does not catch a mutant that acts only then.
- TLC cannot show an action it never instantiated, so "zero dead actions" claims more than it can
  show. Either each trial's `.cfg` lists its actions in a comment `tools/tla/tlc` reads, and the
  gate fails on one listed and absent, or the promise becomes "every action TLC instantiated fired".

These belong in `guides/engineering.md`, under "What the trial must pass".
