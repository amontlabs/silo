//! Wave 5F's reproducers for delta.rs: dropping a checkpoint by punching holes, checked against
//! Wave 4H's rules P1 to P6 (`SiloPunchholeThin`), and every flush that can fail on APFS.
//!
//! The same file builds against Wave 3G's delta.rs, which has no drop, and against Wave 5F's,
//! which adds `sweep`. Without the feature `sweep`, `thin` below is the drop Wave 3G proposed in
//! its report (section 4): "the blocks of it that an older delta of the chain also holds are
//! dead", punched with F_PUNCHHOLE, nothing unlinked. With it, `thin` is `delta::sweep`. Every
//! other test calls only what both files have.
//!
//! The oracle is the test's own: it reads each index itself, and a kept checkpoint is checked by
//! restoring it and comparing with the disk at its moment, byte for byte.

use std::io;
use std::os::unix::fs::FileExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, Ordering};

use delta_probe::delta::{BS, Delta, Open, restore};
use delta_probe::shimfs;
use krun::{BlockChangeKind as K, BlockWriteHook};

static N: AtomicU32 = AtomicU32::new(0);

struct T {
    dir: PathBuf,
    /// The disk at each checkpoint's moment, by checkpoint number (1 for "d1").
    images: Vec<Vec<u8>>,
}

impl T {
    fn new(name: &str) -> T {
        shimfs::reset();
        let base = std::env::var("WORK").map(PathBuf::from).unwrap_or_else(|_| std::env::temp_dir());
        let dir = base.join(format!("{name}-{}-{}", std::process::id(), N.fetch_add(1, Ordering::Relaxed)));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        T { dir, images: vec![vec![]] }
    }
    fn p(&self, f: &str) -> String {
        self.dir.join(f).to_str().unwrap().to_string()
    }
    fn d(&self) -> String {
        self.dir.to_str().unwrap().to_string()
    }
    fn disk(&self, blocks: u64) {
        let mut v = vec![0u8; (blocks * BS) as usize];
        for (i, c) in v.chunks_mut(BS as usize).enumerate() {
            c.fill(i as u8 + 1);
        }
        std::fs::write(self.p("disk.raw"), &v).unwrap();
    }
    fn image(&self) -> Vec<u8> {
        std::fs::read(self.p("disk.raw")).unwrap()
    }
    /// The hook, then the change as libkrun lands it.
    fn write(&self, d: &Delta, block: u64, byte: u8) -> io::Result<()> {
        d.before_write(K::Write, block * BS, BS)?;
        let f = shimfs::OpenOptions::new().write(true).open(self.p("disk.raw")).unwrap();
        f.write_all_at(&vec![byte; BS as usize], block * BS).unwrap();
        Ok(())
    }
    /// Checkpoint `n` ("dn"), as main.rs takes one: create, swap, seal the old one.
    fn ckpt(&mut self, d: &Delta, n: usize) {
        let new = Open::create(&self.d(), &format!("d{n}"), d.disk_blocks).unwrap();
        if let Some(o) = d.cur.lock().unwrap().replace(new) {
            o.seal().unwrap();
        }
        assert_eq!(self.images.len(), n);
        self.images.push(self.image());
    }
    fn restore(&self, from: usize, newest: usize, out: &str) -> io::Result<Vec<u8>> {
        let ds: Vec<String> = (from..=newest).map(|k| self.p(&format!("d{k}"))).collect();
        restore(&self.p("disk.raw"), &self.p(out), &ds)?;
        Ok(std::fs::read(self.p(out)).unwrap())
    }
}

impl Drop for T {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// One checkpoint of the chain: kept by the catalog, and how many restores or forks read it.
#[derive(Clone, Copy)]
struct C {
    kept: bool,
    readers: u32,
}
const KEPT: C = C { kept: true, readers: 0 };
const DROPPED: C = C { kept: false, readers: 0 };
const READ_WHILE_DROPPED: C = C { kept: false, readers: 1 };

fn is_read(c: C) -> bool {
    c.kept || c.readers > 0
}

/// The entries of a delta's index as the test reads them: (block, data offset). The footer and
/// anything else that is not an entry are left out.
fn entries(t: &T, n: usize) -> Option<Vec<(u64, u64)>> {
    let idx = std::fs::read(t.p(&format!("d{n}.idx"))).ok()?;
    Some(
        idx.chunks(32)
            .filter(|c| c.len() == 32 && c[0..4] == *b"SDX1")
            .map(|c| (u64::from_le_bytes(c[8..16].try_into().unwrap()), u64::from_le_bytes(c[16..24].try_into().unwrap())))
            .collect(),
    )
}

fn punch_by_hand(t: &T, n: usize, off: u64) {
    let f = std::fs::OpenOptions::new().write(true).open(t.p(&format!("d{n}.data"))).unwrap();
    let arg = libc::fpunchhole_t { fp_flags: 0, reserved: 0, fp_offset: off as libc::off_t, fp_length: BS as libc::off_t };
    assert_eq!(unsafe { libc::fcntl(std::os::fd::AsRawFd::as_raw_fd(&f), libc::F_PUNCHHOLE, &arg) }, 0, "{}", io::Error::last_os_error());
}

/// Thinning, with the catalog `chain` (index 0 is checkpoint 1).
#[cfg(feature = "sweep")]
fn thin(t: &T, chain: &[C], disk_blocks: u64) -> io::Result<()> {
    let names: Vec<String> = (1..=chain.len()).map(|k| t.p(&format!("d{k}"))).collect();
    let ckpts: Vec<delta_probe::delta::Ckpt> =
        chain.iter().zip(&names).map(|(c, n)| delta_probe::delta::Ckpt { delta: n, kept: c.kept, readers: c.readers }).collect();
    let swept = delta_probe::delta::sweep(&ckpts, disk_blocks)?;
    eprintln!("sweep: {swept:?}");
    Ok(())
}

/// Thinning as Wave 3G's report proposed it: each dropped checkpoint's delta stays, and its
/// entries for blocks an older delta of the chain also lists are punched.
#[cfg(not(feature = "sweep"))]
fn thin(t: &T, chain: &[C], _disk_blocks: u64) -> io::Result<()> {
    for (i, c) in chain.iter().enumerate() {
        if c.kept {
            continue;
        }
        let older: Vec<u64> = (1..=i).filter_map(|k| entries(t, k)).flatten().map(|e| e.0).collect();
        for (b, off) in entries(t, i + 1).unwrap() {
            if off != u64::MAX && older.contains(&b) {
                punch_by_hand(t, i + 1, off);
            }
        }
    }
    Ok(())
}

/// Every checkpoint the chain reads restores to the disk at its moment.
fn every_read_checkpoint_exact(t: &T, chain: &[C]) {
    for (i, c) in chain.iter().enumerate() {
        if !is_read(*c) {
            continue;
        }
        let k = i + 1;
        match t.restore(k, chain.len(), "out.raw") {
            Ok(got) => assert!(got == t.images[k], "checkpoint {k} restored, but not as it was at its moment"),
            Err(e) => panic!("checkpoint {k}, which the catalog keeps or a reader reads, cannot be restored: {e}"),
        }
    }
}

/// Every entry no checkpoint the chain reads uses is freed: punched (it reads as zeroes; no
/// block the tests copy is zeroes) or its delta unlinked (`ChainReclaimable`).
fn nothing_unread_is_held(t: &T, chain: &[C]) {
    for (i, c) in chain.iter().enumerate() {
        if is_read(*c) {
            continue;
        }
        let n = i + 1;
        let Some(es) = entries(t, n) else { continue };
        let nearest = (0..i).rev().find(|j| is_read(chain[*j]));
        let data = std::fs::File::open(t.p(&format!("d{n}.data"))).unwrap();
        for (b, off) in es {
            let unread = match nearest {
                None => true,
                Some(k) => (k + 1..n).any(|m| entries(t, m).is_some_and(|e| e.iter().any(|x| x.0 == b))),
            };
            if unread && off != u64::MAX {
                let mut buf = vec![0u8; BS as usize];
                data.read_exact_at(&mut buf, off).unwrap();
                assert!(buf.iter().all(|x| *x == 0), "delta {n}'s copy of block {b} is read by no checkpoint, and still holds its space");
            }
        }
    }
}

// --- P1: which entries a drop frees ---------------------------------------------------------------

/// Wave 4H, section 2.1, as TLC printed it: delta 1 and delta 3 list the block, delta 2 does not.
/// Checkpoint 3 is dropped. Checkpoint 2 still reads delta 3's entry.
fn chain_of_section_2_1(t: &mut T, d: &Delta) {
    t.ckpt(d, 1);
    t.write(d, 3, b'A').unwrap();
    t.ckpt(d, 2);
    t.ckpt(d, 3);
    t.write(d, 3, b'B').unwrap();
    t.ckpt(d, 4);
    t.write(d, 3, b'C').unwrap();
}

#[test]
fn p1_a_drop_never_frees_what_a_kept_checkpoint_between_reads() {
    let mut t = T::new("p1");
    t.disk(8);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    chain_of_section_2_1(&mut t, &d);
    let chain = [KEPT, KEPT, DROPPED, KEPT];
    thin(&t, &chain, d.disk_blocks).unwrap();
    every_read_checkpoint_exact(&t, &chain);
    nothing_unread_is_held(&t, &chain);
}

// --- P5: a sweep from the catalog alone, after every drop ------------------------------------

#[test]
fn p5_dropping_the_kept_checkpoint_between_frees_what_it_read() {
    let mut t = T::new("p5");
    t.disk(8);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    chain_of_section_2_1(&mut t, &d);
    thin(&t, &[KEPT, KEPT, DROPPED, KEPT], d.disk_blocks).unwrap();
    // Now checkpoint 2 goes too: delta 1 holds the block for checkpoint 1, and delta 3's copy,
    // which only checkpoint 2 read, is read by nobody.
    let chain = [KEPT, DROPPED, DROPPED, KEPT];
    thin(&t, &chain, d.disk_blocks).unwrap();
    every_read_checkpoint_exact(&t, &chain);
    nothing_unread_is_held(&t, &chain);
}

// --- P6: below the oldest kept checkpoint ------------------------------------------------------

#[test]
fn p6_dropping_the_oldest_frees_its_whole_delta() {
    let mut t = T::new("p6");
    t.disk(8);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    t.ckpt(&d, 1);
    t.write(&d, 2, b'A').unwrap();
    t.write(&d, 5, b'A').unwrap();
    t.ckpt(&d, 2);
    t.write(&d, 2, b'B').unwrap();
    t.ckpt(&d, 3);
    let chain = [DROPPED, KEPT, KEPT];
    thin(&t, &chain, d.disk_blocks).unwrap();
    every_read_checkpoint_exact(&t, &chain);
    nothing_unread_is_held(&t, &chain);
}

// --- P3: a restore reads across punched links ------------------------------------------------

/// Wave 4H's P3 says Wave 3G's patched restore checks every entry of every delta it walks, so a
/// punch in a link above a kept checkpoint makes that checkpoint refused. Punched here by hand,
/// with P1, on both files.
#[test]
fn p3_a_kept_checkpoint_below_a_punched_link_restores() {
    let mut t = T::new("p3");
    t.disk(8);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    t.ckpt(&d, 1);
    t.write(&d, 4, b'A').unwrap();
    t.ckpt(&d, 2);
    t.write(&d, 4, b'B').unwrap();
    t.write(&d, 6, b'B').unwrap();
    t.ckpt(&d, 3);
    t.write(&d, 4, b'C').unwrap();
    // Drop checkpoint 2: delta 1 lists block 4, so delta 2's copy of it is read by nobody.
    let (b, off) = entries(&t, 2).unwrap().into_iter().find(|e| e.0 == 4).unwrap();
    assert_eq!(b, 4);
    punch_by_hand(&t, 2, off);
    every_read_checkpoint_exact(&t, &[KEPT, DROPPED, KEPT]);
    // The last block of the data file too: a punch never shortens the file.
    let last = entries(&t, 2).unwrap().into_iter().map(|e| e.1).max().unwrap();
    let len = std::fs::metadata(t.p("d2.data")).unwrap().len();
    assert_eq!(last + BS, len);
}

// --- P4: a checkpoint with a reader ----------------------------------------------------------

#[test]
fn p4_a_dropped_checkpoint_a_fork_still_reads_keeps_what_it_reads() {
    let mut t = T::new("p4");
    t.disk(8);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    t.ckpt(&d, 1);
    t.write(&d, 1, b'A').unwrap();
    t.ckpt(&d, 2);
    t.write(&d, 1, b'B').unwrap();
    t.ckpt(&d, 3);
    // Checkpoint 2 is dropped while a fork that began before still reads it.
    let chain = [KEPT, READ_WHILE_DROPPED, KEPT];
    thin(&t, &chain, d.disk_blocks).unwrap();
    every_read_checkpoint_exact(&t, &chain);
    // The fork ends; the next sweep frees what only checkpoint 2 read.
    let chain = [KEPT, DROPPED, KEPT];
    thin(&t, &chain, d.disk_blocks).unwrap();
    every_read_checkpoint_exact(&t, &chain);
    nothing_unread_is_held(&t, &chain);
}

// --- Forks of forks, then drops ---------------------------------------------------------------

#[test]
fn a_fork_and_its_own_fork_stay_what_they_were_made_when_their_checkpoints_go() {
    let mut t = T::new("forks");
    t.disk(16);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    t.ckpt(&d, 1);
    for b in [2, 3, 9] {
        t.write(&d, b, b'1').unwrap();
    }
    t.ckpt(&d, 2);
    for b in [3, 4] {
        t.write(&d, b, b'2').unwrap();
    }
    t.ckpt(&d, 3);
    for b in [2, 4, 11] {
        t.write(&d, b, b'3').unwrap();
    }
    t.ckpt(&d, 4);
    t.write(&d, 9, b'4').unwrap();
    // A fork of checkpoint 2, and a fork of that fork (a clone of its disk).
    let f2 = t.restore(2, 4, "fork2.raw").unwrap();
    assert!(f2 == t.images[2]);
    delta_probe::clonefile(&t.p("fork2.raw"), &t.p("fork3.raw")).unwrap();
    for chain in [[KEPT, DROPPED, DROPPED, KEPT], [DROPPED, DROPPED, DROPPED, KEPT]] {
        thin(&t, &chain, d.disk_blocks).unwrap();
        every_read_checkpoint_exact(&t, &chain);
        nothing_unread_is_held(&t, &chain);
        assert!(std::fs::read(t.p("fork2.raw")).unwrap() == t.images[2], "the fork changed");
        assert!(std::fs::read(t.p("fork3.raw")).unwrap() == t.images[2], "the fork's fork changed");
    }
    // Delta 1 to 3 are below the only checkpoint left.
    let gone = (1..=3).all(|k| !std::path::Path::new(&t.p(&format!("d{k}.idx"))).exists());
    assert!(gone, "deltas below the oldest kept checkpoint are still there");
}

// --- A full volume at a flush ------------------------------------------------------------------

/// APFS on a full volume: a sweep's punches are accepted and their flush fails (a local snapshot
/// shares the delta's blocks). The sweep says so; every kept checkpoint still restores; the next
/// sweep, once space is back, finishes.
#[cfg(feature = "sweep")]
#[test]
fn a_sweep_whose_flush_fails_says_so_and_the_next_one_finishes() {
    let mut t = T::new("sweep-enospc");
    t.disk(8);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    chain_of_section_2_1(&mut t, &d);
    let chain = [KEPT, DROPPED, DROPPED, KEPT];
    shimfs::flush_fails(".data", libc::ENOSPC, 1);
    let r = thin(&t, &chain, d.disk_blocks);
    assert_eq!(r.unwrap_err().raw_os_error(), Some(libc::ENOSPC));
    every_read_checkpoint_exact(&t, &chain);
    shimfs::space_freed();
    thin(&t, &chain, d.disk_blocks).unwrap();
    every_read_checkpoint_exact(&t, &chain);
    nothing_unread_is_held(&t, &chain);
}

/// Open::create flushes the folder so both names are on the drive before the moment. When that
/// flush fails, the request fails; sent again, it must make a delta, not find one whose moment
/// never happened and answer it as taken (Wave 3G: "A request whose delta exists gets
/// AlreadyExists. Answering it as before ... are main.rs's part").
#[test]
fn a_checkpoint_whose_folder_flush_fails_leaves_no_delta_behind() {
    let mut t = T::new("create-enospc");
    t.disk(8);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    t.ckpt(&d, 1);
    t.write(&d, 2, b'A').unwrap();
    shimfs::flush_fails(&t.d(), libc::ENOSPC, 1);
    assert!(Open::create(&t.d(), "d2", d.disk_blocks).is_err());
    let left: Vec<&str> = ["d2.data", "d2.idx"].into_iter().filter(|f| std::path::Path::new(&t.p(f)).exists()).collect();
    assert!(left.is_empty(), "a failed checkpoint left {left:?}: the request sent again finds it and gets AlreadyExists");
    shimfs::space_freed();
    t.ckpt(&d, 2);
    t.write(&d, 2, b'B').unwrap();
    every_read_checkpoint_exact(&t, &[KEPT, KEPT]);
}

/// A restore that fails leaves no OUT (Wave 3G's D9). The folder flush after the rename can fail
/// too.
#[test]
fn a_restore_whose_last_flush_fails_leaves_no_out() {
    let mut t = T::new("restore-enospc");
    t.disk(8);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    t.ckpt(&d, 1);
    t.write(&d, 2, b'A').unwrap();
    t.ckpt(&d, 2);
    shimfs::flush_fails(&t.d(), libc::ENOSPC, 1);
    let r = t.restore(1, 2, "out.raw");
    assert!(r.is_err(), "the folder flush failed and the restore says it succeeded");
    assert!(!std::path::Path::new(&t.p("out.raw")).exists(), "the restore failed and OUT is there");
}

/// The hook's barrier fails as APFS fails a flush on a full volume, after the write was taken:
/// the guest's change fails, nothing stays marked, and the change made again is kept.
#[test]
fn a_barrier_that_fails_fails_the_guest_write_and_keeps_the_checkpoint() {
    for file in [".data", ".idx"] {
        let mut t = T::new("barrier-enospc");
        t.disk(8);
        let d = Delta::new(&t.p("disk.raw")).unwrap();
        t.ckpt(&d, 1);
        shimfs::flush_fails(file, libc::ENOSPC, 1);
        assert!(t.write(&d, 3, b'A').is_err(), "{file}: the barrier failed and the write went on");
        t.write(&d, 3, b'A').unwrap();
        t.ckpt(&d, 2);
        every_read_checkpoint_exact(&t, &[KEPT, KEPT]);
    }
}

/// seal's flush fails: it says so, and the delta, never sealed, still restores exactly.
#[test]
fn a_seal_whose_flush_fails_says_so_and_the_delta_still_restores() {
    let mut t = T::new("seal-enospc");
    t.disk(8);
    let d = Delta::new(&t.p("disk.raw")).unwrap();
    t.ckpt(&d, 1);
    t.write(&d, 3, b'A').unwrap();
    let new = Open::create(&t.d(), "d2", d.disk_blocks).unwrap();
    let old = d.cur.lock().unwrap().replace(new).unwrap();
    shimfs::flush_fails(".idx", libc::ENOSPC, 1);
    assert!(old.seal().is_err());
    t.images.push(t.image());
    t.write(&d, 3, b'B').unwrap();
    every_read_checkpoint_exact(&t, &[KEPT, KEPT]);
}
