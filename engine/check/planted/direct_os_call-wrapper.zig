//! Planted: the recorder reaching the real machine through the functions that take no machine.

const recorder = @import("recorder");
const datadir = @import("datadir.zig");

pub fn check(gpa: anytype, dir: [:0]const u8) !void {
    var data = try datadir.open(dir);
    defer data.release();
    var scope = try recorder.Scope.open(gpa, dir, 0);
    defer scope.close();
    _ = try recorder.verify(gpa, dir, 0);
    _ = try recorder.readHeadFile(gpa, dir);
}

/// A function of the loop that takes no machine and does more than hand the real one on.
pub fn verify(gpa: anytype, dir: [:0]const u8) !void {
    const ops = &sys.real;
    _ = try recorder.verifyWithSys(gpa, ops, dir, 0);
}

const sys = @import("io").sys;
