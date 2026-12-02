//! Reproducers for Wave 2C's findings on delta.rs (2026-11-30-apfs-checkpoints-durability), run
//! unchanged against the original file and against the hardened one. Each test plays libkrun:
//! the hook first, then the change lands in disk.raw (through the shim, so a power cut can undo
//! what was not flushed), with the engine's requests as `main.rs` handles them.

use std::io;
use std::os::unix::fs::FileExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, Ordering};

use delta_probe::delta::{BS, Delta, Open, restore};
use delta_probe::shimfs::{self, Crash, Ev};
use krun::{BlockChangeKind as K, BlockWriteHook};

static N: AtomicU32 = AtomicU32::new(0);

struct T {
    dir: PathBuf,
}

impl T {
    fn new(name: &str) -> T {
        shimfs::reset();
        let base = std::env::var("WORK").map(PathBuf::from).unwrap_or_else(|_| std::env::temp_dir());
        let dir = base.join(format!("{name}-{}-{}", std::process::id(), N.fetch_add(1, Ordering::Relaxed)));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        T { dir }
    }
    fn p(&self, f: &str) -> String {
        self.dir.join(f).to_str().unwrap().to_string()
    }
    fn d(&self) -> String {
        self.dir.to_str().unwrap().to_string()
    }
    /// disk.raw with block i filled with `fill(i)`; block 0 stands for the partition table.
    fn disk(&self, len: u64, fill: impl Fn(u64) -> u8) {
        let mut v = vec![0u8; len as usize];
        for (i, c) in v.chunks_mut(BS as usize).enumerate() {
            c.fill(fill(i as u64));
        }
        std::fs::write(self.p("disk.raw"), &v).unwrap();
    }
    fn image(&self) -> Vec<u8> {
        std::fs::read(self.p("disk.raw")).unwrap()
    }
    /// libkrun's pwrite of a change, after the hook let it through.
    fn land(&self, off: u64, bytes: &[u8]) {
        let f = shimfs::OpenOptions::new().write(true).open(self.p("disk.raw")).unwrap();
        shimfs::mark("live-write");
        f.write_all_at(bytes, off).unwrap();
    }
    /// A guest flush: F_FULLFSYNC of disk.raw.
    fn guest_flush(&self) {
        let f = shimfs::File::open(self.p("disk.raw")).unwrap();
        assert_eq!(unsafe { shimfs::fcntl(std::os::fd::AsRawFd::as_raw_fd(&f), libc::F_FULLFSYNC) }, 0);
    }
    /// The hook, then the change if the hook let it through.
    fn change(&self, d: &Delta, kind: K, off: u64, bytes: &[u8]) -> io::Result<()> {
        d.before_write(kind, off, bytes.len() as u64)?;
        self.land(off, bytes);
        Ok(())
    }
    /// `ckpt DIR NAME` as main.rs answers it: create, swap, seal the old one. A delta that
    /// exists is answered as before (the hardened create refuses it).
    fn ckpt(&self, d: &Delta, name: &str) -> Vec<u8> {
        match Open::create(&self.d(), name, d.disk_blocks) {
            Ok(new) => {
                let old = d.cur.lock().unwrap().replace(new);
                if let Some(o) = old {
                    o.seal().unwrap();
                }
            }
            Err(e) => assert_eq!(e.kind(), io::ErrorKind::AlreadyExists, "{e}"),
        }
        self.image()
    }
    fn restore(&self, deltas: &[&str]) -> io::Result<Vec<u8>> {
        let ds: Vec<String> = deltas.iter().map(|n| self.p(n)).collect();
        let report = restore(&self.p("disk.raw"), &self.p("out.raw"), &ds)?;
        eprintln!("restore {deltas:?}: {report}");
        Ok(std::fs::read(self.p("out.raw")).unwrap())
    }
}

impl Drop for T {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn blk(b: u8) -> Vec<u8> {
    vec![b; BS as usize]
}

/// Block 0 is 0xEE (the partition table); block i of the rest is i + 1.
fn fill(i: u64) -> u8 {
    if i == 0 { 0xEE } else { i as u8 + 1 }
}

fn first_diff(a: &[u8], b: &[u8]) -> String {
    if a.len() != b.len() {
        return format!("length {} != {}", a.len(), b.len());
    }
    match a.iter().zip(b).position(|(x, y)| x != y) {
        Some(i) => format!("block {} differs (byte {i}: {:#x} != {:#x})", i as u64 / BS, a[i], b[i]),
        None => "equal".into(),
    }
}

macro_rules! same_image {
    ($got:expr, $want:expr) => {{
        let (g, w) = (&$got, &$want);
        assert!(g == w, "restored checkpoint is not the disk at its moment: {}", first_diff(g, w));
    }};
}

// --- S3: delta.rs:43, a request sent again truncates the open delta --------------------------

#[test]
fn s3_a_request_sent_again_keeps_the_open_delta() {
    let t = T::new("s3-again");
    t.disk(16 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    t.change(&d, K::Write, 5 * BS, &blk(b'X')).unwrap();
    t.change(&d, K::Write, 6 * BS, &blk(b'Y')).unwrap();
    // The engine restarts and sends `ckpt DIR d1` again (engine/src/drivers/driver.zig:2-5).
    t.ckpt(&d, "d1");
    t.change(&d, K::Write, 5 * BS, &blk(b'Z')).unwrap();
    t.change(&d, K::Write, 7 * BS, &blk(b'W')).unwrap();
    same_image!(t.restore(&["d1"]).unwrap(), img1);
}

#[test]
fn s3_a_request_racing_the_hook_never_writes_over_block_zero() {
    let t = T::new("s3-race");
    t.disk(16 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    t.change(&d, K::Write, 5 * BS, &blk(b'X')).unwrap();
    t.change(&d, K::Write, 6 * BS, &blk(b'Y')).unwrap();
    // The repeated request creates its delta before it takes the moment lock; the hook keeps
    // writing through the open delta's descriptors meanwhile.
    let again = Open::create(&t.d(), "d1", d.disk_blocks);
    t.change(&d, K::Write, 9 * BS, &blk(b'Q')).unwrap();
    if let Ok(new) = again {
        let old = d.cur.lock().unwrap().replace(new).unwrap();
        old.seal().unwrap();
    }
    t.change(&d, K::Write, 11 * BS, &blk(b'R')).unwrap();
    let got = t.restore(&["d1"]).unwrap();
    assert!(got[..BS as usize] == img1[..BS as usize], "the partition table was overwritten: {}", first_diff(&got[..BS as usize], &img1[..BS as usize]));
    same_image!(got, img1);
}

// --- S9: delta.rs:171, a block marked copied before its index entry is written ---------------

#[test]
fn s9_a_full_volume_mid_run_marks_nothing() {
    let t = T::new("s9-data");
    t.disk(8 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    // One write over blocks 0..=3; the volume fills at the third block's copy.
    shimfs::nospace(".data", 2);
    assert!(t.change(&d, K::Write, 0, &[b'N'; 4 * BS as usize]).is_err(), "the change must fail");
    shimfs::space_freed();
    // The guest writes block 1 again: its old bytes must be copied now.
    t.change(&d, K::Write, BS, &blk(b'A')).unwrap();
    same_image!(t.restore(&["d1"]).unwrap(), img1);
}

#[test]
fn s9_a_full_volume_at_the_index_marks_nothing() {
    let t = T::new("s9-idx");
    t.disk(8 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    shimfs::nospace(".idx", 0);
    assert!(t.change(&d, K::Write, 2 * BS, &[b'N'; 3 * BS as usize]).is_err(), "the change must fail");
    shimfs::space_freed();
    t.change(&d, K::Write, 3 * BS, &blk(b'B')).unwrap();
    same_image!(t.restore(&["d1"]).unwrap(), img1);
}

#[test]
fn s9_a_failed_call_leaves_the_files_appendable() {
    // After a failed copy, later copies must not land after garbage the reader trips on.
    let t = T::new("s9-tail");
    t.disk(8 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    t.change(&d, K::Write, BS, &blk(b'a')).unwrap();
    shimfs::nospace(".idx", 0);
    assert!(t.change(&d, K::Write, 2 * BS, &blk(b'b')).is_err());
    shimfs::space_freed();
    t.change(&d, K::Write, 2 * BS, &blk(b'c')).unwrap();
    t.change(&d, K::Write, 4 * BS, &blk(b'd')).unwrap();
    same_image!(t.restore(&["d1"]).unwrap(), img1);
}

// --- S1: delta.rs:164,174, no barrier between the copy and the change -------------------------

#[test]
fn s1_the_copy_is_fenced_before_the_change_lands() {
    let t = T::new("s1-order");
    t.disk(8 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    t.ckpt(&d, "d1");
    t.change(&d, K::Write, 3 * BS, &blk(b'X')).unwrap();
    let ev = shimfs::events();
    let live = ev.iter().position(|e| *e == Ev::Mark("live-write")).unwrap();
    for f in ["d1.data", "d1.idx"] {
        let p = PathBuf::from(t.p(f));
        let w = ev[..live].iter().rposition(|e| *e == Ev::Write(p.clone())).expect("the copy was written");
        let fenced = ev[w..live].iter().any(|e| *e == Ev::Barrier(p.clone()) || *e == Ev::Full(p.clone()));
        assert!(fenced, "{f}: no barrier between the copy and the change it protects; events {ev:?}");
    }
}

#[test]
fn s1_a_power_cut_after_a_guest_flush_keeps_the_checkpoint() {
    let t = T::new("s1-cut");
    t.disk(8 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    t.guest_flush(); // S2: the checkpoint counts once disk.raw is flushed after its moment
    t.change(&d, K::Write, 3 * BS, &blk(b'X')).unwrap();
    t.guest_flush();
    shimfs::power_cut(Crash::LoseAll);
    drop(d);
    shimfs::reboot();
    same_image!(t.restore(&["d1"]).unwrap(), img1);
}

// --- S10: delta.rs:169-175, 285-298, no CRC: a torn or zero-filled index tail ------------------

#[test]
fn s10_a_power_cut_mid_copy_never_writes_over_block_zero() {
    let t = T::new("s10-cut");
    t.disk(8 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    t.guest_flush();
    // The power goes after the copy is written and before the change lands: at the barrier
    // where there is one, right after the hook where there is none. The file sizes reached the
    // drive, their bytes did not (zero_fill).
    shimfs::crash_at_next_barrier(Crash::ZeroFill);
    let r = d.before_write(K::Write, 4 * BS, BS);
    if !shimfs::crashed() {
        assert!(r.is_ok());
        shimfs::power_cut(Crash::ZeroFill);
    }
    drop(d);
    shimfs::reboot();
    let got = t.restore(&["d1"]).unwrap();
    assert!(got[..BS as usize] == img1[..BS as usize], "the partition table was overwritten: {}", first_diff(&got[..BS as usize], &img1[..BS as usize]));
    same_image!(got, img1);
}

#[test]
fn s10_an_entry_whose_data_never_reached_the_drive_is_not_restored() {
    let t = T::new("s10-keepidx");
    t.disk(8 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    t.guest_flush();
    // The index entry reached the drive and the block it names did not.
    shimfs::crash_at_next_barrier(Crash::KeepIndex);
    let r = d.before_write(K::Write, 4 * BS, BS);
    if !shimfs::crashed() {
        assert!(r.is_ok());
        shimfs::power_cut(Crash::KeepIndex);
    }
    drop(d);
    shimfs::reboot();
    same_image!(t.restore(&["d1"]).unwrap(), img1);
}

#[test]
fn s10_a_zero_filled_index_tail_never_writes_over_block_zero() {
    let t = T::new("s10-tail");
    t.disk(8 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    t.change(&d, K::Write, 4 * BS, &blk(b'X')).unwrap();
    drop(d);
    // The tail of .idx as a crash leaves it when the size reached the drive and the bytes did not.
    let idx = t.p("d1.idx");
    let n = std::fs::metadata(&idx).unwrap().len();
    std::fs::OpenOptions::new().write(true).open(&idx).unwrap().set_len(n + 32).unwrap();
    let mut want = img1.clone();
    want[4 * BS as usize..5 * BS as usize].copy_from_slice(&blk(fill(4)));
    let got = t.restore(&["d1"]).unwrap();
    assert!(got[..BS as usize] == img1[..BS as usize], "the partition table was overwritten: {}", first_diff(&got[..BS as usize], &img1[..BS as usize]));
    same_image!(got, want);
}

#[test]
fn s10_a_flipped_bit_in_a_sealed_delta_is_refused_not_restored() {
    let t = T::new("s10-rot");
    t.disk(8 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    t.change(&d, K::Write, 4 * BS, &blk(b'X')).unwrap();
    t.ckpt(&d, "d2"); // seals d1
    t.change(&d, K::Write, 6 * BS, &blk(b'Y')).unwrap();
    drop(d);
    let data = std::fs::OpenOptions::new().read(true).write(true).open(t.p("d1.data")).unwrap();
    let mut b = [0u8; 1];
    data.read_exact_at(&mut b, 100).unwrap();
    data.write_all_at(&[b[0] ^ 0x10], 100).unwrap();
    match t.restore(&["d1", "d2"]) {
        Err(e) => assert_eq!(e.kind(), io::ErrorKind::InvalidData, "{e}"),
        Ok(got) => same_image!(got, img1),
    }
}

// --- restore, delta.rs:285-298: entries not checked against the disk or the data ----------------

fn crafted(t: &T, entries: &[(u64, u64)]) {
    let mut idx = vec![];
    for (b, off) in entries {
        idx.extend_from_slice(&b.to_le_bytes());
        idx.extend_from_slice(&off.to_le_bytes());
    }
    std::fs::write(t.p("x.idx"), idx).unwrap();
    std::fs::write(t.p("x.data"), blk(b'H')).unwrap();
}

#[test]
fn restore_an_entry_past_the_disk_does_not_panic_or_grow_the_disk() {
    for b in [1u64 << 40, 8, 63] {
        let t = T::new("past-disk");
        t.disk(8 * BS, fill);
        crafted(&t, &[(b, 0)]);
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| t.restore(&["x"])));
        assert!(r.is_ok(), "restore panicked on an entry for block {b}");
        if let Ok(Ok(got)) = r {
            assert_eq!(got.len() as u64, 8 * BS, "an entry for block {b} grew the disk");
        }
    }
}

#[test]
fn restore_leaves_no_half_written_disk() {
    let t = T::new("half");
    t.disk(8 * BS, fill);
    // The first entry is good, the second names data past the end of the file.
    crafted(&t, &[(2, 0), (3, 1 << 30)]);
    if t.restore(&["x"]).is_err() {
        assert!(!std::path::Path::new(&t.p("out.raw")).exists(), "a failed restore left a half-written OUT");
    }
}

// --- net new: a disk whose size is not a multiple of 4 KiB -----------------------------------

#[test]
fn a_partial_last_block_keeps_the_disk_size() {
    let t = T::new("partial");
    t.disk(10_000, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    t.change(&d, K::Write, 2 * BS, &vec![b'P'; 10_000 - 2 * BS as usize]).unwrap();
    same_image!(t.restore(&["d1"]).unwrap(), img1);
}

#[test]
fn a_range_that_overflows_u64_does_not_panic() {
    let t = T::new("overflow");
    t.disk(8 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    t.ckpt(&d, "d1");
    let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| d.before_write(K::Write, u64::MAX - 100, BS)));
    assert!(r.is_ok(), "the hook panicked on a range past u64::MAX");
}

// --- discards, unaligned ranges, F_PUNCHHOLE (regressions: both must pass) --------------------

fn punch(path: &str, off: u64, len: u64) -> io::Result<()> {
    let f = std::fs::OpenOptions::new().write(true).open(path)?;
    let arg = libc::fpunchhole_t { fp_flags: 0, reserved: 0, fp_offset: off as i64, fp_length: len as i64 };
    if unsafe { libc::fcntl(std::os::fd::AsRawFd::as_raw_fd(&f), libc::F_PUNCHHOLE, &arg) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

#[test]
fn discard_over_data_and_holes_restores_exactly() {
    let t = T::new("discard");
    let f = std::fs::File::create(t.p("disk.raw")).unwrap();
    f.set_len(32 * BS).unwrap();
    for b in [2u64, 5, 9, 30] {
        f.write_all_at(&blk(b as u8), b * BS).unwrap();
    }
    f.sync_all().unwrap();
    drop(f);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    d.before_write(K::Discard, 0, 32 * BS).unwrap();
    punch(&t.p("disk.raw"), 0, 32 * BS).unwrap();
    assert!(t.image().iter().all(|&x| x == 0));
    same_image!(t.restore(&["d1"]).unwrap(), img1);
}

#[test]
fn unaligned_discard_and_write_restore_exactly() {
    let t = T::new("unaligned");
    t.disk(8 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    // APFS refuses a punch that is not 4 KiB aligned (EINVAL); the hook copies whole blocks anyway.
    assert_eq!(punch(&t.p("disk.raw"), BS + 512, BS).unwrap_err().raw_os_error(), Some(libc::EINVAL));
    t.change(&d, K::WriteZeroes, BS + 512, &blk(0)).unwrap();
    t.change(&d, K::Write, 4 * BS - 100, &[b'U'; 200]).unwrap();
    t.change(&d, K::Write, 6 * BS + 1, &[b'V'; 1]).unwrap();
    assert_eq!(d.before_write(K::Write, 7 * BS, 0).unwrap(), false);
    same_image!(t.restore(&["d1"]).unwrap(), img1);
}

#[test]
fn a_chain_of_three_restores_each_checkpoint() {
    let t = T::new("chain");
    t.disk(16 * BS, fill);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    let img1 = t.ckpt(&d, "d1");
    t.change(&d, K::Write, 3 * BS, &[b'a'; 2 * BS as usize]).unwrap();
    let img2 = t.ckpt(&d, "d2");
    t.change(&d, K::Write, 4 * BS, &[b'b'; 3 * BS as usize]).unwrap();
    t.change(&d, K::Discard, 0, &blk(0)).unwrap();
    let img3 = t.ckpt(&d, "d3");
    t.change(&d, K::Write, 0, &[b'c'; 16 * BS as usize]).unwrap();
    same_image!(t.restore(&["d1", "d2", "d3"]).unwrap(), img1);
    same_image!(t.restore(&["d2", "d3"]).unwrap(), img2);
    same_image!(t.restore(&["d3"]).unwrap(), img3);
}
