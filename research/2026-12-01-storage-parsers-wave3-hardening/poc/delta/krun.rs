//! The two items of libkrun (patch 0003) that delta.rs uses, so delta.rs builds without libkrun.
use std::io;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BlockChangeKind {
    Write = 0,
    WriteZeroes = 1,
    Discard = 2,
}

pub trait BlockWriteHook: Send + Sync {
    fn before_write(&self, kind: BlockChangeKind, offset: u64, len: u64) -> io::Result<bool>;
    fn written(&self, _offset: u64, _data: &[u8]) {}
}
