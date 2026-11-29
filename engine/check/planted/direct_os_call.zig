//! Planted: the loop asking the system for a file's size itself, past the machine it was given.

const sys = @import("io").sys;

pub fn exists(path: [:0]const u8) bool {
    _ = sys.stat(path) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return false,
    };
    return true;
}
