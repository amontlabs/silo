//! Helpers shared by the reproducers and the fuzzer: real ext4 images made by mkfs.ext4 1.47.2
//! (seeds/), a GPT around them as Ubuntu's cloud image has, an overlay of byte patches over an
//! image so a mutation costs no copy, and crafted superblocks, extent trees and journal blocks.
#![allow(dead_code)]

use std::collections::BTreeMap;
use std::sync::Arc;

use observer_probe::ext4::{BS, Blk, R, Refused};

pub const LABEL: &str = "cloudimg-rootfs";
pub const PART_LBA: u64 = 2048;

pub fn seed(name: &str) -> Vec<u8> {
    let dir = std::env::var("SEEDS").expect("SEEDS: the folder build.py wrote the seed images to");
    std::fs::read(format!("{dir}/{name}")).unwrap_or_else(|e| panic!("seed {name}: {e}"))
}

/// A disk with a GPT whose one partition, named LABEL, holds `fs` at 1 MiB.
pub fn gpt_wrap(fs: &[u8]) -> Vec<u8> {
    let mut d = vec![0u8; (PART_LBA * 512) as usize + fs.len()];
    d[512..520].copy_from_slice(b"EFI PART");
    d[512 + 72..512 + 80].copy_from_slice(&2u64.to_le_bytes());
    d[512 + 80..512 + 84].copy_from_slice(&128u32.to_le_bytes());
    d[512 + 84..512 + 88].copy_from_slice(&128u32.to_le_bytes());
    let e = 1024;
    d[e + 32..e + 40].copy_from_slice(&PART_LBA.to_le_bytes());
    d[e + 40..e + 48].copy_from_slice(&(PART_LBA + fs.len() as u64 / 512 - 1).to_le_bytes());
    for (k, c) in LABEL.encode_utf16().enumerate() {
        d[e + 56 + 2 * k..e + 58 + 2 * k].copy_from_slice(&c.to_le_bytes());
    }
    d[(PART_LBA * 512) as usize..].copy_from_slice(fs);
    d
}

/// An image with byte patches laid over it; reads past its end are zeroes, as the observer's.
pub struct Overlay<'a> {
    pub base: &'a [u8],
    pub patches: BTreeMap<u64, Vec<u8>>,
}

impl<'a> Overlay<'a> {
    pub fn new(base: &'a [u8]) -> Overlay<'a> {
        Overlay { base, patches: BTreeMap::new() }
    }
    pub fn put(&mut self, off: u64, bytes: &[u8]) {
        self.patches.insert(off, bytes.to_vec());
    }
    pub fn read(&self, off: u64, len: usize) -> Vec<u8> {
        let mut v = vec![0u8; len];
        let end = off.saturating_add(len as u64);
        if off < self.base.len() as u64 {
            let e = (end.min(self.base.len() as u64)) as usize;
            v[..e - off as usize].copy_from_slice(&self.base[off as usize..e]);
        }
        for (&po, pb) in &self.patches {
            let pe = po + pb.len() as u64;
            if pe <= off || po >= end {
                continue;
            }
            let s = po.max(off);
            let t = pe.min(end);
            v[(s - off) as usize..(t - off) as usize].copy_from_slice(&pb[(s - po) as usize..(t - po) as usize]);
        }
        v
    }
}

pub fn put16(b: &mut [u8], o: usize, v: u16) {
    b[o..o + 2].copy_from_slice(&v.to_le_bytes());
}
pub fn put32(b: &mut [u8], o: usize, v: u32) {
    b[o..o + 4].copy_from_slice(&v.to_le_bytes());
}
pub fn put64(b: &mut [u8], o: usize, v: u64) {
    b[o..o + 8].copy_from_slice(&v.to_le_bytes());
}
pub fn bput32(b: &mut [u8], o: usize, v: u32) {
    b[o..o + 4].copy_from_slice(&v.to_be_bytes());
}

/// A 64-bit ext4 superblock (the 1024 bytes at byte 1024) with `ngroups` groups of `bpg` blocks.
pub fn superblock(ngroups: u64, bpg: u32, ipg: u32) -> Vec<u8> {
    let mut sb = vec![0u8; 1024];
    let blocks = ngroups * bpg as u64;
    put32(&mut sb, 0, (ipg as u64 * ngroups) as u32);
    put32(&mut sb, 4, blocks as u32);
    put32(&mut sb, 0x150, (blocks >> 32) as u32);
    put32(&mut sb, 20, 0); // first_data_block
    put32(&mut sb, 24, 2); // 4 KiB blocks
    put32(&mut sb, 32, bpg);
    put32(&mut sb, 40, ipg);
    put16(&mut sb, 56, 0xEF53);
    put32(&mut sb, 76, 1); // dynamic revision
    put16(&mut sb, 88, 256);
    put32(&mut sb, 0x60, 0x80 | 0x2); // 64bit, filetype
    put16(&mut sb, 0xFE, 64);
    put32(&mut sb, 0xE0, 8); // journal inode
    sb
}

/// A block reader over a small map of blocks; any other block is zeroes. Counts calls and
/// refuses past `cap`, so a parser that never stops is seen, not waited for.
pub struct Blocks {
    pub map: BTreeMap<u64, Blk>,
    pub calls: u64,
    pub cap: u64,
}

impl Blocks {
    pub fn new(cap: u64) -> Blocks {
        Blocks { map: BTreeMap::new(), calls: 0, cap }
    }
    pub fn get(&mut self, b: u64) -> R<Blk> {
        self.calls += 1;
        if self.calls > self.cap {
            return Err(Refused("probe-stop".into()));
        }
        Ok(self.map.get(&b).cloned().unwrap_or_else(|| Arc::from(vec![0u8; BS as usize])))
    }
}

pub fn blk(v: Vec<u8>) -> Blk {
    Arc::from(v)
}

/// An extent-tree node: header (magic, entries, max, depth) then index or leaf entries.
pub fn node(len: usize, depth: u16, entries: &[(u32, u64, u16)]) -> Vec<u8> {
    let mut b = vec![0u8; len];
    put16(&mut b, 0, 0xF30A);
    put16(&mut b, 2, entries.len() as u16);
    put16(&mut b, 4, ((len - 12) / 12) as u16);
    put16(&mut b, 6, depth);
    for (i, (lblk, p, l)) in entries.iter().enumerate() {
        let o = 12 + 12 * i;
        put32(&mut b, o, *lblk);
        if depth == 0 {
            put16(&mut b, o + 4, *l);
            put16(&mut b, o + 6, (*p >> 32) as u16);
            put32(&mut b, o + 8, *p as u32);
        } else {
            put32(&mut b, o + 4, *p as u32);
            put16(&mut b, o + 8, (*p >> 32) as u16);
        }
    }
    b
}

/// An inode record (256 bytes) of `mode` with EXTENTS_FL and `iblock` as its i_block.
pub fn inode_rec(mode: u16, iblock: &[u8]) -> Vec<u8> {
    let mut r = vec![0u8; 256];
    put16(&mut r, 0, mode);
    put16(&mut r, 26, 1);
    put32(&mut r, 32, 0x80000);
    r[40..40 + iblock.len()].copy_from_slice(iblock);
    put16(&mut r, 128, 32);
    r
}

/// A jbd2 v2 superblock: block size 4096, `maxlen` blocks, the log at `first`, `start`, `seq`.
pub fn jsuper(maxlen: u32, first: u32, start: u32, seq: u32, incompat: u32) -> Vec<u8> {
    let mut b = vec![0u8; BS as usize];
    bput32(&mut b, 0, 0xC03B_3998);
    bput32(&mut b, 4, 4);
    bput32(&mut b, 0xC, 4096);
    bput32(&mut b, 0x10, maxlen);
    bput32(&mut b, 0x14, first);
    bput32(&mut b, 0x18, seq);
    bput32(&mut b, 0x1C, start);
    bput32(&mut b, 0x28, incompat);
    b
}

/// A journal block header: magic, type, sequence.
pub fn jblock(kind: u32, seq: u32) -> Vec<u8> {
    let mut b = vec![0u8; BS as usize];
    bput32(&mut b, 0, 0xC03B_3998);
    bput32(&mut b, 4, kind);
    bput32(&mut b, 8, seq);
    b
}

/// The byte offset of filesystem block `b` of a seed inside its GPT disk.
pub fn fs_off(b: u64) -> u64 {
    PART_LBA * 512 + b * BS
}

/// Byte offset inside the GPT disk of an inode's record, from the seed's own geometry.
pub fn inode_off(disk: &[u8], ino: u32) -> u64 {
    let sb = &disk[fs_off(0) as usize + 1024..fs_off(0) as usize + 2048];
    let ipg = u32::from_le_bytes(sb[40..44].try_into().unwrap());
    let isize = u16::from_le_bytes(sb[88..90].try_into().unwrap()) as u64;
    let g = (ino - 1) / ipg;
    let i = ((ino - 1) % ipg) as u64;
    let gd = fs_off(1) as usize + g as usize * 64;
    let itable = u32::from_le_bytes(disk[gd + 8..gd + 12].try_into().unwrap()) as u64
        | (u32::from_le_bytes(disk[gd + 0x28..gd + 0x2C].try_into().unwrap()) as u64) << 32;
    fs_off(itable) + i * isize
}

/// The filesystem block where a seed's journal starts (the journal inode's first extent).
pub fn journal_block(disk: &[u8]) -> u64 {
    let o = inode_off(disk, 8) as usize + 40;
    let ib = &disk[o..o + 60];
    assert_eq!(u16::from_le_bytes([ib[6], ib[7]]), 0, "seed journal tree has depth 0");
    let e = 12;
    (u32::from_le_bytes(ib[e + 8..e + 12].try_into().unwrap()) as u64) | (u16::from_le_bytes([ib[e + 6], ib[e + 7]]) as u64) << 32
}
