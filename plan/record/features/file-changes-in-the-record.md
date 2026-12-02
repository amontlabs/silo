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

## Audit notes (December 2026)

An agent's part, 2 December 2026. The journal tap was attacked as root inside a computer on a real
Linux 7.0 kernel (`research/2026-12-01-vm-kernel-wave2-counter-audit`,
`research/2026-12-01-vm-kernel-patches-exploit-audit`), and its Mac-side parsers were fed crafted
bytes and fuzzed (`research/2026-12-01-checkpoints-durability-tla-and-audit`,
`research/2026-12-01-storage-parsers-wave3-hardening`,
`research/2026-12-02-boundary-and-storage-wave5-counter-audit`). The reports are on their audit
branches, not yet on `main`.

**Root can forge the journal.** One transaction written by root through `/dev/vda` at the
journal's head, with the next sequence number and every checksum right, made the tap record
`delete /important.txt` and `create /backdoor.sh`. Neither happened. The kernel's own transaction
with that number was then dropped with no gap. A directory block rewritten in place, outside the
journal, renamed `docs/a.txt` on the disk with no fact at all. Checksums prove nothing about who
wrote a commit, since root can read their seed. Until all three of these are in, the tap's lines
are reports, not facts:

1. The root filesystem on the whole disk, with `CONFIG_BLK_DEV_WRITE_MOUNTED=n`
   (`computers-linux-main-on-a-mac`'s audit notes).
2. A journal block that carries jbd2's magic and a sequence the tap already applied is a gap.
3. A metadata block (inode tables, and the directory and extent-tree blocks of live inodes) written
   outside the journal with bytes no commit gave it is a gap. The superblock, and unused inode
   blocks written as zeros, are left out.

With both checks, each attack gave a gap, and an honest run of 4,281 writes gave none.

**The hook's bytes.** The hook must hand the tap bytes from a bounce buffer, not read the guest's
buffer again after the write (`computers-linux-main-on-a-mac`'s audit notes). Otherwise the tap
reads bytes that never reached the disk.

**Journals without checksums.** `mke2fs` turns on `metadata_csum`, and with it jbd2's checksums, by
default only since e2fsprogs 1.43 (2016), and root can turn them off. On such a journal the
29 November parser read every transaction that logs a block as missing, and the replay stopped
without a gap. The patched parser reads them. Whether their facts say that no checksum was checked,
or such a computer falls back to checkpoint comparisons, is polarzero's.

**Every parser of guest bytes is bounded.** Crafted bytes made the Mac-side `ext4.rs` and
`jbd2.rs` panic, read 4 billion groups, and make 157 million extents from three blocks. A file name
holding a newline forged lines of the export. The shadow of the filesystem cost time quadratic in a
directory's block count at each transaction. A chain of directories any user makes with `mkdir` and
`cd` cost the export memory quadratic in its depth, and named a wrong path past 4,096 levels or
inside a loop. Root made the tap hold one entry per journal block without bound. Each is fixed in
the reports' patches; 1,027,964 and 6,120,000 fuzz iterations then found nothing. The port into
Silo keeps every bound and every fuzz target.

**Paths.** How a fact names a file with no short path is open. The audit proposes: "A fact names a
file's path from the root, up to 4,096 bytes; past that, from the deepest directory whose path
fits, as `<deep INODE>/…`; a file with no path from the root is named by its inode."

**Every range is named.** A fact of blocks no file owns names every range. Today it names at most 16,
and the others reach the matcher as nothing.

## Protocol model

Checked in `receipts-of-work`'s trial (spec `ReceiptLineage`, 2 December 2026): disk facts lag
behind writes, a crash loses those in flight, the comparer gives them back after a `gap`, the disk
source delivers in commit order, and a checkpoint's line goes where its moment is in the disk
stream (facts of writes after the moment wait for the line). 287,021 distinct states, depth 20,
zero dead actions. Planted faults caught: no flush barrier (`EndingAtExact`, 4 states: a
checkpoint's disk holds a write its receipt does not); the barrier for everything in flight, not
at the moment (6 states); a drop with no checkpoint first (`DroppedFullyReceipted`, 5 states).

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `FactsFromWrites` (facts only from writes that reached that disk, each once) | safety | `loop-sim` with the disk source |
| `FactsLand` | liveness | `laws.zig`, with its number: every write's fact lands, or the comparer's, after a gap |
| `EmitFact` in commit order, `Reconcile` after `Restart`'s gap | steps | `loop-sim`: the tap's stream struck at every call, then the comparer |
| `HeldBackW` (a fact after the moment waits for the line) | step | `invariants.zig`: the disk source's number at the moment named by the checkpoint line |
