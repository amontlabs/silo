//! The login scrub of a fork's disk (`KScrub`, `ForkDiskClean`, `SiloLoginIsolation`'s
//! `PunchFree` and `ScrubCopies`). On the fork's own file, after every delta is laid over its
//! clone and before its flush:
//!
//! 1. the journal's committed transactions are replayed in place, revokes honored, and the
//!    journal marked empty, so the bitmaps read are the filesystem's own;
//! 2. the journal's blocks are punched: they may hold copies of any metadata block;
//! 3. every block a group's bitmap marks free is punched: an earlier version of a login file,
//!    written new and renamed over, stays in freed blocks;
//! 4. every copy of a known program's token, found by its prefix and the token characters
//!    after it, is overwritten with zeros, wherever it lies: a login file, a transcript.
//!
//! A group whose blocks were never initialized (`BLOCK_UNINIT`) never held a file's block and is
//! left as it is. Everything read is the guest's: a filesystem the reader refuses fails the scrub,
//! and the fork is never made.

const std = @import("std");
const io_mod = @import("io.zig");
const ext4 = @import("ext4.zig");
const jbd2 = @import("jbd2.zig");

const StorageIo = io_mod.StorageIo;
const block_size = ext4.block_size;

/// The longest token overwritten past its prefix.
pub const token_span_max = 512;
/// The longest prefix of a token.
pub const prefix_max = 64;
/// The most journal extents followed.
const journal_extents_max = 64;

pub const Error = io_mod.Error || ext4.Error || error{ OutOfMemory, Journal };

const DiskReader = struct {
    s: StorageIo,
    h: io_mod.Handle,
    blocks: u64,

    fn read(ctx: *anyopaque, b: u64, out: *ext4.Block) ext4.Error!void {
        const self: *DiskReader = @ptrCast(@alignCast(ctx));
        if (b >= self.blocks) return error.Unreadable;
        self.s.preadExact(self.h, out, b * block_size) catch return error.Unreadable;
    }

    fn reader(self: *DiskReader) ext4.Reader {
        return .{ .ctx = self, .read = read };
    }
};

/// Whether `c` can be part of a token after its prefix.
fn tokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
}

pub fn scrub(gpa: std.mem.Allocator, s: StorageIo, h: io_mod.Handle, tokens: []const []const u8) Error!void {
    for (tokens) |t| if (t.len == 0 or t.len > prefix_max) return error.Journal;
    const size = try s.size(h);
    const blocks = size / block_size;
    var dr: DiskReader = .{ .s = s, .h = h, .blocks = blocks };
    var b0: ext4.Block = undefined;
    try s.preadExact(h, &b0, 0);
    var geo = try ext4.Geo.parse(gpa, b0[1024..2048], dr.reader());
    defer geo.deinit(gpa);
    if (geo.blocks_count > blocks) return error.Unreadable;
    if (geo.journal_ino != 0) {
        try replay(gpa, s, h, &geo, &dr);
        geo.deinit(gpa);
        try s.preadExact(h, &b0, 0);
        geo = try ext4.Geo.parse(gpa, b0[1024..2048], dr.reader());
    }
    try punchFree(s, h, &geo);
    try overwriteTokens(s, h, size, tokens);
}

const Journal = struct {
    sup: jbd2.Super,
    /// The filesystem block of each journal position.
    map: []u64,
    /// The whole journal, read once.
    bytes: []u8,

    fn get(ctx: *anyopaque, pos: u32) ?*const jbd2.Block {
        const self: *Journal = @ptrCast(@alignCast(ctx));
        if (pos >= self.map.len) return null;
        return self.bytes[@as(usize, pos) * block_size ..][0..block_size];
    }

    fn source(self: *Journal) jbd2.Source {
        return .{ .ctx = self, .get = get };
    }
};

fn replay(gpa: std.mem.Allocator, s: StorageIo, h: io_mod.Handle, geo: *const ext4.Geo, dr: *DiskReader) Error!void {
    const loc = try geo.inodeLoc(geo.journal_ino);
    var ib: ext4.Block = undefined;
    try dr.reader().get(loc.block, &ib);
    const inode = try ext4.Inode.parse(ib[loc.off..][0..geo.inode_size]);
    var exts: [journal_extents_max]ext4.Extent = undefined;
    var tree: [journal_extents_max]u64 = undefined;
    const got = try ext4.extents(geo, &inode, dr.reader(), &exts, &tree);
    var total: u64 = 0;
    for (exts[0..got.extents]) |e| {
        if (e.lblk != total) return error.Journal;
        total += e.len;
    }
    if (total == 0 or total > jbd2.journal_max) return error.Journal;
    const map = try gpa.alloc(u64, @intCast(total));
    defer gpa.free(map);
    var at: usize = 0;
    for (exts[0..got.extents]) |e| {
        for (0..e.len) |k| {
            map[at] = e.pblk + k;
            at += 1;
        }
    }
    var jsb: ext4.Block = undefined;
    try dr.reader().get(map[0], &jsb);
    const sup = jbd2.Super.parse(&jsb) orelse return error.Journal;
    if (sup.maxlen > map.len) return error.Journal;
    const bytes = try gpa.alloc(u8, @as(usize, sup.maxlen) * block_size);
    defer gpa.free(bytes);
    for (0..sup.maxlen) |p| try dr.reader().get(map[p], bytes[p * block_size ..][0..block_size]);
    var j: Journal = .{ .sup = sup, .map = map[0..sup.maxlen], .bytes = bytes };
    if (sup.start != 0) {
        var revoked: std.ArrayList(struct { block: u64, seq: u32 }) = .empty;
        defer revoked.deinit(gpa);
        const t = try gpa.create(jbd2.Txn);
        defer gpa.destroy(t);
        // Pass one: the revokes, and where the log ends.
        var pos = sup.start;
        var seq = sup.sequence;
        var count: u32 = 0;
        for (0..sup.maxlen) |_| {
            switch (jbd2.parseTxn(&sup, j.source(), pos, seq, t)) {
                .done => {},
                .missing, .not_here, .bad => break,
            }
            for (t.revokeSlice()) |r| try revoked.append(gpa, .{ .block = r, .seq = seq });
            count += 1;
            pos = t.end;
            seq +%= 1;
        }
        // Pass two: each block in place, unless a revoke of its transaction or a later one
        // names it.
        pos = sup.start;
        seq = sup.sequence;
        var data: jbd2.Block = undefined;
        for (0..count) |_| {
            switch (jbd2.parseTxn(&sup, j.source(), pos, seq, t)) {
                .done => {},
                .missing, .not_here, .bad => return error.Journal,
            }
            tags: for (t.tagSlice()) |tag| {
                for (revoked.items) |r| {
                    if (r.block == tag.fs_block and r.seq >= seq) continue :tags;
                }
                if (!geo.within(tag.fs_block, 1)) return error.Journal;
                const copy = Journal.get(&j, tag.pos) orelse return error.Journal;
                jbd2.Txn.dataOf(tag, copy, &data);
                try s.pwrite(h, &data, tag.fs_block * block_size);
            }
            pos = t.end;
            seq +%= 1;
        }
        // The journal is empty, and the filesystem needs no recovery.
        std.mem.writeInt(u32, jsb[0x18..0x1C], seq, .big);
        std.mem.writeInt(u32, jsb[0x1C..0x20], 0, .big);
        try s.pwrite(h, &jsb, map[0] * block_size);
        var sb: [1024]u8 = undefined;
        try s.preadExact(h, &sb, 1024);
        const incompat = ext4.le32(&sb, 0x60) & ~@as(u32, ext4.incompat_recover);
        std.mem.writeInt(u32, sb[0x60..0x64], incompat, .little);
        try s.pwrite(h, &sb, 1024);
    }
    // Every block of the journal but its superblock.
    var run_start: u64 = 0;
    var run_len: u64 = 0;
    for (j.map[1..]) |b| {
        if (run_len > 0 and b == run_start + run_len) {
            run_len += 1;
            continue;
        }
        if (run_len > 0) try s.punch(h, run_start * block_size, run_len * block_size);
        run_start = b;
        run_len = 1;
    }
    if (run_len > 0) try s.punch(h, run_start * block_size, run_len * block_size);
}

fn punchFree(s: StorageIo, h: io_mod.Handle, geo: *const ext4.Geo) Error!void {
    var bitmap: ext4.Block = undefined;
    for (geo.groups, 0..) |g, gi| {
        if (g.flags & ext4.bg_block_uninit != 0) continue;
        try s.preadExact(h, &bitmap, g.bbitmap * block_size);
        const first = geo.first_data + @as(u64, gi) * geo.bpg;
        var run_start: u64 = 0;
        var run_len: u64 = 0;
        for (0..geo.bpg) |i| {
            const b = first + i;
            if (b >= geo.blocks_count) break;
            const free = bitmap[i / 8] & (@as(u8, 1) << @intCast(i % 8)) == 0;
            if (free and run_len > 0 and b == run_start + run_len) {
                run_len += 1;
                continue;
            }
            if (run_len > 0) try s.punch(h, run_start * block_size, run_len * block_size);
            run_len = 0;
            if (free) {
                run_start = b;
                run_len = 1;
            }
        }
        if (run_len > 0) try s.punch(h, run_start * block_size, run_len * block_size);
    }
}

fn overwriteTokens(s: StorageIo, h: io_mod.Handle, size: u64, tokens: []const []const u8) Error!void {
    if (tokens.len == 0) return;
    const chunk = 16 * block_size;
    var buf: [chunk + prefix_max + token_span_max]u8 = undefined;
    var at: u64 = 0;
    while (at < size) : (at += chunk) {
        const got = try s.pread(h, &buf, at);
        const window = buf[0..got];
        var changed = false;
        // A token is found where it starts: in this chunk, read whole with what follows.
        const starts = @min(got, chunk);
        for (tokens) |t| {
            var from: usize = 0;
            while (from < starts) {
                const i = std.mem.indexOfPos(u8, window, from, t) orelse break;
                if (i >= starts) break;
                var end = i + t.len;
                while (end < window.len and end - i < t.len + token_span_max and tokenChar(window[end])) end += 1;
                @memset(window[i..end], 0);
                changed = true;
                from = end;
            }
        }
        if (changed) try s.pwrite(h, window, at);
    }
}

/// Whether any of `tokens` is anywhere in `bytes`: the simulator's and the tests' check.
pub fn holdsToken(bytes: []const u8, tokens: []const []const u8) bool {
    for (tokens) |t| {
        if (std.mem.indexOf(u8, bytes, t) != null) return true;
    }
    return false;
}

const testing = std.testing;
const image = @import("image.zig");

test "the scrub replays the journal, punches free blocks and overwrites tokens" {
    const gpa = testing.allocator;
    var sim = io_mod.SimStorageIo.init(gpa, 1);
    defer sim.deinit();
    const blocks = 64;
    const disk = try gpa.alloc(u8, blocks * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    // A login file at block 30 holds a token; block 31, freed, an older one; a transcript at 32
    // quotes it across its end.
    const tok = "SILOTOKEN-";
    @memcpy(disk[30 * block_size ..][0..14], "SILOTOKEN-v2ab");
    @memcpy(disk[31 * block_size ..][0..14], "SILOTOKEN-v1zz");
    @memcpy(disk[33 * block_size - 5 ..][0..14], "SILOTOKEN-v2ab");
    image.setBlockUsed(logical, 30, true);
    image.setBlockUsed(logical, 32, true);
    image.setBlockUsed(logical, 33, true);
    image.setBlockUsed(disk, 31, true);
    // The bitmap's new version is only in the journal.
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa);
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    try s.pwrite(h, disk, 0);
    try scrub(gpa, s, h, &.{tok});
    const out = sim.contents("fork.tmp").?;
    try testing.expect(!holdsToken(out, &.{tok}));
    try testing.expect(image.blockUsed(out, 30));
    try testing.expect(!image.blockUsed(out, 31));
    try testing.expect(std.mem.allEqual(u8, out[31 * block_size ..][0..block_size], 0));
    try testing.expect(image.Journal.super(out).?.start == 0);
}
