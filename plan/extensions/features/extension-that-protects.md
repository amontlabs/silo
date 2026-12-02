# An extension that protects

## The choice

An agent's part, 22 November 2026. Push check is installed on main with the right to hold its
pushes. An agent pushes to the main branch of amontlabs/site. The push waits, Silo asks Push check,
and it answers "hold": you get an ask that shows its opinion. Had it answered "let it go on", your
rules would have decided. Had it not answered in time, the push would have been denied or left to
your rules, as you chose when installing it.

The options:

- Build it (recommended). An extension can stop what it finds risky before it happens, and never let
  through what your rules deny. It costs time on each request it covers: a check that asks a model
  can take seconds, so it suits pushes and deploys more than every download. A wrong "deny" also
  costs a retry.
- Leave it out. Extensions watch and alert after the fact. It costs every check that should come
  before a push or a deploy goes out, unless you write a rule for it yourself.

Recommended: build it. A push about to leave is where a judgement is worth the wait, and since an
extension can only deny, hold or pause, a wrong answer costs time and never opens anything.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-rules-precautions-extensions-tla-audit`
and `research/2026-12-02-wave4e-counter-and-recipes-security-audit` (on their audit branches, not
yet on `main`).

- **No extension wakes itself.** Its tool use is a fact in the record, so a new line that wakes it
  again (TLC, 10 states). So do the lines the engine writes about it: a refused call, an ended
  command, a skipped wake. With its computer stopped, each skipped wake writes a line that wakes it,
  for ever, with no call at all.
- **Two extensions do not wake each other for ever.** Filtering by source either loops (A's tool use
  wakes B and B's wakes A, 19 states) or forbids `extensions-in-sequence`, and still loops through
  the line a precaution writes on A's opinion (11 states). Every line carries the depth of the wake
  that caused it, through an extension's tool use and through what a precaution does on its opinion.
  An extension is never woken by its own tool use, nor by a line at the fixed depth of
  `extensions-in-sequence`.
- **The reply an extension reads is the one the computer got**, with placeholders in place of
  secrets. Case: `main` signs in by OAuth, and an extension that reads that host would otherwise be
  handed the token endpoint's reply with the token in it.
- The waits and the late yes under a precaution are in `precaution-on-a-waiting-call`'s audit
  notes.
