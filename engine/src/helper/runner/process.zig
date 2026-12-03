//! What `silo-helper` needs of its own process, whichever way it runs: where its program is, which
//! libkrun it opens, a pipe that SIGTERM and SIGINT write to, and a pseudo-terminal for the
//! guest's console.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");

const c = std.c;
const sys = io.sys;

pub const Fd = sys.Fd;

const is_darwin = builtin.os.tag.isDarwin();

extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;
extern "c" fn openpty(master: *c_int, slave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const anyopaque) c_int;

pub const ExePathError = error{ NotFound, NameTooLong };

/// The full path of this program, links resolved, in `buf`.
pub fn selfExePath(buf: *sys.PathBuf) ExePathError![:0]const u8 {
    var raw: sys.PathBuf = @splat(0);
    if (is_darwin) {
        var size: u32 = raw.len;
        if (_NSGetExecutablePath(&raw, &size) != 0) return error.NameTooLong;
    } else {
        const n = c.readlink("/proc/self/exe", &raw, raw.len);
        if (n <= 0) return error.NotFound;
        const len: usize = @intCast(n);
        if (len >= raw.len) return error.NameTooLong;
        raw[len] = 0;
    }
    const given = std.mem.sliceTo(&raw, 0);
    var real: [sys.path_max]u8 = undefined;
    const resolved = sys.realpath(raw[0..given.len :0], &real) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.NotFound,
    };
    return sys.pathZ(buf, "{s}", .{resolved}) catch |err| switch (err) {
        error.NameTooLong => error.NameTooLong,
    };
}

/// The directory of a path: everything before its last `/`, or `.` when it has none.
pub fn dirOf(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return ".";
    if (slash == 0) return "/";
    return path[0..slash];
}

/// Where libkrun is, in the order the helper looks: the path given with `--libkrun`, else
/// `$SILO_LIBKRUN` when set and not empty, else `libkrun.dylib` beside the program when there is
/// one, else `@executable_path/../Frameworks/libkrun.dylib`, which `dlopen` reads from the app
/// bundle's layout.
pub fn libkrunPath(buf: *sys.PathBuf, given: ?[]const u8, env: ?[]const u8, exe: ?[]const u8) error{NameTooLong}![:0]const u8 {
    if (given) |g| return sys.pathZ(buf, "{s}", .{g});
    if (env) |e| {
        if (e.len > 0) return sys.pathZ(buf, "{s}", .{e});
    }
    if (exe) |p| {
        const sibling = try sys.pathZ(buf, "{s}/libkrun.dylib", .{dirOf(p)});
        if (sys.stat(sibling)) |info| switch (info.kind) {
            .file, .symlink => return sibling,
            .directory, .socket, .other => {},
        } else |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => {},
        }
    }
    return sys.pathZ(buf, "@executable_path/../Frameworks/libkrun.dylib", .{});
}

/// A file the helper needs, found the way `libkrunPath` finds libkrun: given, else from the
/// environment when set and not empty, else at `beside` relative to the program's directory.
pub fn assetPath(buf: *sys.PathBuf, given: ?[]const u8, env: ?[]const u8, exe: ?[]const u8, beside: []const u8) error{ NameTooLong, NotFound }![:0]const u8 {
    if (given) |g| return sys.pathZ(buf, "{s}", .{g});
    if (env) |e| {
        if (e.len > 0) return sys.pathZ(buf, "{s}", .{e});
    }
    const p = exe orelse return error.NotFound;
    return sys.pathZ(buf, "{s}/{s}", .{ dirOf(p), beside });
}

/// The write end of the pipe SIGTERM and SIGINT wake: a signal handler may only write.
var stop_fd = std.atomic.Value(c_int).init(-1);

fn onStopSignal(_: std.posix.SIG) callconv(.c) void {
    const fd = stop_fd.load(.acquire);
    if (fd < 0) return;
    const b = [1]u8{1};
    _ = c.write(fd, &b, 1);
}

/// SIGTERM and SIGINT write a byte to `wake`, which a thread of the helper watches and answers
/// with a clean stop; SIGPIPE is ignored, so a write to a peer that left fails rather than ends
/// the helper. `wake` must outlive the process's handling of the two signals.
pub fn catchStopSignals(wake: *const sys.Wake) void {
    stop_fd.store(wake.write_fd, .release);
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = onStopSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);
    act.handler = .{ .handler = std.posix.SIG.IGN };
    std.posix.sigaction(.PIPE, &act, null);
}

/// SIGTERM and SIGINT no longer write anywhere: their pipe is about to close.
pub fn releaseStopSignals() void {
    stop_fd.store(-1, .release);
}

/// A pseudo-terminal for the guest's console: libkrun takes the slave end as hvc0, the helper
/// reads the master end.
pub const Pty = struct {
    master: Fd,
    slave: Fd,

    pub fn open() error{Unavailable}!Pty {
        var p: Pty = .{ .master = -1, .slave = -1 };
        if (openpty(&p.master, &p.slave, null, null, null) != 0) return error.Unavailable;
        for ([_]Fd{ p.master, p.slave }) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        return p;
    }

    pub fn close(p: *Pty) void {
        if (p.master >= 0) sys.close(p.master);
        if (p.slave >= 0) sys.close(p.slave);
        p.master = -1;
        p.slave = -1;
    }
};

const testing = std.testing;

test "libkrun is the path given, else the environment's, else beside the program, else in the bundle" {
    var buf: sys.PathBuf = undefined;
    try testing.expectEqualStrings("/a/libkrun.dylib", try libkrunPath(&buf, "/a/libkrun.dylib", "/e/k.dylib", "/x/silo-helper"));
    try testing.expectEqualStrings("/e/k.dylib", try libkrunPath(&buf, null, "/e/k.dylib", "/x/silo-helper"));
    // A variable set to nothing counts as not set.
    try testing.expectEqualStrings("@executable_path/../Frameworks/libkrun.dylib", try libkrunPath(&buf, null, "", "/nowhere-at-all/silo-helper"));
    try testing.expectEqualStrings("@executable_path/../Frameworks/libkrun.dylib", try libkrunPath(&buf, null, null, null));
    // A real file beside the program is taken.
    const dir = try @import("helper_daemon").lock.TestDir.make();
    defer dir.remove();
    var lib_buf: sys.PathBuf = undefined;
    const lib = try sys.pathZ(&lib_buf, "{s}/libkrun.dylib", .{dir.path()});
    const fd = try sys.open(lib, .write_create);
    sys.close(fd);
    defer sys.unlink(lib) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    var exe_buf: sys.PathBuf = undefined;
    const exe = try sys.pathZ(&exe_buf, "{s}/silo-helper", .{dir.path()});
    try testing.expectEqualStrings(lib, try libkrunPath(&buf, null, null, exe));
}

test "an asset is given, else from the environment, else beside the program" {
    var buf: sys.PathBuf = undefined;
    try testing.expectEqualStrings("/k/Image", try assetPath(&buf, "/k/Image", "/e/Image", "/x/silo-helper", "../Resources/Image"));
    try testing.expectEqualStrings("/e/Image", try assetPath(&buf, null, "/e/Image", "/x/silo-helper", "../Resources/Image"));
    try testing.expectEqualStrings("/x/../Resources/Image", try assetPath(&buf, null, "", "/x/silo-helper", "../Resources/Image"));
    try testing.expectError(error.NotFound, assetPath(&buf, null, null, null, "gvproxy"));
    try testing.expectEqualStrings("/", dirOf("/silo-helper"));
    try testing.expectEqualStrings(".", dirOf("silo-helper"));
}

test "this program's own path names a file that exists" {
    var buf: sys.PathBuf = undefined;
    const p = try selfExePath(&buf);
    try testing.expect(p.len > 0 and p[0] == '/');
    const info = try sys.stat(p);
    switch (info.kind) {
        .file => {},
        .directory, .socket, .symlink, .other => return error.TestUnexpectedResult,
    }
}

test "a stop signal writes to the helper's pipe, and nothing once released" {
    var wake = try sys.Wake.init();
    defer wake.deinit();
    catchStopSignals(&wake);
    defer releaseStopSignals();
    try testing.expectEqual(@as(c_int, 0), c.raise(.TERM));
    var b: [4]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), c.read(wake.read_fd, &b, b.len));
    releaseStopSignals();
    try testing.expectEqual(@as(c_int, 0), c.raise(.INT));
    try testing.expect(c.read(wake.read_fd, &b, b.len) < 0);
}

test "a console pty is two terminals the helper owns" {
    var p = try Pty.open();
    defer p.close();
    try testing.expectEqual(@as(c_int, 1), c.isatty(p.slave));
    try testing.expectEqual(@as(c_int, 1), c.isatty(p.master));
}
