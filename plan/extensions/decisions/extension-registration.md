# Registering an extension

## The choice

An agent's part, 22 November 2026. You installed an extension that sums up main's day each
evening and gives its opinion when a request waits for it. Its author changes one of its files, and
one evening its summary is still running when its next wake comes.

The options:

- Strict (recommended). A changed file is a new version: nothing of it runs until you import and
  install it again, and you see what changed. A wake that comes while the same wake still runs is
  skipped and recorded. A request that waits always gets its own answer, up to a fixed number at
  once, and past that it ends as the extension says it should. Each command runs for a limited
  time. It costs a click for every update, and a slow extension loses wakes.
- Lenient. Files update in place, and every wake runs however many pile up. It costs control: code
  you never accepted runs with what you granted, and a slow extension can pile up commands until
  your Mac slows down.

Recommended: strict. What you granted was granted to the version you saw, and a pile of an
extension's commands should never be what slows main.

## Notes

Not designed. What wakes an extension is put forward in `what-wakes-an-extension`; how it is installed is the
feature `importing-an-extension`.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-rules-precautions-extensions-tla-audit`
(on its audit branch, not yet on `main`). An extension can act between its wakes. On its first wake,
its command starts a loop in its computer that calls `protect: pause` on main every minute. Each
call comes from the extension's computer over its channel, which is all this answer checks, so each
is taken, and what you see of its wakes is not what makes it act (TLC). Proposed, added: "The engine
takes a tool call only from the command of a wake that is still running, by a token it hands that
command. A call with no token, or with the token of a wake that ended, is refused, and the refusal
is a fact."
