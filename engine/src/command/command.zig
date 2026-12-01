//! `silo`, the command on your Mac (`silo-command`): every MVP feature, through the same Zig
//! client the Swift app links (`mvp-api-v2`, `engine-client`), as plain text for a person or,
//! with `--json`, one JSON object per line, each with `"v":2`.
//!
//! ```
//! silo <group> <action> [arguments] [flags]
//! ```
//!
//! The data directory is `--data`, else `$SILO_DATA`, else `~/Library/Application Support/Silo`
//! on a Mac and `$XDG_DATA_HOME/silo` or `~/.local/share/silo` on Linux, as for `silo-engine`; a
//! variable set to nothing counts as not set. It exits 0 when done; 1 when the call is refused
//! with a named error, by the engine or before it is sent when the engine's validation refuses
//! its input whatever its state, or a check failed; 2 on wrong arguments or another failure; 3
//! when no engine answers. The root of the `command` module, and of the program `silo`.

const std = @import("std");
const io = @import("io");

pub const table = @import("table.zig");
pub const parse = @import("parse.zig");
pub const time = @import("time.zig");
pub const failure = @import("failure.zig");
pub const text = @import("text.zig");
pub const jsonl = @import("jsonl.zig");
pub const help = @import("help.zig");
pub const manifest = @import("manifest.zig");
pub const secret_input = @import("secret_input.zig");
pub const calls = @import("calls.zig");

const sys = io.sys;
const default_data = io.default_data;
const Failure = failure.Failure;
const Writer = std.Io.Writer;

pub const World = calls.World;

/// Carries out one command line, without the program's name, and returns its exit code. A
/// failure is said on the world's standard error: in a sentence, or as one JSON line with
/// `--json`.
pub fn run(world: *const World, args: []const []const u8) u8 {
    const req = parse.parse(args);
    var failed = executeRaw(world, &req) catch |err| switch (err) {
        error.OutOfMemory => @as(?Failure, .out_of_memory),
        error.Interrupted => return 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.INT))),
        error.Quit => return 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.QUIT))),
    };
    // What was printed goes out, every byte of it, before what went wrong is said.
    world.out.flush() catch |err| switch (err) {
        error.WriteFailed => if (failed == null) {
            failed = .output_failed;
        },
    };
    return finish(world, req.json, failed);
}

/// Carries out a command line read: null when it was done, else its failure. Running out of
/// memory is the only error, so that a test can fail every allocation it makes.
pub fn execute(world: *const World, req: *const parse.Request) error{OutOfMemory}!?Failure {
    return executeRaw(world, req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Interrupted, error.Quit => return .read_failed,
    };
}

fn executeRaw(world: *const World, req: *const parse.Request) error{ OutOfMemory, Interrupted, Quit }!?Failure {
    const out = world.out;
    switch (req.what) {
        .help => |scope| help.writeHelp(out, scope) catch |err| switch (err) {
            error.WriteFailed => return .output_failed,
        },
        .version => writeVersion(out, req.json) catch |err| switch (err) {
            error.WriteFailed => return .output_failed,
        },
        .llms => manifest.writeManifest(out) catch |err| switch (err) {
            error.WriteFailed => return .output_failed,
        },
        .schema => |scope| manifest.writeSchemas(out, scope) catch |err| switch (err) {
            error.WriteFailed => return .output_failed,
        },
        .usage => |u| return .{ .usage = u },
        .run => |*parsed| {
            var buf: sys.PathBuf = undefined;
            const found = req.data orelse default_data.defaultData(&buf, world.env, world.darwin) catch |err| switch (err) {
                error.NameTooLong => return .data_dir_too_long,
            };
            const data = found orelse return .no_data_dir;
            return calls.run(world, data, parsed, req.json);
        },
    }
    return null;
}

fn writeVersion(w: *Writer, json: bool) Writer.Error!void {
    const protocol = @import("engine").api.version;
    if (!json) return w.print("silo {s}, protocol {d}\n", .{ manifest.version, protocol });
    var jw: io.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(io.json.form_version);
    try jw.objectField("program");
    try jw.write("silo");
    try jw.objectField("version");
    try jw.write(manifest.version);
    try jw.objectField("protocol");
    try jw.write(protocol);
    try jw.endObject();
    try w.writeAll("\n");
}

/// Says the failure, if any, and gives the exit code.
fn finish(world: *const World, json: bool, failed: ?Failure) u8 {
    const f = failed orelse return 0;
    report(world, json, f) catch |err| switch (err) {
        // Standard error cannot be written: the exit code alone says what happened.
        error.WriteFailed => {},
    };
    return @backingInt(failure.exitOf(f));
}

fn writeMessage(w: *Writer, f: *const Failure) Writer.Error!void {
    switch (f.*) {
        .usage => |*u| try help.writeProblem(w, u),
        .refused => |code| try w.print("The engine refused the call: {s}. {s}", .{ @tagName(code), failure.aboutCode(code) }),
        .engine_unreachable, .version_unsupported, .unauthenticated, .outcome_unknown, .protocol_violation, .history_changed => try w.writeAll(failure.about(f.*)),
        .socket_path_too_long, .out_of_memory, .no_data_dir, .data_dir_too_long, .secret_value_empty => try w.writeAll(failure.about(f.*)),
        .secret_value_too_long, .secret_value_lines, .not_a_terminal, .read_failed, .output_failed, .clock_failed, .check_failed, .core_dumps_on => try w.writeAll(failure.about(f.*)),
    }
}

fn report(world: *const World, json: bool, f: Failure) Writer.Error!void {
    const w = world.err;
    if (json) {
        var buf: [2048]u8 = undefined;
        var message: Writer = .fixed(&buf);
        writeMessage(&message, &f) catch |err| switch (err) {
            // A message longer than the buffer is cut.
            error.WriteFailed => {},
        };
        try jsonl.errorLine(w, failure.nameOf(f), failure.exitOf(f), message.buffered());
        return w.flush();
    }
    try w.writeAll("silo: ");
    try writeMessage(w, &f);
    try w.writeAll("\n");
    switch (f) {
        // A refused input is no wrong command line: no usage is shown.
        .usage => |u| if (u.refusal() != null) {} else if (u.scope.action) |a| {
            try w.writeAll("Usage:\n");
            try help.writeUsageIndented(w, a, "  ");
            try w.print("Run silo {s} {s} --help for its arguments and flags.\n", .{ @tagName(table.groupOf(a)), table.nameOf(a) });
        } else if (u.scope.group) |g| {
            try w.print("Run silo {s} --help for its actions.\n", .{@tagName(g)});
        } else try w.writeAll("Run silo --help for the groups.\n"),
        .refused, .engine_unreachable, .version_unsupported, .unauthenticated, .outcome_unknown, .protocol_violation, .history_changed => {},
        .socket_path_too_long, .out_of_memory, .no_data_dir, .data_dir_too_long, .secret_value_empty => {},
        .secret_value_too_long, .secret_value_lines, .not_a_terminal, .read_failed, .output_failed, .clock_failed, .check_failed, .core_dumps_on => {},
    }
    try w.flush();
}

// ---------------------------------------------------------------------------------------------
// The program
// ---------------------------------------------------------------------------------------------

/// A writer to a descriptor of the process, through a buffer.
pub const FdWriter = struct {
    fd: sys.Fd,
    interface: Writer,

    pub fn init(fd: sys.Fd, buffer: []u8) FdWriter {
        return .{ .fd = fd, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *FdWriter = @alignCast(@fieldParentPtr("interface", w));
        try put(self.fd, w.buffer[0..w.end]);
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try put(self.fd, bytes);
            n += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try put(self.fd, pattern);
            n += pattern.len;
        }
        return n;
    }

    fn put(fd: sys.Fd, bytes: []const u8) Writer.Error!void {
        sys.writeAll(fd, bytes) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
        };
    }
};

/// Set by a signal while `engine follow` runs, which then stops.
var stop: std.atomic.Value(bool) = .init(false);
var following: std.atomic.Value(bool) = .init(false);
/// The connection `engine follow` waits on, shut by a signal to wake it at once.
var follow_fd: std.atomic.Value(sys.Fd) = .init(-1);

/// SIGINT, SIGTERM, SIGHUP and SIGQUIT. A prompt that changed the terminal puts it back first,
/// throwing away what was typed: no part of a secret's value is left for the shell. `engine
/// follow` then stops, and anything else ends at once, as the signal would end it.
fn onSignal(sig: std.posix.SIG) callconv(.c) void {
    secret_input.restoreEcho();
    if (following.load(.acquire)) {
        stop.store(true, .release);
        const fd = follow_fd.load(.acquire);
        if (fd >= 0) _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
        return;
    }
    std.c._exit(128 + @as(c_int, @intCast(@backingInt(sig))));
}

/// SIGPIPE: restores a prompt's terminal and ends the command silently (141), even while
/// `engine follow` runs.
fn onPipe(_: std.posix.SIG) callconv(.c) void {
    secret_input.restoreEcho();
    std.c._exit(128 + @as(c_int, @intCast(@backingInt(std.posix.SIG.PIPE))));
}

/// Whether `--json` is among the process's arguments, read without allocating: for a failure
/// said before the command line is read.
fn jsonAsked(args: std.process.Args) bool {
    var it = args.iterate();
    _ = it.next();
    while (it.next()) |a| {
        if (std.mem.eql(u8, a, "--json")) return true;
    }
    return false;
}

/// Says `f` on standard error before the command line is read, as one JSON line when `json` is
/// set, and gives its exit code.
fn failEarlyLine(err_w: *Writer, json: bool, f: Failure) u8 {
    say: {
        if (json) {
            jsonl.errorLine(err_w, failure.nameOf(f), failure.exitOf(f), failure.about(f)) catch break :say;
        } else {
            err_w.print("silo: {s}\n", .{failure.about(f)}) catch break :say;
        }
        err_w.flush() catch break :say;
    }
    return @backingInt(failure.exitOf(f));
}

fn failEarly(err_w: *Writer, args: std.process.Args, f: Failure) u8 {
    return failEarlyLine(err_w, jsonAsked(args), f);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    // No core file, before anything is read: a secret's value is read into this process.
    const hardened = if (sys.disableCoreDumps()) |_| true else |err| switch (err) {
        error.LimitFailed => false,
    };
    // Each of the five signals is held off while the handler of another runs: a second signal
    // never cuts into the first one's putting the terminal back. SIGPIPE is among them so a
    // closed pipe ends the command silently (141) after restoring a prompt's terminal; the
    // engine's own socket uses SO_NOSIGPIPE / MSG_NOSIGNAL and never raises SIGPIPE.
    const signals = [_]std.posix.SIG{ .INT, .TERM, .HUP, .QUIT };
    var mask = std.posix.sigemptyset();
    for (signals) |sig| std.posix.sigaddset(&mask, sig);
    std.posix.sigaddset(&mask, .PIPE);
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = mask,
        .flags = 0,
    };
    for (signals) |sig| std.posix.sigaction(sig, &act, null);
    var pipe_act: std.posix.Sigaction = .{
        .handler = .{ .handler = onPipe },
        .mask = mask,
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &pipe_act, null);
    // A standard descriptor left closed is opened on /dev/null, before anything else opens one:
    // else the engine's socket could take its number, and be read as standard input.
    for ([_]sys.Fd{ std.c.STDIN_FILENO, std.c.STDOUT_FILENO, std.c.STDERR_FILENO }) |fd| {
        if (sys.isOpen(fd)) continue;
        _ = std.c.open("/dev/null", .{ .ACCMODE = if (fd == std.c.STDIN_FILENO) .RDONLY else .WRONLY });
    }
    const gpa = std.heap.c_allocator;
    var err_buf: [4096]u8 = undefined;
    var err_w: FdWriter = .init(std.c.STDERR_FILENO, &err_buf);
    var out_buf: [16384]u8 = undefined;
    var out_w: FdWriter = .init(std.c.STDOUT_FILENO, &out_buf);

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    var it = init.args.iterate();
    _ = it.next();
    if (!hardened) return failEarly(&err_w.interface, init.args, .core_dumps_on);
    while (it.next()) |a| args.append(gpa, a) catch |err| switch (err) {
        error.OutOfMemory => return failEarly(&err_w.interface, init.args, .out_of_memory),
    };

    var cwd_buf: [sys.path_max]u8 = undefined;
    const cwd: ?[]const u8 = if (std.c.getcwd(&cwd_buf, cwd_buf.len)) |p| std.mem.sliceTo(p, 0) else null;

    const world: World = .{
        .gpa = gpa,
        .out = &out_w.interface,
        .err = &err_w.interface,
        .env = default_data.Env.process,
        .stdin = std.c.STDIN_FILENO,
        .cwd = cwd,
        .stop = &stop,
        .following = &following,
        .follow_fd = &follow_fd,
        .width = if (sys.terminalColumns(std.c.STDOUT_FILENO)) |cols| @max(cols, text.width_min) else 100,
    };
    return run(&world, args.items);
}

test "early failures before argument parsing exit 2 in text and JSON" {
    const testing = std.testing;
    for ([_]Failure{ .core_dumps_on, .out_of_memory }) |f| {
        var text_buf: [512]u8 = undefined;
        var text_w: Writer = .fixed(&text_buf);
        try testing.expectEqual(@as(u8, 2), failEarlyLine(&text_w, false, f));
        try testing.expect(std.mem.startsWith(u8, text_w.buffered(), "silo: "));
        try testing.expect(std.mem.indexOf(u8, text_w.buffered(), failure.about(f)) != null);

        var json_buf: [512]u8 = undefined;
        var json_w: Writer = .fixed(&json_buf);
        try testing.expectEqual(@as(u8, 2), failEarlyLine(&json_w, true, f));
        var want_buf: [128]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "\"error\":\"{s}\",\"exit\":2", .{failure.nameOf(f)});
        try testing.expect(std.mem.indexOf(u8, json_w.buffered(), want) != null);
    }
}

test {
    _ = table;
    _ = parse;
    _ = time;
    _ = failure;
    _ = text;
    _ = jsonl;
    _ = help;
    _ = manifest;
    _ = secret_input;
    _ = calls;
}
