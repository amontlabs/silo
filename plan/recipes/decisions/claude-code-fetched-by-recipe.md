# Where Claude Code comes from

## The choice

An agent's part, 22 November 2026. Your recipe for main includes Claude Code at version 2.1.0. The
first time Silo builds that recipe on your Mac, it downloads that version from Anthropic and checks
it, and every computer made from the recipe starts with it.

The options:

- Downloaded from Anthropic, pinned by the recipe (recommended). It costs a download from Anthropic
  the first time a recipe is built. The build fails when Anthropic cannot be reached or no longer
  serves that version, and Silo says which download failed and why. Claude Code stays at that
  version until the recipe moves it on.
- Installed by Anthropic's own installer, inside each computer. Each computer gets the latest
  version and updates itself. It costs identical computers: two computers made a day apart run
  different versions, and a version Silo has not checked can break taking a conversation up again in
  a fork.

Recommended: downloaded and pinned. Claude Code's licence reserves all rights, so Silo cannot ship a
copy, and a pinned version is one Silo has checked.

## Notes

A proposal. It rests on a fact: Claude Code's licence reserves all rights (the licence, as read
for the design record of 18 and 19 November 2026).

## Audit notes (December 2026)

An agent's part, 2 December 2026, from
`research/2026-12-02-wave4e-counter-and-recipes-security-audit` (on its audit branch, not yet on
`main`). With recipes built inside a computer made for the build (notes of `nix-under-recipes`),
"When Silo builds the recipe on the Mac" should read "When Silo builds the recipe": a recipe built
on the Mac runs, as you, Nix that an agent in main may have written.
