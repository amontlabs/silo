# How the Mac app is built

Decided on 16 November 2026.

The same decision says that macOS computers are driven from Swift directly, never through Rust
bindings: that half is `macos-vm-driver`, in the engine. "The app is views only" is a Decided line
of the design record's principles for what you see.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-mac-app-adversarial-audit` (on its audit
branch, not yet on `main`). The app holds copies of two of the engine's rules:
`EpistemicClassifier.classify(recordLine:)` is the recorder's `kindIndex`, and `ReceiptCut` is the
server's `receiptAcross`. The Swift copy of the first differed from the engine's, and nothing
compared them. The decision stands; the code does not keep it. What would keep it: the engine says
each line's kind in what it hands out, or a test runs both rules on the same lines; and a receipt
comes with the line numbers that bound it in each record, so that the app cuts nothing itself.
