//! Stands for the two items of libkrun (with the patches of 2026-11-29-jbd2-benchmark/libkrun)
//! that the observer's hook uses, so the tap builds and runs without a computer. Built as the
//! `src/lib.rs` of a crate named `krun`.

/// What a change to the disk is: 0 write, 1 write-zeroes, 2 discard (the C hook's `kind`).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u8)]
pub enum BlockChangeKind {
    Write = 0,
    WriteZeroes = 1,
    Discard = 2,
}

/// libkrun calls `before_write` on its block worker thread before each change, with a range
/// already checked to lie inside the disk; for a write it answered `true` to, `written` after the
/// bytes landed and before the guest is told.
pub trait BlockWriteHook: Send + Sync {
    fn before_write(&self, kind: BlockChangeKind, offset: u64, len: u64) -> std::io::Result<bool>;
    fn written(&self, _offset: u64, _data: &[u8]) {}
}
