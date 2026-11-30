//! silo-ckpt: boots one Linux computer through libkrun (the helper) and answers a control socket.
//!
//!   --arm off     stock virtio-blk, no hook
//!   --arm delta   copy-before-write delta checkpoints on the write hook (delta.rs)
//!
//! Control socket: one command per line, one line back, several per connection. Every peer must
//! have this process's uid (getpeereid). With --key-file, only `hello`, `auth` and `ping` are
//! answered until the peer proves it holds the key: `hello EN` gets HMAC-SHA256(key,
//! "helper|EN|HN") and a nonce HN of the helper's, then `auth M` must carry HMAC-SHA256(key,
//! "engine|HN|EN").
//!
//!   ping | status | stats | pause | resume
//!   clone PATH            clonefile(2) of the disk while the computer runs
//!   pclone PATH           handle.pause(), clonefile, handle.resume(), each timed (the pause is
//!                         only queued: libkrun carries it out on its event loop)
//!   wclone PATH           pause_wait(), clonefile, resume_wait() (patch 0004): vCPUs frozen first
//!   ckpt DIR NAME         delta arm: the moment of a new checkpoint, the open delta in DIR
//!   pckpt DIR NAME REF    pause, the moment, clonefile to REF, resume (to check a delta exactly)
//!
//! `silo-ckpt restore LIVE OUT D_k ... D_n` reads a delta checkpoint back (delta.rs).

mod delta;

use std::ffi::CString;
use std::io::{self, BufRead, BufReader, Write};
use std::os::fd::{AsFd, AsRawFd};
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::{Arc, Mutex};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use hmac::{Hmac, Mac};
use krun::{
    BlockDevice, ConsoleDevice, DiskFormat, KernelFormat, MmioDeviceManager, NetDevice, NetFlags, Payload, RngDevice,
    TsiFlags, VmmBuilder, VsockDevice,
};
use sha2::Sha256;

unsafe extern "C" {
    #[link_name = "clonefile"]
    fn sys_clonefile(src: *const libc::c_char, dst: *const libc::c_char, flags: u32) -> libc::c_int;
}

pub fn clonefile(src: &str, dst: &str) -> io::Result<()> {
    let (s, d) = (CString::new(src).unwrap(), CString::new(dst).unwrap());
    if unsafe { sys_clonefile(s.as_ptr(), d.as_ptr(), 0) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

struct Args {
    arm: String,
    kernel: String,
    initrd: Option<String>,
    disk: String,
    extra: Vec<String>,
    seed: Option<String>,
    cpus: u8,
    mem: u32,
    ssh_sock: String,
    net_sock: Option<String>,
    ctl_sock: String,
    out: String,
    cmdline: String,
    key_file: Option<String>,
    sync: String,
}

fn args() -> Args {
    let mut a = Args {
        arm: "off".into(),
        kernel: String::new(),
        initrd: None,
        disk: String::new(),
        extra: vec![],
        seed: None,
        cpus: 4,
        mem: 4096,
        ssh_sock: String::new(),
        net_sock: None,
        ctl_sock: String::new(),
        out: ".".into(),
        cmdline: "root=LABEL=cloudimg-rootfs ro console=hvc0".into(),
        key_file: None,
        sync: "relaxed".into(),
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
            "--extra-disk" => a.extra.push(x),
            "--seed" => a.seed = Some(x),
            "--cpus" => a.cpus = x.parse().unwrap(),
            "--mem" => a.mem = x.parse().unwrap(),
            "--ssh-sock" => a.ssh_sock = x,
            "--net-sock" => a.net_sock = Some(x),
            "--ctl-sock" => a.ctl_sock = x,
            "--out" => a.out = x,
            "--cmdline" => a.cmdline = x,
            "--key-file" => a.key_file = Some(x),
            "--sync" => a.sync = x,
            _ => panic!("unknown argument {k}"),
        }
        i += 2;
    }
    a
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn mac(key: &[u8], msg: &str) -> String {
    let mut m = <Hmac<Sha256> as Mac>::new_from_slice(key).unwrap();
    m.update(msg.as_bytes());
    hex(&m.finalize().into_bytes())
}

fn nonce() -> String {
    let mut b = [0u8; 16];
    std::fs::File::open("/dev/urandom").and_then(|mut f| io::Read::read_exact(&mut f, &mut b)).unwrap();
    hex(&b)
}

fn ms(t: Instant) -> f64 {
    t.elapsed().as_secs_f64() * 1e3
}

/// The uid and pid of the process at the other end of a Unix socket.
fn peer(s: &UnixStream) -> (u32, i32) {
    let (mut uid, mut gid) = (u32::MAX, 0);
    unsafe { libc::getpeereid(s.as_raw_fd(), &mut uid, &mut gid) };
    let mut pid: libc::pid_t = -1;
    let mut len = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
    unsafe {
        libc::getsockopt(s.as_raw_fd(), 0 /* SOL_LOCAL */, 2 /* LOCAL_PEERPID */, (&mut pid as *mut i32).cast(), &mut len)
    };
    (uid, pid)
}

fn main() {
    let v: Vec<String> = std::env::args().collect();
    if v.get(1).map(String::as_str) == Some("restore") {
        match delta::restore(&v[2], &v[3], &v[4..]) {
            Ok(j) => println!("{j}"),
            Err(e) => {
                eprintln!("restore: {e}");
                std::process::exit(1)
            }
        }
        return;
    }
    let a = args();
    std::fs::create_dir_all(&a.out).unwrap();
    let started = Instant::now();
    let boot_id = nonce();
    let key: Option<Vec<u8>> = a.key_file.as_ref().map(|p| std::fs::read(p).unwrap());
    let me = unsafe { libc::getuid() };
    let log = Arc::new(Mutex::new(std::fs::File::create(format!("{}/ctl.log", a.out)).unwrap()));
    let say = {
        let log = log.clone();
        move |s: String| {
            let t = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs_f64();
            let _ = writeln!(log.lock().unwrap(), "{t:.6} {s}");
        }
    };
    say(format!("start pid {} ppid {} pgid {} sid {} boot {boot_id} arm {}", std::process::id(), unsafe { libc::getppid() }, unsafe { libc::getpgrp() }, unsafe { libc::getsid(0) }, a.arm));

    let dlt: Option<Arc<delta::Delta>> = match a.arm.as_str() {
        "off" => None,
        "delta" => Some(Arc::new(delta::Delta::new(&a.disk).unwrap())),
        x => panic!("arm {x}"),
    };

    let console_log = std::fs::File::create(format!("{}/console.log", a.out)).unwrap();
    let mut devices = MmioDeviceManager::new();
    {
        let mut cb = ConsoleDevice::builder();
        cb.add_default_console(None, Some(console_log.as_fd()), Some(console_log.as_fd())).unwrap();
        devices.add(cb.build().unwrap());
    }
    let mut root = BlockDevice::new("root", &a.disk, DiskFormat::Raw).unwrap();
    match a.sync.as_str() {
        "relaxed" => {}
        "full" => root.set_sync_mode(krun::SyncMode::Full),
        x => panic!("sync {x}"),
    }
    if let Some(d) = &dlt {
        root.set_write_observer(d.clone());
    }
    devices.add(root);
    for (i, p) in a.extra.iter().enumerate() {
        devices.add(BlockDevice::new(&format!("extra{i}"), p, DiskFormat::Raw).unwrap());
    }
    if let Some(seed) = &a.seed {
        let mut s = BlockDevice::new("seed", seed, DiskFormat::Raw).unwrap();
        s.set_read_only(true);
        devices.add(s);
    }
    let mut vsock = VsockDevice::new(3, TsiFlags::empty()).unwrap();
    vsock.add_unix_port(22, &a.ssh_sock, true);
    devices.add(vsock);
    if let Some(net) = &a.net_sock {
        let macaddr = [0x5a, 0x94, 0xef, 0xe4, 0x0c, 0x04];
        let features = (1 << 0) | (1 << 1) | (1 << 7) | (1 << 10) | (1 << 11) | (1 << 14);
        devices.add(NetDevice::new_unixgram_path("net0", net, &macaddr, features, NetFlags::VFKIT).unwrap());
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
    let handle = Arc::new(Mutex::new(vmm.handle().unwrap()));

    let _ = std::fs::remove_file(&a.ctl_sock);
    let listener = UnixListener::bind(&a.ctl_sock).unwrap();
    let disk = a.disk.clone();
    let arm = a.arm.clone();
    std::thread::Builder::new()
        .name("silo-ctl".into())
        .spawn(move || {
            for conn in listener.incoming() {
                let Ok(conn) = conn else { continue };
                let (uid, pid) = peer(&conn);
                if uid != me {
                    say(format!("refused peer uid {uid} pid {pid}"));
                    continue;
                }
                say(format!("peer uid {uid} pid {pid}"));
                let (handle, dlt, disk, arm, key, boot_id, say) =
                    (handle.clone(), dlt.clone(), disk.clone(), arm.clone(), key.clone(), boot_id.clone(), say.clone());
                std::thread::spawn(move || {
                    let mut w = match conn.try_clone() {
                        Ok(w) => w,
                        Err(_) => return,
                    };
                    let mut authed = key.is_none();
                    let mut pending: Option<(String, String)> = None; // (engine nonce, helper nonce)
                    for line in BufReader::new(conn).lines() {
                        let Ok(line) = line else { break };
                        let parts: Vec<&str> = line.split_whitespace().collect();
                        let cmd = parts.first().copied().unwrap_or("");
                        let reply = match (cmd, authed) {
                            ("ping", _) => format!("{{\"pong\":{},\"boot\":\"{boot_id}\"}}", std::process::id()),
                            ("hello", _) if key.is_some() && parts.len() == 2 => {
                                let hn = nonce();
                                let m = mac(key.as_ref().unwrap(), &format!("helper|{}|{hn}", parts[1]));
                                pending = Some((parts[1].to_string(), hn.clone()));
                                format!("{{\"mac\":\"{m}\",\"nonce\":\"{hn}\",\"pid\":{}}}", std::process::id())
                            }
                            ("auth", _) if key.is_some() && parts.len() == 2 => match &pending {
                                Some((en, hn)) if mac(key.as_ref().unwrap(), &format!("engine|{hn}|{en}")) == parts[1] => {
                                    authed = true;
                                    say(format!("authenticated peer pid {pid}"));
                                    "{\"auth\":\"ok\"}".into()
                                }
                                _ => {
                                    say(format!("auth failed peer pid {pid}"));
                                    "{\"auth\":\"refused\"}".into()
                                }
                            },
                            (_, false) => "{\"error\":\"not authenticated\"}".into(),
                            ("status", true) => format!(
                                "{{\"pid\":{},\"ppid\":{},\"boot\":\"{boot_id}\",\"arm\":\"{arm}\",\"uptime_s\":{:.3},\"vm\":\"running\"}}",
                                std::process::id(),
                                unsafe { libc::getppid() },
                                started.elapsed().as_secs_f64()
                            ),
                            ("stats", true) => match &dlt {
                                Some(d) => {
                                    let g = d.cur.lock().unwrap();
                                    let (n, b, db) = g.as_ref().map(|o| (o.name.clone(), o.blocks, o.data_blocks)).unwrap_or_default();
                                    format!("{{\"open\":\"{n}\",\"open_blocks\":{b},\"open_data_blocks\":{db},\"hook\":{}}}", d.stats.json())
                                }
                                None => "{\"hook\":null}".into(),
                            },
                            ("pause", true) => {
                                let t = Instant::now();
                                let r = handle.lock().unwrap().pause();
                                format!("{{\"pause_ms\":{:.3},\"ok\":{}}}", ms(t), r.is_ok())
                            }
                            ("wpause", true) => {
                                let t = Instant::now();
                                let r = handle.lock().unwrap().pause_wait(5000);
                                format!("{{\"pause_ms\":{:.3},\"ok\":{}}}", ms(t), r.is_ok())
                            }
                            ("wresume", true) => {
                                let t = Instant::now();
                                let r = handle.lock().unwrap().resume_wait(5000);
                                format!("{{\"resume_ms\":{:.3},\"ok\":{}}}", ms(t), r.is_ok())
                            }
                            ("resume", true) => {
                                let t = Instant::now();
                                let r = handle.lock().unwrap().resume();
                                format!("{{\"resume_ms\":{:.3},\"ok\":{}}}", ms(t), r.is_ok())
                            }
                            ("clone", true) if parts.len() == 2 => {
                                let t = Instant::now();
                                let r = clonefile(&disk, parts[1]);
                                format!("{{\"clone_ms\":{:.3},\"ok\":{},\"err\":\"{}\"}}", ms(t), r.is_ok(), r.err().map(|e| e.to_string()).unwrap_or_default())
                            }
                            ("pclone", true) | ("wclone", true) if parts.len() == 2 => {
                                // pclone: handle.pause() as libkrun ships it, which only queues the
                                // pause. wclone: pause_wait() (patch 0004), the vCPUs frozen first.
                                let wait = cmd == "wclone";
                                let h = handle.lock().unwrap();
                                let t0 = Instant::now();
                                let p = if wait { h.pause_wait(5000) } else { h.pause() };
                                let pause = ms(t0);
                                let t1 = Instant::now();
                                let r = clonefile(&disk, parts[1]);
                                let clone = ms(t1);
                                let t2 = Instant::now();
                                let q = if wait { h.resume_wait(5000) } else { h.resume() };
                                let resume = ms(t2);
                                format!(
                                    "{{\"pause_ms\":{pause:.3},\"clone_ms\":{clone:.3},\"resume_ms\":{resume:.3},\"stopped_ms\":{:.3},\"ok\":{}}}",
                                    ms(t0),
                                    p.is_ok() && r.is_ok() && q.is_ok()
                                )
                            }
                            ("ckpt", true) | ("pckpt", true) if dlt.is_some() && parts.len() >= 3 => {
                                let d = dlt.as_ref().unwrap();
                                // The new delta is made before the moment, so the moment is a swap.
                                let t_make = Instant::now();
                                let new = delta::Open::create(parts[1], parts[2], d.disk_blocks);
                                let make = ms(t_make);
                                match new {
                                    Err(e) => format!("{{\"error\":\"{e}\"}}"),
                                    Ok(new) => {
                                        let paused = cmd == "pckpt";
                                        let h = handle.lock().unwrap();
                                        let mut stopped = 0.0;
                                        let t0 = Instant::now();
                                        if paused {
                                            let _ = h.pause_wait(5000);
                                        }
                                        let t_swap = Instant::now();
                                        let old = d.cur.lock().unwrap().replace(new);
                                        let swap_us = t_swap.elapsed().as_secs_f64() * 1e6;
                                        let mut refc = 0.0;
                                        if paused && parts.len() == 4 {
                                            let t = Instant::now();
                                            let _ = clonefile(&disk, parts[3]);
                                            refc = ms(t);
                                        }
                                        if paused {
                                            let _ = h.resume_wait(5000);
                                            stopped = ms(t0);
                                        }
                                        drop(h);
                                        let (on, ob, odb, age) = match &old {
                                            Some(o) => (o.name.clone(), o.blocks, o.data_blocks, o.opened.elapsed().as_secs_f64()),
                                            None => (String::new(), 0, 0, 0.0),
                                        };
                                        let t_seal = Instant::now();
                                        let sealed = old.as_ref().map(|o| o.seal().is_ok()).unwrap_or(true);
                                        format!(
                                            "{{\"make_ms\":{make:.3},\"swap_us\":{swap_us:.3},\"stopped_ms\":{stopped:.3},\"ref_clone_ms\":{refc:.3},\"sealed\":\"{on}\",\"sealed_blocks\":{ob},\"sealed_data_blocks\":{odb},\"sealed_age_s\":{age:.3},\"seal_ms\":{:.3},\"seal_ok\":{sealed}}}",
                                            ms(t_seal)
                                        )
                                    }
                                }
                            }
                            _ => "{\"error\":\"unknown\"}".into(),
                        };
                        say(format!("{line} -> {reply}"));
                        if w.write_all(reply.as_bytes()).and_then(|_| w.write_all(b"\n")).is_err() {
                            break;
                        }
                    }
                });
            }
        })
        .unwrap();
    vmm.run();
}
