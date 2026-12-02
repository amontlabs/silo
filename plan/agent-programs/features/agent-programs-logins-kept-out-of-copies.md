# Logins kept out of copies

## The choice

An agent's part, 22 November 2026. Claude Code is signed in on main with your subscription. You fork
main to let an agent try a tool you do not trust yet. The fork starts without the login, and you
sign in there only if you want Claude Code in it.

The options:

- Build it (recommended). A fork, or a computer you share, starts without the logins your agent
  programs keep, unless you or a rule you set let one through. It costs a sign-in in each fork that
  needs one. For a program Silo does not know, it cannot find the login, so Silo says before the
  fork is made that it may be copied. On a macOS computer Claude Code keeps its login in the
  keychain, and how Silo leaves out one item of it is still to find out.
- Leave it out. A fork carries every login, as it carries the rest of the disk. It costs a promise
  in force, that a login does not end up in a fork by accident, which would have to change.

Recommended: build it. It keeps a promise in force, and a fork is where you put the agent you trust
least.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

It rests on `logins`, which is open. It may be too early to be a feature.

## Audit notes (December 2026)

An agent's part, 2 December 2026. A TLA+ trial of logins in forks and restores
(`research/2026-12-02-traffic-denial-login-ssh-tla-audit`, on its audit branch, not yet on `main`)
found that a login leaves through the disk's bytes, not only its files:

- A login file removed from a fork's copy stays in its freed blocks, and each renewal that rewrote
  it left an earlier refresh token there. A replaced refresh token used from the fork makes the
  provider revoke the whole login, which is how OAuth's reuse detection works: `main` is signed out
  though nothing in it changed (TLC, 5 and 7 states). After replaying the journal of the fork's
  copy, Silo punches every block ext4 marks free, and keeps `inline_data` and `data=journal` off in
  its images.
- A transcript that holds `cat ~/.codex/auth.json` carries the token into the fork with the
  conversation. Copies of a token of a program Silo knows are overwritten, found by their form.
- A login that rotates is never carried into a fork: whichever computer renews second uses a
  replaced token, and both are signed out. The notes of `fork-and-sign-in` measured this with Codex
  0.172.0 and Claude Code 2.1.331. Carrying is offered only where the boundary holds the login, as
  for an API key or an MCP sign-in.
- A restore takes the login back to a replaced token (`restore-to-a-checkpoint`'s audit notes).
- A fork made from memory copies the tokens a program holds in memory, which no disk rule reaches
  (`forks-of-running-linux`).
- "By accident" is the scope this feature can promise: an agent that copies
  `~/.claude/.credentials.json` to `/var/tmp/x` on purpose carries it into every fork
  (`research/2026-12-01-plan-and-threat-model-audit`).
