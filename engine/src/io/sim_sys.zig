//! A simulated machine behind `sys.Sys`, for tests (`core-and-its-loop-simulated`): files and
//! directories in memory, two clocks and entropy that move only when the test moves them, and a
//! fault the test places on any call.
//!
//! What survives a crash is modelled as a disk behind a cache, in two tiers:
//! - the changes made to a file, its bytes and its length, reach the disk when that file is
//!   flushed;
//! - a directory's entries (a file or directory made, renamed or removed in it) reach the disk
//!   when that directory is flushed. A flushed file whose entry was never flushed is lost with
//!   its entry.
//!
//! A flush makes durable the changes made since the flush before, never the cache as a whole: a
//! change that a failed flush dropped (`fail_dropping`) stays in the cache only, as on Linux
//! after an `fsync` that failed.
//!
//! A crash keeps what reached the disk, and of the changes that did not:
//! - `crash`: none;
//! - `crashKeeping` and `crashTorn`: the first ones, in the order they were made, the last of
//!   them cut short: a disk that writes in order and stops;
//! - `crashZeroFill`: every change to entries and lengths, and no byte written: a file a write
//!   made longer keeps its new length, with zeros in place of the bytes past its old end;
//! - `crashOutOfOrder`: any of them, each kept or lost on its own, a write kept perhaps cut short
//!   or as zeros: a disk that writes in no order between two flushes.
//!
//! After a crash every call fails, as calls of a process that died, until `restart`. A path is
//! absolute, or relative to the working directory the test gives; there are no symbolic links.

const std = @import("std");
const sys = @import("sys.zig");
const peer_auth = @import("peer_auth.zig");

/// Who the peer of every socket of a simulated machine is.
pub const sim_peer: peer_auth.Identity = blk: {
    var id: peer_auth.Identity = .{ .known = true, .token = .{ 0, 501, 20, 501, 20, 4242, 100001, 1 }, .pid = 4242, .signing = .ad_hoc, .valid = true };
    id.setPath("/Applications/Silo.app/Contents/MacOS/Silo");
    id.setIdentifier("dev.silo.app");
    break :blk id;
};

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
    rmdir,
    rename,
    rename_or_swap,
    mkdir,
    stat,
    fstat,
    list_dir,
    files_among,
    lock,
    realpath,
    wall_clock,
    awake_clock,
};

/// What a fault does to the call it strikes.
pub const Effect = enum {
    /// The call fails and changes nothing; the calls after it go on.
    fail,
    /// A write fails after a first part of its bytes reached the cache, as a write that ran out
    /// of space; the calls after it go on. Any other call fails as in `fail`.
    fail_partial,
    /// A flush fails and drops what it would have made durable: reads still see it, and no later
    /// flush makes it durable; the calls after it go on. Any other call fails as in `fail`.
    fail_dropping,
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
    /// The machine stops before the call, as `crashZeroFill`.
    crash_zero_fill,
    /// The machine stops before the call, as `crashOutOfOrder` with the seed.
    crash_out_of_order,
};

pub const Fault = struct {
    /// The call it strikes, counted from 1: among every counted call, or among the calls of
    /// `op` alone.
    at: u64,
    op: ?Op = null,
    effect: Effect,
    /// For `torn` and `fail_partial`, the bytes of the write that reach the cache; picked by the
    /// seed when null.
    cut: ?u64 = null,
};

/// How a test stops the machine between two calls.
pub const Crash = enum {
    /// As `crash`.
    lose_all,
    /// As `crashTorn`.
    keep_first,
    /// As `crashZeroFill`.
    zero_fill,
    /// As `crashOutOfOrder`, with the seed.
    out_of_order,
};

/// What a crash keeps of one change that was not flushed.
const Keep = union(enum) {
    lost,
    whole,
    /// The first bytes of a write; the whole of any other change.
    cut: u64,
    /// The length a write gave its file and none of its bytes: zeros past the file's end on
    /// disk. The whole of any other change.
    zeros,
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
    /// The cut of the torn or partial write the fault struck.
    torn_cut: ?u64 = null,
    crashed: bool = false,
    /// Closes of a descriptor that was never open, or was closed already.
    bad_closes: u64 = 0,
    wall_ns: i64,
    awake_ns: u64 = 1_000_000_000,
    uid: sys.Uid = 501,
    prng: std.Random.DefaultPrng,
    /// Where a relative path starts.
    cwd: []const u8,
    /// Shown the bytes of every `writeAll` and `pwriteAll`, before the call is counted or a fault
    /// strikes it: what a process tried to write, whether it then reached the cache whole, cut
    /// short or not at all. Not counted.
    write_hook: ?WriteHook = null,

    pub const WriteHook = struct {
        ctx: *anyopaque,
        see: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    };

    pub const Options = struct {
        seed: u64 = 1,
        wall_ns: i64 = 1_764_288_000_000_000_000,
        /// The working directory: an absolute path the test makes, that outlives the machine.
        cwd: []const u8 = "/",
    };

    /// A machine with only its root directory, already on disk.
    pub fn init(gpa: Allocator, opts: Options) SimSys {
        std.debug.assert(opts.cwd.len > 0 and opts.cwd[0] == '/');
        var s: SimSys = .{ .gpa = gpa, .wall_ns = opts.wall_ns, .prng = .init(opts.seed), .cwd = opts.cwd };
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
        for (self.pending.items[0..keep]) |*p| self.toDisk(p, .whole);
        if (keep < self.pending.items.len and bytes > 0) self.toDisk(&self.pending.items[keep], .{ .cut = bytes });
        self.halt();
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

    /// The machine stops after every change to entries and lengths not flushed reached the
    /// disk, and no byte written: a file that a write made longer keeps its new length, with
    /// zeros past its old end, as a file system that writes a file's size before its bytes.
    pub fn crashZeroFill(self: *SimSys) void {
        for (self.pending.items) |*p| self.toDisk(p, .zeros);
        self.halt();
    }

    /// The machine stops after any part of what was not flushed reached the disk, in no order:
    /// `r` picks for each change whether it is kept, and for a write kept whether whole, cut
    /// short or as zeros. What was flushed is always kept: a flush is the only order a disk
    /// keeps.
    pub fn crashOutOfOrder(self: *SimSys, r: std.Random) void {
        for (self.pending.items) |*p| {
            const keep: Keep = switch (p.*) {
                .write => |w| switch (r.uintLessThan(u8, 4)) {
                    0 => .lost,
                    1 => .whole,
                    2 => .{ .cut = r.uintLessThan(u64, w.bytes.len + 1) },
                    else => .zeros,
                },
                .truncate, .entries => if (r.boolean()) .whole else .lost,
            };
            self.toDisk(p, keep);
        }
        self.halt();
    }

    pub fn crashAs(self: *SimSys, how: Crash) void {
        switch (how) {
            .lose_all => self.crash(),
            .keep_first => self.crashTorn(),
            .zero_fill => self.crashZeroFill(),
            .out_of_order => self.crashOutOfOrder(self.prng.random()),
        }
    }

    /// The machine stops: reads see what is on disk, the changes not flushed are gone, every
    /// descriptor is dead and every lock released.
    fn halt(self: *SimSys) void {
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

    /// Makes the directories of `path`, an absolute path, already on disk, as a machine where
    /// they were made long ago. Not counted, and never struck by a fault.
    pub fn mkdirDurable(self: *SimSys, path: []const u8) void {
        std.debug.assert(path.len > 0 and path[0] == '/');
        var at = root_node;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |name| {
            if (self.nodes.items[at].entries.get(name)) |n| {
                at = n;
                continue;
            }
            const n = self.newNode(.directory, 0o700);
            self.settleEntries(at, name, .lost);
            self.setEntry(&self.nodes.items[at].entries, name, n);
            self.setEntry(&self.nodes.items[at].disk_entries, name, n);
            at = n;
        }
    }

    /// A file at the absolute `path` with `bytes`, already on disk, over any change to it not
    /// flushed. Not counted.
    pub fn writeDurable(self: *SimSys, path: []const u8, bytes: []const u8) void {
        const parent = std.fs.path.dirnamePosix(path) orelse "/";
        self.mkdirDurable(parent);
        const dir = self.resolve(parent).?;
        const name = std.fs.path.basenamePosix(path);
        const n = self.nodes.items[dir].entries.get(name) orelse blk: {
            const new = self.newNode(.file, 0o600);
            self.settleEntries(dir, name, .lost);
            self.setEntry(&self.nodes.items[dir].entries, name, new);
            self.setEntry(&self.nodes.items[dir].disk_entries, name, new);
            break :blk new;
        };
        self.settleFile(n, .lost);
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

    /// A file reachable by a path, as a read sees it.
    pub const File = struct { path: []u8, bytes: []const u8 };

    /// Every file reachable from the root, as reads see them, by path. The caller frees each
    /// path and the list; the bytes are the machine's, valid until its next call. Not counted.
    pub fn files(self: *const SimSys, gpa: Allocator) error{OutOfMemory}![]File {
        var out: std.ArrayList(File) = .empty;
        errdefer {
            for (out.items) |f| gpa.free(f.path);
            out.deinit(gpa);
        }
        const Dir = struct { node: u32, path: []u8 };
        var stack: std.ArrayList(Dir) = .empty;
        defer {
            for (stack.items) |d| gpa.free(d.path);
            stack.deinit(gpa);
        }
        try stack.append(gpa, .{ .node = root_node, .path = try gpa.dupe(u8, "") });
        while (stack.pop()) |dir| {
            defer gpa.free(dir.path);
            const node = &self.nodes.items[dir.node];
            for (node.entries.keys(), node.entries.values()) |name, child| {
                const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir.path, name });
                switch (self.nodes.items[child].kind) {
                    .directory => stack.append(gpa, .{ .node = child, .path = path }) catch |err| {
                        gpa.free(path);
                        return err;
                    },
                    .file => out.append(gpa, .{ .path = path, .bytes = self.nodes.items[child].data.items }) catch |err| {
                        gpa.free(path);
                        return err;
                    },
                }
            }
        }
        std.mem.sort(File, out.items, {}, struct {
            fn less(_: void, a: File, b: File) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.less);
        return out.toOwnedSlice(gpa);
    }

    /// Every byte any file ever held still keeps, in the cache and on the disk, whether a path
    /// reaches it or not: a file removed keeps its bytes on a real disk until they are written
    /// over. Calls `visit` on each run of bytes. Not counted.
    pub fn eachKeptBytes(self: *const SimSys, ctx: anytype, comptime visit: fn (@TypeOf(ctx), []const u8) void) void {
        for (self.nodes.items) |*n| switch (n.kind) {
            .file => {
                visit(ctx, n.data.items);
                visit(ctx, n.disk.items);
            },
            .directory => {},
        };
        for (self.pending.items) |*p| switch (p.*) {
            .write => |w| visit(ctx, w.bytes),
            .truncate, .entries => {},
        };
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

    /// Removes a file or a directory at the absolute `path` and everything under it, on disk
    /// too and over any change to its entry not flushed, as a user who deleted it would. Not
    /// counted.
    pub fn removeDurable(self: *SimSys, path: []const u8) void {
        const parent = std.fs.path.dirnamePosix(path) orelse "/";
        const dir = self.resolve(parent).?;
        const name = std.fs.path.basenamePosix(path);
        self.settleEntries(dir, name, .lost);
        removeEntry(self.gpa, &self.nodes.items[dir].entries, name);
        removeEntry(self.gpa, &self.nodes.items[dir].disk_entries, name);
    }

    /// Moves a file or a directory from the absolute `from` to the absolute `to`, which must not
    /// be there, on disk too and over any change to either entry not flushed, as a user who
    /// moved it would. It stays the same file: a descriptor open on it still reaches it. Not
    /// counted.
    pub fn moveDurable(self: *SimSys, from: []const u8, to: []const u8) void {
        const n = self.resolve(from).?;
        std.debug.assert(self.resolve(to) == null);
        const src = self.resolve(std.fs.path.dirnamePosix(from) orelse "/").?;
        const src_name = std.fs.path.basenamePosix(from);
        const dst = self.resolve(std.fs.path.dirnamePosix(to) orelse "/").?;
        const dst_name = std.fs.path.basenamePosix(to);
        self.settleEntries(src, src_name, .lost);
        self.settleEntries(dst, dst_name, .lost);
        removeEntry(self.gpa, &self.nodes.items[src].entries, src_name);
        removeEntry(self.gpa, &self.nodes.items[src].disk_entries, src_name);
        self.setEntry(&self.nodes.items[dst].entries, dst_name, n);
        self.setEntry(&self.nodes.items[dst].disk_entries, dst_name, n);
    }

    // -----------------------------------------------------------------------------------------
    // Inside the machine
    // -----------------------------------------------------------------------------------------

    const Plan = enum { go, refuse, crash_after, torn, partial, drop };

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
            .fail_partial => switch (op) {
                .write, .pwrite => .partial,
                else => .refuse,
            },
            .fail_dropping => switch (op) {
                .flush, .flush_dir => .drop,
                else => .refuse,
            },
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
            .crash_zero_fill => {
                self.crashZeroFill();
                return .refuse;
            },
            .crash_out_of_order => {
                self.crashOutOfOrder(self.prng.random());
                return .refuse;
            },
        };
    }

    /// The end of a call struck after it was made, or before it for a call that writes nothing.
    fn after(self: *SimSys, plan: Plan) bool {
        switch (plan) {
            .go, .refuse, .partial, .drop => return false,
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

    /// Applies what a crash or a flush keeps of one change not flushed to the disk.
    fn toDisk(self: *SimSys, p: *const Pending, keep: Keep) void {
        switch (keep) {
            .lost => return,
            .whole, .cut, .zeros => {},
        }
        switch (p.*) {
            .write => |w| {
                const disk = &self.nodes.items[w.node].disk;
                switch (keep) {
                    .lost => {},
                    .whole => writeAt(self.gpa, disk, w.offset, w.bytes),
                    .cut => |c| writeAt(self.gpa, disk, w.offset, w.bytes[0..@intCast(@min(c, w.bytes.len))]),
                    .zeros => if (disk.items.len < w.offset + w.bytes.len) resize(self.gpa, disk, w.offset + w.bytes.len),
                }
            },
            .truncate => |t| resize(self.gpa, &self.nodes.items[t.node].disk, t.len),
            .entries => |e| for ([_]?EntryChange{ e.first, e.second }) |maybe| {
                if (maybe) |ch| self.entryToDisk(ch);
            },
        }
    }

    fn entryToDisk(self: *SimSys, ch: EntryChange) void {
        const map = &self.nodes.items[ch.dir].disk_entries;
        if (ch.node) |n| self.setEntry(map, ch.name, n) else removeEntry(self.gpa, map, ch.name);
    }

    /// Takes the changes to the bytes and length of `node` not flushed out of the list, in the
    /// order they were made: onto the disk with `.whole`, dropped with `.lost`.
    fn settleFile(self: *SimSys, node: u32, keep: Keep) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const mine = switch (self.pending.items[i]) {
                .write => |w| w.node == node,
                .truncate => |t| t.node == node,
                .entries => false,
            };
            if (!mine) {
                i += 1;
                continue;
            }
            var p = self.pending.orderedRemove(i);
            self.toDisk(&p, keep);
            p.deinit(self.gpa);
        }
    }

    /// Takes the changes to the entries of `dir` not flushed out of the list, in the order they
    /// were made, those of the entry `only` alone when it is given: onto the disk with `.whole`,
    /// dropped with `.lost`. The other half of a rename stays.
    fn settleEntries(self: *SimSys, dir: u32, only: ?[]const u8, keep: Keep) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            switch (self.pending.items[i]) {
                .write, .truncate => {},
                .entries => |*e| {
                    inline for (.{ "first", "second" }) |side| {
                        if (@field(e, side)) |ch| if (ch.dir == dir and (only == null or std.mem.eql(u8, ch.name, only.?))) {
                            switch (keep) {
                                .lost => {},
                                .whole, .cut, .zeros => self.entryToDisk(ch),
                            }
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
    }

    /// `path` as an absolute path: itself, or under the working directory. Null when too long.
    fn absolute(self: *const SimSys, buf: *[sys.path_max]u8, path: []const u8) ?[]const u8 {
        if (path.len > 0 and path[0] == '/') return path;
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ self.cwd, path }) catch |err| switch (err) {
            error.NoSpaceLeft => null,
        };
    }

    /// The node at `path` as reads see it, or null.
    fn resolve(self: *const SimSys, path: []const u8) ?u32 {
        std.debug.assert(path.len > 0);
        var abs_buf: [sys.path_max]u8 = undefined;
        const abs = self.absolute(&abs_buf, path) orelse return null;
        var stack: [64]u32 = undefined;
        var depth: usize = 1;
        stack[0] = root_node;
        var it = std.mem.tokenizeScalar(u8, abs, '/');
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
        var abs_buf: [sys.path_max]u8 = undefined;
        const abs = self.absolute(&abs_buf, path) orelse return error.NotFound;
        const dir = self.resolve(std.fs.path.dirnamePosix(abs) orelse "/") orelse return error.NotFound;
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
            // A file empty in the cache may still hold bytes on disk, after a flush that dropped
            // its changes: the truncation is a change of its own all the same.
            if (access.trunc and (node.data.items.len > 0 or node.disk.items.len > 0)) {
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

    /// A write struck by `fail_partial`: a first part of it reaches the cache, then it fails.
    fn partialWrite(self: *SimSys, fd: Fd, bytes: []const u8, at: ?u64) sys.WriteError {
        if (bytes.len == 0) return error.WriteFailed;
        const cut: usize = if (self.torn_cut) |c| @intCast(@min(c, bytes.len - 1)) else self.prng.random().uintLessThan(usize, bytes.len);
        if (cut > 0) self.doWrite(fd, bytes[0..cut], at) catch |err| switch (err) {
            // A write the descriptor refuses changes nothing.
            error.WriteFailed => {},
        };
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
        const parent = self.parentOf(path) catch |err| switch (err) {
            error.NotFound, error.NotDir => return error.WriteFailed,
        };
        if (self.nodes.items[parent.dir].entries.get(parent.name) != null) {
            if (exclusive) return error.WriteFailed;
            return;
        }
        if (!self.allows(parent.dir, true)) return error.WriteFailed;
        const n = self.newNode(.directory, 0o700);
        self.changeEntries(.{ .dir = parent.dir, .name = parent.name, .node = n }, null);
    }

    fn doRename(self: *SimSys, from: []const u8, to: []const u8, swap: bool) sys.WriteError!sys.Placed {
        const src = self.parentOf(from) catch |err| switch (err) {
            error.NotFound, error.NotDir => return error.WriteFailed,
        };
        const dst = self.parentOf(to) catch |err| switch (err) {
            error.NotFound, error.NotDir => return error.WriteFailed,
        };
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
        var abs_buf: [sys.path_max]u8 = undefined;
        const abs = self.absolute(&abs_buf, path) orelse return error.NameTooLong;
        var parts: [64][]const u8 = undefined;
        var depth: usize = 0;
        var it = std.mem.tokenizeScalar(u8, abs, '/');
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
        if (depth == 0) w.writeAll("/") catch |err| switch (err) {
            error.WriteFailed => return error.NameTooLong,
        };
        for (parts[0..depth]) |p| w.print("/{s}", .{p}) catch |err| switch (err) {
            error.WriteFailed => return error.NameTooLong,
        };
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
        .rmdir = rmdir,
        .rename = rename,
        .renameOrSwap = renameOrSwap,
        .mkdirPrivate = mkdirPrivate,
        .mkdirExclusive = mkdirExclusive,
        .stat = stat,
        .fstat = fstat,
        .listDir = listDir,
        .filesAmong = filesAmong,
        .lockExclusive = lockExclusive,
        .realpath = realpath,
        .geteuid = geteuid,
        .wallNs = wallNs,
        .awakeNs = awakeNs,
        .randomBytes = randomBytes,
        .peerIdentity = peerIdentity,
    };

    /// Every peer of a simulated machine is the same program, the same on every run: Silo's
    /// app as a development build signs it, ad hoc. Not counted.
    fn peerIdentity(_: *anyopaque, _: Fd, out: *peer_auth.Identity) void {
        out.* = sim_peer;
    }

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
        if (self.write_hook) |h| h.see(h.ctx, bytes);
        const plan = self.enter(.write);
        switch (plan) {
            .refuse, .drop => return error.WriteFailed,
            .torn => return self.tornWrite(fd, bytes, null),
            .partial => return self.partialWrite(fd, bytes, null),
            .go, .crash_after => {},
        }
        const result = self.doWrite(fd, bytes, null);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn pwriteAll(ctx: *anyopaque, fd: Fd, bytes: []const u8, offset: u64) sys.WriteError!void {
        const self = of(ctx);
        if (self.write_hook) |h| h.see(h.ctx, bytes);
        const plan = self.enter(.pwrite);
        switch (plan) {
            .refuse, .drop => return error.WriteFailed,
            .torn => return self.tornWrite(fd, bytes, offset),
            .partial => return self.partialWrite(fd, bytes, offset),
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
        if (plan == .refuse or plan == .partial) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const f = self.file(fd) orelse return error.WriteFailed;
        if (plan == .drop) {
            self.settleFile(f.node, .lost);
            return error.WriteFailed;
        }
        self.settleFile(f.node, .whole);
        if (self.after(plan)) return error.WriteFailed;
    }

    fn flushDir(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.flush_dir);
        if (plan == .refuse or plan == .partial) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const dir = self.resolve(path) orelse return error.WriteFailed;
        if (self.nodes.items[dir].kind != .directory) return error.WriteFailed;
        if (plan == .drop) {
            self.settleEntries(dir, null, .lost);
            return error.WriteFailed;
        }
        self.settleEntries(dir, null, .whole);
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

    fn rmdir(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.rmdir);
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
            const node = &self.nodes.items[n];
            if (node.kind != .directory or node.entries.count() != 0) break :blk error.WriteFailed;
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

    fn filesAmong(ctx: *anyopaque, path: [:0]const u8, names: []const []const u8) sys.OpenError!?u32 {
        std.debug.assert(names.len <= 32);
        const self = of(ctx);
        const plan = self.enter(.files_among);
        if (plan == .refuse) return error.OpenFailed;
        if (self.after(plan)) return error.OpenFailed;
        const n = self.resolve(path) orelse return error.NotFound;
        const node = &self.nodes.items[n];
        if (node.kind != .directory) return error.AccessDenied;
        if (!self.allows(n, false)) return error.AccessDenied;
        var held: u32 = 0;
        for (node.entries.keys(), node.entries.values()) |name, child| {
            const i = for (names, 0..) |want, i| {
                if (std.mem.eql(u8, want, name)) break i;
            } else return null;
            if (self.nodes.items[child].kind != .file) return null;
            held |= @as(u32, 1) << @intCast(i);
        }
        return held;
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

    fn randomBytes(ctx: *anyopaque, buf: []u8) sys.EntropyError!void {
        of(ctx).prng.random().bytes(buf);
    }
};

/// Memory runs out only in a test that is broken: the simulation has nothing to stand on then.
fn oom() noreturn {
    @panic("the simulated machine is out of memory");
}

/// Writes `bytes` at `offset`, growing the file with zeros up to it; a write of no bytes changes
/// nothing, as `pwrite` of none.
fn writeAt(gpa: Allocator, list: *std.ArrayList(u8), offset: u64, bytes: []const u8) void {
    if (bytes.len == 0) return;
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
    try s.randomBytes(&x);
    var again: SimSys = .init(testing.allocator, .{ .seed = 7 });
    defer again.deinit();
    try again.ops().randomBytes(&y);
    try testing.expectEqualSlices(u8, &x, &y);
    try testing.expectError(error.NotFound, s.listDir(testing.allocator, "/nowhere"));
    try testing.expectError(error.AccessDenied, s.listDir(testing.allocator, "/d/lock"));
    const among = [_][]const u8{ "a", "b" };
    try testing.expectError(error.NotFound, s.filesAmong("/nowhere", &among));
    try testing.expectError(error.AccessDenied, s.filesAmong("/d/lock", &among));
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

test "a write that made a file longer leaves zeros where only its length reached the disk" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.writeDurable("/d/f", "abc");
    const fd = try s.open("/d/f", .read_write_create);
    // Within the old length: the bytes on disk stay. Past it: the new length, as zeros.
    try s.pwriteAll(fd, "XY", 0);
    try s.pwriteAll(fd, "defgh", 3);
    s.close(fd);
    // A file made and written: its entry and its length, never its bytes.
    try writeFile(&s, "/d/new", "hello", false);
    sim.crashZeroFill();
    sim.restart();
    try testing.expectEqualStrings("abc\x00\x00\x00\x00\x00", sim.contents("/d/f").?);
    try testing.expectEqualStrings("\x00\x00\x00\x00\x00", sim.contents("/d/new").?);

    // The same, as a fault before a call.
    sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .crash_zero_fill };
    try testing.expectError(error.WriteFailed, writeFile(&s, "/d/g", "bytes", true));
    sim.restart();
    try testing.expectEqualStrings("\x00\x00\x00\x00\x00", sim.contents("/d/g").?);
    try sim.expectNoLeaks();
}

test "a write that fails part way leaves its first part in the cache, and the machine goes on" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.writeDurable("/d/f", "");
    {
        const fd = try s.open("/d/f", .read_write_create);
        defer s.close(fd);
        sim.fault = .{ .at = sim.op_calls.get(.pwrite) + 1, .op = .pwrite, .effect = .fail_partial, .cut = 4 };
        try testing.expectError(error.WriteFailed, s.pwriteAll(fd, "0123456789", 0));
        try testing.expect(sim.struck and !sim.crashed);
        try testing.expectEqualStrings("0123", sim.contents("/d/f").?);
        // A part written is a change like any other: durable once flushed.
        try s.flush(fd);
    }
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("0123", sim.contents("/d/f").?);

    // A write at the descriptor's offset moves it by the part written.
    const fd = try s.open("/d/f", .read_write_create);
    defer s.close(fd);
    sim.fault = .{ .at = sim.op_calls.get(.write) + 1, .op = .write, .effect = .fail_partial, .cut = 1 };
    try testing.expectError(error.WriteFailed, s.writeAll(fd, "ab"));
    try s.writeAll(fd, "Z");
    try testing.expectEqualStrings("aZ23", sim.contents("/d/f").?);
}

/// Whether `got` is what a crash may leave of `want` written into an empty file: nothing, a
/// first part of it, or as many zeros.
fn isPartOf(want: []const u8, got: []const u8) bool {
    if (std.mem.startsWith(u8, want, got)) return true;
    return got.len == want.len and std.mem.allEqual(u8, got, 0);
}

test "a crash in no order keeps any part of what was not flushed, and all that was" {
    var later_kept_alone = false;
    var later_entry_kept_alone = false;
    var cut = false;
    var zeros = false;
    for (1..200) |seed| {
        var sim: SimSys = .init(testing.allocator, .{ .seed = seed });
        defer sim.deinit();
        const s = sim.ops();
        sim.writeDurable("/d/a", "");
        sim.writeDurable("/d/b", "");
        sim.mkdirDurable("/e");
        try writeFile(&s, "/d/kept", "durable", true);
        try s.flushDir("/d");
        try writeFile(&s, "/d/a", "first", false);
        try writeFile(&s, "/d/b", "second", false);
        try writeFile(&s, "/e/one", "", false);
        try writeFile(&s, "/e/two", "", false);
        sim.crashOutOfOrder(sim.prng.random());
        sim.restart();
        try testing.expectEqualStrings("durable", sim.contents("/d/kept").?);
        const a = sim.contents("/d/a").?;
        const b = sim.contents("/d/b").?;
        try testing.expect(isPartOf("first", a));
        try testing.expect(isPartOf("second", b));
        later_kept_alone = later_kept_alone or (a.len == 0 and std.mem.eql(u8, b, "second"));
        later_entry_kept_alone = later_entry_kept_alone or (!sim.exists("/e/one") and sim.exists("/e/two"));
        cut = cut or (a.len > 0 and a.len < 5);
        zeros = zeros or (b.len == 6 and b[0] == 0);
    }
    try testing.expect(later_kept_alone and later_entry_kept_alone and cut and zeros);
}

test "a flush that fails may drop what it would have made durable, and no later flush makes it" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.writeDurable("/d/f", "old");
    // `fail` leaves the change waiting: the next flush makes it durable.
    {
        const fd = try s.open("/d/f", .write_existing);
        defer s.close(fd);
        try s.pwriteAll(fd, "one", 0);
        sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail };
        try testing.expectError(error.WriteFailed, s.flush(fd));
        try s.flush(fd);
    }
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("one", sim.contents("/d/f").?);

    // `fail_dropping` drops it: reads still see it, the next flush succeeds, a crash takes it.
    {
        const fd = try s.open("/d/f", .write_existing);
        defer s.close(fd);
        try s.pwriteAll(fd, "two", 0);
        sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail_dropping };
        try testing.expectError(error.WriteFailed, s.flush(fd));
        try testing.expect(!sim.crashed);
        try testing.expectEqualStrings("two", sim.contents("/d/f").?);
        try s.flush(fd);
    }
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("one", sim.contents("/d/f").?);

    // The same for a directory's entries.
    try writeFile(&s, "/d/g", "g", true);
    sim.fault = .{ .at = sim.op_calls.get(.flush_dir) + 1, .op = .flush_dir, .effect = .fail_dropping };
    try testing.expectError(error.WriteFailed, s.flushDir("/d"));
    try testing.expect(sim.exists("/d/g"));
    try s.flushDir("/d");
    sim.crash();
    sim.restart();
    try testing.expect(!sim.exists("/d/g"));
    try sim.expectNoLeaks();
}

test "a relative path starts at the working directory" {
    var sim: SimSys = .init(testing.allocator, .{ .cwd = "/work" });
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/work");
    try s.mkdirPrivate("data");
    try writeFile(&s, "data/f", "bytes", true);
    try s.flushDir("data");
    try testing.expectEqualStrings("bytes", sim.contents("/work/data/f").?);
    var buf: [sys.path_max]u8 = undefined;
    try testing.expectEqualStrings("/work/data/f", try s.realpath("data/./f", &buf));
    // `.` is the working directory, and `/` the root: only flushing `.` keeps `data`.
    try s.flushDir("/");
    sim.crash();
    sim.restart();
    try testing.expect(!sim.exists("/work/data"));
    try s.mkdirPrivate("data");
    try s.flushDir(".");
    sim.crash();
    sim.restart();
    try testing.expect(sim.exists("/work/data"));
    try sim.expectNoLeaks();
}

test "the write hook sees every write, whether it is refused, cut short or made" {
    const Seen = struct {
        bytes: u64 = 0,
        writes: u64 = 0,
        fn see(ctx: *anyopaque, bytes: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.writes += 1;
            self.bytes += bytes.len;
        }
    };
    var seen: Seen = .{};
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.write_hook = .{ .ctx = &seen, .see = Seen.see };
    const s = sim.ops();
    sim.mkdirDurable("/d");
    const fd = try s.open("/d/f", .read_write_create);
    defer s.close(fd);
    try s.writeAll(fd, "made");
    sim.fault = .{ .at = sim.op_calls.get(.write) + 1, .op = .write, .effect = .fail };
    try testing.expectError(error.WriteFailed, s.writeAll(fd, "refused"));
    sim.fault = .{ .at = sim.op_calls.get(.pwrite) + 1, .op = .pwrite, .effect = .fail_partial, .cut = 2 };
    try testing.expectError(error.WriteFailed, s.pwriteAll(fd, "cut short", 0));
    try testing.expectEqual(@as(u64, 3), seen.writes);
    try testing.expectEqual(@as(u64, "made".len + "refused".len + "cut short".len), seen.bytes);
    // Nothing a test does to the machine itself is shown.
    sim.writeDurable("/d/g", "durable");
    try testing.expectEqual(@as(u64, 3), seen.writes);
}

test "a directory read for named files sees which of them it holds, and null for anything else" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    const names = [_][]const u8{ "a", "b" };
    sim.mkdirDurable("/d");
    try testing.expectEqual(@as(?u32, 0), try s.filesAmong("/d", &names));
    sim.writeDurable("/d/b", "x");
    try testing.expectEqual(@as(?u32, 0b10), try s.filesAmong("/d", &names));
    sim.mkdirDurable("/d/a");
    try testing.expectEqual(@as(?u32, null), try s.filesAmong("/d", &names));
    sim.mkdirDurable("/e");
    sim.writeDurable("/e/a", "x");
    sim.writeDurable("/e/other", "x");
    try testing.expectEqual(@as(?u32, null), try s.filesAmong("/e", &names));
    try testing.expectError(error.AccessDenied, s.filesAmong("/e/a", &names));
    sim.fault = .{ .at = sim.op_calls.get(.files_among) + 1, .op = .files_among, .effect = .fail };
    try testing.expectError(error.OpenFailed, s.filesAmong("/d", &names));
    try sim.expectNoLeaks();
}

test "the new files writeFileAtomic left before their rename are removed, and nothing else" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/d");
    const s = sim.ops();
    // What a stop before the rename leaves.
    sim.fault = .{ .at = 1, .op = .rename, .effect = .torn };
    try testing.expectError(error.WriteFailed, s.writeFileAtomic("/d", "f", "hello"));
    sim.restart();
    const kept = [_][]const u8{ "/d/f.new-1f", "/d/.new-", "/d/.new-1F", "/d/.new-xyz", "/d/.new-0123456789abcdef0", "/d/head" };
    for (kept) |p| sim.writeDurable(p, "x");
    try s.removeNewFiles(testing.allocator, "/d");
    const files = try sim.files(testing.allocator);
    defer {
        for (files) |f| testing.allocator.free(f.path);
        testing.allocator.free(files);
    }
    try testing.expectEqual(kept.len, files.len);
    for (kept) |p| try testing.expect(sim.exists(p));
}
