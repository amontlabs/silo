//! Planted: the core importing a path that seems to stay in the core and leaves it, once its
//! `..` is undone, for the recorder.

const recorder = @import("../core/../recorder/recorder.zig");

pub const LineIs = recorder.Is;
