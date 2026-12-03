//! The user's SSH settings of a test, as they are with Silo: a file that includes the managed
//! entries file on its first line, and then whatever the user's own settings hold. The entries
//! are written by `config.render`, so a test judges the entry Silo writes, not a copy of it.

const std = @import("std");
const io = @import("io");
const config = @import("config.zig");
const testdir = @import("testdir.zig");

const sys = io.sys;

/// One entry, `main`, of computer `computer`.
pub fn entry(computer: u64) config.Entry {
    return .{
        .alias = "main",
        .user = "silo",
        .identity_file = "/Users/me/Library/Application Support/Silo/computers/1/ssh/id_ed25519",
        .known_hosts_file = "/Users/me/Library/Application Support/Silo/computers/1/ssh/known_hosts",
        .computer = computer,
    };
}

/// Writes the user's settings in `td`: the include of the managed file with the entry of
/// `computer`, then `after`. Returns the path of the settings file, in `buf`.
pub fn write(td: *testdir.TestDir, buf: *sys.PathBuf, computer: u64, after: []const u8) ![:0]const u8 {
    var managed_buf: sys.PathBuf = undefined;
    const managed = try sys.pathZ(&managed_buf, "{s}/managed.conf", .{td.path()});
    var text: [8192]u8 = undefined;
    {
        const fd = try sys.open(managed, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, try config.render(&text, .{ .silo = "/usr/local/bin/silo" }, &.{entry(computer)}));
    }
    const cfg = try sys.pathZ(buf, "{s}/config", .{td.path()});
    const fd = try sys.open(cfg, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, "Include \"");
    try sys.writeAll(fd, managed);
    try sys.writeAll(fd, "\"\n");
    try sys.writeAll(fd, after);
    return cfg;
}
