//! The host side of Silo's report region, version 2: the layout written by the guest kernel's
//! security/silo/silo.c (kernel/0001-security-silo-report-ring-v2.patch), and a thread that
//! drains its two rings in place.
//!
//! The region is guest memory: a guest kernel can write anything into it at any time. Every value
//! read here is checked before use, and the geometry comes from the size the host chose, never
//! from the guest's header.

use std::fs::File;
use std::io::{BufWriter, Write};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

pub const MAGIC: u64 = 0x3247_4e52_4f4c_4953; // "SILORNG2"
pub const STAT_OFF: usize = 4096;
pub const STAT_CPUS: usize = 64;
pub const STAT_SIZE: usize = 512;
pub const DATA_OFF: usize = 65536;
pub const REC: usize = 64;
pub const RINGS: usize = 2;
const OFF_EPOCH: usize = 32;
const OFF_MONO: usize = 40;
const RING_CTL: usize = 512;
const RING_HEAD: usize = 0;
const RING_DROPS_TOTAL: usize = 128;
const RING_TAIL: usize = 256;

pub const KINDS: [&str; 32] = [
    "?", "fork", "exec", "exit", "create", "link", "unlink", "rename", "rename_over", "write", "mmap_write",
    "mmap_shared", "tmpfile", "setattr", "connect", "?15", "cgroup", "sync", "tcp_syn", "egress", "blkwrite", "?21",
    "?22", "?23", "?24", "?25", "?26", "?27", "?28", "?29", "?30", "piece",
];

/// The data offset and slot count of each ring in a region of `len` bytes, as the guest
/// computes them: ring 0 the largest power of two of records within a quarter of the data, ring 1
/// the largest within the rest.
pub fn geometry(len: usize) -> [(usize, u64); RINGS] {
    let floor2 = |n: u64| if n == 0 { 0 } else { 1u64 << (63 - n.leading_zeros()) };
    let data = (len - DATA_OFF) as u64;
    let n0 = floor2(data / 4 / REC as u64);
    let n1 = floor2((data - n0 * REC as u64) / REC as u64);
    [(DATA_OFF, n0), (DATA_OFF + (n0 as usize) * REC, n1)]
}

#[derive(Default)]
pub struct RingStats {
    pub records: AtomicU64,
    pub by_kind: [AtomicU64; 32],
    pub gaps: AtomicU64,
    pub dropped: AtomicU64,
    pub bad: AtomicU64,
    pub waits: AtomicU64,
    pub max_fill: AtomicU64,
    pub tail: AtomicU64,
}

pub struct Region {
    base: usize,
    len: usize,
    geo: [(usize, u64); RINGS],
    /// Draining of each ring stops while false: a slow host, ring by ring.
    pub draining: [AtomicBool; RINGS],
    pub rings: [RingStats; RINGS],
    pub epochs: AtomicU64,
    pub thread_cpu_ns: AtomicU64,
}

fn thread_cpu_ns() -> u64 {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut ts) };
    ts.tv_sec as u64 * 1_000_000_000 + ts.tv_nsec as u64
}

impl Region {
    pub fn new(base: usize, len: usize) -> Region {
        Region {
            base,
            len,
            geo: geometry(len),
            draining: [AtomicBool::new(true), AtomicBool::new(true)],
            rings: Default::default(),
            epochs: AtomicU64::new(0),
            thread_cpu_ns: AtomicU64::new(0),
        }
    }

    fn word(&self, off: usize) -> &AtomicU64 {
        assert!(off + 8 <= self.len && off % 8 == 0);
        // SAFETY: the region stays mapped while the VM runs, which is the life of this process,
        // and every offset is checked against its length and alignment above.
        unsafe { &*((self.base + off) as *const AtomicU64) }
    }

    /// The guest's header and per-CPU counters, as JSON.
    pub fn header_json(&self) -> String {
        let w = |o| self.word(o).load(Ordering::Acquire);
        let mut emitted = [0u64; 32];
        let (mut coalesced, mut full, mut max_fill, mut argv_cut, mut argv_fault) = (0u64, [0u64; 2], [0u64; 2], 0u64, 0u64);
        for c in 0..STAT_CPUS {
            let b = STAT_OFF + c * STAT_SIZE;
            for (k, e) in emitted.iter_mut().enumerate() {
                *e += w(b + 8 * k);
            }
            coalesced += w(b + 256);
            for r in 0..RINGS {
                full[r] += w(b + 264 + 8 * r);
                max_fill[r] = max_fill[r].max(w(b + 280 + 8 * r));
            }
            argv_cut += w(b + 296);
            argv_fault += w(b + 304);
        }
        let kinds: Vec<String> =
            (1..32).filter(|k| emitted[*k] > 0).map(|k| format!("\"{}\":{}", KINDS[k], emitted[k])).collect();
        let rings: Vec<String> = (0..RINGS)
            .map(|r| {
                let c = RING_CTL + r * 512;
                format!(
                    "{{\"slots\":{},\"guest_slots\":{},\"head\":{},\"tail\":{},\"drops_total\":{},\"full\":{},\"guest_max_fill\":{}}}",
                    self.geo[r].1,
                    w(72 + 8 * r),
                    w(c + RING_HEAD),
                    w(c + RING_TAIL),
                    w(c + RING_DROPS_TOTAL),
                    full[r],
                    max_fill[r]
                )
            })
            .collect();
        format!(
            "{{\"magic_ok\":{},\"epoch\":{},\"mono\":{},\"coalesce\":{},\"argv_max\":{},\"names\":{},\"rawblk\":{},\"rings\":[{}],\"emitted\":{{{}}},\"emitted_sum\":{},\"coalesced\":{},\"argv_cut\":{},\"argv_fault\":{}}}",
            w(0) == MAGIC,
            w(OFF_EPOCH),
            w(OFF_MONO),
            w(24) >> 32,
            w(48) & 0xffff_ffff,
            w(48) >> 32,
            w(88) & 0xffff_ffff,
            rings.join(","),
            kinds.join(","),
            emitted.iter().sum::<u64>(),
            coalesced,
            argv_cut,
            argv_fault,
        )
    }

    pub fn stats_json(&self) -> String {
        let l = |a: &AtomicU64| a.load(Ordering::Relaxed);
        let rings: Vec<String> = self
            .rings
            .iter()
            .map(|s| {
                let kinds: Vec<String> = (1..32)
                    .filter(|k| l(&s.by_kind[*k]) > 0)
                    .map(|k| format!("\"{}\":{}", KINDS[k], l(&s.by_kind[k])))
                    .collect();
                format!(
                    "{{\"records\":{},\"kinds\":{{{}}},\"gaps\":{},\"dropped\":{},\"bad\":{},\"waits\":{},\"host_max_fill\":{},\"tail\":{}}}",
                    l(&s.records),
                    kinds.join(","),
                    l(&s.gaps),
                    l(&s.dropped),
                    l(&s.bad),
                    l(&s.waits),
                    l(&s.max_fill),
                    l(&s.tail)
                )
            })
            .collect();
        format!(
            "{{\"rings\":[{}],\"epochs\":{},\"drain_cpu_ns\":{},\"header\":{}}}",
            rings.join(","),
            l(&self.epochs),
            l(&self.thread_cpu_ns),
            self.header_json()
        )
    }

    /// Drains both rings until the process ends: every record in order, appended to
    /// `out/ring0.bin` and `out/ring1.bin` when `save`. Polls every `idle` when both are empty.
    pub fn drain(self: Arc<Region>, out: Option<String>, idle: Duration) {
        let mut files: Vec<Option<BufWriter<File>>> = (0..RINGS)
            .map(|r| out.as_ref().map(|d| BufWriter::with_capacity(1 << 20, File::create(format!("{d}/ring{r}.bin")).unwrap())))
            .collect();
        let mut tail = [0u64; RINGS];
        let mut epoch = 0u64;
        let mut buf = [0u8; REC];
        loop {
            self.thread_cpu_ns.store(thread_cpu_ns(), Ordering::Relaxed);
            if self.word(0).load(Ordering::Acquire) != MAGIC {
                std::thread::sleep(idle);
                continue;
            }
            let ep = self.word(OFF_EPOCH).load(Ordering::Acquire);
            if ep != epoch {
                epoch = ep;
                tail = [0; RINGS];
                self.epochs.fetch_add(1, Ordering::Relaxed);
                if let Some(d) = &out {
                    let _ = std::fs::write(
                        format!("{d}/ring-header.json"),
                        format!(
                            "{{\"epoch\":{},\"mono\":{},\"geometry\":[[{},{}],[{},{}]]}}\n",
                            ep,
                            self.word(OFF_MONO).load(Ordering::Acquire),
                            self.geo[0].0,
                            self.geo[0].1,
                            self.geo[1].0,
                            self.geo[1].1
                        ),
                    );
                }
            }
            let mut total = 0u64;
            for r in 0..RINGS {
                if !self.draining[r].load(Ordering::Relaxed) {
                    continue;
                }
                let (data_off, nslots) = self.geo[r];
                let mask = nslots - 1;
                let st = &self.rings[r];
                let ctl = RING_CTL + r * 512;
                let head = self.word(ctl + RING_HEAD).load(Ordering::Acquire);
                let fill = head.wrapping_sub(tail[r]);
                if fill > nslots {
                    // Not something the guest's protocol can produce: count it and wait.
                    st.bad.fetch_add(1, Ordering::Relaxed);
                    continue;
                }
                st.max_fill.fetch_max(fill, Ordering::Relaxed);
                let mut n = 0u64;
                while tail[r] != head {
                    let off = data_off + ((tail[r] & mask) as usize) * REC;
                    if self.word(off).load(Ordering::Acquire) != tail[r] + 1 {
                        // A producer has reserved this slot and not finished writing it.
                        st.waits.fetch_add(1, Ordering::Relaxed);
                        break;
                    }
                    for (i, chunk) in buf.chunks_exact_mut(8).enumerate() {
                        chunk.copy_from_slice(&self.word(off + 8 * i).load(Ordering::Relaxed).to_le_bytes());
                    }
                    let kind = u16::from_le_bytes([buf[8], buf[9]]) as usize;
                    let drops = u32::from_le_bytes([buf[12], buf[13], buf[14], buf[15]]) as u64;
                    if kind > 0 && kind < 32 && !KINDS[kind].starts_with('?') {
                        st.by_kind[kind].fetch_add(1, Ordering::Relaxed);
                    } else {
                        st.bad.fetch_add(1, Ordering::Relaxed);
                    }
                    if drops > 0 {
                        st.gaps.fetch_add(1, Ordering::Relaxed);
                        st.dropped.fetch_add(drops, Ordering::Relaxed);
                    }
                    if let Some(w) = files[r].as_mut() {
                        let _ = w.write_all(&buf);
                    }
                    tail[r] += 1;
                    n += 1;
                }
                if n > 0 {
                    // Only for this boot's rings: a guest that restarted its rings keeps its tails.
                    if self.word(OFF_EPOCH).load(Ordering::Acquire) == epoch {
                        self.word(ctl + RING_TAIL).store(tail[r], Ordering::Release);
                    }
                    st.tail.store(tail[r], Ordering::Relaxed);
                    st.records.fetch_add(n, Ordering::Relaxed);
                    total += n;
                }
            }
            if total == 0 {
                for w in files.iter_mut().flatten() {
                    let _ = w.flush();
                }
                std::thread::sleep(idle);
            }
        }
    }
}
