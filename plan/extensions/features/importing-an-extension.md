# Importing and installing an extension

## The choice

An agent's part, 22 November 2026. You import Disk watch from a folder. Before anything changes,
Silo shows that it adds no rules, makes a Linux computer from its recipe, wakes every minute, may
read /work on main and alert you, and that main's files can then reach hooks.slack.com through it.
You install it on main only, and give it the Slack address its recipe asks for as a secret.

The options:

- Build it (recommended). Nothing an extension does is a surprise, and you choose which computers it
  touches. It costs a list to read before each install, and a computer of its own on your Mac for
  each extension that runs code. Taking an extension back is set aside for later
  (`installing-an-extension`), so until that is built, what you granted stays granted: if you want
  Disk watch gone, you can only stop its computer. An agent recommends bringing that feature forward
  to be built with this one, and it moves only if you say so.
- Leave it out. No extension can be added. It costs every other feature of this part, which all
  start with an installed extension.

Recommended: build it. Seeing everything before anything changes is what makes it reasonable to plug
in what someone else wrote.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

The later idea `installing-an-extension` is "Taking an extension back".
No extension works without being installed, so this feature holds importing and installing as
`import-then-install` says them, and leaves taking something back to that later idea. How an
extension is registered and started is still open: `extension-registration`.

## From Uphill

Agent, 30 November 2026. Lessons from Uphill (wevm/uphill) that apply to this entry, for whoever
builds it.

- **Show capability diffs on updates.** When updating an extension or a recipe, render `+` and `-`
  changes for added or removed files, hosts, tools, executables and dependencies instead of asking
  you to re-read the whole manifest from scratch.
  ([source](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/crates/engine/src/scan.rs#L527))
- **Strip control and invisible characters before showing untrusted text.** Remove terminal control
  characters, bidirectional overrides (`U+202A`–`U+202E`, `U+2066`–`U+2069`) and zero-width
  characters (`U+200B`–`U+200F`, `U+2060`–`U+2064`, `U+FEFF`) from paths, names and descriptions
  before printing them in the command line or the app.
  ([source](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/crates/engine/src/pack.rs#L860))

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-rules-precautions-extensions-tla-audit`,
`research/2026-12-02-wave4e-counter-and-recipes-security-audit` and
`research/2026-12-01-plan-and-threat-model-audit`. The reports are on their audit branches, not yet
on `main`. A TLA+ trial of importing, installing, waking and taking back an extension found:

- **Importing switches nothing on**, and a manifest names only tools that read, show or protect:
  nothing else is dispatched. Both are in the plan, and TLC prints a counterexample without them.
- **A tool call comes from a wake that is running.** The engine takes a tool call only from the
  command of a wake still running, by a token it hands that command. A call with no token, or the
  token of a wake that ended, is refused, and the refusal is a fact. Case: on its first wake, a
  guard starts `nohup ./loop &`, which calls `protect: pause` on `main` every minute; each call comes
  over the extension's channel and is taken, while the app shows "wakes on: requests from main".
- **Whether a line is a fact or an opinion is fixed by who writes it.** An extension's opinion was
  stored as a fact in the model when the writer said so; the recorder has the same hole
  (`record-of-a-computer`'s audit notes).
- **Each extension starts with a number of wakes per hour**, since one line from outside can cause
  3^D wakes through D levels, and each wake of an extension that asks a model is billed to your key.
- **The paths shown before a grant** count a model host as "any host" unless the rules refuse tools
  the provider runs on it: an extension that reads computers A and B and asks a model can be told by
  A's text to put B's record into a request with a fetch tool on.
- **An extension's recipe pins every package and its hash**, or is refused at import; otherwise what
  runs is not what you imported.
