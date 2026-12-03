//! The engine's data directory, and the checks made before anything in it is read.
//!
//! ```
//! <data>/                  held with flock by the one running engine
//! <data>/LAYOUT            "silo-data 1\n"
//! <data>/engine/state.a    the saved state, two copies written in turn
//! <data>/engine/state.b
//! <data>/engine/log        the inputs since the last save, one slot each
//! <data>/engine/seal.key   the key of the digest a `secrets.add` carries in place of its value
//! <data>/record/h<history>/engine/  the record of the engine, in one history
//! <data>/record/h<history>/c<id>/   the record of one computer, in one history
//! <data>/run/engine.sock   the socket the app and the command call
//! <data>/run/record.sock   the socket the helpers send their computers' lines to
//! ```
//!
//! Directories are 0700 and files 0600. A directory owned by another user, or open to the group
//! or to others, stops the engine with `insecure_permissions` before it reads a byte from it.
//! A directory the engine makes, or finds, is flushed into its parent before anything is written
//! in it, so a crash never takes a flushed file away with the directory that held it.
//!
//! One engine at a time: the engine opens the data directory itself and takes `flock` on it,
//! before it makes or reads anything in it. Nothing removed or moved inside the directory, a lock
//! file, `engine/` or the socket, releases that lock; the kernel releases it when the engine's
//! process ends. A lock on a file inside would not hold: `flock` belongs to the open file, so once
//! its name is removed the next engine makes a new file and locks that one. While it runs, the
//! engine checks that its path still names the directory it locked (`checkInPlace`). Once the
//! directory is moved or removed, the path may be another engine's, and the engine stops.
//!
//! Every call goes through the `sys.Sys` the directory was opened with, which the store and the
//! seal key use too.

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
    EntropyFailed,
};

pub const DataDir = struct {
    ops: *const sys.Sys,
    root: sys.PathBuf,
    root_len: usize,
    /// The data directory, open and locked.
    lock_fd: sys.Fd,
    /// The device and inode of the directory locked, as `fstat` of `lock_fd` gave them.
    locked: sys.Info,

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

    /// The socket the helpers send their computers' lines to (`record_server.zig`).
    pub fn recordSocketPath(self: *const DataDir, buf: *sys.PathBuf) error{NameTooLong}![:0]const u8 {
        return self.sub(buf, "run/record.sock");
    }

    pub fn rootZ(self: *const DataDir) [:0]const u8 {
        return self.root[0..self.root_len :0];
    }

    pub fn release(self: *DataDir) void {
        self.ops.close(self.lock_fd);
    }

    /// Fails unless the data directory's path still names the directory this engine locked. A
    /// directory moved or removed under its engine keeps the lock, and the path is then free for
    /// another engine: anything this one writes by path would land in that one's files. The
    /// device and inode are compared, never the count of links: on APFS a directory removed or
    /// moved under an open descriptor still counts 2. A path that cannot be read is a failure of
    /// its own, never taken for one in place.
    pub fn checkInPlace(self: *const DataDir) error{ DataDirectoryGone, ReadFailed }!void {
        const now = self.ops.stat(self.rootZ()) catch |err| switch (err) {
            error.NotFound => return error.DataDirectoryGone,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.ReadFailed,
        };
        if (!now.sameFile(self.locked)) return error.DataDirectoryGone;
    }
};

/// The socket path of the engine whose data is at `data`.
pub fn socketPathOf(buf: *sys.PathBuf, data: []const u8) error{NameTooLong}![:0]const u8 {
    return sys.pathZ(buf, "{s}/run/engine.sock", .{data});
}

/// Fails unless `p` is a directory of this user that nobody else may use.
fn checkPrivateDir(ops: *const sys.Sys, p: [:0]const u8) StartError!void {
    const info = ops.stat(p) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    try checkPrivateDirInfo(ops, info);
}

fn checkPrivateDirInfo(ops: *const sys.Sys, info: sys.Info) StartError!void {
    switch (info.kind) {
        .directory => {},
        .file, .socket, .symlink, .other => return error.InsecurePermissions,
    }
    if (info.uid != ops.geteuid() or info.sharedWithOthers()) return error.InsecurePermissions;
}

/// Makes `p` when it is not there, checks it, and flushes its entry into its parent, whether it
/// was made now or found: an entry that a start before this one made, and stopped before it
/// flushed, reads from the system's cache as if it were durable, and a crash would take it with
/// everything under it.
fn ensurePrivateDir(ops: *const sys.Sys, p: [:0]const u8) StartError!void {
    const found = if (ops.stat(p)) |info| blk: {
        try checkPrivateDirInfo(ops, info);
        break :blk true;
    } else |err| switch (err) {
        error.NotFound => false,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    if (!found) ops.mkdirPrivate(p) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
    };
    // A relative path of one name is in the working directory.
    var parent_buf: sys.PathBuf = undefined;
    const parent = try sys.pathZ(&parent_buf, "{s}", .{std.fs.path.dirnamePosix(p) orelse "."});
    try flushNewDir(ops, parent, p, !found);
    if (!found) try checkPrivateDir(ops, p);
}

/// Flushes `parent`, into which the directory `p` was just made when `made`. A flush that fails
/// may have dropped the entry while the system's cache still shows it (`fail_dropping`): a start
/// after this one would find the directory, take it for durable, and nothing would ever flush
/// its entry again. So the directory, still empty, is removed before the failure is returned,
/// and the next start makes it anew.
pub fn flushNewDir(ops: *const sys.Sys, parent: [:0]const u8, p: [:0]const u8, made: bool) error{WriteFailed}!void {
    ops.flushDir(parent) catch |err| switch (err) {
        error.WriteFailed => {
            if (made) ops.rmdir(p) catch |rm_err| switch (rm_err) {
                // The flush already failed and says so; a directory left is flushed by the next
                // start that finds it, unless this flush dropped its entry too.
                error.WriteFailed => {},
            };
            return error.WriteFailed;
        },
    };
}

/// Opens the data directory at `root`, making what is missing, and takes the engine's lock.
pub fn open(root: []const u8) StartError!DataDir {
    return openWithSys(&sys.real, root);
}

/// `open`, on the machine `ops`. Everything done with the directory goes through `ops` after.
pub fn openWithSys(ops: *const sys.Sys, root: []const u8) StartError!DataDir {
    var dir: DataDir = .{ .ops = ops, .root = undefined, .root_len = 0, .lock_fd = -1, .locked = undefined };
    const rz = try sys.pathZ(&dir.root, "{s}", .{std.mem.trimEnd(u8, root, "/")});
    dir.root_len = rz.len;

    // The sockets' paths are checked first: an engine nobody can reach is no use.
    var sock_buf: sys.PathBuf = undefined;
    const sock = try dir.socketPath(&sock_buf);
    if (sock.len > io.socket.path_len_max) return error.SocketPathTooLong;
    const record_sock = try dir.recordSocketPath(&sock_buf);
    if (record_sock.len > io.socket.path_len_max) return error.SocketPathTooLong;

    try ensurePrivateDir(ops, rz);
    // The lock is the data directory itself, taken before anything in it is made or read. The
    // directory locked is the one checked: its own descriptor is, not the path again.
    dir.lock_fd = ops.openDir(rz) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    errdefer ops.close(dir.lock_fd);
    dir.locked = ops.fstat(dir.lock_fd) catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
    };
    try checkPrivateDirInfo(ops, dir.locked);
    ops.lockExclusive(dir.lock_fd) catch |err| switch (err) {
        error.AlreadyLocked => return error.EngineAlreadyRunning,
        error.LockFailed => return error.WriteFailed,
    };
    var buf: sys.PathBuf = undefined;
    for ([_][]const u8{ "engine", "record", "run" }) |rel| {
        try ensurePrivateDir(ops, try dir.sub(&buf, rel));
    }
    try checkLayout(&dir);
    return dir;
}

/// Removes the new files a stop left in the data directory and in `engine/` before their rename:
/// a copy of the layout, of the log, or of the seal key, which no reader looks for and nothing
/// else removes. Called with the lock held, before anything there is read or written.
pub fn removeNewFiles(dir: *const DataDir, gpa: std.mem.Allocator) (StartError || error{OutOfMemory})!void {
    var buf: sys.PathBuf = undefined;
    for ([_][:0]const u8{ dir.rootZ(), try dir.sub(&buf, "engine") }) |p| {
        dir.ops.removeNewFiles(gpa, p) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
        };
    }
}

/// Fails unless the open file belongs to this user and nobody else may use it.
pub fn checkPrivateFile(fd: sys.Fd) StartError!void {
    return checkPrivateFileWithSys(&sys.real, fd);
}

pub fn checkPrivateFileWithSys(ops: *const sys.Sys, fd: sys.Fd) StartError!void {
    const info = ops.fstat(fd) catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
    };
    if (info.uid != ops.geteuid() or info.sharedWithOthers()) return error.InsecurePermissions;
}

fn checkLayout(dir: *const DataDir) StartError!void {
    const ops = dir.ops;
    var buf: sys.PathBuf = undefined;
    const p = try dir.sub(&buf, "LAYOUT");
    const fd = ops.open(p, .read) catch |err| switch (err) {
        error.NotFound => {
            ops.writeFileAtomic(dir.rootZ(), "LAYOUT", layout_text) catch |werr| switch (werr) {
                error.WriteFailed => return error.WriteFailed,
                error.NameTooLong => return error.NameTooLong,
            };
            return;
        },
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    defer ops.close(fd);
    try checkPrivateFileWithSys(ops, fd);
    var text: [64]u8 = undefined;
    const n = ops.readFull(fd, &text) catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
    };
    if (std.mem.eql(u8, text[0..n], layout_text)) return;
    if (std.mem.startsWith(u8, text[0..n], layout_prefix)) return error.VersionUnsupported;
    return error.StateDamaged;
}

pub const seal_key_size = 32;

/// The key of `api.secretValueDigest`, made once and kept in `engine/seal.key`, so that a
/// `secrets.add` sent again after a restart has the same digest and is the same call. It is
/// written to a new file made with `O_EXCL` and `O_NOFOLLOW` that only its owner may read,
/// flushed, and renamed into place before it is used.
pub fn loadSealKey(dir: *const DataDir) StartError![seal_key_size]u8 {
    const ops = dir.ops;
    var buf: sys.PathBuf = undefined;
    const p = try dir.sub(&buf, "engine/seal.key");
    var key: [seal_key_size]u8 = undefined;
    var dir_buf: sys.PathBuf = undefined;
    const engine_dir = try dir.sub(&dir_buf, "engine");
    if (ops.open(p, .read)) |fd| {
        defer ops.close(fd);
        try checkPrivateFileWithSys(ops, fd);
        const info = ops.fstat(fd) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
        if (info.size != seal_key_size) return error.StateDamaged;
        const n = ops.readFull(fd, &key) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
        if (n != seal_key_size) return error.StateDamaged;
        errdefer std.crypto.secureZero(u8, &key);
        // A key that a start before this one renamed into place, and stopped before it flushed
        // `engine/`, reads from the system's cache as if it were durable; one whose flush failed
        // may never reach the disk, for that flush dropped it. It is written again, whole, and
        // renamed into place before it is handed out, or a crash could take it, and a
        // `secrets.add` sent again would no longer be the same call.
        ops.writeFileAtomic(engine_dir, "seal.key", &key) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        return key;
    } else |err| switch (err) {
        error.NotFound => {},
        // A symbolic link in its place, or a file this user may not read.
        error.AccessDenied => return error.InsecurePermissions,
        error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    }
    try ops.randomBytes(&key);
    errdefer std.crypto.secureZero(u8, &key);
    // Written whole beside its place, flushed, then renamed there: a stop mid-write never
    // leaves a key cut short.
    ops.writeFileAtomic(engine_dir, "seal.key", &key) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    return key;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const SimSys = io.sim_sys.SimSys;

test "a data directory is made private, locked, and opened again" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/home");
    const ops = sim.ops();
    var dir = try openWithSys(&ops, "/home/silo/");
    try testing.expectEqualStrings("/home/silo", dir.path());
    try testing.expectEqualStrings(layout_text, sim.contents("/home/silo/LAYOUT").?);
    // One engine at a time.
    try testing.expectError(error.EngineAlreadyRunning, openWithSys(&ops, "/home/silo"));
    const key = try loadSealKey(&dir);
    try testing.expectEqualSlices(u8, &key, &try loadSealKey(&dir));
    dir.release();
    var again = try openWithSys(&ops, "/home/silo");
    again.release();
    try sim.expectNoLeaks();
}

test "W4C-2: a second engine is refused whatever is removed or moved inside the data directory" {
    // What a user removes or moves while an engine runs, as one does a stale lock.
    const Change = enum { remove_lock_file, remove_run, remove_engine_dir, move_engine_dir };
    var let_in: usize = 0;
    for (std.enums.values(Change)) |change| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/home");
        const ops = sim.ops();
        var first = try openWithSys(&ops, "/home/silo");
        defer first.release();
        switch (change) {
            .remove_lock_file => if (sim.exists("/home/silo/engine/lock")) sim.removeDurable("/home/silo/engine/lock"),
            .remove_run => sim.removeDurable("/home/silo/run"),
            .remove_engine_dir => sim.removeDurable("/home/silo/engine"),
            .move_engine_dir => sim.moveDurable("/home/silo/engine", "/home/silo/engine.old"),
        }
        if (openWithSys(&ops, "/home/silo")) |taken| {
            var second = taken;
            second.release();
            std.debug.print("{t}: a second engine took the data directory\n", .{change});
            let_in += 1;
        } else |err| try testing.expectEqual(error.EngineAlreadyRunning, err);
    }
    try testing.expectEqual(@as(usize, 0), let_in);
}

test "a directory or file that another user owns or may use stops the start" {
    const Case = struct { path: []const u8, mode: ?u32 = null, uid: ?u32 = null };
    const cases = [_]Case{
        .{ .path = "/home/silo", .mode = 0o755 },
        .{ .path = "/home/silo", .uid = 0 },
        .{ .path = "/home/silo/engine", .mode = 0o750 },
        .{ .path = "/home/silo/record", .uid = 0 },
        .{ .path = "/home/silo/LAYOUT", .mode = 0o640 },
    };
    for (cases) |case| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/home");
        const ops = sim.ops();
        var dir = try openWithSys(&ops, "/home/silo");
        dir.release();
        if (case.mode) |m| sim.chmod(case.path, m);
        if (case.uid) |u| sim.chown(case.path, u);
        try testing.expectError(error.InsecurePermissions, openWithSys(&ops, "/home/silo"));
        try sim.expectNoLeaks();
    }
    // A file where a directory goes.
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.writeDurable("/home/silo/engine", "");
    const ops = sim.ops();
    try testing.expectError(error.InsecurePermissions, openWithSys(&ops, "/home/silo"));
    // A seal key another user may read.
    sim.removeDurable("/home/silo/engine");
    var dir = try openWithSys(&ops, "/home/silo");
    defer dir.release();
    _ = try loadSealKey(&dir);
    sim.chmod("/home/silo/engine/seal.key", 0o644);
    try testing.expectError(error.InsecurePermissions, loadSealKey(&dir));
    sim.chmod("/home/silo/engine/seal.key", 0o600);
    sim.writeDurable("/home/silo/engine/seal.key", "short");
    try testing.expectError(error.StateDamaged, loadSealKey(&dir));
}

test "a layout of another version is refused by name, and one that does not read is damage" {
    for ([_]struct { text: []const u8, err: StartError }{
        .{ .text = "silo-data 2\n", .err = error.VersionUnsupported },
        .{ .text = "something else\n", .err = error.StateDamaged },
        .{ .text = "", .err = error.StateDamaged },
    }) |case| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/home/silo");
        sim.writeDurable("/home/silo/LAYOUT", case.text);
        const ops = sim.ops();
        try testing.expectError(case.err, openWithSys(&ops, "/home/silo"));
        try testing.expectEqualStrings(case.text, sim.contents("/home/silo/LAYOUT").?);
        try sim.expectNoLeaks();
    }
}

test "a seal key made and flushed survives a crash, with the directories that hold it" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/home");
    const ops = sim.ops();
    var dir = try openWithSys(&ops, "/home/silo");
    const key = try loadSealKey(&dir);
    sim.crash();
    dir.release();
    sim.restart();
    var again = try openWithSys(&ops, "/home/silo");
    defer again.release();
    const kept = sim.contents("/home/silo/engine/seal.key") orelse return error.TestUnexpectedResult;
    try testing.expectEqualSlices(u8, &key, kept);
}

test "a failure or a crash at any call of the start never leaves a directory that does not open" {
    const Run = struct {
        fn run(ops: *const sys.Sys) StartError![seal_key_size]u8 {
            var dir = try openWithSys(ops, "/home/silo");
            defer dir.release();
            return loadSealKey(&dir);
        }
    };
    var total: u64 = 0;
    {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/home");
        const ops = sim.ops();
        _ = try Run.run(&ops);
        total = sim.calls;
    }
    var struck: u64 = 0;
    for (1..total + 1) |k| {
        for (std.enums.values(io.sim_sys.Effect)) |effect| {
            var sim: SimSys = .init(testing.allocator, .{ .seed = k });
            defer sim.deinit();
            sim.mkdirDurable("/home");
            sim.fault = .{ .at = k, .effect = effect };
            const ops = sim.ops();
            if (Run.run(&ops)) |_| {} else |err| switch (err) {
                error.WriteFailed, error.ReadFailed => {},
                else => return err,
            }
            struck += @intFromBool(sim.struck);
            try testing.expectEqual(@as(usize, 0), sim.openFds());
            sim.restart();
            // The start runs again to its end, and a key once written stays the key.
            const before = if (sim.contents("/home/silo/engine/seal.key")) |b| try testing.allocator.dupe(u8, b) else null;
            defer if (before) |b| testing.allocator.free(b);
            const key = try Run.run(&ops);
            if (before) |b| if (b.len == seal_key_size) try testing.expectEqualSlices(u8, b, &key);
            try testing.expectEqualStrings(layout_text, sim.contents("/home/silo/LAYOUT").?);
            try testing.expectEqual(@as(usize, 0), sim.openFds());
        }
    }
    try testing.expectEqual(total * std.enums.values(io.sim_sys.Effect).len, struck);
}

test "a start after a failed call makes what it finds durable before it hands out a key" {
    // The start stopped on a failed call, and runs again on the same machine with its cache
    // intact: what the failed one left there reads as if durable. The key it hands out is the
    // key after a crash.
    const Run = struct {
        fn run(ops: *const sys.Sys) StartError![seal_key_size]u8 {
            var dir = try openWithSys(ops, "/home/silo");
            defer dir.release();
            return loadSealKey(&dir);
        }
    };
    var total: u64 = 0;
    {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/home");
        _ = try Run.run(&sim.ops());
        total = sim.calls;
    }
    for (1..total + 1) |k| for ([_]io.sim_sys.Effect{ .fail, .fail_partial, .fail_dropping }) |effect| for (std.enums.values(io.sim_sys.Crash)) |how| {
        var sim: SimSys = .init(testing.allocator, .{ .seed = k });
        defer sim.deinit();
        sim.mkdirDurable("/home");
        sim.fault = .{ .at = k, .effect = effect };
        const ops = sim.ops();
        if (Run.run(&ops)) |_| {} else |err| switch (err) {
            error.WriteFailed, error.ReadFailed => {},
            else => return err,
        }
        try testing.expect(sim.struck and !sim.crashed);
        const key = try Run.run(&ops);
        sim.crashAs(how);
        sim.restart();
        const again = try Run.run(&ops);
        if (!std.mem.eql(u8, &key, &again)) {
            std.debug.print("call {d} {t}, then {t}: the key handed out was lost\n", .{ k, effect, how });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(@as(usize, 0), sim.openFds());
    };
}

test "a data directory at a relative path is flushed into the working directory" {
    var sim: SimSys = .init(testing.allocator, .{ .cwd = "/work" });
    defer sim.deinit();
    sim.mkdirDurable("/work");
    const ops = sim.ops();
    var dir = try openWithSys(&ops, "data");
    const key = try loadSealKey(&dir);
    dir.release();
    sim.crash();
    sim.restart();
    try testing.expect(sim.exists("/work/data/engine/seal.key"));
    var again = try openWithSys(&ops, "data");
    const kept = try loadSealKey(&again);
    again.release();
    try testing.expectEqualSlices(u8, &key, &kept);
    try sim.expectNoLeaks();
}
