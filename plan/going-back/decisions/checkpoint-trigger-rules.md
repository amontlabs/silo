# Can you set rules and precautions for when Silo takes checkpoints

## The choice

An agent's part, 29 November 2026. You want main to take a checkpoint whenever a request reaches
`api.stripe.com` (a fact), whenever a probe reports a database migration starting (a report), or
whenever a classifier says a run is "not safe" (an opinion). You also want to adjust how often
Silo's own interval checkpoints run, without learning a second trigger mechanism beside rules and
precautions.

The options:

- Drive checkpoint triggers through rules and precautions, and ship Silo's own automatic triggers as
  editable rules (recommended). Taking a checkpoint is already filed as `protective`
  (`kinds-of-action`), so facts trigger it through rules and reports or opinions trigger it through
  precautions, using the same mechanism as every other action (`mechanism-not-use`). Built-in
  interval, ask and turn triggers ship as rules you can inspect and edit, matching how
  `thinning-checkpoints` ships thinning as an editable rule. It costs guarding against hostile
  spam: a computer that emits reports or requests rapidly could trigger many checkpoints, so Silo
  runs at most one checkpoint at a time per computer, coalesces triggers inside a minimum spacing,
  and thins rule- and precaution-triggered checkpoints as automatic checkpoints rather than keeping
  them forever like checkpoints taken by hand. It also waits until rules and precautions ship after
  MVP (`mvp-scope`).
- Keep automatic checkpoints as fixed engine settings and offer checkpoints only inside precautions
  (`precautions-you-set`), not inside rules on facts. It avoids unifying built-in checkpoint
  triggers with the rule engine. It costs an artificial split: thinning is a rule and precautions can
  take checkpoints, while a rule on a fact (such as a secret used or a request to a named host)
  cannot take a checkpoint, and built-in checkpoint triggers cannot be inspected or edited in the
  same place.
- Add a separate checkpoint-trigger configuration in MVP before rules and precautions exist. It
  would give custom triggers earlier. It costs building a throwaway trigger system for one action
  against `mechanism-not-use`, or pulling the rule and precaution engine into MVP against
  `mvp-scope`.

Recommended: drive checkpoint triggers through rules and precautions after MVP, with built-in
automatic triggers shipped as editable rules, and with coalescing and automatic thinning to bound
disk and I/O under spam.

## polarzero's words, 29 November 2026

polarzero proposed letting users set rules for when to checkpoint, triggered by facts, reports and
opinions from the record, noting that it fits Silo's model of exact facts versus guessed opinions
driving actions. polarzero agreed to keep this out of MVP and add it to `after-mvp` beside
`rule-actions-on-the-computer` and `precautions-you-set`.

## Notes

- **MVP stays unchanged.** In MVP, `checkpoints-taken-on-their-own` takes automatic checkpoints at
  intervals and engine-seen moments, and `checkpoints.create` takes manual ones. `checkpoints.list`
  in `mvp-api` already carries `trigger` on each checkpoint, so rule- and precaution-triggered
  checkpoints fit the same record and API shape after MVP.
- **No detour through a precaution's checkpoint.** Each checkpoint records its author (you, a rule
  or a precaution). Under `no-detour`, a rule never triggers on a checkpoint a precaution took and
  never includes it in a count.
- **Extensions stay indirect.** `extension-tools` does not give an extension a direct tool to take
  a checkpoint; an extension gives an opinion, and a precaution you set decides whether to take a
  checkpoint on it.
