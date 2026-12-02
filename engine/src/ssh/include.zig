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
    /// Another run holds the lock on the settings.
    Busy,
    /// A `Host` line of the settings names one of the computers: the include would take its name.
    AliasCollision,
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

/// The settings file as it was read.
const Loaded = struct {
    text: []u8,
    /// Its permissions, which a rewrite keeps.
    mode: u32,
};

/// What a read of the settings is for. Looking at them follows a link, which a dotfiles manager
/// makes of them, to the file it names; that file may be root's, as in a store no one writes.
/// Rewriting them never does: the rename would replace the link, so a link is refused.
const Access = enum { look, rewrite };

/// Opens `config` and reads it through the descriptor it opened, so that what was checked is
/// what was read: a regular file, the user's (and for a look, root's), and no one else's to
/// write. The file itself is never opened through a link. Null when it is not there.
fn readConfig(gpa: std.mem.Allocator, config: [:0]const u8, access: Access) Error!?Loaded {
    var real_buf: sys.PathBuf = undefined;
    const path: [:0]const u8 = switch (access) {
        .rewrite => config,
        .look => blk: {
            var resolved_buf: [sys.path_max]u8 = undefined;
            const resolved = sys.realpath(config, &resolved_buf) catch |err| switch (err) {
                error.NotFound => return null,
                error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
                error.NameTooLong => return error.NameTooLong,
            };
            break :blk sys.pathZ(&real_buf, "{s}", .{resolved}) catch return error.NameTooLong;
        },
    };
    const fd = sys.open(path, .read) catch |err| switch (err) {
        error.NotFound => return null,
        error.NameTooLong => return error.NameTooLong,
        // Opening refuses a link and anything that is not a regular file the same way as a file
        // it may not read: what it is says which.
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => {
            const info = sys.stat(path) catch return error.ReadFailed;
            return switch (info.kind) {
                .file => error.ReadFailed,
                .symlink, .directory, .socket, .other => error.NotRegular,
            };
        },
    };
    defer sys.close(fd);
    const info = sys.fstat(fd) catch return error.ReadFailed;
    switch (info.kind) {
        .file => {},
        .symlink, .directory, .socket, .other => return error.NotRegular,
    }
    const yours = info.uid == sys.geteuid() or (access == .look and info.uid == 0);
    if (!yours) return error.NotYours;
    if (info.mode & 0o022 != 0) return error.WritableByOthers;
    if (info.size > config_max) return error.TooLarge;
    const size: usize = @intCast(info.size);
    const text = try gpa.alloc(u8, size);
    errdefer gpa.free(text);
    const n = sys.readFull(fd, text) catch return error.ReadFailed;
    if (n != size) return error.ReadFailed;
    return .{ .text = text, .mode = info.mode & 0o777 };
}

/// Where the include line of `include_path` stands in the settings file `config`.
pub fn state(gpa: std.mem.Allocator, config: [:0]const u8, include_path: []const u8) Error!State {
    var line_buf: [line_max]u8 = undefined;
    const line = try lineOf(&line_buf, include_path);
    const loaded = (try readConfig(gpa, config, .look)) orelse return .absent;
    defer gpa.free(loaded.text);
    return stateIn(loaded.text, line);
}

// ---------------------------------------------------------------------------------------------
// Names that a computer would take from the user's settings
// ---------------------------------------------------------------------------------------------

/// Whether the ssh pattern `pattern` (`*` and `?`) matches `name`, ignoring case.
fn globMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = n;
            p += 1;
        } else if (p < pattern.len and (pattern[p] == '?' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(name[n]))) {
            p += 1;
            n += 1;
        } else if (star) |sp| {
            p = sp + 1;
            mark += 1;
            n = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Whether the pattern list item `item` (already without quotes) takes the place of `name`: a
/// pattern that names it or a set of hosts that holds it. A negated pattern excludes, and the
/// pattern that holds every host takes the place of none in particular.
fn takesPlaceOf(item: []const u8, name: []const u8) bool {
    if (item.len == 0 or item[0] == '!') return false;
    if (std.mem.eql(u8, item, "*")) return false;
    return globMatch(item, name);
}

/// The words of a settings line, split at spaces, tabs and `=`, with the quotes taken off.
const LineWords = struct {
    rest: []const u8,

    fn next(self: *LineWords) ?[]const u8 {
        const trimmed = std.mem.trimStart(u8, self.rest, " \t=");
        if (trimmed.len == 0) return null;
        if (trimmed[0] == '"') {
            const close = std.mem.indexOfScalarPos(u8, trimmed, 1, '"') orelse trimmed.len;
            self.rest = if (close < trimmed.len) trimmed[close + 1 ..] else "";
            return trimmed[1..close];
        }
        const end = std.mem.indexOfAny(u8, trimmed, " \t=") orelse trimmed.len;
        self.rest = trimmed[end..];
        return trimmed[0..end];
    }
};

/// Whether a `Match` criterion takes an argument.
fn criterionTakesArgument(name: []const u8) bool {
    const none = [_][]const u8{ "all", "canonical", "final", "!all", "!canonical", "!final" };
    for (none) |n| {
        if (std.ascii.eqlIgnoreCase(name, n)) return false;
    }
    return true;
}

/// Whether the line of settings `raw` takes the place of `name`: a `Host` line with a pattern
/// that holds it, or a `Match` line with a `host` or `originalhost` criterion that does.
fn lineTakesPlaceOf(raw: []const u8, name: []const u8) bool {
    var line = std.mem.trim(u8, raw, " \t\r");
    if (line.len == 0 or line[0] == '#') return false;
    var it: LineWords = .{ .rest = line };
    const keyword = it.next() orelse return false;
    if (std.ascii.eqlIgnoreCase(keyword, "host")) {
        while (it.next()) |item| {
            if (takesPlaceOf(item, name)) return true;
        }
        return false;
    }
    if (!std.ascii.eqlIgnoreCase(keyword, "match")) return false;
    while (it.next()) |criterion| {
        if (!criterionTakesArgument(criterion)) continue;
        const argument = it.next() orelse return false;
        const is_host = std.ascii.eqlIgnoreCase(criterion, "host") or std.ascii.eqlIgnoreCase(criterion, "originalhost");
        if (!is_host) continue;
        var patterns = std.mem.splitScalar(u8, argument, ',');
        while (patterns.next()) |item| {
            if (takesPlaceOf(item, name)) return true;
        }
    }
    line = "";
    return false;
}

/// The place in `aliases` of the first name that a `Host` or `Match host` line of the user's
/// settings `text` takes the place of. A computer with that name would answer `ssh <name>` in
/// place of the host the user has set up under it: it is refused, not shadowed. A file the
/// settings include is not read.
pub fn findCollision(text: []const u8, aliases: []const []const u8) ?usize {
    for (aliases, 0..) |name, i| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            if (lineTakesPlaceOf(raw, name)) return i;
        }
    }
    return null;
}

/// Refuses when a line of the settings file `config` takes the place of one of `aliases`. A file
/// that is not there takes no place.
pub fn checkAliases(gpa: std.mem.Allocator, config: [:0]const u8, aliases: []const []const u8) Error!void {
    const loaded = (try readConfig(gpa, config, .look)) orelse return;
    defer gpa.free(loaded.text);
    if (findCollision(loaded.text, aliases) != null) return error.AliasCollision;
}

// ---------------------------------------------------------------------------------------------
// Writing the line
// ---------------------------------------------------------------------------------------------

const lock_name = ".silo-config.lock";

/// The lock that keeps two runs from rewriting the settings at once, held for the whole of a read,
/// a change and a rename. A run that finds it taken stops: it never waits, and never writes over
/// the other's result. The file stays where it is when a run ends: one that was removed while held
/// would let a run that opened it before, and one that makes it again, each hold a lock.
const Lock = struct {
    fd: sys.Fd,

    fn take(ssh_dir: [:0]const u8) Error!Lock {
        var path_buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&path_buf, "{s}/{s}", .{ ssh_dir, lock_name }) catch return error.NameTooLong;
        const fd = sys.open(path, .read_write_create) catch |err| switch (err) {
            error.NameTooLong => return error.NameTooLong,
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
        };
        errdefer sys.close(fd);
        sys.lockExclusive(fd) catch |err| switch (err) {
            error.AlreadyLocked => return error.Busy,
            error.LockFailed => return error.WriteFailed,
        };
        return .{ .fd = fd };
    }

    /// Lets go: closing the descriptor releases the lock.
    fn release(self: *Lock) void {
        sys.close(self.fd);
    }
};

/// Writes `bytes` as `name` in `dir` in place of any file there, with `mode`: a new file beside
/// it under a name of its own, flushed, then renamed over it, then the directory flushed.
fn replaceKeeping(dir: [:0]const u8, name: []const u8, bytes: []const u8, mode: u32) Error!void {
    var tmp_name_buf: [96]u8 = undefined;
    const tmp_name = sys.uniqueName(&tmp_name_buf, ".silo-new-") catch |err| switch (err) {
        error.EntropyFailed => return error.WriteFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    var tmp_buf: sys.PathBuf = undefined;
    var dst_buf: sys.PathBuf = undefined;
    const tmp = sys.pathZ(&tmp_buf, "{s}/{s}", .{ dir, tmp_name }) catch return error.NameTooLong;
    const dst = sys.pathZ(&dst_buf, "{s}/{s}", .{ dir, name }) catch return error.NameTooLong;
    const fd = sys.open(tmp, .create_exclusive) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
    };
    var closed = false;
    errdefer {
        if (!closed) sys.close(fd);
        sys.unlink(tmp) catch |err| switch (err) {
            // The write failed and says so; the new file left beside the old one is never read.
            error.WriteFailed => {},
        };
    }
    try writeAndFlush(fd, bytes);
    sys.close(fd);
    closed = true;
    sys.chmod(tmp, @intCast(mode)) catch return error.WriteFailed;
    sys.rename(tmp, dst) catch return error.WriteFailed;
    sys.flushDir(dir) catch return error.WriteFailed;
}

fn writeAndFlush(fd: sys.Fd, bytes: []const u8) Error!void {
    sys.writeAll(fd, bytes) catch return error.WriteFailed;
    sys.flush(fd) catch return error.WriteFailed;
}

/// Makes the include line the first setting of the settings file `config_name` in `ssh_dir`,
/// which is made, private to the user, when it is not there. Refused when a line of the file takes
/// the place of one of `aliases`. Written whole by one rename, with the permissions the file had
/// (`0600` for a new one), under a lock. Returns whether the file changed.
pub fn install(gpa: std.mem.Allocator, ssh_dir: [:0]const u8, config_name: []const u8, include_path: []const u8, aliases: []const []const u8) Error!bool {
    if (!names.validFileName(config_name)) return error.BadPath;
    var line_buf: [line_max]u8 = undefined;
    const line = try lineOf(&line_buf, include_path);
    sys.mkdirPrivate(ssh_dir) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
    };
    var lock = try Lock.take(ssh_dir);
    defer lock.release();
    var config_buf: sys.PathBuf = undefined;
    const config = sys.pathZ(&config_buf, "{s}/{s}", .{ ssh_dir, config_name }) catch return error.NameTooLong;
    const loaded = try readConfig(gpa, config, .rewrite);
    defer if (loaded) |l| gpa.free(l.text);
    const text: []const u8 = if (loaded) |l| l.text else "";
    if (findCollision(text, aliases) != null) return error.AliasCollision;
    if (stateIn(text, line) == .first) return false;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    withFirst(&out.writer, text, line) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    try replaceKeeping(ssh_dir, config_name, out.written(), if (loaded) |l| l.mode & 0o644 else 0o600);
    return true;
}

/// Removes every copy of the include line from the settings file, and nothing else, under the
/// same lock. Returns whether the file changed.
pub fn uninstall(gpa: std.mem.Allocator, ssh_dir: [:0]const u8, config_name: []const u8, include_path: []const u8) Error!bool {
    if (!names.validFileName(config_name)) return error.BadPath;
    var line_buf: [line_max]u8 = undefined;
    const line = try lineOf(&line_buf, include_path);
    var config_buf: sys.PathBuf = undefined;
    const config = sys.pathZ(&config_buf, "{s}/{s}", .{ ssh_dir, config_name }) catch return error.NameTooLong;
    // Nothing to take the line out of when there is no directory.
    _ = sys.stat(ssh_dir) catch |err| switch (err) {
        error.NotFound => return false,
        error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    var lock = try Lock.take(ssh_dir);
    defer lock.release();
    const loaded = (try readConfig(gpa, config, .rewrite)) orelse return false;
    defer gpa.free(loaded.text);
    if (stateIn(loaded.text, line) == .absent) return false;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    copyWithout(&out.writer, loaded.text, line) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    try replaceKeeping(ssh_dir, config_name, out.written(), loaded.mode & 0o644);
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
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(inc_line ++ "\n", got);
        try testing.expectEqual(@as(u32, 0o700), (try sys.stat(dir)).mode & 0o777);
        try testing.expectEqual(@as(u32, 0o600), (try sys.stat(file)).mode & 0o777);
    }
    // Run twice: nothing changes.
    try testing.expect(!try install(testing.allocator, dir, "config", inc, &.{}));

    // An existing file keeps its bytes, CRLF and a last line with no newline included.
    const original = "# mine\nHost *\n  SendEnv LANG\r\n  User me\r\nHost b\n  Port 2";
    try writeFile(file, original, 0o644);
    try testing.expectEqual(State.absent, try state(testing.allocator, file, inc));
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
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
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(inc_line ++ "\nHost x\n  User y\n", got);
    }
    // Nothing is left beside the file.
    const left = try sys.listDir(testing.allocator, dir);
    defer sys.freeNames(testing.allocator, left);
    // The settings, and the lock file that stays.
    try testing.expectEqual(@as(usize, 2), left.len);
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
    try testing.expectError(error.NotRegular, install(testing.allocator, dir, "config", inc, &.{}));
    try testing.expectError(error.NotRegular, uninstall(testing.allocator, dir, "config", inc));
    try testing.expectEqual(State.absent, try state(testing.allocator, file, inc));
    // The target is untouched, and the link is still a link.
    const got = try readAll(real);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("Host a\n", got);
    try testing.expectEqual(sys.Info.Kind.symlink, (try sys.stat(file)).kind);
    try sys.unlink(file);

    // Writable by the group or by others.
    try writeFile(file, "Host a\n", 0o666);
    try testing.expectError(error.WritableByOthers, install(testing.allocator, dir, "config", inc, &.{}));
    try sys.chmod(file, 0o620);
    try testing.expectError(error.WritableByOthers, install(testing.allocator, dir, "config", inc, &.{}));
    try sys.chmod(file, 0o644);
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));

    // A directory where the file should be.
    try sys.unlink(file);
    try sys.mkdirPrivate(file);
    try testing.expectError(error.NotRegular, install(testing.allocator, dir, "config", inc, &.{}));
    try sys.rmdir(file);
    try sys.unlink(real);
}

test "a hostile include path or file name is refused before anything is read" {
    var td = try testdir.make();
    defer td.remove();
    for ([_][]const u8{ "relative", "/a\nHost *", "/a\"b", "/a%db", "/x/../y" }) |p| {
        try testing.expectError(error.BadPath, install(testing.allocator, td.path(), "config", p, &.{}));
    }
    try testing.expectError(error.BadPath, install(testing.allocator, td.path(), "../config", inc, &.{}));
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
    try testing.expectError(error.TooLarge, install(testing.allocator, td.path(), "config", inc, &.{}));
    try sys.unlink(file);
}

test "a Host line of the user's settings that names a computer is a collision" {
    const alias = [_][]const u8{ "prod", "try-bun", "main" };
    const text =
        \\# Host prod
        \\Host github.com
        \\  User git
        \\Host *
        \\  ServerAliveInterval 30
        \\Host staging db
        \\  User x
        \\
    ;
    // The names that are no computer's, and the one everything matches, are no collision.
    try testing.expectEqual(@as(?usize, null), findCollision(text, &alias));
    try testing.expectEqual(@as(?usize, null), findCollision("", &alias));
    const hits = [_]struct { text: []const u8, at: usize }{
        .{ .text = "Host prod\n  User x\n", .at = 0 },
        .{ .text = "Host PROD\n", .at = 0 },
        .{ .text = "host prod\n", .at = 0 },
        .{ .text = "Host=prod\n", .at = 0 },
        .{ .text = "Host \"prod\"\n", .at = 0 },
        .{ .text = "  Host a prod b\n", .at = 0 },
        .{ .text = "Host\tprod\n", .at = 0 },
        .{ .text = "Host a\nHost try-bun\n", .at = 1 },
        .{ .text = "Host pr*\n", .at = 0 },
        .{ .text = "Host p?od\n", .at = 0 },
        .{ .text = "Host *od\n", .at = 0 },
        .{ .text = "Host try-*\n", .at = 1 },
        .{ .text = "Match host prod\n", .at = 0 },
        .{ .text = "Match originalhost a,try-bun\n", .at = 1 },
        .{ .text = "Match host=main\n", .at = 2 },
        .{ .text = "Host * !prod\nHost m*n\n", .at = 2 },
    };
    for (hits) |h| {
        try testing.expectEqual(@as(?usize, h.at), findCollision(h.text, &alias));
    }
    // A negated pattern does not name a host, and a name alone is not a collision when the
    // pattern that holds it is only the everything-pattern.
    try testing.expectEqual(@as(?usize, null), findCollision("Host * !prod\n", &alias));
    try testing.expectEqual(@as(?usize, null), findCollision("Host prods\n", &alias));
    try testing.expectEqual(@as(?usize, null), findCollision("Match user prod\n", &alias));
    try testing.expectEqual(@as(?usize, null), findCollision("Match all\n", &alias));
}

test "the include is not installed over a Host line that is a computer's name" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});
    const mine = "Host prod\n  HostName prod.example.com\n  User deploy\n";
    try writeFile(file, mine, 0o600);
    for ([_][]const u8{ "prod", "main" }) |name| {
        const names_given = [_][]const u8{ "main", "other", name };
        const result = install(testing.allocator, dir, "config", inc, names_given[0..]);
        if (std.mem.eql(u8, name, "prod")) {
            try testing.expectError(error.AliasCollision, result);
            // Nothing was written.
            const got = try readAll(file);
            defer testing.allocator.free(got);
            try testing.expectEqualStrings(mine, got);
        } else {
            try testing.expect(try result);
        }
    }
    try testing.expectError(error.AliasCollision, checkAliases(testing.allocator, file, &.{"prod"}));
    try checkAliases(testing.allocator, file, &.{ "main", "try-bun" });
    // No settings file: nothing to collide with.
    try sys.unlink(file);
    try checkAliases(testing.allocator, file, &.{"prod"});
}

test "the rewrite keeps the permissions of the file, and a run that finds the lock taken stops" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});
    for ([_]u32{ 0o600, 0o644, 0o640, 0o400 }) |mode| {
        try writeFile(file, "Host a\n", 0o600);
        try sys.chmod(file, @intCast(mode));
        try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
        try testing.expectEqual(mode, (try sys.stat(file)).mode & 0o777);
        try testing.expect(try uninstall(testing.allocator, dir, "config", inc));
        try testing.expectEqual(mode, (try sys.stat(file)).mode & 0o777);
    }
    // A mode that others can write is never kept: the file is refused (`WritableByOthers`).
    try sys.chmod(file, 0o600);
    try writeFile(file, "Host a\n", 0o600);
    try sys.chmod(file, 0o664);
    try testing.expectError(error.WritableByOthers, install(testing.allocator, dir, "config", inc, &.{}));

    // Another run holds the lock: this one never writes, and never waits.
    try sys.chmod(file, 0o600);
    var lock_buf: sys.PathBuf = undefined;
    const lock_path = try sys.pathZ(&lock_buf, "{s}/{s}", .{ dir, lock_name });
    const held = try sys.open(lock_path, .read_write_create);
    try sys.lockExclusive(held);
    try testing.expectError(error.Busy, install(testing.allocator, dir, "config", inc, &.{}));
    try testing.expectError(error.Busy, uninstall(testing.allocator, dir, "config", inc));
    {
        const got = try readAll(file);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("Host a\n", got);
    }
    sys.close(held);
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
}

test "the settings are read through the descriptor that was checked" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/config", .{dir});
    // A dotfiles manager makes the settings a link to a file of its own. Looking at the settings
    // follows it, to a file that is the user's or root's and no one else can write.
    var target_buf: sys.PathBuf = undefined;
    const target = try sys.pathZ(&target_buf, "{s}/target", .{td.path()});
    try writeFile(target, inc_line ++ "\nHost prod\n", 0o600);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(target.ptr, file.ptr));
    try testing.expectEqual(State.first, try state(testing.allocator, file, inc));
    try testing.expectError(error.AliasCollision, checkAliases(testing.allocator, file, &.{ "main", "prod" }));
    try checkAliases(testing.allocator, file, &.{ "main", "try-bun" });
    // Rewriting never goes through a link: the rename would replace it.
    try testing.expectError(error.NotRegular, install(testing.allocator, dir, "config", inc, &.{}));
    try testing.expectError(error.NotRegular, uninstall(testing.allocator, dir, "config", inc));
    try sys.chmod(target, 0o666);
    try testing.expectError(error.WritableByOthers, state(testing.allocator, file, inc));
    try testing.expectError(error.WritableByOthers, checkAliases(testing.allocator, file, &.{"main"}));
    try sys.chmod(target, 0o600);
    // The link and its target are untouched.
    {
        const got = try readAll(target);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(inc_line ++ "\nHost prod\n", got);
        try testing.expectEqual(sys.Info.Kind.symlink, (try sys.stat(file)).kind);
    }
    // A link to nothing holds no settings to look at, and none to rewrite.
    try sys.unlink(file);
    var nowhere_buf: sys.PathBuf = undefined;
    const nowhere = try sys.pathZ(&nowhere_buf, "{s}/nowhere", .{td.path()});
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(nowhere.ptr, file.ptr));
    try testing.expectEqual(State.absent, try state(testing.allocator, file, inc));
    try checkAliases(testing.allocator, file, &.{"prod"});
    try testing.expectError(error.NotRegular, install(testing.allocator, dir, "config", inc, &.{}));
    try sys.unlink(file);
    try sys.unlink(target);
}

test "the lock file stays, so that every run locks the same file" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(dir);
    var lock_buf: sys.PathBuf = undefined;
    const lock_path = try sys.pathZ(&lock_buf, "{s}/{s}", .{ dir, lock_name });
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
    const first = try sys.stat(lock_path);
    try testing.expect(try uninstall(testing.allocator, dir, "config", inc));
    try testing.expect(try install(testing.allocator, dir, "config", inc, &.{}));
    const second = try sys.stat(lock_path);
    // One file for every run: a run that waited on a deleted one would not be stopped by another.
    try testing.expect(first.sameFile(second));
    try testing.expectEqual(@as(u32, 0o600), second.mode & 0o777);
    // A run that holds the lock stops one that comes after a run that has finished.
    const held = try sys.open(lock_path, .read_write_create);
    defer sys.close(held);
    try sys.lockExclusive(held);
    try testing.expectError(error.Busy, uninstall(testing.allocator, dir, "config", inc));
    try testing.expectError(error.Busy, install(testing.allocator, dir, "config", inc, &.{}));
}
