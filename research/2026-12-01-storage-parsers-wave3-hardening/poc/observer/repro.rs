//! Reproducers for Wave 2C's findings on the journal tap's parsers (2026-11-29-jbd2-benchmark,
//! observer/src/ext4.rs, jbd2.rs, facts.rs, shadow.rs), and for the ones this wave found, run
//! unchanged against the original files and the hardened ones. Every parser call runs under
//! catch_unwind: a panic fails the test. APIs whose return type the fix changes are compared
//! through their Debug output, so one test file builds against both.

#[path = "../shared/common.rs"]
mod common;

use std::panic::{AssertUnwindSafe, catch_unwind};

use common::*;
use observer_probe::ext4::{self, BS, Geo, Inode};
use observer_probe::facts;
use observer_probe::jbd2::{self, JSuper, Parse};
use observer_probe::shadow::Shadow;

fn quiet<T>(f: impl FnOnce() -> T) -> std::thread::Result<T> {
    catch_unwind(AssertUnwindSafe(f))
}

fn geo_of(sb: &[u8], bl: &mut Blocks) -> std::thread::Result<Result<Geo, String>> {
    quiet(|| Geo::parse(sb, &mut |b| bl.get(b)).map_err(|e| e.0))
}

/// Geo::parse must neither panic nor accept `sb`, and must read at most `max_reads` blocks.
fn refused(sb: &[u8], max_reads: u64, what: &str) {
    let mut bl = Blocks::new(1_000_000);
    let r = geo_of(sb, &mut bl);
    assert!(r.is_ok(), "{what}: Geo::parse panicked");
    match r.unwrap() {
        Ok(g) => panic!("{what}: accepted, {} groups after {} block reads", g.ngroups, bl.calls),
        Err(e) => assert!(bl.calls <= max_reads && e != "probe-stop", "{what}: refused ({e}) only after {} block reads", bl.calls),
    }
}

fn seed_geo(disk: &[u8]) -> Geo {
    let ov = Overlay::new(disk);
    let sb = ov.read(fs_off(0) + 1024, 1024);
    Geo::parse(&sb, &mut |b| Ok(blk(ov.read(fs_off(b), BS as usize)))).unwrap()
}

fn load(disk: &[u8]) -> std::thread::Result<Result<Shadow, String>> {
    let ov = Overlay::new(disk);
    quiet(|| Shadow::load(&|o, l| ov.read(o, l), LABEL).map_err(|e| e.0))
}

// --- Wave 2C 3.2 #1: ext4.rs:129,167-168, a descriptor size that is not a power of two -------

#[test]
fn w2c_1_descriptor_size_100_is_refused() {
    let mut sb = superblock(42, 8, 16);
    put16(&mut sb, 0xFE, 100);
    refused(&sb, 64, "100-byte descriptors");
}

// --- Wave 2C 3.2 #2: ext4.rs:132,165-176, 4,294,967,280 group reads ---------------------------

#[test]
fn w2c_2_four_billion_groups_are_refused_before_reading() {
    refused(&superblock(4_294_967_280, 1, 1), 64, "4,294,967,280 groups of 1 block");
    refused(&superblock(536_870_910, 8, 8), 64, "536,870,910 groups of 8 blocks");
}

// --- Wave 2C 3.2 #3: ext4.rs:381-415, 157,216,000 extents from three shared blocks -----------

#[test]
fn w2c_3_a_tree_block_reached_twice_is_refused() {
    let leaf: Vec<(u32, u64, u16)> = (0..340).map(|i| (i, 5000 + i as u64, 1)).collect();
    let mut bl = Blocks::new(10_000);
    bl.map.insert(3, blk(node(4096, 0, &leaf)));
    bl.map.insert(2, blk(node(4096, 1, &(0..340).map(|i| (i, 3, 0)).collect::<Vec<_>>())));
    bl.map.insert(1, blk(node(4096, 2, &(0..340).map(|i| (i, 2, 0)).collect::<Vec<_>>())));
    let root = node(60, 3, &[(0, 1, 0), (1, 1, 0), (2, 1, 0), (3, 1, 0)]);
    let ino = Inode::parse(&inode_rec(0x81A4, &root));
    let (mut out, mut tree) = (vec![], vec![]);
    let r = quiet(|| ext4::extents(&ino, &mut |b| bl.get(b), &mut out, &mut tree).map_err(|e| e.0));
    assert!(r.is_ok(), "extents panicked");
    let r = r.unwrap();
    assert!(
        r.is_err() && r.as_ref().unwrap_err() != "probe-stop" && bl.calls <= 10,
        "a DAG of 3 blocks: {:?} after {} reads and {} extents (4*340^3 = 157,216,000 if let run)",
        r,
        bl.calls,
        out.len()
    );
}

#[test]
fn a_tree_block_that_points_to_itself_is_refused() {
    let mut bl = Blocks::new(10_000);
    bl.map.insert(7, blk(node(4096, 1, &[(0, 7, 0)])));
    let root = node(60, 2, &[(0, 7, 0)]);
    let ino = Inode::parse(&inode_rec(0x81A4, &root));
    let (mut out, mut tree) = (vec![], vec![]);
    let r = quiet(|| ext4::extents(&ino, &mut |b| bl.get(b), &mut out, &mut tree).map_err(|e| e.0));
    assert!(r.is_ok() && r.unwrap().is_err() && bl.calls <= 2, "a node naming itself read {} times", bl.calls);
}

// --- Wave 2C 3.2 #4, #5: ext4.rs:201-206, inode 0 and an inode past the table -----------------

#[test]
fn w2c_4_5_inode_numbers_outside_the_table_are_refused() {
    let g = seed_geo(&gpt_wrap(&seed("clean.ext4")));
    for ino in [0, g.inodes_count + 1, u32::MAX] {
        let r = quiet(|| format!("{:?}", g.inode_loc(ino)));
        assert!(r.is_ok(), "inode_loc({ino}) panicked");
        assert!(r.as_ref().unwrap().starts_with("Err"), "inode_loc({ino}) = {}", r.unwrap());
    }
    assert!(format!("{:?}", g.inode_loc(2)).contains(&format!("{}", g.itable[0])), "inode 2 is in group 0's table");
}

// --- Wave 2C 3.2 #6: ext4.rs:132, first_data_block past blocks_count -------------------------

#[test]
fn w2c_6_first_data_block_past_the_end_is_refused() {
    let mut sb = superblock(4, 32768, 8192);
    put32(&mut sb, 20, 200_000);
    refused(&sb, 64, "first_data_block past blocks_count");
}

// --- found by this wave in ext4.rs -----------------------------------------------------------

#[test]
fn n1_a_block_size_shift_of_66_is_refused() {
    // 1024 << 66 overflows; in a release build the shift wraps to 1024 << 2 = 4096 and passes.
    let mut sb = superblock(4, 32768, 8192);
    put32(&mut sb, 24, 66);
    refused(&sb, 64, "s_log_block_size 66");
}

#[test]
fn n2_inodes_per_group_times_groups_past_u32_is_refused() {
    let sb = superblock(0x10001, 8, 0x10000);
    refused(&sb, 64, "ipg * ngroups wrapping u32");
}

#[test]
fn n3_blocks_count_near_u64_max_is_refused() {
    let mut sb = superblock(4, 8, 16);
    put32(&mut sb, 4, u32::MAX);
    put32(&mut sb, 0x150, u32::MAX);
    put32(&mut sb, 0, 0);
    refused(&sb, 64, "blocks_count u64::MAX");
}

#[test]
fn n4_an_inode_table_at_the_end_of_u64_is_refused() {
    let mut disk = gpt_wrap(&seed("clean.ext4"));
    let gd = fs_off(1) as usize;
    put32(&mut disk, gd + 8, u32::MAX - 1);
    put32(&mut disk, gd + 0x28, u32::MAX);
    let ov = Overlay::new(&disk);
    let sb = ov.read(fs_off(0) + 1024, 1024);
    let r = quiet(|| Geo::parse(&sb, &mut |b| Ok(blk(ov.read(fs_off(b), BS as usize)))).map(|g| format!("{:?}", g.inode_loc(33))).map_err(|e| e.0));
    assert!(r.is_ok(), "parse or inode_loc panicked");
    let r = r.unwrap();
    assert!(r.is_err() || r.as_ref().unwrap().starts_with("Err"), "an inode table at block 2^64-2 gave {r:?}");
    let s = load(&disk);
    assert!(s.is_ok(), "Shadow::load panicked");
    assert!(s.unwrap().is_err(), "Shadow::load accepted it");
}

#[test]
fn n5_gpt_numbers_that_overflow_are_refused() {
    let mut d = gpt_wrap(&vec![0u8; 64 * 1024]);
    put64(&mut d, 512 + 72, u64::MAX / 256);
    let ov = Overlay::new(&d);
    let r = quiet(|| ext4::gpt_partition(&|o, l| ov.read(o, l), LABEL).map_err(|e| e.0));
    assert!(r.is_ok() && r.unwrap().is_err(), "entries LBA 2^56: panic or accepted");
    let mut d = gpt_wrap(&vec![0u8; 64 * 1024]);
    put64(&mut d, 1024 + 32, u64::MAX / 256);
    put64(&mut d, 1024 + 40, u64::MAX / 256 + 10);
    let ov = Overlay::new(&d);
    let r = quiet(|| ext4::gpt_partition(&|o, l| ov.read(o, l), LABEL).map_err(|e| e.0));
    assert!(r.is_ok() && r.unwrap().is_err(), "partition at LBA 2^56: panic or accepted");
}

// --- jbd2.rs ---------------------------------------------------------------------------------

/// A journal read through `get`, over the seed's journal file, which mkfs lays out in one extent.
fn seed_journal(name: &str) -> (Vec<u8>, u64) {
    let disk = gpt_wrap(&seed(name));
    let jb = journal_block(&disk);
    (disk, jb)
}

fn txn_blocks(p: &Parse) -> Option<(Vec<u64>, Vec<u64>, u32)> {
    match p {
        Parse::Done(t) => Some((t.blocks.iter().map(|(b, _)| *b).collect(), t.revoked.clone(), t.end)),
        _ => None,
    }
}

fn describe(p: &Parse) -> String {
    match p {
        Parse::Done(t) => format!("Done(blocks {:?}, revoked {:?}, end {})", t.blocks.iter().map(|(b, _)| *b).collect::<Vec<_>>(), t.revoked, t.end),
        Parse::Missing(p) => format!("Missing({p})"),
        Parse::NotHere => "NotHere".into(),
        Parse::Bad(s) => format!("Bad({s})"),
    }
}

fn parse_seed_txns(name: &str) -> Vec<String> {
    let (disk, jb) = seed_journal(name);
    let ov = Overlay::new(&disk);
    let j = JSuper::parse(&ov.read(fs_off(jb), BS as usize)).unwrap();
    let mut get = |p: u32| Some(blk(ov.read(fs_off(jb + p as u64), BS as usize)));
    let (mut pos, mut seq, mut out) = (j.start, j.sequence, vec![]);
    for _ in 0..3 {
        let p = jbd2::parse_txn(&j, &mut get, pos, seq);
        out.push(describe(&p));
        match txn_blocks(&p) {
            Some((_, _, end)) => {
                pos = end;
                seq = seq.wrapping_add(1);
            }
            None => break,
        }
    }
    out
}

#[test]
fn a_checksummed_journal_parses_as_debugfs_wrote_it() {
    let t = parse_seed_txns("j-csum.ext4");
    assert_eq!(t[0], "Done(blocks [300, 301, 302], revoked [], end 6)");
    assert_eq!(t[1], "Done(blocks [], revoked [301], end 8)");
}

#[test]
fn n6_a_journal_without_checksums_parses_as_debugfs_wrote_it() {
    // jbd2.rs:179-190 reads a tag's flags at byte 4 when the journal has no checksum; they are
    // at byte 6 (journal_block_tag_t: blocknr, checksum, flags, blocknr_high).
    let t = parse_seed_txns("j-nocsum.ext4");
    assert_eq!(t[0], "Done(blocks [300, 301, 302], revoked [], end 6)", "all: {t:?}");
    assert_eq!(t[1], "Done(blocks [], revoked [301], end 8)", "all: {t:?}");
}

#[test]
fn j1_a_start_outside_the_log_is_never_read() {
    let j = JSuper::parse(&jsuper(1024, 1, 1, 1, 0)).unwrap();
    let mut desc = jblock(1, 1);
    bput32(&mut desc, 12, 300);
    bput32(&mut desc, 16, 0x8 | 0x2); // last tag, same UUID
    let mut seen = vec![];
    let r = quiet(|| {
        let mut get = |p: u32| {
            seen.push(p);
            Some(blk(desc.clone()))
        };
        describe(&jbd2::parse_txn(&j, &mut get, u32::MAX, 1))
    });
    assert!(r.is_ok(), "parse_txn panicked at start u32::MAX");
    assert!(seen.iter().all(|&p| (1..1024).contains(&p)), "read positions outside the log: {:?}", &seen[..seen.len().min(8)]);
}

#[test]
fn j2_a_journal_superblock_start_past_the_journal_is_refused() {
    let (mut disk, jb) = seed_journal("j-csum.ext4");
    bput32(&mut disk, fs_off(jb) as usize + 0x1C, 0xFFFF_FFF0);
    let s = load(&disk);
    assert!(s.is_ok(), "Shadow::load panicked (shadow.rs:137 indexes jmap with the superblock's start)");
    assert!(s.unwrap().is_err());
}

#[test]
fn j3_a_short_block_is_refused() {
    let j = JSuper::parse(&jsuper(1024, 1, 1, 1, 0)).unwrap();
    let r = quiet(|| describe(&jbd2::parse_txn(&j, &mut |_| Some(blk(vec![0xC0, 0x3B, 0x39, 0x98, 0, 0, 0, 1])), 1, 1)));
    assert!(r.is_ok(), "parse_txn panicked on an 8-byte block");
    assert!(r.unwrap().starts_with("Bad"));
}

#[test]
fn j4_a_four_billion_block_journal_is_bounded() {
    let r = quiet(|| JSuper::parse(&jsuper(u32::MAX, 1, 1, 1, 0)).map_err(|e| e.0));
    assert!(r.is_ok());
    if let Ok(j) = r.unwrap() {
        let mut desc = jblock(1, 1);
        bput32(&mut desc, 12, 300);
        bput32(&mut desc, 16, 0x8 | 0x2);
        let mut calls = 0u64;
        let p = jbd2::parse_txn(&j, &mut |_| {
            calls += 1;
            (calls <= 1_000_000).then(|| blk(desc.clone()))
        }, 1, 1);
        assert!(calls < 1_000_000, "one transaction read {calls} blocks and was still going: {}", describe(&p));
    }
}

#[test]
fn a_sequence_that_wraps_parses() {
    // A csum v3 journal, as Ubuntu's kernel writes it: transaction 2^32-1, then transaction 0.
    let crc = jbd2::raw_crc;
    let sb = jsuper(64, 1, 1, u32::MAX, 0x10);
    let seed = crc(0xFFFF_FFFF, &sb[0x30..0x40]);
    let j = JSuper::parse(&sb).unwrap();
    let mut blocks = vec![sb.clone()];
    for seq in [u32::MAX, 0] {
        let data = vec![7u8; BS as usize];
        let mut d = jblock(1, seq);
        bput32(&mut d, 12, 100);
        bput32(&mut d, 16, 0x8 | 0x2);
        bput32(&mut d, 24, crc(crc(seed, &seq.to_be_bytes()), &data));
        let c = crc(crc(seed, &d[..4092]), &[0; 4]);
        bput32(&mut d, 4092, c);
        let mut cm = jblock(2, seq);
        let c = crc(crc(crc(seed, &cm[..16]), &[0; 4]), &cm[20..]);
        bput32(&mut cm, 16, c);
        blocks.extend([d, data, cm]);
    }
    let mut get = |p: u32| blocks.get(p as usize).map(|b| blk(b.clone()));
    assert_eq!(describe(&jbd2::parse_txn(&j, &mut get, 1, u32::MAX)), "Done(blocks [100], revoked [], end 4)");
    assert_eq!(describe(&jbd2::parse_txn(&j, &mut get, 4, 0)), "Done(blocks [100], revoked [], end 7)");
}

#[test]
fn a_flipped_descriptor_byte_fails_its_checksum() {
    let (mut disk, jb) = seed_journal("j-csum.ext4");
    disk[fs_off(jb + 1) as usize + 13] ^= 1;
    let ov = Overlay::new(&disk);
    let j = JSuper::parse(&ov.read(fs_off(jb), BS as usize)).unwrap();
    let p = jbd2::parse_txn(&j, &mut |p| Some(blk(ov.read(fs_off(jb + p as u64), BS as usize))), 1, 1);
    assert!(describe(&p).starts_with("Bad(journal-descriptor-checksum"), "{}", describe(&p));
}

// --- shadow.rs, read by Wave 2C ----------------------------------------------------------------

#[test]
fn a_journal_inode_with_no_extents_is_refused() {
    let mut disk = gpt_wrap(&seed("clean.ext4"));
    let o = inode_off(&disk, 8) as usize + 40;
    put16(&mut disk, o + 2, 0); // eh_entries = 0
    let s = load(&disk);
    assert!(s.is_ok(), "Shadow::load panicked (shadow.rs:103 reads jmap[0])");
    assert!(s.unwrap().is_err());
}

#[test]
fn the_seeds_load() {
    for name in ["clean.ext4", "j-csum.ext4"] {
        let s = load(&gpt_wrap(&seed(name)));
        assert!(s.is_ok(), "{name}: panicked");
        let s = s.unwrap().unwrap_or_else(|e| panic!("{name}: {e}"));
        assert!(s.inodes.len() > 50, "{name}: {} inodes", s.inodes.len());
    }
}

// --- the export and the facts: a name is data, never a line or a column -----------------------

const NAMES: &[&[u8]] = &[
    b"new\n12\t0\tfile\t0\t644\tmade-up",
    b"tab\tname",
    b"cr\rx",
    b"\x1b[31mred",
    b"del\x7f",
    b"esc\n",
    b"esc\\x0a",
    b"\xff",
    b"\\xff",
    b"back\\slash",
    b"plain",
];

#[test]
fn w2c_export_names_hold_no_control_bytes() {
    for n in NAMES {
        let s = facts::show(n);
        assert!(!s.iter().any(|&c| c < 0x20 || c == 0x7f), "show({:?}) = {:?}", String::from_utf8_lossy(n), String::from_utf8_lossy(&s));
    }
}

#[test]
fn n7_two_names_never_print_the_same() {
    for (i, a) in NAMES.iter().enumerate() {
        for b in &NAMES[i + 1..] {
            assert_ne!(facts::show(a), facts::show(b), "{:?} and {:?} print the same", String::from_utf8_lossy(a), String::from_utf8_lossy(b));
        }
    }
}

#[test]
fn w2c_the_export_has_one_line_of_six_columns_per_path() {
    let s = load(&gpt_wrap(&seed("clean.ext4"))).unwrap().unwrap();
    let mut out = vec![];
    let n = s.export(&mut out).unwrap();
    let text = String::from_utf8_lossy(&out);
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), n, "{n} paths printed as {} lines", lines.len());
    for l in &lines {
        assert_eq!(l.split('\t').count(), 6, "a line of {} columns: {l:?}", l.split('\t').count());
    }
    assert!(!lines.iter().any(|l| l.ends_with("\tmade-up")), "a forged line made it into the export");
}

#[test]
fn the_json_facts_stay_one_line_each() {
    let p = std::env::temp_dir().join(format!("facts-{}.jsonl", std::process::id())).to_str().unwrap().to_string();
    let mut f = facts::Facts::create(&p).unwrap();
    for n in NAMES {
        f.put(facts::Fact::create(("c", 1), (12, 0), ext4::Kind::File, 0, 0o644, n));
    }
    f.flush();
    drop(f);
    let text = std::fs::read_to_string(&p).unwrap();
    let _ = std::fs::remove_file(&p);
    assert_eq!(text.lines().count(), NAMES.len());
    assert!(text.lines().all(|l| l.starts_with('{') && l.ends_with('}') && !l.chars().any(|c| (c as u32) < 0x20)));
}
