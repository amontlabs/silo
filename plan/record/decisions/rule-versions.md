# Rule versions

## The choice

An agent's part, 22 November 2026. At 15:00 you tighten a rule on main so that it reaches github.com
only. At 15:00:01 a connection to npmjs.org still goes through.

The options:

- Rules have versions (recommended). The line of that connection names the version of the rule that
  let it pass: the old one, a second before the new one arrived. It costs keeping every past version
  of your rules.
- The latest rule only. The line names the rule, not which text of it. It costs the answer to why
  that connection passed.

Recommended: rules have versions. A record of decisions is of little use if you cannot tell which
rule text decided.

## Notes

"Driver" and "core" are the engine's words, set by `engine-shape` in the part `engine`. The record
names no check for this sentence: `simulator` is put forward here.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-rules-precautions-extensions-tla-audit`
(on its audit branch, not yet on `main`). You add a deny rule, then say yes to a held push. The new
version goes from the core to the helper; your yes goes from the app through the engine. When the
yes arrives first, the helper releases the push under the old rules (TLC). Proposed, added: "An
answer to an ask names the rule version in force when you gave it. A driver applies it only once it
holds that version."
