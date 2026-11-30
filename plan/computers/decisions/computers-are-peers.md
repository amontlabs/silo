# All computers are peers

## The choice

An agent's part, 30 November 2026. You use Silo on your Mac. You might keep one long-lived
computer for daily work, or spin up separate computers for different clients, experiments or
recipes, and fork any of them from a checkpoint whenever you want to branch off.

The options:

- All computers are peers (recommended). Silo has no privileged `main` role. You create a computer
  from a base image or recipe whenever you want and name it whatever you like (including "main",
  if you want). Forking any computer from a checkpoint creates another computer that stays linked
  to its source checkpoint so you can compare them, keep work from it, replace the source, or drop
  either later. It costs updating earlier decisions and core code that treated `main` as a
  singleton role.
- Keep one privileged `main` computer, as `main-and-its-agents`, `several-agents-in-main` and
  `main-repositories` settled. It costs special-case rules (`cannot_drop_main`, `one-main-or-several`,
  `fork-becomes-main`) for a distinction that does not match how people actually create and fork
  computers.

Recommended: all computers are peers.

## polarzero's words, 30 November 2026

polarzero said to drop the `main` framing: many people may still run one primary computer and name
it "main", but making `main` a special product concept creates unjustified exceptions and blurry
framing. People create a computer from a recipe anytime, fork any computer into another computer
that keeps its tie to the source computer, and decide what to do with it later. polarzero also
noted that specifying "several agents work in it at once" or "several repositories" is unnecessary
because it is simply a computer.

## What follows once taken

Taking this entry replaces `main-and-its-agents`, `several-agents-in-main` and `main-repositories`,
and removes the word `main` from `plan/words.json`.

Follow-up cleanups once taken:

- `engine/src/core/` (`core.zig`, `moves.zig`, `invariants.zig`): remove the `.role = .main` /
  `.fork` split and `MainNotUnique` / `cannot_drop_main` checks in favor of every computer having
  an optional `parent_checkpoint`.
- `plan/PRODUCT.md`, `plan/computers/README.md`, and the later/after-MVP entries written around a
  singleton `main` (`the-shape`, `one-main-or-several`, `how-a-fork-ends`, `old-main-kept-aside`,
  `fork-becomes-main`, `computers-main-on-a-mac`, `mvp-scope`): simplify their wording or replace
  them when those parts are next touched.
