//! What runs on libkrun's block worker thread, before and after each change the guest makes to
//! the disk: the dirty-block bitmap, the copy-before-write of a temporary mark's view (compare-only
//! marks), and the copy of each journal block into the tap's ring (the jbd2 tap).

use std::cell::UnsafeCell;
use std::collections::HashMap;
use std::io;
use std::os::unix::fs::FileExt;
use std::sync::atomic::{AtomicU32, AtomicU64, AtomicUsize, Ordering::*};
use std::sync::{Mutex, OnceLock};
use std::time::Instant;

use krun::{BlockChangeKind, BlockWriteHook};

use crate::ext4::BS;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
    Marks,
    Tap,
}

#[derive(Default)]
pub struct Stats {
    pub hook_calls: AtomicU64,
    pub hook_ns: AtomicU64,
    pub hook_bytes: AtomicU64,
    pub written_calls: AtomicU64,
    pub written_ns: AtomicU64,
    pub payload_blocks: AtomicU64,
    pub ring_drops: AtomicU64,
    pub ring_high: AtomicU64,
    pub unaligned: AtomicU64,
    pub cow_blocks: AtomicU64,
    pub cow_ns: AtomicU64,
    pub view_reads: AtomicU64,
}

/// A single-producer, single-consumer ring of 4 KiB journal blocks, each with its journal position.
pub struct Ring {
    slots: Box<[UnsafeCell<[u8; BS as usize]>]>,
    pos: Box<[AtomicU32]>,
    head: AtomicUsize,
    tail: AtomicUsize,
}

unsafe impl Sync for Ring {}

impl Ring {
    pub fn new(cap: usize) -> Ring {
        Ring {
            slots: (0..cap).map(|_| UnsafeCell::new([0; BS as usize])).collect(),
            pos: (0..cap).map(|_| AtomicU32::new(0)).collect(),
            head: AtomicUsize::new(0),
            tail: AtomicUsize::new(0),
        }
    }

    pub fn len(&self) -> usize {
        self.head.load(Acquire) - self.tail.load(Acquire)
    }

    /// Producer side only.
    fn push(&self, pos: u32, data: &[u8]) -> bool {
        let h = self.head.load(Relaxed);
        if h - self.tail.load(Acquire) == self.slots.len() {
            return false;
        }
        let i = h % self.slots.len();
        unsafe { (*self.slots[i].get()).copy_from_slice(data) };
        self.pos[i].store(pos, Relaxed);
        self.head.store(h + 1, Release);
        true
    }

    /// Consumer side only.
    pub fn pop(&self, mut f: impl FnMut(u32, &[u8])) -> bool {
        let t = self.tail.load(Relaxed);
        if t == self.head.load(Acquire) {
            return false;
        }
        let i = t % self.slots.len();
        f(self.pos[i].load(Relaxed), unsafe { &*self.slots[i].get() });
        self.tail.store(t + 1, Release);
        true
    }
}

pub struct View {
    set: Vec<u64>,
    /// Every block is kept as it was, not only the journal's: a full view.
    full: bool,
    copied: HashMap<u64, Box<[u8]>>,
}

pub struct MarkState {
    bits: Vec<u64>,
    discards: Vec<u64>,
    last: (u64, u64),
    view: Option<View>,
}

pub struct Observer {
    pub mode: Mode,
    /// Disk byte ranges of the journal, each with the journal position at its start.
    pub jranges: Vec<(u64, u64, u32)>,
    pub bits: Box<[AtomicU64]>,
    pub data_q: Mutex<Vec<(u8, u64, u64)>>,
    pub ring: Ring,
    pub tap: OnceLock<std::thread::Thread>,
    pub marks: Mutex<MarkState>,
    pub disk: std::fs::File,
    pub st: Stats,
}

/// The words and masks that set bits `first..=last`, a word at a time.
fn spans(first: u64, last: u64) -> impl Iterator<Item = (usize, u64)> {
    let (fw, lw) = (first / 64, last / 64);
    (fw..=lw).map(move |w| {
        let lo = if w == fw { first % 64 } else { 0 };
        let hi = if w == lw { last % 64 } else { 63 };
        let mask = if hi - lo == 63 { u64::MAX } else { ((1u64 << (hi - lo + 1)) - 1) << lo };
        (w as usize, mask)
    })
}

fn set_bits(bits: &mut [u64], first: u64, last: u64) {
    for (w, m) in spans(first, last) {
        if let Some(x) = bits.get_mut(w) {
            *x |= m;
        }
    }
}

fn bit(bits: &[u64], b: u64) -> bool {
    bits.get((b / 64) as usize).is_some_and(|w| w & (1 << (b % 64)) != 0)
}

impl Observer {
    pub fn new(mode: Mode, disk_path: &str, disk_len: u64, jranges: Vec<(u64, u64, u32)>, ring_slots: usize) -> io::Result<Observer> {
        let words = (disk_len / BS).div_ceil(64) as usize;
        Ok(Observer {
            mode,
            jranges,
            bits: (0..words).map(|_| AtomicU64::new(0)).collect(),
            data_q: Mutex::new(Vec::with_capacity(1 << 16)),
            ring: Ring::new(if mode == Mode::Tap { ring_slots } else { 1 }),
            tap: OnceLock::new(),
            marks: Mutex::new(MarkState { bits: vec![0; words], discards: vec![0; words], last: (0, 0), view: None }),
            disk: std::fs::File::open(disk_path)?,
            st: Stats::default(),
        })
    }

    fn journal_overlap(&self, off: u64, len: u64) -> bool {
        self.jranges.iter().any(|(s, l, _)| off < s + l && *s < off + len)
    }

    /// Starts a temporary mark: the blocks changed since the last one, and a view of them as they
    /// are now, kept by copy-before-write until `end_view`. The range of the change in flight is
    /// marked again for the next mark, since it may land after this moment.
    pub fn begin_view(&self) -> (Vec<u64>, Vec<u64>) {
        let mut s = self.marks.lock().unwrap();
        let words = s.bits.len();
        let old = std::mem::replace(&mut s.bits, vec![0; words]);
        let old_d = std::mem::replace(&mut s.discards, vec![0; words]);
        let (off, len) = s.last;
        if len > 0 {
            set_bits(&mut s.bits, off / BS, (off + len - 1) / BS);
        }
        s.view = Some(View { set: old.clone(), full: false, copied: HashMap::new() });
        (old, old_d)
    }

    /// A view of the whole disk at this moment, for rebuilding the shadow from it.
    pub fn begin_view_full(&self) -> (Vec<u64>, Vec<u64>) {
        let r = self.begin_view();
        self.marks.lock().unwrap().view.as_mut().unwrap().full = true;
        r
    }

    /// Bytes of the disk as they were at the view's moment.
    pub fn read_view_bytes(&self, off: u64, n: usize) -> Vec<u8> {
        let mut out = Vec::with_capacity(n);
        let mut b = off / BS;
        let mut skip = (off % BS) as usize;
        while out.len() < n {
            let blk = self.read_view(b).unwrap_or_else(|_| vec![0u8; BS as usize].into());
            let take = (BS as usize - skip).min(n - out.len());
            out.extend_from_slice(&blk[skip..skip + take]);
            skip = 0;
            b += 1;
        }
        out
    }

    /// One disk block (4 KiB, by disk block number) as it was at the mark.
    pub fn read_view(&self, b: u64) -> io::Result<Box<[u8]>> {
        let s = self.marks.lock().unwrap();
        self.st.view_reads.fetch_add(1, Relaxed);
        if let Some(c) = s.view.as_ref().and_then(|v| v.copied.get(&b)) {
            return Ok(c.clone());
        }
        let mut buf = vec![0u8; BS as usize];
        self.disk.read_exact_at(&mut buf, b * BS)?;
        Ok(buf.into())
    }

    /// For the benchmark: forget what the view kept, so the next writes copy again.
    pub fn reset_view_copies(&self) {
        if let Some(v) = self.marks.lock().unwrap().view.as_mut() {
            v.copied.clear();
        }
    }

    pub fn end_view(&self) {
        self.marks.lock().unwrap().view = None;
    }

    pub fn take_data(&self) -> Vec<(u8, u64, u64)> {
        std::mem::replace(&mut *self.data_q.lock().unwrap(), Vec::with_capacity(1 << 16))
    }
}

impl BlockWriteHook for Observer {
    fn before_write(&self, kind: BlockChangeKind, off: u64, len: u64) -> io::Result<bool> {
        let t0 = Instant::now();
        let mut want = false;
        if len > 0 {
            let (first, last) = (off / BS, (off + len - 1) / BS);
            match self.mode {
                Mode::Marks => {
                    let mut guard = self.marks.lock().unwrap();
                    let s = &mut *guard;
                    if kind == BlockChangeKind::Discard {
                        set_bits(&mut s.discards, first, last);
                    } else {
                        set_bits(&mut s.bits, first, last);
                    }
                    s.last = (off, len);
                    // The view keeps what the mark's reader reads: the journal's blocks. Its
                    // metadata comes from the journal, and a data block is only named, never read.
                    let journal = self.journal_overlap(off, len);
                    if let Some(v) = s.view.as_mut().filter(|v| journal || v.full) {
                        let c0 = Instant::now();
                        for b in first..=last {
                            if !v.full && !self.journal_overlap(b * BS, BS) {
                                continue;
                            }
                            if (v.full || bit(&v.set, b)) && !v.copied.contains_key(&b) {
                                let mut buf = vec![0u8; BS as usize];
                                self.disk.read_exact_at(&mut buf, b * BS)?;
                                v.copied.insert(b, buf.into());
                                self.st.cow_blocks.fetch_add(1, Relaxed);
                            }
                        }
                        self.st.cow_ns.fetch_add(c0.elapsed().as_nanos() as u64, Relaxed);
                    }
                }
                Mode::Tap => {
                    for (w, m) in spans(first, last) {
                        if let Some(x) = self.bits.get(w) {
                            x.fetch_or(m, Relaxed);
                        }
                    }
                    self.data_q.lock().unwrap().push((kind as u8, off, len));
                    want = kind == BlockChangeKind::Write && self.journal_overlap(off, len);
                }
            }
        }
        self.st.hook_calls.fetch_add(1, Relaxed);
        self.st.hook_bytes.fetch_add(len, Relaxed);
        self.st.hook_ns.fetch_add(t0.elapsed().as_nanos() as u64, Relaxed);
        Ok(want)
    }

    fn written(&self, off: u64, data: &[u8]) {
        let t0 = Instant::now();
        let end = off + data.len() as u64;
        let mut commit = false;
        for &(s, l, jpos) in &self.jranges {
            let a = off.max(s);
            let z = end.min(s + l);
            if a >= z {
                continue;
            }
            let mut b = a - (a - s) % BS;
            while b < z {
                let pos = jpos + ((b - s) / BS) as u32;
                let ok = if b >= off && b + BS <= end {
                    let blk = &data[(b - off) as usize..(b - off + BS) as usize];
                    if blk[0..4] == crate::jbd2::MAGIC.to_be_bytes() && blk[4..8] == 2u32.to_be_bytes() {
                        commit = true;
                    }
                    self.ring.push(pos, blk)
                } else {
                    // Part of a block: it has landed, so read the whole block back.
                    self.st.unaligned.fetch_add(1, Relaxed);
                    let mut buf = vec![0u8; BS as usize];
                    self.disk.read_exact_at(&mut buf, b).is_ok() && self.ring.push(pos, &buf)
                };
                if ok {
                    self.st.payload_blocks.fetch_add(1, Relaxed);
                } else {
                    self.st.ring_drops.fetch_add(1, Relaxed);
                }
                b += BS;
            }
        }
        let fill = self.ring.len() as u64;
        if fill > self.st.ring_high.load(Relaxed) {
            self.st.ring_high.store(fill, Relaxed);
        }
        if commit {
            if let Some(t) = self.tap.get() {
                t.unpark();
            }
        }
        self.st.written_calls.fetch_add(1, Relaxed);
        self.st.written_ns.fetch_add(t0.elapsed().as_nanos() as u64, Relaxed);
    }
}
