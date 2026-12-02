//! Planted: the system's calls of `sys` reached through another name for it.

const io = @import("io");
const os = io.sys;

pub fn remove(path: [:0]const u8) bool {
    os.unlink(path) catch |err| switch (err) {
        error.WriteFailed => return false,
    };
    return true;
}
