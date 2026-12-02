# Checkpoints taken on their own

## The choice

An agent's part, 22 November 2026. Three agents work in main all afternoon. At 15:40 one of them
deletes the database it was migrating. Silo took checkpoints on its own every few minutes and at
each ask, so there is one from 15:38, with the database and the agents' conversations as they were.

The options:

- Build it (recommended). Checkpoints are taken while agents work, kept out of their reach and never
  changed. It costs disk on your Mac for what changes after each checkpoint, which thinning keeps
  down. A checkpoint holds the disk only, so the programs that were running start again after a
  restore.
- Leave it out. Going back relies on Git and on copies you make yourself. It costs everything Git
  does not hold: the database, installed packages, settings, and work not yet committed.

Recommended: build it. Restore, forks from a moment and putting back one run all start from these
checkpoints, and a checkpoint nobody has to remember is the only kind that exists before the
mistake.

## Audit notes (December 2026)

An agent's part, 2 December 2026. A TLA+ trial of the delta design, with power cuts, crashes and a
full volume (`research/2026-12-01-checkpoints-durability-tla-and-audit`), live probes on
polarzero's Mac (`research/2026-12-01-macos-security-and-apfs-live-probes`) and a second attack on
the patched `delta.rs` (`research/2026-12-02-boundary-and-storage-wave5-counter-audit`) found the
rules below. The reports are on their audit branches, not yet on `main`. TLC breaks a checkpoint
with any of the first eight switched off.

1. A copy of a block's old bytes, and its index entry, reach the drive before the guest's write to
   that block. The hook copies up to 16 blocks and their index entries, puts one `F_BARRIERFSYNC`
   on the delta and the index, then lets those writes through. The delta is on the volume of
   `disk.raw`. Without the barrier, a power cut leaves an older checkpoint holding blocks written
   after its moment, with nothing to tell (14 states). Measured on the Mac: one barrier per hook
   call held the guest to 111 to 718 writes a second, and 32 to 78 under a heavy writer beside it;
   one barrier per 16 copies gave 5,700 to 25,000. Not measured yet: that a barrier on the delta
   orders later writes to `disk.raw` on the same volume. A power-cut test on a Mac settles it
   before the design is relied on.
2. A checkpoint counts as taken, and is shown, only after an `F_FULLFSYNC` of `disk.raw` that
   follows its moment. Without it, a power cut takes the guest's last writes before the moment out
   of the checkpoint (7 states). That flush took 4 ms on a quiet Mac and 0.1 to 4 s while another
   program wrote.
3. Moments only move forward. A delta is created with `O_EXCL`, and a request older than the open
   delta, or whose delta exists, never creates or swaps. The engine sends an effect again after a
   restart, and `Open::create` truncates: TLC empties a taken checkpoint's delta in 11 states.
4. The engine records a checkpoint as opening before its delta exists. A moment no helper lived to
   commit is never taken: its delta stays in the chain as a link if it holds copies, and is deleted
   if it is empty. A helper's report counts only from the helper the engine started last.
5. The helper flushes the deltas before it starts the computer.
6. The moment copies the block of the write in flight into the new delta, so a checkpoint is
   exactly the disk at its swap.
7. A copy that fails fails the guest's write and marks nothing copied. Today `delta.rs` marks a
   block copied before its index entry is written.
8. Each index entry carries a CRC32C of its block, and a read skips an entry whose data does not
   match. Today a zero-filled tail of the `.idx` file reads as "block 0 at offset 0", which can
   overwrite the restored disk's partition table.
9. A delta that exists and is not the open one belongs to a checkpoint that failed: it is removed,
   and the request is made again. Today a folder flush that fails with `ENOSPC` leaves both files,
   and the request sent again is answered as a checkpoint that holds nothing.
10. One write in flight per disk. libkrun's virtio-blk has one worker thread per disk today; a disk
    with several queues needs a second hook call after each write (TLC loses a copy in 10 states).
11. The Mac-side readers of the deltas and of the journal are fed bytes the guest wrote, so each is
    bounded and fuzzed (`file-changes-in-the-record`'s audit notes).

Two questions stay open for polarzero:

- What the computer sees when a copy fails after its checkpoint was made, as when an `npm ci` fills
  the last 2 GB of the Mac at 02:00. The guest's write then fails (ext4 aborts its journal and goes
  read-only) or lands and damages every checkpoint that needed the block. The trial proposes space
  set aside for the open checkpoint's copies; when it runs out, the guest's write fails, the engine
  pauses the computer and alerts, and no checkpoint changes.
- libkrun turns a guest flush into `fsync(2)`, which on macOS does not stop the drive from
  reordering writes. After a power cut the live disk can hold a journal commit without the blocks
  it commits, which ext4 cannot repair. The trial proposes `F_BARRIERFSYNC` per guest flush (0.43 ms
  at the median on a quiet Mac), to measure with the power-off test.
