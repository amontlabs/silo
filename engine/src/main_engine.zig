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

/// The data directory when `--data` is not given.
fn defaultData(buf: *sys.PathBuf) ?[]const u8 {
    if (sys.getenv("SILO_DATA")) |d| return sys.pathZ(buf, "{s}", .{d}) catch null;
    const home = sys.getenv("HOME") orelse return null;
    if (sys.is_darwin) return sys.pathZ(buf, "{s}/Library/Application Support/Silo", .{home}) catch null;
    if (sys.getenv("XDG_DATA_HOME")) |x| return sys.pathZ(buf, "{s}/silo", .{x}) catch null;
    return sys.pathZ(buf, "{s}/.local/share/silo", .{home}) catch null;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var data: ?[]const u8 = null;
    var it = init.args.iterate();
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--data")) {
            data = it.next() orelse {
                say("silo-engine: --data needs a directory", .{});
                return 2;
            };
        } else {
            say("silo-engine: unknown argument {s}\nusage: silo-engine [--data <dir>]", .{arg});
            return 2;
        }
    }
    var data_buf: sys.PathBuf = undefined;
    const dir = data orelse defaultData(&data_buf) orelse {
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

/// The named failure, as the protocol and the plan name it.
fn failureName(err: anyerror) []const u8 {
    return switch (err) {
        error.InsecurePermissions => "insecure_permissions",
        error.SocketPathTooLong => "socket_path_too_long",
        error.EngineAlreadyRunning => "engine_already_running",
        error.WriteFailed => "write_failed",
        error.StateDamaged => "state_damaged",
        error.LogDamaged => "log_damaged",
        // A record that does not read on start: damage the recorder found.
        error.Damaged => "record_damaged",
        error.RecordAheadOfEngine => "record_ahead_of_engine",
        error.VersionUnsupported => "version_unsupported",
        error.CountersExhausted => "counters_exhausted",
        error.OutOfMemory => "out_of_memory",
        else => @errorName(err),
    };
}
