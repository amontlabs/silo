//! How a Mac reaches a computer over SSH (`agent-programs-reach-every-computer`,
//! `computer-reached-over-ssh`): the managed entries file the user's ssh includes, the one
//! `Include` line Silo adds to the user's settings with their yes, and `silo proxy`, the
//! `ProxyCommand` of every entry, which checks each connection before it hands it over. The root
//! of the `ssh` module.

pub const names = @import("names.zig");
pub const config = @import("config.zig");
pub const include = @import("include.zig");
pub const procargs = @import("procargs.zig");
pub const effective = @import("effective.zig");
pub const guard = @import("guard.zig");
pub const fdpass = @import("fdpass.zig");
pub const reach = @import("reach.zig");
pub const proxy = @import("proxy.zig");
pub const ancestry = @import("ancestry.zig");

const std = @import("std");
const sys = @import("io").sys;
const testdir = @import("testdir.zig");

test "ssh reads the entries through the include line, in a path with a space, and ahead of the user's own settings" {
    var td = try testdir.make();
    defer td.remove();
    var support_buf: sys.PathBuf = undefined;
    const support = try sys.pathZ(&support_buf, "{s}/Application Support", .{td.path()});
    try sys.mkdirPrivate(support);
    var dir_buf: sys.PathBuf = undefined;
    const managed_dir = try sys.pathZ(&dir_buf, "{s}/Silo", .{support});
    var text: [8192]u8 = undefined;
    try config.writeManaged(std.testing.allocator, managed_dir, "ssh.conf", &text, .{ .silo = "/usr/local/bin/silo" }, &.{.{
        .alias = "main",
        .user = "silo",
        .identity_file = "/Users/me/Application Support/Silo/computers/1/ssh/id_ed25519",
        .known_hosts_file = "/Users/me/Application Support/Silo/computers/1/ssh/known_hosts",
        .computer = 1,
    }}, null);
    var include_buf: sys.PathBuf = undefined;
    const include_path = try sys.pathZ(&include_buf, "{s}/ssh.conf", .{managed_dir});

    // The user's own settings, which come after the include and would turn everything on.
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/.ssh", .{td.path()});
    try sys.mkdirPrivate(ssh_dir);
    var config_buf: sys.PathBuf = undefined;
    const config_path = try sys.pathZ(&config_buf, "{s}/config", .{ssh_dir});
    {
        const fd = try sys.open(config_path, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, "Host *\n  ForwardAgent yes\n  PasswordAuthentication yes\n");
    }
    try std.testing.expect(try include.install(std.testing.allocator, ssh_dir, "config", include_path, &.{}));

    var out: [32768]u8 = undefined;
    const got = try effective.run(std.testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", config_path, "main" });
    for ([_][]const u8{ "\nuser silo\n", "\nforwardagent no\n", "\npasswordauthentication no\n", "\nproxycommand \"/usr/local/bin/silo\" proxy 1\n", "\nproxyusefdpass yes\n" }) |want| {
        try std.testing.expect(std.mem.indexOf(u8, got, want) != null);
    }
    switch (guard.judge(got, .{})) {
        .allowed => |f| try std.testing.expect(f.fdpass),
        .refused => return error.TestUnexpectedResult,
    }
    // After an uninstall the entry is gone: ssh treats `main` as a plain host.
    try std.testing.expect(try include.uninstall(std.testing.allocator, ssh_dir, "config", include_path));
    const after = try effective.run(std.testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", config_path, "main" });
    try std.testing.expect(std.mem.indexOf(u8, after, "silo proxy") == null);
}

test {
    _ = names;
    _ = config;
    _ = include;
    _ = procargs;
    _ = effective;
    _ = guard;
    _ = fdpass;
    _ = reach;
    _ = proxy;
    _ = ancestry;
}
