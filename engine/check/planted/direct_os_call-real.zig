//! Planted: the loop configuring and calling the real machine outside the server's default.

const io = @import("io");
const sys = io.sys;

pub const Options = struct {
    ops: *const sys.Sys = &sys.real,
};

pub fn now() !u64 {
    return sys.real.awakeNs();
}
