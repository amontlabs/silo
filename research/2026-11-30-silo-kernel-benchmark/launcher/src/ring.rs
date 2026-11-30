//! The host side of Silo's report ring: the layout written by the guest kernel's
//! security/silo/silo.c, and a thread that drains it in place.
//!
//! The ring is guest memory: a guest kernel can write anything into it at any time. Every value
//! read here is checked before use, and the geometry comes from the size the host chose, never
//! from the guest's header.

use std::fs::File;
use std::io::{BufWriter, Write};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

pub const MAGIC: u64 = 0x3147_4e52_4f4c_4953; // "SILORNG1"
pub const STAT_OFF: usize = 4096;
pub const STAT_CPUS: usize = 64;
pub const STAT_SIZE: usize = 256;
pub const DATA_OFF: usize = 32768;
pub const REC: usize = 64;
const OFF_EPOCH: usize = 32;
const OFF_HEAD: usize = 128;
const OFF_DROPS_TOTAL: usize = 256;
const OFF_TAIL: usize = 384;

pub const KINDS: [&str; 15] = [
    "?", "fork", "exec", "exit", "create", "link", "unlink", "rename", "rename_over", "write", "mmap_write",
    "mmap_shared", "tmpfile", "setattr", "connect",
];

/// How many 64-byte slots a region of `len` bytes holds, as the guest computes it.
pub fn slots(len: usize) -> u64 {
    let n = ((len - DATA_OFF) / REC) as u64;
    if n == 0 { 0 } else { 1u64 << (63 - n.leading_zeros()) }
}

pub struct Ring {
    base: usize,
    len: usize,
    mask: u64,
    /// Draining stops while false: the flood test's slow host.
    pub draining: AtomicBool,
    pub records: AtomicU64,
    pub by_kind: [AtomicU64; 16],
    pub gaps: AtomicU64,
    pub dropped: AtomicU64,
    pub bad: AtomicU64,
    pub waits: AtomicU64,
    pub max_fill: AtomicU64,
    pub epochs: AtomicU64,
    pub thread_cpu_ns: AtomicU64,
    pub tail: AtomicU64,
}

fn thread_cpu_ns() -> u64 {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut ts) };
    ts.tv_sec as u64 * 1_000_000_000 + ts.tv_nsec as u64
}

impl Ring {
    pub fn new(base: usize, len: usize) -> Ring {
        Ring {
            base,
            len,
            mask: slots(len) - 1,
            draining: AtomicBool::new(true),
            records: AtomicU64::new(0),
            by_kind: Default::default(),
            gaps: AtomicU64::new(0),
            dropped: AtomicU64::new(0),
            bad: AtomicU64::new(0),
            waits: AtomicU64::new(0),
            max_fill: AtomicU64::new(0),
            epochs: AtomicU64::new(0),
            thread_cpu_ns: AtomicU64::new(0),
            tail: AtomicU64::new(0),
        }
    }

    fn word(&self, off: usize) -> &AtomicU64 {
        assert!(off + 8 <= self.len && off % 8 == 0);
        // SAFETY: the region stays mapped while the VM runs, which is the life of this process,
        // and every offset is checked against its length and alignment above.
        unsafe { &*((self.base + off) as *const AtomicU64) }
    }

    /// The header's and the per-CPU counters' values, as JSON.
    pub fn header_json(&self) -> String {
        let w = |o| self.word(o).load(Ordering::Acquire);
        let mut emitted = [0u64; 16];
        let (mut coalesced, mut full, mut max_fill) = (0u64, 0u64, 0u64);
        for c in 0..STAT_CPUS {
            let b = STAT_OFF + c * STAT_SIZE;
            for (k, e) in emitted.iter_mut().enumerate() {
                *e += w(b + 8 * k);
            }
            coalesced += w(b + 128);
            full += w(b + 136);
            max_fill = max_fill.max(w(b + 144));
        }
        let kinds: Vec<String> =
            (1..KINDS.len()).map(|k| format!("\"{}\":{}", KINDS[k], emitted[k])).collect();
        format!(
            "{{\"magic_ok\":{},\"nslots\":{},\"guest_nslots\":{},\"head\":{},\"tail\":{},\"drops_total\":{},\"emitted\":{{{}}},\"emitted_sum\":{},\"coalesced\":{},\"full\":{},\"guest_max_fill\":{},\"coalesce\":{}}}",
            w(0) == MAGIC,
            self.mask + 1,
            w(16),
            w(OFF_HEAD),
            w(OFF_TAIL),
            w(OFF_DROPS_TOTAL),
            kinds.join(","),
            emitted.iter().sum::<u64>(),
            coalesced,
            full,
            max_fill,
            self.word(40).load(Ordering::Acquire) >> 32,
        )
    }

    pub fn stats_json(&self) -> String {
        let l = |a: &AtomicU64| a.load(Ordering::Relaxed);
        let kinds: Vec<String> =
            (1..KINDS.len()).map(|k| format!("\"{}\":{}", KINDS[k], l(&self.by_kind[k]))).collect();
        format!(
            "{{\"records\":{},\"bytes\":{},\"kinds\":{{{}}},\"gaps\":{},\"dropped\":{},\"bad\":{},\"waits\":{},\"host_max_fill\":{},\"epochs\":{},\"drain_cpu_ns\":{},\"header\":{}}}",
            l(&self.records),
            l(&self.records) * REC as u64,
            kinds.join(","),
            l(&self.gaps),
            l(&self.dropped),
            l(&self.bad),
            l(&self.waits),
            l(&self.max_fill),
            l(&self.epochs),
            l(&self.thread_cpu_ns),
            self.header_json()
        )
    }

    /// Drains the ring until the process ends: every record in order, appended to `out` when
    /// given. Polls every `idle` when the ring is empty.
    pub fn drain(self: Arc<Ring>, out: Option<File>, idle: Duration) {
        let mut out = out.map(|f| BufWriter::with_capacity(1 << 20, f));
        let mut tail = 0u64;
        let mut epoch = 0u64;
        let mut buf = [0u8; REC];
        loop {
            self.thread_cpu_ns.store(thread_cpu_ns(), Ordering::Relaxed);
            if !self.draining.load(Ordering::Relaxed) || self.word(0).load(Ordering::Acquire) != MAGIC {
                std::thread::sleep(idle);
                continue;
            }
            let ep = self.word(OFF_EPOCH).load(Ordering::Acquire);
            if ep != epoch {
                epoch = ep;
                tail = 0;
                self.epochs.fetch_add(1, Ordering::Relaxed);
            }
            let head = self.word(OFF_HEAD).load(Ordering::Acquire);
            let fill = head.wrapping_sub(tail);
            if fill > self.mask + 1 {
                // Not something the guest's protocol can produce: count it and wait.
                self.bad.fetch_add(1, Ordering::Relaxed);
                std::thread::sleep(idle);
                continue;
            }
            self.max_fill.fetch_max(fill, Ordering::Relaxed);
            let mut n = 0u64;
            while tail != head {
                let off = DATA_OFF + ((tail & self.mask) as usize) * REC;
                if self.word(off).load(Ordering::Acquire) != tail + 1 {
                    // A producer has reserved this slot and not finished writing it.
                    self.waits.fetch_add(1, Ordering::Relaxed);
                    break;
                }
                for (i, chunk) in buf.chunks_exact_mut(8).enumerate() {
                    chunk.copy_from_slice(&self.word(off + 8 * i).load(Ordering::Relaxed).to_le_bytes());
                }
                let kind = u16::from_le_bytes([buf[16], buf[17]]) as usize;
                let drops = u32::from_le_bytes([buf[20], buf[21], buf[22], buf[23]]) as u64;
                if kind < KINDS.len() && kind > 0 {
                    self.by_kind[kind].fetch_add(1, Ordering::Relaxed);
                } else {
                    self.bad.fetch_add(1, Ordering::Relaxed);
                }
                if drops > 0 {
                    self.gaps.fetch_add(1, Ordering::Relaxed);
                    self.dropped.fetch_add(drops, Ordering::Relaxed);
                }
                if let Some(w) = out.as_mut() {
                    let _ = w.write_all(&buf);
                }
                tail += 1;
                n += 1;
            }
            if n > 0 {
                // Only for this boot's ring: a guest that restarted its ring keeps its new tail.
                if self.word(OFF_EPOCH).load(Ordering::Acquire) == epoch {
                    self.word(OFF_TAIL).store(tail, Ordering::Release);
                }
                self.tail.store(tail, Ordering::Relaxed);
                self.records.fetch_add(n, Ordering::Relaxed);
            } else {
                if let Some(w) = out.as_mut() {
                    let _ = w.flush();
                }
                std::thread::sleep(idle);
            }
        }
    }
}
