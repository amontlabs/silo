// W4C-2, deferred: paste at the end of `engine/test/engine_test.zig` to run it with
// `zig build test-engine -Dtest-filter=W4C-2`. It fails on main at 2b847a3b7.

test "W4C-2: a data directory whose lock file was removed while an engine holds it takes no second engine" {
    var tmp = try support.TmpDir.make("lock-removed");
    defer tmp.remove();
    var first = try loop.datadir.open(tmp.path());
    defer first.release();
    // Someone removes the lock file the running engine holds, as one does a stale lock.
    var buf: sys.PathBuf = undefined;
    try sys.unlink(try tmp.sub(&buf, "engine/lock"));
    if (loop.datadir.open(tmp.path())) |taken| {
        var second = taken;
        second.release();
        std.debug.print("a second engine took the data directory: it locked a new lock file\n", .{});
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.EngineAlreadyRunning, err);
}
