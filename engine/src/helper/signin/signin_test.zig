//! A sign-in from its link to its end: the order of its steps, and what each failure leaves.

const std = @import("std");
const signin = @import("signin.zig");
const lt = @import("listener_test.zig");
const c = std.c;
const testing = std.testing;

/// The browser of the test: it checks, at the moment it is sent the link, that the port is
/// already held and no program can take it.
const Browser = struct {
    calls: usize = 0,
    port: u16 = 0,
    port_held: bool = false,
    rival_could_bind: bool = true,
    link_given: [256]u8 = undefined,
    link_len: usize = 0,
    result: signin.opener.RunError!void = {},

    fn runner(self: *Browser) signin.opener.Runner {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: *anyopaque, path: []const u8, args: []const []const u8) signin.opener.RunError!void {
        const self: *Browser = @ptrCast(@alignCast(ctx));
        _ = path;
        self.calls += 1;
        self.rival_could_bind = lt.rivalCanBind(self.port);
        self.port_held = !self.rival_could_bind;
        @memcpy(self.link_given[0..args[1].len], args[1]);
        self.link_len = args[1].len;
        return self.result;
    }
};

fn linkFor(buf: []u8, port: u16, redirect_host: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "https://auth.example.com/authorize?client_id=a&redirect_uri=http%3A%2F%2F{s}%3A{d}%2Fcb&state=s1", .{ redirect_host, port }) catch "";
}

test "BindFirst: the browser gets the link only once the port is held" {
    var session: signin.Session = .{};
    var guest: lt.Guest = .{};
    const port = try lt.freePort();
    var browser: Browser = .{ .port = port };
    var buf: [512]u8 = undefined;
    const text = linkFor(&buf, port, "localhost");
    try session.begin(text, 5, guest.hooks(), browser.runner());
    defer session.end();
    try testing.expectEqual(@as(usize, 1), browser.calls);
    try testing.expect(browser.port_held);
    try testing.expectEqualStrings(text, browser.link_given[0..browser.link_len]);
    // The browser's answer reaches the guest, through the session.
    const request = std.fmt.bufPrint(&buf, "GET /cb?code=1&state=s1 HTTP/1.1\r\nHost: localhost:{d}\r\n\r\n", .{port}) catch "";
    const fd = try lt.clientSocket(true, port);
    defer _ = c.close(fd);
    try lt.sendAllFd(fd, request);
    var round: usize = 0;
    while (round < 50 and !lt.readable(fd)) : (round += 1) try session.pump(20);
    var bytes: [256]u8 = undefined;
    try testing.expectEqual(@as(u16, 200), try lt.statusOf(bytes[0..lt.readAllFd(fd, &bytes)]));
    try testing.expectEqual(@as(usize, 1), guest.forwards);
    try testing.expectEqual(@as(u32, 5), guest.last_port_id);
}

test "BindFirst: a port that cannot be bound ends the sign-in before the browser has a link" {
    var session: signin.Session = .{};
    var guest: lt.Guest = .{};
    for ([_]bool{ false, true }) |rival_v6| {
        const port = try lt.freePort();
        const rival = lt.rivalBind(rival_v6, port, true, false) orelse return error.TestUnexpectedResult;
        defer _ = c.close(rival);
        var browser: Browser = .{ .port = port };
        var buf: [512]u8 = undefined;
        try testing.expectError(error.BindFailed, session.begin(linkFor(&buf, port, "localhost"), 5, guest.hooks(), browser.runner()));
        try testing.expectEqual(@as(usize, 0), browser.calls);
        try testing.expect(!session.port.isOpen());
    }
}

test "a link that is refused binds nothing and opens nothing" {
    var session: signin.Session = .{};
    var guest: lt.Guest = .{};
    const port = try lt.freePort();
    var browser: Browser = .{ .port = port };
    const refused = [_]struct { anyerror, []const u8 }{
        .{ error.RedirectPortLow, "https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A80%2Fcb" },
        .{ error.RedirectNotLoopback, "https://auth.example.com/a?redirect_uri=http%3A%2F%2Fevil.example%3A5000%2Fcb" },
        .{ error.NotHttps, "http://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fcb" },
        .{ error.NotPublic, "https://192.168.1.1/a?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fcb" },
        .{ error.NoRedirect, "https://auth.example.com/a?state=x" },
    };
    for (refused) |case| {
        try testing.expectError(case[0], session.begin(case[1], 5, guest.hooks(), browser.runner()));
        try testing.expect(!session.port.isOpen());
    }
    try testing.expectEqual(@as(usize, 0), browser.calls);
    try testing.expect(lt.rivalCanBindAfterClose(port));
}

test "an open that fails leaves no port held" {
    var session: signin.Session = .{};
    var guest: lt.Guest = .{};
    const port = try lt.freePort();
    var browser: Browser = .{ .port = port, .result = error.Failed };
    var buf: [512]u8 = undefined;
    try testing.expectError(error.OpenFailed, session.begin(linkFor(&buf, port, "127.0.0.1"), 5, guest.hooks(), browser.runner()));
    try testing.expectEqual(@as(usize, 1), browser.calls);
    try testing.expect(!session.port.isOpen());
    try testing.expect(lt.rivalCanBindAfterClose(port));
    // The sign-in can start again on the same port.
    browser.result = {};
    try session.begin(linkFor(&buf, port, "127.0.0.1"), 6, guest.hooks(), browser.runner());
    session.end();
    try testing.expect(lt.rivalCanBindAfterClose(port));
}

test "a redirect on one address binds that address alone" {
    var session: signin.Session = .{};
    var guest: lt.Guest = .{};
    const port = try lt.freePort();
    var browser: Browser = .{ .port = port };
    var buf: [512]u8 = undefined;
    try session.begin(linkFor(&buf, port, "127.0.0.1"), 5, guest.hooks(), browser.runner());
    defer session.end();
    try testing.expectError(error.ConnectFailed, lt.clientSocket(true, port));
}

test "a begin that is refused leaves the sign-in that is running as it was" {
    var session: signin.Session = .{};
    var guest: lt.Guest = .{};
    const port = try lt.freePort();
    var browser: Browser = .{ .port = port };
    var buf: [512]u8 = undefined;
    try session.begin(linkFor(&buf, port, "localhost"), 5, guest.hooks(), browser.runner());
    defer session.end();
    const second_port = try lt.freePort();
    var other: [512]u8 = undefined;
    // Another link while the first is open, and a link that is no link.
    try testing.expect(std.meta.isError(session.begin(linkFor(&other, second_port, "localhost"), 6, guest.hooks(), browser.runner())));
    try testing.expect(std.meta.isError(session.begin("http://example.com/", 6, guest.hooks(), browser.runner())));
    try testing.expectEqual(port, session.link.port);
    try testing.expectEqualStrings("/cb", session.link.path());
    try testing.expectEqualStrings("s1", session.link.state());
    try testing.expect(session.port.isOpen());
    try testing.expectEqual(@as(usize, 1), browser.calls);
}
