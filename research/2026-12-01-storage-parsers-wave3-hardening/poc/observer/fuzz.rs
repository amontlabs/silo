//! A bounded mutation fuzzer for the observer's ext4, jbd2, facts and shadow code, built against
//! the original files and the hardened ones alike. Seeds are real images from mkfs.ext4 1.47.2
//! and debugfs (seeds/), wrapped in a GPT. Each target runs a fixed number of iterations under
//! catch_unwind; every reader the parsers are given counts its calls and stops at a cap, so an
//! unbounded walk shows as a "cap" event instead of a hang. A watchdog ends the run on an
//! iteration over 10 s (hang) or on more than 4 GiB live (OOM), naming the input.
//!
//!   fuzz ITERS_PER_TARGET RNG_SEED [targets...]     targets: sb ext dir jbd show load

#[path = "common.rs"]
mod common;

use std::alloc::{GlobalAlloc, Layout, System};
use std::collections::BTreeMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering::Relaxed};
use std::time::Instant;

use common::*;
use observer_probe::ext4::{self, BS, Blk, Geo, Inode, R, Refused};
use observer_probe::facts;
use observer_probe::jbd2::{self, JSuper, Parse};
use observer_probe::shadow::Shadow;

struct Counting;
static LIVE: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, l: Layout) -> *mut u8 {
        let p = unsafe { System.alloc(l) };
        if !p.is_null() {
            let n = LIVE.fetch_add(l.size(), Relaxed) + l.size();
            PEAK.fetch_max(n, Relaxed);
        }
        p
    }
    unsafe fn dealloc(&self, p: *mut u8, l: Layout) {
        unsafe { System.dealloc(p, l) };
        LIVE.fetch_sub(l.size(), Relaxed);
    }
    unsafe fn realloc(&self, p: *mut u8, l: Layout, n: usize) -> *mut u8 {
        let q = unsafe { System.realloc(p, l, n) };
        if !q.is_null() {
            LIVE.fetch_sub(l.size(), Relaxed);
            let v = LIVE.fetch_add(n, Relaxed) + n;
            PEAK.fetch_max(v, Relaxed);
        }
        q
    }
}
#[global_allocator]
static A: Counting = Counting;

static READS: AtomicU64 = AtomicU64::new(0);
static ITER_START_MS: AtomicU64 = AtomicU64::new(0);
static CURRENT: Mutex<String> = Mutex::new(String::new());
static PANICS: Mutex<BTreeMap<String, u64>> = Mutex::new(BTreeMap::new());
const HANG_MS: u64 = 10_000;
const OOM: usize = 4 << 30;

fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64
}

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
    fn below(&mut self, n: u64) -> u64 {
        if n == 0 { 0 } else { self.next() % n }
    }
    fn chance(&mut self, pct: u64) -> bool {
        self.below(100) < pct
    }
}

const INTERESTING: &[u64] = &[
    0, 1, 2, 3, 4, 7, 8, 11, 12, 16, 60, 64, 100, 127, 128, 255, 256, 340, 1023, 1024, 4095, 4096, 4097, 8191, 8192,
    32767, 32768, 32769, 65535, 65536, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFF0, 0xFFFF_FFFF, 0x1_0000_0000,
    u64::MAX / 512, u64::MAX - 1, u64::MAX,
];

/// Mutates `b` in place, 1 to 4 times: a byte, a bit, an interesting number of 1, 2, 4 or 8 bytes
/// (either endianness), or a copy from elsewhere in it.
fn mutate(r: &mut Rng, b: &mut [u8]) -> String {
    let mut log = String::new();
    if b.is_empty() {
        return log;
    }
    for _ in 0..1 + r.below(4) {
        let o = r.below(b.len() as u64) as usize;
        match r.below(5) {
            0 => {
                b[o] = r.next() as u8;
                log += &format!("byte@{o} ");
            }
            1 => {
                b[o] ^= 1 << r.below(8);
                log += &format!("bit@{o} ");
            }
            2 | 3 => {
                let w = [1usize, 2, 4, 8][r.below(4) as usize];
                let o = o.min(b.len().saturating_sub(w));
                let v = if r.chance(70) { INTERESTING[r.below(INTERESTING.len() as u64) as usize] } else { r.next() };
                let n = w.min(b.len() - o);
                if r.chance(50) {
                    b[o..o + n].copy_from_slice(&v.to_le_bytes()[..n]);
                } else {
                    b[o..o + n].copy_from_slice(&v.to_be_bytes()[8 - n..]);
                }
                log += &format!("u{}@{o}={v:#x} ", w * 8);
            }
            _ => {
                let n = 1 + r.below(16) as usize;
                let s = r.below(b.len() as u64) as usize;
                let n = n.min(b.len() - s).min(b.len() - o);
                b.copy_within(s..s + n, o);
                log += &format!("copy{n}@{s}->{o} ");
            }
        }
    }
    log
}

#[derive(Default)]
struct Tally {
    iters: u64,
    ok: u64,
    refused: u64,
    panics: u64,
    caps: u64,
    props: u64,
    max_ms: u64,
    max_reads: u64,
    first_cap: Option<String>,
    first_prop: Option<String>,
}

enum Outcome {
    Ok,
    Refused,
    /// A reader's cap was hit: the parser kept reading past any bound a disk this size allows.
    Cap,
    /// A property of the output failed (a name making a line or a column, a control byte).
    Prop(String),
}

fn run(t: &mut Tally, desc: String, f: impl FnOnce() -> Outcome) {
    *CURRENT.lock().unwrap() = desc;
    ITER_START_MS.store(now_ms(), Relaxed);
    let s = Instant::now();
    let r = catch_unwind(AssertUnwindSafe(f));
    ITER_START_MS.store(0, Relaxed);
    t.iters += 1;
    t.max_ms = t.max_ms.max(s.elapsed().as_millis() as u64);
    match r {
        Err(_) => t.panics += 1,
        Ok(Outcome::Ok) => t.ok += 1,
        Ok(Outcome::Refused) => t.refused += 1,
        Ok(Outcome::Cap) => {
            t.caps += 1;
            t.first_cap.get_or_insert_with(|| CURRENT.lock().unwrap().clone());
        }
        Ok(Outcome::Prop(why)) => {
            t.props += 1;
            t.first_prop.get_or_insert_with(|| format!("{why}: {}", CURRENT.lock().unwrap()));
        }
    }
}

fn of<T>(r: &R<T>, cap_hit: bool) -> Outcome {
    if cap_hit {
        Outcome::Cap
    } else if r.is_ok() {
        Outcome::Ok
    } else {
        Outcome::Refused
    }
}

struct Seeds {
    disks: Vec<(&'static str, Vec<u8>)>,
    part_blocks: u64,
    /// From a load of the unmutated clean seed: inode-table, directory and tree blocks; and
    /// where each seed's journal starts.
    itable: Vec<u64>,
    dir_blocks: Vec<u64>,
    tree_blocks: Vec<u64>,
    journals: Vec<u64>,
}

fn seeds() -> Seeds {
    let disks: Vec<(&'static str, Vec<u8>)> =
        ["clean.ext4", "j-csum.ext4", "j-nocsum.ext4"].iter().map(|n| (*n, gpt_wrap(&seed(n)))).collect();
    let part_blocks = seed("clean.ext4").len() as u64 / BS;
    let ov = Overlay::new(&disks[0].1);
    let sh = Shadow::load(&|o, l| ov.read(o, l), LABEL).unwrap_or_else(|e| panic!("clean seed: {}", e.0));
    let itable: Vec<u64> = (0..16).map(|k| sh.geo.itable[0] + k).collect();
    let mut dir_blocks: Vec<u64> = sh.dirs.values().flat_map(|d| d.blocks.clone()).collect();
    dir_blocks.sort();
    let mut tree_blocks: Vec<u64> = sh.inodes.values().flat_map(|n| n.tree.clone()).collect();
    tree_blocks.sort();
    let journals = disks.iter().map(|(_, d)| journal_block(d)).collect();
    Seeds { disks, part_blocks, itable, dir_blocks, tree_blocks, journals }
}

fn t_sb(r: &mut Rng, s: &Seeds, t: &mut Tally) {
    let d = &s.disks[r.below(s.disks.len() as u64) as usize].1;
    let mut ov = Overlay::new(d);
    let mut sb = ov.read(fs_off(0) + 1024, 1024);
    let mut gdt = ov.read(fs_off(1), BS as usize);
    let mut log = String::new();
    if r.chance(70) {
        log += &format!("sb[{}] ", mutate(r, &mut sb));
    }
    if r.chance(50) {
        log += &format!("gdt[{}] ", mutate(r, &mut gdt[..256]));
    }
    ov.put(fs_off(1), &gdt);
    let probe = r.below(1 << 20);
    let calls = std::cell::Cell::new(0u64);
    run(t, format!("sb {log}"), || {
        let mut rd = |b: u64| -> R<Blk> {
            calls.set(calls.get() + 1);
            if calls.get() > 200_000 {
                return Err(Refused("cap".into()));
            }
            if b >= s.part_blocks {
                return Err(Refused("past-end".into()));
            }
            Ok(blk(ov.read(fs_off(b), BS as usize)))
        };
        let g = Geo::parse(&sb, &mut rd);
        let cap = calls.get() > 200_000;
        if let Ok(g) = &g {
            // The inode numbers Shadow::load and apply ask for: the root, the journal's and the
            // orphan file's, each as the superblock names it.
            let sbu = |o: usize| u32::from_le_bytes(sb[o..o + 4].try_into().unwrap());
            for ino in [2, sbu(0xE0), sbu(0x280)] {
                let _ = format!("{:?}", g.inode_loc(ino));
            }
            let _ = g.static_meta();
            let _ = g.itable_block(probe);
        }
        of(&g, cap)
    });
    t.max_reads = t.max_reads.max(calls.get());
}

fn t_ext(r: &mut Rng, s: &Seeds, t: &mut Tally) {
    let mut bl = Blocks::new(20_000);
    let mut log = String::new();
    let root: Vec<u8>;
    if r.chance(50) {
        // A real inode of the clean seed with the seed's tree blocks, then mutated.
        let d = &s.disks[0].1;
        let ino = 11 + r.below(60) as u32;
        let o = inode_off(d, ino) as usize;
        let mut rec = d[o..o + 256].to_vec();
        for &tb in &s.tree_blocks {
            let mut b = d[fs_off(tb) as usize..(fs_off(tb) + BS) as usize].to_vec();
            if r.chance(30) {
                log += &format!("tree{tb}[{}] ", mutate(r, &mut b[..512]));
            }
            bl.map.insert(tb, blk(b));
        }
        log += &format!("ino{ino}[{}] ", mutate(r, &mut rec[40..100]));
        root = rec;
    } else {
        // A made-up tree in layers: each index entry points to a block of the layer below, so
        // children are shared (a DAG) as often as not; now and then one points back up (a loop).
        let h = 1 + r.below(4);
        let mut layers: Vec<Vec<u64>> = vec![];
        let mut id = 100u64;
        for _ in 0..h {
            let w = 1 + r.below(2);
            layers.push((id..id + w).collect());
            id += w;
        }
        // layers[0] is depth h-1 (just under the root), layers[h-1] is the leaves.
        for (li, layer) in layers.iter().enumerate() {
            let depth = (h - 1 - li as u64) as u16;
            for &bid in layer {
                let n = if r.chance(50) { 170 + r.below(171) } else { 1 + r.below(6) } as usize;
                // One node in ten has one entry pointing back up (a loop).
                let back = if r.chance(10) { Some(r.below(n as u64) as usize) } else { None };
                let entries: Vec<(u32, u64, u16)> = (0..n)
                    .map(|i| {
                        let p = if depth == 0 {
                            r.below(10_000)
                        } else if back == Some(i) {
                            layers[r.below(li as u64 + 1) as usize][0]
                        } else {
                            let below = &layers[li + 1];
                            below[r.below(below.len() as u64) as usize]
                        };
                        (if r.chance(90) { i as u32 * 40_000 } else { r.next() as u32 }, p, 1 + r.below(32_768) as u16)
                    })
                    .collect();
                let mut b = node(4096, depth, &entries);
                if r.chance(20) {
                    log += &format!("n{bid}[{}] ", mutate(r, &mut b[..64]));
                }
                bl.map.insert(bid, blk(b));
            }
        }
        let n = 1 + r.below(4) as usize;
        let entries: Vec<(u32, u64, u16)> = (0..n).map(|i| (i as u32, layers[0][r.below(layers[0].len() as u64) as usize], 1)).collect();
        let mut ib = node(60, h as u16, &entries);
        if r.chance(20) {
            log += &format!("root[{}] ", mutate(r, &mut ib));
        }
        root = inode_rec(if r.chance(80) { 0x81A4 } else { 0x41ED }, &ib);
        log += &format!("made-up tree of height {h} ");
    }
    run(t, format!("ext {log}"), || {
        let ino = Inode::parse(&root);
        let (mut out, mut tree) = (vec![], vec![]);
        let e = ext4::extents(&ino, &mut |b| bl.get(b), &mut out, &mut tree);
        of(&e, bl.calls > bl.cap || out.len() > 4_000_000)
    });
    t.max_reads = t.max_reads.max(bl.calls);
}

fn t_dir(r: &mut Rng, s: &Seeds, t: &mut Tally) {
    let d = &s.disks[0].1;
    let b = s.dir_blocks[r.below(s.dir_blocks.len() as u64) as usize];
    let mut data = d[fs_off(b) as usize..(fs_off(b) + BS) as usize].to_vec();
    let log = mutate(r, &mut data[..256]);
    run(t, format!("dir {b} {log}"), || {
        let mut es = vec![];
        let x = ext4::dir_entries(&data, &mut es);
        of(&x, false)
    });
}

fn t_jbd(r: &mut Rng, s: &Seeds, t: &mut Tally) {
    let i = 1 + r.below(2) as usize;
    let (d, jb) = (&s.disks[i].1, s.journals[i]);
    let mut blocks: Vec<Vec<u8>> = (0..16).map(|p| d[fs_off(jb + p) as usize..(fs_off(jb + p) + BS) as usize].to_vec()).collect();
    let mut log = format!("{} ", s.disks[i].0);
    for _ in 0..1 + r.below(3) {
        let p = r.below(9) as usize;
        let lim = if r.chance(50) { 64 } else { BS as usize };
        log += &format!("p{p}[{}] ", mutate(r, &mut blocks[p][..lim]));
    }
    let (start_kind, seq_kind) = (r.below(10), r.below(10));
    run(t, format!("jbd {log} start{start_kind} seq{seq_kind}"), || {
        let j = match JSuper::parse(&blocks[0]) {
            Ok(j) => j,
            Err(_) => return Outcome::Refused,
        };
        let start = match start_kind {
            0..=5 => j.start,
            6 => 1 + (j.start % 15),
            7 => j.maxlen.wrapping_sub(1),
            8 => j.maxlen,
            _ => u32::MAX,
        };
        let seq = match seq_kind {
            0..=6 => j.sequence,
            7 => j.sequence.wrapping_add(1),
            8 => j.sequence.wrapping_sub(1),
            _ => u32::MAX,
        };
        let mut calls = 0u64;
        let p = jbd2::parse_txn(
            &j,
            &mut |p| {
                calls += 1;
                // The tap's reader: positions past the journal map to nothing.
                if calls > 200_000 || p >= j.maxlen.min(1024) {
                    return None;
                }
                Some(blk(blocks.get(p as usize).cloned().unwrap_or_else(|| vec![0u8; BS as usize])))
            },
            start,
            seq,
        );
        READS.store(calls, Relaxed);
        if calls > 200_000 {
            return Outcome::Cap;
        }
        match p {
            Parse::Done(_) => Outcome::Ok,
            _ => Outcome::Refused,
        }
    });
    t.max_reads = t.max_reads.max(READS.swap(0, Relaxed));
}

fn t_show(r: &mut Rng, _s: &Seeds, t: &mut Tally) {
    let n = r.below(40) as usize;
    let name: Vec<u8> = (0..n)
        .map(|_| match r.below(6) {
            0 => r.below(0x20) as u8,
            1 => b"\\x7f\t\n"[r.below(6) as usize],
            2 => 0x80 + r.below(0x80) as u8,
            _ => b'a' + r.below(26) as u8,
        })
        .collect();
    let mut other = name.clone();
    if !other.is_empty() {
        let k = r.below(other.len() as u64) as usize;
        other[k] = other[k].wrapping_add(1 + r.below(255) as u8);
    }
    run(t, format!("show {name:?}"), || {
        let a = facts::show(&name);
        if a.iter().any(|&c| c < 0x20 || c == 0x7f) {
            return Outcome::Prop("control byte in a shown name".into());
        }
        if name != other && a == facts::show(&other) {
            return Outcome::Prop("two names shown the same".into());
        }
        Outcome::Ok
    });
}

fn t_load(r: &mut Rng, s: &Seeds, t: &mut Tally) {
    let i = r.below(s.disks.len() as u64) as usize;
    let mut ov = Overlay::new(&s.disks[i].1);
    let mut log = format!("{} ", s.disks[i].0);
    for _ in 0..1 + r.below(3) {
        let (what, b, lim) = match r.below(7) {
            0 => ("sb", 0, 2048),
            1 => ("gdt", 1, 128),
            2 | 3 => ("itable", s.itable[r.below(s.itable.len() as u64) as usize], BS as usize),
            4 => ("dir", s.dir_blocks[r.below(s.dir_blocks.len() as u64) as usize], 512),
            5 if !s.tree_blocks.is_empty() => ("tree", s.tree_blocks[r.below(s.tree_blocks.len() as u64) as usize], 512),
            _ => ("journal", s.journals[i] + r.below(8), 128),
        };
        let mut data = ov.read(fs_off(b), BS as usize);
        let m = mutate(r, &mut data[..lim]);
        log += &format!("{what}{b}[{m}] ");
        ov.put(fs_off(b), &data);
    }
    let calls = std::cell::Cell::new(0u64);
    run(t, format!("load {log}"), || {
        let read = |o: u64, l: usize| {
            calls.set(calls.get() + 1);
            ov.read(o, l)
        };
        let sh = Shadow::load(&read, LABEL);
        READS.store(calls.get(), Relaxed);
        if calls.get() > 400_000 {
            return Outcome::Cap;
        }
        match sh {
            Err(_) => Outcome::Refused,
            Ok(sh) => {
                let mut out = vec![];
                let n = sh.export(&mut out).unwrap();
                let _ = sh.paths();
                let text = String::from_utf8_lossy(&out);
                if text.lines().count() != n || text.lines().any(|l| l.split('\t').count() != 6) {
                    return Outcome::Prop("export: a name made a line or a column".into());
                }
                Outcome::Ok
            }
        }
    });
    t.max_reads = t.max_reads.max(READS.swap(0, Relaxed));
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let iters: u64 = a.get(1).and_then(|x| x.parse().ok()).unwrap_or(1000);
    let rseed: u64 = a.get(2).and_then(|x| x.parse().ok()).unwrap_or(1);
    let all = ["sb", "ext", "dir", "jbd", "show", "load"];
    let targets: Vec<String> = if a.len() > 3 { a[3..].to_vec() } else { all.iter().map(|s| s.to_string()).collect() };
    std::panic::set_hook(Box::new(|info| {
        let loc = info.location().map(|l| format!("{}:{}", l.file(), l.line())).unwrap_or_default();
        let p = info.payload();
        let msg = p.downcast_ref::<String>().cloned().or_else(|| p.downcast_ref::<&str>().map(|s| s.to_string())).unwrap_or_default();
        // One key per site and kind of message: the numbers in it vary with the input.
        let msg: String = msg.chars().take(60).map(|c| if c.is_ascii_digit() { '#' } else { c }).collect();
        let mut msg = msg;
        while msg.contains("##") {
            msg = msg.replace("##", "#");
        }
        if let Ok(mut m) = PANICS.try_lock() {
            *m.entry(format!("{loc} {msg}")).or_default() += 1;
        }
    }));
    std::thread::spawn(|| loop {
        std::thread::sleep(std::time::Duration::from_millis(200));
        let st = ITER_START_MS.load(Relaxed);
        let live = LIVE.load(Relaxed);
        if (st != 0 && now_ms().saturating_sub(st) > HANG_MS) || live > OOM {
            let what = if live > OOM { format!("OOM: {} MiB live", live >> 20) } else { format!("HANG: one iteration over {HANG_MS} ms") };
            eprintln!("{what}; input: {}", CURRENT.try_lock().map(|c| c.clone()).unwrap_or_default());
            println!("ABORTED {what}");
            std::process::exit(3);
        }
    });
    let s = seeds();
    let mut r = Rng(rseed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
    let t0 = Instant::now();
    let mut total = 0;
    for name in &targets {
        let mut t = Tally::default();
        let ts = Instant::now();
        PEAK.store(LIVE.load(Relaxed), Relaxed);
        let f: fn(&mut Rng, &Seeds, &mut Tally) = match name.as_str() {
            "sb" => t_sb,
            "ext" => t_ext,
            "dir" => t_dir,
            "jbd" => t_jbd,
            "show" => t_show,
            "load" => t_load,
            _ => panic!("unknown target {name}"),
        };
        let n = if name == "load" { iters / 10 } else { iters };
        for _ in 0..n {
            f(&mut r, &s, &mut t);
        }
        total += t.iters;
        println!(
            "{name:5} iters {:8} ok {:8} refused {:8} panics {:7} caps {:6} props {:7} max_reads {:6} max_iter_ms {:5} peak_mib {:5} secs {:.1}",
            t.iters,
            t.ok,
            t.refused,
            t.panics,
            t.caps,
            t.props,
            t.max_reads,
            t.max_ms,
            PEAK.load(Relaxed) >> 20,
            ts.elapsed().as_secs_f64()
        );
        if let Some(c) = t.first_cap {
            println!("      first cap: {}", c.chars().take(200).collect::<String>());
        }
        if let Some(p) = t.first_prop {
            println!("      first prop: {}", p.chars().take(200).collect::<String>());
        }
    }
    let p = PANICS.lock().unwrap();
    println!("total iterations {total} in {:.1} s; distinct panic sites {}", t0.elapsed().as_secs_f64(), p.len());
    for (k, v) in p.iter() {
        println!("  panic x{v}: {k}");
    }
}
