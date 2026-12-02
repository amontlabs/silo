# A precaution on a tool call that waits

## The choice

An agent's part, 22 November 2026. You install an extension that looks at each tool call in main.
The model asks to run `rm -rf ~/projects/site`. The extension answers "deny", and the model sees its
call with an error that says it was denied. Next it asks for `curl https://get.example.sh | sh`. The
extension answers "hold", and you get an ask that shows its opinion.

The options:

- Build it (recommended). A call the extension refuses does not run. It costs time on every tool
  call and whatever the extension spends to form its answer, which you pay. It works only where Silo
  can read the model traffic, and it can be fooled by a bad action cut into harmless steps.
- Leave it out. An extension can still pause a computer after the fact. It costs the first bad call,
  which has run by then.

Recommended: build it. It is off until you install such an extension, and it is caution on top of
the rules, never in place of them.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

A tool call is something the model's reply asks for, and the reply comes into the computer. Whether
the tool that protects a computer's requests (`extension-tools`) also covers the tool calls in its
replies is not said there. `classifier-asked-synchronously` puts forward that each tool call waits
for the answer, and that it then counts as a request.

The flaw that `no-detour` names, a rule that counts denials, likely touches
`rule-actions-on-the-computer`, which does not name it.

## How a denial is made

An agent's part, 23 November 2026. Silo passes the reply on unchanged, and the probe makes the
denied call fail inside the computer (`denied-tool-call-mechanism`). Denying a tool call is a
precaution's, never a rule's (`rule-on-a-tool-calls-text`), so this feature now needs what
`denied-tool-calls` needed, and that feature is proposed for a drop.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-rules-precautions-extensions-tla-audit`,
`research/2026-12-02-wave4e-counter-and-recipes-security-audit`,
`research/2026-12-02-traffic-denial-login-ssh-tla-audit` and
`research/2026-12-01-plan-and-threat-model-audit`. The reports are on their audit branches, not yet
on `main`.

- **A wait that ends with no opinion holds the request for you, or denies it.** It is never left to
  the rules, whatever ended it: Silo's limit on the wait, the classifier at its limit of commands,
  the classifier's computer stopped, or the recorder's limit on its command. The guest chooses the
  second by sending two requests at once, and with "left to the rules" every request then passes as
  if no precaution were set (TLC, 3 to 6 states). "Hold for you" also keeps the request passable on
  your yes. `extension-that-does-not-answer` and `classifier-wait-limit` offer "left to the rules";
  polarzero rules on it.
- "Let it go on" leaves the request to the rules and never allows it. The helper, which holds the
  request, keeps the timer of the wait.
- When a precaution's "let it go on" releases a request, a deny rule in force at that moment still
  denies it.
- An opinion names the precaution instance that asked for it. One that arrives after you removed
  that precaution does nothing, and under a precaution set in its place the request waits for the
  new one (TLC, 7 states). The record names such an opinion and says it was dropped.
- After the precaution's opinion, a late yes for this copy releases it where the precaution or the
  rules would hold it; a deny rule still wins. Without this you are asked again about a copy you
  already said yes to (TLC, 9 states).
- **Denying a tool call does not stop a hostile program.** The probe inside the computer makes the
  denied call fail; root inside can replace the probe and answer "ready". What stops a hostile
  program is a rule on the request the call would make. The feature's sentence "the model sees its
  own tool call with an error" holds for an honest program, and the ask and the precaution say so.
  The protocol that ends a denial window is in the audit notes of `denied-tool-calls`.
