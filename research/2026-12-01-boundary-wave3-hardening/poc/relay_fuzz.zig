//! `relay-fuzz <runs> <seed> [<dir>]`: the patched boundary's loop for a compressed reply
//! (`guard.Relay`, as `relayReply` runs it) against the real compressors of the four codings it
//! reads, and against what a host can do to their framing.
//!
//! Each run makes a reply as Track 5's `guard-fuzz` does (random bytes, text, repeats, a value
//! put in 0 to 2 times, in `runs` or `whole`), and then, at random:
//!
//! - writes the value escaped (percent, JSON `\/`, `\u00XX`) instead of as it is;
//! - puts the value where a decoder steps over it: a zstd skippable frame, a gzip file name;
//! - cuts the coded stream short anywhere.
//!
//! It passes the reply through the loop in pieces of the size one read gives, and checks:
//!
//! - `raw`: a run of 12 bytes of the value, as it is, in the bytes forwarded;
//! - `decoded`: a run of 12 in what a fresh decoder makes of them, read as a reader reads them
//!   (escapes undone);
//! - `live`: a whole reply with no value passes whole and is not cut;
//! - `not cut`: a whole reply with a value is cut.
//!
//! The first input that fails each check, per coding, is written to `<dir>`.

const std = @import("std");
const proto = @import("proto");
const guard = proto.guard;
const decode = proto.decode;
const match = proto.match;
const unescape = proto.unescape;
const c = std.c;

extern fn silo_bench_compress(kind: c_int, in: [*]const u8, in_len: usize, out: [*]u8, out_cap: usize, flush_every: usize) usize;

const gpa = std.heap.c_allocator;

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    _ = c.write(1, text.ptr, text.len);
}

fn now() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn firstRun(bytes: []const u8, value: []const u8, w: usize) ?usize {
    var i: usize = 0;
    while (i + w <= value.len) : (i += 1) {
        if (std.mem.find(u8, bytes, value[i..][0..w])) |at| return at;
    }
    return null;
}

const Collect = struct {
    out: *std.ArrayList(u8),
    pub fn plain(s: *Collect, bytes: []const u8) void {
        s.out.appendSlice(gpa, bytes) catch @panic("OOM");
    }
};

const View = struct {
    out: *std.ArrayList(u8),
    pub fn view(v: *View, b: u8, _: u64, _: u64, _: bool) void {
        v.out.append(gpa, b) catch @panic("OOM");
    }
};

const Null = struct {
    pub fn plain(_: *Null, _: []const u8) void {}
};

const Coding = struct { kind: c_int, coding: decode.Coding, name: []const u8 };
const codings = [_]Coding{
    .{ .kind = 1, .coding = .gzip, .name = "gzip" },
    .{ .kind = 2, .coding = .deflate, .name = "deflate" },
    .{ .kind = 4, .coding = .zstd, .name = "zstd" },
    .{ .kind = 5, .coding = .br, .name = "br" },
};

const Tally = struct {
    runs: u64 = 0,
    with_value: u64 = 0,
    escaped: u64 = 0,
    skipped: u64 = 0,
    truncated: u64 = 0,
    raw: u64 = 0,
    decoded: u64 = 0,
    live: u64 = 0,
    cut_late: u64 = 0,
    kept: [4]bool = @splat(false),
};

const words = [_][]const u8{ "{\"type\":\"message\",", "\"content\":[", "\"text\":\"", "data: ", "\n\n", "\"id\":\"msg_01", "\"usage\":{\"input_tokens\":12}", "lorem ipsum dolor sit amet ", "0123456789", "\\u0041", "%2F", "&amp;", "]}" };

fn keep(dir: ?[]const u8, name: []const u8, coding: []const u8, value: []const u8, coded: []const u8, piece: usize) void {
    const d = dir orelse return;
    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}-{s}.bin", .{ d, name, coding }, 0) catch return;
    const fd = c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o644));
    if (fd < 0) return;
    defer _ = c.close(fd);
    var head_buf: [256]u8 = undefined;
    const head = std.fmt.bufPrint(&head_buf, "value={s} piece={d} coded_len={d}\n", .{ value, piece, coded.len }) catch return;
    _ = c.write(fd, head.ptr, head.len);
    _ = c.write(fd, coded.ptr, coded.len);
}

/// The value as a writer that escapes some of its bytes writes it.
fn escape(out: *std.ArrayList(u8), value: []const u8, how: u8) !void {
    for (value) |b| {
        const plain = std.ascii.isAlphanumeric(b);
        switch (how) {
            0 => if (plain or b == '-' or b == '.' or b == '_') try out.append(gpa, b) else try out.print(gpa, "%{X:0>2}", .{b}),
            1 => if (b == '/') try out.appendSlice(gpa, "\\/") else try out.append(gpa, b),
            else => if (plain) try out.append(gpa, b) else try out.print(gpa, "\\u{x:0>4}", .{b}),
        }
    }
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var it = init.args.iterate();
    _ = it.next();
    const runs = std.fmt.parseInt(u64, it.next() orelse "1000", 10) catch return 2;
    const seed = std.fmt.parseInt(u64, it.next() orelse "1", 10) catch return 2;
    const dir_arg = it.next();
    const dir: ?[]const u8 = if (dir_arg != null and !std.mem.eql(u8, dir_arg.?, "-")) dir_arg else null;
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var tallies: [codings.len]Tally = @splat(.{});
    var body: std.ArrayList(u8) = .empty;
    var coded_buf: std.ArrayList(u8) = .empty;
    var wire: std.ArrayList(u8) = .empty;
    var forwarded: std.ArrayList(u8) = .empty;
    var readable: std.ArrayList(u8) = .empty;
    var viewed: std.ArrayList(u8) = .empty;
    const scratch = gpa.alloc(u8, 64 * 1024) catch return 3;
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_+/=.";
    const started = now();
    var bytes_in: u64 = 0;

    var run: u64 = 0;
    while (run < runs) : (run += 1) {
        var value_buf: [64]u8 = undefined;
        const value = value_buf[0 .. 16 + r.uintLessThan(usize, 49)];
        for (value) |*b| b.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        const mode: match.Mode = if (r.boolean()) .runs else .whole;
        var mask: [64]u8 = @splat('*');
        var set = match.Set.init(gpa, &.{.{ .value = value, .mask = mask[0..value.len] }}, .{ .mode = mode }) catch continue;
        defer set.deinit(gpa);

        const ci = r.uintLessThan(usize, codings.len);
        const coding = codings[ci];
        // What a host does to the reply: 0 nothing, 1 the value escaped, 2 the value where a
        // decoder steps over it (zstd and gzip), 3 the stream cut short.
        const twist: u8 = switch (r.uintLessThan(u8, 8)) {
            0 => 1,
            1 => if (coding.coding == .zstd or coding.coding == .gzip) 2 else 0,
            2 => 3,
            else => 0,
        };
        body.clearRetainingCapacity();
        const times: usize = if (twist == 2) 1 else if (r.uintLessThan(u8, 4) == 0) 0 else 1 + r.uintLessThan(usize, 2);
        var put: usize = 0;
        const segments = 1 + r.uintLessThan(usize, 6);
        const how = r.uintLessThan(u8, 3);
        for (0..segments) |s| {
            if (twist != 2 and put < times and (s == segments - 1 or r.boolean())) {
                if (twist == 1) escape(&body, value, how) catch return 3 else body.appendSlice(gpa, value) catch return 3;
                put += 1;
            }
            const len = r.uintLessThan(usize, 40_000);
            switch (r.uintLessThan(u8, 3)) {
                0 => {
                    const start = body.items.len;
                    body.resize(gpa, start + len) catch return 3;
                    r.bytes(body.items[start..]);
                },
                1 => while (body.items.len < len) body.appendSlice(gpa, words[r.uintLessThan(usize, words.len)]) catch return 3,
                else => if (body.items.len > 0) {
                    const from = r.uintLessThan(usize, body.items.len);
                    const n = @min(len, body.items.len - from);
                    body.appendSlice(gpa, body.items[from..][0..n]) catch return 3;
                },
            }
        }
        if (twist != 2) {
            while (put < times) : (put += 1) {
                if (twist == 1) escape(&body, value, how) catch return 3 else body.appendSlice(gpa, value) catch return 3;
            }
        }

        const flush: usize = if (r.boolean()) 0 else 64 + r.uintLessThan(usize, 20_000);
        coded_buf.resize(gpa, body.items.len + body.items.len / 2 + 4096) catch return 3;
        const coded_len = silo_bench_compress(coding.kind, body.items.ptr, body.items.len, coded_buf.items.ptr, coded_buf.items.len, flush);
        if (coded_len == 0) continue;
        wire.clearRetainingCapacity();
        if (twist == 2 and coding.coding == .zstd) {
            var head: [8]u8 = undefined;
            std.mem.writeInt(u32, head[0..4], 0x184D2A50 | @as(u32, r.uintLessThan(u8, 16)), .little);
            std.mem.writeInt(u32, head[4..8], @intCast(value.len), .little);
            wire.appendSlice(gpa, &head) catch return 3;
            wire.appendSlice(gpa, value) catch return 3;
            wire.appendSlice(gpa, coded_buf.items[0..coded_len]) catch return 3;
        } else if (twist == 2) {
            const g = coded_buf.items[0..coded_len];
            wire.appendSlice(gpa, g[0..10]) catch return 3;
            wire.items[3] |= if (r.boolean()) 0x08 else 0x10;
            wire.appendSlice(gpa, value) catch return 3;
            wire.append(gpa, 0) catch return 3;
            wire.appendSlice(gpa, g[10..]) catch return 3;
        } else {
            wire.appendSlice(gpa, coded_buf.items[0..coded_len]) catch return 3;
        }
        if (twist == 3 and wire.items.len > 1) wire.shrinkRetainingCapacity(1 + r.uintLessThan(usize, wire.items.len - 1));
        const coded = wire.items;
        bytes_in += coded.len;
        const piece: usize = switch (r.uintLessThan(u8, 3)) {
            0 => 16384,
            1 => 1 + r.uintLessThan(usize, 20_000),
            else => 1 + r.uintLessThan(usize, 64),
        };

        // The boundary's loop.
        forwarded.clearRetainingCapacity();
        var relay = guard.Relay.init(gpa, &set, coding.coding, 1 << 30, 1 << 20) catch return 3;
        defer relay.deinit(gpa);
        var sink: Null = .{};
        var at: usize = 0;
        var cut = false;
        while (at < coded.len) {
            const n = @min(piece, coded.len - at);
            relay.take(gpa, coded[at..][0..n], true, &sink) catch return 3;
            at += n;
            switch (relay.decide(at == coded.len)) {
                .send => |k| {
                    forwarded.appendSlice(gpa, relay.heldBytes()[0..k]) catch return 3;
                    relay.sent(k);
                },
                .cut, .held_too_much => {
                    cut = true;
                    break;
                },
            }
        }

        const t = &tallies[ci];
        t.runs += 1;
        switch (twist) {
            1 => t.escaped += 1,
            2 => t.skipped += 1,
            3 => t.truncated += 1,
            else => {},
        }
        if (times == 0) {
            if (twist != 3 and (cut or forwarded.items.len != coded.len)) {
                t.live += 1;
                if (!t.kept[2]) keep(dir, "live", coding.name, value, coded, piece);
                t.kept[2] = true;
            }
            continue;
        }
        t.with_value += 1;
        if (!cut and twist != 3) {
            t.cut_late += 1;
            if (!t.kept[3]) keep(dir, "not-cut", coding.name, value, coded, piece);
            t.kept[3] = true;
        }
        if (firstRun(forwarded.items, value, 12) != null) {
            t.raw += 1;
            if (!t.kept[0]) keep(dir, "raw", coding.name, value, coded, piece);
            t.kept[0] = true;
        }
        readable.clearRetainingCapacity();
        if (decode.Decoder.init(coding.coding, 1 << 30)) |dec_| {
            var dec = dec_;
            defer dec.deinit();
            var col: Collect = .{ .out = &readable };
            dec.feed(forwarded.items, scratch, &col) catch {};
        } else |_| {}
        viewed.clearRetainingCapacity();
        var un: unescape.Unescaper = .{ .opts = .{} };
        var v: View = .{ .out = &viewed };
        un.feed(readable.items, &v);
        un.finish(&v);
        if (firstRun(readable.items, value, 12) != null or firstRun(viewed.items, value, 12) != null) {
            t.decoded += 1;
            if (!t.kept[1]) keep(dir, "decoded", coding.name, value, coded, piece);
            t.kept[1] = true;
        }
    }
    const secs = @as(f64, @floatFromInt(now() - started)) / 1e9;
    say("relay-fuzz: {d} runs, seed {d}, {d:.1} s, {d:.0} runs/s, {d:.1} MB of coded replies", .{ runs, seed, secs, @as(f64, @floatFromInt(runs)) / secs, @as(f64, @floatFromInt(bytes_in)) / 1e6 });
    var failed = false;
    for (codings, tallies) |coding, t| {
        say("  {s:<8} runs {d:>7}  with a value {d:>7} (escaped {d:>6}, stepped over {d:>6}, cut short {d:>6})  value forwarded as it is {d:>4}  readable {d:>4}  not cut {d:>4}  clean reply cut {d:>4}", .{ coding.name, t.runs, t.with_value, t.escaped, t.skipped, t.truncated, t.raw, t.decoded, t.cut_late, t.live });
        if (t.raw + t.decoded + t.live + t.cut_late > 0) failed = true;
    }
    return if (failed) 1 else 0;
}
