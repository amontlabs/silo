# No hook for a denial

The bullet has no mark of its own, in a list whose other bullets each carry one (record
l.830–831; the paragraph's mark is at l.807). STATE lists the agent program's own hook among what
was dropped.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-traffic-denial-login-ssh-tla-audit` and
`research/2026-12-01-tools-governance-ci-keychain-audit` (on their audit branches, not yet on
`main`). Two points for polarzero:

- **Whose verdict this is.** The migration of 20 November wrote verdicts with no `by`, two days
  before `by` existed, then removed four of them. Read literally, the rule that an entry with any
  verdict with no `by` in its history is polarzero's makes this entry polarzero's, and the agents'
  take of it breaks that rule; with the governance fix, `plan check` reports it as an error.
  Recommended: polarzero settles it with the plain command, `plan take no-hook-for-a-denial` to
  confirm the agents' answer, or `plan drop`.
- **What the model reads.** When the probe makes a denied call fail, the model reads `EPERM …
  posix_spawn '/bin/bash'`, which tells it nothing. Proposed: a hook never decides or enforces; with
  your yes, a hook the vendor documents may give the model the precaution's reason; the probe
  enforces either way. This changes what the model reads, so it is polarzero's to rule.

## polarzero's words, 2 December 2026

polarzero confirmed the decision (`plan take no-hook-for-a-denial`) and rejected using an agent
program's own hook here: staying out of agent-harness specifics is one of the main points of Silo.
