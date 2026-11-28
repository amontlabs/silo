//! The engine's calls to the operating system, through libc. Every failure is named; a write or a
//! flush that fails is `WriteFailed`, which stops the engine.
//!
//! A flush on macOS is `fcntl(F_FULLFSYNC)`: plain `fsync` hands the data to the drive, which may
//! keep it in its cache and write it out of order, so nothing would survive a power cut. A volume
//! that refuses `F_FULLFSYNC` makes the flush fail: the engine never acknowledges a write that
//! is not durable. On Linux a flush is `fdatasync`, and `fsync` for a directory.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

pub const Fd = c.fd_t;
pub const Uid = c.uid_t;

pub const is_darwin = builtin.os.tag.isDarwin();

pub const path_max = 1024;
/// A path as libc takes it, ended by a zero byte.
pub const PathBuf = [path_max:0]u8;

pub const WriteError = error{WriteFailed};
pub const ReadError = error{ReadFailed};
pub const OpenError = error{ NotFound, AccessDenied, OpenFailed, NameTooLong, AlreadyExists };

/// Builds a zero-ended path from `fmt` in `buf`.
pub fn pathZ(buf: *PathBuf, comptime fmt: []const u8, args: anytype) error{NameTooLong}![:0]const u8 {
    return std.mem.printSentinel(buf[0..path_max], fmt, args, 0) catch |err| switch (err) {
        error.NoSpaceLeft => error.NameTooLong,
    };
}

fn errnoOf(rc: anytype) c.E {
    return c.errno(rc);
}

pub fn close(fd: Fd) void {
    _ = c.close(fd);
}

pub const OpenMode = enum { read, write_create, write_existing, read_write_create, read_write_new, create_exclusive, append_create };

pub fn open(path: [:0]const u8, mode: OpenMode) OpenError!Fd {
    var flags: c.O = .{ .CLOEXEC = true, .NOFOLLOW = true };
    switch (mode) {
        .read => flags.ACCMODE = .RDONLY,
        .write_create => {
            flags.ACCMODE = .WRONLY;
            flags.CREAT = true;
            flags.TRUNC = true;
        },
        .write_existing => flags.ACCMODE = .WRONLY,
        .read_write_create => {
            flags.ACCMODE = .RDWR;
            flags.CREAT = true;
        },
        .read_write_new => {
            flags.ACCMODE = .RDWR;
            flags.CREAT = true;
            flags.TRUNC = true;
        },
        // A file that must not exist yet: never one an attacker or an older run put there.
        .create_exclusive => {
            flags.ACCMODE = .RDWR;
            flags.CREAT = true;
            flags.EXCL = true;
        },
        .append_create => {
            flags.ACCMODE = .RDWR;
            flags.CREAT = true;
            flags.APPEND = true;
        },
    }
    while (true) {
        const rc = c.open(path.ptr, flags, @as(c.mode_t, 0o600));
        if (rc >= 0) return rc;
        switch (errnoOf(rc)) {
            .INTR => continue,
            .NOENT => return error.NotFound,
            .ACCES, .PERM, .LOOP => return error.AccessDenied,
            .NAMETOOLONG => return error.NameTooLong,
            .EXIST => return error.AlreadyExists,
            else => return error.OpenFailed,
        }
    }
}

pub fn openDir(path: [:0]const u8) OpenError!Fd {
    const flags: c.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true, .NOFOLLOW = true };
    while (true) {
        const rc = c.open(path.ptr, flags, @as(c.mode_t, 0));
        if (rc >= 0) return rc;
        switch (errnoOf(rc)) {
            .INTR => continue,
            .NOENT => return error.NotFound,
            .ACCES, .PERM, .LOOP, .NOTDIR => return error.AccessDenied,
            .NAMETOOLONG => return error.NameTooLong,
            else => return error.OpenFailed,
        }
    }
}

pub fn writeAll(fd: Fd, bytes: []const u8) WriteError!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (rc < 0) switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.WriteFailed,
        };
        if (rc == 0) return error.WriteFailed;
        done += @intCast(rc);
    }
}

pub fn pwriteAll(fd: Fd, bytes: []const u8, offset: u64) WriteError!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const at = std.math.cast(c.off_t, offset + done) orelse return error.WriteFailed;
        const rc = c.pwrite(fd, bytes[done..].ptr, bytes.len - done, at);
        if (rc < 0) switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.WriteFailed,
        };
        if (rc == 0) return error.WriteFailed;
        done += @intCast(rc);
    }
}

/// Reads until `buf` is full or the end of the file; returns the bytes read.
pub fn readFull(fd: Fd, buf: []u8) ReadError!usize {
    var done: usize = 0;
    while (done < buf.len) {
        const rc = c.read(fd, buf[done..].ptr, buf.len - done);
        if (rc < 0) switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.ReadFailed,
        };
        if (rc == 0) break;
        done += @intCast(rc);
    }
    return done;
}

pub fn preadFull(fd: Fd, buf: []u8, offset: u64) ReadError!usize {
    var done: usize = 0;
    while (done < buf.len) {
        const at = std.math.cast(c.off_t, offset + done) orelse return error.ReadFailed;
        const rc = c.pread(fd, buf[done..].ptr, buf.len - done, at);
        if (rc < 0) switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.ReadFailed,
        };
        if (rc == 0) break;
        done += @intCast(rc);
    }
    return done;
}

/// Makes what was written to `fd` durable.
pub fn flush(fd: Fd) WriteError!void {
    if (is_darwin) {
        while (true) {
            const rc = c.fcntl(fd, c.F.FULLFSYNC);
            if (rc != -1) return;
            switch (errnoOf(rc)) {
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
    } else {
        while (true) {
            const rc = c.fdatasync(fd);
            if (rc != -1) return;
            switch (errnoOf(rc)) {
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
    }
}

/// Makes the entries of a directory durable, after a file in it was made, renamed or removed.
pub fn flushDir(path: [:0]const u8) WriteError!void {
    const fd = openDir(path) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
    };
    defer close(fd);
    if (is_darwin) return flush(fd);
    while (true) {
        if (c.fsync(fd) != -1) return;
        switch (errnoOf(@as(c_int, -1))) {
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

pub fn truncate(fd: Fd, len: u64) WriteError!void {
    const at = std.math.cast(c.off_t, len) orelse return error.WriteFailed;
    while (true) {
        const rc = c.ftruncate(fd, at);
        if (rc != -1) return;
        switch (errnoOf(rc)) {
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

pub const Info = struct {
    /// The device and the inode: together they name one file, whatever path reaches it.
    dev: u64,
    ino: u64,
    uid: Uid,
    mode: u32,
    size: u64,
    kind: Kind,
    mtime_ns: i128,

    pub const Kind = enum { file, directory, socket, symlink, other };

    /// Whether anyone but the owner may read, write or enter it.
    pub fn sharedWithOthers(self: Info) bool {
        return self.mode & 0o077 != 0;
    }

    pub fn sameFile(a: Info, b: Info) bool {
        return a.dev == b.dev and a.ino == b.ino;
    }
};

fn infoOf(st: *const c.Stat) Info {
    const mode: u32 = @intCast(st.mode);
    const kind: Info.Kind = switch (mode & c.S.IFMT) {
        c.S.IFREG => .file,
        c.S.IFDIR => .directory,
        c.S.IFSOCK => .socket,
        c.S.IFLNK => .symlink,
        else => .other,
    };
    const m = st.mtime();
    return .{
        .dev = @intCast(@as(i128, st.dev) & 0xffff_ffff_ffff_ffff),
        .ino = @intCast(st.ino),
        .uid = st.uid,
        .mode = mode & 0o7777,
        .size = std.math.cast(u64, st.size) orelse 0,
        .kind = kind,
        .mtime_ns = @as(i128, m.sec) * std.time.ns_per_s + m.nsec,
    };
}

pub fn stat(path: [:0]const u8) OpenError!Info {
    var st: c.Stat = undefined;
    const rc = c.fstatat(c.AT.FDCWD, path.ptr, &st, c.AT.SYMLINK_NOFOLLOW);
    if (rc != 0) switch (errnoOf(rc)) {
        .NOENT, .NOTDIR => return error.NotFound,
        .ACCES, .PERM => return error.AccessDenied,
        .NAMETOOLONG => return error.NameTooLong,
        else => return error.OpenFailed,
    };
    return infoOf(&st);
}

pub fn fstat(fd: Fd) ReadError!Info {
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0) return error.ReadFailed;
    return infoOf(&st);
}

pub fn geteuid() Uid {
    return c.geteuid();
}

/// Makes a directory only its owner can use. One that is already there is left as it is.
pub fn mkdirPrivate(path: [:0]const u8) WriteError!void {
    const rc = c.mkdir(path.ptr, 0o700);
    if (rc == 0) return;
    switch (errnoOf(rc)) {
        .EXIST => return,
        else => return error.WriteFailed,
    }
}

/// Makes a directory only its owner can use; one already there is a failure.
pub fn mkdirExclusive(path: [:0]const u8) WriteError!void {
    if (c.mkdir(path.ptr, 0o700) != 0) return error.WriteFailed;
}

pub fn chmod(path: [:0]const u8, mode: c.mode_t) WriteError!void {
    if (c.fchmodat(c.AT.FDCWD, path.ptr, mode, 0) != 0) return error.WriteFailed;
}

pub fn rename(from: [:0]const u8, to: [:0]const u8) WriteError!void {
    if (c.rename(from.ptr, to.ptr) != 0) return error.WriteFailed;
}

/// Removes a file; one that is not there is not a failure.
pub fn unlink(path: [:0]const u8) WriteError!void {
    if (c.unlink(path.ptr) == 0) return;
    switch (errnoOf(@as(c_int, -1))) {
        .NOENT => return,
        else => return error.WriteFailed,
    }
}

pub const LockError = error{ AlreadyLocked, LockFailed };

/// Takes the one exclusive lock on `fd`, without waiting.
pub fn lockExclusive(fd: Fd) LockError!void {
    while (true) {
        const rc = c.flock(fd, c.LOCK.EX | c.LOCK.NB);
        if (rc == 0) return;
        switch (errnoOf(rc)) {
            .INTR => continue,
            .AGAIN => return error.AlreadyLocked,
            else => return error.LockFailed,
        }
    }
}

/// Reads a whole file, of at most `max` bytes.
pub fn readFileAlloc(gpa: std.mem.Allocator, path: [:0]const u8, max: usize) (OpenError || ReadError || error{ OutOfMemory, TooLarge })![]u8 {
    const fd = try open(path, .read);
    defer close(fd);
    const info = try fstat(fd);
    if (info.size > max) return error.TooLarge;
    const size: usize = @intCast(info.size);
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    const n = try readFull(fd, buf);
    if (n != size) return error.ReadFailed;
    return buf;
}

/// A name no other file has: `prefix`, then random hex.
pub fn uniqueName(buf: []u8, prefix: []const u8) error{NameTooLong}![]const u8 {
    var rnd: [8]u8 = undefined;
    randomBytes(&rnd);
    return std.fmt.bufPrint(buf, "{s}{x}", .{ prefix, std.mem.readInt(u64, &rnd, .little) }) catch error.NameTooLong;
}

/// Writes a whole file in place of any older one: a new file beside it, under a random name made
/// with `O_EXCL` and `O_NOFOLLOW`, flushed, then renamed over it, then the directory flushed. A
/// reader sees the old file or the new one, never a part.
pub fn writeFileAtomic(dir: [:0]const u8, name: []const u8, bytes: []const u8) (WriteError || error{NameTooLong})!void {
    var name_buf: [96]u8 = undefined;
    var tmp_buf: PathBuf = undefined;
    var dst_buf: PathBuf = undefined;
    const tmp_name = try uniqueName(&name_buf, ".new-");
    const tmp = try pathZ(&tmp_buf, "{s}/{s}", .{ dir, tmp_name });
    const dst = try pathZ(&dst_buf, "{s}/{s}", .{ dir, name });
    const fd = open(tmp, .create_exclusive) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    errdefer unlink(tmp) catch {};
    {
        defer close(fd);
        try writeAll(fd, bytes);
        try flush(fd);
    }
    try rename(tmp, dst);
    try flushDir(dir);
}

extern "c" fn renamex_np(from: [*:0]const u8, to: [*:0]const u8, flags: c_uint) c_int;
const RENAME_SWAP: c_uint = 0x2;

/// Puts `from` at `to` in one step: renamed when `to` is not there, else the two swapped, so that
/// the old content is then at `from`. A reader of `to` sees the old or the new, never a mix.
pub fn renameOrSwap(from: [:0]const u8, to: [:0]const u8) WriteError!enum { renamed, swapped } {
    _ = stat(to) catch |err| switch (err) {
        error.NotFound => {
            try rename(from, to);
            return .renamed;
        },
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.WriteFailed,
    };
    if (is_darwin) {
        if (renamex_np(from.ptr, to.ptr, RENAME_SWAP) != 0) return error.WriteFailed;
    } else {
        const rc = std.os.linux.renameat2(c.AT.FDCWD, from.ptr, c.AT.FDCWD, to.ptr, .{ .EXCHANGE = true });
        if (std.os.linux.errno(rc) != .SUCCESS) return error.WriteFailed;
    }
    return .swapped;
}

/// The path with every symbolic link and `.` and `..` resolved, of a file that exists.
pub fn realpath(path: [:0]const u8, buf: *[path_max]u8) OpenError![]const u8 {
    const p = c.realpath(path.ptr, buf) orelse return switch (c.errno(@as(c_int, -1))) {
        .NOENT, .NOTDIR => error.NotFound,
        .ACCES, .PERM, .LOOP => error.AccessDenied,
        .NAMETOOLONG => error.NameTooLong,
        else => error.OpenFailed,
    };
    return std.mem.sliceTo(p, 0);
}

/// Sets `fd` to return at once from reads and writes that would wait.
pub fn setNonBlocking(fd: Fd) void {
    const fl = c.fcntl(fd, c.F.GETFL);
    _ = c.fcntl(fd, c.F.SETFL, fl | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
}

/// The names in a directory, but `.` and `..`. The caller frees each name and the list.
pub fn listDir(gpa: std.mem.Allocator, path: [:0]const u8) (OpenError || error{OutOfMemory})![][]u8 {
    const dir = c.opendir(path.ptr) orelse return error.NotFound;
    defer _ = c.closedir(dir);
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    while (c.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const copy = try gpa.dupe(u8, name);
        names.append(gpa, copy) catch |err| {
            gpa.free(copy);
            return err;
        };
    }
    return names.toOwnedSlice(gpa);
}

pub fn freeNames(gpa: std.mem.Allocator, names: [][]u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

/// Wall-clock time, in nanoseconds since 1970.
pub fn wallNs() i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.REALTIME, &ts) != 0) return 0;
    return std.math.cast(i64, @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec) orelse 0;
}

/// Time the machine has been awake, in nanoseconds: it stops while the Mac sleeps.
pub fn awakeNs() u64 {
    var ts: c.timespec = undefined;
    const clock = if (is_darwin) c.CLOCK.UPTIME_RAW else c.CLOCK.MONOTONIC;
    if (c.clock_gettime(clock, &ts) != 0) return 0;
    return std.math.cast(u64, @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec) orelse 0;
}

pub fn randomBytes(buf: []u8) void {
    if (is_darwin) {
        c.arc4random_buf(buf.ptr, buf.len);
    } else {
        var done: usize = 0;
        while (done < buf.len) {
            const n = @min(buf.len - done, 256);
            if (c.getentropy(buf[done..].ptr, n) != 0) @panic("no entropy");
            done += n;
        }
    }
}

pub fn sleepMs(ms: u32) void {
    const ts: c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms) };
    _ = c.nanosleep(&ts, null);
}

pub fn getenv(name: [:0]const u8) ?[]const u8 {
    const v = c.getenv(name.ptr) orelse return null;
    return std.mem.sliceTo(v, 0);
}

/// A pipe that wakes a thread waiting in `poll`.
pub const Wake = struct {
    read_fd: Fd,
    write_fd: Fd,

    pub fn init() error{OpenFailed}!Wake {
        var fds: [2]Fd = undefined;
        if (c.pipe(&fds) != 0) return error.OpenFailed;
        for (fds) |fd| {
            _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            const fl = c.fcntl(fd, c.F.GETFL);
            _ = c.fcntl(fd, c.F.SETFL, fl | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
        }
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    pub fn deinit(self: *Wake) void {
        close(self.read_fd);
        close(self.write_fd);
    }

    pub fn signal(self: *Wake) void {
        const b = [1]u8{1};
        _ = c.write(self.write_fd, &b, 1);
    }

    pub fn drain(self: *Wake) void {
        var buf: [64]u8 = undefined;
        while (c.read(self.read_fd, &buf, buf.len) > 0) {}
    }
};

/// A lock between threads.
pub const Mutex = struct {
    inner: c.pthread_mutex_t = .{},

    pub fn lock(m: *Mutex) void {
        switch (c.pthread_mutex_lock(&m.inner)) {
            .SUCCESS => {},
            else => @panic("pthread_mutex_lock"),
        }
    }

    pub fn unlock(m: *Mutex) void {
        switch (c.pthread_mutex_unlock(&m.inner)) {
            .SUCCESS => {},
            else => @panic("pthread_mutex_unlock"),
        }
    }
};

test "a flush, a lock and an atomic write" {
    var dir_buf: PathBuf = undefined;
    var bytes: [8]u8 = undefined;
    randomBytes(&bytes);
    const dir = try pathZ(&dir_buf, "/tmp/silo-sys-{x}", .{std.mem.readInt(u64, &bytes, .little)});
    try mkdirPrivate(dir);
    defer _ = c.rmdir(dir.ptr);
    try writeFileAtomic(dir, "f", "hello");
    var f_buf: PathBuf = undefined;
    const f = try pathZ(&f_buf, "{s}/f", .{dir});
    defer unlink(f) catch {};
    const back = try readFileAlloc(std.testing.allocator, f, 100);
    defer std.testing.allocator.free(back);
    try std.testing.expectEqualStrings("hello", back);
    const info = try stat(f);
    try std.testing.expect(!info.sharedWithOthers());

    const a = try open(f, .read_write_create);
    defer close(a);
    const b = try open(f, .read_write_create);
    defer close(b);
    try lockExclusive(a);
    try std.testing.expectError(error.AlreadyLocked, lockExclusive(b));
    try flush(a);
}
