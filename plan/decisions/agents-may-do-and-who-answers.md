# What may an agent inside a computer do

## The choice

An agent's part, 25 November 2026, from the challenge of #352 (file 04) to `what-an-agent-inside-may-do`,
which polarzero took.

The case: an agent in main wants a host it was not given, and Silo asks you. The `silo` command on
your Mac can answer asks. An agent running on your Mac, or a script it wrote there, runs `silo` and
answers yes. The earlier answer says anything that grants more "asks the user", and the command
cannot tell the user from an agent.

The options:

- The user answers in Silo's app or with Touch ID, never by a command (recommended). 1Password does
  the same with Touch ID per terminal session. It costs an answer from a script, and a prompt you
  see each time. An app with Accessibility on your Mac can still click through, which 1Password
  also says; that is the residual risk.
- Any client may answer, as the earlier answer allows. It costs the case above.

Recommended: the app or Touch ID. It is polarzero's call, because it adds a prompt you see.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-plan-and-threat-model-audit` and
`research/2026-12-01-macos-security-and-apfs-live-probes` (on their audit branches, not yet on
`main`). A compromised VS Code remote, or an agent running on your Mac, runs `silo links approve 7`
and `silo network set-mode c1 open`. The command files both as granting, and the engine takes both
as yours: it authenticates by Unix user only and records no program. This answer says "never by a
command", is not taken, and the built `silo` command answers links. No check of a signature can tell
`silo` run by you from `silo` run by an agent: it is the same signed file. Proposed: "A call that
grants or destroys is answered only in Silo's app, or with Touch ID. From any other program it is a
request for your answer. Each call records the program that made it, by path and signature, as a
fact." Then take this entry and add it to the needs of `mvp-api-v2`, `mac-app` and `silo-command`.
polarzero's to rule.
