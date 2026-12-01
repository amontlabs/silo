# What kind of Mac app is Silo, and how should it look and feel

## What changed from `mac-app-design`

An agent's part, 1 December 2026, updated from daily use and review of the built Swift Mac app with
polarzero.

The two-level layout (`Overview` with `Timeline | History`, and a computer workspace in `Live` or
`Receipt` mode) and all four core lenses (`Record`, `Diff`, `Network`, `Traffic`) stay as settled
in `mac-app-design`. Four changes refine how the workspace and Overview behave:

- **Computer settings separate from the Network lens.** Network mode, allowed hosts, seen and
  denied hosts, and ports are live configuration of a computer rather than recorded span facts.
  They live in a dedicated Computer settings sheet reachable from the workspace bar, the network
  mode menu, the computer actions menu and the Network lens. The Network lens shows only the hosts
  the record saw in the span on screen, without mixing live policy marks onto recorded rows.
- **Record verification in the computer actions menu.** Manual `Verify record` runs from the
  computer's actions menu (`…`), showing its status inline without closing the menu. The Flight
  Recorder sub-bar stays clear while the record is intact and surfaces a mark only when
  verification fails or cannot run.
- **Unified History filter combobox.** Overview History replaces the row of category buttons and
  the separate computer menu with one searchable combobox that separates categories (`Checkpoints`,
  `Forks`, `Restores`, `Network and secrets`, `Lifecycle`) and computers (including computers
  dropped before launch) and shows active choices as removable tags that survive switching to a
  computer and back.
- **Direct checkpoint spine editing and macOS 26 Liquid Glass chrome.** The checkpoint spine supports
  dragging edge handles to trim a receipt, dragging the band to slide it and sweeping a new span
  directly. Floating panels, popovers, sheets and top-bar control islands use macOS 26 Liquid Glass
  with opaque fallbacks when Reduce Transparency or Increase Contrast is on, while dense content
  panes (Flight Recorder, Timeline, Diff, Network, Traffic) and epistemic rails remain opaque.
  Focus rings show for keyboard navigation only, except on text inputs.

## polarzero's words, 1 December 2026

polarzero pointed out that live network settings belonged in a computer's configuration rather than
mixed beside recorded diffs and spans in the Network lens, asked for a single searchable History
filter combobox with multi-select tags, asked to remove redundant chrome and stray click focus
borders, and confirmed that the fourth core lens stays named `Traffic` rather than narrowing it to
only model and tool calls.
