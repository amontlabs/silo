# A computer that stops by itself

## The choice

An agent's part, 22 November 2026. At 3:00 main stops by itself while three agents work in it. Silo
starts it again in seconds, and in the morning an alert says what happened and which runs ended.

The options:

- Build it (recommended). Main comes back by itself, and after three quick failures in a row it
  stays stopped and tells you why. It costs you resuming the agents' conversations, since Silo
  starts the computer and not the agents.
- Leave it out. A computer that dies stays stopped. It costs main's time: it stays down until you
  notice.

Recommended: build it. Main is meant to last, and it should outlast a crash.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-linux-vm-hostile-design-and-tla` and
`research/2026-12-01-linux-vm-tla-counter-audit` (on their audit branches).

- The core cannot hear yet that a computer stopped by itself; that observation is built with
  `computers-linux-main-on-a-mac` (its audit notes).
- Starting a computer again is a start nobody called. It is refused once any call has moved the
  computer since the stop, or a drop you made meanwhile races it.
- The stop has to be the guest's or the helper's. If a passed deadline let the engine kill a helper
  that was only slow, that kill would be reported as a computer that stopped by itself.
