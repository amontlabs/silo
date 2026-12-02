//! A recording stand-in for `std::fs::{File, OpenOptions}` and `libc::fcntl`, used only by the
//! tests. delta.rs is compiled with its two import lines pointed here and nothing else changed.
//!
//! Every write goes to the real file (the page cache) and is also kept in an undo log until a
//! flush of that file (`F_FULLFSYNC`, `F_BARRIERFSYNC`, `sync_all`) makes it durable. A power cut
//! (`power_cut`) undoes what was not durable: `LoseAll` puts the old bytes back and the old length;
//! `ZeroFill` keeps a file's new length but zeroes the bytes past the old one, as a file system
//! whose size reached the drive before its data. Faults: a full volume after a number of writes
//! to files whose name ends with a suffix, and a power cut in place of the next barrier.
//! State is per thread, so tests run in parallel.
//!
//! A flush can fail (`flush_fails`), as APFS fails one on a full volume when a clone or a local
//! snapshot shares the blocks written: the write was accepted and stays in the page cache, not
//! durable. `F_PUNCHHOLE` goes through `fcntl3`; the macro `fcntl!` is what the tests' copy of
//! delta.rs calls in place of `libc::fcntl`, with two arguments or three.

use std::cell::RefCell;
use std::collections::HashMap;
use std::io;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Crash {
    LoseAll,
    ZeroFill,
    /// The writes to `.idx` files reached the drive; every other file is as in `ZeroFill`.
    KeepIndex,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Ev {
    Write(PathBuf),
    Barrier(PathBuf),
    Full(PathBuf),
    Punch(PathBuf, u64),
    FlushFailed(PathBuf),
    Mark(&'static str),
}

struct Undo {
    off: u64,
    old: Vec<u8>,
    old_len: u64,
    n: usize,
}

#[derive(Default)]
struct State {
    fds: HashMap<RawFd, PathBuf>,
    undo: HashMap<PathBuf, Vec<Undo>>,
    events: Vec<Ev>,
    nospace: Option<(String, u32)>,
    crash_at_barrier: Option<Crash>,
    /// Flushes of files whose path ends with this fail with this errno, `n` more times.
    flush_fault: Option<(String, i32, u32)>,
    crashed: bool,
    /// After a power cut and until `reboot`, the processes are gone: no write reaches a file.
    dead: bool,
}

thread_local! {
    static ST: RefCell<State> = RefCell::new(State::default());
}

pub fn reset() {
    ST.with(|s| *s.borrow_mut() = State::default());
}
pub fn events() -> Vec<Ev> {
    ST.with(|s| s.borrow().events.clone())
}
pub fn mark(m: &'static str) {
    ST.with(|s| s.borrow_mut().events.push(Ev::Mark(m)));
}
/// Writes to a file whose name ends with `suffix` fail with ENOSPC after `after` more writes.
pub fn nospace(suffix: &str, after: u32) {
    ST.with(|s| s.borrow_mut().nospace = Some((suffix.to_string(), after)));
}
pub fn space_freed() {
    ST.with(|s| {
        let mut s = s.borrow_mut();
        s.nospace = None;
        s.flush_fault = None;
    });
}
/// The next `times` flushes (F_FULLFSYNC, F_BARRIERFSYNC, sync_all) of a file or folder whose
/// path ends with `suffix` fail with `errno`. What they would have made durable stays not durable.
pub fn flush_fails(suffix: &str, errno: i32, times: u32) {
    ST.with(|s| s.borrow_mut().flush_fault = Some((suffix.to_string(), errno, times)));
}
fn flush_fault(p: &Path) -> Option<i32> {
    let name = p.to_string_lossy().to_string();
    ST.with(|s| {
        let mut s = s.borrow_mut();
        let hit = match &mut s.flush_fault {
            Some((suf, e, n)) if *n > 0 && name.ends_with(suf.as_str()) => {
                *n -= 1;
                Some(*e)
            }
            _ => None,
        };
        if hit.is_some() {
            s.events.push(Ev::FlushFailed(p.to_path_buf()));
        }
        hit
    })
}
/// The next F_BARRIERFSYNC does not happen: the power is cut in its place and it fails with EIO.
pub fn crash_at_next_barrier(c: Crash) {
    ST.with(|s| s.borrow_mut().crash_at_barrier = Some(c));
}
pub fn crashed() -> bool {
    ST.with(|s| s.borrow().crashed)
}
/// The Mac starts again: files can be written again (by a restore, for example).
pub fn reboot() {
    ST.with(|s| s.borrow_mut().dead = false);
}
fn dead() -> bool {
    ST.with(|s| s.borrow().dead)
}
fn gone() -> io::Error {
    io::Error::from_raw_os_error(libc::EIO)
}

fn durable(p: &Path) {
    ST.with(|s| {
        s.borrow_mut().undo.remove(p);
    });
}

pub fn power_cut(c: Crash) {
    let undo: Vec<(PathBuf, Vec<Undo>)> = ST.with(|s| s.borrow_mut().undo.drain().collect());
    for (p, mut log) in undo {
        if c == Crash::KeepIndex && p.to_string_lossy().ends_with(".idx") {
            continue;
        }
        let Ok(f) = std::fs::OpenOptions::new().write(true).open(&p) else { continue };
        log.reverse();
        let mut min_len = u64::MAX;
        for u in &log {
            f.write_all_at(&u.old, u.off).unwrap();
            min_len = min_len.min(u.old_len);
            if c != Crash::LoseAll {
                let end = u.off + u.n as u64;
                let z0 = u.off.max(u.old_len);
                if end > z0 {
                    f.write_all_at(&vec![0u8; (end - z0) as usize], z0).unwrap();
                }
            }
        }
        if c == Crash::LoseAll {
            f.set_len(min_len).unwrap();
        }
    }
    ST.with(|s| {
        let mut s = s.borrow_mut();
        s.crashed = true;
        s.dead = true;
    });
}

pub struct File {
    inner: std::fs::File,
    path: PathBuf,
}

#[derive(Clone)]
pub struct OpenOptions {
    inner: std::fs::OpenOptions,
    truncate: bool,
}

impl OpenOptions {
    pub fn new() -> OpenOptions {
        OpenOptions { inner: std::fs::OpenOptions::new(), truncate: false }
    }
    pub fn read(&mut self, v: bool) -> &mut Self {
        self.inner.read(v);
        self
    }
    pub fn write(&mut self, v: bool) -> &mut Self {
        self.inner.write(v);
        self
    }
    pub fn create(&mut self, v: bool) -> &mut Self {
        self.inner.create(v);
        self
    }
    pub fn create_new(&mut self, v: bool) -> &mut Self {
        self.inner.create_new(v);
        self
    }
    pub fn truncate(&mut self, v: bool) -> &mut Self {
        self.inner.truncate(v);
        self.truncate = v;
        self
    }
    pub fn open<P: AsRef<Path>>(&self, p: P) -> io::Result<File> {
        // Always readable too, so a write can keep the bytes it replaces for a power cut.
        let f = self.inner.clone().read(true).open(p.as_ref())?;
        let path = p.as_ref().to_path_buf();
        if self.truncate {
            // A truncation is metadata: it is on the drive at once, and drops older undo entries.
            durable(&path);
        }
        File::register(f, path)
    }
}

impl File {
    fn register(inner: std::fs::File, path: PathBuf) -> io::Result<File> {
        ST.with(|s| s.borrow_mut().fds.insert(inner.as_raw_fd(), path.clone()));
        Ok(File { inner, path })
    }
    pub fn open<P: AsRef<Path>>(p: P) -> io::Result<File> {
        let f = std::fs::File::open(p.as_ref())?;
        File::register(f, p.as_ref().to_path_buf())
    }
    pub fn metadata(&self) -> io::Result<std::fs::Metadata> {
        self.inner.metadata()
    }
    pub fn sync_all(&self) -> io::Result<()> {
        if dead() {
            return Err(gone());
        }
        if let Some(e) = flush_fault(&self.path) {
            return Err(io::Error::from_raw_os_error(e));
        }
        ST.with(|s| s.borrow_mut().events.push(Ev::Full(self.path.clone())));
        durable(&self.path);
        self.inner.sync_all()
    }
    pub fn set_len(&self, n: u64) -> io::Result<()> {
        if dead() {
            return Err(gone());
        }
        // A truncation back after a failed copy: on the drive at once, as metadata.
        durable(&self.path);
        self.inner.set_len(n)
    }
}

impl Drop for File {
    fn drop(&mut self) {
        let fd = self.inner.as_raw_fd();
        let _ = ST.try_with(|s| s.borrow_mut().fds.remove(&fd));
    }
}

impl AsRawFd for File {
    fn as_raw_fd(&self) -> RawFd {
        self.inner.as_raw_fd()
    }
}

impl FileExt for File {
    fn read_at(&self, buf: &mut [u8], off: u64) -> io::Result<usize> {
        self.inner.read_at(buf, off)
    }
    fn write_at(&self, buf: &[u8], off: u64) -> io::Result<usize> {
        if dead() {
            return Err(gone());
        }
        let name = self.path.to_string_lossy().to_string();
        let full = ST.with(|s| {
            let mut s = s.borrow_mut();
            match &mut s.nospace {
                Some((suf, n)) if name.ends_with(suf.as_str()) => {
                    if *n == 0 {
                        true
                    } else {
                        *n -= 1;
                        false
                    }
                }
                _ => false,
            }
        });
        if full {
            return Err(io::Error::from_raw_os_error(libc::ENOSPC));
        }
        let old_len = self.inner.metadata()?.len();
        let mut old = vec![0u8; buf.len()];
        let got = if off < old_len { self.inner.read_at(&mut old, off)? } else { 0 };
        old.truncate(got);
        let n = self.inner.write_at(buf, off)?;
        ST.with(|s| {
            let mut s = s.borrow_mut();
            s.events.push(Ev::Write(self.path.clone()));
            s.undo.entry(self.path.clone()).or_default().push(Undo { off, old, old_len, n });
        });
        Ok(n)
    }
}

/// `libc::fcntl(fd, cmd)` with no third argument, as delta.rs calls it.
pub unsafe fn fcntl(fd: libc::c_int, cmd: libc::c_int) -> libc::c_int {
    if dead() {
        unsafe { *libc::__error() = libc::EIO };
        return -1;
    }
    let path = ST.with(|s| s.borrow().fds.get(&fd).cloned());
    if cmd == libc::F_BARRIERFSYNC {
        if let Some(c) = ST.with(|s| s.borrow_mut().crash_at_barrier.take()) {
            power_cut(c);
            unsafe { *libc::__error() = libc::EIO };
            return -1;
        }
    }
    if let Some(p) = &path {
        if cmd == libc::F_BARRIERFSYNC || cmd == libc::F_FULLFSYNC {
            if let Some(e) = flush_fault(p) {
                unsafe { *libc::__error() = e };
                return -1;
            }
            ST.with(|s| {
                s.borrow_mut().events.push(if cmd == libc::F_BARRIERFSYNC {
                    Ev::Barrier(p.clone())
                } else {
                    Ev::Full(p.clone())
                })
            });
            durable(p);
        }
    }
    unsafe { libc::fcntl(fd, cmd) }
}

/// `libc::fcntl(fd, F_PUNCHHOLE, &arg)`: recorded, then done on the real file. A punch is
/// metadata and data at once; the shim does not undo it at a power cut.
pub unsafe fn fcntl3(fd: libc::c_int, cmd: libc::c_int, arg: &libc::fpunchhole_t) -> libc::c_int {
    if dead() {
        unsafe { *libc::__error() = libc::EIO };
        return -1;
    }
    if cmd == libc::F_PUNCHHOLE {
        if let Some(p) = ST.with(|s| s.borrow().fds.get(&fd).cloned()) {
            ST.with(|s| s.borrow_mut().events.push(Ev::Punch(p, arg.fp_offset as u64)));
        }
    }
    unsafe { libc::fcntl(fd, cmd, arg as *const libc::fpunchhole_t) }
}

/// What `libc::fcntl(` becomes in the tests' copy of delta.rs: two arguments or three.
#[macro_export]
macro_rules! fcntl {
    ($fd:expr, $cmd:expr) => {
        $crate::shimfs::fcntl($fd, $cmd)
    };
    ($fd:expr, $cmd:expr, $arg:expr) => {
        $crate::shimfs::fcntl3($fd, $cmd, $arg)
    };
}
