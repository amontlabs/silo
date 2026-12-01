//! `silo-engine`: Silo's engine as a program of its own (`engine-own-program`). It runs the core,
//! the server of its clients and the recorder, in one process, until it is told to stop.
//!
//! ```
//! silo-engine [--data <dir>]
//! ```
//!
//! The data directory is `--data`, else `$SILO_DATA`, else `~/Library/Application Support/Silo`
//! on a Mac and `$XDG_DATA_HOME/silo` or `~/.local/share/silo` on Linux. SIGTERM and SIGINT stop
//! it cleanly. It exits 0 after a clean stop, and otherwise prints the named failure and exits 1.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");

const sys = io.sys;

var running: ?*loop.Engine = null;

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    if (running) |e| e.requestStop();
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch |err| switch (err) {
        error.NoSpaceLeft => return,
    };
    sys.writeAll(std.c.STDERR_FILENO, text) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

/// What the command line asks for.
const Args = union(enum) {
    /// Run, on the data directory given with `--data`, or on the default one when null.
    run: ?[]const u8,
    /// `--data` with nothing after it.
    data_without_dir,
    /// An argument the program does not take.
    unknown: []const u8,
};

/// Reads the arguments after the program's name, from `it`, which has `next() ?[]const u8`.
fn parseArgs(it: anytype) Args {
    var data: ?[]const u8 = null;
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--data")) {
            data = it.next() orelse return .data_without_dir;
        } else {
            return .{ .unknown = arg };
        }
    }
    return .{ .run = data };
}

/// Where the environment's variables are read: the process's own, or a test's.
const Env = struct {
    ctx: ?*const anyopaque = null,
    get_fn: *const fn (ctx: ?*const anyopaque, name: [:0]const u8) ?[]const u8,

    fn get(self: Env, name: [:0]const u8) ?[]const u8 {
        return self.get_fn(self.ctx, name);
    }

    const process: Env = .{ .get_fn = processGet };

    fn processGet(_: ?*const anyopaque, name: [:0]const u8) ?[]const u8 {
        return sys.getenv(name);
    }
};

/// The data directory when `--data` is not given: `$SILO_DATA`, else a directory under `$HOME`
/// that depends on the system; none when neither is set. A path too long is a failure, never
/// taken for none.
fn defaultData(buf: *sys.PathBuf, env: Env, darwin: bool) error{NameTooLong}!?[]const u8 {
    if (env.get("SILO_DATA")) |d| return try sys.pathZ(buf, "{s}", .{d});
    const home = env.get("HOME") orelse return null;
    if (darwin) return try sys.pathZ(buf, "{s}/Library/Application Support/Silo", .{home});
    if (env.get("XDG_DATA_HOME")) |x| return try sys.pathZ(buf, "{s}/silo", .{x});
    return try sys.pathZ(buf, "{s}/.local/share/silo", .{home});
}

/// Makes the process safe to hold secrets, before it holds any: it can write no core file.
fn hardenProcess() error{LimitFailed}!void {
    try sys.disableCoreDumps();
}

pub fn main(init: std.process.Init.Minimal) u8 {
    hardenProcess() catch |err| switch (err) {
        error.LimitFailed => {
            say("silo-engine: core dumps could not be turned off", .{});
            return 1;
        },
    };
    var it = init.args.iterate();
    _ = it.next();
    const given = switch (parseArgs(&it)) {
        .run => |d| d,
        .data_without_dir => {
            say("silo-engine: --data needs a directory", .{});
            return 2;
        },
        .unknown => |arg| {
            say("silo-engine: unknown argument {s}\nusage: silo-engine [--data <dir>]", .{arg});
            return 2;
        },
    };
    var data_buf: sys.PathBuf = undefined;
    const found = if (given) |d| d else defaultData(&data_buf, Env.process, sys.is_darwin) catch |err| switch (err) {
        error.NameTooLong => {
            say("silo-engine: the default data directory's path is too long: give --data", .{});
            return 2;
        },
    };
    const dir = found orelse {
        say("silo-engine: no data directory: give --data or set HOME", .{});
        return 2;
    };

    var local: drivers.LocalDriver = .{};
    const gpa = std.heap.c_allocator;
    const engine = loop.Engine.start(gpa, .{ .data = dir, .driver = local.driver() }) catch |err| {
        say("silo-engine: {s}", .{failureName(err)});
        return 1;
    };
    running = engine;
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);
    act.handler = .{ .handler = std.posix.SIG.IGN };
    std.posix.sigaction(.PIPE, &act, null);

    say("silo-engine: running, data at {s}", .{dir});
    const result = engine.run();
    running = null;
    if (result) |_| {
        engine.deinit(.clean);
        return 0;
    } else |err| {
        say("silo-engine: {s}", .{failureName(err)});
        engine.deinit(.crash);
        return 1;
    }
}

/// Every failure the engine stops with, at start or while it runs.
const Failure = loop.StartError || loop.RunError;

/// The named failure, as the protocol and the plan name it. Every failure has its name: one
/// added to the engine does not compile until it is named here.
fn failureName(err: Failure) []const u8 {
    return switch (err) {
        error.InsecurePermissions => "insecure_permissions",
        error.SocketPathTooLong => "socket_path_too_long",
        error.EngineAlreadyRunning => "engine_already_running",
        error.WriteFailed => "write_failed",
        error.ReadFailed => "read_failed",
        error.NameTooLong => "name_too_long",
        error.StateDamaged => "state_damaged",
        error.LogDamaged => "log_damaged",
        // A record that does not read on start: damage the recorder found.
        error.Damaged => "record_damaged",
        error.RecordAheadOfEngine => "record_ahead_of_engine",
        error.VersionUnsupported => "version_unsupported",
        error.CountersExhausted => "counters_exhausted",
        error.OutOfMemory => "out_of_memory",
        error.ClockFailed => "clock_failed",
        error.EntropyFailed => "entropy_failed",
        error.ListenFailed => "listen_failed",
        error.OpenFailed => "open_failed",
        error.WaitFailed => "wait_failed",
        error.Crashed => "crashed",
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// The arguments of a test, as the process's iterator hands them out.
const ArgList = struct {
    args: []const []const u8,
    at: usize = 0,

    fn next(self: *ArgList) ?[]const u8 {
        if (self.at == self.args.len) return null;
        defer self.at += 1;
        return self.args[self.at];
    }
};

fn parsed(args: []const []const u8) Args {
    var list: ArgList = .{ .args = args };
    return parseArgs(&list);
}

test "the arguments: --data and its directory, nothing, a missing directory, an unknown one" {
    try testing.expectEqualDeep(Args{ .run = null }, parsed(&.{}));
    try testing.expectEqualDeep(Args{ .run = "/d" }, parsed(&.{ "--data", "/d" }));
    // The last `--data` given wins.
    try testing.expectEqualDeep(Args{ .run = "/e" }, parsed(&.{ "--data", "/d", "--data", "/e" }));
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{"--data"}));
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--data", "/d", "--data" }));
    try testing.expectEqualDeep(Args{ .unknown = "--verbose" }, parsed(&.{"--verbose"}));
    try testing.expectEqualDeep(Args{ .unknown = "/d" }, parsed(&.{"/d"}));
    try testing.expectEqualDeep(Args{ .unknown = "-x" }, parsed(&.{ "--data", "/d", "-x" }));
}

/// An environment of a test: names and their values.
const TestEnv = struct {
    pairs: []const [2][]const u8,

    fn env(self: *const TestEnv) Env {
        return .{ .ctx = self, .get_fn = get };
    }

    fn get(ctx: ?*const anyopaque, name: [:0]const u8) ?[]const u8 {
        const self: *const TestEnv = @ptrCast(@alignCast(ctx.?));
        for (self.pairs) |p| {
            if (std.mem.eql(u8, p[0], name)) return p[1];
        }
        return null;
    }
};

fn expectDefault(want: ?[]const u8, pairs: []const [2][]const u8, darwin: bool) !void {
    var buf: sys.PathBuf = undefined;
    const e: TestEnv = .{ .pairs = pairs };
    const got = try defaultData(&buf, e.env(), darwin);
    if (want) |w| try testing.expectEqualStrings(w, got.?) else try testing.expectEqual(@as(?[]const u8, null), got);
}

test "the default data directory: SILO_DATA, then HOME by system, then XDG_DATA_HOME on Linux" {
    for ([_]bool{ true, false }) |darwin| {
        try expectDefault("/s", &.{ .{ "SILO_DATA", "/s" }, .{ "HOME", "/h" }, .{ "XDG_DATA_HOME", "/x" } }, darwin);
        // No SILO_DATA and no HOME: none, and the program says so.
        try expectDefault(null, &.{}, darwin);
        try expectDefault(null, &.{.{ "XDG_DATA_HOME", "/x" }}, darwin);
    }
    try expectDefault("/h/Library/Application Support/Silo", &.{ .{ "HOME", "/h" }, .{ "XDG_DATA_HOME", "/x" } }, true);
    try expectDefault("/x/silo", &.{ .{ "HOME", "/h" }, .{ "XDG_DATA_HOME", "/x" } }, false);
    try expectDefault("/h/.local/share/silo", &.{.{ "HOME", "/h" }}, false);
    // A path too long is a failure, never taken for no directory.
    const long: [sys.path_max]u8 = @splat('a');
    var buf: sys.PathBuf = undefined;
    const e: TestEnv = .{ .pairs = &.{.{ "HOME", &long }} };
    try testing.expectError(error.NameTooLong, defaultData(&buf, e.env(), true));
}

test "the engine's process can write no core file, nor raise its limit to write one" {
    try hardenProcess();
    var limit: std.c.rlimit = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.getrlimit(.CORE, &limit));
    if (limit.cur != 0 or limit.max != 0) {
        std.debug.print("a core file of up to {d} bytes, and a limit raised up to {d}\n", .{ limit.cur, limit.max });
        return error.TestUnexpectedResult;
    }
    // On Linux a core pattern that pipes the core to a program ignores the limit: the process
    // must not be dumpable.
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const dumpable = linux.prctl(@backingInt(linux.PR.GET_DUMPABLE), 0, 0, 0, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(dumpable));
        if (dumpable != 0) {
            std.debug.print("the process is dumpable: {d}\n", .{dumpable});
            return error.TestUnexpectedResult;
        }
    }
}

test "every failure the engine stops with has a name of its own" {
    const errors = @typeInfo(Failure).error_set.error_names.?;
    var names: [errors.len][]const u8 = undefined;
    inline for (errors, 0..) |e, i| {
        const name = failureName(@field(Failure, e));
        names[i] = name;
        try testing.expect(name.len > 0);
        for (name) |ch| try testing.expect(std.ascii.isLower(ch) or ch == '_');
        for (names[0..i]) |other| {
            if (std.mem.eql(u8, other, name)) {
                std.debug.print("two failures are named {s}\n", .{name});
                return error.TestUnexpectedResult;
            }
        }
    }
    try testing.expectEqualStrings("wait_failed", failureName(error.WaitFailed));
    try testing.expectEqualStrings("clock_failed", failureName(error.ClockFailed));
    try testing.expectEqualStrings("record_damaged", failureName(error.Damaged));
}
