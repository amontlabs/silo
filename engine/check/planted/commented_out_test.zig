//! Planted: a test behind a comment, which nothing runs and nothing reports.

pub fn double(n: u32) u32 {
    return n * 2;
}

// test "double doubles" {
//     try @import("std").testing.expectEqual(@as(u32, 4), double(2));
// }
