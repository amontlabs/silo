//! Planted: the core importing the recorder by its module's name, to name the kind of a record
//! line (`lines-bypass-the-core`).

const recorder = @import("recorder");

pub const LineIs = recorder.Is;
