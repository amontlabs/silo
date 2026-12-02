# When Silo misses something

## The choice

An agent's part, 22 November 2026. During one run, 3,000 of 40,000 reports about processes are lost.
Later you open the receipt of that run, which lists the commands that ran.

The options:

- Said wherever the run is shown (recommended). The record holds a gap, and the receipt, the
  timeline and the totals of that run say they are incomplete. It costs a mark you will meet on your
  busiest runs.
- Said only in the record. The gap is there for whoever looks for it, and the receipt reads as if it
  were whole. It costs your trust in every receipt once you find one that was not.

Recommended: said wherever the run is shown. Silo never fills a hole, and a hole you are not shown
is one you fill yourself.

A silence is not a loss. Pause and Mac sleep are recorded as `control` facts and pause the silence
timer. When a source that should be active stops sending while the computer runs and the Mac is
awake, the record writes a `silence`, and its next line or the end of its count settles whether
anything was lost.

## Notes

The record checks the property with a simulator that has a faulty source.

An agent's part, 30 November 2026. Aligned `every-loss-is-a-gap` with the widened `word-gap`
polarzero took today, and updated `silence` to stop its timer during pause and Mac sleep per
polarzero's direction on `sources-number-their-lines`.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-engine-crypto-sim-sourcecheck-audit` and
`research/2026-12-01-engine-wave3-counter-and-integration` (on their audit branches, not yet on
`main`). The answer covers sources that lose facts, not the engine's own record. A start that finds
record lines lost now stops with `record_lines_lost`, as it does with `record_ahead_of_engine`. That
protects the record, but leaves you, after deleting a scope to free space, with an engine that does
not start. A gap line, written once and then carried on from, or another named way to go on, is
needed. The check sees a lost scope but not a scope cut short; seeing that needs each computer's
last event, kept in the saved state or read at each start, which is a choice about the state's
format or the start's cost.
