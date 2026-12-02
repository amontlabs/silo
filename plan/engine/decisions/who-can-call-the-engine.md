# Who can call the engine

## The choice

An agent's part, 22 November 2026. An agent in a fork may use Silo's tools from inside. It sends the
engine a call that says it comes from the app, and asks for main's rules to be loosened.

The options:

- Every call proves where it comes from (recommended). The engine knows the call came from that fork
  by the way it arrived, whatever the call claims, and treats it as the fork's: it can grant the
  fork nothing more. A call that proves nothing is refused. It costs a step at install, when the app
  and the command line get what they prove themselves with, and a script of yours has to go through
  Silo's command line.
- Trust what runs on your Mac. Calls from your Mac need no proof, and only calls from inside a
  computer are marked. It is simpler, and any script can drive the engine directly. It costs the day
  the engine runs on a Linux host or a shared server, where other people's programs can reach it:
  the proof has to be added then, under tools that were written without it.

Recommended: every call proves where it comes from. It is cheap to build in from the first call and
hard to add later.

## Notes

Agent, 22 November 2026, from Guillotine and guillotine-mini (evmts), two Zig codebases by one
maintainer.

- The app and the command line reach the engine through one client (`engine-client`). Agents
  inside a computer may do what you can do in the app (`what-an-agent-inside-may-do`), so their
  calls reach the engine too, scoped to their computer.
- guillotine-mini's plan for its client makes authentication mandatory on its control port, and
  refuses an unauthenticated request before any handler runs.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-macos-security-and-apfs-live-probes` and
`research/2026-12-01-plan-and-threat-model-audit` (on their audit branches, not yet on `main`). The
answer leaves "how the app and the command line prove who they are" to find out, and the property
`every-call-authenticated` shows as validated. Measured on polarzero's Mac:

- A Unix socket does not say who made a call. Its audit token (`LOCAL_PEERTOKEN`, 2.5 µs) is the
  token of the process that last used the socket, read when the server asks. A program that wrote
  `network set-mode c1 open` and then `exec`ed `/bin/sleep` was accepted as `com.apple.sleep`. A
  client that exits before the check leaves no token (200 lookups of 200 failed). The probe
  proposes, for the "to find out": "On a Mac, the engine reads the caller's audit token before it
  sends the caller anything a call needs, checks its code against Silo's signing requirement, and
  refuses a call when the token read after it differs from the one checked. Silo is signed with the
  hardened runtime, without `get-task-allow` and without the entitlements that allow `DYLD_`
  variables or other libraries." Checking the code costs 0.25 ms for a client already seen and 0.4
  to 2 ms for a new one. XPC carries a token per message and is the other way; not measured.
- Signing comes first. The app is signed ad hoc (`app/Scripts/bundle-app.sh`), so its only identity
  is a CDHash that changes with every build; its identifier is forged in one command, and an
  injected library runs under its exact CDHash. Without a Developer ID team, the check can be
  written but proves nothing.
- No signature tells `silo` run by you from `silo` run by an agent: it is the same signed file. The
  threat model proposes: "A call that grants or destroys is answered only in Silo's app, or with
  Touch ID. From any other program it is a request for your answer. Each call records the program
  that made it, by path and signature, as a fact." That needs `agents-may-do-and-who-answers` taken,
  and in the `needs` of `mvp-api-v2`, `mac-app` and `silo-command`. polarzero's to rule.
