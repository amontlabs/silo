# Numbered lines (v2)

An agent's part, 2 December 2026 (ruling taken under polarzero's delegation after the `SiloRecordCounts` TLA+ trial). Replaces `sources-number-their-lines`.

## Why this replaces `sources-number-their-lines`

During the `SiloRecordCounts` TLA+ trial (`record-of-a-computer`'s `## Protocol model`), TLC found two protocol bugs in the earlier rule with zero faults injected:

1. **Repeated open before the welcome arrives (25-state counterexample, `LinesDurableIfNoFault`).** Under the earlier rule ("opening a new count while one is open leaves a gap of unknown size"), a connection break or recorder crash after the open mark was flushed and before the welcome reached the source caused the same source process to send its hello again; the recorder closed the freshly opened empty count with an unknown-size gap even though nothing was lost. **Fix:** the open mark records the source process that asked; that same process asking again while the open count still holds no lines receives the same count id back.
2. **Repeated flush acknowledgements.** A flush that added nothing re-sent the same acknowledgement and could fill the link. **Fix:** a flush acknowledges only what it added (a higher last durable number, or the count's end).

Every other rule of `sources-number-their-lines` (count ids, home chain, durable-before-ack, exact and unknown-size gaps, awake-only silence timer, crash recovery, and per-source behavior under pressure) is unchanged.
