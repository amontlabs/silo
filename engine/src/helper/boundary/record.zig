//! Where the prototype writes what it saw: one JSON object per line, standing in for the record.
//!
//! Every line passes through a last search for the values of the computer's secrets before it is
//! written (`secret-never-written-down`). A line that would have held one is written with the
//! value replaced, so the file can be searched afterwards to check that none ever is.

const std = @import("std");
const redact = @import("redact.zig");
const escaped = @import("escaped.zig");
const c = std.c;

pub const Record = struct {
    fd: c.fd_t,
    gpa: std.mem.Allocator,
    computer: []const u8,
    /// The values of every secret this helper holds: those of the policy in force, and those of
    /// each older policy a connection still holds.
    values: ?*const redact.Set = null,
    values_older: []const *const redact.Set = &.{},
    mutex: c.pthread_mutex_t = .{},
    lines: u64 = 0,
    /// Lines in which the last search found a value.
    scrubbed: u64 = 0,

    pub fn open(gpa: std.mem.Allocator, path: [:0]const u8, computer: []const u8) !Record {
        const fd = c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        return .{ .fd = fd, .gpa = gpa, .computer = computer };
    }

    /// Writes one line: `fields` is the inside of a JSON object, after the time and the computer.
    pub fn write(r: *Record, comptime fmt: []const u8, args: anytype) void {
        var buf: [8192]u8 = undefined;
        var ts: c.timespec = undefined;
        _ = c.clock_gettime(c.CLOCK.REALTIME, &ts);
        const ms = @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
        const text = std.fmt.bufPrint(&buf, "{{\"t\":{d},\"computer\":\"{s}\"," ++ fmt ++ "}}\n", .{ ms, r.computer } ++ args) catch return;
        // Under the lock: the sets are changed, and the older one freed, only under it.
        _ = c.pthread_mutex_lock(&r.mutex);
        defer _ = c.pthread_mutex_unlock(&r.mutex);
        var found = false;
        if (r.values) |set| found = (r.scrub(set, text) catch return) or found;
        for (r.values_older) |set| found = (r.scrub(set, text) catch return) or found;
        if (found) r.scrubbed += 1;
        r.lines += 1;
        var done: usize = 0;
        while (done < text.len) {
            const rc = c.write(r.fd, text[done..].ptr, text.len - done);
            if (rc <= 0) return;
            done += @intCast(rc);
        }
    }

    /// Replaces in `text` every value of `set`, as it is and as a reader of the record decodes
    /// it: `esc` writes a `"` or a `\\` in a value in two bytes, which no run of the value as it
    /// is matches. Returns whether it found one.
    fn scrub(r: *Record, set: *const redact.Set, text: []u8) error{OutOfMemory}!bool {
        var removals: redact.Removals = .{};
        try escaped.redactAll(r.gpa, set, text, &removals, .{});
        return removals.count() > 0;
    }

    /// Changes the sets of values every line is searched for. Once it returns, no line is
    /// searched with the sets it replaced, nor reads `older` it replaced, and they may be freed.
    pub fn setValues(r: *Record, values: ?*const redact.Set, older: []const *const redact.Set) void {
        _ = c.pthread_mutex_lock(&r.mutex);
        defer _ = c.pthread_mutex_unlock(&r.mutex);
        r.values = values;
        r.values_older = older;
    }
};

/// `text` as the inside of a JSON string, in `buf`. What does not fit is cut, never inside a
/// UTF-8 sequence: a character whose bytes do not all fit is left out whole.
pub fn esc(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    for (text) |ch| {
        const piece: []const u8 = switch (ch) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0...8, 11, 12, 14...0x1f, 0x7f => "?",
            else => &.{ch},
        };
        if (piece.len > buf.len - n) return buf[0..wholeUtf8(buf[0..n])];
        @memcpy(buf[n..][0..piece.len], piece);
        n += piece.len;
    }
    return buf[0..n];
}

/// The length of `bytes` without a UTF-8 sequence its end cuts short.
fn wholeUtf8(bytes: []const u8) usize {
    // A sequence is at most four bytes: its lead is among the last four.
    var back: usize = 0;
    while (back < 4 and back < bytes.len) : (back += 1) {
        const at = bytes.len - 1 - back;
        const b = bytes[at];
        if (b & 0xc0 == 0x80) continue;
        const want = std.unicode.utf8ByteSequenceLength(b) catch return bytes.len;
        return if (at + want > bytes.len) at else bytes.len;
    }
    return bytes.len;
}

test "a string's quotes, backslashes and line breaks are escaped" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a\\\"b\\\\c\\nd?", esc(&buf, "a\"b\\c\nd\x01"));
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("abcd", esc(&small, "abcdef"));
}

test "a string cut to its buffer is never cut inside a character" {
    var five: [5]u8 = undefined;
    // "é" is two bytes, "😀" four: the cut leaves out what does not fit whole.
    try std.testing.expectEqualStrings("abcé", esc(&five, "abcéé"));
    try std.testing.expectEqualStrings("a", esc(five[0..4], "a😀b"));
    try std.testing.expectEqualStrings("a😀", esc(&five, "a😀b"));
    var seven: [7]u8 = undefined;
    try std.testing.expectEqualStrings("ab😀", esc(&seven, "ab😀😀"));
    for (0..12) |n| {
        var buf: [12]u8 = undefined;
        const out = esc(buf[0..n], "é😀\\a€");
        try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    }
}
