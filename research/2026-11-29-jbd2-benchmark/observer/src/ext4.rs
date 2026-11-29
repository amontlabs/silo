//! The parts of ext4 the observers read: the GPT partition, the geometry, inodes, extent trees
//! and directory blocks. Every rule the parser depends on is checked; a break is a `Refused`,
//! which the observers turn into a gap.

use std::sync::Arc;

pub const BS: u64 = 4096;
pub type Blk = Arc<[u8]>;

pub fn le16(b: &[u8], o: usize) -> u16 {
    u16::from_le_bytes([b[o], b[o + 1]])
}
pub fn le32(b: &[u8], o: usize) -> u32 {
    u32::from_le_bytes(b[o..o + 4].try_into().unwrap())
}
pub fn le64(b: &[u8], o: usize) -> u64 {
    u64::from_le_bytes(b[o..o + 8].try_into().unwrap())
}
pub fn be32(b: &[u8], o: usize) -> u32 {
    u32::from_be_bytes(b[o..o + 4].try_into().unwrap())
}

#[derive(Debug, Clone)]
pub struct Refused(pub String);
pub type R<T> = Result<T, Refused>;

#[macro_export]
macro_rules! refuse {
    ($($t:tt)*) => { return Err($crate::ext4::Refused(format!($($t)*))) };
}

/// The byte offset and size of the GPT partition named `label`.
pub fn gpt_partition(read: &dyn Fn(u64, usize) -> Vec<u8>, label: &str) -> R<(u64, u64)> {
    let hdr = read(512, 92);
    if &hdr[0..8] != b"EFI PART" {
        refuse!("no-gpt");
    }
    let entries_lba = le64(&hdr, 72);
    let n = le32(&hdr, 80) as usize;
    let esz = le32(&hdr, 84) as usize;
    if !(128..=4096).contains(&esz) || n > 1024 {
        refuse!("gpt-entries");
    }
    let tbl = read(entries_lba * 512, n * esz);
    for i in 0..n {
        let e = &tbl[i * esz..(i + 1) * esz];
        let first = le64(e, 32);
        let last = le64(e, 40);
        let name: Vec<u16> = (0..36).map(|k| le16(e, 56 + 2 * k)).take_while(|c| *c != 0).collect();
        if String::from_utf16_lossy(&name) == label && last >= first {
            return Ok((first * 512, (last - first + 1) * 512));
        }
    }
    refuse!("no-partition {label}")
}

pub const INCOMPAT_64BIT: u32 = 0x80;
pub const INCOMPAT_INLINE: u32 = 0x8000;
pub const INCOMPAT_META_BG: u32 = 0x10;
pub const INCOMPAT_CSUM_SEED: u32 = 0x2000;
pub const COMPAT_FAST_COMMIT: u32 = 0x400;
pub const COMPAT_SPARSE_SUPER2: u32 = 0x200;
pub const RO_SPARSE_SUPER: u32 = 0x1;
pub const RO_METADATA_CSUM: u32 = 0x400;

/// Where everything of one ext4 filesystem lies, from its superblock and group descriptors.
#[derive(Clone, Debug)]
pub struct Geo {
    pub blocks_count: u64,
    pub inodes_count: u32,
    pub ipg: u32,
    pub bpg: u32,
    pub isize: u32,
    pub ngroups: u32,
    pub desc_size: u32,
    pub first_data: u64,
    pub journal_ino: u32,
    pub orphan_ino: u32,
    pub csum_seed: u32,
    pub reserved_gdt: u64,
    pub gdt_blocks: u64,
    pub sparse_super: bool,
    pub itable: Vec<u64>,
    pub bbitmap: Vec<u64>,
    pub ibitmap: Vec<u64>,
    pub itable_unused: Vec<u32>,
    pub bg_flags: Vec<u16>,
    pub itable_blocks: u64,
    /// Inode-table starts, sorted, with their group.
    itable_sorted: Vec<(u64, u32)>,
}

impl Geo {
    /// `sb` is the 1024 bytes at byte 1024 of the filesystem; `block` reads a filesystem block.
    pub fn parse(sb: &[u8], block: &mut dyn FnMut(u64) -> R<Blk>) -> R<Geo> {
        if le16(sb, 56) != 0xEF53 {
            refuse!("not-ext4");
        }
        if 1024u64 << le32(sb, 24) != BS {
            refuse!("block-size");
        }
        let incompat = le32(sb, 0x60);
        let compat = le32(sb, 0x5C);
        let ro = le32(sb, 0x64);
        if incompat & INCOMPAT_INLINE != 0 {
            refuse!("inline-data");
        }
        if incompat & INCOMPAT_META_BG != 0 {
            refuse!("meta-bg");
        }
        if compat & COMPAT_FAST_COMMIT != 0 {
            refuse!("fast-commit");
        }
        if compat & COMPAT_SPARSE_SUPER2 != 0 {
            refuse!("sparse-super2");
        }
        let is64 = incompat & INCOMPAT_64BIT != 0;
        let blocks_count =
            le32(sb, 4) as u64 | if is64 { (le32(sb, 0x150) as u64) << 32 } else { 0 };
        let ipg = le32(sb, 40);
        let bpg = le32(sb, 32);
        let inodes_count = le32(sb, 0);
        let isize = if le32(sb, 76) >= 1 { le16(sb, 88) as u32 } else { 128 };
        let first_data = le32(sb, 20) as u64;
        let desc_size = if is64 { le16(sb, 0xFE) as u32 } else { 32 };
        if ipg == 0 || bpg == 0 || !(128..=4096).contains(&isize) || !isize.is_power_of_two() {
            refuse!("superblock");
        }
        if is64 && !(64..=1024).contains(&desc_size) {
            refuse!("descriptor-size");
        }
        let ngroups = ((blocks_count - first_data + bpg as u64 - 1) / bpg as u64) as u32;
        if inodes_count != ipg * ngroups {
            refuse!("superblock-inodes");
        }
        let csum_seed = if incompat & INCOMPAT_CSUM_SEED != 0 {
            le32(sb, 0x270)
        } else {
            crate::jbd2::raw_crc(0xFFFF_FFFF, &sb[0x68..0x78])
        };
        let gdt_blocks = (ngroups as u64 * desc_size as u64).div_ceil(BS);
        let mut g = Geo {
            blocks_count,
            inodes_count,
            ipg,
            bpg,
            isize,
            ngroups,
            desc_size,
            first_data,
            journal_ino: le32(sb, 0xE0),
            orphan_ino: if compat & 0x1000 != 0 { le32(sb, 0x280) } else { 0 },
            csum_seed,
            reserved_gdt: le16(sb, 0xCE) as u64,
            gdt_blocks,
            sparse_super: ro & RO_SPARSE_SUPER != 0,
            itable: vec![],
            bbitmap: vec![],
            ibitmap: vec![],
            itable_unused: vec![],
            bg_flags: vec![],
            itable_blocks: (ipg as u64 * isize as u64).div_ceil(BS),
            itable_sorted: vec![],
        };
        for gi in 0..ngroups as u64 {
            let off = gi * desc_size as u64;
            let b = block(first_data + 1 + off / BS)?;
            let d = &b[(off % BS) as usize..(off % BS) as usize + desc_size as usize];
            let hi = |o: usize| if desc_size >= 64 { (le32(d, o) as u64) << 32 } else { 0 };
            g.bbitmap.push(le32(d, 0) as u64 | hi(0x20));
            g.ibitmap.push(le32(d, 4) as u64 | hi(0x24));
            g.itable.push(le32(d, 8) as u64 | hi(0x28));
            g.bg_flags.push(le16(d, 0x12));
            let unused_hi = if desc_size >= 64 { (le16(d, 0x32) as u32) << 16 } else { 0 };
            g.itable_unused.push(le16(d, 0x1C) as u32 | unused_hi);
        }
        g.itable_sorted = g.itable.iter().enumerate().map(|(i, s)| (*s, i as u32)).collect();
        g.itable_sorted.sort();
        Ok(g)
    }

    /// The group and the first inode number of an inode-table block, if it is one.
    pub fn itable_block(&self, b: u64) -> Option<u32> {
        let i = self.itable_sorted.partition_point(|(s, _)| *s <= b);
        if i == 0 {
            return None;
        }
        let (start, group) = self.itable_sorted[i - 1];
        if b < start + self.itable_blocks {
            let per = (BS / self.isize as u64) as u32;
            Some(group * self.ipg + ((b - start) as u32) * per + 1)
        } else {
            None
        }
    }

    pub fn inodes_per_block(&self) -> u32 {
        (BS / self.isize as u64) as u32
    }

    pub fn inode_loc(&self, ino: u32) -> (u64, usize) {
        let g = (ino - 1) / self.ipg;
        let i = (ino - 1) % self.ipg;
        let off = i as u64 * self.isize as u64;
        (self.itable[g as usize] + off / BS, (off % BS) as usize)
    }

    fn has_super(&self, g: u32) -> bool {
        if !self.sparse_super || g <= 1 {
            return true;
        }
        for base in [3u32, 5, 7] {
            let mut p = base;
            while p < g {
                p *= base;
            }
            if p == g {
                return true;
            }
        }
        false
    }

    /// Blocks that belong to the filesystem's own structure: superblocks and their copies, the
    /// group descriptors and the blocks kept for them to grow, bitmaps and inode tables. Sorted,
    /// merged (start, length).
    pub fn static_meta(&self) -> Vec<(u64, u64)> {
        let mut v = vec![];
        for g in 0..self.ngroups {
            if self.has_super(g) {
                let start = self.first_data + g as u64 * self.bpg as u64;
                v.push((start, 1 + self.gdt_blocks + self.reserved_gdt));
            }
            v.push((self.bbitmap[g as usize], 1));
            v.push((self.ibitmap[g as usize], 1));
            v.push((self.itable[g as usize], self.itable_blocks));
        }
        merge(v)
    }
}

pub fn merge(mut v: Vec<(u64, u64)>) -> Vec<(u64, u64)> {
    v.sort();
    let mut out: Vec<(u64, u64)> = vec![];
    for (s, l) in v {
        if let Some(last) = out.last_mut() {
            if s <= last.0 + last.1 {
                last.1 = last.1.max(s + l - last.0);
                continue;
            }
        }
        out.push((s, l));
    }
    out
}

pub fn in_ranges(v: &[(u64, u64)], b: u64) -> bool {
    let i = v.partition_point(|(s, _)| *s <= b);
    i > 0 && b < v[i - 1].0 + v[i - 1].1
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Kind {
    Dir,
    File,
    Link,
    Other,
}

impl Kind {
    pub fn name(self) -> &'static str {
        match self {
            Kind::Dir => "dir",
            Kind::File => "file",
            Kind::Link => "link",
            Kind::Other => "other",
        }
    }
}

pub const EXTENTS_FL: u32 = 0x80000;
pub const INLINE_FL: u32 = 0x1000_0000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Inode {
    pub mode: u16,
    pub uid: u32,
    pub gid: u32,
    pub size: u64,
    pub ctime: u32,
    pub mtime: u32,
    pub mtime_extra: u32,
    pub dtime: u32,
    pub links: u16,
    pub flags: u32,
    pub iblock: [u8; 60],
    pub generation: u32,
    pub acl: u64,
}

impl Inode {
    pub fn parse(b: &[u8]) -> Inode {
        let extra = if b.len() > 128 { le16(b, 128) as usize } else { 0 };
        Inode {
            mode: le16(b, 0),
            uid: le16(b, 2) as u32 | (le16(b, 120) as u32) << 16,
            gid: le16(b, 24) as u32 | (le16(b, 122) as u32) << 16,
            size: le32(b, 4) as u64 | (le32(b, 108) as u64) << 32,
            ctime: le32(b, 12),
            mtime: le32(b, 16),
            mtime_extra: if extra >= 12 { le32(b, 0x88) } else { 0 },
            dtime: le32(b, 20),
            links: le16(b, 26),
            flags: le32(b, 32),
            iblock: b[40..100].try_into().unwrap(),
            generation: le32(b, 100),
            acl: le32(b, 104) as u64 | (le16(b, 118) as u64) << 32,
        }
    }

    pub fn kind(&self) -> Kind {
        match self.mode & 0xF000 {
            0x4000 => Kind::Dir,
            0x8000 => Kind::File,
            0xA000 => Kind::Link,
            _ => Kind::Other,
        }
    }

    /// Linked from at least one name (orphans, open after their last name went, are not).
    pub fn linked(&self) -> bool {
        self.mode != 0 && self.links > 0
    }

    /// An orphan: a file with no name left that still holds blocks, because a program has it
    /// open; ext4 frees them at the last close.
    pub fn orphan_with_blocks(&self) -> bool {
        self.mode != 0
            && self.links == 0
            && self.kind() != Kind::Dir
            && self.flags & EXTENTS_FL != 0
            && le16(&self.iblock, 2) > 0
    }

    /// Kept in the shadow: linked, or an orphan whose blocks are still its own.
    pub fn kept(&self) -> bool {
        self.linked() || self.orphan_with_blocks()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Extent {
    pub lblk: u32,
    pub pblk: u64,
    pub len: u32,
}

/// The extents of an inode, and the blocks of its extent tree. Fast symlinks and inline data
/// have none.
pub fn extents(
    ino: &Inode,
    get: &mut dyn FnMut(u64) -> R<Blk>,
    out: &mut Vec<Extent>,
    tree: &mut Vec<u64>,
) -> R<()> {
    if ino.flags & INLINE_FL != 0 {
        return Ok(());
    }
    if ino.flags & EXTENTS_FL == 0 {
        if ino.kind() == Kind::Link && ino.size < 60 || ino.kind() == Kind::Other {
            return Ok(());
        }
        if ino.iblock.iter().all(|b| *b == 0) {
            return Ok(());
        }
        refuse!("indirect-blocks");
    }
    walk(&ino.iblock, None, get, out, tree, 6)
}

fn walk(
    node: &[u8],
    want_depth: Option<u16>,
    get: &mut dyn FnMut(u64) -> R<Blk>,
    out: &mut Vec<Extent>,
    tree: &mut Vec<u64>,
    budget: u32,
) -> R<()> {
    if budget == 0 {
        refuse!("extent-depth");
    }
    if le16(node, 0) != 0xF30A {
        refuse!("extent-magic");
    }
    let n = le16(node, 2) as usize;
    let depth = le16(node, 6);
    if 12 + 12 * n > node.len() || want_depth.is_some_and(|d| d != depth) {
        refuse!("extent-header");
    }
    for i in 0..n {
        let e = &node[12 + 12 * i..24 + 12 * i];
        if depth == 0 {
            let raw = le16(e, 4) as u32;
            let len = if raw > 32768 { raw - 32768 } else { raw };
            let pblk = le32(e, 8) as u64 | (le16(e, 6) as u64) << 32;
            out.push(Extent { lblk: le32(e, 0), pblk, len });
        } else {
            let leaf = le32(e, 4) as u64 | (le16(e, 8) as u64) << 32;
            tree.push(leaf);
            let child = get(leaf)?;
            walk(&child, Some(depth - 1), get, out, tree, budget - 1)?;
        }
    }
    Ok(())
}

/// The live entries of one directory block, without "." and "..": (inode, file type, name).
pub fn dir_entries(b: &[u8], out: &mut Vec<(u32, u8, Box<[u8]>)>) -> R<()> {
    let mut o = 0usize;
    while o + 8 <= b.len() {
        let ino = le32(b, o);
        let rec = le16(b, o + 4) as usize;
        let nl = b[o + 6] as usize;
        if rec < 8 || rec % 4 != 0 || o + rec > b.len() || (ino != 0 && 8 + nl > rec) {
            refuse!("dirent");
        }
        if ino != 0 && nl > 0 {
            let name = &b[o + 8..o + 8 + nl];
            if name != b"." && name != b".." {
                if name.contains(&b'/') || name.contains(&0) {
                    refuse!("name");
                }
                out.push((ino, b[o + 7], name.into()));
            }
        }
        o += rec;
    }
    Ok(())
}
