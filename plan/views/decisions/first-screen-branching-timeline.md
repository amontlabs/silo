# The first screen as a branching timeline

## The choice

An agent's part, 30 November 2026. You have `main` running, `fix-auth` forked from `main` #39,
`try-bun` forked from `main` #40, and `main` was restored past a bad migration whose pre-restore
checkpoint still sits in history. You open Silo to see what needs you and where every computer
stands.

The options:

- Compact `Needs you` strip above a shared branching timeline of all computers (recommended).
  Pending browser links and flagged spans sit at the top and collapse to zero height when clear.
  Below them, one shared time axis draws every computer, its activity density, its checkpoints,
  where forks branched from their parent checkpoints, and where restores kept the state from before.
  Clicking a computer opens it live; clicking a checkpoint or span opens that computer scoped to
  that moment or receipt, including from an ancestor checkpoint on a base computer to a fork.
- Keep `first-screen` as a flat ranked list of what needs you with a plain list of computers below.
  It hides where forks branched, what a restore kept, and when activity happened across computers,
  and turns fork and checkpoint into invisible background actions.

Recommended: compact `Needs you` strip above the shared branching timeline. It stays anti-dashboard
while making checkpoints, forks and restores tangible on one screen.

## polarzero's words, 30 November 2026

polarzero asked for one main view over all computers showing their forks, restores, checkpoints and
overall activity on a branching timeline, packing the most relevant information into a minimal,
intuitive layout with direct actions, and confirmed this direction before refactoring the app and
plan around it.
