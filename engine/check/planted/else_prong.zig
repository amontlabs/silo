//! Planted: a `switch` over states with an `else` prong forgets the states added later.

const State = enum { running, paused, stopped };

pub fn canStop(s: State) bool {
    return switch (s) {
        .running => true,
        else => false,
    };
}
