//! `silo-helper`: the helper of a Linux computer on a Mac (`computers-linux-main-on-a-mac`,
//! Cluster A `SiloHelper`), as a program. It runs one of three ways:
//!
//! ```
//! silo-helper --gvproxy-guard <gvproxy> <gvproxy's arguments...>
//! silo-helper --kernel <path> --cmdline <str> --disk <path> [--seed <iso>] --ssh-sock <path>
//!             --ctl-sock <path> [--cpus <n>] [--mem <mib>] [--libkrun <path>]
//! silo-helper run --computer <hex16> --data <dir> --generation <n> [--libkrun <path>]
//!             [--gvproxy <path>] [--kernel <path>] [--lifeline <fd>] [--cpus <n>] [--mem <mib>]
//! ```
//!
//! - `--gvproxy-guard`: gvproxy's guard (`helper_daemon.gvproxy.runGuardArgs`), the program the
//!   helper starts gvproxy under, so that the engine's lifeline ends gvproxy and nothing else.
//! - The prep boot (`helper_runner.prep`): one machine booted offline, its control socket
//!   answering `shutdown`, as `vm/image/prep-base.sh` runs it.
//! - `run` (`helper_runner.managed`): a computer's helper as the engine starts it.
//!
//! libkrun is `--libkrun`, else `$SILO_LIBKRUN`, else `libkrun.dylib` beside the program, else
//! `@executable_path/../Frameworks/libkrun.dylib`. For `run`, the kernel is `--kernel`, else
//! `$SILO_KERNEL`, else `../Resources/Image` from the program's directory, and gvproxy is
//! `--gvproxy`, else `$SILO_GVPROXY`, else `gvproxy` beside the program.
//!
//! It exits 0 after a clean stop, 1 on a failure it names, and 2 on arguments it does not take.
//! A value never starts with `--`: `--disk --seed` is a missing disk, never a disk named
//! `--seed`. The values of secrets never pass through its arguments.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const runner = @import("helper_runner");

const c = std.c;
const sys = io.sys;
const krun = daemon.krun;
const process = runner.process;

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "silo-helper: " ++ fmt ++ "\n", args) catch |err| switch (err) {
        error.NoSpaceLeft => return,
    };
    sys.writeAll(std.c.STDERR_FILENO, text) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

pub const PrepArgs = struct {
    cfg: runner.prep.Config,
    libkrun: ?[]const u8 = null,
};

pub const RunArgs = struct {
    computer: u64,
    data: []const u8,
    generation: u64,
    libkrun: ?[]const u8 = null,
    gvproxy: ?[]const u8 = null,
    kernel: ?[]const u8 = null,
    lifeline: ?sys.Fd = null,
    cpus: u8 = 4,
    mem: u32 = 4096,
};

/// What is wrong with the arguments, named for the message.
pub const Problem = union(enum) {
    /// A flag with nothing after it.
    no_value: []const u8,
    /// A flag whose value starts with `--`: another flag in its place.
    flag_as_value: []const u8,
    /// A flag this way of running does not take, or a word that is no flag.
    unknown: []const u8,
    /// A flag this way of running needs, not given.
    missing: []const u8,
    /// A number, a computer id or a descriptor that does not read as one.
    bad_value: []const u8,
    /// `--gvproxy-guard` with no gvproxy, or more arguments than a guard passes on.
    bad_guard,
};

pub const Args = union(enum) {
    guard: []const [:0]const u8,
    prep: PrepArgs,
    run: RunArgs,
    bad: Problem,
};

/// Reads the arguments after the program's name.
pub fn parseArgs(args: []const [:0]const u8) Args {
    if (args.len > 0 and std.mem.eql(u8, args[0], "--gvproxy-guard")) {
        const rest = args[1..];
        if (rest.len < 1 or rest.len - 1 > daemon.gvproxy.guard_argv_max) return .{ .bad = .bad_guard };
        return .{ .guard = rest };
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "run")) return parseRun(args[1..]);
    return parsePrep(args);
}

const Value = union(enum) { ok: []const u8, bad: Problem };

/// The value after the flag at `i`, which may not be another flag.
fn valueAt(args: []const [:0]const u8, i: usize) Value {
    if (i + 1 >= args.len) return .{ .bad = .{ .no_value = args[i] } };
    const v = args[i + 1];
    if (std.mem.startsWith(u8, v, "--")) return .{ .bad = .{ .flag_as_value = args[i] } };
    return .{ .ok = v };
}

fn parsePrep(args: []const [:0]const u8) Args {
    var kernel: ?[]const u8 = null;
    var cmdline: ?[]const u8 = null;
    var disk: ?[]const u8 = null;
    var ssh: ?[]const u8 = null;
    var ctl: ?[]const u8 = null;
    var out: PrepArgs = .{ .cfg = undefined };
    var seed: ?[]const u8 = null;
    var cpus: u8 = 4;
    var mem: u32 = 4096;
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const flag = args[i];
        // A word in a flag's place is no flag: it is never read as one, nor as a value.
        if (!std.mem.startsWith(u8, flag, "--")) return .{ .bad = .{ .unknown = flag } };
        const v = switch (valueAt(args, i)) {
            .ok => |x| x,
            .bad => |p| return .{ .bad = p },
        };
        if (std.mem.eql(u8, flag, "--kernel")) {
            kernel = v;
        } else if (std.mem.eql(u8, flag, "--cmdline")) {
            cmdline = v;
        } else if (std.mem.eql(u8, flag, "--disk")) {
            disk = v;
        } else if (std.mem.eql(u8, flag, "--seed")) {
            seed = v;
        } else if (std.mem.eql(u8, flag, "--ssh-sock")) {
            ssh = v;
        } else if (std.mem.eql(u8, flag, "--ctl-sock")) {
            ctl = v;
        } else if (std.mem.eql(u8, flag, "--cpus")) {
            cpus = positive(u8, v) orelse return .{ .bad = .{ .bad_value = flag } };
        } else if (std.mem.eql(u8, flag, "--mem")) {
            mem = positive(u32, v) orelse return .{ .bad = .{ .bad_value = flag } };
        } else if (std.mem.eql(u8, flag, "--libkrun")) {
            out.libkrun = v;
        } else {
            return .{ .bad = .{ .unknown = flag } };
        }
    }
    out.cfg = .{
        .kernel = kernel orelse return .{ .bad = .{ .missing = "--kernel" } },
        .cmdline = cmdline orelse return .{ .bad = .{ .missing = "--cmdline" } },
        .disk = disk orelse return .{ .bad = .{ .missing = "--disk" } },
        .seed = seed,
        .ssh_sock = ssh orelse return .{ .bad = .{ .missing = "--ssh-sock" } },
        .ctl_sock = ctl orelse return .{ .bad = .{ .missing = "--ctl-sock" } },
        .cpus = cpus,
        .mem = mem,
    };
    return .{ .prep = out };
}

fn parseRun(args: []const [:0]const u8) Args {
    var computer: ?u64 = null;
    var data: ?[]const u8 = null;
    var generation: ?u64 = null;
    var out: RunArgs = .{ .computer = 0, .data = "", .generation = 0 };
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const flag = args[i];
        // A word in a flag's place is no flag: it is never read as one, nor as a value.
        if (!std.mem.startsWith(u8, flag, "--")) return .{ .bad = .{ .unknown = flag } };
        const v = switch (valueAt(args, i)) {
            .ok => |x| x,
            .bad => |p| return .{ .bad = p },
        };
        if (std.mem.eql(u8, flag, "--computer")) {
            computer = computerId(v) orelse return .{ .bad = .{ .bad_value = flag } };
        } else if (std.mem.eql(u8, flag, "--data")) {
            data = v;
        } else if (std.mem.eql(u8, flag, "--generation")) {
            generation = positive(u64, v) orelse return .{ .bad = .{ .bad_value = flag } };
        } else if (std.mem.eql(u8, flag, "--libkrun")) {
            out.libkrun = v;
        } else if (std.mem.eql(u8, flag, "--gvproxy")) {
            out.gvproxy = v;
        } else if (std.mem.eql(u8, flag, "--kernel")) {
            out.kernel = v;
        } else if (std.mem.eql(u8, flag, "--lifeline")) {
            const fd = positive(u31, v) orelse return .{ .bad = .{ .bad_value = flag } };
            // 0, 1 and 2 are the standard descriptors, never a lifeline.
            if (fd < 3) return .{ .bad = .{ .bad_value = flag } };
            out.lifeline = fd;
        } else if (std.mem.eql(u8, flag, "--cpus")) {
            out.cpus = positive(u8, v) orelse return .{ .bad = .{ .bad_value = flag } };
        } else if (std.mem.eql(u8, flag, "--mem")) {
            out.mem = positive(u32, v) orelse return .{ .bad = .{ .bad_value = flag } };
        } else {
            return .{ .bad = .{ .unknown = flag } };
        }
    }
    out.computer = computer orelse return .{ .bad = .{ .missing = "--computer" } };
    out.data = data orelse return .{ .bad = .{ .missing = "--data" } };
    out.generation = generation orelse return .{ .bad = .{ .missing = "--generation" } };
    return .{ .run = out };
}

/// A decimal number above 0 that fits `T`.
fn positive(comptime T: type, text: []const u8) ?T {
    if (text.len == 0) return null;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
    const v = std.fmt.parseInt(T, text, 10) catch return null;
    if (v == 0) return null;
    return v;
}

/// A computer's id as its folder and socket name it: 16 lowercase hex digits, never all zeros.
fn computerId(text: []const u8) ?u64 {
    if (text.len != 16) return null;
    for (text) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    const v = std.fmt.parseInt(u64, text, 16) catch return null;
    if (v == 0) return null;
    return v;
}

/// Makes the process safe before it opens a file or holds a secret: descriptors 0, 1 and 2 are
/// open, so no file takes one of their numbers, and it can write no core file.
fn hardenProcess() error{ OpenFailed, LimitFailed }!void {
    try sys.openStandardFds();
    try sys.disableCoreDumps();
}

const usage =
    \\usage: silo-helper --kernel <path> --cmdline <str> --disk <path> [--seed <iso>] --ssh-sock <path> --ctl-sock <path> [--cpus <n>] [--mem <mib>] [--libkrun <path>]
    \\       silo-helper run --computer <hex16> --data <dir> --generation <n> [--libkrun <path>] [--gvproxy <path>] [--kernel <path>] [--lifeline <fd>] [--cpus <n>] [--mem <mib>]
    \\       silo-helper --gvproxy-guard <gvproxy> <arguments...>
;

fn sayProblem(p: Problem) void {
    switch (p) {
        .no_value => |f| say("{s} needs a value\n{s}", .{ f, usage }),
        .flag_as_value => |f| say("{s} needs a value, not another flag\n{s}", .{ f, usage }),
        .unknown => |f| say("unknown argument {s}\n{s}", .{ f, usage }),
        .missing => |f| say("{s} is required\n{s}", .{ f, usage }),
        .bad_value => |f| say("the value of {s} is not one it takes\n{s}", .{ f, usage }),
        .bad_guard => say("--gvproxy-guard takes gvproxy's path and at most {d} arguments", .{daemon.gvproxy.guard_argv_max}),
    }
}

/// The arguments, at most this many.
const args_max = 128;

pub fn main(init: std.process.Init.Minimal) u8 {
    var list: [args_max][:0]const u8 = undefined;
    var n: usize = 0;
    var it = init.args.iterate();
    _ = it.next();
    while (it.next()) |a| {
        if (n == list.len) {
            say("more than {d} arguments", .{args_max});
            return 2;
        }
        list[n] = a;
        n += 1;
    }
    const args = parseArgs(list[0..n]);
    // The guard first, before anything is opened: it starts gvproxy on the descriptors it was
    // given, and holds no other.
    switch (args) {
        .guard => |rest| daemon.gvproxy.runGuardArgs(rest),
        .prep, .run, .bad => {},
    }
    hardenProcess() catch |err| switch (err) {
        error.OpenFailed => {
            say("standard input, output and error could not be opened", .{});
            return 1;
        },
        error.LimitFailed => {
            say("core dumps could not be turned off", .{});
            return 1;
        },
    };
    return switch (args) {
        .guard => 2,
        .bad => |p| {
            sayProblem(p);
            return 2;
        },
        .prep => |p| runPrep(p),
        .run => |r| runManaged(r),
    };
}

/// Opens libkrun where it is found: `given`, the environment's, or beside the program.
fn openLibkrun(given: ?[]const u8, lib: *krun.Lib) bool {
    var exe_buf: sys.PathBuf = undefined;
    const exe: ?[]const u8 = process.selfExePath(&exe_buf) catch null;
    var buf: sys.PathBuf = undefined;
    const path = process.libkrunPath(&buf, given, sys.getenv("SILO_LIBKRUN"), exe) catch |err| switch (err) {
        error.NameTooLong => {
            say("the path of libkrun is too long", .{});
            return false;
        },
    };
    var diag: krun.Diag = .{};
    lib.* = krun.Lib.open(path.ptr, &diag) catch |err| switch (err) {
        error.OpenFailed => {
            say("libkrun could not be opened at {s}", .{path});
            return false;
        },
        error.MissingSymbol => {
            say("libkrun at {s} has no {s}: not Silo's libkrun", .{ path, diag.step });
            return false;
        },
    };
    return true;
}

fn closeLibkrun(lib: *krun.Lib) void {
    lib.close() catch |err| switch (err) {
        // A machine or a handle still holds it: the process ends with it open.
        error.StillInUse => say("libkrun is still in use as the helper ends", .{}),
    };
}

fn runPrep(p: PrepArgs) u8 {
    var lib: krun.Lib = undefined;
    if (!openLibkrun(p.libkrun, &lib)) return 1;
    defer closeLibkrun(&lib);
    var diag: krun.Diag = .{};
    const ended = runner.prep.run(std.heap.c_allocator, &lib, p.cfg, std.c.STDERR_FILENO, &diag) catch |err| {
        if (diag.step.len > 0) {
            say("{t}: {s} failed: {s}", .{ err, diag.step, diag.message() });
        } else {
            say("{t}", .{err});
        }
        return 1;
    };
    return switch (ended) {
        .stopped => 0,
        .failed => {
            say("the machine's loop ended with no stop asked", .{});
            return 1;
        },
    };
}

/// Computers whose helpers publish a socket in `{data}/h` now, this one among them: each gets
/// its share of the Mac's budget for gvproxy.
fn computersRunning(data: []const u8) u32 {
    var buf: sys.PathBuf = undefined;
    const h = sys.pathZ(&buf, "{s}/h", .{data}) catch return 1;
    const names = sys.listDir(std.heap.c_allocator, h) catch return 1;
    defer sys.freeNames(std.heap.c_allocator, names);
    var n: u32 = 1;
    for (names) |name| {
        if (std.mem.endsWith(u8, name, ".sock")) n += 1;
    }
    return n;
}

fn runManaged(r: RunArgs) u8 {
    var exe_buf: sys.PathBuf = undefined;
    const exe = process.selfExePath(&exe_buf) catch {
        say("the helper's own path is not known: it is gvproxy's guard", .{});
        return 1;
    };
    var kernel_buf: sys.PathBuf = undefined;
    const kernel = process.assetPath(&kernel_buf, r.kernel, sys.getenv("SILO_KERNEL"), exe, "../Resources/Image") catch {
        say("the kernel's path is too long: give --kernel", .{});
        return 2;
    };
    var gv_buf: sys.PathBuf = undefined;
    const gv = process.assetPath(&gv_buf, r.gvproxy, sys.getenv("SILO_GVPROXY"), exe, "gvproxy") catch {
        say("gvproxy's path is too long: give --gvproxy", .{});
        return 2;
    };
    var lib: krun.Lib = undefined;
    if (!openLibkrun(r.libkrun, &lib)) return 1;
    defer closeLibkrun(&lib);
    const outcome = runner.managed.main(std.heap.c_allocator, &lib, .{
        .computer = r.computer,
        .data = r.data,
        .generation = r.generation,
        .kernel = kernel,
        .gvproxy = .{ .program = gv, .guard = exe, .computers = computersRunning(r.data) },
        .lifeline = r.lifeline,
        .vcpus = r.cpus,
        .ram_mib = r.mem,
    }) catch |err| {
        say("computer {x:0>16}, generation {d}: {t}", .{ r.computer, r.generation, err });
        return 1;
    };
    return switch (outcome) {
        // The lease names another helper now: nothing was booted, and nothing is wrong.
        .not_named => 0,
        .stopped => 0,
        .failed => {
            say("computer {x:0>16}: the machine's loop ended with no stop asked", .{r.computer});
            return 1;
        },
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn parsed(args: []const [:0]const u8) Args {
    return parseArgs(args);
}

const prep_ok = [_][:0]const u8{ "--kernel", "/k/Image", "--cmdline", "root=/dev/vda rw console=hvc0", "--disk", "/w/disk.raw", "--seed", "/w/seed.iso", "--ssh-sock", "/w/ssh.sock", "--ctl-sock", "/w/ctl.sock", "--cpus", "4", "--mem", "4096" };

test "the prep boot takes prep-base.sh's arguments, with the seed, the size and libkrun optional" {
    const got = parsed(&prep_ok);
    try testing.expectEqualDeep(Args{ .prep = .{ .cfg = .{
        .kernel = "/k/Image",
        .cmdline = "root=/dev/vda rw console=hvc0",
        .disk = "/w/disk.raw",
        .seed = "/w/seed.iso",
        .ssh_sock = "/w/ssh.sock",
        .ctl_sock = "/w/ctl.sock",
        .cpus = 4,
        .mem = 4096,
    } } }, got);
    const bare = parsed(&.{ "--kernel", "/k", "--cmdline", "c", "--disk", "/d", "--ssh-sock", "/s", "--ctl-sock", "/c", "--libkrun", "/l.dylib" });
    try testing.expectEqualDeep(Args{ .prep = .{ .libkrun = "/l.dylib", .cfg = .{ .kernel = "/k", .cmdline = "c", .disk = "/d", .ssh_sock = "/s", .ctl_sock = "/c" } } }, bare);
}

test "the prep boot refuses a missing flag, a missing value, a flag in a value's place and an unknown one" {
    try testing.expectEqualDeep(Args{ .bad = .{ .missing = "--kernel" } }, parsed(&.{ "--cmdline", "c", "--disk", "/d", "--ssh-sock", "/s", "--ctl-sock", "/c" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .missing = "--ctl-sock" } }, parsed(&.{ "--kernel", "/k", "--cmdline", "c", "--disk", "/d", "--ssh-sock", "/s" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .missing = "--kernel" } }, parsed(&.{}));
    try testing.expectEqualDeep(Args{ .bad = .{ .no_value = "--disk" } }, parsed(&.{ "--kernel", "/k", "--disk" }));
    // `--disk --seed x` is a missing disk: the seed is never taken for the disk.
    try testing.expectEqualDeep(Args{ .bad = .{ .flag_as_value = "--disk" } }, parsed(&.{ "--kernel", "/k", "--disk", "--seed", "/s.iso" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .unknown = "--net" } }, parsed(&.{ "--kernel", "/k", "--net", "x" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .unknown = "/k" } }, parsed(&.{ "/k", "--kernel" }));
    // `run`'s flags are not the prep boot's.
    try testing.expectEqualDeep(Args{ .bad = .{ .unknown = "--computer" } }, parsed(&.{ "--computer", "0123456789abcdef" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .bad_value = "--cpus" } }, parsed(&.{ "--cpus", "0" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .bad_value = "--cpus" } }, parsed(&.{ "--cpus", "256" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .bad_value = "--cpus" } }, parsed(&.{ "--cpus", "-1" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .bad_value = "--mem" } }, parsed(&.{ "--mem", "4G" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .bad_value = "--mem" } }, parsed(&.{ "--mem", "" }));
}

const run_ok = [_][:0]const u8{ "run", "--computer", "00000000deadbeef", "--data", "/d", "--generation", "7" };

test "run takes the computer, the data directory and the generation, and the rest optional" {
    try testing.expectEqualDeep(Args{ .run = .{ .computer = 0xdeadbeef, .data = "/d", .generation = 7 } }, parsed(&run_ok));
    const all = [_][:0]const u8{ "run", "--computer", "0123456789abcdef", "--data", "/d", "--generation", "4294967296", "--libkrun", "/l", "--gvproxy", "/g", "--kernel", "/k", "--lifeline", "9", "--cpus", "2", "--mem", "2048" };
    try testing.expectEqualDeep(Args{ .run = .{
        .computer = 0x0123456789abcdef,
        .data = "/d",
        .generation = 4294967296,
        .libkrun = "/l",
        .gvproxy = "/g",
        .kernel = "/k",
        .lifeline = 9,
        .cpus = 2,
        .mem = 2048,
    } }, parsed(&all));
}

test "run refuses a computer id that is not 16 lowercase hex digits, and a lifeline on a standard descriptor" {
    for ([_][:0]const u8{ "deadbeef", "0123456789ABCDEF", "0000000000000000", "0123456789abcdeg", "0x23456789abcdef", "0123456789abcdef0" }) |id| {
        const args = [_][:0]const u8{ "run", "--computer", id, "--data", "/d", "--generation", "1" };
        try testing.expectEqualDeep(Args{ .bad = .{ .bad_value = "--computer" } }, parsed(&args));
    }
    for ([_][:0]const u8{ "0", "1", "2", "-3", "fd", "2147483648" }) |fd| {
        const args = [_][:0]const u8{ "run", "--computer", "0123456789abcdef", "--data", "/d", "--generation", "1", "--lifeline", fd };
        try testing.expectEqualDeep(Args{ .bad = .{ .bad_value = "--lifeline" } }, parsed(&args));
    }
    try testing.expectEqualDeep(Args{ .bad = .{ .bad_value = "--generation" } }, parsed(&.{ "run", "--generation", "0" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .missing = "--computer" } }, parsed(&.{"run"}));
    try testing.expectEqualDeep(Args{ .bad = .{ .missing = "--data" } }, parsed(&.{ "run", "--computer", "0123456789abcdef", "--generation", "1" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .missing = "--generation" } }, parsed(&.{ "run", "--computer", "0123456789abcdef", "--data", "/d" }));
    // A flag in a value's place: `--data --generation 1` names no data directory.
    try testing.expectEqualDeep(Args{ .bad = .{ .flag_as_value = "--data" } }, parsed(&.{ "run", "--computer", "0123456789abcdef", "--data", "--generation", "1" }));
    try testing.expectEqualDeep(Args{ .bad = .{ .no_value = "--generation" } }, parsed(&.{ "run", "--computer", "0123456789abcdef", "--data", "/d", "--generation" }));
    // The prep boot's flags are not run's.
    try testing.expectEqualDeep(Args{ .bad = .{ .unknown = "--disk" } }, parsed(&.{ "run", "--disk", "/d" }));
}

test "the guard takes gvproxy's path and passes every argument after it on" {
    const args = [_][:0]const u8{ "--gvproxy-guard", "/g/gvproxy", "-sealed", "-mtu", "65520" };
    const got = parsed(&args);
    switch (got) {
        .guard => |rest| {
            try testing.expectEqual(@as(usize, 4), rest.len);
            try testing.expectEqualStrings("/g/gvproxy", rest[0]);
            try testing.expectEqualStrings("65520", rest[3]);
        },
        .prep, .run, .bad => return error.TestUnexpectedResult,
    }
    try testing.expectEqualDeep(Args{ .bad = .bad_guard }, parsed(&.{"--gvproxy-guard"}));
    var many: [daemon.gvproxy.guard_argv_max + 3][:0]const u8 = @splat("-x");
    many[0] = "--gvproxy-guard";
    try testing.expectEqualDeep(Args{ .bad = .bad_guard }, parsed(&many));
    // At the bound it passes.
    switch (parsed(many[0 .. daemon.gvproxy.guard_argv_max + 2])) {
        .guard => |rest| try testing.expectEqual(@as(usize, daemon.gvproxy.guard_argv_max + 1), rest.len),
        .prep, .run, .bad => return error.TestUnexpectedResult,
    }
}

test "the helper's process can write no core file" {
    try hardenProcess();
    var limit: std.c.rlimit = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.getrlimit(.CORE, &limit));
    try testing.expectEqual(@as(@TypeOf(limit.cur), 0), limit.cur);
    try testing.expectEqual(@as(@TypeOf(limit.max), 0), limit.max);
}
