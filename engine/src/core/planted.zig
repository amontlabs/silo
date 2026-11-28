//! A fault planted on purpose, to show that a check of the simulator catches it
//! (`check-must-catch-a-fault`). The engine is built with `.none`; every other case exists only
//! for the simulator's own tests, and is chosen when compiling, so `.none` carries no trace of it.

pub const Planted = enum {
    none,
    /// A repeated call runs again instead of returning its first reply.
    repeat_runs_again,
    /// A repeated number with other content gets the first reply instead of `content_differs`.
    content_differs_ignored,
    /// A read of the ring hands out slots by position, without checking their number.
    ring_skips_seq_check,
    /// A read of the ring ignores the history the client follows.
    history_not_checked,
    /// A replay of the log leaves out its last slot.
    replay_drops_last_slot,
};
