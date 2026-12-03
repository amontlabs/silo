//! `secret-values-v2`: a value a host echoes in hex, whatever the case of its digits, and in
//! JavaScript's `\u{...}` escapes, is found in held text, in a reply that streams, and in a
//! compressed reply.

const std = @import("std");
const match = @import("../match.zig");
const redact = @import("../redact.zig");
const escaped = @import("../escaped.zig");
const guard = @import("../guard.zig");
const stored = @import("../stored.zig");

const testing = std.testing;
const gpa = testing.allocator;

const value = "sk-ant-api03-Zq7Yb3kZRf0aN2uVx8";

fn hexOf(comptime case: std.fmt.Case, comptime s: []const u8) [2 * s.len]u8 {
    return std.fmt.bytesToHex(s[0..s.len].*, case);
}

/// The value in hex with every other letter upper case.
fn mixedHex() [2 * value.len]u8 {
    var h = hexOf(.lower, value);
    var letters: usize = 0;
    for (&h) |*ch| {
        if (!std.ascii.isAlphabetic(ch.*)) continue;
        if (letters % 2 == 0) ch.* = std.ascii.toUpper(ch.*);
        letters += 1;
    }
    return h;
}

/// The value written `\u{73}\u{6B}…`, its digits in either case.
fn braces() [value.len * 6]u8 {
    var out: [value.len * 6]u8 = undefined;
    for (value, 0..) |ch, i| {
        _ = std.fmt.bufPrint(out[i * 6 ..][0..6], "\\u{{{X:0>2}}}", .{ch}) catch return out;
    }
    return out;
}

/// The value written `\u{0000073}…`: zeros before the digits, as JavaScript allows any number.
fn zeroBraces() [value.len * 11]u8 {
    var out: [value.len * 11]u8 = undefined;
    for (value, 0..) |ch, i| {
        _ = std.fmt.bufPrint(out[i * 11 ..][0..11], "\\u{{00000{x:0>2}}}", .{ch}) catch return out;
    }
    return out;
}

fn echoes() [7][]const u8 {
    const S = struct {
        const lower = hexOf(.lower, value);
        const upper = hexOf(.upper, value);
        // An odd number of hex digits before the value's: its pairs start one digit in.
        const odd = "f" ++ hexOf(.lower, value);
        const odd3 = "abc" ++ hexOf(.upper, value);
        const even = "ab" ++ hexOf(.lower, value);
        var zeros: [value.len * 11]u8 = undefined;
        var mixed: [2 * value.len]u8 = undefined;
        comptime {
            std.debug.assert(!std.mem.eql(u8, &lower, &upper));
        }
        var brace: [value.len * 6]u8 = undefined;
    };
    S.mixed = mixedHex();
    S.brace = braces();
    S.zeros = zeroBraces();
    return .{ &S.lower, &S.upper, &S.mixed, &S.brace, S.odd, S.odd3, &S.zeros };
}

fn setOf(mode: match.Mode) !match.Set {
    const mask: [value.len]u8 = @splat('*');
    return match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = mode });
}

fn wrapped(echo: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{{\"echo\":\"{s}\",\"n\":1}}", .{echo});
}

test "a value echoed in hex in any case, or in \\u{...} escapes, is replaced in held text" {
    for ([_]match.Mode{ .runs, .whole }) |mode| {
        var set = try setOf(mode);
        defer set.deinit(gpa);
        for (echoes()) |echo| {
            const text = try wrapped(echo);
            defer gpa.free(text);
            var removals: redact.Removals = .{};
            try escaped.redactAll(gpa, &set, text, &removals, .{});
            try testing.expect(removals.count() > 0);
            try testing.expect(std.mem.find(u8, text, echo) == null);
            try testing.expect(std.mem.startsWith(u8, text, "{\"echo\":\""));
            try testing.expect(std.mem.endsWith(u8, text, "\",\"n\":1}"));
        }
    }
}

test "a value echoed in hex or \\u{...} escapes is replaced in a reply that streams, cut anywhere" {
    var set = try setOf(.runs);
    defer set.deinit(gpa);
    for (echoes()) |echo| {
        const text = try wrapped(echo);
        defer gpa.free(text);
        for ([_]usize{ 1, 3, 7, 64 }) |piece| {
            var r = try redact.Redactor.init(gpa, &set, 64);
            defer r.deinit(gpa);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            var at: usize = 0;
            while (at < text.len) {
                const n = @min(piece, text.len - at);
                try r.content(text[at..][0..n]);
                at += n;
                try out.appendSlice(gpa, r.ready());
                r.consume(r.ready().len);
            }
            r.finish();
            try out.appendSlice(gpa, r.ready());
            r.consume(r.ready().len);
            try testing.expectEqual(text.len, out.items.len);
            try testing.expect(std.mem.find(u8, out.items, echo) == null);
            try testing.expect(r.removals.count() > 0);
        }
    }
}

const Null = struct {
    pub fn plain(_: *Null, _: []const u8) void {}
};

test "a compressed reply that echoes a value in hex or \\u{...} escapes is cut" {
    var set = try setOf(.runs);
    defer set.deinit(gpa);
    for (echoes()) |echo| {
        const text = try wrapped(echo);
        defer gpa.free(text);
        const coded = try stored.encode(gpa, .gzip, text);
        defer gpa.free(coded);
        var g = try guard.Guard.init(gpa, &set, .gzip, 1 << 20);
        defer g.deinit(gpa);
        var sink: Null = .{};
        g.content(coded, &sink);
        const verdict = g.finish();
        try testing.expect(switch (verdict) {
            .cut => true,
            .forward, .hold => false,
        });
    }
}

test "hex that is not a value, and a lone digit, pass as they came" {
    var set = try setOf(.runs);
    defer set.deinit(gpa);
    var text = "{\"id\":\"deadbeef0123456789abcdef0123456789abcdef\",\"a\":\"f\"}".*;
    const before = text;
    var removals: redact.Removals = .{};
    try escaped.redactAll(gpa, &set, &text, &removals, .{});
    try testing.expectEqual(@as(u64, 0), removals.count());
    try testing.expectEqualSlices(u8, &before, &text);
}
