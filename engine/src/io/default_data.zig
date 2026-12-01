//! The engine's data directory when a program of Silo is given none: `$SILO_DATA`, else
//! `~/Library/Application Support/Silo` on a Mac and `$XDG_DATA_HOME/silo` or
//! `~/.local/share/silo` on Linux. `silo-engine` and `silo` both read it here, so the command
//! finds the engine wherever the engine put its data. A variable set to nothing counts as not
//! set, as the shell's `${VAR:-default}` reads it: `SILO_DATA=` never makes the data directory
//! the one a program runs in.

const std = @import("std");
const sys = @import("sys.zig");

/// Where the environment's variables are read: the process's own, or a test's.
pub const Env = struct {
    ctx: ?*const anyopaque = null,
    get_fn: *const fn (ctx: ?*const anyopaque, name: [:0]const u8) ?[]const u8,

    /// The value of `name`, or null when it is not set or set to nothing.
    pub fn get(self: Env, name: [:0]const u8) ?[]const u8 {
        const value = self.get_fn(self.ctx, name) orelse return null;
        return if (value.len == 0) null else value;
    }

    pub const process: Env = .{ .get_fn = processGet };

    fn processGet(_: ?*const anyopaque, name: [:0]const u8) ?[]const u8 {
        return sys.getenv(name);
    }
};

/// The data directory when `--data` is not given: `$SILO_DATA`; else on a Mac a directory under
/// `$HOME`, and on Linux one under `$XDG_DATA_HOME`, which needs no `$HOME`, or under `$HOME`.
/// None when none of them is set to something. A relative `$XDG_DATA_HOME` is not taken, as the
/// XDG spec says. A path too long is a failure, never taken for none.
pub fn defaultData(buf: *sys.PathBuf, env: Env, darwin: bool) error{NameTooLong}!?[]const u8 {
    if (env.get("SILO_DATA")) |d| return try sys.pathZ(buf, "{s}", .{d});
    if (!darwin) {
        if (env.get("XDG_DATA_HOME")) |x| {
            if (x[0] == '/') return try sys.pathZ(buf, "{s}/silo", .{x});
        }
    }
    const home = env.get("HOME") orelse return null;
    if (darwin) return try sys.pathZ(buf, "{s}/Library/Application Support/Silo", .{home});
    return try sys.pathZ(buf, "{s}/.local/share/silo", .{home});
}

/// An environment a test gives: names and their values.
pub const TestEnv = struct {
    pairs: []const [2][]const u8,

    pub fn env(self: *const TestEnv) Env {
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

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn expectDefault(want: ?[]const u8, pairs: []const [2][]const u8, darwin: bool) !void {
    var buf: sys.PathBuf = undefined;
    const e: TestEnv = .{ .pairs = pairs };
    const got = try defaultData(&buf, e.env(), darwin);
    if (want) |w| try testing.expectEqualStrings(w, got orelse return error.TestUnexpectedResult) else try testing.expectEqual(@as(?[]const u8, null), got);
}

test "the default data directory: SILO_DATA, then HOME by system, then XDG_DATA_HOME on Linux" {
    for ([_]bool{ true, false }) |darwin| {
        try expectDefault("/s", &.{ .{ "SILO_DATA", "/s" }, .{ "HOME", "/h" }, .{ "XDG_DATA_HOME", "/x" } }, darwin);
        // No SILO_DATA and no HOME: none, and the program says so.
        try expectDefault(null, &.{}, darwin);
    }
    // XDG_DATA_HOME needs no HOME on Linux; a Mac never reads it.
    try expectDefault(null, &.{.{ "XDG_DATA_HOME", "/x" }}, true);
    try expectDefault("/x/silo", &.{.{ "XDG_DATA_HOME", "/x" }}, false);
    // A relative XDG_DATA_HOME is not one: the XDG spec has it ignored.
    try expectDefault("/h/.local/share/silo", &.{ .{ "HOME", "/h" }, .{ "XDG_DATA_HOME", "x" } }, false);
    try expectDefault(null, &.{.{ "XDG_DATA_HOME", "x" }}, false);
    try expectDefault("/h/Library/Application Support/Silo", &.{ .{ "HOME", "/h" }, .{ "XDG_DATA_HOME", "/x" } }, true);
    try expectDefault("/x/silo", &.{ .{ "HOME", "/h" }, .{ "XDG_DATA_HOME", "/x" } }, false);
    try expectDefault("/h/.local/share/silo", &.{.{ "HOME", "/h" }}, false);
    // A path too long is a failure, never taken for no directory.
    const long: [sys.path_max]u8 = @splat('a');
    var buf: sys.PathBuf = undefined;
    const e: TestEnv = .{ .pairs = &.{.{ "HOME", &long }} };
    try testing.expectError(error.NameTooLong, defaultData(&buf, e.env(), true));
}

test "a variable set to nothing counts as not set" {
    for ([_]bool{ true, false }) |darwin| {
        // SILO_DATA set to nothing: the directory under HOME, never the one the program runs in.
        const home_dir = if (darwin) "/h/Library/Application Support/Silo" else "/h/.local/share/silo";
        try expectDefault(home_dir, &.{ .{ "SILO_DATA", "" }, .{ "HOME", "/h" } }, darwin);
        // SILO_DATA set to nothing and no HOME, or HOME set to nothing: none.
        try expectDefault(null, &.{.{ "SILO_DATA", "" }}, darwin);
        try expectDefault(null, &.{ .{ "SILO_DATA", "" }, .{ "HOME", "" } }, darwin);
        try expectDefault(null, &.{.{ "HOME", "" }}, darwin);
    }
    // HOME set to nothing: XDG_DATA_HOME still gives the directory on Linux.
    try expectDefault(null, &.{ .{ "HOME", "" }, .{ "XDG_DATA_HOME", "/data" } }, true);
    try expectDefault("/data/silo", &.{ .{ "HOME", "" }, .{ "XDG_DATA_HOME", "/data" } }, false);
    // XDG_DATA_HOME set to nothing: the directory under HOME, never `/silo`.
    try expectDefault("/h/.local/share/silo", &.{ .{ "HOME", "/h" }, .{ "XDG_DATA_HOME", "" } }, false);
}
