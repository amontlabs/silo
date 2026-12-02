//! The guest's `BROWSER` command: its frame, its refusals and its exit codes.

const std = @import("std");
const browser = @import("browser.zig");
const url = @import("url.zig");
const c = std.c;
const testing = std.testing;

const link = "https://auth.example.com/authorize?client_id=a&redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fcb&state=s";

fn readAvailable(fd: c.fd_t, buf: []u8) usize {
    // The write end is closed by the caller first: the read ends at the end of what was written.
    const rc = c.read(fd, buf.ptr, buf.len);
    if (rc <= 0) return 0;
    return @intCast(rc);
}

test "a frame is SILK, the length, and the link" {
    var buf: [browser.frame_max]u8 = undefined;
    const frame = try browser.encode(&buf, link);
    try testing.expectEqualStrings("SILK", frame[0..4]);
    try testing.expectEqual(@as(u16, link.len), std.mem.readInt(u16, frame[4..6], .big));
    try testing.expectEqualStrings(link, frame[6..]);
    const back = try browser.decode(frame);
    try testing.expectEqualStrings(link, back.link);
    try testing.expectEqual(frame.len, back.used);
}

test "two frames in a row are read one after the other" {
    var buf: [2 * browser.frame_max]u8 = undefined;
    const first = try browser.encode(&buf, link);
    const second = try browser.encode(buf[first.len..], "https://example.com/two");
    const both = buf[0 .. first.len + second.len];
    const one = try browser.decode(both);
    try testing.expectEqualStrings(link, one.link);
    const two = try browser.decode(both[one.used..]);
    try testing.expectEqualStrings("https://example.com/two", two.link);
}

test "a frame that is cut is incomplete at every length, and one that is wrong is refused" {
    var buf: [browser.frame_max]u8 = undefined;
    const frame = try browser.encode(&buf, link);
    for (0..frame.len) |cut| try testing.expectError(error.Incomplete, browser.decode(frame[0..cut]));
    try testing.expectError(error.BadMagic, browser.decode("SILX\x00\x03abc"));
    try testing.expectError(error.BadMagic, browser.decode("X"));
    try testing.expectError(error.BadMagic, browser.decode("GET / HTTP/1.1\r\n"));
    try testing.expectError(error.TooLong, browser.decode("SILK\xff\xff"));
    try testing.expectError(error.TooLong, browser.decode("SILK\x20\x01"));
    // The Mac reads the link again: a frame that carries a link it would not open.
    const bad = [_][]const u8{
        "http://example.com/",
        "https://192.168.1.1/",
        "https://localhost/",
        "https://example.com/\n",
        "https://user@example.com/",
        "",
    };
    for (bad) |text| {
        var raw: [64]u8 = undefined;
        @memcpy(raw[0..4], "SILK");
        std.mem.writeInt(u16, raw[4..6], @intCast(text.len), .big);
        @memcpy(raw[6..][0..text.len], text);
        if (browser.decode(raw[0 .. 6 + text.len])) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "a link over the limit is not framed, and a small buffer is a failure" {
    var buf: [browser.frame_max + 8]u8 = undefined;
    var big: [url.link_len_max + 1]u8 = undefined;
    @memcpy(big[0..23], "https://example.com/?a=");
    @memset(big[23..], 'a');
    try testing.expectError(error.TooLong, browser.encode(&buf, &big));
    const edge = try browser.encode(&buf, big[0..url.link_len_max]);
    try testing.expectEqual(browser.frame_max, edge.len);
    var small: [10]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, browser.encode(&small, link));
    try testing.expectError(error.NotHttps, browser.encode(&buf, "http://example.com/"));
}

test "the command writes one frame for one good link" {
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    try testing.expectEqual(browser.Outcome.sent, browser.run(&.{link}, fds[1]));
    _ = c.close(fds[1]);
    var bytes: [browser.frame_max]u8 = undefined;
    const n = readAvailable(fds[0], &bytes);
    const decoded = try browser.decode(bytes[0..n]);
    try testing.expectEqualStrings(link, decoded.link);
    try testing.expectEqual(n, decoded.used);
}

test "the command writes nothing for a link it refuses, or the wrong arguments" {
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    try testing.expectEqual(browser.Outcome.usage, browser.run(&.{}, fds[1]));
    try testing.expectEqual(browser.Outcome.usage, browser.run(&.{ link, link }, fds[1]));
    try testing.expectEqual(browser.Outcome.refused, browser.run(&.{"http://example.com/"}, fds[1]));
    try testing.expectEqual(browser.Outcome.refused, browser.run(&.{"https://10.0.0.1/x"}, fds[1]));
    try testing.expectEqual(browser.Outcome.refused, browser.run(&.{"https://example.com/\x00"}, fds[1]));
    try testing.expectEqual(browser.Outcome.refused, browser.run(&.{""}, fds[1]));
    try testing.expectEqual(browser.Outcome.refused, browser.run(&.{"--help"}, fds[1]));
    _ = c.close(fds[1]);
    var bytes: [16]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), readAvailable(fds[0], &bytes));
}

test "a descriptor that cannot take the frame is a failure" {
    try testing.expectEqual(browser.Outcome.send_failed, browser.run(&.{link}, -1));
}

test "every outcome has its own exit code, and only sending is 0" {
    const outcomes = [_]browser.Outcome{ .sent, .usage, .refused, .send_failed };
    for (outcomes, 0..) |a, i| {
        for (outcomes[i + 1 ..]) |b| try testing.expect(browser.exitCode(a) != browser.exitCode(b));
        try testing.expectEqual(i == 0, browser.exitCode(a) == 0);
    }
}

/// The disposition a command has when a shell starts it.
fn defaultSigpipe() c.Sigaction {
    var old: c.Sigaction = undefined;
    var default_action = std.mem.zeroes(c.Sigaction);
    default_action.handler = .{ .handler = c.SIG.DFL };
    _ = c.sigaction(c.SIG.PIPE, &default_action, &old);
    return old;
}

test "a peer that has gone is an exit code, not a signal" {
    const before = defaultSigpipe();
    defer _ = c.sigaction(c.SIG.PIPE, &before, null);
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    // Writing to a pipe nobody reads raises SIGPIPE, which ends the process unless it is ignored.
    try testing.expectEqual(browser.Outcome.send_failed, browser.run(&.{link}, fds[1]));
    // And the same again: the command left no handler of ours behind that fails the next write.
    try testing.expectEqual(browser.Outcome.send_failed, browser.run(&.{link}, fds[1]));
}
