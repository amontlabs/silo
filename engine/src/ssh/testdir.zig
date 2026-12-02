//! A private directory a test makes under the system's temporary directory and removes. The tests
//! of this module write only here: never in the user's own `~/.ssh`.

const std = @import("std");
const io = @import("io");

const sys = io.sys;

pub const TestDir = struct {
    buf: sys.PathBuf,
    len: usize,

    pub fn path(self: *const TestDir) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    /// Removes the directory and every file and directory of it, one level deep after the other.
    pub fn remove(self: *TestDir) void {
        removeTree(self.path(), 0);
    }
};

fn removeTree(dir: [:0]const u8, depth: u8) void {
    if (depth > 4) return;
    const gpa = std.testing.allocator;
    const found = sys.listDir(gpa, dir) catch return;
    defer sys.freeNames(gpa, found);
    for (found) |name| {
        var child_buf: sys.PathBuf = undefined;
        const child = sys.pathZ(&child_buf, "{s}/{s}", .{ dir, name }) catch continue;
        const info = sys.stat(child) catch continue;
        switch (info.kind) {
            .directory => removeTree(child, depth + 1),
            .file, .socket, .symlink, .other => sys.unlink(child) catch |err| switch (err) {
                error.WriteFailed => continue,
            },
        }
    }
    sys.rmdir(dir) catch |err| switch (err) {
        error.WriteFailed => return,
    };
}

/// Makes the directory.
pub fn make() error{TestUnexpectedResult}!TestDir {
    var out: TestDir = .{ .buf = undefined, .len = 0 };
    var rnd: [8]u8 = undefined;
    sys.randomBytes(&rnd) catch return error.TestUnexpectedResult;
    const p = sys.pathZ(&out.buf, "/tmp/silo-ssh-{x}", .{std.mem.readInt(u64, &rnd, .little)}) catch return error.TestUnexpectedResult;
    out.len = p.len;
    sys.mkdirExclusive(p) catch return error.TestUnexpectedResult;
    return out;
}
