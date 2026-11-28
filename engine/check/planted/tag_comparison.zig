//! Planted: a state read by comparing its tag; a paused computer is treated as dropped.

const State = enum { running, paused, dropped };

pub fn isDropped(s: State) bool {
    return s != .running;
}
