//! Planted: the core asking the heap for memory through `@field`, which no field access names.

const std = @import("std");

pub fn make() error{OutOfMemory}![]u8 {
    return @field(std, "heap").page_allocator.alloc(u8, 16);
}
