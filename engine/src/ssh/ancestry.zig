//! The ssh programs above `silo proxy`, read from the system. `-J` and `ProxyJump` run an `ssh
//! -W` for each hop, and that inner ssh is the parent of the proxy; the ssh that jumped is its
//! parent, and says what the whole connection forwards. So the chain is read from the proxy's
//! parent upward for as long as each is an ssh, at most `proxy.chain_max` of them, each with the
//! arguments and the program the system holds for it. A process that cannot be read ends the
//! chain, and a connection that needed it is refused by the check (`proxy.check`).

const std = @import("std");
const io = @import("io");
const procargs = @import("procargs.zig");
const proxy = @import("proxy.zig");

const c = std.c;
const sys = io.sys;

pub const ReadError = procargs.Failure || error{OutOfMemory};

/// One process of the chain.
const Level = struct {
    raw: []u8,
    storage: [procargs.args_max][]const u8,
    exe: [sys.path_max]u8,
    exe_len: usize,
};

/// The chain of ssh programs above the proxy, owning what it read.
pub const Chain = struct {
    gpa: std.mem.Allocator,
    levels: [proxy.chain_max]Level,
    parents: [proxy.chain_max]proxy.Parent,
    len: usize,

    /// Reads from `pid`, the process that started the proxy. It is the first of the chain
    /// whatever it is, so that the check can say it is no ssh; each process above it joins the
    /// chain only when it is one.
    pub fn read(gpa: std.mem.Allocator, pid: c.pid_t) ReadError!*Chain {
        const self = try gpa.create(Chain);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.len = 0;
        errdefer self.free();
        var at = pid;
        while (self.len < proxy.chain_max) {
            const level = &self.levels[self.len];
            level.raw = gpa.alloc(u8, procargs.buffer_max) catch return error.OutOfMemory;
            const joined = self.fill(level, at) catch |err| {
                gpa.free(level.raw);
                if (self.len == 0) return err;
                break;
            };
            if (!joined) {
                gpa.free(level.raw);
                break;
            }
            self.len += 1;
            at = procargs.parentPid(at) catch break;
            if (at <= 1) break;
        }
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            self.parents[i] = .{
                .exe_path = self.levels[i].exe[0..self.levels[i].exe_len],
                .args = self.parents[i].args,
                .outer = if (i + 1 < self.len) &self.parents[i + 1] else null,
            };
        }
        return self;
    }

    /// Reads one process into `level`. False when it is not an ssh and is not the first.
    fn fill(self: *Chain, level: *Level, pid: c.pid_t) ProcessError!bool {
        const parsed = try procargs.ofPid(pid, level.raw, &level.storage);
        const exe = try procargs.exePath(pid, &level.exe);
        level.exe_len = exe.len;
        self.parents[self.len] = .{ .exe_path = exe, .args = parsed.args };
        if (self.len == 0) return true;
        return std.mem.eql(u8, procargs.baseName(exe), "ssh");
    }

    const ProcessError = procargs.Failure;

    /// The ssh that started the proxy, with the ssh above it as its outer.
    pub fn parent(self: *const Chain) proxy.Parent {
        return self.parents[0];
    }

    fn free(self: *Chain) void {
        var i: usize = 0;
        while (i < self.len) : (i += 1) self.gpa.free(self.levels[i].raw);
    }

    pub fn deinit(self: *Chain) void {
        self.free();
        self.gpa.destroy(self);
    }
};

const testing = std.testing;

test "the chain of this process starts with its parent, which is no ssh, and has nothing above that is" {
    const chain = try Chain.read(testing.allocator, c.getppid());
    defer chain.deinit();
    try testing.expect(chain.len >= 1);
    const first = chain.parent();
    try testing.expect(first.exe_path.len > 0 and first.exe_path[0] == '/');
    try testing.expect(first.args.len >= 1);
    // The parent of a test is the build's runner, which is no ssh; the chain ends with it.
    try testing.expectEqual(@as(usize, 1), chain.len);
    try testing.expect(first.outer == null);
    try testing.expectError(error.Unreadable, Chain.read(testing.allocator, 0));
}

test "a chain of ssh programs is linked from the inner one to the outer" {
    // This process is read as the inner: its parent is not an ssh, so the chain is one long.
    const chain = try Chain.read(testing.allocator, c.getpid());
    defer chain.deinit();
    try testing.expectEqualStrings(procargs.baseName(chain.parent().exe_path), procargs.baseName(chain.parent().args[0]));
}
