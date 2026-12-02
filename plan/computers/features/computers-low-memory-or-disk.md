# When memory or disk runs low

## The choice

An agent's part, 22 November 2026. Your Mac runs short of memory while a fork builds, and later
short of disk while main writes a large file.

The options:

- Build it (recommended). For memory, the computer that holds the most pauses first, main last, and
  you are alerted. For disk, you are alerted early, and every computer pauses before the disk is
  full. Silo removes nothing by itself, and you resume. It costs the agents' time while they are
  paused.
- Leave it out. It costs your Mac: it slows down for everything, and a computer can fill the disk in
  the middle of a write.

Recommended: build it. The meters are facts Silo reads from outside, so it can act on them exactly.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-macos-security-and-apfs-live-probes`,
`research/2026-12-01-punchhole-thinning-and-wave3c-counter-tla`,
`research/2026-12-01-checkpoints-durability-tla-and-audit` and
`research/2026-12-01-plan-and-threat-model-audit`. The reports are on their audit branches, not yet
on `main`.

- On a full APFS volume, a write to a block that a fork's disk, a checkpoint or a local snapshot
  still shares is accepted by `pwrite` and fails with `ENOSPC` at the flush, while reads show the
  new bytes. A computer that writes then learns of the failure at its next flush, which ext4 treats
  as an I/O error of its journal. "Writes in a computer fail as on a full disk" holds only if the
  helper checks each flush and pauses the computer on the first failure.
- The `F_FULLFSYNC` that commits a checkpoint can fail with `ENOSPC` too, and counts as a failed
  checkpoint.
- Removing checkpoints under a local snapshot frees nothing until macOS deletes the snapshot
  (the audit notes of `thinning-old-checkpoints`).
- One computer can fill the volume and make the low-disk rule pause every computer. The threat
  model proposes that low disk pauses the computer that grows first. polarzero's to rule.
