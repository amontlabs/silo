//! What the reader's view costs: decodes a gzip reply of `MiB` mebibytes through `guard.Guard`,
//! as a reply that streams is decoded and searched, and prints the time per GiB, the best of
//! `rounds`. `view-bench MiB rounds runs|whole dense|sparse`: `dense` text has an escape or a
//! line break every 10 bytes or so, `sparse` one every 100 or so, as a model's reply in JSON.

const std = @import("std");
const c = std.c;
const proto = @import("proto");
const guard = proto.guard;
const match = proto.match;

extern fn silo_bench_compress(kind: c_int, in: [*]const u8, in_len: usize, out: [*]u8, out_cap: usize, flush_every: usize) usize;

const Null = struct {
    pub fn plain(_: *Null, _: []const u8) void {}
};

fn now() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    var it = init.args.iterate();
    _ = it.next();
    const mib = if (it.next()) |a| try std.fmt.parseInt(usize, a, 10) else 256;
    const rounds = if (it.next()) |a| try std.fmt.parseInt(usize, a, 10) else 3;
    const mode: match.Mode = if (it.next()) |a| (if (std.mem.eql(u8, a, "whole")) .whole else .runs) else .runs;
    const sparse = if (it.next()) |a| std.mem.eql(u8, a, "sparse") else false;
    // JSON-like text with escapes now and then, as a model's reply is.
    const plain = try gpa.alloc(u8, mib << 20);
    defer gpa.free(plain);
    var prng = std.Random.DefaultPrng.init(1);
    const words = [_][]const u8{ "the ", "model ", "said ", "{\"k\":", "\"v\",", "\\n", "\\/", "%20", "&amp;", "0123456789 ", "abcdefghij ", "\n" };
    const plain_words = [_][]const u8{ "the ", "model ", "said ", "that ", "a ", "reply ", "is ", "text, ", "mostly. ", "0123456789 ", "abcdefghij " };
    var at: usize = 0;
    while (at < plain.len) {
        const r = prng.random().uintLessThan(usize, 100);
        const w = if (!sparse) words[r % words.len] else if (r < 7) words[5 + r % 4] else plain_words[r % plain_words.len];
        const n = @min(w.len, plain.len - at);
        @memcpy(plain[at..][0..n], w[0..n]);
        at += n;
    }
    const coded_buf = try gpa.alloc(u8, plain.len + 4096);
    defer gpa.free(coded_buf);
    const coded = coded_buf[0..silo_bench_compress(1, plain.ptr, plain.len, coded_buf.ptr, coded_buf.len, 0)];
    const value = "q7Yb/3kZ+Rf0aN2u/Vx8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=";
    const mask: [value.len]u8 = @splat('#');
    var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = mode });
    defer set.deinit(gpa);
    var best: u64 = std.math.maxInt(u64);
    for (0..rounds) |_| {
        var g = try guard.Guard.init(gpa, &set, .gzip, 1 << 40);
        defer g.deinit(gpa);
        var sink: Null = .{};
        const t0 = now();
        var i: usize = 0;
        while (i < coded.len) : (i += 16384) g.content(coded[i..@min(coded.len, i + 16384)], &sink);
        _ = g.finish();
        best = @min(best, now() - t0);
        if (g.cut != .none) return error.UnexpectedCut;
    }
    const s_per_gib = @as(f64, @floatFromInt(best)) / 1e9 * 1024.0 / @as(f64, @floatFromInt(mib));
    var buf: [200]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "view-bench {t} {s}: {d} MiB decoded and searched, best of {d}: {d:.2} s per GiB\n", .{ mode, if (sparse) "sparse" else "dense", mib, rounds, s_per_gib });
    _ = c.write(1, text.ptr, text.len);
}
