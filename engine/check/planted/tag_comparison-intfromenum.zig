//! Planted: a state read by comparing its number.

const State = enum(u8) { running = 1, paused = 2 };

pub fn isRunning(s: State) bool {
    return @backingInt(s) == 1;
}
