//! silo-boot: boots one Linux computer through libkrun, as Silo's helper would (external kernel,
//! no initramfs unless given, balloon with free page reporting, the GPIO stop key), and drains
//! Silo's report ring when the kernel writes one. A control socket answers the benchmark harness:
//!
//!   stats | ring | shutdown | pause | resume | ring-stop | ring-go | ring-reset | rusage
//!
//! one command per connection, one line back.

mod ring;

use std::io::{BufRead, BufReader, Write};
use std::os::fd::{BorrowedFd, IntoRawFd};
use std::os::unix::net::UnixListener;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use krun::{
    BalloonDevice, BlockDevice, ConsoleDevice, DiskFormat, KernelFormat, LogLevel, LogOptions, LogStyle,
    MmioDeviceManager, NetDevice, NetFlags, Payload, RngDevice, TsiFlags, VmmBuilder, VsockDevice,
};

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
    let mut devices = MmioDeviceManager::new();
    {
        let mut cb = ConsoleDevice::builder();
        cb.add_default_console(None, None, None).unwrap();
        devices.add(cb.build().unwrap());
    }
    devices.add(BlockDevice::new("root", &a.disk, DiskFormat::Raw).unwrap());
    if let Some(seed) = &a.seed {
        let mut s = BlockDevice::new("seed", seed, DiskFormat::Raw).unwrap();
        s.set_read_only(true);
        devices.add(s);
    }
    let mut vsock = VsockDevice::new(3, TsiFlags::empty()).unwrap();
    vsock.add_unix_port(22, &a.ssh_sock, true);
    devices.add(vsock);
    if let Some(net) = &a.net_sock {
        let mac = [0x5a, 0x94, 0xef, 0xe4, 0x0c, 0x03];
        let features = (1 << 0) | (1 << 1) | (1 << 7) | (1 << 10) | (1 << 11) | (1 << 14);
        devices.add(NetDevice::new_unixgram_path("net0", net, &mac, features, NetFlags::VFKIT).unwrap());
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

    let ring = vmm.silo_ring().map(|(base, len)| {
        assert_eq!(len, a.ring_bytes);
        let r = Arc::new(ring::Ring::new(base, len));
        let out = a.ring_save.then(|| std::fs::File::create(format!("{}/ring.bin", a.out)).unwrap());
        let (r2, idle) = (r.clone(), Duration::from_micros(a.drain_us));
        std::thread::Builder::new().name("silo-ring".into()).spawn(move || r2.drain(out, idle)).unwrap();
        eprintln!("silo-boot: ring of {} slots at host {base:#x}", ring::slots(len));
        r
    });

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
                let ring_json = || ring.as_ref().map(|r| r.stats_json()).unwrap_or_else(|| "null".into());
                let reply = match line.trim() {
                    "rusage" => rusage(),
                    "stats" => format!("{{\"rusage\":{},\"ring\":{}}}", rusage(), ring_json()),
                    "ring" => ring_json(),
                    "shutdown" => format!("{:?}", handle.shutdown()),
                    "pause" => format!("{:?}", handle.pause()),
                    "resume" => format!("{:?}", handle.resume()),
                    "ring-reset" => match &ring {
                        // The host's peak fill, from now on: per workload run.
                        Some(r) => r.max_fill.swap(0, Ordering::Relaxed).to_string(),
                        None => "no ring".into(),
                    },
                    "ring-stop" | "ring-go" => match &ring {
                        Some(r) => {
                            r.draining.store(line.trim() == "ring-go", Ordering::Relaxed);
                            "ok".into()
                        }
                        None => "no ring".into(),
                    },
                    _ => "unknown".into(),
                };
                let _ = conn.write_all(reply.as_bytes());
                let _ = conn.write_all(b"\n");
            }
        })
        .unwrap();
    vmm.run();
}
