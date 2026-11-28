//! Planted: wrapping multiplication outside `checked.zig`.

pub fn size(count: u32) u32 {
    return count *% 4096;
}
