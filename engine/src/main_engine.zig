//! `silo-engine`: Silo's engine as a program of its own (`engine-own-program`). It runs the core,
//! the server of its clients and the recorder, in one process, until it is told to stop.
//!
//! ```
//! silo-engine [--data <dir>] [--keychain-in-memory]
//!             [--driver local|helper] [--helper <path>] [--base-disk <path>]
//!             [--libkrun <path>] [--gvproxy <path>] [--kernel <path>] [--launchd]
//! ```
//!
//! The values of secrets are kept in the Mac's Keychain. `--keychain-in-memory` keeps them in the
//! engine's memory alone, lost when it stops: for tests, which never reach the Keychain of the
//! Mac they run on.
//!
//! `--driver` names what carries effects out: `local`, when it is not given, completes the
//! effects that change only the engine's own metadata and fails the others; `helper` runs every
//! computer under its own `silo-helper` (`--helper`, required with it), each set up from the disk
//! `--base-disk` (required with it), with the libkrun, gvproxy and kernel the helper is given.
//! Helpers are started by the engine itself unless `--launchd` makes each a launchd job. The
//! helper flags are refused with the local driver. Every flag that takes a value refuses another
//! flag in its place.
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

/// The driver `--driver` names.
const DriverKind = enum { local, helper };

/// What the command line asks for.
const Args = union(enum) {
    /// Run, on the data directory given with `--data`, or on the default one when null; with
    /// the values of secrets in memory alone when `--keychain-in-memory` is given.
    run: Run,
    /// `--data` with nothing after it, or a flag in its directory's place.
    data_without_dir,
    /// Another flag that takes a value, with nothing after it or a flag in its place.
    missing_value: []const u8,
    /// `--driver` with a name it does not take.
    bad_driver: []const u8,
    /// `--driver helper` without a flag it needs.
    helper_needs: []const u8,
    /// A flag of the helper driver given with the local one.
    helper_only: []const u8,
    /// An argument the program does not take.
    unknown: []const u8,
};

const Run = struct {
    data: ?[]const u8 = null,
    keychain_in_memory: bool = false,
    driver: DriverKind = .local,
    helper: ?[]const u8 = null,
    base_disk: ?[]const u8 = null,
    libkrun: ?[]const u8 = null,
    gvproxy: ?[]const u8 = null,
    kernel: ?[]const u8 = null,
    launchd: bool = false,
};

/// The flags of the helper driver that take a path, and where each goes.
const path_flags = [_]struct { flag: []const u8, field: []const u8 }{
    .{ .flag = "--helper", .field = "helper" },
    .{ .flag = "--base-disk", .field = "base_disk" },
    .{ .flag = "--libkrun", .field = "libkrun" },
    .{ .flag = "--gvproxy", .field = "gvproxy" },
    .{ .flag = "--kernel", .field = "kernel" },
};

/// Reads the arguments after the program's name, from `it`, which has `next() ?[]const u8`.
fn parseArgs(it: anytype) Args {
    var run: Run = .{};
    // The helper driver's flags given, for a refusal with the local driver.
    var helper_flag: ?[]const u8 = null;
    next: while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--data")) {
            const dir = it.next() orelse return .data_without_dir;
            // A flag in the directory's place is a directory missing: taken as one, it would
            // drop the flag, as `--data --keychain-in-memory` would the Keychain in memory.
            if (std.mem.startsWith(u8, dir, "--")) return .data_without_dir;
            run.data = dir;
        } else if (std.mem.eql(u8, arg, "--keychain-in-memory")) {
            run.keychain_in_memory = true;
        } else if (std.mem.eql(u8, arg, "--driver")) {
            const name = it.next() orelse return .{ .missing_value = arg };
            if (std.mem.startsWith(u8, name, "--")) return .{ .missing_value = arg };
            run.driver = std.meta.stringToEnum(DriverKind, name) orelse return .{ .bad_driver = name };
        } else if (std.mem.eql(u8, arg, "--launchd")) {
            run.launchd = true;
            helper_flag = arg;
        } else {
            inline for (path_flags) |p| {
                if (std.mem.eql(u8, arg, p.flag)) {
                    const path = it.next() orelse return .{ .missing_value = arg };
                    if (std.mem.startsWith(u8, path, "--")) return .{ .missing_value = arg };
                    @field(run, p.field) = path;
                    helper_flag = arg;
                    continue :next;
                }
            }
            return .{ .unknown = arg };
        }
    }
    switch (run.driver) {
        .local => if (helper_flag) |flag| return .{ .helper_only = flag },
        .helper => {
            if (run.helper == null) return .{ .helper_needs = "--helper" };
            if (run.base_disk == null) return .{ .helper_needs = "--base-disk" };
        },
    }
    return .{ .run = run };
}

const usage = "usage: silo-engine [--data <dir>] [--keychain-in-memory] [--driver local|helper] [--helper <path>] [--base-disk <path>] [--libkrun <path>] [--gvproxy <path>] [--kernel <path>] [--launchd]";

/// The `silo` program beside `silo-engine`, for the SSH entries' proxy: beside the program as the
/// system names it, whatever path it was started by, else beside `argv0` when that names it by an
/// absolute path; null when neither does.
fn siloBeside(buf: *sys.PathBuf, argv0: []const u8) ?[]const u8 {
    var exe_buf: sys.PathBuf = undefined;
    const exe = selfPath(&exe_buf) orelse argv0;
    return siloBesideOf(buf, exe);
}

fn siloBesideOf(buf: *sys.PathBuf, exe: []const u8) ?[]const u8 {
    const dir = std.fs.path.dirname(exe) orelse return null;
    if (!std.fs.path.isAbsolute(dir)) return null;
    const p = sys.pathZ(buf, "{s}/silo", .{dir}) catch return null;
    return p;
}

/// The path of this program as the system names it, links resolved; null when it cannot say.
fn selfPath(buf: *sys.PathBuf) ?[]const u8 {
    var raw: sys.PathBuf = undefined;
    if (sys.is_darwin) {
        var size: u32 = raw.len;
        if (std.c._NSGetExecutablePath(&raw, &size) != 0) return null;
    } else {
        const n = std.c.readlink("/proc/self/exe", &raw, raw.len);
        if (n <= 0 or n >= raw.len) return null;
        raw[@intCast(n)] = 0;
    }
    const given = std.mem.sliceTo(&raw, 0);
    return sys.realpath(raw[0..given.len :0], buf) catch null;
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
    const argv0 = it.next() orelse "";
    const run = switch (parseArgs(&it)) {
        .run => |r| r,
        .data_without_dir => {
            say("silo-engine: --data needs a directory", .{});
            return 2;
        },
        .missing_value => |flag| {
            say("silo-engine: {s} needs a value", .{flag});
            return 2;
        },
        .bad_driver => |name| {
            say("silo-engine: no driver {s}: --driver local or --driver helper", .{name});
            return 2;
        },
        .helper_needs => |flag| {
            say("silo-engine: --driver helper needs {s}", .{flag});
            return 2;
        },
        .helper_only => |flag| {
            say("silo-engine: {s} is for --driver helper", .{flag});
            return 2;
        },
        .unknown => |arg| {
            say("silo-engine: unknown argument {s}\n" ++ usage, .{arg});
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
    var silo_buf: sys.PathBuf = undefined;
    // The user's own SSH settings, read to tell whether they include Silo's entries.
    var user_ssh_buf: sys.PathBuf = undefined;
    const user_ssh: ?[]const u8 = if (default_data.Env.process.get("HOME")) |home| sys.pathZ(&user_ssh_buf, "{s}/.ssh/config", .{home}) catch |err| switch (err) {
        error.NameTooLong => null,
    } else null;
    const helper: ?*drivers.HelperDriver = switch (run.driver) {
        .local => null,
        .helper => drivers.HelperDriver.init(gpa, .{
            .data_dir = dir,
            .helper_bin = run.helper orelse "",
            .base_disk_path = run.base_disk orelse "",
            .libkrun_path = run.libkrun orelse "",
            .gvproxy_path = run.gvproxy orelse "",
            .kernel_path = run.kernel orelse "",
            .launch_mode = if (run.launchd) .launchd else .direct,
            .silo_bin = siloBeside(&silo_buf, argv0) orelse "/usr/local/bin/silo",
            .user_ssh_config = user_ssh,
        }) catch |err| switch (err) {
            error.OutOfMemory => {
                say("silo-engine: out_of_memory", .{});
                return 1;
            },
        },
    };
    // The helper driver is freed after the engine, which lets it go first.
    defer if (helper) |h| h.deinit();
    const chosen = if (helper) |h| h.driver() else local.driver();
    // In memory: null, the engine's own Keychain in its memory.
    const kc: ?*const io.keychain.Keychain = if (run.keychain_in_memory) null else &io.keychain.system;
    const engine = loop.Engine.start(gpa, .{ .data = dir, .driver = chosen, .keychain = kc }) catch |err| {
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

test "the driver: local when not given, the helper with its paths, and launchd only when asked" {
    try testing.expectEqualDeep(Args{ .run = .{ .driver = .local } }, parsed(&.{ "--driver", "local" }));
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/d", .keychain_in_memory = true } }, parsed(&.{ "--data", "/d", "--keychain-in-memory" }));
    try testing.expectEqualDeep(Args{ .run = .{
        .driver = .helper,
        .helper = "/b/silo-helper",
        .base_disk = "/b/base.raw",
        .libkrun = "/b/libkrun.dylib",
        .gvproxy = "/b/gvproxy",
        .kernel = "/b/kernel",
        .data = "/d",
    } }, parsed(&.{ "--driver", "helper", "--helper", "/b/silo-helper", "--base-disk", "/b/base.raw", "--libkrun", "/b/libkrun.dylib", "--gvproxy", "/b/gvproxy", "--kernel", "/b/kernel", "--data", "/d" }));
    // Started by the engine unless launchd is asked for.
    const direct = parsed(&.{ "--driver", "helper", "--helper", "/h", "--base-disk", "/b" });
    try testing.expect(!direct.run.launchd);
    const job = parsed(&.{ "--launchd", "--driver", "helper", "--helper", "/h", "--base-disk", "/b" });
    try testing.expect(job.run.launchd);
    // The flags may come in any order; the last of one flag wins.
    try testing.expectEqualStrings("/h2", parsed(&.{ "--helper", "/h1", "--base-disk", "/b", "--helper", "/h2", "--driver", "helper" }).run.helper.?);
}

test "the driver's flags: a value missing, a flag in a value's place, a driver unknown, and what the helper needs" {
    for ([_][]const u8{ "--driver", "--helper", "--base-disk", "--libkrun", "--gvproxy", "--kernel" }) |flag| {
        // Nothing after it.
        try testing.expectEqualDeep(Args{ .missing_value = flag }, parsed(&.{flag}));
        // Another flag in its value's place is never taken as its value.
        try testing.expectEqualDeep(Args{ .missing_value = flag }, parsed(&.{ flag, "--keychain-in-memory" }));
        try testing.expectEqualDeep(Args{ .missing_value = flag }, parsed(&.{ flag, "--data", "/d" }));
    }
    try testing.expectEqualDeep(Args{ .bad_driver = "mock" }, parsed(&.{ "--driver", "mock" }));
    try testing.expectEqualDeep(Args{ .bad_driver = "Helper" }, parsed(&.{ "--driver", "Helper" }));
    try testing.expectEqualDeep(Args{ .bad_driver = "" }, parsed(&.{ "--driver", "" }));
    // The helper driver needs its program and the disk computers start from.
    try testing.expectEqualDeep(Args{ .helper_needs = "--helper" }, parsed(&.{ "--driver", "helper" }));
    try testing.expectEqualDeep(Args{ .helper_needs = "--helper" }, parsed(&.{ "--driver", "helper", "--base-disk", "/b" }));
    try testing.expectEqualDeep(Args{ .helper_needs = "--base-disk" }, parsed(&.{ "--driver", "helper", "--helper", "/h" }));
    // Its flags mean nothing to the local driver: refused, never ignored.
    try testing.expectEqualDeep(Args{ .helper_only = "--helper" }, parsed(&.{ "--helper", "/h" }));
    try testing.expectEqualDeep(Args{ .helper_only = "--launchd" }, parsed(&.{ "--driver", "local", "--launchd" }));
    try testing.expectEqualDeep(Args{ .helper_only = "--kernel" }, parsed(&.{ "--kernel", "/k", "--data", "/d" }));
    // `--data` keeps its own refusal.
    try testing.expectEqualDeep(Args.data_without_dir, parsed(&.{ "--driver", "helper", "--data", "--helper" }));
    try testing.expectEqualDeep(Args{ .unknown = "--helpers" }, parsed(&.{"--helpers"}));
}

test "the silo program is looked for beside the engine as the system names it, or its absolute argv0" {
    var buf: sys.PathBuf = undefined;
    try testing.expectEqualStrings("/a/bin/silo", siloBesideOf(&buf, "/a/bin/silo-engine").?);
    try testing.expect(siloBesideOf(&buf, "silo-engine") == null);
    try testing.expect(siloBesideOf(&buf, "bin/silo-engine") == null);
    // Started through `$PATH`, by its name alone: the program's own path still names its folder.
    var exe_buf: sys.PathBuf = undefined;
    const exe = selfPath(&exe_buf).?;
    try testing.expect(std.fs.path.isAbsolute(exe));
    var want_buf: sys.PathBuf = undefined;
    const want = try sys.pathZ(&want_buf, "{s}/silo", .{std.fs.path.dirname(exe).?});
    try testing.expectEqualStrings(want, siloBeside(&buf, "silo-engine").?);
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
