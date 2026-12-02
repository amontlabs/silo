//! Planted: a state compared with a tag given its type through `@as`.

const State = enum { running, paused };

pub fn isRunning(s: State) bool {
    return @as(State, .running) == s;
}
