# Mac app UI reference (30 November 2026)

Interactive SwiftUI + AppKit visual study built and refined live with the owner on macOS 26 to
settle the layout, visual language, epistemic rails, and interaction design of Silo's Mac app
before starting the production `mac-app` implementation.

> **Not product, and not authority over the plan.** Every piece of data in `Sources/Store.swift`
> is simulated. Where this study and `plan/` differ, `plan/` holds. The production Mac app starts
> fresh, stays views-only over `libsilo_client` (`engine/include/silo_client.h`), and implements
> only what `plan/views/features/mac-app.json` and the taken decisions specify.

## What this reference covers

Entries it illustrates:

- `first-screen-branching-timeline` — Overview with a collapsible strip of live blocking asks only
  (vanishing when none wait) above `Timeline | History`:
  - `Timeline`: shared branching graph of peer computers, checkpoints, forks, pre-restore saves,
    activity sparks, past alert/audit marks, compact `Flagged` filter, anchored floating
    checkpoint/span action cards, hover callouts, and floating compare banner.
  - `History`: chronological log of checkpoints, forks, restores, and user-initiated boundary,
    secret, link, and lifecycle changes across all computers (filterable by category and computer,
    including dropped computers) with inline revert and restore actions.
- `computers-are-peers` — Peer computers (`dev-box`, `fix-auth`, `try-bun`, `docs-site`), top-bar
  draggable tab reordering, `+` / `⌘N` New Computer panel, and Start/Stop/Pause/Resume/Fork/Drop
  on any computer (dropped computers move to the bin while forks preserve lineage).
- `mac-app-design` & `mac-app` — Two explicit workspace modes inside a computer (`Live` or
  non-live `Receipt · #A → #B`; clicking checkpoint `#N` opens the receipt ending at `#N`),
  scoping the four core lenses (`Record`, `Diff`, `Network`, `Traffic`) plus receipt copy/export,
  with visually distinct extension lenses (`Audit` with its indigo `Extension` badge reading
  `Traffic` conversations).
- `kinds-look-different` — Epistemic visual language across light and dark modes: solid rail for
  facts, dotted rail + italic for unverified reports, indigo diamond rail for extension opinions,
  amber for live asks and gaps, crimson for core alerts.
- `what-a-receipt-is` & `receipts-of-work` — Fixed receipts between two checkpoints (including
  across a fork from a base checkpoint), with no core single-agent-summary box.

## Files

| File | Role |
|---|---|
| `Sources/DesignSystem.swift` | Dark/light color palette, typography, spacing, epistemic rails, buttons, floating panels, badges |
| `Sources/RootShell.swift` | Window chrome, top bar (Overview, draggable peer tabs, `+`, Secrets, recessed Search trigger), floating Secrets/New Computer/Jump-to panels, Menu Bar companion |
| `Sources/OverviewTimelineView.swift` | Live blocking asks strip, `Timeline \| History` bar, branching canvas graph, anchored selection/hover cards, floating compare banner |
| `Sources/OverviewHistoryView.swift` | Fleet-wide chronological History view with category/computer filters and inline revert/restore |
| `Sources/ComputerWorkspaceView.swift` | Workspace bar, checkpoint spine (click/drag/Shift-click), non-live `RECEIPT` strip, `Record`/`Diff`/`Network` lenses, computer lifecycle menu |
| `Sources/FlightRecorder.swift` | Virtualized `NSTableView` record stream with epistemic rails and copyable row selection |
| `Sources/DiffPane.swift` | Unified and split syntax-highlighted diff viewer with file list and outside-repo/test marks |
| `Sources/TrafficLensView.swift` | Wire conversations, subagent lineage, prompt diffs, and sealed reasoning spans |
| `Sources/AuditLensView.swift` | Reference extension lens (`Audit`) showing explicit extension framing and citations back into core lenses |
| `Sources/SecretsSheetView.swift` | Secrets management panel (names, host scoping, per-computer attachment, never showing values) |
| `Sources/Store.swift` | **Simulated mock state only** — do not reuse in production; replace completely with `libsilo_client` state |
| `Sources/SiloApp.swift` | SwiftUI `App` entry point, menu commands, shortcuts, and menu-bar extra |

## Building and running the reference (macOS 26)

```bash
mkdir -p /tmp/SiloRef.app/Contents/MacOS
cp research/2026-11-30-mac-app-ui-reference/Info.plist /tmp/SiloRef.app/Contents/Info.plist
swiftc -O -swift-version 6 \
  -o /tmp/SiloRef.app/Contents/MacOS/SiloV7 \
  research/2026-11-30-mac-app-ui-reference/Sources/*.swift
codesign --force --deep --sign - /tmp/SiloRef.app
open /tmp/SiloRef.app
```

## What was verified and what was not

- **Verified:** All 12 Swift files compile cleanly under `-O -swift-version 6` with zero errors and
  zero warnings on macOS 26; simulated store logic passed 346 assertions; dark, light, and narrow
  (980×680) layouts were visually inspected across Overview Timeline, Overview History, Create
  Computer, Receipt Diff, and Audit Extension views.
- **Not verified:** Real engine/C-FFI integration (`libsilo_client`), real virtualization/network
  behavior, long-running memory/CPU profiling under real high-volume record streams, and automated
  GUI click/drag/popover end-to-end tests.
