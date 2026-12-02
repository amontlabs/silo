//! `silo proxy <computer>`: the `ProxyCommand` of the SSH entries Silo writes (`ssh/`). ssh starts
//! it for each connection to a computer; it checks that the connection forwards nothing of the
//! Mac into the computer, asks the computer's helper for a connection to its SSH server, and hands
//! it to ssh. It is no command of the API: it calls no engine, takes no `--json`, and says on
//! standard error what ssh shows the user. Standard output is ssh's, and carries the connection.
//!
//! It exits 0 when the connection was handed over or relayed to its end; 1 when the connection
//! was refused, for what it forwards; 3 when no computer answers; 2 for any other failure.

const std = @import("std");
const io = @import("io");
const ssh = @import("ssh");
const calls = @import("calls.zig");
const table = @import("table.zig");

const sys = io.sys;
const default_data = io.default_data;
const Exit = table.Exit;
const Failure = ssh.proxy.Failure;
const World = calls.World;

/// Carries out `silo proxy <computer>`, and returns its exit code.
pub fn run(world: *const World, data_arg: ?[]const u8, computer: u64) u8 {
    var data_buf: sys.PathBuf = undefined;
    const data = data_arg orelse (default_data.defaultData(&data_buf, world.env, world.darwin) catch |err| switch (err) {
        error.NameTooLong => return fail(world, "the default data directory's path is too long: give --data.", .failed),
    }) orelse return fail(world, "no data directory: give --data, or set SILO_DATA or HOME.", .failed);

    const buf = world.gpa.alloc(u8, ssh.procargs.buffer_max) catch return fail(world, "out of memory.", .failed);
    defer world.gpa.free(buf);
    var storage: [ssh.procargs.args_max][]const u8 = undefined;
    const parent = ssh.procargs.ofParent(buf, &storage) catch |err| switch (err) {
        error.Unreadable, error.TooLarge, error.Truncated, error.BadCount, error.TooManyArguments => {
            return failure(world, .parent_unreadable);
        },
    };
    const helpers: ssh.reach.Helpers = .{ .data_dir = data };
    const failed = ssh.proxy.serve(world.gpa, .{ .exec_path = parent.exec_path, .args = parent.args }, computer, helpers.reach(), .{}, .{}) orelse return 0;
    return failure(world, failed);
}

fn failure(world: *const World, f: Failure) u8 {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    ssh.proxy.describe(&w, f) catch |err| switch (err) {
        // A message longer than the buffer is cut.
        error.WriteFailed => {},
    };
    return fail(world, w.buffered(), exitOf(f));
}

fn exitOf(f: Failure) Exit {
    return switch (f) {
        .refused => .refused,
        .unreachable_computer => .engine_unreachable,
        .not_ssh, .parent_unreadable, .check_failed, .refused_by_helper, .handoff_failed, .relay_failed, .out_of_memory => .failed,
    };
}

/// Says `message` on standard error, as ssh shows what its proxy says, and gives the exit code.
fn fail(world: *const World, message: []const u8, exit: Exit) u8 {
    say: {
        world.err.print("silo proxy: {s}\n", .{message}) catch break :say;
        world.err.flush() catch break :say;
    }
    return @backingInt(exit);
}

const testing = std.testing;

test "every failure of the proxy has an exit code and a sentence" {
    var buf: [1024]u8 = undefined;
    const held = ssh.proxy.Held{ .reason = .remote_forward, .key = @splat(0), .key_len = 0, .value = @splat(0), .value_len = 0 };
    const all = [_]Failure{
        .not_ssh,              .parent_unreadable, .check_failed,   .{ .refused = held },
        .unreachable_computer, .refused_by_helper, .handoff_failed, .relay_failed,
        .out_of_memory,
    };
    for (all) |f| {
        var w: std.Io.Writer = .fixed(&buf);
        try ssh.proxy.describe(&w, f);
        try testing.expect(w.buffered().len > 0);
        try testing.expect(@backingInt(exitOf(f)) != 0);
    }
    try testing.expectEqual(Exit.refused, exitOf(.{ .refused = held }));
    try testing.expectEqual(Exit.engine_unreachable, exitOf(.unreachable_computer));
}

test "run by hand, silo proxy hands nothing over and says it is started by ssh" {
    var err_buf: [1024]u8 = undefined;
    var err_w: std.Io.Writer = .fixed(&err_buf);
    var out_buf: [16]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    const world: World = .{ .gpa = testing.allocator, .out = &out_w, .err = &err_w, .env = default_data.Env.process };
    // The parent of this test is the build's runner, which is not ssh.
    const code = run(&world, "/nonexistent-silo-data", 1);
    try testing.expectEqual(@as(u8, 2), code);
    try testing.expect(std.mem.startsWith(u8, err_w.buffered(), "silo proxy: silo proxy is started by ssh"));
    try testing.expectEqual(@as(usize, 0), out_w.buffered().len);
}
