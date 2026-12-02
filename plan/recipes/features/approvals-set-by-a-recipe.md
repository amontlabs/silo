# Computer use with no approval by hand

## The choice

An agent's part, 22 November 2026. Silo makes a fresh macOS computer for a task that tests your
app's sign-up. An agent opens the app and clicks through it, and nobody had to allow screen
recording or control of the computer.

The options:

- Build it (recommended). Computer use works in every computer made from a recipe that includes it,
  forks and computers for tasks too. It costs a way Apple does not offer, which a macOS update can
  break: the approvals are written with a macOS protection turned off inside the computer. Whether
  it works on the current macOS is still to find out, and the feature waits for that answer.
- Leave it out. You click through the approvals once in each new computer, and its forks keep them.
  It costs computer use in fresh computers made for tasks, since nobody is there to click.

Recommended: build it, once a trial shows it works on the current macOS. The computers where nobody
is there to click are the ones tasks use.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

It rests on `computer-use-approvals`, which is open and decides whether this can be built on macOS at all.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-wave4e-counter-and-recipes-security-audit`
(on its audit branch, not yet on `main`). A recipe's installer that runs while System Integrity
Protection is off can write approvals for itself, and they persist in the kept disk every computer of
that recipe starts from. No step of the recipe runs while it is off, and each approval is bound to its
app's code requirement. This is a question for the trial of `computer-use-approvals`.
