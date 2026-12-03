//! Each helper is a launchd job of the user's GUI domain, one label per computer
//! (`computers-linux-main-on-a-mac`, rules 7, 11, 12 and 13, A7):
//!
//! - `RunAtLoad`: launchd starts the helper once the job is bootstrapped;
//! - no `KeepAlive`: a helper that ends is never started again by launchd, so a generation runs
//!   at most once;
//! - `AbandonProcessGroup` false, written out: when the helper ends, launchd ends every process
//!   left in its process group. gvproxy stays in that group (no `setsid`), so it ends with its
//!   helper. The engine's and the recorder's jobs set it true; helper jobs must not copy them.
//!
//! The label holds the computer's random id, so no history ever repeats it. The engine proves a
//! helper gone by its lock, never by `bootout` returning, and bootstraps a job only when
//! `launchctl print` finds none of that label. A kill goes to the job by its label
//! (`launchctl kill`), never to a pid that may have been given to another process since.

const std = @import("std");
const lease = @import("lease.zig");

/// Every helper's label starts with this; the computer's id follows as 16 hex digits.
pub const label_prefix = "dev.silo.helper.";
pub const label_len = label_prefix.len + 16;

/// The label of computer `id`'s helper job.
pub fn label(buf: *[label_len]u8, id: u64) []const u8 {
    buf[0..label_prefix.len].* = label_prefix.*;
    lease.hex16(buf[label_prefix.len..][0..16], id);
    return buf;
}

/// The computer id a label names, or null for a label that is not a helper's. A start lists
/// launchd's jobs with it, to see which computers still have one.
pub fn idOfLabel(l: []const u8) ?u64 {
    if (l.len != label_len or !std.mem.startsWith(u8, l, label_prefix)) return null;
    var id: u64 = 0;
    for (l[label_prefix.len..]) |b| {
        const d: u64 = switch (b) {
            '0'...'9' => b - '0',
            'a'...'f' => b - 'a' + 10,
            else => return null,
        };
        id = id * 16 + d;
    }
    return if (id == 0) null else id;
}

pub const Job = struct {
    /// The computer's id, which names the label.
    computer: u64,
    /// The helper program and its arguments, the program first.
    argv: []const []const u8,
    /// Where the helper's standard output and error go: its own log, never the engine's.
    log_path: []const u8,
};

pub const PlistError = error{ NoProgram, BadText, WriteFailed };

/// Writes the job's property list.
pub fn plist(w: *std.Io.Writer, job: Job) PlistError!void {
    if (job.argv.len == 0) return error.NoProgram;
    var buf: [label_len]u8 = undefined;
    const l = label(&buf, job.computer);
    try out(w, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
        "<plist version=\"1.0\">\n<dict>\n\t<key>Label</key>\n\t<string>");
    try text(w, l);
    try out(w, "</string>\n\t<key>ProgramArguments</key>\n\t<array>\n");
    for (job.argv) |a| {
        try out(w, "\t\t<string>");
        try text(w, a);
        try out(w, "</string>\n");
    }
    try out(w, "\t</array>\n\t<key>RunAtLoad</key>\n\t<true/>\n\t<key>KeepAlive</key>\n\t<false/>\n");
    // Left false on purpose, and written so that no default can change it: launchd ends gvproxy
    // with its helper.
    try out(w, "\t<key>AbandonProcessGroup</key>\n\t<false/>\n");
    try out(w, "\t<key>StandardOutPath</key>\n\t<string>");
    try text(w, job.log_path);
    try out(w, "</string>\n\t<key>StandardErrorPath</key>\n\t<string>");
    try text(w, job.log_path);
    try out(w, "</string>\n</dict>\n</plist>\n");
}

fn out(w: *std.Io.Writer, s: []const u8) PlistError!void {
    w.writeAll(s) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
    };
}

/// Writes `s` as XML text. Text that is not UTF-8, or holds a control character, has no place
/// in a plist's string and is refused before any of it is written.
fn text(w: *std.Io.Writer, s: []const u8) PlistError!void {
    if (!std.unicode.utf8ValidateSlice(s)) return error.BadText;
    for (s) |b| {
        switch (b) {
            '&' => try out(w, "&amp;"),
            '<' => try out(w, "&lt;"),
            '>' => try out(w, "&gt;"),
            '"' => try out(w, "&quot;"),
            0...0x1f, 0x7f => return error.BadText,
            else => try out(w, &.{b}),
        }
    }
}

/// The launchctl program.
pub const launchctl = "/bin/launchctl";

/// `gui/<uid>`, the domain of the user's jobs.
pub fn domain(buf: []u8, uid: u32) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "gui/{d}", .{uid});
}

/// `gui/<uid>/<label>`, the service of computer `id`.
pub fn service(buf: []u8, uid: u32, id: u64) error{NoSpaceLeft}![]const u8 {
    var lb: [label_len]u8 = undefined;
    return std.fmt.bufPrint(buf, "gui/{d}/{s}", .{ uid, label(&lb, id) });
}

/// What the engine asks launchctl, each with its arguments after the program.
pub const Command = enum {
    /// Loads the job from its plist: launchd starts the helper (`RunAtLoad`). Only when `print`
    /// finds no job of the label, and only once the lease naming the new generation is flushed.
    bootstrap,
    /// Unloads the job, ending its process group. Never proof that the helper is gone.
    bootout,
    /// Whether launchd still knows the job: exit 0 when it does.
    print,
    /// SIGKILL to the job's process, by its label: only for a helper wanted gone, once its
    /// deadline passed.
    kill,
};

/// The arguments of `cmd` for computer `id`: `argv` gets the program and its arguments, built in
/// `buf`.
pub fn argvOf(cmd: Command, uid: u32, id: u64, plist_path: []const u8, buf: []u8, argv: *[5][]const u8) error{NoSpaceLeft}![]const []const u8 {
    argv[0] = launchctl;
    switch (cmd) {
        .bootstrap => {
            argv[1] = "bootstrap";
            argv[2] = try domain(buf, uid);
            argv[3] = plist_path;
            return argv[0..4];
        },
        .bootout => {
            argv[1] = "bootout";
            argv[2] = try service(buf, uid, id);
            return argv[0..3];
        },
        .print => {
            argv[1] = "print";
            argv[2] = try service(buf, uid, id);
            return argv[0..3];
        },
        .kill => {
            argv[1] = "kill";
            argv[2] = "SIGKILL";
            argv[3] = try service(buf, uid, id);
            return argv[0..4];
        },
    }
}

/// What `launchctl print`'s exit status says of the job: found on 0, gone on 113 (launchd's
/// "could not find service"), and unknown otherwise, which proves nothing.
pub const Found = enum { found, gone, unknown };

pub fn foundOf(exit_status: u8) Found {
    return switch (exit_status) {
        0 => .found,
        113 => .gone,
        else => .unknown,
    };
}

const testing = std.testing;

test "a helper's plist runs at load, is never kept alive, and keeps its process group" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try plist(&w, .{ .computer = 0xabc, .argv = &.{ "/Applications/Silo.app/Contents/MacOS/silo-helper", "--computer", "a&b<c>" }, .log_path = "/x/helper.log" });
    const p = w.buffered();
    try testing.expect(std.mem.indexOf(u8, p, "<key>Label</key>\n\t<string>dev.silo.helper.0000000000000abc</string>") != null);
    try testing.expect(std.mem.indexOf(u8, p, "<key>RunAtLoad</key>\n\t<true/>") != null);
    try testing.expect(std.mem.indexOf(u8, p, "<key>KeepAlive</key>\n\t<false/>") != null);
    try testing.expect(std.mem.indexOf(u8, p, "<key>AbandonProcessGroup</key>\n\t<false/>") != null);
    try testing.expect(std.mem.indexOf(u8, p, "<key>AbandonProcessGroup</key>\n\t<true/>") == null);
    try testing.expect(std.mem.indexOf(u8, p, "a&amp;b&lt;c&gt;") != null);
    var w2: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.BadText, plist(&w2, .{ .computer = 1, .argv = &.{"a\nb"}, .log_path = "l" }));
    try testing.expectError(error.NoProgram, plist(&w2, .{ .computer = 1, .argv = &.{}, .log_path = "l" }));
}

test "a label names one computer, and reads back only as a helper's" {
    var buf: [label_len]u8 = undefined;
    const l = label(&buf, 0xdead_beef_0000_0001);
    try testing.expectEqualStrings("dev.silo.helper.deadbeef00000001", l);
    try testing.expectEqual(@as(?u64, 0xdead_beef_0000_0001), idOfLabel(l));
    try testing.expectEqual(@as(?u64, null), idOfLabel("dev.silo.engine"));
    try testing.expectEqual(@as(?u64, null), idOfLabel("dev.silo.helper.DEADBEEF00000001"));
    try testing.expectEqual(@as(?u64, null), idOfLabel("dev.silo.helper.0000000000000000"));
    var other: [label_len]u8 = undefined;
    try testing.expect(!std.mem.eql(u8, l, label(&other, 0xdead_beef_0000_0002)));
}

test "launchctl is asked by label, and a kill names the job, never a pid" {
    var buf: [64]u8 = undefined;
    var argv: [5][]const u8 = undefined;
    const kill = try argvOf(.kill, 501, 7, "", &buf, &argv);
    try testing.expectEqual(@as(usize, 4), kill.len);
    try testing.expectEqualStrings("SIGKILL", kill[2]);
    try testing.expectEqualStrings("gui/501/dev.silo.helper.0000000000000007", kill[3]);
    var buf2: [64]u8 = undefined;
    var argv2: [5][]const u8 = undefined;
    const boot = try argvOf(.bootstrap, 501, 7, "/p.plist", &buf2, &argv2);
    try testing.expectEqualStrings("gui/501", boot[2]);
    try testing.expectEqualStrings("/p.plist", boot[3]);
    try testing.expect(foundOf(0) == .found);
    try testing.expect(foundOf(113) == .gone);
    try testing.expect(foundOf(1) == .unknown);
}

test "text that is not UTF-8 is refused before it reaches a plist" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.BadText, plist(&w, .{ .computer = 1, .argv = &.{"/a\xff\xfe"}, .log_path = "l" }));
    var w2: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.BadText, plist(&w2, .{ .computer = 1, .argv = &.{"/a"}, .log_path = "\xc0\xaf" }));
    var w3: std.Io.Writer = .fixed(&buf);
    try plist(&w3, .{ .computer = 1, .argv = &.{"/Users/é/silo-helper"}, .log_path = "l" });
}
