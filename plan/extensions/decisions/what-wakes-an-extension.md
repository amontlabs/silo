# What wakes an extension

- polarzero, on 20 November 2026: "wakes on" is clearly better wording than "triggered", which is
  kept for a rule or a precaution. In a manifest the field is `on`.
- The second case is the classifier: the answer comes from a fixed list
  (`what-makes-a-classifier` in the part `opinions`).
- A request waits only where a tool that protects was granted: `request-waits-only-by-precaution`.
- That every wait ends is in the part `boundary`: `classifier-wait-limit`. Whether a request goes
  on or is denied when no answer comes in time is a default, settled when this is built.
- polarzero, on 21 November 2026: it must be obvious in the app when an extension's computer can
  be woken, and under which conditions. The user should know. Hence the last sentence of the
  answer, and its property.

## Found by an audit, 22 November 2026

An agent's part. This says "If it does not answer in time, the wait ends as its manifest says", and
`precaution-on-unsure` still asks what a precaution does when its classifier does not answer. An
extension granted "deny or hold the requests of main" is silent, and its manifest says "let it go
on": what it exists to stop passes. The audit proposes to narrow `precaution-on-unsure` to "What
does a precaution do when its classifier answers unsure?". If Silo should bound what a manifest may
say (deny or hold, never let go on), that is a new decision naming this one.

The question is put to polarzero in `extension-that-does-not-answer`, under "The choice".

## Raised on 22 November 2026, by an agent

`extensions-in-sequence`, not decided, has a pattern inside Silo that is unsure about a tool call
wake an extension that asks a small model. That opinion is not a time, a new line of the record, a
click or a waiting request, so with this answer nothing wakes the extension. If the feature is
wanted, "an opinion of a classifier the manifest names" joins what wakes an extension.
`extension-that-does-not-answer` already replaces this decision and repeats the same list, so it
can carry the change.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-rules-precautions-extensions-tla-audit`
and `research/2026-12-02-wave4e-counter-and-recipes-security-audit` (on their audit branches, not
yet on `main`). An extension's own lines wake it. The Audit extension of `said-compared-with-done`
wakes on new lines and gives an opinion, which is a new line. It needs no tool call to loop: its
ended command, a refused call and a skipped wake are each a line, and with its computer stopped
every wake is skipped and every skip wakes it, for ever (TLC printed that cycle). Two audit
extensions that read each other's opinions wake each other for ever (19 states). A filter on the
source alone is not enough: then no extension is woken by another's tool use, which is what
`extensions-in-sequence` is for. Each wake of an extension that asks a model is billed to your key.

Proposed, added: "Every line carries the depth of the wake that caused it, through an extension's
tool use and through what a precaution does on its opinion. An extension is never woken by its own
tool use, nor by a line at the fixed depth of `extensions-in-sequence`." And in `extension-spend`, a
number of wakes per hour for each extension.
