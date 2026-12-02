//! Planted: the core importing the engine's module, which holds the recorder.

const engine = @import("engine");

pub fn note(line: []const u8) void {
    engine.recorder.append(line);
}
