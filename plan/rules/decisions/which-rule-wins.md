# Which rule wins

The record also says: "Everything is denied unless a rule allows it or you say yes to an ask."
The part on the yes to an ask is settled by `kinds-of-action`: your yes is a grant. The part
in force is "no rule means deny", in `deny-beats-hold-beats-allow`.

`rule-order-never-matters` is the record's sentence without its first word, "So", which tied it
to the sentence before.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-rules-precautions-extensions-tla-audit`
(on its audit branch, not yet on `main`). One case no entry settles: you remove the rule that holds
pushes while an ask about a push is open, no other rule matches pushes, and then you say yes. The
model lets the push pass, as this entry's note reads: your yes beats "no rule", and only a deny rule
beats your yes. This is polarzero's to rule. Recommended: the yes passes, since it is the grant
`kinds-of-action` names and you saw exactly that request. The other option, that removing a rule
closes its asks, refuses an ask you answered without a word.

The property `rule-order-never-matters` also contradicts "no rule means deny" in its second half:
with no rule for `crates.io`, adding "allow crates.io" overrides a deny that applied. What it means
is a deny rule or a hold rule, and TLC checked it in that form: "The order in which rules were
written never changes the result, and a new rule never overrides a deny rule or a hold rule that
already applies."
