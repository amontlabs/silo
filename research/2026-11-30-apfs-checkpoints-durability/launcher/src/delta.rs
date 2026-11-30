//! Copy-before-write delta checkpoints on libkrun's write hook.
//!
//! A checkpoint's moment is a swap of the open delta, between two changes to the disk. After the
//! moment, the first change to each 4 KiB block copies the bytes the block held at the moment into
//! the open delta: `NAME.data` holds the old blocks one after another, `NAME.idx` one
//! `(block, offset in .data)` pair of little-endian u64 per block copied. Nothing is cloned while
//! the computer runs. Checkpoint k is read back as the live disk with the deltas k, k+1, ..., n
//! laid over it, the oldest winning for each block (`restore`).
//!
//! libkrun calls the hook on the device's one worker thread, before each write, write-zeroes and
//! discard, and no other change lands while it runs; so a block is copied before the first change
//! after the moment, and a change the hook has seen before the swap belongs to the next checkpoint.

use std::fs::{File, OpenOptions};
use std::io;
use std::os::unix::fs::FileExt;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::time::Instant;

use krun::{BlockChangeKind, BlockWriteHook};

pub const BS: u64 = 4096;
const CHUNK_BLOCKS: u64 = 1024; // 4 MiB per read when a long range is copied
/// The data offset of a block that held only zeroes: nothing is stored for it.
pub const ZERO: u64 = u64::MAX;

pub struct Open {
    pub name: String,
    data: File,
    idx: File,
    copied: Vec<u64>,
    pub blocks: u64,
    pub data_blocks: u64,
    data_off: u64,
    idx_off: u64,
    pub opened: Instant,
}

impl Open {
    pub fn create(dir: &str, name: &str, disk_blocks: u64) -> io::Result<Open> {
        let mk = |ext: &str| {
            OpenOptions::new().create(true).truncate(true).read(true).write(true).open(format!("{dir}/{name}.{ext}"))
        };
        Ok(Open {
            name: name.to_string(),
            data: mk("data")?,
            idx: mk("idx")?,
            copied: vec![0u64; disk_blocks.div_ceil(64) as usize],
            blocks: 0,
            data_blocks: 0,
            data_off: 0,
            idx_off: 0,
            opened: Instant::now(),
        })
    }

    fn is_copied(&self, b: u64) -> bool {
        self.copied[(b / 64) as usize] & (1 << (b % 64)) != 0
    }

    fn mark(&mut self, b: u64) {
        self.copied[(b / 64) as usize] |= 1 << (b % 64);
    }

    /// Flushes both files to the drive (F_FULLFSYNC), off the block thread.
    pub fn seal(&self) -> io::Result<()> {
        for f in [&self.data, &self.idx] {
            if unsafe { libc::fcntl(std::os::fd::AsRawFd::as_raw_fd(f), libc::F_FULLFSYNC) } != 0 {
                return Err(io::Error::last_os_error());
            }
        }
        Ok(())
    }
}

pub struct Stats {
    pub calls: [AtomicU64; 3],
    pub bytes: [AtomicU64; 3],
    pub hook_ns: AtomicU64,
    pub hook_max_ns: AtomicU64,
    /// Hook latency, log2 buckets of nanoseconds: bucket i holds calls under 2^i ns.
    pub hist: [AtomicU64; 40],
    pub cow_blocks: AtomicU64,
    pub cow_ns: AtomicU64,
    pub errors: AtomicU64,
}

pub struct Delta {
    disk: File,
    pub disk_blocks: u64,
    pub cur: Mutex<Option<Open>>,
    pub stats: Stats,
}

fn kind_ix(k: BlockChangeKind) -> usize {
    match k {
        BlockChangeKind::Write => 0,
        BlockChangeKind::WriteZeroes => 1,
        BlockChangeKind::Discard => 2,
        #[allow(unreachable_patterns)]
        _ => 0,
    }
}

impl Delta {
    pub fn new(disk_path: &str) -> io::Result<Delta> {
        let disk = File::open(disk_path)?;
        let len = disk.metadata()?.len();
        Ok(Delta { disk, disk_blocks: len.div_ceil(BS), cur: Mutex::new(None), stats: Stats::default() })
    }

    /// Copies the old bytes of blocks first..=last not yet copied. A discard of a block the image
    /// holds no space for (a hole) changes nothing the guest can read, so a discard copies only the
    /// blocks inside data ranges. A block of zeroes is kept as an index entry with no data
    /// (offset ZERO), so the holes a write fills cost no space.
    fn copy_kind(&self, o: &mut Open, kind: BlockChangeKind, first: u64, last: u64) -> io::Result<()> {
        if !matches!(kind, BlockChangeKind::Discard) {
            return self.copy_range(o, first, last);
        }
        let fd = std::os::fd::AsRawFd::as_raw_fd(&self.disk);
        let end = (last + 1) * BS;
        let mut off = first * BS;
        while off < end {
            let d = unsafe { libc::lseek(fd, off as i64, libc::SEEK_DATA) };
            if d < 0 || d as u64 >= end {
                break;
            }
            let h = unsafe { libc::lseek(fd, d, libc::SEEK_HOLE) };
            let h = if h < 0 { end } else { (h as u64).min(end) };
            let (a, z) = (d as u64 / BS, (h - 1) / BS);
            self.copy_range(o, a, z)?;
            off = h.max(d as u64 + BS);
        }
        Ok(())
    }

    fn copy_range(&self, o: &mut Open, first: u64, last: u64) -> io::Result<()> {
        let mut b = first;
        let mut buf = vec![0u8; (CHUNK_BLOCKS * BS) as usize];
        while b <= last {
            if o.is_copied(b) {
                b += 1;
                continue;
            }
            // A run of blocks not yet copied, read and written in one go.
            let mut e = b;
            while e < last && e + 1 - b < CHUNK_BLOCKS && !o.is_copied(e + 1) {
                e += 1;
            }
            let n = (e - b + 1) as usize;
            let t = Instant::now();
            let buf = &mut buf[..n * BS as usize];
            let got = read_full(&self.disk, buf, b * BS)?;
            buf[got..].fill(0);
            let mut ix = Vec::with_capacity(n * 16);
            let mut kept = 0u64;
            for i in 0..n {
                let blk = &buf[i * BS as usize..(i + 1) * BS as usize];
                let doff = if blk.iter().all(|&x| x == 0) {
                    ZERO
                } else {
                    let doff = o.data_off;
                    o.data.write_all_at(blk, doff)?;
                    o.data_off += BS;
                    kept += 1;
                    doff
                };
                ix.extend_from_slice(&(b + i as u64).to_le_bytes());
                ix.extend_from_slice(&doff.to_le_bytes());
                o.mark(b + i as u64);
            }
            o.data_blocks += kept;
            o.idx.write_all_at(&ix, o.idx_off)?;
            o.idx_off += ix.len() as u64;
            o.blocks += n as u64;
            self.stats.cow_blocks.fetch_add(n as u64, Relaxed);
            self.stats.cow_ns.fetch_add(t.elapsed().as_nanos() as u64, Relaxed);
            b = e + 1;
        }
        Ok(())
    }
}

fn read_full(f: &File, buf: &mut [u8], off: u64) -> io::Result<usize> {
    let mut got = 0;
    while got < buf.len() {
        let n = f.read_at(&mut buf[got..], off + got as u64)?;
        if n == 0 {
            break;
        }
        got += n;
    }
    Ok(got)
}

impl BlockWriteHook for Delta {
    fn before_write(&self, kind: BlockChangeKind, offset: u64, len: u64) -> io::Result<bool> {
        let t = Instant::now();
        let k = kind_ix(kind);
        self.stats.calls[k].fetch_add(1, Relaxed);
        self.stats.bytes[k].fetch_add(len, Relaxed);
        let mut r = Ok(());
        let (mut copied, mut lock_ns) = (0u64, 0u64);
        if len > 0 {
            let mut g = self.cur.lock().unwrap();
            lock_ns = t.elapsed().as_nanos() as u64;
            if let Some(o) = g.as_mut() {
                let first = offset / BS;
                let last = ((offset + len - 1) / BS).min(self.disk_blocks - 1);
                let before = o.blocks;
                r = self.copy_kind(o, kind, first, last);
                copied = o.blocks - before;
            }
        }
        let ns = t.elapsed().as_nanos() as u64;
        if ns > 50_000_000 {
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs_f64();
            eprintln!("slow hook {now:.6} {:.1} ms kind {k} offset {offset} len {len} copied {} lock_wait {:.1} ms", ns as f64 / 1e6, copied, lock_ns as f64 / 1e6);
        }
        self.stats.hook_ns.fetch_add(ns, Relaxed);
        self.stats.hook_max_ns.fetch_max(ns, Relaxed);
        self.stats.hist[(64 - ns.leading_zeros()).min(39) as usize].fetch_add(1, Relaxed);
        if let Err(e) = r {
            // A checkpoint that cannot keep a block fails the guest's write rather than lose it.
            self.stats.errors.fetch_add(1, Relaxed);
            return Err(e);
        }
        Ok(false)
    }
}

impl Default for Stats {
    fn default() -> Stats {
        Stats {
            calls: Default::default(),
            bytes: Default::default(),
            hook_ns: AtomicU64::new(0),
            hook_max_ns: AtomicU64::new(0),
            hist: std::array::from_fn(|_| AtomicU64::new(0)),
            cow_blocks: AtomicU64::new(0),
            cow_ns: AtomicU64::new(0),
            errors: AtomicU64::new(0),
        }
    }
}

impl Stats {
    pub fn json(&self) -> String {
        let a = |x: &AtomicU64| x.load(Relaxed);
        let hist: Vec<String> = self.hist.iter().map(|x| a(x).to_string()).collect();
        format!(
            "{{\"writes\":{},\"write_bytes\":{},\"zeroes\":{},\"zero_bytes\":{},\"discards\":{},\"discard_bytes\":{},\"hook_ns\":{},\"hook_max_ns\":{},\"cow_blocks\":{},\"cow_ns\":{},\"errors\":{},\"hist_log2ns\":[{}]}}",
            a(&self.calls[0]),
            a(&self.bytes[0]),
            a(&self.calls[1]),
            a(&self.bytes[1]),
            a(&self.calls[2]),
            a(&self.bytes[2]),
            a(&self.hook_ns),
            a(&self.hook_max_ns),
            a(&self.cow_blocks),
            a(&self.cow_ns),
            a(&self.errors),
            hist.join(",")
        )
    }
}

/// `silo-ckpt restore LIVE OUT DELTA_k ... DELTA_n` (paths without extension, oldest first): OUT
/// becomes a clone of LIVE with each block taken from the oldest delta that holds it.
pub fn restore(live: &str, out: &str, deltas: &[String]) -> io::Result<String> {
    let t0 = Instant::now();
    let _ = std::fs::remove_file(out);
    crate::clonefile(live, out)?;
    let t_clone = t0.elapsed();
    let f = OpenOptions::new().write(true).open(out)?;
    let blocks = f.metadata()?.len().div_ceil(BS);
    let mut done = vec![0u64; blocks.div_ceil(64) as usize];
    let (mut written, mut skipped) = (0u64, 0u64);
    let mut buf = vec![0u8; BS as usize];
    for d in deltas {
        let idx = std::fs::read(format!("{d}.idx"))?;
        let data = File::open(format!("{d}.data"))?;
        for e in idx.chunks_exact(16) {
            let b = u64::from_le_bytes(e[..8].try_into().unwrap());
            let off = u64::from_le_bytes(e[8..].try_into().unwrap());
            if done[(b / 64) as usize] & (1 << (b % 64)) != 0 {
                skipped += 1;
                continue;
            }
            done[(b / 64) as usize] |= 1 << (b % 64);
            if off == ZERO {
                buf.fill(0);
            } else {
                data.read_exact_at(&mut buf, off)?;
            }
            f.write_all_at(&buf, b * BS)?;
            written += 1;
        }
    }
    let t_apply = t0.elapsed() - t_clone;
    f.sync_all()?;
    Ok(format!(
        "{{\"clone_ms\":{:.3},\"apply_ms\":{:.3},\"total_ms\":{:.3},\"blocks_written\":{},\"blocks_shadowed\":{}}}",
        t_clone.as_secs_f64() * 1e3,
        t_apply.as_secs_f64() * 1e3,
        t0.elapsed().as_secs_f64() * 1e3,
        written,
        skipped
    ))
}
