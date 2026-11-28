//! Planted: a state compared with a tag in parentheses.

const State = enum { running, paused };

pub fn isRunning(s: State) bool {
    return s == (.running);
}
