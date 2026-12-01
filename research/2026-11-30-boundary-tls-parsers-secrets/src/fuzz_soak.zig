//! `fuzz-soak`: runs the fuzz targets by the million, on inputs it makes by mutating their seeds.
//!
//! ```
//! fuzz-soak <runs per target> [<seed>] [<target> ...]
//! ```
//!
//! Zig's own fuzzer follows coverage, and this driver does not: it trades that for speed and for
//! a run that repeats exactly from its seed. Each target runs on a thread of its own. An input is
//! one of the target's seeds, or bytes at random, changed a few times: a bit flipped, bytes
//! replaced, removed, repeated or inserted, a word of the format inserted, a piece of another
//! seed spliced in, or the end cut off. A target that fails stops the run: the input is written
//! to `soak-<target>.bin` and the program exits 1. A crash stops it by itself.
//!
//! Every allocation of a target is counted, and a run ends with none left: a target that returns
//! without freeing what it took is reported as a leak.

const std = @import("std");
const targets = @import("fuzz_targets.zig");
const Smith = std.testing.Smith;
const c = std.c;

/// The C allocator, with a count of what is allocated and not freed yet. One per thread.
const Counting = struct {
    live: i64 = 0,
    bytes: i64 = 0,

    const Alignment = std.mem.Alignment;
    const child = std.heap.c_allocator;

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.live += 1;
        self.bytes += @intCast(len);
        return p;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.bytes += @as(i64, @intCast(new_len)) - @as(i64, @intCast(memory.len));
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.bytes += @as(i64, @intCast(new_len)) - @as(i64, @intCast(memory.len));
        return p;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.live -= 1;
        self.bytes -= @intCast(memory.len);
        child.rawFree(memory, alignment, ret_addr);
    }
};

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    _ = c.write(1, text.ptr, text.len);
}

fn mutate(r: std.Random, target: targets.Target, out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    out.clearRetainingCapacity();
    if (r.uintLessThan(u8, 32) == 0) {
        // Now and then, bytes with no seed behind them.
        const n = r.uintLessThan(usize, 512);
        try out.resize(gpa, n);
        r.bytes(out.items);
    } else {
        try out.appendSlice(gpa, target.seeds[r.uintLessThan(usize, target.seeds.len)]);
    }
    const changes = r.uintLessThan(usize, 6);
    for (0..changes) |_| {
        const len = out.items.len;
        switch (r.uintLessThan(u8, 9)) {
            0 => if (len > 0) {
                out.items[r.uintLessThan(usize, len)] ^= @as(u8, 1) << r.int(u3);
            },
            1 => if (len > 0) {
                out.items[r.uintLessThan(usize, len)] = r.int(u8);
            },
            2 => if (len > 0) {
                const at = r.uintLessThan(usize, len);
                const n = @min(len - at, 1 + r.uintLessThan(usize, 16));
                try out.replaceRange(gpa, at, n, &.{});
            },
            3 => if (len > 0) {
                const at = r.uintLessThan(usize, len);
                const n = @min(len - at, 1 + r.uintLessThan(usize, 32));
                const copy = try gpa.dupe(u8, out.items[at..][0..n]);
                defer gpa.free(copy);
                try out.insertSlice(gpa, at, copy);
            },
            4 => {
                var bytes: [8]u8 = undefined;
                r.bytes(&bytes);
                try out.insertSlice(gpa, r.uintAtMost(usize, len), bytes[0 .. 1 + r.uintLessThan(usize, 8)]);
            },
            5 => if (target.words.len > 0) {
                try out.insertSlice(gpa, r.uintAtMost(usize, len), target.words[r.uintLessThan(usize, target.words.len)]);
            },
            6 => {
                const other = target.seeds[r.uintLessThan(usize, target.seeds.len)];
                if (other.len > 0) {
                    const from = r.uintLessThan(usize, other.len);
                    try out.insertSlice(gpa, r.uintAtMost(usize, len), other[from..][0..@min(other.len - from, 1 + r.uintLessThan(usize, 64))]);
                }
            },
            7 => if (len > 0) {
                out.shrinkRetainingCapacity(r.uintLessThan(usize, len));
            },
            else => if (len > 0) {
                // The same byte many times: a long line, a deep nesting, a long number.
                const at = r.uintLessThan(usize, len);
                const byte = out.items[at];
                var fill: [300]u8 = undefined;
                const n = 1 + r.uintLessThan(usize, fill.len);
                @memset(fill[0..n], byte);
                try out.insertSlice(gpa, at, fill[0..n]);
            },
        }
        if (out.items.len > targets.data_max) out.shrinkRetainingCapacity(targets.data_max);
    }
}

const Job = struct {
    target: targets.Target,
    runs: u64,
    seed: u64,
    done: u64 = 0,
    failed: bool = false,
    leaked: bool = false,
    ns: u64 = 0,
};

fn now() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn work(job: *Job) void {
    // An allocator for this thread alone: no lock, and its own account of what was not freed.
    var counting: Counting = .{};
    defer {
        job.leaked = counting.live != 0 or counting.bytes != 0;
        if (job.leaked) say("{s}: {d} allocations and {d} bytes not freed", .{ job.target.name, counting.live, counting.bytes });
    }
    const gpa = counting.allocator();
    targets.gpa = gpa;
    var prng = std.Random.DefaultPrng.init(job.seed ^ std.hash.Wyhash.hash(0, job.target.name));
    const r = prng.random();
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    const start = now();
    var i: u64 = 0;
    while (i < job.runs) : (i += 1) {
        mutate(r, job.target, &data, gpa) catch return;
        const input = targets.encode(gpa, data.items, r.int(u64)) catch return;
        defer gpa.free(input);
        var smith: Smith = .{ .in = input };
        job.target.run({}, &smith) catch |err| {
            job.failed = true;
            var name_buf: [64]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "soak-{s}.bin\x00", .{job.target.name}) catch return;
            const fd = c.open(@ptrCast(name.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o644));
            if (fd >= 0) {
                _ = c.write(fd, input.ptr, input.len);
                _ = c.close(fd);
            }
            say("FAILED {s} at run {d}: {t}; the input is in {s}", .{ job.target.name, i, err, name[0 .. name.len - 1] });
            return;
        };
    }
    job.done = i;
    job.ns = now() - start;
}

fn replay(name: []const u8, path: []const u8) u8 {
    var counting: Counting = .{};
    const gpa = counting.allocator();
    targets.gpa = gpa;
    var path_z: [512]u8 = undefined;
    if (path.len >= path_z.len) return 2;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const fd = c.open(@ptrCast(&path_z), .{ .ACCMODE = .RDONLY });
    if (fd < 0) return 2;
    defer _ = c.close(fd);
    var input: [targets.data_max + 64]u8 = undefined;
    const n = c.read(fd, &input, input.len);
    if (n < 0) return 2;
    for (targets.targets) |target| {
        if (!std.mem.eql(u8, target.name, name)) continue;
        var smith: Smith = .{ .in = input[0..@intCast(n)] };
        target.run({}, &smith) catch |err| {
            say("{s}: {t}", .{ name, err });
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            return 1;
        };
        say("{s}: held", .{name});
        return 0;
    }
    return 2;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var it = init.args.iterate();
    _ = it.next();
    const first = it.next() orelse "100000";
    if (std.mem.eql(u8, first, "replay")) {
        // Runs one kept input again: `fuzz-soak replay <target> <file>`.
        const name = it.next() orelse return 2;
        const path = it.next() orelse return 2;
        return replay(name, path);
    }
    const runs = std.fmt.parseInt(u64, first, 10) catch return 2;
    const seed = std.fmt.parseInt(u64, it.next() orelse "1", 10) catch return 2;

    var jobs: [targets.targets.len]Job = undefined;
    var n: usize = 0;
    var wanted: [targets.targets.len][]const u8 = undefined;
    var n_wanted: usize = 0;
    while (it.next()) |name| {
        if (n_wanted < wanted.len) {
            wanted[n_wanted] = name;
            n_wanted += 1;
        }
    }
    for (targets.targets) |target| {
        const take = n_wanted == 0 or for (wanted[0..n_wanted]) |w| {
            if (std.mem.eql(u8, w, target.name)) break true;
        } else false;
        if (!take) continue;
        jobs[n] = .{ .target = target, .runs = runs, .seed = seed };
        n += 1;
    }
    var threads: [targets.targets.len]std.Thread = undefined;
    for (jobs[0..n], threads[0..n]) |*job, *thread| {
        thread.* = std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, work, .{job}) catch return 2;
    }
    for (threads[0..n]) |thread| thread.join();

    var total: u64 = 0;
    var failed = false;
    var leaked = false;
    say("target        runs        seconds   runs a second", .{});
    for (jobs[0..n]) |job| {
        failed = failed or job.failed or job.done != job.runs;
        leaked = leaked or job.leaked;
        total += job.done;
        const seconds = @as(f64, @floatFromInt(job.ns)) / 1e9;
        say("{s:<12} {d:>10} {d:>10.1} {d:>12.0}{s}", .{ job.target.name, job.done, seconds, if (seconds > 0) @as(f64, @floatFromInt(job.done)) / seconds else 0, if (job.failed) "  FAILED" else "" });
    }
    say("total {d} runs, seed {d}: {s}, {s}", .{ total, seed, if (failed) "a target FAILED" else "no failure", if (leaked) "memory LEAKED" else "no leak" });
    return if (failed or leaked) 1 else 0;
}
