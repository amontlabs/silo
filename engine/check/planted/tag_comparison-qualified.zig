//! Planted: a state compared with a tag named through its type.

const State = enum { running, paused };

pub fn isRunning(s: State) bool {
    return s == State.running;
}
