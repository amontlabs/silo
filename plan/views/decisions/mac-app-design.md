# What kind of Mac app is Silo, and how should it look and feel

## The choice

An agent's part, 30 November 2026, grounded in native macOS 26 SwiftUI + AppKit prototypes iterated
with polarzero.

The options:

- Two-level time-scoped Mac app: Overview branching timeline + unified computer workspace
  (recommended). A 40pt unified-toolbar top bar switches between Overview and open computers, with
  Secrets (`⌘5`) and Jump to (`⌘K`) as floating panels. Inside a computer, a single 36pt workspace
  bar holds the core lenses (`Record | Diff | Network | Traffic`), extension lenses separated by a
  hairline (`◇ Audit`), the interactive checkpoint spine (showing a fork's base checkpoint too),
  network posture and SSH copy. Selecting a checkpoint or span opens a crisp 28pt non-live
  time-scope strip showing the exact window (`Up to #N` or `Receipt · #A → #B`, including
  ancestor-to-fork spans), direct Fork / Restore / Export actions, and `Return to Live`. Large
  records render in AppKit `NSTableView` with incremental updates; split/unified diffs pair hunks
  deterministically; facts, unverified reports, extension opinions and gaps use four distinct rail
  and color treatments.
- Separate receipt screen beside per-computer tabs (`Record | Network | Diff | Spans`). Duplicates
  diff, network and transcript views across two destinations and leaves unclear why a span is a
  separate tab rather than a time window over the same lenses.

Recommended: the two-level time-scoped app. One workspace model covers live monitoring, historical
inspection up to any checkpoint, and receipts across any checkpoint span or ancestor-to-fork range.

## polarzero's words, 29–30 November 2026

polarzero prioritized native macOS craft, smoothness, density and opinionated product judgement over
stock templates. On 30 November 2026, polarzero clarified that:

- Overview should show all computers on a shared branching timeline (forks, restores, checkpoints,
  activity) with convenient direct actions.
- A receipt is a checkpoint span between any two checkpoints of a computer, or from an ancestor
  checkpoint of a base computer to a checkpoint of its fork — core and unopinionated.
- Inside a computer, `Record`, `Diff`, `Network` and `Traffic` belong to any selected time window
  (Live by default, clearly non-live when scoped up to a checkpoint or across a span), while `Audit`
  is an additional lens contributed by the shipped Audit extension.
