//! The engine's data directory, and the checks made before anything in it is read.
//!
//! ```
//! <data>/LAYOUT            "silo-data 1\n"
//! <data>/engine/lock       held with flock by the one running engine
//! <data>/engine/state.a    the saved state, two copies written in turn
//! <data>/engine/state.b
//! <data>/engine/log        the inputs since the last save, one slot each
//! <data>/engine/seal.key   the key of the digest a `secrets.add` carries in place of its value
//! <data>/record/h<history>/engine/  the record of the engine, in one history
//! <data>/record/h<history>/c<id>/   the record of one computer, in one history
//! <data>/run/engine.sock   the socket the app and the command call
//! ```
//!
//! Directories are 0700 and files 0600. A directory owned by another user, or open to the group
//! or to others, stops the engine with `insecure_permissions` before it reads a byte from it.

const std = @import("std");
const io = @import("io");
const sys = io.sys;

pub const layout_text = "silo-data 1\n";
pub const layout_prefix = "silo-data ";

pub const StartError = error{
    InsecurePermissions,
    SocketPathTooLong,
    EngineAlreadyRunning,
    WriteFailed,
    ReadFailed,
    VersionUnsupported,
    StateDamaged,
    NameTooLong,
};

pub const DataDir = struct {
    root: sys.PathBuf,
    root_len: usize,
    lock_fd: sys.Fd,

    pub fn path(self: *const DataDir) []const u8 {
        return self.root[0..self.root_len];
    }

    /// A path under the data directory.
    pub fn sub(self: *const DataDir, buf: *sys.PathBuf, rel: []const u8) error{NameTooLong}![:0]const u8 {
        return sys.pathZ(buf, "{s}/{s}", .{ self.path(), rel });
    }

    pub fn socketPath(self: *const DataDir, buf: *sys.PathBuf) error{NameTooLong}![:0]const u8 {
        return self.sub(buf, "run/engine.sock");
    }

    pub fn release(self: *DataDir) void {
        sys.close(self.lock_fd);
    }
};

/// The socket path of the engine whose data is at `data`.
pub fn socketPathOf(buf: *sys.PathBuf, data: []const u8) error{NameTooLong}![:0]const u8 {
    return sys.pathZ(buf, "{s}/run/engine.sock", .{data});
}

/// Fails unless `p` is a directory of this user that nobody else may use.
fn checkPrivateDir(p: [:0]const u8) StartError!void {
    const info = sys.stat(p) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    switch (info.kind) {
        .directory => {},
        .file, .socket, .symlink, .other => return error.InsecurePermissions,
    }
    if (info.uid != sys.geteuid() or info.sharedWithOthers()) return error.InsecurePermissions;
}

fn ensurePrivateDir(p: [:0]const u8) StartError!void {
    sys.mkdirPrivate(p) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
    };
    try checkPrivateDir(p);
}

/// Opens the data directory at `root`, making what is missing, and takes the engine's lock.
pub fn open(root: []const u8) StartError!DataDir {
    var dir: DataDir = .{ .root = undefined, .root_len = 0, .lock_fd = -1 };
    const rz = try sys.pathZ(&dir.root, "{s}", .{std.mem.trimEnd(u8, root, "/")});
    dir.root_len = rz.len;

    // The socket's path is checked first: an engine nobody can reach is no use.
    var sock_buf: sys.PathBuf = undefined;
    const sock = try dir.socketPath(&sock_buf);
    if (sock.len > io.socket.path_len_max) return error.SocketPathTooLong;

    try ensurePrivateDir(rz);
    var buf: sys.PathBuf = undefined;
    for ([_][]const u8{ "engine", "record", "run" }) |rel| {
        try ensurePrivateDir(try dir.sub(&buf, rel));
    }

    const lock = try dir.sub(&buf, "engine/lock");
    dir.lock_fd = sys.open(lock, .read_write_create) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    errdefer sys.close(dir.lock_fd);
    try checkPrivateFile(dir.lock_fd);
    sys.lockExclusive(dir.lock_fd) catch |err| switch (err) {
        error.AlreadyLocked => return error.EngineAlreadyRunning,
        error.LockFailed => return error.WriteFailed,
    };
    try checkLayout(&dir);
    return dir;
}

/// Fails unless the open file belongs to this user and nobody else may use it.
pub fn checkPrivateFile(fd: sys.Fd) StartError!void {
    const info = sys.fstat(fd) catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
    };
    if (info.uid != sys.geteuid() or info.sharedWithOthers()) return error.InsecurePermissions;
}

fn checkLayout(dir: *const DataDir) StartError!void {
    var buf: sys.PathBuf = undefined;
    const p = try dir.sub(&buf, "LAYOUT");
    const fd = sys.open(p, .read) catch |err| switch (err) {
        error.NotFound => {
            sys.writeFileAtomic(dir.root[0..dir.root_len :0], "LAYOUT", layout_text) catch |werr| switch (werr) {
                error.WriteFailed => return error.WriteFailed,
                error.NameTooLong => return error.NameTooLong,
            };
            return;
        },
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    defer sys.close(fd);
    try checkPrivateFile(fd);
    var text: [64]u8 = undefined;
    const n = sys.readFull(fd, &text) catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
    };
    if (std.mem.eql(u8, text[0..n], layout_text)) return;
    if (std.mem.startsWith(u8, text[0..n], layout_prefix)) return error.VersionUnsupported;
    return error.StateDamaged;
}

pub const seal_key_size = 32;

/// The key of `api.secretValueDigest`, made once and kept in `engine/seal.key`, so that a
/// `secrets.add` sent again after a restart has the same digest and is the same call. It is
/// made with `O_EXCL` and `O_NOFOLLOW`, only its owner may read it, and it is flushed before it
/// is used.
pub fn loadSealKey(dir: *const DataDir) StartError![seal_key_size]u8 {
    var buf: sys.PathBuf = undefined;
    const p = try dir.sub(&buf, "engine/seal.key");
    var key: [seal_key_size]u8 = undefined;
    if (sys.open(p, .read)) |fd| {
        defer sys.close(fd);
        try checkPrivateFile(fd);
        const info = sys.fstat(fd) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
        if (info.size != seal_key_size) return error.StateDamaged;
        const n = sys.readFull(fd, &key) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
        if (n != seal_key_size) return error.StateDamaged;
        return key;
    } else |err| switch (err) {
        error.NotFound => {},
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.InsecurePermissions,
        error.NameTooLong => return error.NameTooLong,
    }
    sys.randomBytes(&key);
    errdefer std.crypto.secureZero(u8, &key);
    const fd = sys.open(p, .create_exclusive) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    defer sys.close(fd);
    try sys.writeAll(fd, &key);
    try sys.flush(fd);
    var dbuf: sys.PathBuf = undefined;
    try sys.flushDir(try dir.sub(&dbuf, "engine"));
    return key;
}
