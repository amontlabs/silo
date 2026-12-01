//! silo-boot: boots one Linux computer through libkrun, as Silo's helper would (external kernel,
//! no initramfs unless given, balloon with free page reporting, the GPIO stop key), and gathers
//! the three sources the matcher reads, each into the `--out` folder:
//!
//!   ring0.bin, ring1.bin  Silo's report rings (version 2), drained in place (`--ring-bytes`)
//!   facts.jsonl           the jbd2 tap's file facts of the root disk, and commits.tsv (`--tap 1`)
//!   boundary.jsonl        the first packet of each connection leaving the computer (`--relay 1`)
//!   marks.jsonl           every `--mark-ms`, the last number each source had delivered
//!
//! A control socket answers the harness, one command per connection, one line back:
//!
//!   stats | ring | shutdown | pause | resume | ring-stop R | ring-go R | ring-reset | rusage |
//!   drain | label TEXT | exit
//!
//! where R is 0, 1 or all. `exit` ends the process at once, as a host that lost the computer
//! would: what the guest had not written to its disk is gone, and what the sources had delivered
//! is flushed first.

#[path = "../../../2026-11-29-jbd2-benchmark/observer/src/ext4.rs"]
mod ext4;
#[path = "../../../2026-11-29-jbd2-benchmark/observer/src/facts.rs"]
mod facts;
#[path = "../../../2026-11-29-jbd2-benchmark/observer/src/jbd2.rs"]
mod jbd2;
#[path = "../../../2026-11-29-jbd2-benchmark/observer/src/observer.rs"]
mod observer;
#[path = "../../../2026-11-29-jbd2-benchmark/observer/src/proc.rs"]
mod proc;
#[path = "../../../2026-11-29-jbd2-benchmark/observer/src/shadow.rs"]
mod shadow;

mod boundary;
mod ring;

use std::io::{BufRead, BufReader, Write};
use std::os::fd::{BorrowedFd, IntoRawFd};
use std::os::unix::fs::FileExt;
use std::os::unix::net::UnixListener;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use krun::{
    BalloonDevice, BlockDevice, ConsoleDevice, DiskFormat, KernelFormat, LogLevel, LogOptions, LogStyle,
    MmioDeviceManager, NetDevice, NetFlags, Payload, RngDevice, TsiFlags, VmmBuilder, VsockDevice,
};

use crate::observer::{Mode, Observer};

struct Args {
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
    ring_bytes: usize,
    ring_save: bool,
    drain_us: u64,
    balloon: bool,
    tap: bool,
    relay: bool,
    mark_ms: u64,
    label: String,
}

fn args() -> Args {
    let mut a = Args {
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
        cmdline: String::new(),
        ring_bytes: 0,
        ring_save: true,
        drain_us: 1000,
        balloon: true,
        tap: false,
        relay: false,
        mark_ms: 250,
        label: "cloudimg-rootfs".into(),
    };
    let v: Vec<String> = std::env::args().skip(1).collect();
    let mut i = 0;
    while i + 1 < v.len() {
        let (k, x) = (v[i].as_str(), v[i + 1].clone());
        match k {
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
            "--ring-bytes" => a.ring_bytes = x.parse().unwrap(),
            "--ring-save" => a.ring_save = x == "1",
            "--drain-us" => a.drain_us = x.parse().unwrap(),
            "--balloon" => a.balloon = x == "1",
            "--tap" => a.tap = x == "1",
            "--relay" => a.relay = x == "1",
            "--mark-ms" => a.mark_ms = x.parse().unwrap(),
            "--label" => a.label = x,
            _ => panic!("unknown argument {k}"),
        }
        i += 2;
    }
    assert!(!a.kernel.is_empty() && !a.disk.is_empty() && !a.cmdline.is_empty(), "--kernel, --disk, --cmdline");
    a
}

fn now_ns() -> u128 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
}

fn rusage() -> String {
    let mut ru: libc::rusage = unsafe { std::mem::zeroed() };
    unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut ru) };
    let us = |t: libc::timeval| t.tv_sec as u64 * 1_000_000 + t.tv_usec as u64;
    format!("{{\"utime_us\":{},\"stime_us\":{},\"maxrss\":{}}}", us(ru.ru_utime), us(ru.ru_stime), ru.ru_maxrss)
}

/// The marks: every period, and on `label`, a line naming the last number each source had
/// delivered to the host: records drained from each ring, and boundary lines written. The tap's
/// commits carry their own host time in commits.tsv.
struct Marks {
    out: std::sync::Mutex<std::io::BufWriter<std::fs::File>>,
    n: std::sync::atomic::AtomicU64,
}

impl Marks {
    fn put(&self, region: &Option<Arc<ring::Region>>, net: &Option<Arc<boundary::Boundary>>, label: Option<&str>) {
        let m = self.n.fetch_add(1, Ordering::Relaxed) + 1;
        let tails = region
            .as_ref()
            .map(|r| format!("[{},{}]", r.rings[0].tail.load(Ordering::Relaxed), r.rings[1].tail.load(Ordering::Relaxed)))
            .unwrap_or_else(|| "null".into());
        let b = net.as_ref().map(|b| b.n.load(Ordering::Relaxed).to_string()).unwrap_or_else(|| "null".into());
        let l = label.map(|s| format!(",\"label\":\"{}\"", s.replace(['"', '\\'], "_"))).unwrap_or_default();
        let mut w = self.out.lock().unwrap();
        let _ = writeln!(w, "{{\"m\":{m},\"t\":{},\"ring\":{tails},\"boundary\":{b}{l}}}", now_ns());
        let _ = w.flush();
    }
}

fn main() {
    let t_start = now_ns();
    let a = args();
    std::fs::create_dir_all(&a.out).unwrap();

    // libkrun writes hvc0 to its log when its output is not a terminal: the log goes to the
    // console file, kept open for the life of the process.
    let console_fd = std::fs::File::create(format!("{}/console.log", a.out)).unwrap().into_raw_fd();
    krun::init_log(
        Some(unsafe { BorrowedFd::borrow_raw(console_fd) }),
        LogLevel::Warn,
        LogStyle::Never,
        LogOptions::NO_ENV,
    )
    .unwrap();

    // The jbd2 tap of the root disk, as 2026-11-29-jbd2-benchmark runs it.
    let (tx, rx) = mpsc::channel::<proc::Cmd>();
    let mut obs = None;
    if a.tap {
        let disk_len = std::fs::metadata(&a.disk).unwrap().len();
        let f = std::fs::File::open(&a.disk).unwrap();
        let read = |off: u64, n: usize| {
            let mut b = vec![0u8; n];
            f.read_exact_at(&mut b, off).unwrap();
            b
        };
        let t0 = Instant::now();
        let sh = shadow::Shadow::load(&read, &a.label).unwrap_or_else(|e| panic!("shadow: {}", e.0));
        eprintln!("silo-boot: shadow of {} inodes loaded in {} ms", sh.inodes.len(), t0.elapsed().as_millis());
        let mut w = std::io::BufWriter::new(std::fs::File::create(format!("{}/shadow-start.tsv", a.out)).unwrap());
        sh.export(&mut w).unwrap();
        drop(w);
        std::fs::write(format!("{}/partition.txt", a.out), format!("{}\n", sh.part_off)).unwrap();
        let mut jranges = vec![];
        let mut pos = 0u32;
        for (s, l) in &sh.journal {
            jranges.push((sh.part_off + s * ext4::BS, l * ext4::BS, pos));
            pos += *l as u32;
        }
        let o = Arc::new(Observer::new(Mode::Tap, &a.disk, disk_len, jranges, 16384).unwrap());
        let setup = proc::Setup {
            obs: o.clone(),
            sh,
            facts: facts::Facts::create(&format!("{}/facts.jsonl", a.out)).unwrap(),
            commits_path: format!("{}/commits.tsv", a.out),
            disk_path: a.disk.clone(),
            label: a.label.clone(),
            mark_ms: 5000,
        };
        std::thread::Builder::new().name("silo-proc".into()).spawn(move || proc::run(setup, rx)).unwrap();
        obs = Some(o);
    } else {
        drop(rx);
    }

    let mut devices = MmioDeviceManager::new();
    {
        let mut cb = ConsoleDevice::builder();
        cb.add_default_console(None, None, None).unwrap();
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
    let mut net = None;
    if let Some(proxy) = &a.net_sock {
        let mac = [0x5a, 0x94, 0xef, 0xe4, 0x0c, 0x03];
        let features = (1 << 0) | (1 << 1) | (1 << 7) | (1 << 10) | (1 << 11) | (1 << 14);
        let path = if a.relay {
            let listen = format!("{proxy}.r");
            net = Some(boundary::Boundary::start(&listen, proxy, &format!("{}/boundary.jsonl", a.out)).unwrap());
            listen
        } else {
            proxy.clone()
        };
        devices.add(NetDevice::new_unixgram_path("net0", &path, &mac, features, NetFlags::VFKIT).unwrap());
    }
    devices.add(RngDevice::new().unwrap());
    if a.balloon {
        devices.add(BalloonDevice::new().unwrap());
    }
    let payload = Payload::load_external(&a.kernel, KernelFormat::Raw, a.initrd.as_deref(), &a.cmdline).unwrap();
    let mut b = VmmBuilder::new()
        .vcpus(a.cpus)
        .unwrap()
        .ram_mib(a.mem)
        .unwrap()
        .payload(payload)
        .devices(devices)
        .shutdown_support(true);
    if a.ring_bytes > 0 {
        b = b.silo_ring(a.ring_bytes);
    }
    let vmm = b.build().unwrap_or_else(|e| panic!("build: {e:?}"));
    let t_built = now_ns();
    let handle = vmm.handle().unwrap();
    std::fs::write(format!("{}/times.json", a.out), format!("{{\"start_ns\":{t_start},\"built_ns\":{t_built}}}\n"))
        .unwrap();

    let region = vmm.silo_ring().map(|(base, len)| {
        assert_eq!(len, a.ring_bytes);
        let r = Arc::new(ring::Region::new(base, len));
        let out = a.ring_save.then(|| a.out.clone());
        let (r2, idle) = (r.clone(), Duration::from_micros(a.drain_us));
        std::thread::Builder::new().name("silo-ring".into()).spawn(move || r2.drain(out, idle)).unwrap();
        eprintln!("silo-boot: rings {:?} at host {base:#x}", ring::geometry(len));
        r
    });

    let marks = Arc::new(Marks {
        out: std::sync::Mutex::new(std::io::BufWriter::new(std::fs::File::create(format!("{}/marks.jsonl", a.out)).unwrap())),
        n: Default::default(),
    });
    {
        let (m, r, n, period) = (marks.clone(), region.clone(), net.clone(), Duration::from_millis(a.mark_ms));
        std::thread::Builder::new()
            .name("silo-marks".into())
            .spawn(move || loop {
                std::thread::sleep(period);
                m.put(&r, &n, None);
            })
            .unwrap();
    }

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
                let ring_json = || region.as_ref().map(|r| r.stats_json()).unwrap_or_else(|| "null".into());
                let rings = |which: &str| -> Vec<usize> {
                    match which {
                        "0" => vec![0],
                        "1" => vec![1],
                        _ => vec![0, 1],
                    }
                };
                let reply = match cmd {
                    "rusage" => rusage(),
                    "stats" => format!(
                        "{{\"rusage\":{},\"ring\":{},\"boundary\":{},\"tap\":{}}}",
                        rusage(),
                        ring_json(),
                        net.as_ref().map(|b| b.stats_json()).unwrap_or_else(|| "null".into()),
                        if obs.is_some() { ask(&|r| proc::Cmd::Stats(r)) } else { "null".into() }
                    ),
                    "ring" => ring_json(),
                    "shutdown" => format!("{:?}", handle.shutdown()),
                    "pause" => format!("{:?}", handle.pause()),
                    "resume" => format!("{:?}", handle.resume()),
                    "ring-reset" => match &region {
                        // The host's peak fill, from now on: per workload run.
                        Some(r) => format!(
                            "[{},{}]",
                            r.rings[0].max_fill.swap(0, Ordering::Relaxed),
                            r.rings[1].max_fill.swap(0, Ordering::Relaxed)
                        ),
                        None => "no ring".into(),
                    },
                    "ring-stop" | "ring-go" => match &region {
                        Some(r) => {
                            for i in rings(rest) {
                                r.draining[i].store(cmd == "ring-go", Ordering::Relaxed);
                            }
                            "ok".into()
                        }
                        None => "no ring".into(),
                    },
                    "drain" => {
                        if obs.is_some() {
                            ask(&|r| proc::Cmd::Drain(false, r))
                        } else {
                            "no tap".into()
                        }
                    }
                    "label" => {
                        marks.put(&region, &net, Some(rest));
                        if obs.is_some() {
                            let p = rest.to_string();
                            ask(&move |r| proc::Cmd::Label(p.clone(), r))
                        } else {
                            "ok".into()
                        }
                    }
                    "exit" => {
                        // What the sources delivered is kept; the guest's page cache is not. The
                        // computer stops first, so the rings go quiet and their files are flushed.
                        let _ = handle.pause();
                        std::thread::sleep(Duration::from_millis(100));
                        if obs.is_some() {
                            ask(&|r| proc::Cmd::Drain(true, r));
                        }
                        std::thread::sleep(Duration::from_millis(200));
                        marks.put(&region, &net, Some("exit"));
                        let _ = conn.write_all(b"exiting\n");
                        std::process::exit(0);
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
