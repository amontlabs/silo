//! `silo-observe hookbench DIR`: what each observer's hook adds to one 4 KiB write, on this
//! machine, calling the same code libkrun calls in the benchmark computers. The disk is a sparse
//! 24 GiB file in DIR, the size of theirs; the journal is its 64 MiB at the offset Ubuntu's image
//! puts it. A thread drains the tap's ring and queue every millisecond, as the tap thread would.
//!
//! mach_absolute_time ticks every 41.7 ns here, so each case is timed in batches of 256 calls
//! (the median of the batch means), and once per call for the tail (p99, max).

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::time::Instant;

use krun::{BlockChangeKind, BlockWriteHook};

use crate::ext4::BS;
use crate::observer::{Mode, Observer};

const DISK: u64 = 24 << 30;
const JOURNAL: u64 = 1_074_790_400 + 262_144 * BS;
const JLEN: u64 = 64 << 20;
const N: usize = 200_000;
const BATCH: usize = 256;

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
}

fn report(name: &str, per_call: &mut [u64], batch_means: &mut [f64]) {
    per_call.sort();
    batch_means.sort_by(|a, b| a.partial_cmp(b).unwrap());
    println!(
        "{name:<34} median {:>8.1} ns   p99 {:>8} ns   max {:>9} ns   ({} calls)",
        batch_means[batch_means.len() / 2],
        per_call[per_call.len() * 99 / 100],
        per_call[per_call.len() - 1],
        per_call.len()
    );
}

/// Runs `f(i)` N times in batches (for the median) and N times one by one (for the tail).
fn measure(name: &str, mut f: impl FnMut(usize)) {
    let mut means = vec![];
    let mut i = 0;
    while i < N {
        let t0 = Instant::now();
        for k in 0..BATCH {
            f(i + k);
        }
        means.push(t0.elapsed().as_nanos() as f64 / BATCH as f64);
        i += BATCH;
    }
    let mut each = Vec::with_capacity(N);
    for k in 0..N {
        let t0 = Instant::now();
        f(N + k);
        each.push(t0.elapsed().as_nanos() as u64);
    }
    report(name, &mut each, &mut means);
}

fn observer(dir: &str, mode: Mode) -> Arc<Observer> {
    let path = format!("{dir}/disk.raw");
    let f = std::fs::OpenOptions::new().create(true).truncate(true).write(true).open(&path).unwrap();
    f.set_len(DISK).unwrap();
    // Old bytes for copy-before-write to read: the hot gigabyte and the journal, written once.
    let buf = vec![0x5au8; 1 << 20];
    use std::os::unix::fs::FileExt;
    for m in 0..1024u64 {
        f.write_all_at(&buf, m << 20).unwrap();
    }
    for m in 0..(JLEN >> 20) {
        f.write_all_at(&buf, JOURNAL + (m << 20)).unwrap();
    }
    Arc::new(Observer::new(mode, &path, DISK, vec![(JOURNAL, JLEN, 0)], 16384).unwrap())
}

pub fn run(dir: &str) {
    std::fs::create_dir_all(dir).unwrap();
    let hot = (1u64 << 30) / BS;
    let payload = vec![0xa5u8; BS as usize];
    println!("one 4 KiB write, {N} calls a case");

    let mut r = Rng(0x9e37_79b9_7f4a_7c15);
    let blocks: Vec<u64> = (0..2 * N).map(|_| r.next() % hot).collect();
    let jblocks: Vec<u64> = (0..2 * N).map(|i| (i as u64 * 7) % (JLEN / BS)).collect();

    measure("nothing (the loop alone)", |i| {
        std::hint::black_box(blocks[i]);
    });

    // libkrun's own part of the payload path: the guest's buffer copied into its thread's Vec.
    let mut tl = vec![0u8; BS as usize];
    measure("libkrun: copy of the bytes (4 KiB)", |i| {
        tl.copy_from_slice(std::hint::black_box(&payload));
        std::hint::black_box(&tl[i % 7]);
    });

    // The tap, with a thread doing what the tap thread does with the ring and the queue.
    let tap = observer(dir, Mode::Tap);
    let stop = Arc::new(AtomicBool::new(false));
    let drain = {
        let (tap, stop) = (tap.clone(), stop.clone());
        std::thread::spawn(move || {
            // As the tap thread: woken by commits or every 20 ms, it empties the ring and takes the
            // queue. Here every 1 ms, so the ring never fills.
            while !stop.load(Relaxed) {
                while tap.ring.pop(|_, d| {
                    std::hint::black_box(d[0]);
                }) {}
                let _ = tap.take_data();
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
        })
    };
    measure("tap: data write (bitmap + queue)", |i| {
        tap.before_write(BlockChangeKind::Write, blocks[i] * BS, BS).unwrap();
    });
    measure("tap: journal write (+ payload copy)", |i| {
        let off = JOURNAL + jblocks[i] * BS;
        if tap.before_write(BlockChangeKind::Write, off, BS).unwrap() {
            tap.written(off, &payload);
        }
    });
    stop.store(true, Relaxed);
    drain.join().unwrap();
    println!(
        "  tap ring: {} blocks copied, {} dropped",
        tap.st.payload_blocks.load(Relaxed),
        tap.st.ring_drops.load(Relaxed)
    );

    // Compare-only marks: the bitmap under the marks lock, then copy-before-write.
    let marks = observer(dir, Mode::Marks);
    measure("marks: write, no view (bitmap)", |i| {
        marks.before_write(BlockChangeKind::Write, blocks[i] * BS, BS).unwrap();
    });
    // A mark's view: the journal blocks written before it are kept by copy-before-write.
    for b in 0..JLEN / BS {
        marks.before_write(BlockChangeKind::Write, JOURNAL + b * BS, BS).unwrap();
    }
    let _ = marks.begin_view();
    let mut k = 0u64;
    measure("marks: journal write in a view (CoW)", |_| {
        if k > 0 && k % (JLEN / BS) == 0 {
            marks.reset_view_copies();
        }
        let off = JOURNAL + (k % (JLEN / BS)) * BS;
        k += 1;
        marks.before_write(BlockChangeKind::Write, off, BS).unwrap();
    });
    marks.end_view();
    // A full view (a retained checkpoint being taken, or the fallback's rebuild): the first write
    // to each block copies it.
    let _ = marks.begin_view_full();
    let mut k = 0u64;
    measure("copy-before-write (first write)", |_| {
        if k > 0 && k % 65536 == 0 {
            marks.reset_view_copies();
        }
        let off = (k % hot) * BS;
        k += 1;
        marks.before_write(BlockChangeKind::Write, off, BS).unwrap();
    });
    marks.end_view();
    println!(
        "  copy-before-write: {} blocks copied",
        marks.st.cow_blocks.load(Relaxed)
    );
    let _ = std::fs::remove_file(format!("{dir}/disk.raw"));
}
