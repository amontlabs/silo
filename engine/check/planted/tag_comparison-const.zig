//! Planted: a state compared with a constant that holds a tag.

const State = enum { running, paused };
const running: State = .running;

pub fn isRunning(s: State) bool {
    return s == running;
}
