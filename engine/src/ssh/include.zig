//! The one line Silo adds to the user's own SSH settings, with the user's yes: an `Include` of the
//! managed entries file (`agent-programs-reach-every-computer`). It goes first in the file, since
//! ssh takes the first value of an option and an `Include` inside a `Host` or `Match` block is
//! only conditional. Nothing else of the file is read as a setting or changed: every other byte
//! stays as it is.
//!
//! The file is the user's, and may be a link to one in a dotfiles repository. A link, a file that
//! is not a regular file, one that is not the user's, or one that others can write is never
//! rewritten: the rename would replace the link, or put the user's file where an attacker could
//! have changed it. The result of a refusal is said, and nothing is written.

const std = @import("std");
const io = @import("io");
const names = @import("names.zig");

const sys = io.sys;

/// The largest settings file read.
pub const config_max = 1 << 20;
/// The longest line of `Include`: its keyword, a space, and a path between quotes.
pub const line_max = names.path_max + 16;

pub const Error = error{
    /// The path of the include file is not one `names.zig` takes.
    BadPath,
    /// The settings file is a link, a directory or another file that is not a regular one.
    NotRegular,
    /// Another user owns it.
    NotYours,
    /// Group or others can write it.
    WritableByOthers,
    TooLarge,
    OutOfMemory,
    ReadFailed,
    WriteFailed,
    NameTooLong,
};

/// Where the include line stands in the settings file.
pub const State = enum {
    /// The file is not there, or does not hold the line.
    absent,
    /// The line is the first setting of the file: it applies to every host.
    first,
    /// The line is in the file, after another setting, inside or after a `Host` or `Match`.
    misplaced,
};

/// The line, `Include "<path>"`, in `buf`.
pub fn lineOf(buf: *[line_max]u8, include_path: []const u8) error{BadPath}![]const u8 {
    if (!names.validPath(include_path)) return error.BadPath;
    return std.fmt.bufPrint(buf, "Include \"{s}\"", .{include_path}) catch |err| switch (err) {
        error.NoSpaceLeft => error.BadPath,
    };
}

/// What `text` says of `line`: the first line that is neither blank nor a comment decides.
pub fn stateIn(text: []const u8, line: []const u8) State {
    var seen_first = false;
    var found = false;
    var first = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or l[0] == '#') continue;
        const is_ours = std.mem.eql(u8, l, line);
        if (!seen_first) {
            seen_first = true;
            first = is_ours;
        }
        if (is_ours) found = true;
    }
    if (!found) return .absent;
    return if (first) .first else .misplaced;
}

/// `text` with `line` first: every other copy of it removed, every other byte kept.
fn withFirst(out: *std.Io.Writer, text: []const u8, line: []const u8) std.Io.Writer.Error!void {
    try out.print("{s}\n", .{line});
    try copyWithout(out, text, line);
}

fn copyWithout(out: *std.Io.Writer, text: []const u8, line: []const u8) std.Io.Writer.Error!void {
    var at: usize = 0;
    while (at < text.len) {
        const end = if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |n| n + 1 else text.len;
        const raw = text[at..end];
        if (!std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r\n"), line)) try out.writeAll(raw);
        at = end;
    }
}

/// The settings file as the check reads it: the text, or null when the file is not there.
fn readConfig(gpa: std.mem.Allocator, config: [:0]const u8) Error!?[]u8 {
    const info = sys.stat(config) catch |err| switch (err) {
        error.NotFound => return null,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    switch (info.kind) {
        .file => {},
        .symlink, .directory, .socket, .other => return error.NotRegular,
    }
    if (info.uid != sys.geteuid()) return error.NotYours;
    if (info.mode & 0o022 != 0) return error.WritableByOthers;
    return sys.readFileAlloc(gpa, config, config_max) catch |err| switch (err) {
        error.TooLarge => error.TooLarge,
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.ReadFailed => error.ReadFailed,
    };
}

/// Where the include line of `include_path` stands in the settings file `config`.
pub fn state(gpa: std.mem.Allocator, config: [:0]const u8, include_path: []const u8) Error!State {
    var line_buf: [line_max]u8 = undefined;
    const line = try lineOf(&line_buf, include_path);
    const text = (try readConfig(gpa, config)) orelse return .absent;
    defer gpa.free(text);
    return stateIn(text, line);
}

/// Makes the include line the first setting of the settings file `config`, which is made when it
/// is not there, in `ssh_dir`, private to the user. Written whole by one rename. Returns whether
/// the file changed.
pub fn install(gpa: std.mem.Allocator, ssh_dir: [:0]const u8, config_name: []const u8, include_path: []const u8) Error!bool {
    if (!names.validFileName(config_name)) return error.BadPath;
    var line_buf: [line_max]u8 = undefined;
    const line = try lineOf(&line_buf, include_path);
    var config_buf: sys.PathBuf = undefined;
    const config = sys.pathZ(&config_buf, "{s}/{s}", .{ ssh_dir, config_name }) catch return error.NameTooLong;
    const loaded = try readConfig(gpa, config);
    defer if (loaded) |t| gpa.free(t);
    const text: []const u8 = loaded orelse "";
    if (stateIn(text, line) == .first) return false;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    withFirst(&out.writer, text, line) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    sys.mkdirPrivate(ssh_dir) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
    };
    sys.writeFileAtomic(ssh_dir, config_name, out.written()) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    return true;
}

/// Removes every copy of the include line from the settings file, and nothing else. Returns
/// whether the file changed.
pub fn uninstall(gpa: std.mem.Allocator, ssh_dir: [:0]const u8, config_name: []const u8, include_path: []const u8) Error!bool {
    if (!names.validFileName(config_name)) return error.BadPath;
    var line_buf: [line_max]u8 = undefined;
    const line = try lineOf(&line_buf, include_path);
    var config_buf: sys.PathBuf = undefined;
    const config = sys.pathZ(&config_buf, "{s}/{s}", .{ ssh_dir, config_name }) catch return error.NameTooLong;
    const text = (try readConfig(gpa, config)) orelse return false;
    defer gpa.free(text);
    if (stateIn(text, line) == .absent) return false;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    copyWithout(&out.writer, text, line) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    sys.writeFileAtomic(ssh_dir, config_name, out.written()) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    return true;
}

const testing = std.testing;
const testdir = @import("testdir.zig");

const inc = "/Users/me/Library/Application Support/Silo/ssh/silo.conf";
const inc_line = "Include \"" ++ inc ++ "\"";

fn writeFile(path: [:0]const u8, bytes: []const u8, mode: u32) !void {
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
    try sys.chmod(path, @intCast(mode));
}

fn readAll(path: [:0]const u8) ![]u8 {
    return sys.readFileAlloc(testing.allocator, path, 1 << 16);
}

test "the line is found first only when no other setting stands before it" {
    try testing.expectEqual(State.absent, stateIn("", inc_line));
    try testing.expectEqual(State.absent, stateIn("Host a\n  User x\n", inc_line));
    try testing.expectEqual(State.first, stateIn(inc_line ++ "\nHost a\n", inc_line));
    try testing.expectEqual(State.first, stateIn("# note\n\n  " ++ inc_line ++ "  \r\nHost a\n", inc_line));
    try testing.expectEqual(State.misplaced, stateIn("Host a\n" ++ inc_line ++ "\n", inc_line));
    try testing.expectEqual(State.misplaced, stateIn("Include other\n" ++ inc_line ++ "\n", inc_line));
    // A commented copy is no copy.
    try testing.expectEqual(State.absent, stateIn("# " ++ inc_line ++ "\n", inc_line));
    // Another path is another line.
    try testing.expectEqual(State.absent, stateIn("Include \"/other\"\n", inc_line));
}

test "the include line is put first and every other byte stays" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});

    // No file, no directory: both are made, and the file holds only the line.
    try testing.expect(try install(testing.allocator, dir, "config", inc));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(inc_line ++ "\n", got);
        try testing.expectEqual(@as(u32, 0o700), (try sys.stat(dir)).mode & 0o777);
        try testing.expectEqual(@as(u32, 0o600), (try sys.stat(file)).mode & 0o777);
    }
    // Run twice: nothing changes.
    try testing.expect(!try install(testing.allocator, dir, "config", inc));

    // An existing file keeps its bytes, CRLF and a last line with no newline included.
    const original = "# mine\nHost *\n  SendEnv LANG\r\n  User me\r\nHost b\n  Port 2";
    try writeFile(file, original, 0o644);
    try testing.expectEqual(State.absent, try state(testing.allocator, file, inc));
    try testing.expect(try install(testing.allocator, dir, "config", inc));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(inc_line ++ "\n" ++ original, got);
    }
    try testing.expectEqual(State.first, try state(testing.allocator, file, inc));
    // Uninstall gives the original back, byte for byte.
    try testing.expect(try uninstall(testing.allocator, dir, "config", inc));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(original, got);
    }
    try testing.expect(!try uninstall(testing.allocator, dir, "config", inc));

    // A copy inside a `Host` block is moved to the front, and is the only one left.
    const inside = "Host x\n  " ++ inc_line ++ "\n  User y\n";
    try writeFile(file, inside, 0o600);
    try testing.expectEqual(State.misplaced, try state(testing.allocator, file, inc));
    try testing.expect(try install(testing.allocator, dir, "config", inc));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(inc_line ++ "\nHost x\n  User y\n", got);
    }
    // Nothing is left beside the file.
    const left = try sys.listDir(testing.allocator, dir);
    defer sys.freeNames(testing.allocator, left);
    try testing.expectEqual(@as(usize, 1), left.len);
}

test "a settings file that is a link, or not the user's to trust, is never rewritten" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});
    var real_buf: sys.PathBuf = undefined;
    const real = try sys.pathZ(&real_buf, "{s}/dotfiles-config", .{td.path()});
    try writeFile(real, "Host a\n", 0o600);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(real.ptr, file.ptr));
    try testing.expectError(error.NotRegular, install(testing.allocator, dir, "config", inc));
    try testing.expectError(error.NotRegular, uninstall(testing.allocator, dir, "config", inc));
    try testing.expectError(error.NotRegular, state(testing.allocator, file, inc));
    // The target is untouched, and the link is still a link.
    const got = try readAll(real);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("Host a\n", got);
    try testing.expectEqual(sys.Info.Kind.symlink, (try sys.stat(file)).kind);
    try sys.unlink(file);

    // Writable by the group or by others.
    try writeFile(file, "Host a\n", 0o666);
    try testing.expectError(error.WritableByOthers, install(testing.allocator, dir, "config", inc));
    try sys.chmod(file, 0o620);
    try testing.expectError(error.WritableByOthers, install(testing.allocator, dir, "config", inc));
    try sys.chmod(file, 0o644);
    try testing.expect(try install(testing.allocator, dir, "config", inc));

    // A directory where the file should be.
    try sys.unlink(file);
    try sys.mkdirPrivate(file);
    try testing.expectError(error.NotRegular, install(testing.allocator, dir, "config", inc));
    try sys.rmdir(file);
    try sys.unlink(real);
}

test "a hostile include path or file name is refused before anything is read" {
    var td = try testdir.make();
    defer td.remove();
    for ([_][]const u8{ "relative", "/a\nHost *", "/a\"b", "/a%db", "/x/../y" }) |p| {
        try testing.expectError(error.BadPath, install(testing.allocator, td.path(), "config", p));
    }
    try testing.expectError(error.BadPath, install(testing.allocator, td.path(), "../config", inc));
    const left = try sys.listDir(testing.allocator, td.path());
    defer sys.freeNames(testing.allocator, left);
    try testing.expectEqual(@as(usize, 0), left.len);
}

test "a settings file too large is refused" {
    var td = try testdir.make();
    defer td.remove();
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{td.path()});
    const big = try testing.allocator.alloc(u8, config_max + 1);
    defer testing.allocator.free(big);
    @memset(big, '#');
    try writeFile(file, big, 0o600);
    try testing.expectError(error.TooLarge, install(testing.allocator, td.path(), "config", inc));
    try sys.unlink(file);
}
