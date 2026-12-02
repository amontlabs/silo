# An agent program's own account, checked

## The choice

An agent's part, 22 November 2026. An agent in main calls the model 40 times with Claude Code's
sign-in, outside Claude Code. Silo sees the 40 calls, Claude Code's own account holds none of them,
and you get an alert.

The options:

- Build it (recommended), as an option you turn on for a computer. It costs a reader for each agent
  program's account, extra work and disk where it is on, and false alerts for a program whose
  account is not yet known to match.
- Leave it out. The 40 calls are still counted and shown. It costs the sign that they did not come
  from Claude Code.

Recommended: build it, after the features you meet every day. It is a check for the computer you
have a reason to doubt, and nothing else depends on it.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-traffic-denial-login-ssh-tla-audit` (on
its audit branch, not yet on `main`). A program's own account, such as Codex's report of what a
script ran (`code-mode-calls-reported`), is written by a program a model drives, and a model can make
it misreport a call (TLC, 9 states). It is compared with the processes and writes of the kernel
ring (`processes-in-the-record`), and a difference goes to `account-mismatch-precaution`.
