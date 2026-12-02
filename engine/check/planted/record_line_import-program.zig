//! Planted: the core importing the program's root by its path, which starts the loop and its
//! record.

const program = @import("../main_engine.zig");

pub const main = program.main;
