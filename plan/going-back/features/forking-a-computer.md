# Forks

## The choice

An agent's part, 22 November 2026. You want an agent to try moving your project to Node 24 without
touching main. You fork main. The fork starts with main's disk, its own name and its own screen, and
without your secrets or sign-ins. The agent works there, and main loses nothing.

The options:

- Build it (recommended). Any computer, or any of its checkpoints, can be forked. It costs a cold
  start: the fork boots, and the agent program starts again in it, where you may have to sign in. On
  a Mac, Apple allows two macOS computers at once, so a macOS main can run one macOS fork at a time.
  A second is refused, with the reason, until one of the two stops.
- Leave it out. Risky work happens in main, or in a fresh computer made from a recipe. It costs main
  itself when the try goes wrong, or the time to set up again everything that is not in a recipe.

Recommended: build it. Trying something in a copy of the real computer is what people already do
with snapshots of virtual machines and with Git branches, and here it costs main nothing.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

Trying a tool in a fork, which `when-a-fork-is-made` names, could be a feature of its own.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-checkpoints-durability-tla-and-audit`,
`research/2026-12-01-macos-security-and-apfs-live-probes`,
`research/2026-12-01-punchhole-thinning-and-wave3c-counter-tla`,
`research/2026-12-02-traffic-denial-login-ssh-tla-audit` and
`research/2026-12-01-boundary-oauth-tla-counter-audit`. The reports are on their audit branches, not
yet on `main`.

- The fork's clone is taken by the helper under its moment lock, reads the deltas up to the one open
  at that clone, and is flushed before the fork is recorded as made (TLC).
- A fork of the running disk shares its blocks and stores what changes afterwards. A fork of a
  checkpoint is a clone of `disk.raw` with the newer deltas laid over it, so it already holds every
  block changed since that checkpoint: up to 20 GiB after 20 GiB of rewrites. The app says which
  fork is the cheap one.
- On a full APFS volume, a write to a block a clone still shares returns success from `pwrite` and
  fails with `ENOSPC` at the flush, while reads show the new bytes (measured). The helper flushes
  before it answers a guest's write on a fork, or reports the guest's next flush as failed and
  pauses the computer. Every flush result is checked. A Time Machine local snapshot shares blocks
  the same way (inferred from clones, not measured).
- "Without your sign-ins" has to hold for the bytes. A login file removed from the fork's copy
  stays in its freed blocks, and every renewal that rewrote the file left an earlier refresh token
  in freed blocks too. Root in the fork reads the raw disk. A replaced refresh token used from the
  fork makes the provider revoke the whole login, so main is signed out (TLC, 5 and 7 states). After
  replaying the journal of the fork's copy, Silo punches every block ext4 marks free, keeps
  `inline_data` and `data=journal` off in its images, and overwrites the copies of tokens of the
  programs it knows, found by their form (a transcript that holds `cat ~/.codex/auth.json`). A login
  that rotates is never carried into a fork. The rest is `fork-and-sign-in`, after MVP. The punch
  also removes main's private SSH host key from the fork.
- "Without your secrets": the fork's disk holds the parent's placeholders, and the built `fork`
  attaches nothing. With one placeholder per secret per computer, as `secret-placeholder` says, a
  secret later attached to the fork is swapped only for the fork's own placeholder, so `gh` in the
  fork sends the parent's and gets 401. The built placeholder is the same in every computer, which
  avoids that and loses which computer copied it. polarzero rules on which
  (`secrets-held-outside`'s audit notes).
