//! The network boundary's own facts: a relay between libkrun's virtio-net and gvproxy, both on
//! Unix datagram sockets carrying one Ethernet frame each (vfkit's protocol), which writes one
//! numbered line for the first packet of each connection leaving the computer: a TCP SYN without
//! ACK (with its initial sequence number), or the first UDP packet of an address and port pair.
//! It stands where Silo's network boundary stands, outside the computer, and trusts nothing in the
//! frames.

use std::collections::HashSet;
use std::fs::File;
use std::io::{BufWriter, Write};
use std::net::{Ipv4Addr, Ipv6Addr};
use std::os::unix::net::{SocketAddr, UnixDatagram};
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Mutex};

#[derive(Default)]
pub struct Boundary {
    /// The last number written: lines are numbered from 1.
    pub n: AtomicU64,
    pub frames_out: AtomicU64,
    pub frames_in: AtomicU64,
    pub bytes_out: AtomicU64,
    pub bytes_in: AtomicU64,
    pub send_errors: AtomicU64,
    last_error: Mutex<String>,
    out: Mutex<Option<BufWriter<File>>>,
    udp_seen: Mutex<HashSet<(Vec<u8>, u16, Vec<u8>, u16)>>,
}

fn now_ns() -> u128 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
}

impl Boundary {
    /// Binds `listen` for libkrun and `listen`.out towards gvproxy at `proxy`, and relays frames
    /// in both directions on two threads, writing facts to `facts`.
    pub fn start(listen: &str, proxy: &str, facts: &str) -> std::io::Result<Arc<Boundary>> {
        let _ = std::fs::remove_file(listen);
        let out_path = format!("{listen}.out");
        let _ = std::fs::remove_file(&out_path);
        let guest = UnixDatagram::bind(listen)?;
        let world = UnixDatagram::bind(&out_path)?;
        world.connect(proxy)?;
        let b = Arc::new(Boundary { out: Mutex::new(Some(BufWriter::new(File::create(facts)?))), ..Default::default() });
        // libkrun binds its end at temp_dir()/krun-net-PID-N.sock (devices/src/virtio/net/
        // unixgram.rs). The address recv_from gives on macOS loses the path's last byte, so the
        // reply goes to the path libkrun is known to bind when the one received does not exist.
        let known = std::env::temp_dir().join(format!("krun-net-{}-0.sock", std::process::id()));
        let peer: Arc<Mutex<Option<SocketAddr>>> = Arc::new(Mutex::new(None));
        let (g2, w2, p2, b2) = (guest.try_clone()?, world.try_clone()?, peer.clone(), b.clone());
        std::thread::Builder::new().name("silo-net-out".into()).spawn(move || {
            let mut buf = vec![0u8; 65536];
            loop {
                let Ok((n, from)) = g2.recv_from(&mut buf) else { continue };
                *p2.lock().unwrap() = Some(from);
                if n != 4 || &buf[..4] != b"VFKT" {
                    b2.frames_out.fetch_add(1, Relaxed);
                    b2.bytes_out.fetch_add(n as u64, Relaxed);
                    b2.look(&buf[..n]);
                }
                let _ = w2.send(&buf[..n]);
            }
        })?;
        let b3 = b.clone();
        std::thread::Builder::new().name("silo-net-in".into()).spawn(move || {
            let mut buf = vec![0u8; 65536];
            loop {
                let Ok(n) = world.recv(&mut buf) else { continue };
                b3.frames_in.fetch_add(1, Relaxed);
                b3.bytes_in.fetch_add(n as u64, Relaxed);
                let to = peer.lock().unwrap().clone();
                let path = to.as_ref().and_then(|t| t.as_pathname()).map(|p| p.to_path_buf());
                let path = path.map(|p| if p.exists() { p } else { known.clone() });
                let sent = match path {
                    Some(p) => guest.send_to(&buf[..n], &p).map(|_| ()),
                    None => Err(std::io::Error::other(format!("no peer path: {to:?}"))),
                };
                if let Err(e) = sent {
                    b3.send_errors.fetch_add(1, Relaxed);
                    *b3.last_error.lock().unwrap() = format!("{e}: {to:?}");
                }
            }
        })?;
        Ok(b)
    }

    fn write(&self, body: String) {
        let n = self.n.fetch_add(1, Relaxed) + 1;
        let line = format!("{{\"n\":{n},\"t\":{},{body}}}\n", now_ns());
        if let Some(w) = self.out.lock().unwrap().as_mut() {
            let _ = w.write_all(line.as_bytes());
            let _ = w.flush();
        }
    }

    /// A frame leaving the computer: a line when it opens a connection.
    fn look(&self, f: &[u8]) {
        if f.len() < 14 {
            return;
        }
        let et = u16::from_be_bytes([f[12], f[13]]);
        let (proto, src, dst, l4): (u8, Vec<u8>, Vec<u8>, &[u8]) = match et {
            0x0800 if f.len() >= 34 => {
                let ihl = ((f[14] & 0x0f) as usize) * 4;
                let frag = u16::from_be_bytes([f[20], f[21]]) & 0x1fff;
                if ihl < 20 || f.len() < 14 + ihl || frag != 0 {
                    return;
                }
                (f[23], f[26..30].to_vec(), f[30..34].to_vec(), &f[14 + ihl..])
            }
            0x86dd if f.len() >= 54 => (f[20], f[22..38].to_vec(), f[38..54].to_vec(), &f[54..]),
            _ => return,
        };
        let show = |a: &[u8]| -> String {
            if a.len() == 4 {
                Ipv4Addr::new(a[0], a[1], a[2], a[3]).to_string()
            } else {
                let mut o = [0u8; 16];
                o.copy_from_slice(a);
                Ipv6Addr::from(o).to_string()
            }
        };
        match proto {
            6 if l4.len() >= 20 => {
                let flags = l4[13];
                if flags & 0x02 == 0 || flags & 0x10 != 0 {
                    return;
                }
                let sport = u16::from_be_bytes([l4[0], l4[1]]);
                let dport = u16::from_be_bytes([l4[2], l4[3]]);
                let isn = u32::from_be_bytes([l4[4], l4[5], l4[6], l4[7]]);
                self.write(format!(
                    "\"proto\":\"tcp\",\"src\":\"{}\",\"sport\":{sport},\"dst\":\"{}\",\"dport\":{dport},\"isn\":{isn}",
                    show(&src),
                    show(&dst)
                ));
            }
            17 if l4.len() >= 8 => {
                let sport = u16::from_be_bytes([l4[0], l4[1]]);
                let dport = u16::from_be_bytes([l4[2], l4[3]]);
                if !self.udp_seen.lock().unwrap().insert((src.clone(), sport, dst.clone(), dport)) {
                    return;
                }
                self.write(format!(
                    "\"proto\":\"udp\",\"src\":\"{}\",\"sport\":{sport},\"dst\":\"{}\",\"dport\":{dport}",
                    show(&src),
                    show(&dst)
                ));
            }
            _ => {}
        }
    }

    pub fn stats_json(&self) -> String {
        format!(
            "{{\"lines\":{},\"frames_out\":{},\"frames_in\":{},\"bytes_out\":{},\"bytes_in\":{},\"send_errors\":{},\"last_error\":{:?}}}",
            self.n.load(Relaxed),
            self.frames_out.load(Relaxed),
            self.frames_in.load(Relaxed),
            self.bytes_out.load(Relaxed),
            self.bytes_in.load(Relaxed),
            self.send_errors.load(Relaxed),
            self.last_error.lock().unwrap()
        )
    }
}
