//! The thread that turns what the hook saw into file facts: the jbd2 tap, which applies each
//! transaction when its commit block arrives, or the compare-only marks, which every period read
//! the journal and the written blocks from a temporary view of the disk.

use std::collections::{BTreeMap, HashMap};
use std::fs::File;
use std::io::{BufWriter, Write};
use std::sync::Arc;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::mpsc::{Receiver, Sender};
use std::time::{Duration, Instant};

use crate::ext4::{BS, Blk, be32};
use crate::facts::{Fact, Facts, now_ns};
use crate::jbd2::{self, MAGIC, Parse};
use crate::observer::{Mode, Observer};
use crate::shadow::Shadow;

/// No transaction for this long while blocks are written: a gap.
const STALL: Duration = Duration::from_secs(30);

pub enum Cmd {
    /// Process everything seen so far; `true` also settles blocks still waiting for an owner.
    Drain(bool, Sender<String>),
    Snapshot(String, Sender<String>),
    Resync(String, Sender<String>),
    Label(String, Sender<String>),
    Stats(Sender<String>),
}

pub fn thread_cpu_ns() -> u64 {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut ts) };
    ts.tv_sec as u64 * 1_000_000_000 + ts.tv_nsec as u64
}

struct Proc {
    obs: Arc<Observer>,
    sh: Shadow,
    facts: Facts,
    commits: BufWriter<File>,
    disk_path: String,
    label: String,
    next_seq: Option<u32>,
    next_pos: Option<u32>,
    stale: bool,
    gaps: u64,
    txns: u64,
    blocks_applied: u64,
    checksums: u64,
    bytes_read: u64,
    work_ns: u64,
    rounds: u64,
    tally: crate::shadow::WriteTally,
    // tap
    jcache: HashMap<u32, Blk>,
    seq_first: BTreeMap<u32, u32>,
    seen_drops: u64,
    last_commit: Instant,
    // marks
    mark: u64,
    resyncs: u64,
    last_txn: Instant,
    stall_said: bool,
    wraps: u64,
    rebuild_log: Vec<String>,
    rejected: u64,
}

impl Proc {
    fn gap(&mut self, why: &str) {
        let src = self.src();
        self.facts.put(Fact::gap(src, why));
        self.facts.flush();
        self.gaps += 1;
        self.stale = true;
    }

    fn src(&self) -> (&'static str, u64) {
        match self.obs.mode {
            Mode::Tap => ("c", self.next_seq.map(|s| s as u64).unwrap_or(0)),
            Mode::Marks => ("m", self.mark),
        }
    }

    fn apply(&mut self, t: jbd2::Txn) {
        let src = match self.obs.mode {
            Mode::Tap => ("c", t.seq as u64),
            Mode::Marks => ("m", self.mark),
        };
        let before = self.facts.lines;
        self.facts.commit = (self.obs.mode == Mode::Marks).then_some(t.seq as u64);
        let r = self.sh.apply(&t, &mut self.facts, src);
        self.facts.commit = None;
        if let Err(e) = r {
            self.gap(&format!("shadow {} at commit {}", e.0, t.seq));
            return;
        }
        self.txns += 1;
        if t.end < t.start {
            self.wraps += 1;
        }
        self.blocks_applied += t.blocks.len() as u64;
        self.checksums += t.checksums as u64;
        let _ = writeln!(
            self.commits,
            "{}\t{}\t{}.{:09}\t{}\t{}\t{}",
            self.obs.mode as u8, t.seq, t.commit_sec, t.commit_nsec, now_ns(), t.blocks.len(), self.facts.lines - before
        );
    }

    fn attribute(&mut self, ranges: Vec<(u8, u64, u64)>, committed: bool, last: bool) {
        let src = self.src();
        let src = if self.obs.mode == Mode::Tap { ("c", self.next_seq.map(|s| s.wrapping_sub(1) as u64).unwrap_or(0)) } else { src };
        let t = self.sh.attribute(&ranges, &mut self.facts, src, committed, last);
        // Blocks keep being written while no transaction commits: what changed cannot be told
        // from outside until one does. Said once per stall.
        if committed {
            self.stall_said = false;
            self.last_txn = Instant::now();
        } else if !self.stall_said && self.sh.pending_count() > 0 && self.last_txn.elapsed() > STALL {
            self.stall_said = true;
            let n = self.sh.pending_count();
            let src = self.src();
            self.facts.put(Fact::gap(src, &format!("commits-stalled {n} blocks written, no commit for {} s", self.last_txn.elapsed().as_secs())));
            self.gaps += 1;
        }
        let a = &mut self.tally;
        a.file_blocks += t.file_blocks;
        a.meta_blocks += t.meta_blocks;
        a.journal_blocks += t.journal_blocks;
        a.freed_file_blocks += t.freed_file_blocks;
        a.unowned_blocks += t.unowned_blocks;
        a.outside_blocks += t.outside_blocks;
        a.discard_blocks += t.discard_blocks;
        a.folded_writes += t.folded_writes;
        a.transient_blocks += t.transient_blocks;
        self.rounds += 1;
    }

    // --- the jbd2 tap ----------------------------------------------------------------------------

    fn on_block(&mut self, pos: u32, data: &[u8]) {
        if pos == 0 {
            if let Ok(j) = jbd2::JSuper::parse(data) {
                if j.errno != 0 {
                    self.gap(&format!("journal-aborted errno {}", j.errno));
                }
            }
            return;
        }
        self.jcache.insert(pos, Blk::from(data));
        if be32(data, 0) == MAGIC {
            let seq = be32(data, 8);
            self.seq_first.entry(seq).or_insert(pos);
            if be32(data, 4) == 2 {
                self.commit(seq);
            }
        }
    }

    /// A commit block of `seq` arrived. Only a transaction whose every checksum holds moves the
    /// tap on: a commit block written by anyone else (root inside the guest can write the journal's
    /// area with `dd`) is counted and ignored, and so is one that arrives before the rest of its
    /// transaction. A sequence behind the expected one is stale; one far ahead is not believed.
    fn commit(&mut self, seq: u32) {
        self.last_commit = Instant::now();
        if let Some(e) = self.next_seq {
            if seq.wrapping_sub(e) >= 1 << 16 {
                self.rejected += 1;
                return;
            }
        }
        let start = match self.next_pos {
            Some(p) if self.jcache.get(&p).is_some_and(|b| be32(b, 0) == MAGIC && be32(b, 8) == seq) => p,
            _ => match self.seq_first.get(&seq) {
                Some(p) => *p,
                None => {
                    self.rejected += 1;
                    return;
                }
            },
        };
        let jsb = self.sh.jsb.clone();
        let jcache = &self.jcache;
        let parsed = jbd2::parse_txn(&jsb, &mut |p| jcache.get(&p).cloned(), start, seq);
        let Parse::Done(t) = parsed else {
            self.rejected += 1;
            return;
        };
        if let Some(e) = self.next_seq {
            if seq != e {
                // A valid transaction past the one expected: those between were never seen.
                self.gap(&format!("journal-sequence {e} then {seq}"));
            }
        }
        self.next_seq = Some(seq.wrapping_add(1));
        while self.seq_first.first_key_value().is_some_and(|(k, _)| *k <= seq) {
            self.seq_first.pop_first();
        }
        for p in &t.positions {
            self.jcache.remove(p);
        }
        self.next_pos = Some(t.end);
        if !self.stale {
            self.apply(t);
            let data = self.obs.take_data();
            self.attribute(data, true, false);
        }
        self.facts.flush();
        let _ = self.commits.flush();
    }

    fn drain_tap(&mut self) {
        let obs = self.obs.clone();
        while obs.ring.pop(|pos, data| self.on_block(pos, data)) {}
        let drops = obs.st.ring_drops.load(Relaxed);
        if drops > self.seen_drops {
            self.seen_drops = drops;
            self.gap(&format!("ring-full {drops} blocks dropped"));
        }
    }

    // --- compare-only marks ----------------------------------------------------------------------

    fn run_mark(&mut self, last: bool) {
        self.mark += 1;
        if self.stale {
            // The stream was lost: rebuild from a full view of this moment, kept by
            // copy-before-write while it is read, then name the owners of what was written.
            let (bits, discards) = self.obs.begin_view_full();
            let obs = self.obs.clone();
            let read = |off: u64, n: usize| obs.read_view_bytes(off, n);
            let r = self.rebuild(&read);
            self.obs.end_view();
            self.rebuild_log.push(r);
            let ranges = bit_ranges(&bits, &discards);
            self.attribute(ranges, true, last);
            self.facts.flush();
            return;
        }
        let txns_before = self.txns;
        let (bits, discards) = self.obs.begin_view();
        let part_blk = self.sh.part_off / BS;
        let jsb = self.sh.jsb.clone();
        let jmap = self.sh.jmap.clone();
        let obs = self.obs.clone();
        // The journal positions written since the last mark.
        let mut dirty: Vec<u32> = vec![];
        for &(s, l, jpos) in &obs.jranges {
            for d in s / BS..(s + l) / BS {
                if bits.get((d / 64) as usize).is_some_and(|w| w & (1 << (d % 64)) != 0) {
                    dirty.push(jpos + (d - s / BS) as u32);
                }
            }
        }
        let mut cache: HashMap<u32, Blk> = HashMap::new();
        let mut read = 0u64;
        let mut get = |p: u32| -> Option<Blk> {
            if let Some(b) = cache.get(&p) {
                return Some(b.clone());
            }
            let b: Blk = obs.read_view(part_blk + *jmap.get(p as usize)?).ok()?.into();
            read += 1;
            cache.insert(p, b.clone());
            Some(b)
        };
        let is_of = |b: &Blk, seq: u32| be32(b, 0) == MAGIC && be32(b, 8) == seq && matches!(be32(b, 4), 1 | 2 | 5);
        if dirty.contains(&0) {
            if let Some(Ok(j)) = get(0).map(|b| jbd2::JSuper::parse(&b)) {
                if j.errno != 0 {
                    self.gap(&format!("journal-aborted errno {}", j.errno));
                }
            }
        }
        let mut seq = self.next_seq.unwrap_or(jsb.sequence);
        let mut pos = self.next_pos;
        if pos.is_none() {
            // The first mark after boot: a cleanly closed journal restarts at its recorded head
            // with the sequence after the one recorded (Linux 7.0), so start from the lowest
            // sequence written since.
            let seq0 = seq;
            let mut lowest: Option<u32> = None;
            for p in dirty.iter().copied().filter(|p| *p != 0) {
                if let Some(b) = get(p) {
                    let sq = be32(&b, 8);
                    if be32(&b, 0) == MAGIC && sq.wrapping_sub(seq0) < 1 << 30 && lowest.is_none_or(|l| sq.wrapping_sub(seq0) < l.wrapping_sub(seq0)) {
                        lowest = Some(sq);
                    }
                }
            }
            if let Some(l) = lowest {
                seq = l;
            }
        }
        loop {
            // Where transaction `seq` starts: where the last one ended, or else the first block of
            // it among those written since the last mark.
            let here = pos.and_then(|p| get(p).filter(|b| is_of(b, seq)).map(|_| p));
            let start = here.or_else(|| {
                dirty.iter().copied().filter(|p| *p != 0).find(|p| {
                    get(*p).is_some_and(|b| is_of(&b, seq))
                        && !get(if *p == jsb.first { jsb.maxlen - 1 } else { p - 1 }).is_some_and(|b| is_of(&b, seq))
                })
            });
            let Some(start) = start else {
                // Nothing of `seq` written: none committed yet, unless later ones were.
                let later = dirty.iter().any(|p| {
                    *p != 0 && get(*p).is_some_and(|b| be32(&b, 0) == MAGIC && be32(&b, 8).wrapping_sub(seq) < 1 << 30 && be32(&b, 8) != seq)
                });
                if later {
                    self.gap(&format!("journal-lost {seq} at mark {}", self.mark));
                }
                break;
            };
            match jbd2::parse_txn(&jsb, &mut get, start, seq) {
                Parse::Done(t) => {
                    pos = Some(t.end);
                    seq = seq.wrapping_add(1);
                    if !self.stale {
                        self.apply(t);
                    }
                }
                Parse::Bad(r) => {
                    self.gap(&r);
                    break;
                }
                _ => {
                    pos = Some(start);
                    break;
                }
            }
        }
        self.next_pos = pos;
        self.next_seq = Some(seq);
        self.bytes_read += read * BS;
        // The blocks written since the last mark, as ranges on the disk.
        let ranges = bit_ranges(&bits, &discards);
        if !self.stale {
            let committed = self.txns > txns_before;
            self.attribute(ranges, committed, last);
        }
        self.obs.end_view();
        self.facts.flush();
        let _ = self.commits.flush();
    }

    // --- both --------------------------------------------------------------------------------------

    fn drain(&mut self, last: bool) {
        match self.obs.mode {
            Mode::Tap => {
                self.drain_tap();
                if last {
                    let data = self.obs.take_data();
                    self.attribute(data, true, true);
                }
            }
            Mode::Marks => self.run_mark(last),
        }
        self.facts.flush();
    }

    /// Rebuilds the shadow from the disk and writes the facts the stream missed: the checkpoint
    /// fallback. `read` must give a consistent disk: the computer paused, or a full view.
    fn rebuild(&mut self, read: &dyn Fn(u64, usize) -> Vec<u8>) -> String {
        let t0 = Instant::now();
        let fresh = match Shadow::load(read, &self.label) {
            Ok(s) => s,
            Err(e) => return format!("error {}", e.0),
        };
        self.resyncs += 1;
        let n = Shadow::reconcile(&self.sh, &fresh, &mut self.facts, ("k", self.resyncs));
        let mut fresh = fresh;
        fresh.round = self.sh.round;
        self.sh = fresh;
        self.next_pos = self.sh.log_end;
        self.next_seq = Some(self.sh.jsb.sequence);
        if self.obs.mode == Mode::Tap {
            let s0 = self.sh.jsb.sequence;
            self.jcache.retain(|_, b| be32(b, 0) != MAGIC || be32(b, 8).wrapping_sub(s0) < 1 << 30);
            self.next_seq = None;
            self.next_pos = None;
        }
        self.stale = false;
        let _ = self.obs.take_data();
        self.facts.flush();
        format!("rebuilt in {} ms, {} reconcile facts", t0.elapsed().as_millis(), n)
    }

    /// The checkpoint fallback with the computer paused: the disk as it is.
    fn resync(&mut self) -> String {
        let f = match File::open(&self.disk_path) {
            Ok(f) => f,
            Err(e) => return format!("error {e}"),
        };
        let read = |off: u64, n: usize| {
            let mut b = vec![0u8; n];
            let _ = std::os::unix::fs::FileExt::read_exact_at(&f, &mut b, off);
            b
        };
        self.rebuild(&read)
    }

    fn stats(&self) -> String {
        let st = &self.obs.st;
        let t = &self.tally;
        let ops: Vec<String> = self.facts.by_op.iter().map(|(k, v)| format!("\"{k}\":{v}")).collect();
        format!(
            "{{\"rejected_commit_blocks\":{},\"rebuilds\":{:?},\"resyncs\":{},\"proc_cpu_ns\":{},\"work_ns\":{},\"wraps\":{},\"pending\":{},\"txns\":{},\"blocks_applied\":{},\"checksums\":{},\"gaps\":{},\"stale\":{},\"fact_lines\":{},\"fact_bytes\":{},\"ops\":{{{}}},\"bytes_read\":{},\"rounds\":{},\"marks\":{},\"jcache\":{},\"inodes\":{},\"dirs\":{},\"shadow_blocks\":{},\
\"file_blocks\":{},\"meta_blocks\":{},\"journal_blocks\":{},\"freed_file_blocks\":{},\"unowned_blocks\":{},\"outside_blocks\":{},\"discard_blocks\":{},\"folded_writes\":{},\"transient_blocks\":{},\
\"hook_calls\":{},\"hook_ns\":{},\"hook_bytes\":{},\"written_calls\":{},\"written_ns\":{},\"payload_blocks\":{},\"ring_drops\":{},\"ring_high\":{},\"unaligned\":{},\"cow_blocks\":{},\"cow_ns\":{},\"view_reads\":{}}}",
            self.rejected, self.rebuild_log, self.resyncs, thread_cpu_ns(), self.work_ns, self.wraps, self.sh.pending_count(), self.txns, self.blocks_applied, self.checksums, self.gaps, self.stale, self.facts.lines, self.facts.bytes, ops.join(","),
            self.bytes_read, self.rounds, self.mark, self.jcache.len(), self.sh.inodes.len(), self.sh.dirs.len(), self.sh.blocks.len(),
            t.file_blocks, t.meta_blocks, t.journal_blocks, t.freed_file_blocks, t.unowned_blocks, t.outside_blocks, t.discard_blocks, t.folded_writes, t.transient_blocks,
            st.hook_calls.load(Relaxed), st.hook_ns.load(Relaxed), st.hook_bytes.load(Relaxed), st.written_calls.load(Relaxed), st.written_ns.load(Relaxed),
            st.payload_blocks.load(Relaxed), st.ring_drops.load(Relaxed), st.ring_high.load(Relaxed), st.unaligned.load(Relaxed), st.cow_blocks.load(Relaxed),
            st.cow_ns.load(Relaxed), st.view_reads.load(Relaxed)
        )
    }
}

/// The blocks set in two bitmaps as disk ranges: (0, offset, length) written, (2, ...) discarded.
fn bit_ranges(bits: &[u64], discards: &[u64]) -> Vec<(u8, u64, u64)> {
    let mut ranges: Vec<(u8, u64, u64)> = vec![];
    for (kind, set) in [(0u8, bits), (2u8, discards)] {
        for (w, word) in set.iter().enumerate() {
            let mut x = *word;
            if kind == 2 {
                x &= !bits[w];
            }
            while x != 0 {
                let i = x.trailing_zeros() as u64;
                x &= x - 1;
                let b = w as u64 * 64 + i;
                match ranges.last_mut() {
                    Some(r) if r.0 == kind && r.1 + r.2 == b * BS => r.2 += BS,
                    _ => ranges.push((kind, b * BS, BS)),
                }
            }
        }
    }
    ranges
}

pub struct Setup {
    pub obs: Arc<Observer>,
    pub sh: Shadow,
    pub facts: Facts,
    pub commits_path: String,
    pub disk_path: String,
    pub label: String,
    pub mark_ms: u64,
}

pub fn run(s: Setup, rx: Receiver<Cmd>) {
    let next_seq = Some(s.sh.jsb.sequence);
    let mut p = Proc {
        obs: s.obs,
        commits: BufWriter::new(File::create(&s.commits_path).unwrap()),
        sh: s.sh,
        facts: s.facts,
        disk_path: s.disk_path,
        label: s.label,
        next_seq: None,
        next_pos: None,
        stale: false,
        gaps: 0,
        txns: 0,
        blocks_applied: 0,
        checksums: 0,
        bytes_read: 0,
        work_ns: 0,
        rounds: 0,
        tally: Default::default(),
        jcache: HashMap::new(),
        seq_first: BTreeMap::new(),
        seen_drops: 0,
        last_commit: Instant::now(),
        mark: 0,
        resyncs: 0,
        last_txn: Instant::now(),
        stall_said: false,
        wraps: 0,
        rebuild_log: vec![],
        rejected: 0,
    };
    if p.obs.mode == Mode::Marks {
        p.next_seq = next_seq;
    }
    let _ = p.obs.tap.set(std::thread::current());
    let period = Duration::from_millis(s.mark_ms);
    let mut next_mark = Instant::now() + period;
    loop {
        let c0 = thread_cpu_ns();
        match p.obs.mode {
            Mode::Tap => {
                p.drain_tap();
                // Data written with no commit for a whole period still gets its owner named.
                if p.last_commit.elapsed() > period {
                    let data = p.obs.take_data();
                    if (!data.is_empty() || p.sh.pending_count() > 0) && !p.stale {
                        p.attribute(data, false, false);
                        p.facts.flush();
                    }
                    p.last_commit = Instant::now();
                }
            }
            Mode::Marks => {
                if Instant::now() >= next_mark {
                    p.run_mark(false);
                    next_mark += period;
                    if next_mark < Instant::now() {
                        next_mark = Instant::now() + period;
                    }
                }
            }
        }
        while let Ok(cmd) = rx.try_recv() {
            match cmd {
                Cmd::Drain(last, tx) => {
                    p.drain(last);
                    let _ = tx.send(format!("{} {}", p.next_seq.unwrap_or(0), p.mark));
                }
                Cmd::Snapshot(path, tx) => {
                    let r = File::create(&path).and_then(|f| {
                        let mut w = BufWriter::new(f);
                        let n = p.sh.export(&mut w)?;
                        w.flush()?;
                        Ok(n)
                    });
                    let _ = tx.send(match r {
                        Ok(n) => format!("{n} paths{}", if p.stale { " (stale)" } else { "" }),
                        Err(e) => format!("error {e}"),
                    });
                }
                Cmd::Resync(_, tx) => {
                    let r = p.resync();
                    let _ = tx.send(r);
                }
                Cmd::Label(text, tx) => {
                    p.facts.label(&text);
                    p.facts.flush();
                    let _ = tx.send("ok".into());
                }
                Cmd::Stats(tx) => {
                    let _ = tx.send(p.stats());
                }
            }
        }
        p.work_ns += thread_cpu_ns() - c0;
        let wait = match p.obs.mode {
            Mode::Tap => Duration::from_millis(20),
            Mode::Marks => next_mark.saturating_duration_since(Instant::now()).min(Duration::from_millis(20)),
        };
        if p.obs.mode == Mode::Tap && p.obs.ring.len() > 0 {
            continue;
        }
        std::thread::park_timeout(wait);
    }
}
