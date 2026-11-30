//! sbnet: boots one Linux computer through libkrun with at most one virtio-net card, on one of
//! libkrun's Unix-socket transports, and vsock ports mapped to Unix sockets on the Mac.
//!
//!   --net gram:PATH        unixgram, connect to PATH and say VFKT (gvproxy -listen-vfkit)
//!   --net gram-raw:PATH    unixgram, connect to PATH, no VFKT
//!   --net gramfd:N         unixgram on inherited descriptor N (one end of a socketpair)
//!   --net stream:PATH      unixstream, 4-byte big-endian length per frame (gvproxy -listen-qemu)
//!   --net streamfd:N       unixstream on inherited descriptor N
//!   --vsock PORT:PATH:listen   the Mac listens on PATH; a connection reaches the computer's PORT
//!   --vsock PORT:PATH:connect  the computer connects to vsock CID 2 PORT; libkrun dials PATH
//!   --features N           virtio-net feature bits offered (default: podman/krunkit's set)

use std::os::fd::{AsFd, FromRawFd, OwnedFd};

use krun::{
    BlockDevice, ConsoleDevice, DiskFormat, KernelFormat, MmioDeviceManager, NetDevice, NetFlags, Payload, RngDevice,
    TsiFlags, VmmBuilder, VsockDevice,
};

// CSUM, GUEST_CSUM, GUEST_TSO4, GUEST_UFO, HOST_TSO4, HOST_UFO: the set krunkit and the jbd2
// study offer. Without a GUEST_TSO/UFO bit Linux's virtio-net posts 1.5 KB receive buffers, so a
// larger MTU cannot be received.
const DEFAULT_FEATURES: u32 = (1 << 0) | (1 << 1) | (1 << 7) | (1 << 10) | (1 << 11) | (1 << 14);

fn main() {
    let mut kernel = String::new();
    let mut initrd: Option<String> = None;
    let mut disk = String::new();
    let mut seed: Option<String> = None;
    let mut cpus: u8 = 4;
    let mut mem: u32 = 4096;
    let mut cmdline = "root=LABEL=cloudimg-rootfs ro console=hvc0".to_string();
    let mut console = "console.log".to_string();
    let mut net: Option<String> = None;
    let mut mac = "5a:94:ef:e4:0c:ee".to_string();
    let mut features = DEFAULT_FEATURES;
    let mut vsocks: Vec<(u32, String, bool)> = vec![];
    let v: Vec<String> = std::env::args().skip(1).collect();
    let mut i = 0;
    while i + 1 < v.len() {
        let x = v[i + 1].clone();
        match v[i].as_str() {
            "--kernel" => kernel = x,
            "--initrd" => initrd = Some(x),
            "--disk" => disk = x,
            "--seed" => seed = Some(x),
            "--cpus" => cpus = x.parse().unwrap(),
            "--mem" => mem = x.parse().unwrap(),
            "--cmdline" => cmdline = x,
            "--console" => console = x,
            "--net" => net = Some(x),
            "--mac" => mac = x,
            "--features" => features = x.parse().unwrap(),
            "--vsock" => {
                let p: Vec<&str> = x.splitn(3, ':').collect();
                vsocks.push((p[0].parse().unwrap(), p[1].to_string(), p.get(2) != Some(&"connect")));
            }
            k => panic!("unknown argument {k}"),
        }
        i += 2;
    }
    let mac: Vec<u8> = mac.split(':').map(|h| u8::from_str_radix(h, 16).unwrap()).collect();

    let console_log = std::fs::File::create(&console).unwrap();
    let mut devices = MmioDeviceManager::new();
    let mut cb = ConsoleDevice::builder();
    cb.add_default_console(None, Some(console_log.as_fd()), Some(console_log.as_fd())).unwrap();
    devices.add(cb.build().unwrap());
    devices.add(BlockDevice::new("root", &disk, DiskFormat::Raw).unwrap());
    if let Some(seed) = &seed {
        let mut s = BlockDevice::new("seed", seed, DiskFormat::Raw).unwrap();
        s.set_read_only(true);
        devices.add(s);
    }
    let mut vsock = VsockDevice::new(3, TsiFlags::empty()).unwrap();
    for (port, path, listen) in &vsocks {
        vsock.add_unix_port(*port, path, *listen);
    }
    devices.add(vsock);
    if let Some(n) = &net {
        let (kind, arg) = n.split_once(':').unwrap();
        let fd = || unsafe { OwnedFd::from_raw_fd(arg.parse().unwrap()) };
        let dev = match kind {
            "gram" => NetDevice::new_unixgram_path("net0", arg, &mac, features, NetFlags::VFKIT),
            "gram-raw" => NetDevice::new_unixgram_path("net0", arg, &mac, features, NetFlags::empty()),
            "gramfd" => NetDevice::new_unixgram_fd("net0", fd(), &mac, features, NetFlags::empty()),
            "stream" => NetDevice::new_unixstream_path("net0", arg, &mac, features, NetFlags::empty()),
            "streamfd" => NetDevice::new_unixstream_fd("net0", fd(), &mac, features, NetFlags::empty()),
            k => panic!("net kind {k}"),
        };
        devices.add(dev.unwrap_or_else(|e| panic!("net {n}: {e:?}")));
    }
    devices.add(RngDevice::new().unwrap());
    let payload = Payload::load_external(&kernel, KernelFormat::Raw, initrd.as_deref(), &cmdline).unwrap();
    let vmm = VmmBuilder::new()
        .vcpus(cpus)
        .unwrap()
        .ram_mib(mem)
        .unwrap()
        .payload(payload)
        .devices(devices)
        .build()
        .unwrap_or_else(|e| panic!("build: {e:?}"));
    vmm.run();
}
