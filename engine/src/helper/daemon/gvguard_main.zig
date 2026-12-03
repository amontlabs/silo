//! `gvguard`: a program that only runs gvproxy's guard (`gvproxy.runGuardArgs`), for the tests of
//! the helper's gvproxy supervisor across real processes. The helper itself runs the same guard
//! with its `--gvproxy-guard` flag.

const std = @import("std");
const gvproxy = @import("helper_guard");

pub fn main(init: std.process.Init) void {
    // Zig's runtime catches SIGPIPE for every program it starts; the guard must not rely on
    // that, so it starts here with SIGPIPE's default, as a program that does not.
    var act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &act, null);
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch std.c._exit(127);
    if (args.len < 1) std.c._exit(2);
    gvproxy.runGuardArgs(args[1..]);
}
