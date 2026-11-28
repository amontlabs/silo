//! Planted: the core reaching the disk through `@import("std")` itself.

pub fn cwd() @import("std").Io.Dir {
    return @import("std").Io.Dir.cwd();
}
