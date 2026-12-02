//! The program and the arguments of the process that started `silo proxy`: ssh runs its
//! `ProxyCommand` as a child, and `guard.zig` reads the ssh command line to know what that
//! connection would forward. On macOS the system gives them as `KERN_PROCARGS2`, a buffer of
//! the process's `argc` (an `int`), the path it was executed as and its zero bytes of padding,
//! its `argc` arguments, each ended by a zero byte, and then its environment, which is never
//! read here. On Linux, `/proc/<pid>/cmdline` holds the arguments and `/proc/<pid>/exe` the path,
//! and are put in the same form. The buffer is of a size this file fixes, and what does not fit
//! is refused, not cut: a command line cut in the middle would be read as another.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");

const sys = io.sys;
const c = std.c;

/// The most arguments read; a process with more is refused.
pub const args_max = 512;
/// The largest buffer asked of the system.
pub const buffer_max = 512 * 1024;

pub const ParseError = error{
    /// The buffer ends before its `argc` arguments end.
    Truncated,
    /// `argc` is not a count of arguments the process had: below one.
    BadCount,
    TooManyArguments,
};

pub const Parsed = struct {
    /// The path the process was executed as.
    exec_path: []const u8,
    /// Its arguments, the first being how it was named.
    args: []const []const u8,
};

/// Reads a `KERN_PROCARGS2` buffer. The strings are slices of `buf`, and the arguments are put
/// in `storage`. An environment after the arguments is left unread. A zero byte that follows the
/// executed path as padding is skipped before the first argument, so an empty first argument
/// cannot be told from it: ssh is always named.
pub fn parse(buf: []const u8, storage: *[args_max][]const u8) ParseError!Parsed {
    if (buf.len < @sizeOf(i32)) return error.Truncated;
    const argc = std.mem.readInt(i32, buf[0..4], builtin.cpu.arch.endian());
    if (argc < 1) return error.BadCount;
    if (argc > args_max) return error.TooManyArguments;
    const want: usize = @intCast(argc);
    const exec_end = std.mem.indexOfScalarPos(u8, buf, 4, 0) orelse return error.Truncated;
    const exec_path = buf[4..exec_end];
    var at = exec_end;
    while (at < buf.len and buf[at] == 0) at += 1;
    var n: usize = 0;
    while (n < want) : (n += 1) {
        if (at >= buf.len) return error.Truncated;
        const end = std.mem.indexOfScalarPos(u8, buf, at, 0) orelse return error.Truncated;
        storage[n] = buf[at..end];
        at = end + 1;
    }
    return .{ .exec_path = exec_path, .args = storage[0..want] };
}

pub const FetchError = error{
    /// The process is gone, or is not the user's to read.
    Unreadable,
    /// The arguments and the environment do not fit `buffer_max`.
    TooLarge,
};

const kern_procargs2 = 49;

/// The bytes the system holds of the arguments of `pid`, in `buf`, in the form `parse` reads.
pub fn fetch(pid: c.pid_t, buf: []u8) FetchError![]const u8 {
    if (pid <= 0) return error.Unreadable;
    if (sys.is_darwin) {
        const mib = [3]c_int{ c.CTL.KERN, kern_procargs2, @intCast(pid) };
        var size: usize = buf.len;
        if (c.sysctl(&mib, mib.len, buf.ptr, &size, null, 0) != 0) {
            return switch (c.errno(@as(c_int, -1))) {
                .NOMEM => error.TooLarge,
                else => error.Unreadable,
            };
        }
        // A buffer filled to the last byte may have been cut.
        if (size >= buf.len) return error.TooLarge;
        return buf[0..size];
    }
    return fetchProc(pid, buf);
}

/// The Linux form: `/proc/<pid>/exe` and `/proc/<pid>/cmdline`, put in the layout of the Mac.
fn fetchProc(pid: c.pid_t, buf: []u8) FetchError![]const u8 {
    if (buf.len < 8) return error.TooLarge;
    var exe_buf: sys.PathBuf = undefined;
    const exe_link = sys.pathZ(&exe_buf, "/proc/{d}/exe", .{pid}) catch return error.Unreadable;
    var path_buf: [sys.path_max]u8 = undefined;
    const got = c.readlink(exe_link.ptr, &path_buf, path_buf.len);
    if (got < 0) return error.Unreadable;
    const exe_len: usize = @intCast(got);
    if (exe_len >= path_buf.len or exe_len + 6 > buf.len) return error.TooLarge;
    @memcpy(buf[4 .. 4 + exe_len], path_buf[0..exe_len]);
    buf[4 + exe_len] = 0;
    const head = 4 + exe_len + 1;
    var cmd_buf: sys.PathBuf = undefined;
    const cmd = sys.pathZ(&cmd_buf, "/proc/{d}/cmdline", .{pid}) catch return error.Unreadable;
    const fd = sys.open(cmd, .read) catch return error.Unreadable;
    defer sys.close(fd);
    const n = sys.readFull(fd, buf[head..]) catch return error.Unreadable;
    if (n >= buf.len - head) return error.TooLarge;
    var argc: i32 = 0;
    for (buf[head .. head + n]) |ch| {
        if (ch == 0) argc += 1;
    }
    std.mem.writeInt(i32, buf[0..4], argc, builtin.cpu.arch.endian());
    return buf[0 .. head + n];
}

/// The arguments of the process that started this one, read into `buf` and `storage`.
pub const Failure = FetchError || ParseError;

pub fn ofParent(buf: []u8, storage: *[args_max][]const u8) Failure!Parsed {
    return ofPid(c.getppid(), buf, storage);
}

pub fn ofPid(pid: c.pid_t, buf: []u8, storage: *[args_max][]const u8) Failure!Parsed {
    const raw = try fetch(pid, buf);
    return parse(raw, storage);
}

/// The last part of a path.
pub fn baseName(path: []const u8) []const u8 {
    const at = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[at + 1 ..];
}

const testing = std.testing;

/// A buffer as the system makes it, in `out`.
fn build(out: []u8, argc: i32, exec: []const u8, pad: usize, rest: []const u8) []const u8 {
    std.mem.writeInt(i32, out[0..4], argc, builtin.cpu.arch.endian());
    var at: usize = 4;
    @memcpy(out[at .. at + exec.len], exec);
    at += exec.len;
    @memset(out[at .. at + 1 + pad], 0);
    at += 1 + pad;
    @memcpy(out[at .. at + rest.len], rest);
    return out[0 .. at + rest.len];
}

test "arguments are read after the executed path and its padding, and the environment is left" {
    var buf: [256]u8 = undefined;
    var storage: [args_max][]const u8 = undefined;
    const raw = build(&buf, 3, "/usr/bin/ssh", 3, "ssh\x00-L\x00main\x00HOME=/x\x00A=b\x00");
    const p = try parse(raw, &storage);
    try testing.expectEqualStrings("/usr/bin/ssh", p.exec_path);
    try testing.expectEqual(@as(usize, 3), p.args.len);
    try testing.expectEqualStrings("ssh", p.args[0]);
    try testing.expectEqualStrings("-L", p.args[1]);
    try testing.expectEqualStrings("main", p.args[2]);

    // No padding at all.
    const raw0 = build(&buf, 1, "/usr/bin/ssh", 0, "ssh\x00");
    try testing.expectEqual(@as(usize, 1), (try parse(raw0, &storage)).args.len);

    // An empty argument after the first is kept, so a command line is not shifted.
    const raw1 = build(&buf, 4, "/usr/bin/ssh", 1, "ssh\x00\x00-p\x002222\x00");
    const q = try parse(raw1, &storage);
    try testing.expectEqual(@as(usize, 4), q.args.len);
    try testing.expectEqualStrings("", q.args[1]);
    try testing.expectEqualStrings("2222", q.args[3]);

    // Fewer arguments than `argc` says are not completed from the environment's end: the buffer
    // is refused when its last string has no end.
    const raw2 = build(&buf, 2, "/usr/bin/ssh", 0, "ssh\x00-L");
    try testing.expectError(error.Truncated, parse(raw2, &storage));
}

test "a buffer that is short, cut or wrong is refused and never read past its end" {
    var buf: [256]u8 = undefined;
    var storage: [args_max][]const u8 = undefined;
    try testing.expectError(error.Truncated, parse("", &storage));
    try testing.expectError(error.Truncated, parse("\x01\x00\x00", &storage));
    // `argc` of 0, negative, and above what is read.
    try testing.expectError(error.BadCount, parse(build(&buf, 0, "/usr/bin/ssh", 0, "ssh\x00"), &storage));
    try testing.expectError(error.BadCount, parse(build(&buf, -1, "/usr/bin/ssh", 0, "ssh\x00"), &storage));
    try testing.expectError(error.BadCount, parse(build(&buf, std.math.minInt(i32), "/usr/bin/ssh", 0, "ssh\x00"), &storage));
    try testing.expectError(error.TooManyArguments, parse(build(&buf, args_max + 1, "/usr/bin/ssh", 0, "ssh\x00"), &storage));
    try testing.expectError(error.TooManyArguments, parse(build(&buf, std.math.maxInt(i32), "/usr/bin/ssh", 0, "ssh\x00"), &storage));
    // The executed path never ends.
    var no_end = [_]u8{ 1, 0, 0, 0, '/', 'u', 's', 'r' };
    try testing.expectError(error.Truncated, parse(&no_end, &storage));
    // The path ends and nothing follows.
    try testing.expectError(error.Truncated, parse(build(&buf, 1, "/usr/bin/ssh", 4, ""), &storage));
    // The count is larger than the arguments present.
    try testing.expectError(error.Truncated, parse(build(&buf, 5, "/usr/bin/ssh", 0, "ssh\x00a\x00b\x00"), &storage));
    // Every prefix of a good buffer is refused, none read past its end.
    const good = build(&buf, 3, "/usr/bin/ssh", 2, "ssh\x00-L\x00main\x00");
    var cut: usize = 0;
    while (cut < good.len) : (cut += 1) {
        try testing.expectError(error.Truncated, parse(good[0..cut], &storage));
    }
    _ = try parse(good, &storage);
}

test "many arguments up to the limit are read, with a buffer that holds them" {
    var big: [args_max * 4 + 64]u8 = undefined;
    var storage: [args_max][]const u8 = undefined;
    var rest: [args_max * 2]u8 = undefined;
    for (0..args_max) |i| {
        rest[i * 2] = 'a';
        rest[i * 2 + 1] = 0;
    }
    const raw = build(&big, args_max, "/usr/bin/ssh", 0, &rest);
    const p = try parse(raw, &storage);
    try testing.expectEqual(@as(usize, args_max), p.args.len);
}

test "the arguments of this very process are read from the system" {
    const buf = try testing.allocator.alloc(u8, buffer_max);
    defer testing.allocator.free(buf);
    var storage: [args_max][]const u8 = undefined;
    const p = try ofPid(c.getpid(), buf, &storage);
    try testing.expect(p.args.len >= 1);
    try testing.expect(p.exec_path.len > 0);
    try testing.expectEqualStrings(baseName(p.exec_path), baseName(p.args[0]));
    // The parent, which is the build's runner or a shell, is readable too.
    _ = try ofParent(buf, &storage);
}

test "a process that is not there, or a buffer too small for it, is refused" {
    var tiny: [16]u8 = undefined;
    try testing.expectError(error.Unreadable, fetch(0, &tiny));
    try testing.expectError(error.Unreadable, fetch(-5, &tiny));
    try testing.expectError(error.TooLarge, fetch(c.getpid(), &tiny));
    var buf: [4096]u8 = undefined;
    try testing.expectError(error.Unreadable, fetch(std.math.maxInt(c.pid_t) - 1, &buf));
}

test "the base name is the last part of a path" {
    try testing.expectEqualStrings("ssh", baseName("/usr/bin/ssh"));
    try testing.expectEqualStrings("ssh", baseName("ssh"));
    try testing.expectEqualStrings("", baseName("/usr/bin/"));
}
