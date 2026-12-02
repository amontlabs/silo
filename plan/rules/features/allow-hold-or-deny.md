# Rules that allow, hold or deny a request

## The choice

An agent's part, 22 November 2026. Main has three rules: allow github.com, allow crates.io, hold
every push. A program in main connects to paste.rs. No rule allows it, so it is denied, and the
record keeps the decision with the version of the rules that made it.

The options:

- Build it (recommended). Each request is allowed, held or denied, the strictest rule wins, and the
  order you wrote the rules in never matters. It costs the first hours with a computer: no rule
  means deny, so it reaches nothing until you allow hosts or open its network.
- Leave it out. A computer's network is on or off and nothing finer. It costs holds, asks, limits on
  secrets and every rule Silo could propose, which all need it.

Recommended: build it. A hostile agent can then do what the rules allow and nothing else, which is
what Silo says about itself.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

It is large: it holds what decides on a request, rules kept as data, and the command line.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-rules-precautions-extensions-tla-audit`
(on its audit branch, not yet on `main`). TLC found no order of rules that changes the result of a
rule set it reached: deny beats hold, hold beats allow, no rule means deny. Around that:

- The helper never applies an older rule version than the one it holds, and the record names the
  version the helper decided with, not the core's newest (5 states each).
- A proposed rule is not among the rules the core issues until you accept it.
- The property `rule-order-never-matters` says "a new rule never overrides one that already
  applies". With no rule for `crates.io` a request is denied, and adding "allow crates.io" lets the
  next one pass, which is what you want. What the property means is a deny rule or a hold rule, and
  TLC checked it in that form. Its sentence should say so; polarzero writes it.
- Releasing a held request, and an answer to an ask, re-check the rules in force at release
  (the audit notes of `held-requests-and-asks`).
