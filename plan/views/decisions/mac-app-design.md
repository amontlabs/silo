# What kind of Mac app is Silo, and how should it look and feel

## Research needed before choosing

An agent's part, 29 November 2026. This decision stays open until reference research and visual
mockups (`guides/interface.md`) are done and reviewed with polarzero.

What the research needs to settle:

- **References and app shape.** Study well-crafted, fast native macOS apps and settle Silo's window
  and navigation geometry (for example, standalone main window vs. menu-bar companion plus main
  window, sidebar and detail layout, keyboard navigation, and how `first-screen` opens onto what
  needs you without turning into a cluttered status board).
- **Visual craft and hierarchy.** Typography, density, spacing, light and dark appearance, and how
  facts, unverified reports and agent summaries look unmistakably different (`kinds-look-different`,
  `never-shown-as-a-fact`), including dedicated views for file-change facts (diffs) and receipts.
- **Responsiveness and smoothness.** Rendering choices in Swift (SwiftUI vs. AppKit where scrolling,
  diff rendering or large record lists need it), frame-time and interaction budgets, incremental
  updates from `libsilo_client`'s snapshot and `follow` event stream, and instant-open cached state
  with no blank flashes.

## polarzero's words, 29 November 2026

polarzero asked to make how the Mac app looks and feels a decision to settle before building
`mac-app`, with research into references to choose the kind of app Silo should be, putting high
priority on making it look great, ultra performant and smooth.
