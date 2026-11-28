//! Planted: the core allocating.

const std = @import("std");

pub fn grow() error{OutOfMemory}![]u8 {
    return std.heap.page_allocator.alloc(u8, 16);
}
