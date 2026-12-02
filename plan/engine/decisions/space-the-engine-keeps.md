# Space the engine keeps for itself

## The choice

An agent's part, 24 November 2026. Main's disk image, its checkpoints and the engine's own files
are on the same APFS volume. An agent fills main's disk with build output overnight. After a clone,
overwriting a shared block needs new space, so main's writes fail, and then the engine's next write
fails too. The engine stops, and nothing can change until it is back (`when-the-engine-stops`): no
restore and no removing a checkpoint, which is what you need.

The options:

- A reserve only the engine may delete, and checkpoints that stop before the volume is full
  (recommended). It costs a few gigabytes held back on your Mac.
- Rely on `low-disk`, which pauses computers at two levels. It costs the engine's own writes, which
  nothing keeps room for.
- Nothing. It costs a Mac where the first full disk ends every way back.

Recommended: a reserve only the engine may delete. The size of the reserve and the level are to
find out on a Mac.

## Notes

Agent, 24 November 2026. From draft #352 (files 02 and 07, "Main's disk on a full Mac"). Whether an
overwrite on APFS needs new space when no clone shares the block is a Mac test of that draft.

## Where the drafts of 25 November disagreed (integration)

An agent's part, 25 November 2026, written while merging every draft into one branch (`research/2026-11-25-integration-2/`).

#378, section 4: on the Mac's APFS, removing a checkpoint may free nothing while a local Time Machine snapshot exists, and the private size APFS reports then reads 0. The level where Silo pauses computers must not count on space freed by removing checkpoints in the same minute.

## Settled in the consolidation (27 November 2026)

Settled, 27 November 2026, in the consolidation: no change to the answer. The level where checkpoints stop counts only space that is free now, never space a removal would free, which the Mac kit's test 46 measures.

## Measured on this Mac (30 November 2026)

An agent's part, 30 November 2026, from
[`research/2026-11-30-apfs-checkpoints-durability/`](../../../research/2026-11-30-apfs-checkpoints-durability/README.md)
on polarzero's M4 Max:

- **Guest deletions return space to APFS out of the box:** Stock `libkrun` `main` (`imago 0.2.6`)
  already translates `VIRTIO_BLK_T_DISCARD` to `fcntl(F_PUNCHHOLE)` on macOS. `fstrim` reclaimed
  all 4,096 MiB of a deleted file in 1.04 s; online `mount -o discard` returned it within 7 s but
  slowed `npm ci` by +4.1% across 4 rounds, so `nodiscard` + periodic/idle `fstrim` is preferred.
  While an APFS clone holds those blocks, `disk.raw` shrinks but volume free space does not rise
  until the clone is removed (confirming this entry's assumption).
- **Preallocated overwrites need new space whenever cloned:** Overwriting a 256 MiB preallocated
  file moved 0% of blocks unshared, but moved **100% of blocks** (taking 256 MiB of new free space)
  while an APFS clone shared it, confirming the need for the engine's reserve file.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-checkpoints-durability-tla-and-audit`,
`research/2026-12-01-macos-security-and-apfs-live-probes` and
`research/2026-12-01-punchhole-thinning-and-wave3c-counter-tla` (on their audit branches, not yet on
`main`). Measured on APFS: on a full volume, a write to a block a clone shares, and the
`F_FULLFSYNC` that commits a checkpoint, can both fail with `ENOSPC` at the flush after the write
itself returned success. Both count as failures. After a punch frees space on a strictly full
volume, the first write that needed a block failed in every run, so the engine retries an `ENOSPC`
once after it punches. With checkpoints kept as deltas, the open checkpoint also needs space set
aside for the copies of blocks the guest writes after its moment; see the notes of `low-disk`.
