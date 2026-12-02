//! Planted: the core importing the recorder, so that a record line passes through it
//! (`lines-bypass-the-core`).

const recorder = @import("recorder");

pub fn note(line: []const u8) void {
    recorder.append(line);
}
