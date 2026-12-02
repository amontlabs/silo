//! Replays a dm-log-writes log of a real Linux kernel's writes to a disk through the jbd2 tap of
//! research/2026-11-29-jbd2-benchmark, in the order the device received them, the way libkrun's
//! block worker hands them to the tap: the hook before each write, the write onto the disk, then
//! the written bytes. At the end it prints the tap's counters and writes its listing of the
//! filesystem.
//!
//!     replay START_IMG LOG OUT_DIR GPT_LABEL
//!
//! Built as `src/main.rs` of a copy of the observer crate, beside its modules (bench.rs left out)
//! and with `krun_stub.rs` standing for libkrun's hook trait.

#[allow(dead_code)]
mod ext4;
#[allow(dead_code)]
mod facts;
#[allow(dead_code)]
mod jbd2;
#[allow(dead_code)]
mod observer;
#[allow(dead_code)]
mod proc;
#[allow(dead_code)]
mod shadow;

use std::os::unix::fs::FileExt;
use std::sync::{Arc, mpsc};

use krun::{BlockChangeKind, BlockWriteHook};

const MAGIC: u64 = 0x6a736677736872;
const FLUSH: u64 = 1;
const DISCARD: u64 = 4;
const MARK: u64 = 8;

fn ask(tx: &mpsc::Sender<proc::Cmd>, f: impl FnOnce(mpsc::Sender<String>) -> proc::Cmd) -> String {
    let (rtx, rrx) = mpsc::channel();
    tx.send(f(rtx)).unwrap();
    rrx.recv().unwrap()
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let (start, log, out, label) = (&a[1], &a[2], &a[3], &a[4]);
    std::fs::create_dir_all(out).unwrap();
    let disk_path = format!("{out}/disk.img");
    // A sparse copy of the starting disk: only its non-zero MiBs are written.
    let src = std::fs::File::open(start).unwrap();
    let disk_len = src.metadata().unwrap().len();
    let disk = std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(true).open(&disk_path).unwrap();
    disk.set_len(disk_len).unwrap();
    let mut chunk = vec![0u8; 1 << 20];
    let mut at0 = 0u64;
    while at0 < disk_len {
        let n = chunk.len().min((disk_len - at0) as usize);
        src.read_exact_at(&mut chunk[..n], at0).unwrap();
        if chunk[..n].iter().any(|b| *b != 0) {
            disk.write_all_at(&chunk[..n], at0).unwrap();
        }
        at0 += n as u64;
    }
    let read = |off: u64, n: usize| {
        let mut b = vec![0u8; n];
        disk.read_exact_at(&mut b, off).unwrap();
        b
    };
    let sh = shadow::Shadow::load(&read, label).unwrap_or_else(|e| panic!("shadow: {}", e.0));
    let mut jranges = vec![];
    let mut pos = 0u32;
    for (s, l) in &sh.journal {
        jranges.push((sh.part_off + s * ext4::BS, l * ext4::BS, pos));
        pos += *l as u32;
    }
    eprintln!("replay: shadow of {} inodes; journal {:?} at disk byte {}", sh.inodes.len(), sh.journal, sh.part_off);
    let o = Arc::new(observer::Observer::new(observer::Mode::Tap, &disk_path, disk_len, jranges, 16384).unwrap());
    let (tx, rx) = mpsc::channel();
    let setup = proc::Setup {
        obs: o.clone(),
        sh,
        facts: facts::Facts::create(&format!("{out}/facts.jsonl")).unwrap(),
        commits_path: format!("{out}/commits.tsv"),
        disk_path: disk_path.clone(),
        label: label.clone(),
        mark_ms: 5000,
    };
    std::thread::spawn(move || proc::run(setup, rx));

    let l = std::fs::File::open(log).unwrap();
    let mut sup = [0u8; 32];
    l.read_exact_at(&mut sup, 0).unwrap();
    let u64at = |b: &[u8], o: usize| u64::from_le_bytes(b[o..o + 8].try_into().unwrap());
    assert_eq!(u64at(&sup, 0), MAGIC, "not a dm-log-writes log");
    let n = u64at(&sup, 16);
    let ss = u32::from_le_bytes(sup[24..28].try_into().unwrap()) as u64;
    let mut at = ss;
    let (mut writes, mut bytes, mut asked) = (0u64, 0u64, 0u64);
    for _ in 0..n {
        let mut e = vec![0u8; ss as usize];
        l.read_exact_at(&mut e, at).unwrap();
        at += ss;
        let (sector, nsec, flags, dlen) = (u64at(&e, 0), u64at(&e, 8), u64at(&e, 16), u64at(&e, 24));
        if flags & MARK != 0 {
            let text = String::from_utf8_lossy(&e[32..32 + dlen as usize]).to_string();
            ask(&tx, |r| proc::Cmd::Drain(false, r));
            ask(&tx, |r| proc::Cmd::Label(text, r));
            continue;
        }
        let (off, len) = (sector * 512, nsec * 512);
        if flags & DISCARD != 0 {
            o.before_write(BlockChangeKind::Discard, off, len).unwrap();
            continue;
        }
        if len == 0 {
            let _ = flags & FLUSH;
            continue;
        }
        let mut data = vec![0u8; len as usize];
        l.read_exact_at(&mut data, at).unwrap();
        at += len.div_ceil(ss) * ss;
        let want = o.before_write(BlockChangeKind::Write, off, len).unwrap();
        disk.write_all_at(&data, off).unwrap();
        if want {
            o.written(off, &data);
            asked += 1;
            ask(&tx, |r| proc::Cmd::Drain(false, r));
        }
        writes += 1;
        bytes += len;
    }
    let last = ask(&tx, |r| proc::Cmd::Drain(true, r));
    let listing = format!("{out}/tap-listing.tsv");
    let snap = ask(&tx, |r| proc::Cmd::Snapshot(listing.clone(), r));
    let stats = ask(&tx, proc::Cmd::Stats);
    println!("replayed {writes} writes ({bytes} bytes), {asked} handed to the tap; next sequence and mark: {last}");
    println!("tap listing: {snap}");
    println!("tap stats: {stats}");
}
