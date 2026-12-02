//! Wave 5F's reproducers for the journal tap's shadow.rs and proc.rs (2026-11-29-jbd2-benchmark),
//! on Wave 3G's patched ext4.rs, jbd2.rs, facts.rs and shadow.rs and the unchanged observer.rs and
//! proc.rs, and on Wave 5F's patches of shadow.rs and proc.rs. proc.rs has a test-access module
//! appended in both (`proc::probe`); nothing else of it changes.
//!
//! The shadows are built from Wave 3G's seed images (mkfs.ext4 1.47.2), with the directories a
//! test needs added to them in memory.

#[path = "../shared/common.rs"]
mod common;

use std::sync::Arc;
use std::time::Instant;

use common::*;
use observer_probe::ext4::{BS, Inode, Kind};
use observer_probe::facts::Facts;
use observer_probe::jbd2::{MAGIC, Txn};
use observer_probe::observer::{Mode, Observer};
use observer_probe::proc::probe::Tap;
use observer_probe::shadow::{Dir, Node, Shadow};

fn work(name: &str) -> String {
    let base = std::env::var("WORK").unwrap_or_else(|_| std::env::temp_dir().to_str().unwrap().to_string());
    let d = format!("{base}/obs5f-{name}-{}", std::process::id());
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn shadow(name: &str) -> (Shadow, Vec<u8>) {
    let disk = gpt_wrap(&seed(name));
    let s = {
        let ov = Overlay::new(&disk);
        Shadow::load(&|o, l| ov.read(o, l), LABEL).unwrap_or_else(|e| panic!("{name}: {}", e.0))
    };
    (s, disk)
}

/// Adds directory `ino` named `name` in directory `parent`, a copy of the root's inode.
fn add_dir(s: &mut Shadow, parent: u32, name: &[u8], ino: u32) {
    let root = s.inodes[&2].clone();
    s.inodes.insert(ino, Node { rec: root.rec.clone(), extents: vec![], tree: vec![] });
    s.dirs.entry(parent).or_default().names.insert(name.into(), ino);
    s.dirs.entry(ino).or_insert_with(Dir::default);
    s.names_of.entry(ino).or_default().push((parent, name.into()));
}

/// A chain of `depth` directories under the root, each named `name`; returns the deepest.
fn chain(s: &mut Shadow, depth: u32, name: &[u8]) -> u32 {
    let mut parent = 2;
    for k in 0..depth {
        let ino = 1_000_000 + k;
        add_dir(s, parent, name, ino);
        parent = ino;
    }
    parent
}

// --- shadow.rs: the path a fact names --------------------------------------------------------

#[test]
fn w5f_o3_a_fact_names_the_files_path_or_says_it_has_none() {
    let (mut s, _) = shadow("clean.ext4");
    // 5,000 levels with one-letter names: 10,000 bytes, deeper than the 4,096 levels path()
    // walked up.
    let deep = chain(&mut s, 5000, b"a");
    let truth = "/a".repeat(5000).into_bytes();
    let p = s.path(deep);
    assert!(p == truth || p.first() == Some(&b'<'), "a path of {} bytes that is not the file's ({} levels of 5000)", p.len(), p.iter().filter(|c| **c == b'/').count());
    // Two directories that name each other, reached from nowhere: no path from the root.
    add_dir(&mut s, 3_000_001, b"x", 3_000_000);
    add_dir(&mut s, 3_000_000, b"y", 3_000_001);
    let p = s.path(3_000_000);
    assert!(p.first() == Some(&b'<'), "a loop of two directories printed as the path {:?}...", String::from_utf8_lossy(&p[..p.len().min(40)]));
    // No path a fact names is longer than PATH_MAX, whatever the depth.
    let (mut s, _) = shadow("clean.ext4");
    let deep = chain(&mut s, 3000, &[b'n'; 255]);
    let n = s.path(deep).len();
    assert!(n <= 4096 + 32, "a fact's path of {n} bytes");
}

// --- shadow.rs: paths() and export() on deep directories --------------------------------------

#[test]
fn w5f_o2_the_export_and_a_comparison_cost_memory_in_proportion_to_the_names() {
    let (base, _) = shadow("clean.ext4");
    let mut s = base.clone();
    // 2,000 directories one in another, each named with 100 bytes: 8 MB of directory blocks in a
    // guest, made by any user with `mkdir` and `cd`.
    chain(&mut s, 2000, &[b'd'; 100]);
    let names: usize = s.dirs.values().map(|d| d.names.len()).sum();
    let budget = names * (4096 + 64);
    let t = Instant::now();
    let held: usize = s.paths().keys().map(|k| k.len()).sum();
    let mut out = vec![];
    s.export(&mut out).unwrap();
    eprintln!("{names} names: paths() holds {held} bytes, the export is {} bytes, {} ms", out.len(), t.elapsed().as_millis());
    assert!(held <= budget, "paths() holds {held} bytes for {names} names");
    assert!(out.len() <= budget, "the export is {} bytes for {names} names", out.len());
    // Every line still has its six columns.
    assert!(String::from_utf8_lossy(&out).lines().all(|l| l.split('\t').count() == 6));
    // A comparison of the shadow before and after, as a rebuild makes one, names each new
    // directory once.
    let p = format!("{}/facts.jsonl", work("s3"));
    let mut f = Facts::create(&p).unwrap();
    let n = Shadow::reconcile(&base, &s, &mut f, ("k", 1));
    assert_eq!(n, 2000);
}

// --- shadow.rs: a transaction on a directory of many blocks ------------------------------------

/// A transaction that makes inode `ino` a directory of four extents of `len` blocks each, at
/// blocks past the filesystem that the shadow already holds as empty directory blocks.
fn big_dir_txn(s: &mut Shadow, ino: u32, len: u16) -> Txn {
    let empty = {
        let mut b = vec![0u8; BS as usize];
        put16(&mut b, 4, BS as u16);
        blk(b)
    };
    let first = 1u64 << 32;
    let mut exts = vec![];
    for k in 0..4u64 {
        exts.push(((k * len as u64) as u32, first + k * len as u64, len));
        for b in 0..len as u64 {
            s.blocks.insert(first + k * len as u64 + b, empty.clone());
        }
    }
    let rec = inode_rec(0x41ED, &node(60, 0, &exts));
    let (b, o) = s.geo.inode_loc(ino).unwrap();
    let mut itable = s.blocks.get(&b).map(|x| x.to_vec()).unwrap_or(vec![0u8; BS as usize]);
    itable[o..o + rec.len()].copy_from_slice(&rec);
    assert_eq!(Inode::parse(&itable[o..o + 256]).kind(), Kind::Dir);
    Txn { seq: s.jsb.sequence, start: 1, end: 2, blocks: vec![(b, blk(itable))], revoked: vec![], positions: vec![], commit_sec: 0, commit_nsec: 0, checksums: 0 }
}

#[test]
#[cfg_attr(debug_assertions, ignore = "timed: run it with --release")]
fn w5f_o1_a_transaction_on_a_large_directory_costs_time_in_proportion_to_its_blocks() {
    let (mut s, _) = shadow("clean.ext4");
    let ino = (12..s.geo.inodes_count).rev().find(|i| !s.inodes.contains_key(i)).unwrap();
    // 131,072 blocks: a directory of a few million names.
    let t = big_dir_txn(&mut s, ino, 32768);
    let p = format!("{}/facts.jsonl", work("s2"));
    let mut f = Facts::create(&p).unwrap();
    // The next transaction takes one block off its last extent.
    let (b, mut itable) = (t.blocks[0].0, t.blocks[0].1.to_vec());
    let o = s.geo.inode_loc(ino).unwrap().1 + 40 + 12 + 3 * 12 + 4;
    put16(&mut itable, o, 32767);
    let t2 = Txn { blocks: vec![(b, blk(itable))], ..big_dir_txn(&mut s, ino, 32768) };
    let t0 = Instant::now();
    s.apply(&t, &mut f, ("c", 1)).unwrap();
    assert_eq!(s.dirs[&ino].blocks.len(), 131072);
    s.apply(&t2, &mut f, ("c", 2)).unwrap();
    assert_eq!(s.dirs[&ino].blocks.len(), 131071);
    let ms = t0.elapsed().as_millis();
    eprintln!("two transactions on a directory of 131072 blocks: {ms} ms");
    assert!(ms < 500, "two transactions took {ms} ms");
}

// --- proc.rs: what the tap holds ----------------------------------------------------------------

fn tap(name: &str) -> (Tap, Shadow, Vec<u8>) {
    let (s, disk) = shadow(name);
    let w = work(&format!("tap-{name}"));
    let disk_path = format!("{w}/disk.raw");
    std::fs::write(&disk_path, &disk).unwrap();
    let obs = Arc::new(Observer::new(Mode::Tap, &disk_path, disk.len() as u64, vec![], 16).unwrap());
    let f = Facts::create(&format!("{w}/facts.jsonl")).unwrap();
    (Tap::new(obs, s.clone(), f, &format!("{w}/commits.tsv")), s, disk)
}

/// Root in the guest writes the journal's area (proc.rs says so itself: "root inside the guest
/// can write the journal's area with `dd`"). Each block it writes there that starts with the
/// journal's magic is kept as the start of its sequence until that sequence commits.
#[test]
fn w5f_o4_the_tap_holds_no_more_transaction_starts_than_journal_blocks() {
    let (mut t, s, _) = tap("j-csum.ext4");
    let (first, seq0) = (s.jsb.first, s.jsb.sequence);
    let mut b = vec![0u8; BS as usize];
    bput32(&mut b, 0, MAGIC);
    bput32(&mut b, 4, 1);
    for i in 0..200_000u32 {
        bput32(&mut b, 8, seq0.wrapping_add(1000 + i));
        t.block(first + i % 16, &b);
    }
    let (blocks, starts) = t.held();
    eprintln!("200000 descriptor blocks at 16 positions: {blocks} blocks held, {starts} starts held");
    assert!(starts <= blocks, "{starts} transaction starts held for {blocks} journal blocks");
    assert!(t.starts_consistent());
}

/// The seed's committed transactions (debugfs, checksums v3), handed to the tap block by block
/// from the start of the log: they apply, with the patch as without it.
#[test]
fn the_tap_still_applies_a_journals_transactions() {
    let (mut t, s, disk) = tap("j-csum.ext4");
    let ov = Overlay::new(&disk);
    let mut pos = s.jsb.first;
    for _ in 0..64 {
        let off = s.part_off + s.jmap[pos as usize] * BS;
        t.block(pos, &ov.read(off, BS as usize));
        pos = s.jsb.next(pos);
    }
    let (txns, rejected, gaps) = t.counts();
    eprintln!("tap: {txns} transactions applied, {rejected} commit blocks rejected, {gaps} gaps");
    assert!(txns >= 2, "{txns} transactions applied");
    assert_eq!(gaps, 0);
    assert!(t.starts_consistent());
}
