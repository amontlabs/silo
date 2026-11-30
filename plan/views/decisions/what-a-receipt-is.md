# What a receipt is

## The choice

An agent's part, updated 30 November 2026. You fork `try-bun` from `main` #40 and let an agent work
until `try-bun` #46. You want to inspect what actually happened between `main` #40 and `try-bun` #46
— or between any two checkpoints of one computer — without trusting the agent's own summary.

The options:

- Core checkpoint-span account made from the record and diffs, extended by audit extensions
  (recommended). Silo's core computes the receipt deterministically for any `(from, to)` checkpoint
  pair on a computer, or from an ancestor checkpoint on a base computer to a checkpoint on a fork in
  its lineage. It holds facts (diffs, model traffic, hosts, dropped packets, gaps) kept strictly
  apart from unverified inside reports and the agent's reply, and in the app it scopes `Record`,
  `Diff`, `Network` and `Traffic` to that span with copy and export. Opinionated audits (such as
  checking agent claims against the record or auditing subagent prompt drift) live in an extension
  that adds an `Audit` lens on top of the receipt.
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
