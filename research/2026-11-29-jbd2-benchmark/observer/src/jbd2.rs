//! jbd2's log, as the kernel writes it in ext4's journal: its superblock, and one committed
//! transaction read from consecutive journal positions with every checksum checked.

use crate::ext4::{BS, Blk, R, be32};

pub const MAGIC: u32 = 0xC03B_3998;
const INCOMPAT_REVOKE: u32 = 0x1;
const INCOMPAT_64BIT: u32 = 0x2;
const INCOMPAT_ASYNC: u32 = 0x4;
const INCOMPAT_CSUM_V2: u32 = 0x8;
const INCOMPAT_CSUM_V3: u32 = 0x10;
const INCOMPAT_FAST_COMMIT: u32 = 0x20;

/// crc32c as jbd2 and ext4 use it: the bare update, with no inversion before or after.
pub fn raw_crc(crc: u32, data: &[u8]) -> u32 {
    !crc32c::crc32c_append(!crc, data)
}

#[derive(Clone, Debug)]
pub struct JSuper {
    pub maxlen: u32,
    pub first: u32,
    pub sequence: u32,
    pub start: u32,
    pub errno: i32,
    pub is64: bool,
    pub csum_v3: bool,
    pub csum_v2: bool,
    pub seed: u32,
}

impl JSuper {
    pub fn parse(b: &[u8]) -> R<JSuper> {
        if be32(b, 0) != MAGIC || !(3..=4).contains(&be32(b, 4)) {
            crate::refuse!("journal-superblock");
        }
        if be32(b, 0xC) as u64 != BS {
            crate::refuse!("journal-block-size");
        }
        let incompat = if be32(b, 4) == 4 { be32(b, 0x28) } else { 0 };
        if incompat & !(INCOMPAT_REVOKE | INCOMPAT_64BIT | INCOMPAT_CSUM_V2 | INCOMPAT_CSUM_V3) != 0 {
            if incompat & INCOMPAT_ASYNC != 0 {
                crate::refuse!("journal-async-commit");
            }
            if incompat & INCOMPAT_FAST_COMMIT != 0 {
                crate::refuse!("journal-fast-commit");
            }
            crate::refuse!("journal-incompat {incompat:#x}");
        }
        let s = JSuper {
            maxlen: be32(b, 0x10),
            first: be32(b, 0x14),
            sequence: be32(b, 0x18),
            start: be32(b, 0x1C),
            errno: be32(b, 0x20) as i32,
            is64: incompat & INCOMPAT_64BIT != 0,
            csum_v3: incompat & INCOMPAT_CSUM_V3 != 0,
            csum_v2: incompat & INCOMPAT_CSUM_V2 != 0,
            seed: raw_crc(0xFFFF_FFFF, &b[0x30..0x40]),
        };
        if s.first == 0 || s.first >= s.maxlen {
            crate::refuse!("journal-superblock-bounds");
        }
        Ok(s)
    }

    fn csum(&self) -> bool {
        self.csum_v2 || self.csum_v3
    }

    pub fn next(&self, pos: u32) -> u32 {
        if pos + 1 >= self.maxlen { self.first } else { pos + 1 }
    }

    fn tag_bytes(&self) -> usize {
        if self.csum_v3 {
            16
        } else {
            8 + if self.csum_v2 { 2 } else { 0 } + if self.is64 { 4 } else { 0 }
        }
    }

    fn tail_ok(&self, b: &[u8]) -> bool {
        if !self.csum() {
            return true;
        }
        let n = b.len();
        let c = raw_crc(raw_crc(self.seed, &b[..n - 4]), &[0; 4]);
        c == be32(b, n - 4)
    }

    fn commit_ok(&self, b: &[u8]) -> bool {
        if !self.csum() {
            return true;
        }
        let c = raw_crc(raw_crc(raw_crc(self.seed, &b[..16]), &[0; 4]), &b[20..]);
        c == be32(b, 16)
    }

    fn data_ok(&self, seq: u32, data: &[u8], want: u32) -> bool {
        if !self.csum() {
            return true;
        }
        let c = raw_crc(raw_crc(self.seed, &seq.to_be_bytes()), data);
        if self.csum_v3 { c == want } else { c & 0xFFFF == want }
    }
}

/// One committed transaction: the filesystem blocks it writes, the blocks it revokes, where it
/// lies in the journal, and the guest's clock when it committed.
#[derive(Debug)]
pub struct Txn {
    pub seq: u32,
    pub start: u32,
    pub end: u32,
    pub blocks: Vec<(u64, Blk)>,
    pub revoked: Vec<u64>,
    pub positions: Vec<u32>,
    pub commit_sec: u64,
    pub commit_nsec: u32,
    pub checksums: u32,
}

pub enum Parse {
    /// The transaction, committed and every checksum good.
    Done(Txn),
    /// A block it needs is not there (not written yet, or not given): try again later.
    Missing(u32),
    /// The first block is not one of this transaction.
    NotHere,
    /// A checksum or a rule failed: the log cannot be followed past this point.
    Bad(String),
}

/// Reads transaction `seq` from journal position `start`, through `get`.
pub fn parse_txn(j: &JSuper, get: &mut dyn FnMut(u32) -> Option<Blk>, start: u32, seq: u32) -> Parse {
    let mut t = Txn {
        seq,
        start,
        end: start,
        blocks: vec![],
        revoked: vec![],
        positions: vec![],
        commit_sec: 0,
        commit_nsec: 0,
        checksums: 0,
    };
    let mut pos = start;
    let tag_bytes = j.tag_bytes();
    let tail = if j.csum() { 4 } else { 0 };
    let mut budget = j.maxlen;
    loop {
        if budget == 0 {
            return Parse::Bad("journal-loop".into());
        }
        budget -= 1;
        let Some(b) = get(pos) else { return Parse::Missing(pos) };
        if be32(&b, 0) != MAGIC || be32(&b, 8) != seq {
            return if pos == start { Parse::NotHere } else { Parse::Missing(pos) };
        }
        t.positions.push(pos);
        match be32(&b, 4) {
            1 => {
                t.checksums += 1;
                if !j.tail_ok(&b) {
                    return Parse::Bad(format!("journal-descriptor-checksum {seq}"));
                }
                let mut o = 12usize;
                while o + tag_bytes <= BS as usize - tail {
                    let (mut blk, flags, want);
                    if j.csum_v3 {
                        blk = be32(&b, o) as u64;
                        flags = be32(&b, o + 4);
                        if j.is64 {
                            blk |= (be32(&b, o + 8) as u64) << 32;
                        }
                        want = be32(&b, o + 12);
                    } else {
                        blk = be32(&b, o) as u64;
                        let mut k = o + 4;
                        if j.csum_v2 {
                            want = u16::from_be_bytes([b[k], b[k + 1]]) as u32;
                            k += 2;
                        } else {
                            want = 0;
                        }
                        flags = u16::from_be_bytes([b[k], b[k + 1]]) as u32;
                        if j.is64 {
                            blk |= (be32(&b, k + 2) as u64) << 32;
                        }
                    }
                    o += tag_bytes;
                    if flags & 2 == 0 {
                        o += 16;
                    }
                    pos = j.next(pos);
                    budget = budget.saturating_sub(1);
                    let Some(d) = get(pos) else { return Parse::Missing(pos) };
                    t.positions.push(pos);
                    t.checksums += 1;
                    if !j.data_ok(seq, &d, want) {
                        return Parse::Bad(format!("journal-block-checksum {seq} {blk}"));
                    }
                    let data: Blk = if flags & 1 != 0 {
                        let mut v = d.to_vec();
                        v[0..4].copy_from_slice(&MAGIC.to_be_bytes());
                        v.into()
                    } else {
                        d
                    };
                    t.blocks.push((blk, data));
                    if flags & 8 != 0 {
                        break;
                    }
                }
            }
            2 => {
                t.checksums += 1;
                if !j.commit_ok(&b) {
                    return Parse::Bad(format!("journal-commit-checksum {seq}"));
                }
                t.commit_sec = u64::from_be_bytes(b[0x30..0x38].try_into().unwrap());
                t.commit_nsec = be32(&b, 0x38);
                t.end = j.next(pos);
                return Parse::Done(t);
            }
            5 => {
                t.checksums += 1;
                if !j.tail_ok(&b) {
                    return Parse::Bad(format!("journal-revoke-checksum {seq}"));
                }
                let count = be32(&b, 12) as usize;
                let w = if j.is64 { 8 } else { 4 };
                if count < 16 || count > BS as usize - tail {
                    return Parse::Bad("journal-revoke-count".into());
                }
                let mut o = 16;
                while o + w <= count {
                    let mut v = 0u64;
                    for k in 0..w {
                        v = v << 8 | b[o + k] as u64;
                    }
                    t.revoked.push(v);
                    o += w;
                }
            }
            k => return Parse::Bad(format!("journal-block-type {k}")),
        }
        pos = j.next(pos);
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn crc_matches_the_usual_crc32c() {
        assert_eq!(!super::raw_crc(!0, b"123456789"), 0xE306_9283);
    }
}
