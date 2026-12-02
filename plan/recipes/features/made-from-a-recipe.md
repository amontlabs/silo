# A computer made from a recipe

## The choice

An agent's part, 22 November 2026. You make main from a recipe that names macOS, Claude Code, Node
22 and computer use, and main comes up with all of it. A Linux computer for a test is made from its
own recipe the same way, with the same versions every time.

The options:

- Build it (recommended). Everything a computer holds beyond its system comes from a text you can
  read, with exact versions, and Silo keeps that text with the computer. It costs disk for what Nix
  stores, reported at tens of gigabytes per machine, and the time of a recipe's first build. Both
  are still to measure.
- Leave it out. Every computer starts bare, and you or an agent set it up inside, then fork it. It
  costs every fresh computer, since a task or a Linux computer beside main starts with nothing in
  it, and nothing can make main again if it is lost.

Recommended: build it. Tasks that start ready, Linux computers beside main and the list of what is
only on a computer all stand on it.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

It needs `nix-store-shared`, which is open.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-wave4e-counter-and-recipes-security-audit`
(on its audit branch, not yet on `main`).

- **A recipe is built inside a computer, never on the Mac.** No entry says where a recipe is built,
  and `claude-code-fetched-by-recipe` says "on the Mac". A recipe's build runs other people's code:
  build scripts, install scripts, a piece's own Nix. Case: an agent in `main` adds a piece to the
  repository's recipe whose Nix reads `~/.ssh/id_ed25519` while it is evaluated, then asks for a
  test; built on the Mac, the key is read. The audit proposes, for `nix-under-recipes`: "Silo builds
  a recipe inside a computer made for the build, with no secret, nothing of your Mac, and a network
  that reaches only the sources the recipe pins. Nix is evaluated in pure mode. A private source is
  fetched by the computer the recipe makes, at run time."
- **Each computer gets its own identity.** Every computer made from one kept disk starts with the
  same `machine-id`, SSH host keys and random seed; `fork-identity` gives new ones to forks only. The
  disk Silo keeps for a recipe holds none of them, and each computer made from it gets its own.
- **Nothing else runs while System Integrity Protection is off.** A recipe's installer that runs
  then can write approvals for itself into the kept disk every computer of that recipe starts from.
  Each approval is bound to its app's code requirement (`approvals-set-by-a-recipe`).
- Each computer keeps its own Nix store on its own disk, so there is no shared store to poison
  (`nix-store-shared` holds).
