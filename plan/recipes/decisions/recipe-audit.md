# The audit of recipes

## The choice

An agent's part, 22 November 2026. A new release of Claude Code comes out on a Monday. Silo's
recipes take it on Thursday, after Silo has read what it changes in the computers they make.

The options:

- Pinned, with a wait of three days (recommended). Every version in Silo's recipes is fixed, and a
  release that is poisoned and pulled within three days never reaches you. A fix for a known
  security hole skips the wait. It costs new versions three days late, and Silo's own reading of
  every update.
- The newest at each make. A computer gets the newest versions on the day it is made. It costs the
  exact rebuild, since two computers made a day apart differ, and a poisoned release reaches you the
  hour it comes out.

Recommended: pinned, with a wait. The poisoned npm releases of 2025, such as those of chalk and
debug, were found and pulled within hours, and three days leaves a margin.

## Notes

The first sentence is polarzero's, 18 November 2026. polarzero added: "A company does the same for
its own." The second sentence comes from the research on Nix of the same day
(`nix-under-recipes`).

## From Uphill

Agent, 30 November 2026. Lessons from Uphill (wevm/uphill) that apply to this entry, for whoever
builds it.

- **Fetch from Git without running repository code.** Fetch into a temporary bare repository with
  `core.hooksPath=/dev/null`, `protocol.allow=never` (allowing only `https` by default),
  `GIT_LFS_SKIP_SMUDGE=1`, `GIT_NO_LAZY_FETCH=1` and `GIT_TERMINAL_PROMPT=0`. Read the tree with
  `git ls-tree`, check every blob size first with `git cat-file --batch-check`, and read bytes only
  after the tree passes (`git cat-file --batch`). No working tree, Git hook, filter, LFS smudge or
  submodule ever runs.
  ([source](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/crates/cli/src/fetch.rs#L457))
- **Close Git supply-chain bypasses on pins and wait windows.** On GitHub, a commit that exists only
  in an attacker's fork can still be fetched by hash through the upstream repository's URL: check
  `git for-each-ref --contains <commit>` over `refs/heads` and `refs/tags` to refuse unreachable
  commits. Refuse a commit dated earlier than its parent so an attacker cannot bypass the three-day
  wait by backdating it. Refuse a ref that names both a branch and a tag, and require updates to
  descend from the previously pinned commit.
  ([reachable](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/crates/cli/src/fetch.rs#L219),
  [age](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/crates/cli/src/packs.rs#L287))
- **Validate the fetched tree before writing anything.** Allow only regular files (`100644` and
  `100755`), refusing symbolic links (`120000`), submodules (`160000`), `..`, `.git` and non-ASCII
  path segments. Refuse two paths that differ only in case, which collide on macOS APFS, and cap
  file count, directory depth, single-file size and total size before unpacking.
  ([source](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/crates/engine/src/pack.rs#L783))

## Audit notes (December 2026)

An agent's part, 2 December 2026, from
`research/2026-12-02-wave4e-counter-and-recipes-security-audit` (on its audit branch, not yet on
`main`). You clone an open-source project whose repository holds a recipe, and an agent asks Silo to
test a change: its pieces and packages are built with nothing shown. Proposed, added: "A recipe Silo
did not ship and has not built before is shown, with what each part runs when it is installed, and
built only with your yes; a change to it is shown as a difference." And: "A security fix skips the
wait only when an advisory from someone other than the publisher names it."
