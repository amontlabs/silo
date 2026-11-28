//! What the engine's tests share: a short private directory for an engine's data, an engine
//! running on a thread of the test, and a search of every file under a directory.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const client_mod = @import("client");

const sys = io.sys;

/// A directory for one test, removed with everything in it at the end. It is made under
/// `$ATELIER_TMP` when that is short enough for a socket path, else under `/tmp`.
pub const TmpDir = struct {
    buf: sys.PathBuf,
    len: usize,

    pub fn make(name: []const u8) !TmpDir {
        var rnd: [4]u8 = undefined;
        sys.randomBytes(&rnd);
        const given = blk: {
            if (sys.getenv("ATELIER_TMP")) |t| {
                if (t.len < 40) break :blk t;
            }
            break :blk "/tmp";
        };
        // The base with its links resolved (`/tmp` is a link on a Mac): an export refuses a
        // path through a link.
        var given_buf: sys.PathBuf = undefined;
        var real_buf: [sys.path_max]u8 = undefined;
        const base = try sys.realpath(try sys.pathZ(&given_buf, "{s}", .{given}), &real_buf);
        var d: TmpDir = .{ .buf = undefined, .len = 0 };
        const p = try sys.pathZ(&d.buf, "{s}/silo-{s}-{x}", .{ std.mem.trimEnd(u8, base, "/"), name, std.mem.readInt(u32, &rnd, .little) });
        d.len = p.len;
        try sys.mkdirPrivate(p);
        return d;
    }

    pub fn path(self: *const TmpDir) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    /// A path under the directory.
    pub fn sub(self: *const TmpDir, buf: *sys.PathBuf, rel: []const u8) ![:0]const u8 {
        return sys.pathZ(buf, "{s}/{s}", .{ self.path(), rel });
    }

    pub fn remove(self: *const TmpDir) void {
        removeTree(std.testing.allocator, self.path());
    }
};

pub fn removeTree(gpa: std.mem.Allocator, p: [:0]const u8) void {
    const info = sys.stat(p) catch return;
    switch (info.kind) {
        .directory => {
            const names = sys.listDir(gpa, p) catch return;
            defer sys.freeNames(gpa, names);
            for (names) |n| {
                var buf: sys.PathBuf = undefined;
                const child = sys.pathZ(&buf, "{s}/{s}", .{ p, n }) catch continue;
                removeTree(gpa, child);
            }
            _ = std.c.rmdir(p.ptr);
        },
        .file, .socket, .symlink, .other => sys.unlink(p) catch {},
    }
}

/// The first file under `dir` that holds `needle`, written into `found`, or null.
pub fn findInFiles(gpa: std.mem.Allocator, dir: [:0]const u8, needle: []const u8, found: *sys.PathBuf) !?[]const u8 {
    const names = try sys.listDir(gpa, dir);
    defer sys.freeNames(gpa, names);
    for (names) |n| {
        var buf: sys.PathBuf = undefined;
        const child = try sys.pathZ(&buf, "{s}/{s}", .{ dir, n });
        const info = try sys.stat(child);
        switch (info.kind) {
            .directory => if (try findInFiles(gpa, child, needle, found)) |f| return f,
            .file => {
                const bytes = try sys.readFileAlloc(gpa, child, 1 << 30);
                defer gpa.free(bytes);
                if (std.mem.indexOf(u8, bytes, needle) != null) {
                    @memcpy(found[0..child.len], child);
                    return found[0..child.len];
                }
            },
            .socket, .symlink, .other => {},
        }
    }
    return null;
}

/// An engine running its loop on a thread of the test.
pub const Running = struct {
    engine: *loop.Engine,
    thread: std.Thread,
    result: loop.RunError!void = {},

    pub fn start(gpa: std.mem.Allocator, opts: loop.Options) !*Running {
        const self = try gpa.create(Running);
        errdefer gpa.destroy(self);
        self.* = .{ .engine = try loop.Engine.start(gpa, opts), .thread = undefined };
        errdefer self.engine.deinit(.crash);
        self.thread = try std.Thread.spawn(.{}, runLoop, .{self});
        return self;
    }

    fn runLoop(self: *Running) void {
        self.result = self.engine.run();
    }

    /// Stops the engine cleanly and frees it.
    pub fn stop(self: *Running, gpa: std.mem.Allocator) !void {
        self.engine.requestStop();
        self.thread.join();
        const result = self.result;
        self.engine.deinit(.clean);
        gpa.destroy(self);
        try result;
    }

    /// Stops the engine as a crash would: no save, the log left to replay.
    pub fn kill(self: *Running, gpa: std.mem.Allocator) !void {
        self.engine.requestStop();
        self.thread.join();
        const result = self.result;
        self.engine.deinit(.crash);
        gpa.destroy(self);
        try result;
    }

    /// Waits for the engine to stop by itself, as `crash_after_flushes` makes it, and frees it
    /// without saving, as a crash would leave it.
    pub fn waitCrash(self: *Running, gpa: std.mem.Allocator) !void {
        self.thread.join();
        const result = self.result;
        self.engine.deinit(.crash);
        gpa.destroy(self);
        try std.testing.expectError(error.Crashed, result);
    }
};

/// Waits until `cond` holds, for at most `ms`.
pub fn waitFor(ms: u32, ctx: anytype, comptime cond: fn (@TypeOf(ctx)) bool) !void {
    var waited: u32 = 0;
    while (!cond(ctx)) : (waited += 5) {
        if (waited >= ms) return error.Timeout;
        sys.sleepMs(5);
    }
}

/// Waits until the engine whose data is at `data` has no operation under way, as the engine
/// itself answers: a status is answered between two inputs, never in the middle of one. After
/// it, nothing changes the engine's state until the test calls it again.
pub fn waitIdle(data: []const u8) !void {
    const cl = try client_mod.Client.open(std.testing.allocator, data, .{});
    defer cl.close();
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        const p = switch (try cl.snapshot()) {
            .ok => |p| p,
            .refused => return error.TestUnexpectedResult,
        };
        const ops = p.operations.len;
        std.testing.allocator.destroy(p);
        if (ops == 0) return;
        if (tries > 1000) return error.Timeout;
        sys.sleepMs(5);
    }
}
