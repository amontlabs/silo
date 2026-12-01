//! How often libkrun's reaper sees a zero elapsed time for the entry it just inserted.
//!
//! The reaper (src/devices/src/virtio/vsock/reaper.rs at 715c1c98) stores `Instant::now()` for a
//! deferred proxy, loops, and computes `now.duration_since(stored)` with a second `Instant::now()`.
//! An elapsed time of exactly zero makes it sleep with `Duration::MAX`. This repeats the same
//! sequence (crossbeam recv, HashMap insert, the expiry scan) and counts the zeros.
//! `rustc -O instant-tick.rs && ./instant-tick`
use std::collections::HashMap;
use std::time::{Duration, Instant};

fn main() {
    hot();
    woken();
}

/// The reaper as a thread woken by each id, as in libkrun: a sender sleeps between ids.
fn woken() {
    let rounds = 20_000u64;
    let (tx, rx) = std::sync::mpsc::channel::<u64>();
    std::thread::spawn(move || {
        for i in 0..rounds {
            std::thread::sleep(Duration::from_micros(200));
            tx.send(i).unwrap();
        }
    });
    let mut map: HashMap<u64, Instant> = HashMap::new();
    let mut zero = 0u64;
    for _ in 0..rounds {
        let id = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        map.insert(id, Instant::now());
        let now = Instant::now();
        let mut highest = Duration::ZERO;
        for (_, t) in map.iter() {
            let e = now.duration_since(*t);
            if e > highest {
                highest = e;
            }
        }
        if highest == Duration::ZERO {
            zero += 1;
        }
        map.clear();
    }
    println!(
        "woken thread: {zero} of {rounds} lone inserts measured an elapsed time of zero ({:.3}%)",
        zero as f64 * 100.0 / rounds as f64
    );
}

/// The same sequence in a tight loop, caches warm.
fn hot() {
    let rounds = 2_000_000u64;
    let mut zero = 0u64;
    let mut map: HashMap<u64, Instant> = HashMap::new();
    let (tx, rx) = std::sync::mpsc::channel::<u64>();
    for i in 0..rounds {
        tx.send(i).unwrap();
        let id = rx.recv_timeout(Duration::from_secs(1)).unwrap();
        map.insert(id, Instant::now());
        let now = Instant::now();
        let mut highest = Duration::ZERO;
        for (_, t) in map.iter() {
            let e = now.duration_since(*t);
            if e > highest {
                highest = e;
            }
        }
        if highest == Duration::ZERO {
            zero += 1;
        }
        map.clear();
    }
    let a = Instant::now();
    let mut b = Instant::now();
    while b == a {
        b = Instant::now();
    }
    println!(
        "tight loop: {zero} of {rounds} lone inserts measured an elapsed time of zero ({:.3}%); clock step {:?}",
        zero as f64 * 100.0 / rounds as f64,
        b.duration_since(a)
    );
}
