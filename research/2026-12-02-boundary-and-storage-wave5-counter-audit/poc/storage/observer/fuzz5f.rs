//! Wave 5F's bounded fuzzer for what Wave 3G's fuzzer did not reach: shadow.rs's `apply`,
//! `attribute`, `path`, `paths`, `export` and `reconcile` on hostile transactions, and proc.rs's
//! tap (`on_block`, `commit`) on hostile journal blocks. Built against Wave 3G's files and Wave
//! 5F's patches alike.
//!
//!   fuzz5f TARGET ITERATIONS RNG_SEED MAX_SECONDS        TARGET: shadow | tap
//!
//! Each iteration runs under catch_unwind. The run stops at ITERATIONS or MAX_SECONDS, whichever
//! comes first, and prints what it saw: panics by site, properties broken, the slowest iteration
//! and the most memory live.
//!
//! `shadow`: episodes of 1 to 6 transactions on a copy of the seed's shadow. A transaction logs 1
//! to 3 blocks: an inode table block with one record rewritten (a directory, file, link or freed
//! inode, extents to known, new or absurd blocks, an extent tree of depth 1, inline data), a
//! directory block of 1 to 24 entries (names of any byte and length, inodes of the shadow, its
//! directories, which makes loops, or none), a tree block, or random bytes. Then `attribute` on
//! 1 to 4 random ranges, `path` of 4 inodes, and every 8th iteration `paths`, `export` and
//! `reconcile` with the seed's shadow. Properties: a path starts with `/` or `<`; a path is at
//! most PATH_MAX and 32 bytes; every export line has six columns.
//!
//! `tap`: episodes of 1 to 6 transactions written to the journal of the seed `j-csum.ext4`
//! (checksums v3): a descriptor of 1 to 3 tags (escaped, same-UUID, last), their data blocks made
//! as above, a revoke block now and then, a commit block; each checksum right 85% of the time;
//! sequence numbers near the expected one or anywhere; positions in order, wrapped, or anywhere.
//! Properties: the tap holds no more blocks than the journal has, and no more transaction starts
//! than blocks.

#[path = "common.rs"]
mod common;

use std::alloc::{GlobalAlloc, Layout, System};
use std::collections::BTreeMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use common::*;
use observer_probe::ext4::{BS, Blk};
use observer_probe::facts::Facts;
use observer_probe::jbd2::{self, MAGIC, Txn};
use observer_probe::observer::{Mode, Observer};
use observer_probe::proc::probe::Tap;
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

static PANICS: Mutex<BTreeMap<String, u64>> = Mutex::new(BTreeMap::new());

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
    fn pick<T: Copy>(&mut self, v: &[T]) -> T {
        v[self.below(v.len() as u64) as usize]
    }
}

#[derive(Default)]
struct Tally {
    iters: u64,
    ok: u64,
    refused: u64,
    panics: u64,
    props: u64,
    first_prop: Option<String>,
    max_iter_ms: u128,
    deepest: u64,
}

impl Tally {
    fn prop(&mut self, what: String) {
        self.props += 1;
        self.first_prop.get_or_insert(what);
    }
}

/// What the fuzzer builds blocks from: the seed's inode table blocks, directories, inodes.
struct Known {
    dir_blocks: Vec<u64>,
    dirs: Vec<u32>,
    inos: Vec<u32>,
}

fn known(s: &Shadow) -> Known {
    let mut dir_blocks: Vec<u64> = s.dirs.values().flat_map(|d| d.blocks.iter().copied()).collect();
    dir_blocks.sort();
    let mut dirs: Vec<u32> = s.dirs.keys().copied().collect();
    dirs.sort();
    let mut inos: Vec<u32> = s.inodes.keys().copied().collect();
    inos.sort();
    Known { dir_blocks, dirs, inos }
}

fn name(r: &mut Rng) -> Vec<u8> {
    let len = match r.below(10) {
        0 => 255,
        1 => 1 + r.below(255),
        _ => 1 + r.below(12),
    } as usize;
    (0..len)
        .map(|_| match r.below(12) {
            0 => r.below(256) as u8,
            1 => b'/',
            2 => b'.',
            3 => 0,
            4 => b'\n',
            _ => b'a' + r.below(26) as u8,
        })
        .collect()
}

/// A directory block of entries, their lengths right most of the time.
fn dir_block(r: &mut Rng, k: &Known, inodes_count: u32) -> Vec<u8> {
    let mut b = vec![0u8; BS as usize];
    let n = 1 + r.below(24) as usize;
    let mut o = 0usize;
    for i in 0..n {
        let nm = if r.chance(5) {
            b".".to_vec()
        } else if r.chance(5) {
            b"..".to_vec()
        } else {
            name(r)
        };
        let need = (8 + nm.len()).div_ceil(4) * 4;
        if o + need > BS as usize {
            break;
        }
        let ino = match r.below(6) {
            0 => r.pick(&k.dirs),
            1 | 2 => r.pick(&k.inos),
            3 => 0,
            4 => r.below(inodes_count as u64 + 2) as u32,
            _ => r.next() as u32,
        };
        let last = i + 1 == n || o + need + 12 > BS as usize;
        let rec_len = if last { BS as usize - o } else { need };
        let rec_len = if r.chance(3) { r.below(BS) as usize } else { rec_len };
        put32(&mut b, o, ino);
        put16(&mut b, o + 4, rec_len as u16);
        b[o + 6] = nm.len() as u8;
        b[o + 7] = r.below(8) as u8;
        b[o + 8..o + 8 + nm.len()].copy_from_slice(&nm);
        o += need;
        if last {
            break;
        }
    }
    b
}

/// Extents for an inode or a tree node: to the seed's directory blocks, to `fresh`, or anywhere.
fn extents(r: &mut Rng, k: &Known, fresh: &[u64], n: usize) -> Vec<(u32, u64, u16)> {
    let mut lblk = 0u32;
    let mut out = vec![];
    for _ in 0..n {
        let len = match r.below(8) {
            0 => 32768,
            1 => 1 + r.below(32768) as u16,
            _ => 1 + r.below(8) as u16,
        };
        let p = match r.below(5) {
            0 if !k.dir_blocks.is_empty() => r.pick(&k.dir_blocks),
            1 if !fresh.is_empty() => r.pick(fresh),
            2 => r.next() >> 16,
            _ => r.below(1 << 20),
        };
        out.push((lblk, p, len));
        lblk = if r.chance(5) { r.next() as u32 } else { lblk.wrapping_add(len as u32) };
    }
    out
}

/// An inode table block of `s` with one record rewritten. Returns the block number and bytes.
fn itable_block(r: &mut Rng, s: &Shadow, k: &Known, fresh: &[u64]) -> (u64, Vec<u8>) {
    let ino = match r.below(4) {
        0 => r.pick(&k.dirs),
        1 => r.pick(&k.inos),
        _ => 1 + r.below(s.geo.inodes_count as u64) as u32,
    };
    let (b, o) = s.geo.inode_loc(ino).unwrap();
    let mut blk = s.blocks.get(&b).map(|x| x.to_vec()).unwrap_or(vec![0u8; BS as usize]);
    let any = r.next() as u16;
    let mode = r.pick(&[0x41EDu16, 0x41ED, 0x81A4, 0x81A4, 0xA1FF, 0, any]);
    let ib = if r.chance(15) {
        // An extent tree of depth 1, its leaf a known or new block.
        let leaf = if r.chance(50) && !fresh.is_empty() { r.pick(fresh) } else { r.below(1 << 20) };
        node(60, 1, &[(0, leaf, 0)])
    } else {
        let n = r.below(5) as usize;
        node(60, 0, &extents(r, k, fresh, n))
    };
    let mut rec = inode_rec(mode, &ib);
    put16(&mut rec, 26, r.pick(&[0u16, 1, 1, 2, 65535]));
    put32(&mut rec, 4, r.below(1 << 20) as u32);
    put32(&mut rec, 100, r.below(4) as u32);
    if r.chance(10) {
        let any = r.next() as u32;
        let flags = r.pick(&[0u32, 0x1000_0000, any]);
        put32(&mut rec, 32, flags);
    }
    for _ in 0..r.below(3) {
        let i = r.below(256) as usize;
        rec[i] ^= 1 << r.below(8);
    }
    let n = rec.len().min(s.geo.isize as usize);
    blk[o..o + n].copy_from_slice(&rec[..n]);
    (b, blk)
}

/// 1 to 3 logged blocks for a transaction on `s`.
fn txn_blocks(r: &mut Rng, s: &Shadow, k: &Known) -> Vec<(u64, Vec<u8>)> {
    let fresh: Vec<u64> = (0..4).map(|_| s.geo.blocks_count.saturating_sub(1 + r.below(64))).collect();
    let mut out = vec![];
    for _ in 0..1 + r.below(3) {
        out.push(match r.below(8) {
            0..=3 => itable_block(r, s, k, &fresh),
            4 | 5 => {
                let b = if r.chance(50) && !k.dir_blocks.is_empty() { r.pick(&k.dir_blocks) } else { r.pick(&fresh) };
                (b, dir_block(r, k, s.geo.inodes_count))
            }
            6 => {
                let n = 1 + r.below(8) as usize;
                let ex = extents(r, k, &fresh, n);
                (r.pick(&fresh), node(BS as usize, 0, &ex))
            }
            _ => {
                let mut v = vec![0u8; BS as usize];
                for x in v.iter_mut().step_by(7) {
                    *x = r.next() as u8;
                }
                (if r.chance(90) { r.pick(&fresh) } else { r.next() >> 20 }, v)
            }
        });
    }
    out
}

fn check_paths(s: &Shadow, r: &mut Rng, k: &Known, t: &mut Tally) {
    for _ in 0..4 {
        let ino = if r.chance(50) { r.pick(&k.inos) } else { r.below(s.geo.inodes_count as u64 + 10) as u32 + 1 };
        let p = s.path(ino);
        t.deepest = t.deepest.max(p.iter().filter(|c| **c == b'/').count() as u64);
        if !(p.first() == Some(&b'/') || p.first() == Some(&b'<')) {
            t.prop(format!("path of {ino} starts with {:?}", p.first()));
        }
        if p.len() > 4096 + 32 {
            t.prop(format!("path of {ino}: {} bytes", p.len()));
        }
    }
}

fn fuzz_shadow(iters: u64, seed_n: u64, secs: u64, facts: &mut Facts) -> Tally {
    let disk = gpt_wrap(&seed("clean.ext4"));
    let ov = Overlay::new(&disk);
    let base = Shadow::load(&|o, l| ov.read(o, l), LABEL).unwrap_or_else(|e| panic!("seed: {}", e.0));
    let k = known(&base);
    let mut r = Rng(seed_n | 1);
    let mut t = Tally::default();
    let t_all = Instant::now();
    let mut s = base.clone();
    let mut left_in_episode = 0;
    while t.iters < iters && t_all.elapsed().as_secs() < secs {
        if left_in_episode == 0 {
            s = base.clone();
            left_in_episode = 1 + r.below(6);
        }
        left_in_episode -= 1;
        t.iters += 1;
        let blocks: Vec<(u64, Blk)> = txn_blocks(&mut r, &s, &k).into_iter().map(|(b, v)| (b, blk(v))).collect();
        let txn = Txn { seq: t.iters as u32, start: 1, end: 2, blocks, revoked: vec![], positions: vec![], commit_sec: 0, commit_nsec: 0, checksums: 0 };
        let ranges: Vec<(u8, u64, u64)> = (0..1 + r.below(4))
            .map(|_| {
                let kind = if r.chance(20) { 2 } else { 0 };
                let off = if r.chance(90) { s.part_off + r.below(s.geo.blocks_count + 8) * BS } else { r.next() >> 8 };
                let len = if r.chance(90) { (1 + r.below(64)) * BS } else { 1 + r.below(1 << 20) };
                (kind, off, len)
            })
            .collect();
        let (committed, last) = (r.chance(70), r.chance(10));
        let every8 = t.iters % 8 == 0;
        let t0 = Instant::now();
        let res = catch_unwind(AssertUnwindSafe(|| {
            let applied = s.apply(&txn, facts, ("c", 1));
            s.attribute(&ranges, facts, ("c", 1), committed, last);
            let mut tl = Tally::default();
            check_paths(&s, &mut r, &k, &mut tl);
            if every8 {
                let mut out = vec![];
                s.export(&mut out).unwrap();
                if !String::from_utf8_lossy(&out).lines().all(|l| l.split('\t').count() == 6) {
                    tl.prop("an export line without six columns".into());
                }
                let _ = s.paths();
                Shadow::reconcile(&base, &s, facts, ("k", 1));
            }
            (applied.is_ok(), tl)
        }));
        t.max_iter_ms = t.max_iter_ms.max(t0.elapsed().as_millis());
        match res {
            Ok((ok, tl)) => {
                if ok {
                    t.ok += 1;
                } else {
                    t.refused += 1;
                }
                t.props += tl.props;
                if t.first_prop.is_none() {
                    t.first_prop = tl.first_prop;
                }
                t.deepest = t.deepest.max(tl.deepest);
            }
            Err(_) => {
                t.panics += 1;
                s = base.clone();
                left_in_episode = 0;
            }
        }
    }
    t
}

fn put_be(b: &mut [u8], o: usize, v: u32) {
    b[o..o + 4].copy_from_slice(&v.to_be_bytes());
}

fn fuzz_tap(iters: u64, seed_n: u64, secs: u64, work: &str) -> Tally {
    let disk = gpt_wrap(&seed("j-csum.ext4"));
    let ov = Overlay::new(&disk);
    let base = Shadow::load(&|o, l| ov.read(o, l), LABEL).unwrap_or_else(|e| panic!("seed: {}", e.0));
    let k = known(&base);
    let j = base.jsb.clone();
    let n = BS as usize;
    let disk_path = format!("{work}/tap-disk.raw");
    std::fs::write(&disk_path, &disk).unwrap();
    let mut r = Rng(seed_n | 1);
    let mut t = Tally::default();
    let t_all = Instant::now();
    let (mut applied, mut rejected, mut gaps) = (0u64, 0u64, 0u64);
    while t.iters < iters && t_all.elapsed().as_secs() < secs {
        t.iters += 1;
        let obs = Arc::new(Observer::new(Mode::Tap, &disk_path, disk.len() as u64, vec![], 16).unwrap());
        let f = Facts::create("/dev/null").unwrap();
        let mut tap = Tap::new(obs, base.clone(), f, "/dev/null");
        let mut seq = j.sequence;
        let mut pos = if r.chance(80) { j.first } else { j.first + r.below((j.maxlen - j.first) as u64) as u32 };
        let mut blocks: Vec<(u32, Vec<u8>)> = vec![];
        for _ in 0..1 + r.below(6) {
            if r.chance(10) {
                seq = if r.chance(50) { r.next() as u32 } else { seq.wrapping_add(r.below(5) as u32).wrapping_sub(2) };
            }
            // A descriptor and its data blocks.
            let data = txn_blocks(&mut r, &base, &k);
            let mut d = jblock(1, seq);
            let mut o = 12;
            let mut datas = vec![];
            let count = data.len();
            for (i, (blocknr, mut bytes)) in data.into_iter().enumerate() {
                let last = i + 1 == count || r.chance(20);
                let mut flags = 0u32;
                if bytes[0..4] == MAGIC.to_be_bytes() || r.chance(5) {
                    flags |= 1;
                    bytes[0..4].copy_from_slice(&[0; 4]);
                }
                if i > 0 && r.chance(70) {
                    flags |= 2;
                }
                if last {
                    flags |= 8;
                }
                let want = jbd2::raw_crc(jbd2::raw_crc(j.seed, &seq.to_be_bytes()), &bytes);
                let csum = if r.chance(85) { want } else { r.next() as u32 };
                put_be(&mut d, o, blocknr as u32);
                put_be(&mut d, o + 4, flags);
                put_be(&mut d, o + 8, (blocknr >> 32) as u32);
                put_be(&mut d, o + 12, csum);
                o += 16;
                if flags & 2 == 0 {
                    o += 16;
                }
                datas.push(bytes);
                if last {
                    break;
                }
            }
            let c = jbd2::raw_crc(jbd2::raw_crc(j.seed, &d[..n - 4]), &[0; 4]);
            let c = if r.chance(85) { c } else { r.next() as u32 };
            put_be(&mut d, n - 4, c);
            blocks.push((pos, d));
            pos = j.next(pos);
            for dd in datas {
                blocks.push((pos, dd));
                pos = j.next(pos);
            }
            if r.chance(15) {
                let mut rv = jblock(5, seq);
                let w = if j.is64 { 8 } else { 4 };
                let len = 16 + w * r.below(8) as usize;
                put_be(&mut rv, 12, len as u32);
                let c = jbd2::raw_crc(jbd2::raw_crc(j.seed, &rv[..n - 4]), &[0; 4]);
                let c = if r.chance(85) { c } else { r.next() as u32 };
                put_be(&mut rv, n - 4, c);
                blocks.push((pos, rv));
                pos = j.next(pos);
            }
            let mut cb = jblock(2, seq);
            let nsec = r.next() as u32;
            put_be(&mut cb, 0x38, nsec);
            let c = jbd2::raw_crc(jbd2::raw_crc(jbd2::raw_crc(j.seed, &cb[..16]), &[0; 4]), &cb[20..]);
            let c = if r.chance(85) { c } else { r.next() as u32 };
            put_be(&mut cb, 16, c);
            blocks.push((pos, cb));
            pos = j.next(pos);
            seq = seq.wrapping_add(1);
            if r.chance(10) {
                pos = j.first + r.below((j.maxlen - j.first) as u64) as u32;
            }
        }
        // Delivered in order, or with two blocks swapped, or some given twice.
        if r.chance(15) && blocks.len() > 1 {
            let (a, b) = (r.below(blocks.len() as u64) as usize, r.below(blocks.len() as u64) as usize);
            blocks.swap(a, b);
        }
        let again: Vec<bool> = blocks.iter().map(|_| r.chance(3)).collect();
        let t0 = Instant::now();
        let res = catch_unwind(AssertUnwindSafe(|| {
            for ((p, b), twice) in blocks.iter().zip(&again) {
                tap.block(*p, b);
                if *twice {
                    tap.block(*p, b);
                }
            }
        }));
        t.max_iter_ms = t.max_iter_ms.max(t0.elapsed().as_millis());
        match res {
            Ok(()) => {
                let (txns, rej, g) = tap.counts();
                applied += txns;
                rejected += rej;
                gaps += g;
                if txns > 0 {
                    t.ok += 1;
                } else {
                    t.refused += 1;
                }
                let (held, starts) = tap.held();
                if held > (j.maxlen - j.first) as usize {
                    t.prop(format!("{held} journal blocks held, the journal has {}", j.maxlen - j.first));
                }
                if starts > held || !tap.starts_consistent() {
                    t.prop(format!("{starts} transaction starts held for {held} blocks"));
                }
            }
            Err(_) => t.panics += 1,
        }
    }
    println!("       tap: {applied} transactions applied, {rejected} commit blocks rejected, {gaps} gaps over the run");
    t
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let target = a.get(1).map(String::as_str).unwrap_or("shadow").to_string();
    let iters: u64 = a.get(2).and_then(|x| x.parse().ok()).unwrap_or(10_000);
    let seed_n: u64 = a.get(3).and_then(|x| x.parse().ok()).unwrap_or(20261202);
    let secs: u64 = a.get(4).and_then(|x| x.parse().ok()).unwrap_or(60);
    let work = std::env::var("WORK").unwrap_or_else(|_| "/tmp".into());
    std::panic::set_hook(Box::new(|info| {
        let site = info.location().map(|l| format!("{}:{}", l.file(), l.line())).unwrap_or_default();
        let msg = info
            .payload()
            .downcast_ref::<String>()
            .cloned()
            .or_else(|| info.payload().downcast_ref::<&str>().map(|s| s.to_string()))
            .unwrap_or_default();
        let msg: String = msg.chars().map(|c| if c.is_ascii_digit() { '#' } else { c }).collect();
        *PANICS.lock().unwrap().entry(format!("{site} {msg}")).or_default() += 1;
    }));
    let t0 = Instant::now();
    let t = match target.as_str() {
        "shadow" => {
            let mut f = Facts::create("/dev/null").unwrap();
            fuzz_shadow(iters, seed_n, secs, &mut f)
        }
        "tap" => fuzz_tap(iters, seed_n, secs, &work),
        other => panic!("no target {other}"),
    };
    println!(
        "{target:6} iters {:>8} ok {:>8} refused {:>8} panics {} props {} max_iter_ms {} deepest_path {} peak_mib {} secs {:.1}",
        t.iters,
        t.ok,
        t.refused,
        t.panics,
        t.props,
        t.max_iter_ms,
        t.deepest,
        PEAK.load(Relaxed) >> 20,
        t0.elapsed().as_secs_f64()
    );
    if let Some(p) = t.first_prop {
        println!("       first prop: {p}");
    }
    let panics = PANICS.lock().unwrap();
    println!("       distinct panic sites {}", panics.len());
    for (k, v) in panics.iter() {
        println!("       panic x{v}: {k}");
    }
}
