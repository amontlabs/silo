//! Planted: the core importing a file of the recorder by its path, to read the header of a
//! segment of the record.

const segment = @import("../recorder/segment.zig");

pub const magic = segment.magic;
