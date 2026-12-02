//! Planted: an import of the engine's system calls, which a file of the protocol would hand on to
//! the core.

const io = @import("../io/io.zig");

pub const sys = io.sys;
