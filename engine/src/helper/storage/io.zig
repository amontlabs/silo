//! The storage's calls to the system, in the one folder that holds a computer's disk, its deltas,
//! its bases and its forks. `StorageIo` puts every call behind one interface so that the same
//! store runs on the Mac (`PosixStorageIo`) and on a simulated machine that loses, tears, zeroes
//! and reorders what was not flushed, and runs out of space where a test says (`SimStorageIo`).
//!
//! A flush is `F_FULLFSYNC` on macOS: plain `fsync` leaves the bytes in the drive's cache, out of
//! order. A flush that fails is a write that failed: on APFS a write over a block shared with a
//! clone is accepted, then fails at the flush with `ENOSPC`, while reads already see it.

const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{
    /// The volume is full: `ENOSPC`, at a write, a flush, a reservation, a clone or a punch.
    NoSpace,
    NotFound,
    AlreadyExists,
    /// Any other failure of the system.
    Failed,
    /// The simulated machine stopped: every call fails until it starts again.
    Crashed,
};

/// A file opened in the folder.
pub const Handle = struct { id: u32 };

/// The longest name of a file in the folder.
pub const name_max = 64;
/// The most names a listing of the folder holds; a folder with more is refused. It holds the
/// two files of each of the 256 deltas a chain reads, 128 bases, the files of 128 forks, the
/// disk and a restore's two files (`chain.zig`), with room to spare.
pub const names_max = 1024;

pub const Name = struct {
    buf: [name_max]u8 = @splat(0),
    len: u8 = 0,

    pub fn of(text: []const u8) Error!Name {
        if (text.len > name_max) return error.Failed;
        var n: Name = .{};
        @memcpy(n.buf[0..text.len], text);
        n.len = @intCast(text.len);
        return n;
    }

    pub fn slice(self: *const Name) []const u8 {
        return self.buf[0..self.len];
    }
};

/// The names of a folder, in no order.
pub const Names = struct {
    items: [names_max]Name = undefined,
    len: usize = 0,

    pub fn add(self: *Names, text: []const u8) Error!void {
        if (self.len == names_max) return error.Failed;
        self.items[self.len] = try Name.of(text);
        self.len += 1;
    }

    pub fn slice(self: *const Names) []const Name {
        return self.items[0..self.len];
    }
};

pub const StorageIo = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Makes the file `name`; with `exclusive`, a file already there is `AlreadyExists`
        /// (`O_EXCL`), else it is opened as it is.
        create: *const fn (*anyopaque, []const u8, bool) Error!Handle,
        open: *const fn (*anyopaque, []const u8) Error!Handle,
        close: *const fn (*anyopaque, Handle) void,
        pwrite: *const fn (*anyopaque, Handle, []const u8, u64) Error!void,
        /// Reads until `buf` is full or the end; returns the bytes read.
        pread: *const fn (*anyopaque, Handle, []u8, u64) Error!usize,
        size: *const fn (*anyopaque, Handle) Error!u64,
        /// `F_FULLFSYNC`: what was written to the file reaches the drive.
        fullsync: *const fn (*anyopaque, Handle) Error!void,
        /// Sets space aside for `len` more bytes past the end (`F_PREALLOCATE`).
        reserve: *const fn (*anyopaque, Handle, u64) Error!void,
        /// Frees the 4 KiB-aligned range, which then reads as zeros (`F_PUNCHHOLE`).
        punch: *const fn (*anyopaque, Handle, u64, u64) Error!void,
        /// Makes the folder's entries durable: files made, renamed and removed.
        sync_dir: *const fn (*anyopaque) Error!void,
        rename: *const fn (*anyopaque, []const u8, []const u8) Error!void,
        unlink: *const fn (*anyopaque, []const u8) Error!void,
        /// A block-sharing clone of `from` at `to`, which must not exist (`clonefile`).
        clone: *const fn (*anyopaque, []const u8, []const u8) Error!void,
        exists: *const fn (*anyopaque, []const u8) Error!bool,
        list: *const fn (*anyopaque, *Names) Error!void,
    };

    pub fn create(s: StorageIo, name: []const u8, exclusive: bool) Error!Handle {
        return s.vtable.create(s.ptr, name, exclusive);
    }
    pub fn open(s: StorageIo, name: []const u8) Error!Handle {
        return s.vtable.open(s.ptr, name);
    }
    pub fn close(s: StorageIo, h: Handle) void {
        s.vtable.close(s.ptr, h);
    }
    pub fn pwrite(s: StorageIo, h: Handle, bytes: []const u8, off: u64) Error!void {
        return s.vtable.pwrite(s.ptr, h, bytes, off);
    }
    pub fn pread(s: StorageIo, h: Handle, buf: []u8, off: u64) Error!usize {
        return s.vtable.pread(s.ptr, h, buf, off);
    }
    pub fn size(s: StorageIo, h: Handle) Error!u64 {
        return s.vtable.size(s.ptr, h);
    }
    pub fn fullsync(s: StorageIo, h: Handle) Error!void {
        return s.vtable.fullsync(s.ptr, h);
    }
    pub fn reserve(s: StorageIo, h: Handle, len: u64) Error!void {
        return s.vtable.reserve(s.ptr, h, len);
    }
    pub fn punch(s: StorageIo, h: Handle, off: u64, len: u64) Error!void {
        return s.vtable.punch(s.ptr, h, off, len);
    }
    pub fn syncDir(s: StorageIo) Error!void {
        return s.vtable.sync_dir(s.ptr);
    }
    pub fn rename(s: StorageIo, from: []const u8, to: []const u8) Error!void {
        return s.vtable.rename(s.ptr, from, to);
    }
    pub fn unlink(s: StorageIo, name: []const u8) Error!void {
        return s.vtable.unlink(s.ptr, name);
    }
    pub fn clone(s: StorageIo, from: []const u8, to: []const u8) Error!void {
        return s.vtable.clone(s.ptr, from, to);
    }
    pub fn exists(s: StorageIo, name: []const u8) Error!bool {
        return s.vtable.exists(s.ptr, name);
    }
    pub fn list(s: StorageIo, out: *Names) Error!void {
        out.len = 0;
        return s.vtable.list(s.ptr, out);
    }

    /// Reads exactly `buf.len` bytes; a file that ends first fails.
    pub fn preadExact(s: StorageIo, h: Handle, buf: []u8, off: u64) Error!void {
        const got = try s.pread(h, buf, off);
        if (got != buf.len) return error.Failed;
    }

    /// Removes `name`, and says nothing when it is not there.
    pub fn unlinkIfThere(s: StorageIo, name: []const u8) Error!void {
        s.unlink(name) catch |err| switch (err) {
            error.NotFound => {},
            error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
        };
    }
};

// ---------------------------------------------------------------------------------------------
// The Mac, and Linux for the tests: libc in one folder.

const c = std.c;
const is_darwin = builtin.os.tag.isDarwin();
const path_max = 1024;

pub const PosixStorageIo = struct {
    dir: [path_max:0]u8 = @splat(0),
    dir_len: usize = 0,
    dir_fd: c.fd_t,

    /// Opens the folder at `path`, which must exist.
    pub fn init(path: []const u8) Error!PosixStorageIo {
        if (path.len == 0 or path.len >= path_max - name_max - 2) return error.Failed;
        var self: PosixStorageIo = .{ .dir_fd = -1 };
        @memcpy(self.dir[0..path.len], path);
        self.dir_len = path.len;
        const flags: c.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true };
        const fd = c.open(&self.dir, flags, @as(c.mode_t, 0));
        if (fd < 0) return errorOf(c.errno(fd));
        self.dir_fd = fd;
        return self;
    }

    pub fn deinit(self: *PosixStorageIo) void {
        _ = c.close(self.dir_fd);
    }

    pub fn storage(self: *PosixStorageIo) StorageIo {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: StorageIo.VTable = .{
        .create = create,
        .open = open,
        .close = close,
        .pwrite = pwrite,
        .pread = pread,
        .size = size,
        .fullsync = fullsync,
        .reserve = reserve,
        .punch = punch,
        .sync_dir = syncDir,
        .rename = rename,
        .unlink = unlink,
        .clone = clone,
        .exists = exists,
        .list = list,
    };

    fn of(p: *anyopaque) *PosixStorageIo {
        return @ptrCast(@alignCast(p));
    }

    /// The name, ended by a zero byte, refused when it could leave the folder.
    fn nameZ(buf: *[name_max + 1]u8, name: []const u8) Error![*:0]const u8 {
        if (name.len == 0 or name.len > name_max) return error.Failed;
        if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.indexOfScalar(u8, name, 0) != null) return error.Failed;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.Failed;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        return buf[0..name.len :0];
    }

    fn fdOf(h: Handle) c.fd_t {
        return @intCast(h.id);
    }

    fn create(p: *anyopaque, name: []const u8, exclusive: bool) Error!Handle {
        const self = of(p);
        var buf: [name_max + 1]u8 = undefined;
        const z = try nameZ(&buf, name);
        const flags: c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = exclusive, .CLOEXEC = true, .NOFOLLOW = true };
        while (true) {
            const fd = c.openat(self.dir_fd, z, flags, @as(c.mode_t, 0o600));
            if (fd >= 0) return .{ .id = @intCast(fd) };
            switch (c.errno(fd)) {
                .INTR => continue,
                else => |e| return errorOf(e),
            }
        }
    }

    fn open(p: *anyopaque, name: []const u8) Error!Handle {
        const self = of(p);
        var buf: [name_max + 1]u8 = undefined;
        const z = try nameZ(&buf, name);
        const flags: c.O = .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NOFOLLOW = true };
        while (true) {
            const fd = c.openat(self.dir_fd, z, flags, @as(c.mode_t, 0));
            if (fd >= 0) return .{ .id = @intCast(fd) };
            switch (c.errno(fd)) {
                .INTR => continue,
                else => |e| return errorOf(e),
            }
        }
    }

    fn close(_: *anyopaque, h: Handle) void {
        _ = c.close(fdOf(h));
    }

    fn pwrite(_: *anyopaque, h: Handle, bytes: []const u8, off: u64) Error!void {
        var done: usize = 0;
        while (done < bytes.len) {
            const at = std.math.cast(c.off_t, off + done) orelse return error.Failed;
            const rc = c.pwrite(fdOf(h), bytes[done..].ptr, bytes.len - done, at);
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                else => |e| return errorOf(e),
            };
            if (rc == 0) return error.Failed;
            done += @intCast(rc);
        }
    }

    fn pread(_: *anyopaque, h: Handle, buf: []u8, off: u64) Error!usize {
        var done: usize = 0;
        while (done < buf.len) {
            const at = std.math.cast(c.off_t, off + done) orelse return error.Failed;
            const rc = c.pread(fdOf(h), buf[done..].ptr, buf.len - done, at);
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                else => |e| return errorOf(e),
            };
            if (rc == 0) break;
            done += @intCast(rc);
        }
        return done;
    }

    fn size(_: *anyopaque, h: Handle) Error!u64 {
        const end = c.lseek(fdOf(h), 0, c.SEEK.END);
        if (end < 0) return error.Failed;
        return @intCast(end);
    }

    fn fullsync(_: *anyopaque, h: Handle) Error!void {
        while (true) {
            const rc = if (is_darwin) c.fcntl(fdOf(h), c.F.FULLFSYNC) else c.fsync(fdOf(h));
            if (rc != -1) return;
            switch (c.errno(rc)) {
                .INTR => continue,
                else => |e| return errorOf(e),
            }
        }
    }

    const Fstore = extern struct { flags: u32, posmode: c_int, offset: c.off_t, length: c.off_t, bytesalloc: c.off_t };
    const Punchhole = extern struct { flags: u32, reserved: u32, offset: c.off_t, length: c.off_t };
    const linux_keep_size = 0x01;
    const linux_punch_hole = 0x02;

    fn reserve(_: *anyopaque, h: Handle, len: u64) Error!void {
        const n = std.math.cast(c.off_t, len) orelse return error.Failed;
        if (is_darwin) {
            // F_ALLOCATEALL from the end of the file (F_PEOFPOSMODE).
            var st: Fstore = .{ .flags = 4, .posmode = 3, .offset = 0, .length = n, .bytesalloc = 0 };
            return again(c.fcntl, .{ fdOf(h), c.F.PREALLOCATE, &st });
        }
        const end = c.lseek(fdOf(h), 0, c.SEEK.END);
        if (end < 0) return error.Failed;
        return again(fallocate, .{ fdOf(h), linux_keep_size, end, n });
    }

    fn punch(_: *anyopaque, h: Handle, off: u64, len: u64) Error!void {
        if (off % 4096 != 0 or len % 4096 != 0) return error.Failed;
        if (len == 0) return;
        const at = std.math.cast(c.off_t, off) orelse return error.Failed;
        const n = std.math.cast(c.off_t, len) orelse return error.Failed;
        if (is_darwin) {
            var ph: Punchhole = .{ .flags = 0, .reserved = 0, .offset = at, .length = n };
            return again(c.fcntl, .{ fdOf(h), c.F.PUNCHHOLE, &ph });
        }
        return again(fallocate, .{ fdOf(h), linux_keep_size | linux_punch_hole, at, n });
    }

    /// The most times a call cut short by a signal is made again.
    const intr_max = 1000;

    /// Calls `f` with `args`, again while a signal cuts it short.
    fn again(comptime f: anytype, args: anytype) Error!void {
        for (0..intr_max) |_| {
            const rc = @call(.auto, f, args);
            if (rc >= 0) return;
            switch (c.errno(rc)) {
                .INTR => continue,
                else => |e| return errorOf(e),
            }
        }
        return error.Failed;
    }

    extern "c" fn fdopendir(fd: c.fd_t) ?*c.DIR;
    extern "c" fn rewinddir(d: *c.DIR) void;
    extern "c" fn fallocate(fd: c.fd_t, mode: c_int, offset: c.off_t, len: c.off_t) c_int;
    extern "c" fn clonefileat(src_dirfd: c.fd_t, src: [*:0]const u8, dst_dirfd: c.fd_t, dst: [*:0]const u8, flags: u32) c_int;

    fn syncDir(p: *anyopaque) Error!void {
        const self = of(p);
        while (true) {
            const rc = if (is_darwin) c.fcntl(self.dir_fd, c.F.FULLFSYNC) else c.fsync(self.dir_fd);
            if (rc != -1) return;
            switch (c.errno(rc)) {
                .INTR => continue,
                else => |e| return errorOf(e),
            }
        }
    }

    fn rename(p: *anyopaque, from: []const u8, to: []const u8) Error!void {
        const self = of(p);
        var a: [name_max + 1]u8 = undefined;
        var b: [name_max + 1]u8 = undefined;
        return again(c.renameat, .{ self.dir_fd, try nameZ(&a, from), self.dir_fd, try nameZ(&b, to) });
    }

    fn unlink(p: *anyopaque, name: []const u8) Error!void {
        const self = of(p);
        var a: [name_max + 1]u8 = undefined;
        return again(c.unlinkat, .{ self.dir_fd, try nameZ(&a, name), @as(u32, 0) });
    }

    fn clone(p: *anyopaque, from: []const u8, to: []const u8) Error!void {
        const self = of(p);
        var a: [name_max + 1]u8 = undefined;
        var b: [name_max + 1]u8 = undefined;
        const za = try nameZ(&a, from);
        const zb = try nameZ(&b, to);
        if (is_darwin) {
            // CLONE_NOFOLLOW.
            return again(clonefileat, .{ self.dir_fd, za, self.dir_fd, zb, @as(u32, 1) });
        }
        // Elsewhere, a copy: the tests' machines only.
        const src = try open(p, from);
        defer close(p, src);
        const dst = try create(p, to, true);
        defer close(p, dst);
        var buf: [65536]u8 = undefined;
        var off: u64 = 0;
        const total = try size(p, src);
        while (off < total) {
            const got = try pread(p, src, &buf, off);
            if (got == 0) return error.Failed;
            try pwrite(p, dst, buf[0..got], off);
            off += got;
        }
    }

    fn exists(p: *anyopaque, name: []const u8) Error!bool {
        const self = of(p);
        var a: [name_max + 1]u8 = undefined;
        // A link is the name itself, never what it points at.
        const rc = c.faccessat(self.dir_fd, try nameZ(&a, name), c.F_OK, c.AT.SYMLINK_NOFOLLOW);
        if (rc == 0) return true;
        return switch (c.errno(rc)) {
            .NOENT => false,
            else => |e| errorOf(e),
        };
    }

    fn list(p: *anyopaque, out: *Names) Error!void {
        const self = of(p);
        // The folder opened at the start, never its path again: a path can be made to lead
        // elsewhere since.
        const fd = c.dup(self.dir_fd);
        if (fd < 0) return error.Failed;
        const d = fdopendir(fd) orelse {
            _ = c.close(fd);
            return error.Failed;
        };
        defer _ = c.closedir(d);
        rewinddir(d);
        // One entry per name of the folder, and at most the names a listing holds and two more.
        for (0..names_max + 3) |_| {
            const e = c.readdir(d) orelse return;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            try out.add(name);
        }
        return error.Failed;
    }

    fn errorOf(e: c.E) Error {
        return switch (e) {
            .NOSPC, .DQUOT => error.NoSpace,
            .NOENT => error.NotFound,
            .EXIST => error.AlreadyExists,
            else => error.Failed,
        };
    }
};

// ---------------------------------------------------------------------------------------------
// The simulated machine.

/// How a crash stops the simulated machine, as `io.sim_sys.Crash` does for the engine.
pub const Crash = enum {
    /// Everything not flushed is lost.
    lose_all,
    /// A first part of the changes not flushed is kept, in order; the last kept write may be cut.
    keep_first,
    /// Every length and entry change is kept but no byte of a write: a file grown reads zeros.
    zero_fill,
    /// Each change not flushed is lost or kept on its own; flushes are the only order.
    out_of_order,
};

pub const Op = enum { create, open, write, read, size, fullsync, reserve, punch, sync_dir, rename, unlink, clone, exists, list };

/// What a fault does to the call it strikes.
pub const Effect = enum {
    /// The call fails with `NoSpace` and changes nothing.
    no_space,
    /// The machine stops before the call, as the crash says.
    crash,
    /// A write puts a first part of its bytes in the page cache, then fails with `NoSpace`. Any
    /// other call fails as `no_space`.
    short_write,
    /// A flush fails with `NoSpace` and drops the file's dirty pages: reads still see them, and
    /// no later flush puts them on the drive. Any other call fails as `no_space`.
    fail_dropping,
};

/// What a call that a fault struck does, beyond failing.
const Special = enum { none, short_write, fail_dropping };

pub const Fault = struct {
    /// The call it strikes, counted from 1 among the calls of `op`, or among every call.
    at: u64,
    op: ?Op = null,
    effect: Effect,
    crash: Crash = .lose_all,
};

pub const SimStorageIo = struct {
    gpa: std.mem.Allocator,
    prng: std.Random.DefaultPrng,
    files: std.ArrayList(File) = .empty,
    /// The folder as reads see it, and as it is on the drive.
    entries: std.ArrayList(Entry) = .empty,
    durable: std.ArrayList(Entry) = .empty,
    /// The changes not flushed, in the order they were made.
    pending: std.ArrayList(Change) = .empty,
    handles: std.ArrayList(?u32) = .empty,
    calls: u64 = 0,
    op_calls: [std.enums.values(Op).len]u64 = @splat(0),
    fault: ?Fault = null,
    /// A second fault, for histories struck twice: a full volume, then a power cut.
    fault2: ?Fault = null,
    crashed: bool = false,
    /// Whether a fault struck.
    struck: bool = false,
    /// Calls not counted and never struck: a check reading the machine.
    quiet: bool = false,

    /// The largest file the machine holds.
    pub const file_max = 64 << 20;

    const File = struct { cur: std.ArrayList(u8) = .empty, dur: std.ArrayList(u8) = .empty };
    const Entry = struct { name: Name, file: u32 };
    const Change = union(enum) {
        /// Bytes written at an offset; the length may grow the file.
        write: struct { file: u32, off: u64, bytes: []u8 },
        /// A name set to a file, or removed when `file` is null; a rename also removes `unset`,
        /// in the same change, as a rename is one change on the drive.
        entry: struct { name: Name, file: ?u32, unset: ?Name = null },
    };

    pub fn init(gpa: std.mem.Allocator, seed: u64) SimStorageIo {
        return .{ .gpa = gpa, .prng = .init(seed) };
    }

    pub fn deinit(self: *SimStorageIo) void {
        for (self.files.items) |*f| {
            f.cur.deinit(self.gpa);
            f.dur.deinit(self.gpa);
        }
        self.files.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.durable.deinit(self.gpa);
        for (self.pending.items) |ch| self.freeChange(ch);
        self.pending.deinit(self.gpa);
        self.handles.deinit(self.gpa);
    }

    pub fn storage(self: *SimStorageIo) StorageIo {
        return .{ .ptr = self, .vtable = &sim_vtable };
    }

    const sim_vtable: StorageIo.VTable = .{
        .create = simCreate,
        .open = simOpen,
        .close = simClose,
        .pwrite = simPwrite,
        .pread = simPread,
        .size = simSize,
        .fullsync = simFullsync,
        .reserve = simReserve,
        .punch = simPunch,
        .sync_dir = simSyncDir,
        .rename = simRename,
        .unlink = simUnlink,
        .clone = simClone,
        .exists = simExists,
        .list = simList,
    };

    fn ofPtr(p: *anyopaque) *SimStorageIo {
        return @ptrCast(@alignCast(p));
    }

    fn freeChange(self: *SimStorageIo, ch: Change) void {
        switch (ch) {
            .write => |w| self.gpa.free(w.bytes),
            .entry => {},
        }
    }

    fn oom() Error {
        return error.Failed;
    }

    /// Counts the call and strikes it when the fault says so.
    fn enter(self: *SimStorageIo, op: Op) Error!Special {
        if (self.crashed) return error.Crashed;
        if (self.quiet) return .none;
        self.calls += 1;
        self.op_calls[@backingInt(op)] += 1;
        const have: usize = @backingInt(op);
        for ([_]?Fault{ self.fault, self.fault2 }) |maybe| {
            const f = maybe orelse continue;
            const n = if (f.op) |o| blk: {
                const want: usize = @backingInt(o);
                if (want != have) continue;
                break :blk self.op_calls[have];
            } else self.calls;
            if (n != f.at) continue;
            self.struck = true;
            switch (f.effect) {
                .no_space => return error.NoSpace,
                .crash => {
                    self.crashAs(f.crash);
                    return error.Crashed;
                },
                .short_write => return switch (op) {
                    .write => .short_write,
                    else => error.NoSpace,
                },
                .fail_dropping => return switch (op) {
                    .fullsync => .fail_dropping,
                    else => error.NoSpace,
                },
            }
        }
        return .none;
    }

    // --- The folder.

    fn find(list_: []const Entry, name: []const u8) ?usize {
        for (list_, 0..) |e, i| {
            if (std.mem.eql(u8, e.name.slice(), name)) return i;
        }
        return null;
    }

    fn setIn(self: *SimStorageIo, list_: *std.ArrayList(Entry), name: Name, file: ?u32) Error!void {
        const at = find(list_.items, name.slice());
        if (file) |f| {
            if (at) |i| {
                list_.items[i].file = f;
            } else {
                list_.append(self.gpa, .{ .name = name, .file = f }) catch return oom();
            }
        } else if (at) |i| {
            _ = list_.swapRemove(i);
        }
    }

    fn setEntry(self: *SimStorageIo, name: Name, file: ?u32) Error!void {
        try self.setIn(&self.entries, name, file);
        self.pending.append(self.gpa, .{ .entry = .{ .name = name, .file = file } }) catch return oom();
    }

    fn applyEntry(self: *SimStorageIo, list_: *std.ArrayList(Entry), e: anytype) Error!void {
        try self.setIn(list_, e.name, e.file);
        if (e.unset) |u| try self.setIn(list_, u, null);
    }

    fn newFile(self: *SimStorageIo) Error!u32 {
        self.files.append(self.gpa, .{}) catch return oom();
        return @intCast(self.files.items.len - 1);
    }

    fn handleFor(self: *SimStorageIo, file: u32) Error!Handle {
        self.handles.append(self.gpa, file) catch return oom();
        return .{ .id = @intCast(self.handles.items.len - 1) };
    }

    fn fileOf(self: *SimStorageIo, h: Handle) Error!u32 {
        if (h.id >= self.handles.items.len) return error.Failed;
        return self.handles.items[h.id] orelse error.Failed;
    }

    fn simCreate(p: *anyopaque, name: []const u8, exclusive: bool) Error!Handle {
        const self = ofPtr(p);
        _ = try self.enter(.create);
        const n = try Name.of(name);
        if (find(self.entries.items, name)) |i| {
            if (exclusive) return error.AlreadyExists;
            return self.handleFor(self.entries.items[i].file);
        }
        const f = try self.newFile();
        try self.setEntry(n, f);
        return self.handleFor(f);
    }

    fn simOpen(p: *anyopaque, name: []const u8) Error!Handle {
        const self = ofPtr(p);
        _ = try self.enter(.open);
        const i = find(self.entries.items, name) orelse return error.NotFound;
        return self.handleFor(self.entries.items[i].file);
    }

    fn simClose(p: *anyopaque, h: Handle) void {
        const self = ofPtr(p);
        if (h.id < self.handles.items.len) self.handles.items[h.id] = null;
    }

    fn writeInto(self: *SimStorageIo, buf: *std.ArrayList(u8), bytes: []const u8, off: u64) Error!void {
        const end = off + bytes.len;
        if (end > file_max) return error.Failed;
        const e: usize = @intCast(end);
        if (buf.items.len < e) {
            const old = buf.items.len;
            buf.resize(self.gpa, e) catch return oom();
            @memset(buf.items[old..e], 0);
        }
        @memcpy(buf.items[@intCast(off)..e], bytes);
    }

    fn simPwrite(p: *anyopaque, h: Handle, bytes: []const u8, off: u64) Error!void {
        const self = ofPtr(p);
        const special = try self.enter(.write);
        const f = try self.fileOf(h);
        const n = switch (special) {
            .short_write => self.prng.random().uintLessThan(usize, bytes.len + 1),
            .none, .fail_dropping => bytes.len,
        };
        try self.writeInto(&self.files.items[f].cur, bytes[0..n], off);
        const copy = self.gpa.dupe(u8, bytes[0..n]) catch return oom();
        self.pending.append(self.gpa, .{ .write = .{ .file = f, .off = off, .bytes = copy } }) catch {
            self.gpa.free(copy);
            return oom();
        };
        switch (special) {
            .short_write => return error.NoSpace,
            .none, .fail_dropping => {},
        }
    }

    fn simPread(p: *anyopaque, h: Handle, buf: []u8, off: u64) Error!usize {
        const self = ofPtr(p);
        _ = try self.enter(.read);
        const f = try self.fileOf(h);
        const data = self.files.items[f].cur.items;
        if (off >= data.len) return 0;
        const n = @min(buf.len, data.len - @as(usize, @intCast(off)));
        @memcpy(buf[0..n], data[@intCast(off)..][0..n]);
        return n;
    }

    fn simSize(p: *anyopaque, h: Handle) Error!u64 {
        const self = ofPtr(p);
        _ = try self.enter(.size);
        return self.files.items[try self.fileOf(h)].cur.items.len;
    }

    fn simFullsync(p: *anyopaque, h: Handle) Error!void {
        const self = ofPtr(p);
        const special = try self.enter(.fullsync);
        const f = try self.fileOf(h);
        const dropping = switch (special) {
            .fail_dropping => true,
            .none, .short_write => false,
        };
        var i: usize = 0;
        while (i < self.pending.items.len) {
            switch (self.pending.items[i]) {
                .write => |w| if (w.file == f) {
                    if (!dropping) try self.writeInto(&self.files.items[f].dur, w.bytes, w.off);
                    self.gpa.free(w.bytes);
                    _ = self.pending.orderedRemove(i);
                    continue;
                },
                .entry => {},
            }
            i += 1;
        }
        if (dropping) return error.NoSpace;
    }

    fn simReserve(p: *anyopaque, h: Handle, len: u64) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.reserve);
        _ = try self.fileOf(h);
        if (len > file_max) return error.NoSpace;
    }

    fn simPunch(p: *anyopaque, h: Handle, off: u64, len: u64) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.punch);
        if (off % 4096 != 0 or len % 4096 != 0) return error.Failed;
        const f = try self.fileOf(h);
        const have: u64 = self.files.items[f].cur.items.len;
        if (off >= have or len == 0) return;
        const n: usize = @intCast(@min(len, have - off));
        const zeros = self.gpa.alloc(u8, n) catch return oom();
        @memset(zeros, 0);
        @memset(self.files.items[f].cur.items[@intCast(off)..][0..n], 0);
        self.pending.append(self.gpa, .{ .write = .{ .file = f, .off = off, .bytes = zeros } }) catch {
            self.gpa.free(zeros);
            return oom();
        };
    }

    fn simSyncDir(p: *anyopaque) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.sync_dir);
        var i: usize = 0;
        while (i < self.pending.items.len) {
            switch (self.pending.items[i]) {
                .entry => |e| {
                    try self.applyEntry(&self.durable, e);
                    _ = self.pending.orderedRemove(i);
                    continue;
                },
                .write => {},
            }
            i += 1;
        }
    }

    fn simRename(p: *anyopaque, from: []const u8, to: []const u8) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.rename);
        const i = find(self.entries.items, from) orelse return error.NotFound;
        const f = self.entries.items[i].file;
        const to_name = try Name.of(to);
        const from_name = try Name.of(from);
        try self.setIn(&self.entries, to_name, f);
        try self.setIn(&self.entries, from_name, null);
        self.pending.append(self.gpa, .{ .entry = .{ .name = to_name, .file = f, .unset = from_name } }) catch return oom();
    }

    fn simUnlink(p: *anyopaque, name: []const u8) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.unlink);
        if (find(self.entries.items, name) == null) return error.NotFound;
        try self.setEntry(try Name.of(name), null);
    }

    fn simClone(p: *anyopaque, from: []const u8, to: []const u8) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.clone);
        const i = find(self.entries.items, from) orelse return error.NotFound;
        if (find(self.entries.items, to) != null) return error.AlreadyExists;
        const src = self.entries.items[i].file;
        const f = try self.newFile();
        const s = &self.files.items[src];
        const dst = &self.files.items[f];
        dst.cur.appendSlice(self.gpa, s.cur.items) catch return oom();
        // On the drive, a clone not flushed holds no more than its source's drive bytes.
        dst.dur.appendSlice(self.gpa, s.dur.items) catch return oom();
        const copy = self.gpa.dupe(u8, s.cur.items) catch return oom();
        self.pending.append(self.gpa, .{ .write = .{ .file = f, .off = 0, .bytes = copy } }) catch {
            self.gpa.free(copy);
            return oom();
        };
        try self.setEntry(try Name.of(to), f);
    }

    fn simExists(p: *anyopaque, name: []const u8) Error!bool {
        const self = ofPtr(p);
        _ = try self.enter(.exists);
        return find(self.entries.items, name) != null;
    }

    fn simList(p: *anyopaque, out: *Names) Error!void {
        const self = ofPtr(p);
        _ = try self.enter(.list);
        for (self.entries.items) |e| try out.add(e.name.slice());
    }

    // --- Crashes and writeback.

    /// What a crash keeps of one change.
    const Keep = union(enum) { lost, whole, cut: usize, zeros };

    fn toDisk(self: *SimStorageIo, ch: Change, keep: Keep) void {
        switch (keep) {
            .lost => {},
            .whole => switch (ch) {
                .write => |w| self.applyDurable(ch, w.bytes.len),
                .entry => self.applyDurable(ch, 0),
            },
            .cut => |n| self.applyDurable(ch, n),
            .zeros => switch (ch) {
                .write => |w| {
                    const d = &self.files.items[w.file].dur;
                    const end: usize = @intCast(w.off + w.bytes.len);
                    if (d.items.len < end) {
                        const old = d.items.len;
                        d.resize(self.gpa, end) catch return;
                        @memset(d.items[old..end], 0);
                    }
                },
                .entry => self.applyDurable(ch, 0),
            },
        }
    }

    fn applyDurable(self: *SimStorageIo, ch: Change, n: usize) void {
        switch (ch) {
            .write => |w| self.writeInto(&self.files.items[w.file].dur, w.bytes[0..n], w.off) catch return,
            .entry => |e| self.applyEntry(&self.durable, e) catch return,
        }
    }

    fn keepWhole(ch: Change) Keep {
        return switch (ch) {
            .write => .whole,
            .entry => .{ .cut = 0 },
        };
    }

    /// The machine stops as `how` says: reads then see the drive, every handle is dead.
    pub fn crashAs(self: *SimStorageIo, how: Crash) void {
        const r = self.prng.random();
        const items = self.pending.items;
        switch (how) {
            .lose_all => {},
            .keep_first => {
                const k = r.uintAtMost(usize, items.len);
                for (items[0..k]) |ch| self.toDisk(ch, keepWhole(ch));
                if (k < items.len) switch (items[k]) {
                    .write => |w| self.toDisk(items[k], .{ .cut = r.uintAtMost(usize, w.bytes.len) }),
                    .entry => {},
                };
            },
            .zero_fill => for (items) |ch| self.toDisk(ch, .zeros),
            .out_of_order => for (items) |ch| {
                const keep: Keep = switch (ch) {
                    .write => |w| switch (r.uintLessThan(u8, 4)) {
                        0 => .lost,
                        1 => .whole,
                        2 => .{ .cut = r.uintAtMost(usize, w.bytes.len) },
                        else => .zeros,
                    },
                    .entry => if (r.boolean()) Keep{ .cut = 0 } else .lost,
                };
                self.toDisk(ch, keep);
            },
        }
        for (self.pending.items) |ch| self.freeChange(ch);
        self.pending.clearRetainingCapacity();
        for (self.files.items) |*f| {
            f.cur.clearRetainingCapacity();
            f.cur.appendSlice(self.gpa, f.dur.items) catch |err| switch (err) {
                error.OutOfMemory => return,
            };
        }
        self.entries.clearRetainingCapacity();
        for (self.handles.items) |*h| h.* = null;
        self.crashed = true;
        self.entries.appendSlice(self.gpa, self.durable.items) catch |err| switch (err) {
            error.OutOfMemory => return,
        };
    }

    /// The machine starts again; the fault is spent.
    pub fn restart(self: *SimStorageIo) void {
        self.crashed = false;
        self.fault = null;
        self.fault2 = null;
    }

    /// The page cache writes one change of a file out on its own (`WbLive` for `disk.raw`,
    /// `WbEnt` for a delta's data or index): the first pending write to `name`, if any, picked
    /// by the seed.
    pub fn writeback(self: *SimStorageIo, name: []const u8) void {
        const i = find(self.entries.items, name) orelse return;
        const f = self.entries.items[i].file;
        var seen: usize = 0;
        for (self.pending.items) |ch| switch (ch) {
            .write => |w| seen += @intFromBool(w.file == f),
            .entry => {},
        };
        if (seen == 0) return;
        var pick = self.prng.random().uintLessThan(usize, seen);
        for (self.pending.items, 0..) |ch, at| switch (ch) {
            .write => |w| if (w.file == f) {
                if (pick == 0) {
                    self.applyDurable(ch, w.bytes.len);
                    self.gpa.free(w.bytes);
                    _ = self.pending.orderedRemove(at);
                    return;
                }
                pick -= 1;
            },
            .entry => {},
        };
    }

    /// A file at `name` with `bytes`, already on the drive, as a disk made long ago. Not counted.
    pub fn writeDurable(self: *SimStorageIo, name: []const u8, bytes: []const u8) Error!void {
        const n = try Name.of(name);
        const f = try self.newFile();
        self.files.items[f].cur.appendSlice(self.gpa, bytes) catch return oom();
        self.files.items[f].dur.appendSlice(self.gpa, bytes) catch return oom();
        try self.setIn(&self.entries, n, f);
        try self.setIn(&self.durable, n, f);
    }

    /// The bytes of `name` as a read sees them, or null. Not counted.
    pub fn contents(self: *const SimStorageIo, name: []const u8) ?[]const u8 {
        const i = find(self.entries.items, name) orelse return null;
        return self.files.items[self.entries.items[i].file].cur.items;
    }

    pub fn pendingCount(self: *const SimStorageIo) usize {
        return self.pending.items.len;
    }
};

test "the simulated machine keeps only what was flushed after a crash" {
    const gpa = std.testing.allocator;
    var sim = SimStorageIo.init(gpa, 7);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("a", true);
    try std.testing.expectError(error.AlreadyExists, s.create("a", true));
    try s.pwrite(h, "hello", 0);
    try s.fullsync(h);
    try s.syncDir();
    try s.pwrite(h, "J", 0);
    sim.crashAs(.lose_all);
    try std.testing.expectError(error.Crashed, s.open("a"));
    sim.restart();
    try std.testing.expectEqualStrings("hello", sim.contents("a").?);
    // A file never named durably is gone.
    const b = try s.create("b", true);
    try s.pwrite(b, "x", 0);
    try s.fullsync(b);
    sim.crashAs(.lose_all);
    sim.restart();
    try std.testing.expect(sim.contents("b") == null);
}

test "a fault strikes the call it names" {
    const gpa = std.testing.allocator;
    var sim = SimStorageIo.init(gpa, 1);
    defer sim.deinit();
    const s = sim.storage();
    sim.fault = .{ .at = 2, .op = .write, .effect = .no_space };
    const h = try s.create("a", true);
    try s.pwrite(h, "1", 0);
    try std.testing.expectError(error.NoSpace, s.pwrite(h, "2", 1));
    try s.pwrite(h, "3", 1);
    try std.testing.expectEqualStrings("13", sim.contents("a").?);
}

test "every crash mode keeps the drive's bytes" {
    const gpa = std.testing.allocator;
    for (std.enums.values(Crash)) |how| {
        var sim = SimStorageIo.init(gpa, 3);
        defer sim.deinit();
        const s = sim.storage();
        const h = try s.create("a", true);
        try s.pwrite(h, "base", 0);
        try s.fullsync(h);
        try s.syncDir();
        try s.pwrite(h, "XXXXXXXX", 0);
        sim.crashAs(how);
        sim.restart();
        const got = sim.contents("a").?;
        try std.testing.expect(got.len >= 4);
    }
}

test "the Mac's calls in a folder" {
    var path_buf: [path_max]u8 = undefined;
    const base = std.mem.sliceTo(c.getenv("TMPDIR") orelse "/tmp", 0);
    const path = try std.fmt.bufPrint(&path_buf, "{s}/silo-storage-io-{d}", .{ std.mem.trimEnd(u8, base, "/"), c.getpid() });
    var z: [path_max:0]u8 = @splat(0);
    @memcpy(z[0..path.len], path);
    _ = c.mkdir(&z, 0o700);
    var posix = try PosixStorageIo.init(path);
    defer {
        var names: Names = .{};
        const s = posix.storage();
        s.list(&names) catch {};
        for (names.slice()) |n| s.unlink(n.slice()) catch {};
        posix.deinit();
        _ = c.rmdir(&z);
    }
    const s = posix.storage();
    const h = try s.create("disk.raw", true);
    try std.testing.expectError(error.AlreadyExists, s.create("disk.raw", true));
    var block: [8192]u8 = @splat(0xAB);
    try s.pwrite(h, &block, 0);
    try s.fullsync(h);
    try s.punch(h, 0, 4096);
    var back: [8192]u8 = undefined;
    try s.preadExact(h, &back, 0);
    try std.testing.expect(back[0] == 0 and back[4096] == 0xAB);
    try s.reserve(h, 4096);
    s.close(h);
    try s.clone("disk.raw", "fork.raw");
    try s.rename("fork.raw", "fork2.raw");
    try s.syncDir();
    try std.testing.expect(try s.exists("fork2.raw"));
    try std.testing.expect(!try s.exists("fork.raw"));
    var names: Names = .{};
    try s.list(&names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try s.unlink("fork2.raw");
    try std.testing.expectError(error.NotFound, s.unlink("fork2.raw"));
}

test "a dropping flush loses the dirty pages for good, and a short write keeps a part" {
    const gpa = std.testing.allocator;
    var sim = SimStorageIo.init(gpa, 5);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("a", true);
    try s.syncDir();
    try s.pwrite(h, "dirty", 0);
    sim.fault = .{ .at = 1, .op = .fullsync, .effect = .fail_dropping };
    try std.testing.expectError(error.NoSpace, s.fullsync(h));
    try std.testing.expectEqualStrings("dirty", sim.contents("a").?);
    try s.fullsync(h);
    sim.crashAs(.lose_all);
    sim.restart();
    try std.testing.expectEqualStrings("", sim.contents("a").?);
    const g = try s.open("a");
    sim.fault = .{ .at = sim.op_calls[@backingInt(Op.write)] + 1, .op = .write, .effect = .short_write };
    try std.testing.expectError(error.NoSpace, s.pwrite(g, "0123456789", 0));
    try std.testing.expect(sim.contents("a").?.len <= 10);
}
