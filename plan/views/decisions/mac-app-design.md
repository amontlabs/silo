# What kind of Mac app is Silo, and how should it look and feel

## The choice

An agent's part, 30 November 2026, grounded in native macOS 26 SwiftUI + AppKit prototypes iterated
with polarzero.

The options:

- Two-level time-scoped Mac app: Overview (`Timeline | History`) + unified computer workspace
  (recommended). A 40pt unified-toolbar top bar switches between Overview and open peer computers,
  with Secrets (`⌘5`) and Jump to (`⌘K`) as floating panels. Overview shows live blocking asks only
  at the top (plain wording + `Deny` / `Open in browser` for sign-in links in MVP; held requests
  after MVP), disappearing when clear, above a `Timeline | History` switch (spatial branching graph
  vs. fleet-wide control and milestone log filterable by computer, with explicit revert/restore
  actions). Inside a computer, a single 36pt workspace bar holds the four core lenses (`Record |
  Diff | Network | Traffic`), extension lenses separated by a hairline (such as `Audit`), the
  interactive checkpoint spine (showing a fork's base checkpoint too), network mode and SSH copy.
  The workspace has two explicit modes only: `Live` or a non-live `Receipt · #A → #B` (clicking a
  single checkpoint `#N` opens the receipt ending at `#N`, and any span can start from an ancestor
  checkpoint on a base computer), shown by a crisp 28pt non-live strip with direct Fork, Restore,
  Export and `Return to Live`. Large records render in AppKit `NSTableView` with incremental
  updates; split/unified diffs pair hunks deterministically; facts, unverified reports, extension
  opinions and gaps use four distinct rail and color treatments.
- Separate receipt screen beside per-computer tabs (`Record | Network | Diff | Spans`), or a third
  single-checkpoint mode beside `Live` and `Receipt`, or a per-computer `History` tab duplicating
  Overview's control log. Duplicates views and blurs the boundary between live work and receipts.

Recommended: the two-level time-scoped app. One workspace model covers live work and receipts across
any checkpoint span or ancestor-to-fork range, while Overview holds both the branching timeline and
the fleet-wide History log.

## polarzero's words, 29–30 November 2026

polarzero prioritized native macOS craft, smoothness, density, zero logic in the Swift layer, and
opinionated product judgement over stock templates. On 30 November 2026, polarzero settled that:

- Overview shows live blocking asks only at the top (no non-blocking `Mark reviewed` rows), above
  `Timeline` (branching graph of all peer computers, forks, restores, checkpoints, activity) and
  `History` (high-level checkpoints, forks, restores and user-initiated actions, filterable by
  computer, with explicit reverts).
- A receipt is a checkpoint span between any two checkpoints of a computer, or from an ancestor
  checkpoint of a base computer to a checkpoint of its fork — core and unopinionated.
- Inside a computer, the workspace is either `Live` or scoped to a `Receipt · #A → #B` (clicking
  checkpoint `#N` opens the receipt ending at `#N`), scoping the four core lenses (`Record`,
  `Diff`, `Network`, `Traffic`) identically, while `Audit` is added beside them by the shipped
  Audit extension.
