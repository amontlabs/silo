//! The opener: what it is asked to run, when it refuses, and the real `fork` and `execve`.

const std = @import("std");
const opener = @import("opener.zig");
const listener = @import("listener.zig");
const lt = @import("listener_test.zig");
const c = std.c;
const testing = std.testing;

const link = "https://auth.example.com/authorize?client_id=a&redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fcb&state=s";

/// A runner that records what it was asked and does nothing.
const Recorder = struct {
    calls: usize = 0,
    path: [64]u8 = undefined,
    path_len: usize = 0,
    args: [4][url_max]u8 = undefined,
    arg_lens: [4]usize = undefined,
    arg_count: usize = 0,
    result: opener.RunError!void = {},

    const url_max = 256;

    fn runner(self: *Recorder) opener.Runner {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: *anyopaque, path: []const u8, args: []const []const u8) opener.RunError!void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        @memcpy(self.path[0..path.len], path);
        self.path_len = path.len;
        self.arg_count = args.len;
        for (args, 0..) |arg, i| {
            @memcpy(self.args[i][0..arg.len], arg);
            self.arg_lens[i] = arg.len;
        }
        return self.result;
    }

    fn argAt(self: *const Recorder, i: usize) []const u8 {
        return self.args[i][0..self.arg_lens[i]];
    }
};

fn openListener(l: *listener.Listener, g: *lt.Guest) !u16 {
    return lt.openFree(l, g, .both_localhost, "/cb", "s");
}

/// The link whose redirect is the port `openListener` bound.
fn linkOn(buf: []u8, port: u16) []const u8 {
    return std.fmt.bufPrint(buf, "https://auth.example.com/authorize?client_id=a&redirect_uri=http%3A%2F%2Flocalhost%3A{d}%2Fcb&state=s", .{port}) catch "";
}

test "the browser is opened with `open -- <link>`, the link one argument" {
    var l: listener.Listener = .{};
    var g: lt.Guest = .{};
    const port = try openListener(&l, &g);
    defer l.close();
    var rec: Recorder = .{};
    var buf: [256]u8 = undefined;
    const text = linkOn(&buf, port);
    try opener.openLink(text, &l, rec.runner());
    try testing.expectEqual(@as(usize, 1), rec.calls);
    try testing.expectEqualStrings("/usr/bin/open", rec.path[0..rec.path_len]);
    try testing.expectEqual(@as(usize, 2), rec.arg_count);
    try testing.expectEqualStrings("--", rec.argAt(0));
    try testing.expectEqualStrings(text, rec.argAt(1));
}

test "BindFirst: nothing is opened while the port is not bound" {
    var l: listener.Listener = .{};
    var rec: Recorder = .{};
    try testing.expectError(error.NotBound, opener.openLink(link, &l, rec.runner()));
    var g: lt.Guest = .{};
    const port = try openListener(&l, &g);
    l.close();
    var buf: [256]u8 = undefined;
    try testing.expectError(error.NotBound, opener.openLink(linkOn(&buf, port), &l, rec.runner()));
    try testing.expectEqual(@as(usize, 0), rec.calls);
}

test "a listener bound for another redirect is not the listener of the link" {
    var l: listener.Listener = .{};
    var g: lt.Guest = .{};
    const port = try openListener(&l, &g);
    defer l.close();
    var rec: Recorder = .{};
    var buf: [320]u8 = undefined;
    const other_port = if (port == 65535) port - 1 else port + 1;
    const mismatches = [_][]const u8{
        // Another port, as a caller that mixed up its two sign-ins would pass.
        linkOn(&buf, other_port),
        "https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fcb&state=s",
    };
    for (mismatches) |text| try testing.expectError(error.LinkMismatch, opener.openLink(text, &l, rec.runner()));
    var path_buf: [320]u8 = undefined;
    const other_path = std.fmt.bufPrint(&path_buf, "https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A{d}%2Fother&state=s", .{port}) catch "";
    try testing.expectError(error.LinkMismatch, opener.openLink(other_path, &l, rec.runner()));
    var state_buf: [320]u8 = undefined;
    const other_state = std.fmt.bufPrint(&state_buf, "https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A{d}%2Fcb&state=other", .{port}) catch "";
    try testing.expectError(error.LinkMismatch, opener.openLink(other_state, &l, rec.runner()));
    var family_buf: [320]u8 = undefined;
    const other_family = std.fmt.bufPrint(&family_buf, "https://auth.example.com/a?redirect_uri=http%3A%2F%2F127.0.0.1%3A{d}%2Fcb&state=s", .{port}) catch "";
    try testing.expectError(error.LinkMismatch, opener.openLink(other_family, &l, rec.runner()));
    var none_buf: [320]u8 = undefined;
    const no_state = std.fmt.bufPrint(&none_buf, "https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A{d}%2Fcb", .{port}) catch "";
    try testing.expectError(error.LinkMismatch, opener.openLink(no_state, &l, rec.runner()));
    try testing.expectEqual(@as(usize, 0), rec.calls);
    // The link of the port itself is opened.
    try opener.openLink(linkOn(&buf, port), &l, rec.runner());
    try testing.expectEqual(@as(usize, 1), rec.calls);
}

test "a link that is not https to a public host is not opened" {
    var l: listener.Listener = .{};
    var g: lt.Guest = .{};
    _ = try openListener(&l, &g);
    defer l.close();
    var rec: Recorder = .{};
    const refused = [_][]const u8{
        "",
        "http://auth.example.com/",
        "https://192.168.1.1/apply.cgi?x=1",
        "https://localhost/",
        "https://user@auth.example.com/",
        "https://auth.example.com/\nx",
        "-n",
        "--help",
        "file:///etc/passwd",
        "https://auth.example.com/#frag",
    };
    for (refused) |text| try testing.expectError(error.LinkRefused, opener.openLink(text, &l, rec.runner()));
    try testing.expectEqual(@as(usize, 0), rec.calls);
}

test "a program that fails or times out is an open that failed" {
    var l: listener.Listener = .{};
    var g: lt.Guest = .{};
    const port = try openListener(&l, &g);
    defer l.close();
    var buf: [256]u8 = undefined;
    const text = linkOn(&buf, port);
    var rec: Recorder = .{ .result = error.Failed };
    try testing.expectError(error.OpenFailed, opener.openLink(text, &l, rec.runner()));
    rec.result = error.TimedOut;
    try testing.expectError(error.OpenFailed, opener.openLink(text, &l, rec.runner()));
    try testing.expectEqual(@as(usize, 2), rec.calls);
}

fn runReal(exec: *opener.Exec, path: []const u8, args: []const []const u8) opener.RunError!void {
    const runner = exec.runner();
    return runner.run(runner.ctx, path, args);
}

test "the real runner: exit codes, a missing program, a program that hangs" {
    var exec: opener.Exec = .{ .timeout_ms = 5000 };
    try runReal(&exec, "/usr/bin/true", &.{});
    try testing.expectError(error.Failed, runReal(&exec, "/usr/bin/false", &.{}));
    try testing.expectError(error.Failed, runReal(&exec, "/usr/bin/does-not-exist-silo", &.{ "--", link }));
    var hung: opener.Exec = .{ .timeout_ms = 150 };
    try testing.expectError(error.TimedOut, runReal(&hung, "/bin/sleep", &.{"30"}));
}

test "the real runner passes every argument as it is, with no shell" {
    var exec: opener.Exec = .{ .timeout_ms = 5000 };
    const hostile = "https://example.com/?a=$(touch /tmp/silo-x);b=`id`&c='\"|;&&x";
    // The shell started here is the program under test's check: it sees each argument whole.
    try runReal(&exec, "/bin/sh", &.{ "-c", "[ \"$0\" = \"$1\" ] && [ \"$2\" = '--' ]", hostile, hostile, "--" });
    try testing.expectError(error.Failed, runReal(&exec, "/bin/sh", &.{ "-c", "[ \"$0\" = \"$1\" ]", hostile, "other" }));
    // A string with a zero byte is two strings to the system: it is not run.
    try testing.expectError(error.Failed, runReal(&exec, "/usr/bin/true", &.{"a\x00b"}));
}

test "the real runner gives the program no descriptor of ours, no environment, and /dev/null" {
    var exec: opener.Exec = .{ .timeout_ms = 5000 };
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    // The pipe is open here, with no close-on-exec: the child closes it.
    var gone_buf: [96]u8 = undefined;
    const gone = std.fmt.bufPrint(&gone_buf, "[ ! -e /dev/fd/{d} ]", .{fds[1]}) catch "";
    // The control: the check sees a descriptor that is open (its standard output).
    try runReal(&exec, "/bin/sh", &.{ "-c", "[ -e /dev/fd/1 ]" });
    try runReal(&exec, "/bin/sh", &.{ "-c", gone });
    // Nothing of our environment.
    try runReal(&exec, "/bin/sh", &.{ "-c", "[ -z \"$HOME\" ] && [ -z \"$USER\" ]" });
    // Nothing to read on standard input.
    try runReal(&exec, "/bin/sh", &.{ "-c", "if read x; then exit 1; fi" });
}

test "the real runner leaves no descriptor open, whatever its number or the soft limit" {
    // A descriptor above the soft limit the process has by the time it starts the program: a
    // loop up to the limit never reaches it.
    const high: c.fd_t = 200;
    var saved: c.rlimit = undefined;
    try testing.expectEqual(@as(c_int, 0), c.getrlimit(.NOFILE, &saved));
    try testing.expect(saved.cur > high + 20);
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    try testing.expectEqual(high, c.dup2(fds[1], high));
    defer _ = c.close(high);
    var lowered = saved;
    lowered.cur = 100;
    try testing.expectEqual(@as(c_int, 0), c.setrlimit(.NOFILE, &lowered));
    defer _ = c.setrlimit(.NOFILE, &saved);
    var exec: opener.Exec = .{ .timeout_ms = 5000 };
    try runReal(&exec, "/bin/sh", &.{ "-c", "[ ! -e /dev/fd/200 ]" });
}
