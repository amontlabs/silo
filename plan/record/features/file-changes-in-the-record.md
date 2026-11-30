# File changes in the record

## The choice

An agent's part, 22 November 2026. After a night of work, main is 9 GB larger. You want to know
which files appeared, changed and went, without relying on what the agents say.

The options:

- Build it (recommended). The files a computer created, changed, renamed or deleted are in the
  record as facts seen from outside at disk-commit or mark grain (reconciled by checkpoints), so an
  agent cannot hide persisted changes and file facts do not wait on checkpoint cadence. It costs
  running the outside disk stream or mark comparer, and a file created and deleted before the disk
  saves it appears only as an unverified report from inside.
- Leave it out. File changes are known only from what programs inside say, which an agent can
  interfere with. It costs Disk, what each run wrote and the files in a receipt.

Recommended: build it. Which files changed is the first thing you ask of a computer you did not
watch.
