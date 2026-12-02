# What a receipt is

## The choice

An agent's part, updated 30 November 2026. You fork `try-bun` from `main` #40 and let an agent work
until `try-bun` #46. You want to inspect what actually happened between `main` #40 and `try-bun` #46
— or between any two checkpoints of one computer — without trusting the agent's own summary.

The options:

- Core checkpoint-span account made from the record and diffs, open to extensions (recommended).
  Silo's core computes the receipt deterministically for any `(from, to)` checkpoint pair on a
  computer, or from an ancestor checkpoint on a base computer to a checkpoint on a fork in its
  lineage. It holds facts (diffs, model traffic, hosts, dropped packets, gaps) kept strictly apart
  from unverified inside reports, and in the app it scopes `Record`, `Diff`,
  `Network` and `Traffic` to that span with copy and export. Extensions can build on a receipt —
  for example, an Audit extension adding an `Audit` lens that checks agent claims against the record
  or inspects subagent prompt drift.
- A separate run-centric summary written or judged inside core. Forces core to guess where a single
  "initial request" started across multi-turn or forked histories and mixes extension opinions into
  core facts.

Recommended: core checkpoint-span account, extended by audit extensions. It stays grounded in what
Silo reliably captures and makes every checkpoint span — including ancestor-to-fork spans — directly
inspectable, exportable and auditable.

## polarzero's words, 30 November 2026

polarzero clarified that a receipt is fundamentally a way to use checkpoints: requesting an
unopinionated core diff and record between any two checkpoints of a computer, or from an ancestor
checkpoint of a base computer to a checkpoint of a forked computer. Extensions then extend those
receipts with promptable audits over the differentiated log of facts, reports and model transcript.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-books-balance-receipts-tla-audit` and
`research/2026-12-01-punchhole-thinning-and-wave3c-counter-tla` (on their audit branches, not yet on
`main`). The build requirements are in `receipts-of-work`'s audit notes.

- "between any two checkpoints of a computer": after a restore, two checkpoints of one computer can
  sit on two branches, `#2` saved before the restore and `#3` taken after going back to `#1`.
  Nothing happened between them; there is a diff. Proposed: "a receipt runs from a checkpoint to
  one it leads to by the parents checkpoint lines name, on one computer or across forks, and any
  other span is refused as a sibling fork's is (`unknown_checkpoint`)". The Timeline already knows
  which pairs those are.
- The cut at a checkpoint must hold for every source at its moment, not only the disk: a checkpoint
  line names, for each source's count, the number of the last line before its moment, and a receipt
  cuts each source there.
- With the save of `restore-saves-first`, every line is in exactly one receipt ending at a
  checkpoint, except a dropped computer's last stretch. The audit proposes that a drop takes a
  checkpoint first.
