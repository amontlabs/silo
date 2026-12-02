# Old checkpoints thinned

## The choice

An agent's part, 22 November 2026. Main has run for three weeks with checkpoints at each turn.
Without thinning, every one of them is still there, each holding what changed after it.

The options:

- Build it (recommended). Old checkpoints are removed by a rule on their age and on the disk they
  take, which you can change, and removing one frees the space only it held. An opinion never
  decides which checkpoint goes. It costs moments further back: from last week, one per day stays.
- Leave it out. Checkpoints stay until you remove them. It costs disk on your Mac, until it is full
  and no new checkpoint can be taken.

Recommended: build it. Checkpoints that nobody has to take need an end that nobody has to manage.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-punchhole-thinning-and-wave3c-counter-tla`,
`research/2026-12-02-boundary-and-storage-wave5-counter-audit`,
`research/2026-12-01-storage-parsers-wave3-hardening`,
`research/2026-12-01-checkpoints-durability-tla-and-audit`,
`research/2026-12-01-macos-security-and-apfs-live-probes` and
`research/2026-12-01-plan-and-threat-model-audit`. The reports are on their audit branches, not yet
on `main`.

**Remove a checkpoint by punching holes, not by merging deltas.** A merge writes a merged file of two
deltas and renames it in, so it needs free space up to both deltas' size. It fails with `ENOSPC`
exactly when the disk is full and you are asked to remove checkpoints. Punching the blocks no kept
checkpoint reads (`F_PUNCHHOLE`) writes no data and works with no space left. A TLA+ trial checked
it with power cuts, readers and a full volume, and found no error with these six rules; TLC breaks
a kept checkpoint with any one of them off:

1. The entry of a dropped delta for a block is punched only if a delta from the nearest kept
   checkpoint before it, up to it, also lists that block. "Some older delta also holds it" is
   unsafe: a kept checkpoint then reads zeroes (9 states), and in code the patched restore refuses
   it as damaged.
2. The catalog records the checkpoint as dropped, on the drive, before the first punch.
3. The index never changes. A read uses, for each block, the oldest entry at or after its
   checkpoint, and checks only that entry's CRC. The patched `delta.rs` already does this.
4. A checkpoint with a reader (a restore, a fork) counts as kept for the sweep, so a drop is
   recorded at once, and the next sweep after the reader ends frees what it read. Today a fork's
   read of a dropped checkpoint is refused as damaged.
5. After each drop, and after a restart, one pass from the catalog alone punches every unread entry
   of every dropped delta, not only the one just dropped.
6. Every delta older than the oldest kept checkpoint is unlinked.

**APFS adds three rules.** A delta's data sits at 4 KiB-aligned offsets in whole 4 KiB blocks, since
`F_PUNCHHOLE` refuses anything else with `EINVAL`. A delta that may be punched is not compressed.
Every flush result is checked, since an overwrite of a block a clone shares is accepted by `pwrite`
and fails only at the flush. Measured on the Mac besides: runs of adjacent dead blocks are punched
as one range (32 MiB took 0.8 to 6.2 ms as one call, and 0.5 to 21 s as 8,192 calls of 4 KiB), and
the first write after a punch on a strictly full volume failed in every run, so an `ENOSPC` after
punching is tried once more.

**What a punch frees.** Nothing, for blocks a fork, a restore's clone or a Time Machine local
snapshot still shares. Disk counts a dropped checkpoint's blocks as freed only when nothing else
holds them. On a full volume under a local snapshot, even the catalog's record of a drop fails at
its flush until macOS deletes the snapshot; the audit proposes that Disk then says removing
checkpoints waits for that. A checkpoint removed from the middle frees only the blocks rewritten in
more than one of its hours, which the simulations of reach should count.

**For polarzero.** An agent that works quietly for a week, plants a backdoor, then rewrites 200 GB
makes thinning by disk limit remove the oldest checkpoints first: the clean ones. The threat model
proposes that thinning under pressure pauses the computer that grows and asks you.
