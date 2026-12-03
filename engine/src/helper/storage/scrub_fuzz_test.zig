//! The fork's scrub as a fuzz target (`fuzz-untrusted-parsers`): its journal replay, its walk of
//! directories, inodes and the orphan list, its punch of free blocks and its token overwrite all
//! read bytes the guest wrote. Any bytes laid over a formatted disk take the scrub to an answer,
//! with no crash or hang; when it says the disk is scrubbed, no token is left on it.
//!
//! An input is the bytes, and eight bytes: which block of the disk they start at, and how they
//! are laid.

const std = @import("std");
const io_mod = @import("io.zig");
const image = @import("image.zig");
const scrub = @import("scrub.zig");
const Smith = std.testing.Smith;
const testing = std.testing;
const gpa = testing.allocator;
const bs = image.block_size;
const blocks = 40;
const token = "SILOTOKEN-";

fn take(smith: *Smith, buf: []u8) struct { data: []const u8, knob: u64 } {
    const n = smith.sliceWithHash(buf, 0x5401);
    var knob: [8]u8 = @splat(0);
    _ = smith.sliceWithHash(&knob, 0x5402);
    return .{ .data = buf[0..n], .knob = std.mem.readInt(u64, &knob, .little) };
}

fn entry(list: *std.ArrayList([]const u8), data: []const u8, knob: u64) error{OutOfMemory}!void {
    const out = try gpa.alloc(u8, 4 + data.len + 4 + 8);
    std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
    @memcpy(out[4..][0..data.len], data);
    std.mem.writeInt(u32, out[4 + data.len ..][0..4], 8, .little);
    std.mem.writeInt(u64, out[8 + data.len ..][0..8], knob, .little);
    try list.append(gpa, out);
}

/// A formatted disk holding a token in a file, and committed transactions that go round the end
/// of the journal and wait for their replay.
fn seed() ![]u8 {
    const disk = try gpa.alloc(u8, blocks * bs);
    try image.format(disk, true);
    try image.makeFile(disk, 11, 30, image.root_block, "login.json", token ++ "v1abc");
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    for (0..5) |i| {
        image.setBlockUsed(logical, 31 + i, true);
        j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa) catch |err| switch (err) {
            error.JournalFull => try j.checkpoint(logical, disk, &.{image.bbitmap_block}, &touched, gpa),
            else => return err,
        };
    }
    return disk;
}

fn fuzzScrub(_: void, smith: *Smith) anyerror!void {
    var buf: [4 * bs]u8 = undefined;
    const in = take(smith, &buf);
    const disk = try seed();
    defer gpa.free(disk);
    // The bytes land from a block the knob picks, at an offset in it the knob picks.
    const at = (in.knob % blocks) * bs + (in.knob >> 8) % bs;
    const n = @min(in.data.len, disk.len - at);
    @memcpy(disk[at..][0..n], in.data[0..n]);
    var sim = io_mod.SimStorageIo.init(gpa, in.knob);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    try s.pwrite(h, disk, 0);
    scrub.scrub(gpa, s, h, &.{token}) catch return;
    try testing.expect(!scrub.holdsToken(sim.contents("fork.tmp") orelse "", &.{token}));
}

test "fuzz the fork's scrub" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer {
        for (corpus.items) |e| gpa.free(e);
        corpus.deinit(gpa);
    }
    const disk = try seed();
    defer gpa.free(disk);
    // The journal as it is, and its superblock with a length shorter than the journal inode.
    try entry(&corpus, disk[image.journal_block * bs ..][0 .. 2 * bs], image.journal_block);
    var short = try gpa.dupe(u8, disk[image.journal_block * bs ..][0..bs]);
    defer gpa.free(short);
    std.mem.writeInt(u32, short[0x10..0x14], 4, .big);
    try entry(&corpus, short, image.journal_block);
    // An inode table whose root names a loop, and an orphan list that names itself.
    try entry(&corpus, disk[image.itable_block * bs ..][0..bs], image.itable_block);
    var sb = try gpa.dupe(u8, disk[0..2048]);
    defer gpa.free(sb);
    std.mem.writeInt(u32, sb[1024 + 0xE8 ..][0..4], 11, .little);
    try entry(&corpus, sb, 0);
    try testing.fuzz({}, fuzzScrub, .{ .corpus = corpus.items });
}

test "a journal shorter than its inode is replayed and punched whole" {
    const disk = try seed();
    defer gpa.free(disk);
    var sim = io_mod.SimStorageIo.init(gpa, 1);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    // The journal says it is 12 blocks long; its inode holds 16. Its tail holds a token.
    std.mem.writeInt(u32, disk[image.journal_block * bs + 0x10 ..][0..4], 12, .big);
    @memcpy(disk[(image.journal_block + 14) * bs ..][0..token.len], token);
    try s.pwrite(h, disk, 0);
    try scrub.scrub(gpa, s, h, &.{"NOT-THE-TOKEN"});
    const out = sim.contents("fork.tmp") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.allEqual(u8, out[(image.journal_block + 12) * bs ..][0 .. 4 * bs], 0));
}
