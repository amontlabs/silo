//! `silo-engine`: Silo's engine as a program of its own (`engine-own-program`). It runs the core,
//! the server of its clients and the recorder, in one process, until it is told to stop.
//!
//! ```
//! silo-engine [--data <dir>] [--keychain-in-memory]
//! ```
//!
//! The values of secrets are kept in the Mac's Keychain. `--keychain-in-memory` keeps them in the
//! engine's memory alone, lost when it stops: for tests, which never reach the Keychain of the
//! Mac they run on.
//!
//! The data directory is `--data`, else `$SILO_DATA`, else `~/Library/Application Support/Silo`
//! on a Mac and `$XDG_DATA_HOME/silo` or `~/.local/share/silo` on Linux; a variable set to nothing
//! counts as not set (`io/default_data.zig`). SIGTERM and SIGINT stop
//! it cleanly. It exits 0 after a clean stop, and otherwise prints the named failure and exits 1.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");

const sys = io.sys;
const default_data = io.default_data;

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
    /// Run, on the data directory given with `--data`, or on the default one when null; with
    /// the values of secrets in memory alone when `--keychain-in-memory` is given.
    run: struct { data: ?[]const u8 = null, keychain_in_memory: bool = false },
    /// `--data` with nothing after it, or a flag in its directory's place.
    data_without_dir,
    /// An argument the program does not take.
    unknown: []const u8,
};

/// Reads the arguments after the program's name, from `it`, which has `next() ?[]const u8`.
fn parseArgs(it: anytype) Args {
    var data: ?[]const u8 = null;
    var in_memory = false;
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--data")) {
            const dir = it.next() orelse return .data_without_dir;
            // A flag in the directory's place is a directory missing: taken as one, it would
            // drop the flag, as `--data --keychain-in-memory` would the Keychain in memory.
            if (std.mem.startsWith(u8, dir, "--")) return .data_without_dir;
            data = dir;
        } else if (std.mem.eql(u8, arg, "--keychain-in-memory")) {
            in_memory = true;
        } else {
            return .{ .unknown = arg };
        }
    }
    return .{ .run = .{ .data = data, .keychain_in_memory = in_memory } };
}

/// Makes the process safe before it opens a file or holds a secret. Descriptors 0, 1 and 2 are
/// open, so no file of the engine takes one of their numbers and receives what it says on
/// standard error. It can write no core file.
fn hardenProcess() error{ OpenFailed, LimitFailed }!void {
    try sys.openStandardFds();
    try sys.disableCoreDumps();
}

pub fn main(init: std.process.Init.Minimal) u8 {
    hardenProcess() catch |err| switch (err) {
        error.OpenFailed => {
            say("silo-engine: standard input, output and error could not be opened", .{});
            return 1;
        },
        error.LimitFailed => {
            say("silo-engine: core dumps could not be turned off", .{});
            return 1;
        },
    };
    var it = init.args.iterate();
    _ = it.next();
    const run = switch (parseArgs(&it)) {
        .run => |r| r,
        .data_without_dir => {
            say("silo-engine: --data needs a directory", .{});
            return 2;
        },
        .unknown => |arg| {
            say("silo-engine: unknown argument {s}\nusage: silo-engine [--data <dir>] [--keychain-in-memory]", .{arg});
            return 2;
        },
    };
    const given = run.data;
    var data_buf: sys.PathBuf = undefined;
    const found = if (given) |d| d else default_data.defaultData(&data_buf, default_data.Env.process, sys.is_darwin) catch |err| switch (err) {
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
    // In memory: null, the engine's own Keychain in its memory.
    const kc: ?*const io.keychain.Keychain = if (run.keychain_in_memory) null else &io.keychain.system;
    const engine = loop.Engine.start(gpa, .{ .data = dir, .driver = local.driver(), .keychain = kc }) catch |err| {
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
        // A record whose files lost lines that the ring of events no longer holds.
        error.RecordLinesLost => "record_lines_lost",
        error.VersionUnsupported => "version_unsupported",
        error.CountersExhausted => "counters_exhausted",
        error.OutOfMemory => "out_of_memory",
        error.ClockFailed => "clock_failed",
        error.EntropyFailed => "entropy_failed",
        error.ListenFailed => "listen_failed",
        error.OpenFailed => "open_failed",
        error.WaitFailed => "wait_failed",
        error.Crashed => "crashed",
        // The data directory was moved or removed while the engine ran.
        error.DataDirectoryGone => "data_directory_gone",
        // The Keychain did not hand back the values of secrets: locked, which a later start may
        // pass, or refused.
        error.KeychainLocked => "keychain_locked",
        error.KeychainUnavailable => "keychain_unavailable",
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

test "the arguments: --data and its directory, nothing, a missing directory, an unknown one, the Keychain in memory" {
    try testing.expectEqualDeep(Args{ .run = .{} }, parsed(&.{}));
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/d" } }, parsed(&.{ "--data", "/d" }));
    // The last `--data` given wins.
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/e" } }, parsed(&.{ "--data", "/d", "--data", "/e" }));
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/d", .keychain_in_memory = true } }, parsed(&.{ "--keychain-in-memory", "--data", "/d" }));
    try testing.expectEqualDeep(Args{ .run = .{ .keychain_in_memory = true } }, parsed(&.{"--keychain-in-memory"}));
    // A flag where the directory should be is no directory: refused, never taken as one, so
    // `--data --keychain-in-memory` cannot run on the Keychain of the Mac.
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--data", "--keychain-in-memory" }));
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--data", "--data", "/d" }));
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--keychain-in-memory", "--data", "--verbose" }));
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{"--data"}));
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--data", "/d", "--data" }));
    try testing.expectEqualDeep(Args{ .unknown = "--verbose" }, parsed(&.{"--verbose"}));
    try testing.expectEqualDeep(Args{ .unknown = "/d" }, parsed(&.{"/d"}));
    try testing.expectEqualDeep(Args{ .unknown = "-x" }, parsed(&.{ "--data", "/d", "-x" }));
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

/// What a child process told with its exit status, after `fork`.
fn exitOf(pid: std.c.pid_t) !u8 {
    var status: c_int = 0;
    try testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    const st: u32 = @bitCast(status);
    try testing.expect(std.c.W.IFEXITED(st));
    return std.c.W.EXITSTATUS(st);
}

test "a file the engine opens never takes descriptor 0, 1 or 2, though it started with them closed" {
    // The engine's first files, its lock and its log, are regular files in a directory of its
    // own: so is the file each child opens here.
    var bytes: [8]u8 = undefined;
    try sys.randomBytes(&bytes);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "/tmp/silo-fds-{x}", .{std.mem.readInt(u64, &bytes, .little)});
    try sys.mkdirPrivate(dir);
    defer sys.rmdir(dir) catch |err| switch (err) {
        error.WriteFailed => @panic("the test directory cannot be removed"),
    };
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/lock", .{dir});
    defer sys.unlink(file) catch |err| switch (err) {
        error.WriteFailed => @panic("the test file cannot be removed"),
    };
    const fd_none = sys.open(file, .read_write_create) catch |err| return err;
    sys.close(fd_none);

    // Each standard descriptor closed alone, two, all three, and none. A child exits with the
    // number its file took, or with 100 and up for what went wrong first.
    const cases = [_][]const sys.Fd{ &.{}, &.{0}, &.{1}, &.{2}, &.{ 1, 2 }, &.{ 0, 1, 2 } };
    for (cases) |closed| {
        const pid = std.c.fork();
        try testing.expect(pid >= 0);
        if (pid == 0) {
            // With nothing closed, the file must take the number it takes before any hardening:
            // a descriptor opened for nothing would push it up.
            var before: sys.Fd = -1;
            if (closed.len == 0) {
                before = sys.open(file, .read) catch std.c._exit(110);
                sys.close(before);
            }
            for (closed) |fd| _ = std.c.close(fd);
            hardenProcess() catch |err| switch (err) {
                error.OpenFailed => std.c._exit(100),
                error.LimitFailed => std.c._exit(101),
            };
            for ([_]sys.Fd{ 0, 1, 2 }) |fd| if (!sys.isOpen(fd)) std.c._exit(102);
            const fd = sys.open(file, .read) catch |err| switch (err) {
                error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => std.c._exit(103),
            };
            if (closed.len == 0 and fd != before) std.c._exit(104);
            std.c._exit(@intCast(@min(fd, 99)));
        }
        const got = try exitOf(pid);
        if (got <= std.c.STDERR_FILENO or got >= 100) {
            std.debug.print("closed {any}: the engine's first file took descriptor {d} (100 and up: what failed first): what it says on standard error is written into it\n", .{ closed, got });
            return error.TestUnexpectedResult;
        }
    }

    // `/dev/null` cannot be opened, as when the process may open no more files: the program is
    // told, and stops, rather than run with a standard descriptor closed.
    const pid = std.c.fork();
    try testing.expect(pid >= 0);
    if (pid == 0) {
        _ = std.c.close(std.c.STDOUT_FILENO);
        _ = std.c.close(std.c.STDERR_FILENO);
        var limit: std.c.rlimit = undefined;
        if (std.c.getrlimit(.NOFILE, &limit) != 0) std.c._exit(110);
        limit.cur = 1;
        if (std.c.setrlimit(.NOFILE, &limit) != 0) std.c._exit(111);
        hardenProcess() catch |err| switch (err) {
            error.OpenFailed => std.c._exit(0),
            error.LimitFailed => std.c._exit(101),
        };
        std.c._exit(@intFromBool(sys.isOpen(std.c.STDOUT_FILENO)) + 1);
    }
    const got = try exitOf(pid);
    if (got != 0) {
        std.debug.print("with no descriptor left to open, hardening ended with {d}, not OpenFailed\n", .{got});
        return error.TestUnexpectedResult;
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
