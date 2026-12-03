//! The helper's adapters: what joins its parts to one another. `decoders_adapter.zig` hands the
//! boundary the format decoders; `ring_matcher.zig` feeds the matcher the kernel's reports from
//! the report rings and the disk source's facts from the journal's observer; `block_hook.zig`
//! answers libkrun's write hook with the delta store and hands the observer what landed.

pub const decoders_adapter = @import("decoders_adapter.zig");
pub const ring_matcher = @import("ring_matcher.zig");
pub const block_hook = @import("block_hook.zig");

test {
    _ = decoders_adapter;
    _ = ring_matcher;
    _ = @import("ring_matcher_test.zig");
    _ = block_hook;
    _ = @import("block_hook_test.zig");
}
