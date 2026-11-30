# The first screen as a branching timeline

## The choice

An agent's part, 30 November 2026. You have `dev-box` running, `fix-auth` forked from `dev-box` #39,
`try-bun` forked from `dev-box` #40, and `dev-box` was restored past a bad migration whose
pre-restore checkpoint still sits in history. You open Silo to answer anything actively blocked
waiting on you, see where every computer stands, or review and revert a recent change.

The options:

- Live blocking asks strip above Overview (`Timeline | History`) (recommended). The top strip holds
  only live blocking asks — browser sign-in links in MVP (stating plainly what program wants to
  open which URL and callback port, with `Deny` / `Open in browser`), and held requests after MVP —
  and disappears completely when nothing waits on you. Below it, `Timeline` draws every peer
  computer on one shared time axis with its activity, checkpoints, forks, pre-restore saves and any
  flagged findings marked directly on the timeline; `History` shows the chronological log of
  checkpoints, forks, restores and user-initiated changes (posture, hosts, secrets, links,
  lifecycle) across all computers, filterable by computer, with explicit revert and restore actions
  backed by the engine's control facts. Clicking a computer opens it live; clicking a checkpoint or
  span opens that computer scoped to that receipt (including from an ancestor checkpoint on a base
  computer to a fork).
- Keep `first-screen` as a flat ranked list mixing blocking asks with past findings above a plain
  list of computers. It hides where forks branched, what a restore kept, and when activity happened,
  and turns past alerts into dismissible notifications that duplicate the timeline.

Recommended: live blocking asks strip above Overview (`Timeline | History`). It stays anti-dashboard
while separating blocking asks from past findings and making checkpoints, forks, restores and
user-initiated history clear on one screen.

## polarzero's words, 30 November 2026

polarzero asked for one main view over all computers showing their forks, restores, checkpoints and
overall activity on a branching timeline with direct actions. On review of the v6 prototype,
polarzero confirmed that:

- the top strip should hold only live blocking asks (with plain wording for browser sign-ins), not
  past findings with a `Mark reviewed` row;
- high-level `History` (checkpoints, forks, restores, user-initiated actions with explicit reverts)
  belongs on Overview (`Timeline | History`, filterable by computer) rather than as an extra tab
  inside each computer;
- clicking a checkpoint opens the receipt ending at that checkpoint (two workspace modes only:
  `Live` or `Receipt #A → #B`).
