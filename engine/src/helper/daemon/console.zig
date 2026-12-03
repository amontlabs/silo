//! The helper's reader of the computer's console, `/dev/hvc0` (`computers-linux-main-on-a-mac`,
//! "What the computer makes the Mac write"; libkrun patch `0018`). Every byte is the guest's, and
//! root in the guest writes what it likes, as fast as it likes:
//!
//! - every byte that is not printable ASCII is written as an escape (`\x1b`, `\t`, `\\`), so no
//!   escape sequence, OSC (52 writes the clipboard), C0 or C1 control reaches a terminal that
//!   shows the log, and a byte of UTF-8 is never half a character there;
//! - a line is cut at `line_max` bytes;
//! - each console has two budgets, token buckets: bytes (1 MiB at once, 16 KiB a second again)
//!   and lines (1,000 at once, 100 a second again). A line over either is not logged; the next line
//!   logged is preceded by one line counting what was left out.

const std = @import("std");

pub const line_max = 4096;
pub const bytes_cap: u64 = 1 << 20;
pub const bytes_per_s: u64 = 16 << 10;
pub const lines_cap: u64 = 1000;
pub const lines_per_s: u64 = 100;

const ns_per_s: u64 = 1_000_000_000;

/// A token bucket: `cap` at once, refilled at `per_s` a second.
pub const Bucket = struct {
    cap: u64,
    per_s: u64,
    level: u64,
    last_ns: u64,

    pub fn init(cap: u64, per_s: u64, now_ns: u64) Bucket {
        return .{ .cap = cap, .per_s = per_s, .level = cap, .last_ns = now_ns };
    }

    fn refill(b: *Bucket, now_ns: u64) void {
        // A clock that went back gives nothing.
        if (now_ns <= b.last_ns) return;
        const elapsed = now_ns - b.last_ns;
        // Whole tokens only: the time of a part token is kept for the next refill.
        const tokens = std.math.mulWide(u64, elapsed, b.per_s) / ns_per_s;
        if (tokens == 0) return;
        const add: u64 = @intCast(@min(tokens, b.cap));
        b.level = @min(b.cap, b.level + add);
        if (b.level == b.cap) {
            b.last_ns = now_ns;
        } else {
            b.last_ns += @intCast((@as(u128, add) * ns_per_s) / b.per_s);
        }
    }

    /// Whether `n` tokens are there now, taking none.
    pub fn has(b: *Bucket, n: u64, now_ns: u64) bool {
        b.refill(now_ns);
        return n <= b.level;
    }

    pub fn take(b: *Bucket, n: u64, now_ns: u64) bool {
        b.refill(now_ns);
        if (n > b.level) return false;
        b.level -= n;
        return true;
    }
};

/// How many bytes `line` takes once escaped.
pub fn escapedLen(line: []const u8) usize {
    var n: usize = 0;
    for (line) |b| n += switch (b) {
        '\\', '\t', '\r' => 2,
        0x20...0x5b, 0x5d...0x7e => 1,
        else => 4,
    };
    return n;
}

/// Writes `line` with every byte that is not printable ASCII escaped.
pub fn escape(w: *std.Io.Writer, line: []const u8) std.Io.Writer.Error!void {
    const hex = "0123456789abcdef";
    var start: usize = 0;
    for (line, 0..) |b, i| {
        switch (b) {
            0x20...0x5b, 0x5d...0x7e => continue,
            else => {},
        }
        try w.writeAll(line[start..i]);
        start = i + 1;
        switch (b) {
            '\\' => try w.writeAll("\\\\"),
            '\t' => try w.writeAll("\\t"),
            '\r' => try w.writeAll("\\r"),
            else => try w.writeAll(&.{ '\\', 'x', hex[b >> 4], hex[b & 0xf] }),
        }
    }
    try w.writeAll(line[start..]);
}

pub const Console = struct {
    bytes: Bucket,
    lines: Bucket,
    pending: [line_max]u8 = undefined,
    pending_len: usize = 0,
    dropped_lines: u64 = 0,
    dropped_bytes: u64 = 0,
    /// Totals, for the helper's counters.
    logged_lines: u64 = 0,
    logged_bytes: u64 = 0,

    pub fn init(now_ns: u64) Console {
        return .{
            .bytes = .init(bytes_cap, bytes_per_s, now_ns),
            .lines = .init(lines_cap, lines_per_s, now_ns),
        };
    }

    /// Takes bytes the guest wrote, and logs each whole line within the budgets to `w`.
    pub fn feed(con: *Console, input: []const u8, now_ns: u64, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var rest = input;
        while (rest.len > 0) {
            const room = line_max - con.pending_len;
            const nl = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, room)], '\n');
            if (nl) |i| {
                @memcpy(con.pending[con.pending_len..][0..i], rest[0..i]);
                con.pending_len += i;
                rest = rest[i + 1 ..];
                try con.logLine("", now_ns, w);
                continue;
            }
            const take = @min(rest.len, room);
            @memcpy(con.pending[con.pending_len..][0..take], rest[0..take]);
            con.pending_len += take;
            rest = rest[take..];
            if (con.pending_len == line_max) try con.logLine("[cut] ", now_ns, w);
        }
    }

    /// The console ended: a last line with no newline is logged as such.
    pub fn end(con: *Console, now_ns: u64, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (con.pending_len == 0) return;
        try con.logLine("[missing newline] ", now_ns, w);
    }

    fn logLine(con: *Console, prefix: []const u8, now_ns: u64, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const line = con.pending[0..con.pending_len];
        con.pending_len = 0;
        const cost: u64 = prefix.len + escapedLen(line) + 1;
        // The count of what was left out is a line of its own, charged like any other: it goes
        // out with the next line that fits, both in both budgets, or neither does.
        var notice_buf: [128]u8 = undefined;
        const notice: []const u8 = if (con.dropped_lines > 0)
            std.fmt.bufPrint(&notice_buf, "[{d} lines, {d} bytes of console output not logged: over the console's log budget]\n", .{ con.dropped_lines, con.dropped_bytes }) catch |err| switch (err) {
                // Two 20-digit numbers and the text fit in 128 bytes.
                error.NoSpaceLeft => "[console output not logged: over the console's log budget]\n",
            }
        else
            "";
        const lines: u64 = if (notice.len > 0) 2 else 1;
        const bytes = cost + notice.len;
        if (!con.lines.has(lines, now_ns) or !con.bytes.has(bytes, now_ns)) {
            con.dropped_lines += 1;
            con.dropped_bytes += line.len;
            return;
        }
        con.lines.level -= lines;
        con.bytes.level -= bytes;
        if (notice.len > 0) {
            try w.writeAll(notice);
            con.dropped_lines = 0;
            con.dropped_bytes = 0;
        }
        try w.writeAll(prefix);
        try escape(w, line);
        try w.writeAll("\n");
        con.logged_lines += lines;
        con.logged_bytes += bytes;
    }
};

const testing = std.testing;

test "escape sequences, controls and high bytes never reach the log as they are" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try escape(&w, "ok \x1b]52;c;cm0gLXJmIH4=\x07 \x1b[2J done\tend\\ \xc2\x9b31m \x9b");
    const out = w.buffered();
    for (out) |b| try testing.expect(b >= 0x20 and b < 0x7f);
    try testing.expectEqualStrings("ok \\x1b]52;c;cm0gLXJmIH4=\\x07 \\x1b[2J done\\tend\\\\ \\xc2\\x9b31m \\x9b", out);
    try testing.expectEqual(out.len, escapedLen("ok \x1b]52;c;cm0gLXJmIH4=\x07 \x1b[2J done\tend\\ \xc2\x9b31m \x9b"));
}

test "a console flood is bounded by the budget, and every line left out is counted" {
    var con: Console = .init(0);
    var out_buf: [4 << 20]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out_buf);
    var line: [1024]u8 = @splat('x');
    line[1023] = '\n';
    var i: usize = 0;
    while (i < 3000) : (i += 1) try con.feed(&line, 0, &w);
    // No time passed: the bytes' budget bounds what was logged.
    try testing.expect(w.buffered().len <= bytes_cap);
    try testing.expectEqual(@as(u64, 3000), con.logged_lines + con.dropped_lines);
    // A second later the budget is back in part, and the next line says what was left out.
    try con.feed("after\n", ns_per_s, &w);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "lines, ") != null);
    try testing.expect(std.mem.endsWith(u8, w.buffered(), "after\n"));
}

test "lines a second are bounded too, and a line too long is cut" {
    var con: Console = .init(0);
    var out_buf: [1 << 20]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out_buf);
    var i: usize = 0;
    while (i < 2000) : (i += 1) try con.feed("\n", 0, &w);
    try testing.expectEqual(@as(u64, lines_cap), con.logged_lines);
    try testing.expectEqual(@as(u64, 1000), con.dropped_lines);
    var con2: Console = .init(0);
    var w2: std.Io.Writer = .fixed(&out_buf);
    const long: [line_max + 10]u8 = @splat('y');
    try con2.feed(&long, 0, &w2);
    try con2.end(0, &w2);
    try testing.expect(std.mem.startsWith(u8, w2.buffered(), "[cut] "));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "[missing newline] yyyyyyyyyy\n") != null);
}

test "fuzz: any bytes at any pace give only printable lines, within the budget" {
    var prng = std.Random.DefaultPrng.init(0xc0de);
    const r = prng.random();
    var con: Console = .init(0);
    var out_buf: [8 << 20]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out_buf);
    var now: u64 = 0;
    var in_buf: [9000]u8 = undefined;
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        const n = r.uintAtMost(usize, in_buf.len);
        r.bytes(in_buf[0..n]);
        now += r.uintAtMost(u64, ns_per_s / 10);
        try con.feed(in_buf[0..n], now, &w);
    }
    for (w.buffered()) |b| try testing.expect((b >= 0x20 and b < 0x7f) or b == '\n');
    // At most the first budget and what 16 KiB a second refilled, plus the count lines.
    const allowed = bytes_cap + (now / ns_per_s + 1) * bytes_per_s;
    try testing.expect(con.logged_bytes <= allowed);
}

test "a bucket refills with time, never past its cap, and a clock that goes back gives nothing" {
    var b: Bucket = .init(10, 5, 0);
    try testing.expect(b.take(10, 0));
    try testing.expect(!b.take(1, 0));
    try testing.expect(!b.take(1, ns_per_s / 10));
    try testing.expect(b.take(5, ns_per_s));
    try testing.expect(!b.take(1, ns_per_s / 2));
    try testing.expect(b.take(10, 100 * ns_per_s));
    try testing.expect(!b.take(1, 100 * ns_per_s));
}

fn countNewlines(bytes: []const u8) u64 {
    return std.mem.count(u8, bytes, "\n");
}

test "the notice of what was left out is charged to both budgets, so the log never exceeds them" {
    var con: Console = .init(0);
    var out_buf: [1 << 20]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out_buf);
    var i: usize = 0;
    while (i < lines_cap + 50) : (i += 1) try con.feed("\n", 0, &w);
    // A hundredth of a second later the line budget has one line again, and one line only.
    const now = ns_per_s / lines_per_s;
    try con.feed("a\n", now, &w);
    try testing.expect(countNewlines(w.buffered()) <= lines_cap + 1);
    // The notice is not lost: it comes once the budget lets it through, with the line after it.
    try con.feed("b\n", 3 * now, &w);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "not logged") != null);
    try testing.expect(countNewlines(w.buffered()) <= lines_cap + 3);
}

test "fuzz: the bytes and lines written never exceed what the budgets allow" {
    var prng = std.Random.DefaultPrng.init(0xb4d6);
    const r = prng.random();
    var con: Console = .init(0);
    var out_buf: [8 << 20]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out_buf);
    var now: u64 = 0;
    var in_buf: [3000]u8 = undefined;
    var i: usize = 0;
    while (i < 3000) : (i += 1) {
        const n = r.uintAtMost(usize, in_buf.len);
        r.bytes(in_buf[0..n]);
        // Mostly newlines, so the line budget runs out too.
        for (in_buf[0..n]) |*b| {
            if (r.uintLessThan(u8, 4) == 0) b.* = '\n';
        }
        now += r.uintAtMost(u64, ns_per_s / 50);
        try con.feed(in_buf[0..n], now, &w);
        const secs = now / ns_per_s + 1;
        try testing.expect(w.buffered().len <= bytes_cap + secs * bytes_per_s);
        try testing.expect(countNewlines(w.buffered()) <= lines_cap + secs * lines_per_s);
    }
}
