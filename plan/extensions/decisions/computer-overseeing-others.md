# How a dedicated computer oversees other computers

## The choice

An agent's part, 29 November 2026. You run several work computers and want one separate computer
whose agent reads the records of the others, spots problems and pauses a computer when needed,
without being able to grant new access or destroy work.

The options:

- As an extension (recommended). An extension that executes anything already runs in its own
  computer (`extension-ships-a-computer`). Installing it lets you choose which other computers it
  may read or protect (`extension-tools`), enforces the cap that no tool grants or destroys
  (`what-an-extension-never-does`), keeps other computers from reaching it
  (`extension-tools-for-agents`), and lets it show panels and alerts in the app. It costs packaging
  that computer with a manifest rather than toggling a switch on an ordinary computer.
- Opt-in cross-computer `silo` tools in an ordinary computer. You switch on cross-computer access
  on a regular computer and run an agent inside it. It costs a second permission system beside
  extension manifests, and gives that computer no native panels in the app.

Recommended: as an extension. It uses one mechanism for every computer that reads or protects
others, keeps the non-destructive cap in one place, and integrates directly into the app's views.

## polarzero's words, 29 November 2026

polarzero described using one computer with an agent and Silo tools to oversee the other work
computers (like Silo 1 overseeing the other silos), with roughly the same controls as the app
except destructive actions, and suggested either an opt-in tool in that computer or encapsulating
it as an extension backed by a computer with dedicated views in the app.
