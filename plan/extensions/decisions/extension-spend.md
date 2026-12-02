# What an extension spends

## Audit notes (December 2026)

An agent's part, 2 December 2026, from
`research/2026-12-02-wave4e-counter-and-recipes-security-audit` (on its audit branch, not yet on
`main`). An extension's wakes are not counted. Even with a fixed depth of extensions in sequence,
one line from outside causes wakes that multiply at each level (see `what-wakes-an-extension`), and
each wake of an extension that asks a model is billed to your key. Proposed, added: each extension
starts with a number of wakes per hour, which you can change.
