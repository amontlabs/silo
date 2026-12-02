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

fn openListener(l: *listener.Listener, g: *lt.Guest) !void {
    _ = try lt.openFree(l, g, .both_localhost, "/cb", "s");
}

test "the browser is opened with `open -- <link>`, the link one argument" {
    var l: listener.Listener = .{};
    var g: lt.Guest = .{};
    try openListener(&l, &g);
    defer l.close();
    var rec: Recorder = .{};
    try opener.openLink(link, &l, rec.runner());
    try testing.expectEqual(@as(usize, 1), rec.calls);
    try testing.expectEqualStrings("/usr/bin/open", rec.path[0..rec.path_len]);
    try testing.expectEqual(@as(usize, 2), rec.arg_count);
    try testing.expectEqualStrings("--", rec.argAt(0));
    try testing.expectEqualStrings(link, rec.argAt(1));
}

test "BindFirst: nothing is opened while the port is not bound" {
    var l: listener.Listener = .{};
    var rec: Recorder = .{};
    try testing.expectError(error.NotBound, opener.openLink(link, &l, rec.runner()));
    var g: lt.Guest = .{};
    try openListener(&l, &g);
    l.close();
    try testing.expectError(error.NotBound, opener.openLink(link, &l, rec.runner()));
    try testing.expectEqual(@as(usize, 0), rec.calls);
}

test "a link that is not https to a public host is not opened" {
    var l: listener.Listener = .{};
    var g: lt.Guest = .{};
    try openListener(&l, &g);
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
    try openListener(&l, &g);
    defer l.close();
    var rec: Recorder = .{ .result = error.Failed };
    try testing.expectError(error.OpenFailed, opener.openLink(link, &l, rec.runner()));
    rec.result = error.TimedOut;
    try testing.expectError(error.OpenFailed, opener.openLink(link, &l, rec.runner()));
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
