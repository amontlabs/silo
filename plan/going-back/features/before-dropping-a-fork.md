# What a drop would lose

## The choice

An agent's part, 22 November 2026. You drop the fork where an agent tried Node 24. Silo shows two
things only in it: a commit on the branch `node-24` that was never pushed, and `notes.md`, which the
agent wrote in your home folder. You push the commit, copy `notes.md` to main, and drop the fork.

The options:

- Build it (recommended). Before each drop you see what only the fork holds and save what you want,
  through Git or by copying files. When the list is empty, Silo says the drop loses nothing, as its
  opinion. It costs one more screen before a drop, and an empty list is an opinion, not a promise.
- Leave it out. A drop sends the fork to the bin without a look. It costs what was only in it, once
  its time in the bin ends.

Recommended: build it. A drop is one click, and the one file nobody remembered is the usual loss.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-books-balance-receipts-tla-audit` (on
its audit branch, not yet on `main`). A dropped computer's last stretch, the lines after its last
checkpoint, is in no receipt: `before_drop` is in the API and nothing takes it. With `books-balance`
kept by `receipts-of-work`, either the drop takes a checkpoint first, as a restore does, or the list
of receipts offers one that ends at the drop. Proposed: the checkpoint first, so one rule covers
both destructive operations.
