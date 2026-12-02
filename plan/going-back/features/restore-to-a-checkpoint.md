# Restore

## The choice

An agent's part, 22 November 2026. In a fork where one agent works, a migration goes wrong at 15:40.
You restore the fork to 15:38. Silo first saves 15:40 as a checkpoint, then the disk and the agent's
conversation go back to 15:38.

The options:

- Build it (recommended). One step puts a computer back to a checkpoint, main included, while the
  record, the rules and what was spent stay as they are now. It costs the programs that were
  running, which end; in main every agent goes back, not only the one that went wrong.
- Leave it out. You go back only by forking from a checkpoint and making the fork main. It costs
  steps each time, and on a Mac a second macOS computer to run the fork, which Apple allows only
  once beside main.

Recommended: build it. When one agent works alone in a computer, putting that computer back is the
direct answer, and forks stay for when others are at work in it.

## From option A's first-run transcript

Agent, 25 November 2026, from `research/2026-11-25-first-run-option-a/` (gap 9 there). In option A, restore is the only way back on the first morning. Codex deletes `~/work/shared-fixtures/` at 02:40, and Claude Code works in `~/work/app` until 05:58. Restoring main to 02:40 takes back three hours of Claude Code's work to bring back one folder. Done by hand, it is two restores and a copy out and in over SSH, and the tmux session in main ends twice. #370's step 5 has `silo look` and `silo put-back` for exactly this case, and #373 moves both out of A. Recommended: keep them in A. `put-back` needs the reader, which A builds in step 5, and #378's care for a copy made as root in a computer an agent controls.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-checkpoints-durability-tla-and-audit`,
`research/2026-12-01-boundary-oauth-tla-counter-audit`,
`research/2026-12-02-traffic-denial-login-ssh-tla-audit` and
`research/2026-12-02-boundary-and-storage-wave5-counter-audit`. The reports are on their audit
branches, not yet on `main`. The rules in `checkpoints-taken-on-their-own`'s audit notes apply to
the save. In addition:

- A restore saves first, as an ordinary moment. It copies the blocks it changes into the save's
  delta and flushes them, and only then swaps the restored disk in, with a marker. Nothing starts
  the computer while a restore is under way. Without this, the save does not hold the disk as it
  was before the restore (TLC, 16 states). It costs space: the changed blocks are held twice until
  the old disk file is deleted.
- The swap commits with the effect number that asked for it, so an engine that crashes after the
  swap does not swap again over a disk the restarted computer wrote (rule 5 of
  `computers-linux-main-on-a-mac`'s audit notes).
- A restore whose last folder flush fails removes its output file before it reports the failure.
  Today it says it failed and leaves the file in place.
- A restore ends the computer's sign-ins, as a stop does. The helper frees the computer's one-shot
  callback ports before it replaces the guest, and refuses any later open of a link the old guest
  asked for. Each link row keeps the guest it came from. Without this, a callback is forwarded into
  a guest whose waiting program is gone (TLC, 9 states).
- A restore takes the login files of agent programs back too. Case: a checkpoint, then Claude Code
  renews its login, then a restore. The disk now holds the replaced refresh token, the program's
  next renewal is refused, the provider revokes the login, and the computer is signed out (TLC,
  7 states). Keeping those files as they are now is the open answer of `what-a-restore-leaves`,
  after MVP. Until polarzero rules on it, this feature has to say what a restore does to a login.
- Each restore opens a new count of the kernel's reports, after the paused guest's ring is drained
  (`reports-matched-to-facts`'s audit notes).
