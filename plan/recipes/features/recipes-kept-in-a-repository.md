# Recipes kept in a repository

## The choice

An agent's part, 22 November 2026. Your repository silo-site holds a recipe for macOS computers and
one for Linux computers, and the Linux one names registry.npmjs.org. An agent in main adds paste.rs
to it. When the next test computer is made, Silo shows you the new host and lets it through only
with your yes.

The options:

- Build it (recommended). A repository's computers are described in the repository, change in the
  same commit as the code that needs them, and come with every clone. It costs one more yes each
  time what a recipe names outside the computer changes.
- Leave it out. Recipes are kept only in Silo, apart from any repository. It costs keeping them in
  step with the code by hand, and testing your changes on both systems loses the recipes it makes
  its computers from.

Recommended: build it. Development containers already work this way, and a host or a secret the file
names is never switched on without your yes.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-wave4e-counter-and-recipes-security-audit`
(on its audit branch, not yet on `main`).

- Any agent in `main` can edit the repository's recipe, and an agent's "test my changes" makes Silo
  build it. The build runs inside a computer made for it (`made-from-a-recipe`'s audit notes).
- **A recipe nobody here wrote.** You clone an open-source project whose repository holds a recipe,
  and its packages and steps are built on the first "test my changes" with nothing shown; only its
  rules and secrets wait for your yes. The audit proposes, for `recipe-audit`: "A recipe Silo did
  not ship and has not built before is shown, with what each part runs when it is installed, and
  built only with your yes; a change to it is shown as a difference."
- **The wait before a new release.** A poisoned release calls itself a security fix and skips the
  three-day wait. A security fix skips it only when an advisory from someone other than the
  publisher names it.
