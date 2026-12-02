# Does every wait at the boundary end at Silo's own limit

## The choice

An agent's part, 22 November 2026. You installed an extension that gives its opinion on each tool
call of main before the call goes on. Its computer hangs while a call from main waits for it, and
the agent program that made the call has no time limit of its own.

The options:

- Silo's own limit, always (recommended). Silo ends the wait itself, at a limit it keeps, whatever
  is stuck: the extension, your app or the agent program. The call is then denied or left to your
  rules, as the setting of that extension says. A hold for your yes ends the same way. If the part
  of Silo that holds the call crashes, the call fails with it and nothing passes. It costs a call
  refused, or passed to the rules unchecked, when a slow extension would have answered a moment
  later. On a crash, it also costs a broken connection, which the agent reads less well than a
  refusal.
- The extension's own limit. Each extension says how long it may take. It costs you control, since
  an extension that is stuck or hostile keeps your agents waiting for as long as it wrote.
- Best effort. The wait ends when the opinion comes, or when the agent program gives up. It costs an
  agent stuck for good behind an extension that hangs and a program that never gives up.

Recommended: Silo's own limit, always. A hold already ends this way, and a limit that depends on the
extension or on the agent program does not end the wait when either of them is stuck.

## Notes

The record's wording, Proposed: "Waiting for a classifier's opinion is not a hold: a hold waits
for you. That wait ends at Silo's limit in the same way, and what then happens to the request is
the default of 14.1, question 17." That default is asked in `extension-that-does-not-answer` in `extensions`.

The property it sets is row 35 of the record's section 10, whole. For a hold, the part in force
is `hold-limit`.

- That no wait at the boundary ends by best effort is polarzero's, said of the limits on a hold and
  on every wait at the boundary.

## How long the agent program waits on its model (24 November 2026)

An agent's part, 24 November 2026. A classifier that judges a tool call in the model's reply holds
that reply, so its wait is bounded by how long the program waits on its model. Measured in
`how-a-hold-ends`: with nothing new on the stream, Claude Code 2.1.331 and Codex 0.172.0 both
wait 300 seconds, then send the request again, and that second request is paid again. Silo's limit
on a classifier's wait has to stay well under 300 seconds, or the program sends the request a second
time while the first one is still held.

An agent's part, 26 November 2026 (`research/2026-11-25-boundary-end-to-end/heavy-night.md`).
Built as the answer says: #353's detector with #383's rules in a process of its own, the boundary
keeping the 2 s wait for its opinion and the hold's 90 s, each with its own timer, and
`on_no_opinion` set to deny or leave to the rules. The detector decided in 0.1 ms (p50) and
0.5 ms (p99) on 6,188 requests in two minutes; a unit test ends a precaution that never answers at
the limit (`boundary/src/hold.zig`).

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-rules-precautions-extensions-tla-audit`
and `research/2026-12-01-plan-and-threat-model-audit` (on their audit branches, not yet on `main`).
"Left to the rules" lets a request pass that no opinion was given about. TLC forwarded one in four
ways: Silo's limit on the wait (3 states), the classifier at its limit of commands (6), the
classifier's computer stopped (5), and the recorder's own limit on the classifier's command (5). The
program inside chooses the second by sending two requests at once, or a tool call of 200 KB. With
"hold for you" or "deny" the property holds on every state, and "hold for you" also keeps the
request passable on your yes. Proposed: "A wait for a precaution that ends without its answer, for
any reason, holds the request for you. It is never left to the rules. Each such end is a fact, and
three in a row raise an alert." The same holds for `extension-that-does-not-answer`.
