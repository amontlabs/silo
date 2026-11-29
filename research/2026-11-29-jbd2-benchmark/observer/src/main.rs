//! silo-observe: boots one Linux computer through libkrun with one of three arms on its root
//! disk, and answers a control socket for the benchmark harness.
//!
//!   off    stock virtio-blk, no hook
//!   marks  compare-only temporary disk marks: dirty bitmap, copy-before-write view, a mark every
//!          --mark-ms reading the journal and the written blocks
//!   tap    the live jbd2 commit tap: dirty bitmap, journal payloads into a ring, a thread applying
//!          each transaction when its commit block arrives
//!
//! Control socket, one command per connection, one line back:
//!   stats | drain | drain-last | pause | resume | snapshot PATH | resync | label TEXT | rusage

mod bench;
mod ext4;
mod facts;
mod jbd2;
mod observer;
mod proc;
mod shadow;

use std::io::{BufRead, BufReader, Write};
use std::os::fd::AsFd;
use std::os::unix::fs::FileExt;
use std::os::unix::net::UnixListener;
use std::sync::Arc;
use std::sync::mpsc;
use std::time::Instant;

use krun::{
    BlockDevice, ConsoleDevice, DiskFormat, KernelFormat, MmioDeviceManager, NetDevice, NetFlags, Payload, RngDevice,
    TsiFlags, VmmBuilder, VsockDevice,
};

use crate::observer::{Mode, Observer};

struct Args {
    arm: String,
    kernel: String,
    initrd: Option<String>,
    disk: String,
    seed: Option<String>,
    cpus: u8,
    mem: u32,
    ssh_sock: String,
    net_sock: Option<String>,
    ctl_sock: String,
    out: String,
    cmdline: String,
    mark_ms: u64,
    ring_slots: usize,
    label: String,
}

fn args() -> Args {
    let mut a = Args {
        arm: "off".into(),
        kernel: String::new(),
        initrd: None,
        disk: String::new(),
        seed: None,
        cpus: 8,
        mem: 8192,
        ssh_sock: String::new(),
        net_sock: None,
        ctl_sock: String::new(),
        out: ".".into(),
        cmdline: "root=LABEL=cloudimg-rootfs ro console=hvc0".into(),
        mark_ms: 5000,
        ring_slots: 16384,
        label: "cloudimg-rootfs".into(),
    };
    let v: Vec<String> = std::env::args().skip(1).collect();
    let mut i = 0;
    while i + 1 < v.len() {
        let (k, x) = (v[i].as_str(), v[i + 1].clone());
        match k {
            "--arm" => a.arm = x,
            "--kernel" => a.kernel = x,
            "--initrd" => a.initrd = Some(x),
            "--disk" => a.disk = x,
            "--seed" => a.seed = Some(x),
            "--cpus" => a.cpus = x.parse().unwrap(),
            "--mem" => a.mem = x.parse().unwrap(),
            "--ssh-sock" => a.ssh_sock = x,
            "--net-sock" => a.net_sock = Some(x),
            "--ctl-sock" => a.ctl_sock = x,
            "--out" => a.out = x,
            "--cmdline" => a.cmdline = x,
            "--mark-ms" => a.mark_ms = x.parse().unwrap(),
            "--ring-slots" => a.ring_slots = x.parse().unwrap(),
            "--label" => a.label = x,
            _ => panic!("unknown argument {k}"),
        }
        i += 2;
    }
    a
}

fn rusage() -> String {
    let mut ru: libc::rusage = unsafe { std::mem::zeroed() };
    unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut ru) };
    let us = |t: libc::timeval| t.tv_sec as u64 * 1_000_000 + t.tv_usec as u64;
    format!("{{\"utime_us\":{},\"stime_us\":{},\"maxrss\":{}}}", us(ru.ru_utime), us(ru.ru_stime), ru.ru_maxrss)
}

/// `silo-observe export DISK OUT`: the shadow of a disk at rest, as `ckptread.py walk` prints it.
fn export(disk: &str, out: &str) {
    let f = std::fs::File::open(disk).unwrap();
    let read = |off: u64, n: usize| {
        let mut b = vec![0u8; n];
        f.read_exact_at(&mut b, off).unwrap();
        b
    };
    let t0 = Instant::now();
    let sh = shadow::Shadow::load(&read, "cloudimg-rootfs").unwrap_or_else(|e| panic!("shadow: {}", e.0));
    let ms = t0.elapsed().as_millis();
    let mut w = std::io::BufWriter::new(std::fs::File::create(out).unwrap());
    let n = sh.export(&mut w).unwrap();
    eprintln!("{n} paths, loaded in {ms} ms, {} inodes, {} blocks held", sh.inodes.len(), sh.blocks.len());
}

fn main() {
    let v: Vec<String> = std::env::args().collect();
    if v.get(1).map(String::as_str) == Some("export") {
        return export(&v[2], &v[3]);
    }
    if v.get(1).map(String::as_str) == Some("hookbench") {
        return bench::run(&v[2]);
    }
    let a = args();
    std::fs::create_dir_all(&a.out).unwrap();
    let mode = match a.arm.as_str() {
        "off" => None,
        "marks" => Some(Mode::Marks),
        "tap" => Some(Mode::Tap),
        x => panic!("arm {x}"),
    };
    let disk_len = std::fs::metadata(&a.disk).unwrap().len();
    let mut obs = None;
    let (tx, rx) = mpsc::channel::<proc::Cmd>();
    if let Some(mode) = mode {
        let f = std::fs::File::open(&a.disk).unwrap();
        let read = |off: u64, n: usize| {
            let mut b = vec![0u8; n];
            f.read_exact_at(&mut b, off).unwrap();
            b
        };
        let t0 = Instant::now();
        let sh = shadow::Shadow::load(&read, &a.label).unwrap_or_else(|e| panic!("shadow: {}", e.0));
        eprintln!(
            "silo-observe: shadow of {} inodes, {} directories, {} blocks loaded in {} ms; journal {:?}",
            sh.inodes.len(),
            sh.dirs.len(),
            sh.blocks.len(),
            t0.elapsed().as_millis(),
            sh.journal
        );
        let mut jranges = vec![];
        let mut pos = 0u32;
        for (s, l) in &sh.journal {
            jranges.push((sh.part_off + s * ext4::BS, l * ext4::BS, pos));
            pos += *l as u32;
        }
        let o = Arc::new(Observer::new(mode, &a.disk, disk_len, jranges, a.ring_slots).unwrap());
        let setup = proc::Setup {
            obs: o.clone(),
            sh,
            facts: facts::Facts::create(&format!("{}/facts.jsonl", a.out)).unwrap(),
            commits_path: format!("{}/commits.tsv", a.out),
            disk_path: a.disk.clone(),
            label: a.label.clone(),
            mark_ms: a.mark_ms,
        };
        std::thread::Builder::new().name("silo-proc".into()).spawn(move || proc::run(setup, rx)).unwrap();
        obs = Some(o);
    } else {
        // No observer: the control socket's questions for it get "no observer" at once.
        drop(rx);
    }

    let console_log = std::fs::File::create(format!("{}/console.log", a.out)).unwrap();
    let mut devices = MmioDeviceManager::new();
    {
        let mut cb = ConsoleDevice::builder();
        cb.add_default_console(None, Some(console_log.as_fd()), Some(console_log.as_fd())).unwrap();
        devices.add(cb.build().unwrap());
    }
    let mut root = BlockDevice::new("root", &a.disk, DiskFormat::Raw).unwrap();
    if let Some(o) = &obs {
        root.set_write_observer(o.clone());
    }
    devices.add(root);
    if let Some(seed) = &a.seed {
        let mut s = BlockDevice::new("seed", seed, DiskFormat::Raw).unwrap();
        s.set_read_only(true);
        devices.add(s);
    }
    let mut vsock = VsockDevice::new(3, TsiFlags::empty()).unwrap();
    vsock.add_unix_port(22, &a.ssh_sock, true);
    devices.add(vsock);
    if let Some(net) = &a.net_sock {
        let mac = [0x5a, 0x94, 0xef, 0xe4, 0x0c, 0x01];
        let features = (1 << 0) | (1 << 1) | (1 << 7) | (1 << 10) | (1 << 11) | (1 << 14);
        devices.add(NetDevice::new_unixgram_path("net0", net, &mac, features, NetFlags::VFKIT).unwrap());
    }
    devices.add(RngDevice::new().unwrap());
    let payload = Payload::load_external(&a.kernel, KernelFormat::Raw, a.initrd.as_deref(), &a.cmdline).unwrap();
    let vmm = VmmBuilder::new()
        .vcpus(a.cpus)
        .unwrap()
        .ram_mib(a.mem)
        .unwrap()
        .payload(payload)
        .devices(devices)
        .build()
        .unwrap_or_else(|e| panic!("build: {e:?}"));
    let handle = vmm.handle().unwrap();

    let _ = std::fs::remove_file(&a.ctl_sock);
    let listener = UnixListener::bind(&a.ctl_sock).unwrap();
    std::thread::Builder::new()
        .name("silo-ctl".into())
        .spawn(move || {
            for conn in listener.incoming() {
                let Ok(mut conn) = conn else { continue };
                let mut line = String::new();
                if BufReader::new(&conn).read_line(&mut line).is_err() {
                    continue;
                }
                let line = line.trim().to_string();
                let (cmd, rest) = line.split_once(' ').unwrap_or((line.as_str(), ""));
                let ask = |f: &dyn Fn(mpsc::Sender<String>) -> proc::Cmd| -> String {
                    let (rtx, rrx) = mpsc::channel();
                    if tx.send(f(rtx)).is_err() {
                        return "null".into();
                    }
                    if let Some(t) = obs.as_ref().and_then(|o| o.tap.get()) {
                        t.unpark();
                    }
                    rrx.recv().unwrap_or_else(|_| "null".into())
                };
                let reply = match cmd {
                    "rusage" => rusage(),
                    "pause" => format!("{:?}", handle.pause()),
                    "resume" => format!("{:?}", handle.resume()),
                    "stats" => format!("{{\"rusage\":{},\"proc\":{}}}", rusage(), ask(&|r| proc::Cmd::Stats(r))),
                    "drain" => ask(&|r| proc::Cmd::Drain(false, r)),
                    "drain-last" => ask(&|r| proc::Cmd::Drain(true, r)),
                    "snapshot" => {
                        let p = rest.to_string();
                        ask(&move |r| proc::Cmd::Snapshot(p.clone(), r))
                    }
                    "resync" => ask(&|r| proc::Cmd::Resync(String::new(), r)),
                    "label" => {
                        let p = rest.to_string();
                        ask(&move |r| proc::Cmd::Label(p.clone(), r))
                    }
                    _ => "unknown".into(),
                };
                let _ = conn.write_all(reply.as_bytes());
                let _ = conn.write_all(b"\n");
            }
        })
        .unwrap();
    vmm.run();
}
