//! The fuzz targets as tests: each runs on its seeds in `zig build test`, and under Zig's fuzzer
//! with `zig build fuzz --fuzz=N`. A last test plants a fault in a reader and shows that its
//! target catches it (`check-must-catch-a-fault`).

const std = @import("std");
const targets = @import("fuzz_targets.zig");
const Smith = std.testing.Smith;
const gpa = std.testing.allocator;

/// Runs target `index` on its seeds, each cut two ways, and hands it to the fuzzer.
fn run(comptime index: usize) !void {
    targets.gpa = gpa;
    const target = comptime targets.targets[index];
    var corpus: std.ArrayList([]const u8) = .empty;
    defer {
        for (corpus.items) |e| gpa.free(e);
        corpus.deinit(gpa);
    }
    for (target.seeds, 0..) |seed, i| {
        // The high bits of the knob pick the variant: every one of them gets every seed.
        for (0..16) |variant| {
            const knob = (@as(u64, variant) << 56) | (0x9E3779B97F4A7C15 *% @as(u64, i + 1));
            try corpus.append(gpa, try targets.encode(gpa, seed[0..@min(seed.len, targets.data_max)], knob));
        }
    }
    try std.testing.fuzz({}, target.run.*, .{ .corpus = corpus.items });
}

test "fuzz: json" {
    try run(0);
}
test "fuzz: formats" {
    try run(1);
}
test "fuzz: events" {
    try run(2);
}
test "fuzz: frames" {
    try run(3);
}
test "fuzz: request" {
    try run(4);
}
test "fuzz: reply" {
    try run(5);
}
test "fuzz: removal" {
    try run(6);
}
test "fuzz: guard" {
    try run(7);
}
test "fuzz: decoders" {
    try run(8);
}
test "fuzz: clienthello" {
    try run(9);
}
test "fuzz: quic" {
    try run(10);
}
test "fuzz: mint" {
    try run(11);
}
test "fuzz: config" {
    try run(12);
}

test "every target is run by a test of this file" {
    try std.testing.expectEqual(@as(usize, 13), targets.targets.len);
}
