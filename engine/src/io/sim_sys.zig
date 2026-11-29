//! A simulated machine behind `sys.Sys`, for tests (`core-and-its-loop-simulated`): files and
//! directories in memory, two clocks and entropy that move only when the test moves them, and a
//! fault the test places on any call.
//!
//! What survives a crash is modelled as a disk behind a cache, in two tiers:
//! - a file's bytes and size reach the disk when that file is flushed;
//! - a directory's entries (a file or directory made, renamed or removed in it) reach the disk
//!   when that directory is flushed. A flushed file whose entry was never flushed is lost with
//!   its entry.
//!
//! `crash` keeps only what reached the disk. `crashKeeping` also keeps the first changes that
//! were never flushed, in the order they were made, the last of them cut short: a disk that
//! writes in order and stops. After a crash every call fails, as calls of a process that died,
//! until `restart`. Paths are absolute; there are no symbolic links.

const std = @import("std");
const sys = @import("sys.zig");

const Fd = sys.Fd;
const Allocator = std.mem.Allocator;

/// The calls a fault can strike. `close`, `geteuid` and `randomBytes` cannot fail and are not
/// counted.
pub const Op = enum {
    open,
    open_dir,
    write,
    pwrite,
    read,
    pread,
    flush,
    flush_dir,
    truncate,
    unlink,
    rename,
    rename_or_swap,
    mkdir,
    stat,
    fstat,
    list_dir,
    lock,
    realpath,
    wall_clock,
    awake_clock,
};

/// What a fault does to the call it strikes.
pub const Effect = enum {
    /// The call fails and changes nothing; the calls after it go on.
    fail,
    /// The machine stops before the call: what was not flushed is lost.
    crash,
    /// The call is made, then the machine stops: what was not flushed is lost.
    crash_after,
    /// A write is cut short at a point the seed picks, then the machine stops with every change
    /// not flushed kept, the cut write last. On any other call, the machine stops before it
    /// with every change kept.
    torn,
    /// The machine stops before the call, keeping of what was not flushed a first part the seed
    /// picks, as `crashTorn`.
    crash_partial,
};

pub const Fault = struct {
    /// The call it strikes, counted from 1: among every counted call, or among the calls of
    /// `op` alone.
    at: u64,
    op: ?Op = null,
    effect: Effect,
    /// For `torn`, the bytes of the write that reach the cache; picked by the seed when null.
    cut: ?u64 = null,
};

const root_node: u32 = 0;

const Kind = enum { file, directory };

const Node = struct {
    kind: Kind,
    /// What a read sees.
    data: std.ArrayList(u8) = .empty,
    /// What a crash leaves.
    disk: std.ArrayList(u8) = .empty,
    /// A directory's entries as reads see them, and as a crash leaves them. Each map owns its
    /// keys.
    entries: std.StringArrayHashMapUnmanaged(u32) = .empty,
    disk_entries: std.StringArrayHashMapUnmanaged(u32) = .empty,
    mode: u32,
    uid: sys.Uid,
    mtime_ns: i128,
    locked_by: ?Fd = null,

    fn deinit(n: *Node, gpa: Allocator) void {
        n.data.deinit(gpa);
        n.disk.deinit(gpa);
        freeEntries(gpa, &n.entries);
        freeEntries(gpa, &n.disk_entries);
    }
};

fn freeEntries(gpa: Allocator, map: *std.StringArrayHashMapUnmanaged(u32)) void {
    for (map.keys()) |k| gpa.free(k);
    map.deinit(gpa);
}

/// One entry of one directory set to a node, or removed.
const EntryChange = struct { dir: u32, name: []const u8, node: ?u32 };

/// A change made but not flushed, in the order it was made.
const Pending = union(enum) {
    write: struct { node: u32, offset: u64, bytes: []u8 },
    truncate: struct { node: u32, len: u64 },
    /// The entries a call changed in one step: one, or the two of a rename.
    entries: struct { first: ?EntryChange, second: ?EntryChange },

    fn deinit(p: *Pending, gpa: Allocator) void {
        switch (p.*) {
            .write => |w| gpa.free(w.bytes),
            .truncate => {},
            .entries => |e| {
                if (e.first) |c| gpa.free(c.name);
                if (e.second) |c| gpa.free(c.name);
            },
        }
    }
};

const OpenFile = struct {
    node: u32,
    read: bool,
    write: bool,
    append: bool,
    offset: u64 = 0,
    /// Opened before a crash: the process that held it is gone, and only `close` takes it.
    dead: bool = false,
};

pub const SimSys = struct {
    gpa: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    fds: std.AutoArrayHashMapUnmanaged(Fd, OpenFile) = .empty,
    next_fd: Fd = 3,
    /// Calls counted so far, all of them and by kind.
    calls: u64 = 0,
    op_calls: std.EnumArray(Op, u64) = .initFill(0),
    fault: ?Fault = null,
    /// Whether the fault was reached.
    struck: bool = false,
    /// The cut of the torn write the fault struck.
    torn_cut: ?u64 = null,
    crashed: bool = false,
    /// Closes of a descriptor that was never open, or was closed already.
    bad_closes: u64 = 0,
    wall_ns: i64,
    awake_ns: u64 = 1_000_000_000,
    uid: sys.Uid = 501,
    prng: std.Random.DefaultPrng,

    pub const Options = struct {
        seed: u64 = 1,
        wall_ns: i64 = 1_764_288_000_000_000_000,
    };

    /// A machine with only its root directory, already on disk.
    pub fn init(gpa: Allocator, opts: Options) SimSys {
        var s: SimSys = .{ .gpa = gpa, .wall_ns = opts.wall_ns, .prng = .init(opts.seed) };
        s.nodes.append(gpa, .{ .kind = .directory, .mode = 0o755, .uid = s.uid, .mtime_ns = s.wall_ns }) catch oom();
        return s;
    }

    pub fn deinit(self: *SimSys) void {
        for (self.nodes.items) |*n| n.deinit(self.gpa);
        self.nodes.deinit(self.gpa);
        for (self.pending.items) |*p| p.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.fds.deinit(self.gpa);
    }

    /// The machine, as the engine's code takes it.
    pub fn ops(self: *SimSys) sys.Sys {
        return .{ .ctx = self, .vtable = &vtable };
    }

    // -----------------------------------------------------------------------------------------
    // What a test does to the machine
    // -----------------------------------------------------------------------------------------

    /// The machine stops: every change not flushed is lost, every descriptor is gone and every
    /// lock released. Calls fail until `restart`.
    pub fn crash(self: *SimSys) void {
        self.crashKeeping(0, 0);
    }

    /// The machine stops as in `crash`, but keeps the first `changes` not flushed, and `bytes`
    /// of the one after them when it is a write.
    pub fn crashKeeping(self: *SimSys, changes: usize, bytes: u64) void {
        const keep = @min(changes, self.pending.items.len);
        for (self.pending.items[0..keep]) |*p| self.toDisk(p, null);
        if (keep < self.pending.items.len and bytes > 0) self.toDisk(&self.pending.items[keep], bytes);
        for (self.pending.items) |*p| p.deinit(self.gpa);
        self.pending.clearRetainingCapacity();
        for (self.nodes.items) |*n| {
            n.data.clearRetainingCapacity();
            n.data.appendSlice(self.gpa, n.disk.items) catch oom();
            copyEntries(self.gpa, &n.entries, &n.disk_entries);
            n.locked_by = null;
        }
        for (self.fds.values()) |*f| f.dead = true;
        self.crashed = true;
    }

    /// The machine stops with a part of what was not flushed kept, the part picked by the seed.
    pub fn crashTorn(self: *SimSys) void {
        const r = self.prng.random();
        const kept = r.uintAtMost(usize, self.pending.items.len);
        const bytes: u64 = if (kept < self.pending.items.len) switch (self.pending.items[kept]) {
            .write => |w| r.uintLessThan(u64, w.bytes.len + 1),
            .truncate, .entries => 0,
        } else 0;
        self.crashKeeping(kept, bytes);
    }

    /// The machine starts again after a crash. Descriptors of before stay dead.
    pub fn restart(self: *SimSys) void {
        self.crashed = false;
    }

    /// Changes made and not flushed.
    pub fn pendingCount(self: *const SimSys) usize {
        return self.pending.items.len;
    }

    /// Descriptors this run opened and has not closed.
    pub fn openFds(self: *const SimSys) usize {
        var n: usize = 0;
        for (self.fds.values()) |f| n += @intFromBool(!f.dead);
        return n;
    }

    /// Descriptors opened before a crash and not closed since.
    pub fn deadFds(self: *const SimSys) usize {
        return self.fds.count() - self.openFds();
    }

    /// Fails unless every descriptor was closed once.
    pub fn expectNoLeaks(self: *const SimSys) error{ FdLeaked, BadClose }!void {
        if (self.fds.count() != 0) return error.FdLeaked;
        if (self.bad_closes != 0) return error.BadClose;
    }

    pub fn advance(self: *SimSys, ns: u64) void {
        self.awake_ns += ns;
        self.wall_ns += @intCast(ns);
    }

    /// Sets the wall clock, forward or back, as a clock the user or the network changed.
    pub fn setWall(self: *SimSys, ns: i64) void {
        self.wall_ns = ns;
    }

    /// Makes the directories of `path`, already on disk, as a machine where they were made long
    /// ago. Not counted, and never struck by a fault.
    pub fn mkdirDurable(self: *SimSys, path: []const u8) void {
        var at = root_node;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |name| {
            if (self.nodes.items[at].entries.get(name)) |n| {
                at = n;
                continue;
            }
            const n = self.newNode(.directory, 0o700);
            self.setEntry(&self.nodes.items[at].entries, name, n);
            self.setEntry(&self.nodes.items[at].disk_entries, name, n);
            at = n;
        }
    }

    /// A file with `bytes`, already on disk. Not counted.
    pub fn writeDurable(self: *SimSys, path: []const u8, bytes: []const u8) void {
        const parent = std.fs.path.dirnamePosix(path) orelse "/";
        self.mkdirDurable(parent);
        const dir = self.resolve(parent).?;
        const name = std.fs.path.basenamePosix(path);
        const n = self.nodes.items[dir].entries.get(name) orelse blk: {
            const new = self.newNode(.file, 0o600);
            self.setEntry(&self.nodes.items[dir].entries, name, new);
            self.setEntry(&self.nodes.items[dir].disk_entries, name, new);
            break :blk new;
        };
        const node = &self.nodes.items[n];
        node.data.clearRetainingCapacity();
        node.data.appendSlice(self.gpa, bytes) catch oom();
        node.disk.clearRetainingCapacity();
        node.disk.appendSlice(self.gpa, bytes) catch oom();
    }

    /// The bytes of a file as a read would see them, or null when it is not there. Not counted.
    pub fn contents(self: *const SimSys, path: []const u8) ?[]const u8 {
        const n = self.resolve(path) orelse return null;
        return self.nodes.items[n].data.items;
    }

    pub fn exists(self: *const SimSys, path: []const u8) bool {
        return self.resolve(path) != null;
    }

    /// Changes the mode of a file or directory, as `chmod` would. Not counted.
    pub fn chmod(self: *SimSys, path: []const u8, mode: u32) void {
        const n = self.resolve(path).?;
        self.nodes.items[n].mode = mode & 0o7777;
    }

    /// Changes the owner of a file or directory, as `chown` by another user would. Not counted.
    pub fn chown(self: *SimSys, path: []const u8, uid: sys.Uid) void {
        const n = self.resolve(path).?;
        self.nodes.items[n].uid = uid;
    }

    /// Removes a file or a directory and everything under it, on disk too, as a user who
    /// deleted it would. Not counted.
    pub fn removeDurable(self: *SimSys, path: []const u8) void {
        const parent = std.fs.path.dirnamePosix(path) orelse "/";
        const dir = self.resolve(parent).?;
        const name = std.fs.path.basenamePosix(path);
        removeEntry(self.gpa, &self.nodes.items[dir].entries, name);
        removeEntry(self.gpa, &self.nodes.items[dir].disk_entries, name);
    }

    // -----------------------------------------------------------------------------------------
    // Inside the machine
    // -----------------------------------------------------------------------------------------

    const Plan = enum { go, refuse, crash_after, torn };

    /// Counts a call and applies the fault that strikes it.
    fn enter(self: *SimSys, op: Op) Plan {
        if (self.crashed) return .refuse;
        self.calls += 1;
        self.op_calls.getPtr(op).* += 1;
        const f = self.fault orelse return .go;
        const n = if (f.op) |only| (if (only == op) self.op_calls.get(op) else return .go) else self.calls;
        if (n != f.at) return .go;
        self.fault = null;
        self.struck = true;
        self.torn_cut = f.cut;
        return switch (f.effect) {
            .fail => .refuse,
            .crash => {
                self.crash();
                return .refuse;
            },
            .crash_after => .crash_after,
            .torn => .torn,
            .crash_partial => {
                self.crashTorn();
                return .refuse;
            },
        };
    }

    /// The end of a call struck after it was made, or before it for a call that writes nothing.
    fn after(self: *SimSys, plan: Plan) bool {
        switch (plan) {
            .go, .refuse => return false,
            .crash_after => self.crash(),
            .torn => self.crashKeeping(self.pending.items.len, 0),
        }
        return true;
    }

    fn newNode(self: *SimSys, kind: Kind, mode: u32) u32 {
        const n: u32 = @intCast(self.nodes.items.len);
        self.nodes.append(self.gpa, .{ .kind = kind, .mode = mode, .uid = self.uid, .mtime_ns = self.wall_ns }) catch oom();
        return n;
    }

    fn setEntry(self: *SimSys, map: *std.StringArrayHashMapUnmanaged(u32), name: []const u8, node: u32) void {
        const gop = map.getOrPut(self.gpa, name) catch oom();
        if (!gop.found_existing) gop.key_ptr.* = self.gpa.dupe(u8, name) catch oom();
        gop.value_ptr.* = node;
    }

    /// Changes an entry as reads see it, and keeps the change for the disk.
    fn changeEntries(self: *SimSys, first: EntryChange, second: ?EntryChange) void {
        for ([_]?EntryChange{ first, second }) |maybe| {
            const ch = maybe orelse continue;
            const map = &self.nodes.items[ch.dir].entries;
            if (ch.node) |n| self.setEntry(map, ch.name, n) else removeEntry(self.gpa, map, ch.name);
        }
        const own = struct {
            fn of(gpa: Allocator, ch: EntryChange) EntryChange {
                return .{ .dir = ch.dir, .name = gpa.dupe(u8, ch.name) catch oom(), .node = ch.node };
            }
        }.of;
        self.pending.append(self.gpa, .{ .entries = .{
            .first = own(self.gpa, first),
            .second = if (second) |s| own(self.gpa, s) else null,
        } }) catch oom();
    }

    /// Applies one change kept from the cache to the disk: whole, or `cut` bytes of a write.
    fn toDisk(self: *SimSys, p: *const Pending, cut: ?u64) void {
        switch (p.*) {
            .write => |w| {
                const len = if (cut) |c| @min(c, w.bytes.len) else w.bytes.len;
                writeAt(self.gpa, &self.nodes.items[w.node].disk, w.offset, w.bytes[0..@intCast(len)]);
            },
            .truncate => |t| resize(self.gpa, &self.nodes.items[t.node].disk, t.len),
            .entries => |e| for ([_]?EntryChange{ e.first, e.second }) |maybe| {
                const ch = maybe orelse continue;
                const map = &self.nodes.items[ch.dir].disk_entries;
                if (ch.node) |n| self.setEntry(map, ch.name, n) else removeEntry(self.gpa, map, ch.name);
            },
        }
    }

    /// The node at `path` as reads see it, or null.
    fn resolve(self: *const SimSys, path: []const u8) ?u32 {
        std.debug.assert(path.len > 0 and path[0] == '/');
        var stack: [64]u32 = undefined;
        var depth: usize = 1;
        stack[0] = root_node;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |name| {
            if (std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                if (depth > 1) depth -= 1;
                continue;
            }
            const at = &self.nodes.items[stack[depth - 1]];
            if (at.kind != .directory) return null;
            const next = at.entries.get(name) orelse return null;
            if (depth == stack.len) return null;
            stack[depth] = next;
            depth += 1;
        }
        return stack[depth - 1];
    }

    const Parent = struct { dir: u32, name: []const u8 };

    /// The directory that holds `path`, which must be there, and the name in it.
    fn parentOf(self: *const SimSys, path: []const u8) error{ NotFound, NotDir }!Parent {
        const name = std.fs.path.basenamePosix(path);
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.NotDir;
        const dir = self.resolve(std.fs.path.dirnamePosix(path) orelse "/") orelse return error.NotFound;
        if (self.nodes.items[dir].kind != .directory) return error.NotDir;
        return .{ .dir = dir, .name = name };
    }

    /// Whether this user may read, or write, a node: the owner's bits for its owner, the
    /// others' bits for anyone else.
    fn allows(self: *const SimSys, n: u32, write: bool) bool {
        const node = &self.nodes.items[n];
        const bits: u32 = if (node.uid == self.uid) 0o600 else 0o006;
        const want: u32 = if (write) 0o222 else 0o444;
        return node.mode & bits & want != 0;
    }

    fn file(self: *SimSys, fd: Fd) ?*OpenFile {
        const f = self.fds.getPtr(fd) orelse return null;
        if (f.dead) return null;
        return f;
    }

    fn doOpen(self: *SimSys, path: []const u8, mode: sys.OpenMode, dir_only: bool) sys.OpenError!Fd {
        const parent = self.parentOf(path) catch |err| switch (err) {
            error.NotFound => return error.NotFound,
            error.NotDir => return error.OpenFailed,
        };
        const access: struct { read: bool, write: bool, create: bool, exclusive: bool, trunc: bool, append: bool } = switch (mode) {
            .read => .{ .read = true, .write = false, .create = false, .exclusive = false, .trunc = false, .append = false },
            .write_create => .{ .read = false, .write = true, .create = true, .exclusive = false, .trunc = true, .append = false },
            .write_existing => .{ .read = false, .write = true, .create = false, .exclusive = false, .trunc = false, .append = false },
            .read_write_create => .{ .read = true, .write = true, .create = true, .exclusive = false, .trunc = false, .append = false },
            .read_write_new => .{ .read = true, .write = true, .create = true, .exclusive = false, .trunc = true, .append = false },
            .create_exclusive => .{ .read = true, .write = true, .create = true, .exclusive = true, .trunc = false, .append = false },
            .append_create => .{ .read = true, .write = true, .create = true, .exclusive = false, .trunc = false, .append = true },
        };
        const found = self.nodes.items[parent.dir].entries.get(parent.name);
        const n = if (found) |n| blk: {
            if (access.exclusive) return error.AlreadyExists;
            const node = &self.nodes.items[n];
            if (dir_only and node.kind != .directory) return error.AccessDenied;
            if (node.kind == .directory and access.write) return error.OpenFailed;
            if (access.read and !self.allows(n, false)) return error.AccessDenied;
            if (access.write and !self.allows(n, true)) return error.AccessDenied;
            if (access.trunc and node.data.items.len > 0) {
                node.data.clearRetainingCapacity();
                node.mtime_ns = self.wall_ns;
                self.pending.append(self.gpa, .{ .truncate = .{ .node = n, .len = 0 } }) catch oom();
            }
            break :blk n;
        } else blk: {
            if (!access.create or dir_only) return error.NotFound;
            if (!self.allows(parent.dir, true)) return error.AccessDenied;
            const n = self.newNode(.file, 0o600);
            self.changeEntries(.{ .dir = parent.dir, .name = parent.name, .node = n }, null);
            break :blk n;
        };
        const fd = self.next_fd;
        self.next_fd += 1;
        self.fds.put(self.gpa, fd, .{ .node = n, .read = access.read, .write = access.write, .append = access.append }) catch oom();
        return fd;
    }

    fn doWrite(self: *SimSys, fd: Fd, bytes: []const u8, at: ?u64) sys.WriteError!void {
        const f = self.file(fd) orelse return error.WriteFailed;
        if (!f.write) return error.WriteFailed;
        const node = &self.nodes.items[f.node];
        const offset = if (at) |o| o else if (f.append) node.data.items.len else f.offset;
        writeAt(self.gpa, &node.data, offset, bytes);
        node.mtime_ns = self.wall_ns;
        if (at == null) f.offset = offset + bytes.len;
        self.pending.append(self.gpa, .{ .write = .{ .node = f.node, .offset = offset, .bytes = self.gpa.dupe(u8, bytes) catch oom() } }) catch oom();
    }

    /// A write struck by a torn fault: a part of it reaches the cache, then the machine stops
    /// with everything not flushed kept.
    fn tornWrite(self: *SimSys, fd: Fd, bytes: []const u8, at: ?u64) sys.WriteError {
        if (bytes.len > 0) {
            const cut: usize = if (self.torn_cut) |c| @intCast(@min(c, bytes.len - 1)) else self.prng.random().uintLessThan(usize, bytes.len);
            self.doWrite(fd, bytes[0..cut], at) catch |err| switch (err) {
                // A write the descriptor refuses changes nothing; the machine stops all the same.
                error.WriteFailed => {},
            };
        }
        self.crashKeeping(self.pending.items.len, 0);
        return error.WriteFailed;
    }

    fn doRead(self: *SimSys, fd: Fd, buf: []u8, at: ?u64) sys.ReadError!usize {
        const f = self.file(fd) orelse return error.ReadFailed;
        if (!f.read) return error.ReadFailed;
        const node = &self.nodes.items[f.node];
        if (node.kind == .directory) return error.ReadFailed;
        const offset = at orelse f.offset;
        const len = node.data.items.len;
        const from: usize = @intCast(@min(offset, len));
        const n = @min(buf.len, len - from);
        @memcpy(buf[0..n], node.data.items[from..][0..n]);
        if (at == null) f.offset = from + n;
        return n;
    }

    fn info(self: *const SimSys, n: u32) sys.Info {
        const node = &self.nodes.items[n];
        return .{
            .dev = 1,
            .ino = n,
            .uid = node.uid,
            .mode = node.mode,
            .size = node.data.items.len,
            .kind = switch (node.kind) {
                .file => .file,
                .directory => .directory,
            },
            .mtime_ns = node.mtime_ns,
        };
    }

    fn doMkdir(self: *SimSys, path: []const u8, exclusive: bool) sys.WriteError!void {
        const parent = self.parentOf(path) catch return error.WriteFailed;
        if (self.nodes.items[parent.dir].entries.get(parent.name) != null) {
            if (exclusive) return error.WriteFailed;
            return;
        }
        if (!self.allows(parent.dir, true)) return error.WriteFailed;
        const n = self.newNode(.directory, 0o700);
        self.changeEntries(.{ .dir = parent.dir, .name = parent.name, .node = n }, null);
    }

    fn doRename(self: *SimSys, from: []const u8, to: []const u8, swap: bool) sys.WriteError!sys.Placed {
        const src = self.parentOf(from) catch return error.WriteFailed;
        const dst = self.parentOf(to) catch return error.WriteFailed;
        const moved = self.nodes.items[src.dir].entries.get(src.name) orelse return error.WriteFailed;
        const over = self.nodes.items[dst.dir].entries.get(dst.name);
        if (over) |o| {
            if (o == moved) return .renamed;
            const a = self.nodes.items[moved].kind;
            const b = self.nodes.items[o].kind;
            if (!swap) {
                if (a != b) return error.WriteFailed;
                if (b == .directory and self.nodes.items[o].entries.count() != 0) return error.WriteFailed;
            }
        }
        if (swap) if (over) |o| {
            self.changeEntries(
                .{ .dir = dst.dir, .name = dst.name, .node = moved },
                .{ .dir = src.dir, .name = src.name, .node = o },
            );
            return .swapped;
        };
        // The new name first, then the old one gone: one step, as the disk sees it.
        self.changeEntries(
            .{ .dir = dst.dir, .name = dst.name, .node = moved },
            .{ .dir = src.dir, .name = src.name, .node = null },
        );
        return .renamed;
    }

    fn doRealpath(self: *const SimSys, path: []const u8, buf: *[sys.path_max]u8) sys.OpenError![]const u8 {
        _ = self.resolve(path) orelse return error.NotFound;
        var parts: [64][]const u8 = undefined;
        var depth: usize = 0;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |name| {
            if (std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                depth -|= 1;
                continue;
            }
            if (depth == parts.len) return error.NameTooLong;
            parts[depth] = name;
            depth += 1;
        }
        var w: std.Io.Writer = .fixed(buf);
        if (depth == 0) w.writeAll("/") catch return error.NameTooLong;
        for (parts[0..depth]) |p| w.print("/{s}", .{p}) catch return error.NameTooLong;
        return w.buffered();
    }

    // -----------------------------------------------------------------------------------------
    // The table
    // -----------------------------------------------------------------------------------------

    fn of(ctx: *anyopaque) *SimSys {
        return @ptrCast(@alignCast(ctx));
    }

    const vtable: sys.Sys.VTable = .{
        .open = open,
        .openDir = openDir,
        .close = close,
        .writeAll = writeAll,
        .pwriteAll = pwriteAll,
        .readFull = readFull,
        .preadFull = preadFull,
        .flush = flush,
        .flushDir = flushDir,
        .truncate = truncate,
        .unlink = unlink,
        .rename = rename,
        .renameOrSwap = renameOrSwap,
        .mkdirPrivate = mkdirPrivate,
        .mkdirExclusive = mkdirExclusive,
        .stat = stat,
        .fstat = fstat,
        .listDir = listDir,
        .lockExclusive = lockExclusive,
        .realpath = realpath,
        .geteuid = geteuid,
        .wallNs = wallNs,
        .awakeNs = awakeNs,
        .randomBytes = randomBytes,
    };

    fn open(ctx: *anyopaque, path: [:0]const u8, mode: sys.OpenMode) sys.OpenError!Fd {
        const self = of(ctx);
        const plan = self.enter(.open);
        if (plan == .refuse) return error.OpenFailed;
        const result = self.doOpen(path, mode, false);
        return self.handedOut(plan, result);
    }

    /// A descriptor made by a call after which the machine stopped never reached the process.
    fn handedOut(self: *SimSys, plan: Plan, result: sys.OpenError!Fd) sys.OpenError!Fd {
        if (!self.after(plan)) return result;
        if (result) |fd| {
            _ = self.fds.swapRemove(fd);
        } else |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => {},
        }
        return error.OpenFailed;
    }

    fn openDir(ctx: *anyopaque, path: [:0]const u8) sys.OpenError!Fd {
        const self = of(ctx);
        const plan = self.enter(.open_dir);
        if (plan == .refuse) return error.OpenFailed;
        const result = self.doOpen(path, .read, true);
        return self.handedOut(plan, result);
    }

    fn close(ctx: *anyopaque, fd: Fd) void {
        const self = of(ctx);
        const f = self.fds.get(fd) orelse {
            self.bad_closes += 1;
            return;
        };
        const node = &self.nodes.items[f.node];
        if (node.locked_by == fd) node.locked_by = null;
        _ = self.fds.swapRemove(fd);
    }

    fn writeAll(ctx: *anyopaque, fd: Fd, bytes: []const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.write);
        switch (plan) {
            .refuse => return error.WriteFailed,
            .torn => return self.tornWrite(fd, bytes, null),
            .go, .crash_after => {},
        }
        const result = self.doWrite(fd, bytes, null);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn pwriteAll(ctx: *anyopaque, fd: Fd, bytes: []const u8, offset: u64) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.pwrite);
        switch (plan) {
            .refuse => return error.WriteFailed,
            .torn => return self.tornWrite(fd, bytes, offset),
            .go, .crash_after => {},
        }
        const result = self.doWrite(fd, bytes, offset);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn readFull(ctx: *anyopaque, fd: Fd, buf: []u8) sys.ReadError!usize {
        const self = of(ctx);
        const plan = self.enter(.read);
        if (plan == .refuse) return error.ReadFailed;
        const result = self.doRead(fd, buf, null);
        if (self.after(plan)) return error.ReadFailed;
        return result;
    }

    fn preadFull(ctx: *anyopaque, fd: Fd, buf: []u8, offset: u64) sys.ReadError!usize {
        const self = of(ctx);
        const plan = self.enter(.pread);
        if (plan == .refuse) return error.ReadFailed;
        const result = self.doRead(fd, buf, offset);
        if (self.after(plan)) return error.ReadFailed;
        return result;
    }

    fn flush(ctx: *anyopaque, fd: Fd) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.flush);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const f = self.file(fd) orelse return error.WriteFailed;
        const node = &self.nodes.items[f.node];
        node.disk.clearRetainingCapacity();
        node.disk.appendSlice(self.gpa, node.data.items) catch oom();
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const mine = switch (self.pending.items[i]) {
                .write => |w| w.node == f.node,
                .truncate => |t| t.node == f.node,
                .entries => false,
            };
            if (mine) {
                var p = self.pending.orderedRemove(i);
                p.deinit(self.gpa);
            } else i += 1;
        }
        if (self.after(plan)) return error.WriteFailed;
    }

    fn flushDir(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.flush_dir);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const dir = self.resolve(path) orelse return error.WriteFailed;
        const node = &self.nodes.items[dir];
        if (node.kind != .directory) return error.WriteFailed;
        copyEntries(self.gpa, &node.disk_entries, &node.entries);
        var i: usize = 0;
        while (i < self.pending.items.len) {
            switch (self.pending.items[i]) {
                .write, .truncate => {},
                .entries => |*e| {
                    inline for (.{ "first", "second" }) |side| {
                        if (@field(e, side)) |ch| if (ch.dir == dir) {
                            self.gpa.free(ch.name);
                            @field(e, side) = null;
                        };
                    }
                    if (e.first == null and e.second == null) {
                        _ = self.pending.orderedRemove(i);
                        continue;
                    }
                },
            }
            i += 1;
        }
        if (self.after(plan)) return error.WriteFailed;
    }

    fn truncate(ctx: *anyopaque, fd: Fd, len: u64) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.truncate);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const f = self.file(fd) orelse return error.WriteFailed;
        if (!f.write) return error.WriteFailed;
        resize(self.gpa, &self.nodes.items[f.node].data, len);
        self.pending.append(self.gpa, .{ .truncate = .{ .node = f.node, .len = len } }) catch oom();
        if (self.after(plan)) return error.WriteFailed;
    }

    fn unlink(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.unlink);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result: sys.WriteError!void = blk: {
            const parent = self.parentOf(path) catch |err| switch (err) {
                error.NotFound => break :blk {},
                error.NotDir => break :blk error.WriteFailed,
            };
            const n = self.nodes.items[parent.dir].entries.get(parent.name) orelse break :blk {};
            if (self.nodes.items[n].kind == .directory) break :blk error.WriteFailed;
            self.changeEntries(.{ .dir = parent.dir, .name = parent.name, .node = null }, null);
        };
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn rename(ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.rename);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result = self.doRename(from, to, false);
        if (self.after(plan)) return error.WriteFailed;
        _ = try result;
    }

    fn renameOrSwap(ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) sys.WriteError!sys.Placed {
        const self = of(ctx);
        const plan = self.enter(.rename_or_swap);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result = self.doRename(from, to, true);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn mkdirPrivate(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.mkdir);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result = self.doMkdir(path, false);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn mkdirExclusive(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.mkdir);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result = self.doMkdir(path, true);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn stat(ctx: *anyopaque, path: [:0]const u8) sys.OpenError!sys.Info {
        const self = of(ctx);
        const plan = self.enter(.stat);
        if (plan == .refuse) return error.OpenFailed;
        const result: sys.OpenError!sys.Info = if (self.resolve(path)) |n| self.info(n) else error.NotFound;
        if (self.after(plan)) return error.OpenFailed;
        return result;
    }

    fn fstat(ctx: *anyopaque, fd: Fd) sys.ReadError!sys.Info {
        const self = of(ctx);
        const plan = self.enter(.fstat);
        if (plan == .refuse) return error.ReadFailed;
        const result: sys.ReadError!sys.Info = if (self.file(fd)) |f| self.info(f.node) else error.ReadFailed;
        if (self.after(plan)) return error.ReadFailed;
        return result;
    }

    fn listDir(ctx: *anyopaque, gpa: Allocator, path: [:0]const u8) sys.ListError![][]u8 {
        const self = of(ctx);
        const plan = self.enter(.list_dir);
        if (plan == .refuse) return error.OpenFailed;
        if (self.after(plan)) return error.OpenFailed;
        const n = self.resolve(path) orelse return error.NotFound;
        const node = &self.nodes.items[n];
        if (node.kind != .directory) return error.AccessDenied;
        if (!self.allows(n, false)) return error.AccessDenied;
        const names = try gpa.alloc([]u8, node.entries.count());
        var made: usize = 0;
        errdefer {
            for (names[0..made]) |name| gpa.free(name);
            gpa.free(names);
        }
        for (node.entries.keys()) |k| {
            names[made] = try gpa.dupe(u8, k);
            made += 1;
        }
        std.mem.sort([]u8, names, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return names;
    }

    fn lockExclusive(ctx: *anyopaque, fd: Fd) sys.LockError!void {
        const self = of(ctx);
        const plan = self.enter(.lock);
        if (plan == .refuse) return error.LockFailed;
        if (self.after(plan)) return error.LockFailed;
        const f = self.file(fd) orelse return error.LockFailed;
        const node = &self.nodes.items[f.node];
        if (node.locked_by) |holder| {
            if (holder != fd and self.file(holder) != null) return error.AlreadyLocked;
        }
        node.locked_by = fd;
    }

    fn realpath(ctx: *anyopaque, path: [:0]const u8, buf: *[sys.path_max]u8) sys.OpenError![]const u8 {
        const self = of(ctx);
        const plan = self.enter(.realpath);
        if (plan == .refuse) return error.OpenFailed;
        if (self.after(plan)) return error.OpenFailed;
        return self.doRealpath(path, buf);
    }

    fn geteuid(ctx: *anyopaque) sys.Uid {
        return of(ctx).uid;
    }

    fn wallNs(ctx: *anyopaque) sys.ClockError!i64 {
        const self = of(ctx);
        const plan = self.enter(.wall_clock);
        if (plan == .refuse) return error.ClockFailed;
        if (self.after(plan)) return error.ClockFailed;
        return self.wall_ns;
    }

    fn awakeNs(ctx: *anyopaque) sys.ClockError!u64 {
        const self = of(ctx);
        const plan = self.enter(.awake_clock);
        if (plan == .refuse) return error.ClockFailed;
        if (self.after(plan)) return error.ClockFailed;
        return self.awake_ns;
    }

    fn randomBytes(ctx: *anyopaque, buf: []u8) void {
        of(ctx).prng.random().bytes(buf);
    }
};

/// Memory runs out only in a test that is broken: the simulation has nothing to stand on then.
fn oom() noreturn {
    @panic("the simulated machine is out of memory");
}

fn writeAt(gpa: Allocator, list: *std.ArrayList(u8), offset: u64, bytes: []const u8) void {
    const at: usize = @intCast(offset);
    if (list.items.len < at + bytes.len) resize(gpa, list, at + bytes.len);
    @memcpy(list.items[at..][0..bytes.len], bytes);
}

/// Cuts a file to `len` bytes, or grows it with zeros.
fn resize(gpa: Allocator, list: *std.ArrayList(u8), len: u64) void {
    const n: usize = @intCast(len);
    const old = list.items.len;
    list.resize(gpa, n) catch oom();
    if (n > old) @memset(list.items[old..], 0);
}

fn removeEntry(gpa: Allocator, map: *std.StringArrayHashMapUnmanaged(u32), name: []const u8) void {
    const kv = map.fetchSwapRemove(name) orelse return;
    gpa.free(kv.key);
}

/// Makes `dst` hold the entries of `src`.
fn copyEntries(gpa: Allocator, dst: *std.StringArrayHashMapUnmanaged(u32), src: *const std.StringArrayHashMapUnmanaged(u32)) void {
    for (dst.keys()) |k| gpa.free(k);
    dst.clearRetainingCapacity();
    for (src.keys(), src.values()) |k, v| {
        dst.put(gpa, gpa.dupe(u8, k) catch oom(), v) catch oom();
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn writeFile(s: *const sys.Sys, path: [:0]const u8, bytes: []const u8, flush_it: bool) !void {
    const fd = try s.open(path, .write_create);
    defer s.close(fd);
    try s.writeAll(fd, bytes);
    if (flush_it) try s.flush(fd);
}

test "a write not flushed is lost in a crash" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.writeDurable("/d/f", "old");
    try writeFile(&s, "/d/f", "new bytes", false);
    try testing.expectEqualStrings("new bytes", sim.contents("/d/f").?);
    sim.crash();
    try testing.expectError(error.OpenFailed, s.open("/d/f", .read));
    sim.restart();
    try testing.expectEqualStrings("old", sim.contents("/d/f").?);
    try sim.expectNoLeaks();
}

test "a flushed file in a directory never flushed is lost in a crash" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/d");
    try writeFile(&s, "/d/f", "bytes", true);
    sim.crash();
    sim.restart();
    try testing.expect(!sim.exists("/d/f"));

    // A directory made and flushed, in a parent never flushed, goes with what is in it.
    try s.mkdirPrivate("/d/sub");
    try writeFile(&s, "/d/sub/f", "bytes", true);
    try s.flushDir("/d/sub");
    sim.crash();
    sim.restart();
    try testing.expect(!sim.exists("/d/sub"));
}

test "a flushed file in a flushed directory survives a crash" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/d");
    try writeFile(&s, "/d/f", "bytes", true);
    try s.flushDir("/d");
    // A rename not flushed is lost; flushed, it stays.
    try s.rename("/d/f", "/d/g");
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("bytes", sim.contents("/d/f").?);
    try testing.expect(!sim.exists("/d/g"));
    try s.rename("/d/f", "/d/g");
    try s.flushDir("/d");
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("bytes", sim.contents("/d/g").?);
    try testing.expect(!sim.exists("/d/f"));
    try sim.expectNoLeaks();
}

test "a crash keeps a prefix of what was not flushed, in order" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.writeDurable("/d/f", "");
    const fd = try s.open("/d/f", .read_write_create);
    try s.pwriteAll(fd, "first ", 0);
    try s.pwriteAll(fd, "second", 6);
    try testing.expectEqual(@as(usize, 2), sim.pendingCount());
    // The first write whole, and three bytes of the second.
    sim.crashKeeping(1, 3);
    s.close(fd);
    sim.restart();
    try testing.expectEqualStrings("first sec", sim.contents("/d/f").?);
    try sim.expectNoLeaks();

    // A torn fault cuts the write it strikes, and keeps it last.
    sim.fault = .{ .at = sim.op_calls.get(.pwrite) + 1, .op = .pwrite, .effect = .torn };
    const fd2 = try s.open("/d/f", .read_write_create);
    try testing.expectError(error.WriteFailed, s.pwriteAll(fd2, "0123456789", 9));
    s.close(fd2);
    try testing.expect(sim.struck and sim.crashed);
    sim.restart();
    const after = sim.contents("/d/f").?;
    try testing.expect(after.len >= 9 and after.len < 19);
    try testing.expectEqualStrings("first sec", after[0..9]);
    try testing.expect(std.mem.startsWith(u8, "0123456789", after[9..]));
}

test "a fault strikes the k-th call, and a sweep reaches every call" {
    const Run = struct {
        fn run(s: *const sys.Sys) !void {
            try s.mkdirPrivate("/d");
            try s.flushDir("/");
            try s.writeFileAtomic("/d", "f", "hello");
            const back = try s.readFileAlloc(testing.allocator, "/d/f", 100);
            defer testing.allocator.free(back);
            if (!std.mem.eql(u8, back, "hello")) return error.TestUnexpectedResult;
        }
    };
    var total: u64 = 0;
    {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        try Run.run(&sim.ops());
        total = sim.calls;
        try sim.expectNoLeaks();
    }
    try testing.expect(total >= 8);
    for (1..total + 1) |k| {
        for (std.enums.values(Effect)) |effect| {
            var sim: SimSys = .init(testing.allocator, .{ .seed = k });
            defer sim.deinit();
            sim.fault = .{ .at = k, .effect = effect };
            const s = sim.ops();
            if (Run.run(&s)) |_| {
                return error.TestUnexpectedResult;
            } else |err| switch (err) {
                error.WriteFailed, error.OpenFailed, error.ReadFailed => {},
                else => return err,
            }
            try testing.expect(sim.struck);
            // A failed call leaves no descriptor open; a crash leaves none alive.
            try testing.expectEqual(@as(usize, 0), sim.openFds());
            sim.restart();
            // What a reader finds after it is the old file or the new one, never a part.
            if (sim.contents("/d/f")) |bytes| try testing.expectEqualStrings("hello", bytes);
        }
    }
}

test "a descriptor left open or closed twice is found" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/d");
    const fd = try s.open("/d/f", .read_write_create);
    try testing.expectError(error.FdLeaked, sim.expectNoLeaks());
    s.close(fd);
    try sim.expectNoLeaks();
    s.close(fd);
    try testing.expectError(error.BadClose, sim.expectNoLeaks());
}

test "locks, modes, owners, clocks and entropy" {
    var sim: SimSys = .init(testing.allocator, .{ .seed = 7 });
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/d");
    const a = try s.open("/d/lock", .read_write_create);
    const b = try s.open("/d/lock", .read_write_create);
    try s.lockExclusive(a);
    try testing.expectError(error.AlreadyLocked, s.lockExclusive(b));
    s.close(a);
    try s.lockExclusive(b);
    // A crash releases every lock.
    sim.crash();
    s.close(b);
    sim.restart();
    const c = try s.open("/d/lock", .read_write_create);
    try s.lockExclusive(c);
    s.close(c);

    sim.chmod("/d", 0o755);
    try testing.expect((try s.stat("/d")).sharedWithOthers());
    sim.chown("/d/lock", 0);
    try testing.expectEqual(@as(sys.Uid, 0), (try s.stat("/d/lock")).uid);
    try testing.expectError(error.AccessDenied, s.open("/d/lock", .read));

    const t0 = try s.wallNs();
    sim.advance(5);
    try testing.expectEqual(t0 + 5, try s.wallNs());
    sim.setWall(t0 - 1_000_000_000);
    try testing.expectEqual(t0 - 1_000_000_000, try s.wallNs());
    sim.fault = .{ .at = 1, .op = .awake_clock, .effect = .fail };
    try testing.expectError(error.ClockFailed, s.awakeNs());
    try testing.expect((try s.awakeNs()) > 0);

    var x: [8]u8 = undefined;
    var y: [8]u8 = undefined;
    s.randomBytes(&x);
    var again: SimSys = .init(testing.allocator, .{ .seed = 7 });
    defer again.deinit();
    again.ops().randomBytes(&y);
    try testing.expectEqualSlices(u8, &x, &y);
    try testing.expectError(error.NotFound, s.listDir(testing.allocator, "/nowhere"));
    try testing.expectError(error.AccessDenied, s.listDir(testing.allocator, "/d/lock"));
    try sim.expectNoLeaks();
}

test "a rename across directories, a swap and a real path" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/a");
    sim.mkdirDurable("/b");
    sim.writeDurable("/a/x", "x");
    sim.writeDurable("/b/y", "y");
    try testing.expectEqual(sys.Placed.swapped, try s.renameOrSwap("/a/x", "/b/y"));
    try testing.expectEqualStrings("y", sim.contents("/a/x").?);
    try testing.expectEqualStrings("x", sim.contents("/b/y").?);
    // Only the half in the flushed directory survives.
    try s.flushDir("/b");
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("x", sim.contents("/a/x").?);
    try testing.expectEqualStrings("x", sim.contents("/b/y").?);
    var buf: [sys.path_max]u8 = undefined;
    try testing.expectEqualStrings("/a/x", try s.realpath("/b/../a/./x", &buf));
    try testing.expectError(error.NotFound, s.realpath("/a/none", &buf));
}
