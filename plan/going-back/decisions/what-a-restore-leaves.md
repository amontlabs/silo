# When you restore a computer, what stays as it is now

## The choice

An agent's part, 22 November 2026. At 15:00 you take a secret back from main and tighten its rules.
Then you restore main to 14:00.

The options:

- Only the inside (recommended). The disk and the conversations go back. The secret stays taken back
  and the rules stay tight. It costs setting things again by hand if you did want them as they were
  at 14:00.
- Rules and grants too. The computer also gets back the rules and the grants it had then. It costs
  you control, since a restore can reopen without a word something you closed since.

Recommended: only the inside. A restore should never give a computer more than it has now, and the
record of what happened must not be rewound.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from
`research/2026-12-02-wave4e-counter-and-recipes-security-audit` and
`research/2026-12-02-traffic-denial-login-ssh-tla-audit` (on their audit branches, not yet on
`main`). Two things the computer's helper or disk holds must stay as they are now:

- **Asks and answers.** At 15:00 an agent's charge is held and you say yes; the helper forwards it.
  At 15:00:01 you restore main to 14:59. The restore puts back the helper's record from before the
  yes was spent, the agent sends the charge again, the engine sends your yes again, and the charge
  goes through twice (TLC, 9 states, no fault). Proposed, added: "The asks, your answers and which
  yeses were spent stay as they are now. The helper keeps the spent list and late yeses outside
  everything a checkpoint holds."
- **Logins.** A checkpoint, then a renewal of an agent program's login, then a restore: the restored
  file holds a refresh token the provider already rotated, and main is signed out. Proposed: the
  login files of the programs Silo knows stay as they are now.
