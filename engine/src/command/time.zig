//! Times given to `silo` (`--since`, `--until`): RFC 3339, as the record writes them
//! (`2026-11-30T09:00:00.123456789Z`), or shorter, with a fraction of a second of up to nine
//! digits or none, and `Z` or an offset such as `+01:00`. A time is read into nanoseconds since
//! 1970 in UTC, which is what the engine's queries take.

const std = @import("std");

const epoch = std.time.epoch;

/// The nanoseconds since 1970, in UTC, of the time written in `s`; null when `s` is not a time
/// of this form, names no real instant of the calendar, or lies before 1970 or past what an
/// `i64` of nanoseconds holds.
pub fn parse(s: []const u8) ?i64 {
    if (s.len < 20) return null;
    if (s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != 't') or s[13] != ':' or s[16] != ':') return null;
    const year = digits(s[0..4]) orelse return null;
    const month = digits(s[5..7]) orelse return null;
    const mday = digits(s[8..10]) orelse return null;
    const hour = digits(s[11..13]) orelse return null;
    const minute = digits(s[14..16]) orelse return null;
    const second = digits(s[17..19]) orelse return null;
    var at: usize = 19;
    var frac_ns: u64 = 0;
    if (s[at] == '.') {
        at += 1;
        const start = at;
        while (at < s.len and s[at] >= '0' and s[at] <= '9') : (at += 1) {}
        const count = at - start;
        if (count == 0 or count > 9) return null;
        frac_ns = digits(s[start..at]) orelse return null;
        var scale = 9 - count;
        while (scale > 0) : (scale -= 1) frac_ns *= 10;
    }
    if (at >= s.len) return null;
    // The offset of the time written from UTC, in seconds, and its sign.
    var offset_s: i64 = 0;
    const zone = s[at];
    if (zone == 'Z' or zone == 'z') {
        if (at + 1 != s.len) return null;
    } else if (zone == '+' or zone == '-') {
        if (at + 6 != s.len or s[at + 3] != ':') return null;
        const oh = digits(s[at + 1 .. at + 3]) orelse return null;
        const om = digits(s[at + 4 .. at + 6]) orelse return null;
        if (oh > 23 or om > 59) return null;
        const magnitude: i64 = @intCast(oh * 3600 + om * 60);
        offset_s = if (zone == '+') magnitude else -magnitude;
    } else return null;
    if (year < 1970 or month < 1 or month > 12) return null;
    const y: epoch.Year = @intCast(year);
    const m: epoch.Month = @fromBackingInt(@as(u4, @intCast(month)));
    if (mday < 1 or mday > epoch.getDaysInMonth(y, m)) return null;
    if (hour > 23 or minute > 59 or second > 59) return null;
    var days: i128 = 0;
    var yi: epoch.Year = 1970;
    while (yi < y) : (yi += 1) days += epoch.getDaysInYear(yi);
    var mi: u4 = 1;
    while (mi < month) : (mi += 1) days += epoch.getDaysInMonth(y, @fromBackingInt(mi));
    days += @as(i128, @intCast(mday)) - 1;
    const local_s: i128 = ((days * 24 + hour) * 60 + minute) * 60 + second;
    const ns: i128 = (local_s - offset_s) * std.time.ns_per_s + frac_ns;
    if (ns < 0) return null;
    return std.math.cast(i64, ns);
}

/// The number written in `s`, of ASCII digits only.
fn digits(s: []const u8) ?u64 {
    if (s.len == 0 or s.len > 19) return null;
    var n: u64 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return null;
        n = n * 10 + (ch - '0');
    }
    return n;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const json = @import("io").json;

test "a time as the record writes it, and its shorter forms, read to the same instant" {
    const t: i64 = 1_764_357_641_123_456_789;
    try testing.expectEqual(@as(?i64, t), parse("2025-11-28T19:20:41.123456789Z"));
    try testing.expectEqual(@as(?i64, t - 123_456_789), parse("2025-11-28T19:20:41Z"));
    try testing.expectEqual(@as(?i64, t - 23_456_789), parse("2025-11-28T19:20:41.1Z"));
    try testing.expectEqual(@as(?i64, t - 456_789), parse("2025-11-28t19:20:41.123z"));
    // An offset is taken away to give UTC.
    try testing.expectEqual(@as(?i64, t), parse("2025-11-28T20:20:41.123456789+01:00"));
    try testing.expectEqual(@as(?i64, t), parse("2025-11-28T14:50:41.123456789-04:30"));
    try testing.expectEqual(@as(?i64, 0), parse("1970-01-01T00:00:00Z"));
    try testing.expectEqual(@as(?i64, std.math.maxInt(i64)), parse("2262-04-11T23:47:16.854775807Z"));
}

test "a text that is no real instant of the calendar is refused, never a panic" {
    for ([_][]const u8{
        "",                          "2025-11-28",                      "2025-11-28T19:20:41",
        "2025-11-28T19:20:41.Z",     "2025-11-28T19:20:41.1234567890Z", "2025-11-28T19:20:41+0100",
        "2025-11-28T19:20:41+24:00", "2025-11-28T19:20:41+01:60",       "2025-11-28T19:20:41Zjunk",
        "2025-02-29T00:00:00Z",      "2025-13-01T00:00:00Z",            "2025-00-01T00:00:00Z",
        "2025-01-01T24:00:00Z",      "2025-01-01T00:60:00Z",            "2025-01-01T00:00:60Z",
        "1969-12-31T23:59:59Z",      "1970-01-01T00:30:00+01:00",       "2262-04-11T23:47:16.854775808Z",
        "9999-12-31T23:59:59Z",      "+202-01-01T00:00:00Z",            "2025-01-01 00:00:00Z",
        "2025-01-01T00:00:00.-1Z",   "2025-01-01T00:00:00 Z",           "2025-01-01T0 :00:00Z",
    }) |bad| {
        if (parse(bad)) |got| {
            std.debug.print("{s} read as {d}\n", .{ bad, got });
            return error.TestUnexpectedResult;
        }
    }
}

test "every time the record writes reads back to itself" {
    var buf: [30]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(5);
    for (0..2000) |_| {
        const t = prng.random().intRangeAtMost(i64, 0, std.math.maxInt(i64));
        try testing.expectEqual(@as(?i64, t), parse(json.rfc3339(&buf, t)));
    }
}
