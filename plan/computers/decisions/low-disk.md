# What Silo does when disk runs low

## The choice

An agent's part, 22 November 2026. Your Mac has 18 GB free. Main takes 120 GB, its checkpoints 60
GB, and two forks in the bin 30 GB. An agent starts a build that writes 20 GB.

The options:

- Alert, then pause, and remove nothing (recommended). Under 20 GB free you get an alert that opens
  Disk on what takes the space. Under 5 GB every computer pauses, so the build stops before your
  disk is full. You empty the bin or remove checkpoints, then resume. It costs the agents' time
  until you act.
- Remove what Silo kept on its own first, as macOS does with Time Machine's local snapshots. The
  oldest checkpoints taken on their own, and the bin, go before anything pauses. It costs a way back
  you may have wanted, removed without a word from you.
- Alert only. It costs a full disk: the build fails in the middle of a write, and your Mac itself
  stops working well.

Recommended: alert, then pause. Checkpoints and the bin are your way back, and a disk is quick to
free once you see what fills it. How early it alerts is a setting with three presets.

## Notes

How early is part of the question.

polarzero's other first thoughts, rough: for disk, what many apps already do; how early is a
setting with a few presets.

To settle with the product and its design.

## What removing a checkpoint frees

Agent, 25 November 2026, from `research/2026-11-25-techniques-from-two-tools/`. On a Mac with a
local Time Machine snapshot, deleted data stays on the disk for up to a day, or until macOS needs
the space. Removing a checkpoint may then free nothing at once, and the private size APFS reports
for a clone reads 0. An open-source tool that keeps APFS clones counts what they hold by clone ids
and blocks instead. So the second level must not count on space freed by removing checkpoints in
the same minute, and Disk should say when a local snapshot holds freed space
(`tmutil listlocalsnapshots /`).

## Checkpoints under their limit (25 November 2026)

An agent's part, 25 November 2026, from `research/2026-11-25-checkpoint-retention/`. The answer of
`thinning-checkpoints` as #376 writes it sets a limit on checkpoints as a share of the free space.
When the Mac fills with other files, that limit shrinks and thinning removes the oldest
checkpoints: in the simulation, a 40 GiB download on a 512 GB Mac removed one day of checkpoints.
This entry recommends against Silo removing what it kept on its own when the disk runs low, so the
two entries need one reading. Recommended: thinning by its limit is a rule on facts that runs long
before this entry's first level and keeps agents working; this entry covers what thinning may not
free, which is the live disks, the bin, and the checkpoints the limit never removes (the save before
a restore, one an open alert points to, one not yet compared, and those taken by hand). In 30
simulated nights with that limit, free space never fell under 50 GiB, so neither level of this
entry was reached; without a limit, the free space ran out within days at 2 GiB written an hour.

## Silo's part of the disk (26 November 2026)

An agent's part, 26 November 2026, from `research/2026-11-25-disk-budget/`: a simulation on Linux of 30 nights on a 512 GB
and a 1 TB Mac, with checkpoints, the record, recordings, the bin and a reserve file on the same
volume. Loads are inputs, not measurements.

- **One part for everything Silo keeps.** Checkpoints, the record, the bin and a reserve count
  under one limit, half of what is free to them with 50 GiB kept free, shown as one number in
  Disk. Over it, automatic checkpoints older than 24 hours go first, then the oldest computer in
  the bin. The record's content goes only by its own limit. This entry's levels apply to what is
  left.
- **A challenge to "Silo removes nothing by itself", on the heavy case.** On a 512 GB Mac with 8
  agents writing 5 GiB an hour and four forks a day, the last 24 hours of checkpoints and 7 days
  of the bin alone pass the free space. With nothing removed past old checkpoints, every computer
  was paused for 238 hours in 30 nights, 168 of them with agents at work, and the disk was full for
  9. With the oldest dropped computer removed after old checkpoints, with a fact and an alert:
  no pause, free space never under 9 GiB. Proposed in place of the second option: remove old
  automatic checkpoints, then the oldest of the bin, then pause.
- **One reserve.** #365's reserve file and `record-full-after-bulk`'s room kept aside can be one
  file of 4 GiB: when the volume fills from any app, Silo deletes it, pauses, and records the gap
  and the alert into the space it freed. Free space under the pause level can be taken by another
  app; only the reserve is space Silo knows is there.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-macos-security-and-apfs-live-probes`,
`research/2026-12-01-punchhole-thinning-and-wave3c-counter-tla` and
`research/2026-12-01-checkpoints-durability-tla-and-audit` (on their audit branches, not yet on
`main`). Three cases measured on APFS that "writes in a computer fail as on a full disk" leaves out:

- A fork's disk is a clone. On a full volume, its write to a block it still shares with its parent
  returns success, and the error comes at the flush, which ext4 takes as an I/O error of its
  journal. The helper flushes before it answers a guest's write on a fork, or it reports the guest's
  next flush as failed and pauses the computer.
- With a local Time Machine snapshot, recording that a checkpoint is removed is itself such an
  overwrite, so on a full disk the removal the alert asks for cannot be recorded until macOS deletes
  the snapshot. Proposed: "On a full disk with a local snapshot, removing checkpoints waits until
  macOS deletes the snapshot, and Disk says so."
- With checkpoints kept as deltas, the copy that fails is a later one, after the checkpoint is made.
  Proposed: "The open checkpoint holds space set aside for its copies. When that runs out, the
  guest's write fails, the engine pauses the computer and alerts, and no checkpoint changes." How
  much to set aside is the question of `space-the-engine-keeps`.

The threat audit adds a case for polarzero: one computer fills the volume and the second level
pauses every computer. Proposed there: low disk pauses first the computer that grows.
