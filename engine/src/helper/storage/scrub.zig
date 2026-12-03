//! The login scrub of a fork's disk (`KScrub`, `ForkDiskClean`, `SiloLoginIsolation`'s
//! `RemoveFile`, `PunchFree` and `ScrubCopies`). On the fork's own file, after every delta is laid
//! over its clone and before its flush:
//!
//! 1. the journal's committed transactions are replayed in place, revokes honored, the journal
//!    marked empty and the filesystem marked as needing no recovery, each superblock's checksum
//!    written again, so the bitmaps read are the filesystem's own and the fork mounts;
//! 2. every block of the journal inode is punched: they may hold copies of any metadata block;
//! 3. main's private SSH host keys and its agents' login files are removed, and the blocks of
//!    files on the orphan list punched (`scrub_files.zig`);
//! 4. every regular file is read in the order of its own blocks, and every copy of a known
//!    program's token (its prefix and the token characters after it) and every PEM private key
//!    (through its `-----END ... PRIVATE KEY-----` line, never past) is overwritten with zeros,
//!    also when it runs from one block into another that is not next to it on the disk;
//! 5. every block a group's bitmap marks free is punched: an earlier version of a login file,
//!    written new and renamed over, stays in freed blocks;
//! 6. the whole disk is read in its own order for the same tokens and keys: metadata, and blocks
//!    no file names.
//!
//! A group whose blocks were never initialized (`BLOCK_UNINIT`) never held a file's block on a
//! main the guest did not forge; a guest that sets the flag over blocks holding data keeps them
//! from the punch, and step 6 still overwrites the tokens and keys in them. Everything read is
//! the guest's: a filesystem the reader refuses fails the scrub, and the fork is never made.

const std = @import("std");
const io_mod = @import("io.zig");
const ext4 = @import("ext4.zig");
const jbd2 = @import("jbd2.zig");
const meta_csum = @import("csum.zig");
const files = @import("scrub_files.zig");

const StorageIo = io_mod.StorageIo;
const block_size = ext4.block_size;

pub const token_span_max = files.token_span_max;
pub const prefix_max = files.prefix_max;
pub const pem_max = files.pem_max;
/// The most journal extents followed.
const journal_extents_max = 64;
/// The most revoke records a journal replay keeps.
const revokes_max = 1 << 20;
/// The most journal blocks a replay reads: 64 MiB of a log that waits for its replay.
const replay_blocks_max = 1 << 14;

pub const Error = files.Error || error{Journal};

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

/// The prefixes of the login tokens a fork's disk is scrubbed of (`KScrub`): the tokens of the
/// programs agents sign in with, which a fork must not carry from its source. A fork of a stopped
/// computer and one of a running computer are scrubbed of the same.
pub const login_token_prefixes = [_][]const u8{
    "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "sk-ant-", "xoxb-", "xoxp-", "ya29.",
};

pub fn scrub(gpa: std.mem.Allocator, s: StorageIo, h: io_mod.Handle, tokens: []const []const u8) Error!void {
    for (tokens) |t| if (t.len == 0 or t.len > prefix_max) return error.Journal;
    const size = try s.size(h);
    const blocks = size / block_size;
    var dr: DiskReader = .{ .s = s, .h = h, .blocks = blocks };
    var b0: ext4.Block = undefined;
    try s.preadExact(h, &b0, 0);
    var first = try ext4.Geo.parse(gpa, b0[1024..2048], dr.reader());
    if (first.blocks_count > blocks or first.journal_ino == 0) {
        first.deinit(gpa);
        if (first.blocks_count > blocks) return error.Unreadable;
    } else {
        defer first.deinit(gpa);
        try replay(gpa, s, h, &first, &dr);
    }
    // The geometry as the replay left it: the replay may have rewritten the descriptors.
    try s.preadExact(h, &b0, 0);
    var geo = try ext4.Geo.parse(gpa, b0[1024..2048], dr.reader());
    defer geo.deinit(gpa);
    if (geo.blocks_count > blocks) return error.Unreadable;
    var fs = try files.Fs.init(gpa, s, h, &geo, dr.reader(), b0[1024..2048]);
    defer fs.deinit();
    // The orphan list first: the removals put more files on it.
    try fs.emptyOrphans();
    try fs.removeSecrets();
    try fs.fileOrderPass(tokens);
    try punchFree(s, h, &geo);
    try overwriteTokens(gpa, s, h, size, tokens);
}

/// The journal's blocks, read when the replay first asks for each and kept until it ends. A log
/// that asks for more than `replay_blocks_max` fails the replay rather than stop part way: a
/// transaction left out would leave its bitmap out of the free-block punch.
const Journal = struct {
    gpa: std.mem.Allocator,
    sup: jbd2.Super,
    /// The filesystem block of each journal position.
    map: []u64,
    dr: *DiskReader,
    read: std.AutoHashMapUnmanaged(u32, *jbd2.Block) = .empty,
    /// A block could not be read or kept: the replay fails.
    failed: bool = false,

    fn deinit(self: *Journal) void {
        var it = self.read.valueIterator();
        while (it.next()) |b| self.gpa.destroy(b.*);
        self.read.deinit(self.gpa);
    }

    fn get(ctx: *anyopaque, pos: u32) ?*const jbd2.Block {
        const self: *Journal = @ptrCast(@alignCast(ctx));
        if (pos >= self.map.len) return null;
        if (self.read.get(pos)) |b| return b;
        if (self.read.count() >= replay_blocks_max) {
            self.failed = true;
            return null;
        }
        const b = self.gpa.create(jbd2.Block) catch {
            self.failed = true;
            return null;
        };
        self.dr.reader().get(self.map[pos], b) catch {
            self.gpa.destroy(b);
            self.failed = true;
            return null;
        };
        self.read.put(self.gpa, pos, b) catch {
            self.gpa.destroy(b);
            self.failed = true;
            return null;
        };
        return b;
    }

    fn source(self: *Journal) jbd2.Source {
        return .{ .ctx = self, .get = get };
    }
};

/// Whether transaction `a` comes before `b`, as jbd2 compares its wrapping sequence numbers.
fn seqBefore(a: u32, b: u32) bool {
    const d: i32 = @bitCast(a -% b);
    return d < 0;
}

/// The filesystem blocks of the journal inode, in order.
fn journalMap(gpa: std.mem.Allocator, geo: *const ext4.Geo, dr: *DiskReader) Error![]u64 {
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
    var at: usize = 0;
    for (exts[0..got.extents]) |e| {
        for (0..e.len) |k| {
            map[at] = e.pblk + k;
            at += 1;
        }
    }
    return map;
}

fn replay(gpa: std.mem.Allocator, s: StorageIo, h: io_mod.Handle, geo: *const ext4.Geo, dr: *DiskReader) Error!void {
    const map = try journalMap(gpa, geo, dr);
    defer gpa.free(map);
    var jsb: ext4.Block = undefined;
    try dr.reader().get(map[0], &jsb);
    const sup = jbd2.Super.parse(&jsb) orelse return error.Journal;
    if (sup.maxlen > map.len) return error.Journal;
    if (sup.start != 0) {
        var j: Journal = .{ .gpa = gpa, .sup = sup, .map = map[0..sup.maxlen], .dr = dr };
        defer j.deinit();
        const next = try replayLog(gpa, s, h, geo, &j);
        if (j.failed) return error.Journal;
        // The journal is empty, and the filesystem needs no recovery.
        std.mem.writeInt(u32, jsb[0x18..0x1C], next, .big);
        std.mem.writeInt(u32, jsb[0x1C..0x20], 0, .big);
        if (sup.checksummed()) meta_csum.sealJournalSuper(jsb[0..1024]);
        try s.pwrite(h, &jsb, map[0] * block_size);
        var sb: [1024]u8 = undefined;
        try s.preadExact(h, &sb, 1024);
        const incompat = ext4.le32(&sb, 0x60) & ~@as(u32, ext4.incompat_recover);
        std.mem.writeInt(u32, sb[0x60..0x64], incompat, .little);
        if (meta_csum.metadataCsum(&sb)) meta_csum.sealSuper(&sb);
        try s.pwrite(h, &sb, 1024);
    }
    // Every block of the journal inode but its superblock, past `maxlen` too.
    try punchRuns(s, h, map[1..]);
}

/// Replays every committed transaction in place; returns the sequence after the last.
fn replayLog(gpa: std.mem.Allocator, s: StorageIo, h: io_mod.Handle, geo: *const ext4.Geo, j: *Journal) Error!u32 {
    const sup = j.sup;
    // The newest transaction that revokes each block.
    var revoked: std.AutoHashMapUnmanaged(u64, u32) = .empty;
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
        for (t.revokeSlice()) |r| {
            if (revoked.count() >= revokes_max) return error.Journal;
            const slot = try revoked.getOrPut(gpa, r);
            if (!slot.found_existing or seqBefore(slot.value_ptr.*, seq)) slot.value_ptr.* = seq;
        }
        count += 1;
        pos = t.end;
        seq +%= 1;
    }
    // Pass two: each block in place, unless a revoke of its transaction or a later one names it.
    pos = sup.start;
    seq = sup.sequence;
    var data: jbd2.Block = undefined;
    for (0..count) |_| {
        switch (jbd2.parseTxn(&sup, j.source(), pos, seq, t)) {
            .done => {},
            .missing, .not_here, .bad => return error.Journal,
        }
        for (t.tagSlice()) |tag| {
            if (revoked.get(tag.fs_block)) |r| {
                if (!seqBefore(r, seq)) continue;
            }
            if (!geo.within(tag.fs_block, 1)) return error.Journal;
            const copy = Journal.get(j, tag.pos) orelse return error.Journal;
            jbd2.Txn.dataOf(tag, copy, &data);
            try s.pwrite(h, &data, tag.fs_block * block_size);
        }
        pos = t.end;
        seq +%= 1;
    }
    return seq;
}

/// Punches the blocks `blocks`, a run of neighbours at a time.
fn punchRuns(s: StorageIo, h: io_mod.Handle, blocks: []const u64) Error!void {
    var run_start: u64 = 0;
    var run_len: u64 = 0;
    for (blocks) |b| {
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

/// The pass over the whole disk in its own order: what the file-order pass cannot reach, free
/// blocks before their punch, metadata, and blocks no file names.
fn overwriteTokens(gpa: std.mem.Allocator, s: StorageIo, h: io_mod.Handle, size: u64, tokens: []const []const u8) Error!void {
    // 1 MiB a read: the bytes read twice for what runs past a chunk are 1.5% of the disk.
    const chunk = 256 * block_size;
    const buf = try gpa.alloc(u8, chunk + pem_max);
    defer gpa.free(buf);
    var dirty: [(chunk + pem_max) / block_size]bool = undefined;
    var carry: files.Carry = .{};
    var at: u64 = 0;
    while (at < size) : (at += chunk) {
        const got = try s.pread(h, buf, at);
        @memset(&dirty, false);
        const final = at + got >= size;
        // A token or key is found where it starts: in this chunk, read whole with what follows.
        if (try files.scrubWindow(buf[0..got], @min(got, chunk), tokens, &dirty, &carry, final)) try writeDirty(s, h, buf[0..got], at, &dirty);
        // A key that runs on goes on in the next window, `chunk` bytes later.
        if (carry.active) carry.at -= chunk;
    }
}

/// Writes back the blocks of `buf`, read at `at`, that `dirty` marks, each run of them in one
/// write: a block left as it was is not written, and stays shared with the disk it was cloned
/// from.
fn writeDirty(s: StorageIo, h: io_mod.Handle, buf: []const u8, at: u64, dirty: []const bool) Error!void {
    var b: usize = 0;
    while (b < dirty.len) {
        if (!dirty[b]) {
            b += 1;
            continue;
        }
        var e = b;
        while (e < dirty.len and dirty[e]) e += 1;
        const lo = b * block_size;
        if (lo >= buf.len) return;
        const hi = @min(buf.len, e * block_size);
        try s.pwrite(h, buf[lo..hi], at + lo);
        b = e;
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

test {
    _ = @import("scrub_fuzz_test.zig");
}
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

fn testImage() ![]u8 {
    const disk = try testing.allocator.alloc(u8, 64 * block_size);
    try image.format(disk, true);
    return disk;
}

/// Runs the scrub over `disk` on a simulated machine; returns the scrubbed bytes.
fn scrubbed(sim: *io_mod.SimStorageIo, disk: []const u8, toks: []const []const u8) ![]const u8 {
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    try s.pwrite(h, disk, 0);
    try scrub(testing.allocator, s, h, toks);
    return sim.contents("fork.tmp") orelse error.TestUnexpectedResult;
}

test "the scrub keeps the superblocks' checksums whole" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const disk = try testImage();
    defer testing.allocator.free(disk);
    image.sealChecksums(disk);
    const logical = try testing.allocator.dupe(u8, disk);
    defer testing.allocator.free(logical);
    image.setBlockUsed(logical, 40, true);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(testing.allocator);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, testing.allocator);
    // The guest's ext4 seals what it writes: a journal that needs recovery.
    const sb = disk[1024..2048];
    std.mem.writeInt(u32, sb[0x60..0x64], ext4.le32(sb, 0x60) | ext4.incompat_recover, .little);
    meta_csum.sealSuper(sb);
    meta_csum.sealJournalSuper(disk[image.journal_block * block_size ..][0..1024]);
    const out = try scrubbed(&sim, disk, &.{"SILOTOKEN-"});
    try testing.expect(ext4.le32(out[1024..2048], 0x60) & ext4.incompat_recover == 0);
    try testing.expect(meta_csum.superOk(out[1024..2048]));
    try testing.expect(meta_csum.journalSuperOk(out[image.journal_block * block_size ..][0..1024]));
}

test "the scrub removes main's host keys, its agents' login files and private keys anywhere" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    const root = image.root_block;
    try image.makeDir(d, 13, 40, image.root_ino, root, "etc");
    try image.makeDir(d, 14, 41, 13, 40, "ssh");
    const pem = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXk+/AAA=\n-----END OPENSSH PRIVATE KEY-----\n";
    try image.makeFile(d, 15, 42, 41, "ssh_host_ed25519_key", pem);
    try image.makeFile(d, 16, 43, 41, "ssh_host_ed25519_key.pub", "ssh-ed25519 AAAApublic host");
    try image.makeDir(d, 17, 44, image.root_ino, root, "root");
    try image.makeDir(d, 18, 45, 17, 44, ".claude");
    try image.makeFile(d, 19, 46, 45, ".credentials.json", "{\"t\":\"credsecret-claude\"}");
    try image.makeFile(d, 20, 47, 44, ".claude.json", "{\"k\":\"claudejsonsecret\"}");
    try image.makeDir(d, 21, 48, image.root_ino, root, "home");
    try image.makeDir(d, 22, 49, 21, 48, "ana");
    try image.makeDir(d, 23, 50, 22, 49, ".codex");
    try image.makeFile(d, 24, 51, 50, "auth.json", "{\"k\":\"codexsecret\"}");
    // A transcript quoting a private key.
    try image.makeFile(d, 25, 52, root, "notes.txt", "said: -----BEGIN RSA PRIVATE KEY-----\nTUlJRXBRSUJBQUtD+/=\n-----END RSA PRIVATE KEY----- ok");
    const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
    for ([_][]const u8{ "b3BlbnNzaC1rZXk", "credsecret", "claudejsonsecret", "codexsecret", "TUlJRXBRSUJBQUtD", "BEGIN RSA PRIVATE" }) |secret| {
        if (std.mem.indexOf(u8, out, secret) != null) {
            std.debug.print("still there: {s}\n", .{secret});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.indexOf(u8, out, "ssh-ed25519 AAAApublic host") != null);
    var it: ext4.Dirents = .{ .block = out[41 * block_size ..][0..block_size] };
    var names: usize = 0;
    while (try it.next()) |e| {
        try testing.expect(!std.mem.eql(u8, e.name, "ssh_host_ed25519_key"));
        names += 1;
    }
    try testing.expectEqual(@as(usize, 1), names);
}

test "the scrub finds a token split across a file's blocks that are not next to each other" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    image.writeInodeExtents(d, 26, 0x8180, 2 * block_size, 1, &.{ .{ 53, 1 }, .{ 55, 1 } }, 1);
    image.setInodeUsed(d, 26, true);
    for ([_]u64{ 53, 54, 55 }) |b| image.setBlockUsed(d, b, true);
    try image.addEntry(d, image.root_block, 26, "chat.log", 1);
    @memcpy(d[54 * block_size - 7 ..][0..7], "SILOTOK");
    @memcpy(d[55 * block_size ..][0..15], "EN-v1fragsecret");
    @memset(d[54 * block_size ..][0..block_size], 'x');
    const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
    try testing.expect(std.mem.indexOf(u8, out, "fragsecret") == null);
    try testing.expect(std.mem.indexOf(u8, out, "SILOTOK") == null);
}

test "the scrub empties the blocks of files on the orphan list" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    // A login file renamed over while a program held it open: no name, blocks still in use.
    image.writeInode(d, 27, 0x8180, 20, 0, 56, 1, 1);
    image.setInodeUsed(d, 27, true);
    image.setBlockUsed(d, 56, true);
    @memcpy(d[56 * block_size ..][0..20], "{\"r\":\"orphansecret\"}");
    std.mem.writeInt(u32, d[1024 + 0xE8 ..][0..4], 27, .little);
    const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
    try testing.expect(std.mem.indexOf(u8, out, "orphansecret") == null);
}

test "a journal that replays a broken superblock fails the scrub, and frees what it held once" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const disk = try testImage();
    defer testing.allocator.free(disk);
    const logical = try testing.allocator.dupe(u8, disk);
    defer testing.allocator.free(logical);
    // The journal holds block 0 with its superblock's magic gone.
    @memset(logical[1024 + 56 ..][0..2], 0);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(testing.allocator);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{0}, &touched, testing.allocator);
    try testing.expectError(error.NotExt4, scrubbed(&sim, disk, &.{"SILOTOKEN-"}));
}

test "an orphan list that loops or names no inode fails the scrub" {
    for ([_]u32{ 27, 9999 }) |next| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        image.writeInode(d, 27, 0x8180, 20, 0, 56, 1, 1);
        image.setInodeUsed(d, 27, true);
        std.mem.writeInt(u32, d[(image.itable_block * block_size) + 26 * image.inode_size + 20 ..][0..4], next, .little);
        std.mem.writeInt(u32, d[1024 + 0xE8 ..][0..4], 27, .little);
        try testing.expectError(error.Orphans, scrubbed(&sim, d, &.{"SILOTOKEN-"}));
    }
}

test "orphan_present on a filesystem with no orphan file is refused" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    std.mem.writeInt(u32, d[1024 + 0x64 ..][0..4], ext4.le32(d[1024..2048], 0x64) | ext4.ro_orphan_present, .little);
    try testing.expectError(error.Feature, scrubbed(&sim, d, &.{"SILOTOKEN-"}));
}

/// The orphan file's inode and its one block, as mke2fs places them: inode 12 of generation 5.
const orphan_ino = 12;
const orphan_gen = 5;
const orphan_block = 57;

/// A disk with an orphan file whose entries are `slots`, its block's magic `magic`, and, when
/// `csum`, metadata checksums with the block's own, which is broken when `bad_sum`. Inode 27, a
/// login file renamed over while a program held it open, is on the orphan file alone.
fn orphanFileDisk(d: []u8, slots: []const u32, magic: u32, csum: bool, bad_sum: bool) void {
    orphanFileDiskWith(d, slots, magic, csum, bad_sum, true);
}

/// As `orphanFileDisk`, with orphan_present set when `present`.
fn orphanFileDiskWith(d: []u8, slots: []const u32, magic: u32, csum: bool, bad_sum: bool, present: bool) void {
    const sb = d[1024..2048];
    std.mem.writeInt(u32, sb[0x5C..0x60], ext4.le32(sb, 0x5C) | ext4.compat_orphan_file, .little);
    if (present) std.mem.writeInt(u32, sb[0x64..0x68], ext4.le32(sb, 0x64) | ext4.ro_orphan_present, .little);
    std.mem.writeInt(u32, sb[0x280..0x284], orphan_ino, .little);
    image.writeInode(d, orphan_ino, 0x8180, block_size, 1, orphan_block, 1, orphan_gen);
    image.setInodeUsed(d, orphan_ino, true);
    image.setBlockUsed(d, orphan_block, true);
    image.writeInode(d, 27, 0x8180, 20, 0, 56, 1, 1);
    image.setInodeUsed(d, 27, true);
    image.setBlockUsed(d, 56, true);
    @memcpy(d[56 * block_size ..][0..20], "{\"r\":\"orphansecret\"}");
    const ob = d[orphan_block * block_size ..][0..block_size];
    @memset(ob, 0);
    for (slots, 0..) |ino, i| std.mem.writeInt(u32, ob[i * 4 ..][0..4], ino, .little);
    std.mem.writeInt(u32, ob[ext4.orphan_block_magic_at..][0..4], magic, .little);
    if (csum) {
        image.sealChecksums(d);
        meta_csum.sealOrphanBlock(meta_csum.seed(sb), orphan_ino, orphan_gen, orphan_block, ob);
        if (bad_sum) ob[block_size - 1] ^= 1;
        meta_csum.sealSuper(sb);
    }
}

test "the scrub empties the blocks of files on the orphan file alone, and its checksums hold" {
    for ([_]bool{ false, true }) |csum| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        // Slot 3 names 30, a free inode: the orphan file is written outside the journal and can
        // still name a file whose deletion the journal replayed.
        orphanFileDisk(d, &.{ 0, 0, 27, 30 }, ext4.orphan_block_magic, csum, false);
        const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
        try testing.expect(std.mem.indexOf(u8, out, "orphansecret") == null);
        try testing.expect(!image.blockUsed(out, 56) or std.mem.allEqual(u8, out[56 * block_size ..][0..block_size], 0));
        // The orphan file is left for the fork's kernel, as it was.
        try testing.expectEqualSlices(u8, d[orphan_block * block_size ..][0..block_size], out[orphan_block * block_size ..][0..block_size]);
        if (csum) {
            const sb = out[1024..2048];
            try testing.expect(meta_csum.superOk(sb));
            try testing.expect(meta_csum.orphanBlockOk(meta_csum.seed(sb), orphan_ino, orphan_gen, orphan_block, out[orphan_block * block_size ..][0..block_size]));
        }
    }
}

test "an orphan file with a wrong magic, a wrong checksum or an inode past the filesystem fails the scrub" {
    const Case = struct { slots: []const u32, magic: u32, csum: bool, bad_sum: bool, err: anyerror };
    const cases = [_]Case{
        .{ .slots = &.{27}, .magic = 0x0b10ca05, .csum = false, .bad_sum = false, .err = error.Orphans },
        .{ .slots = &.{27}, .magic = ext4.orphan_block_magic, .csum = true, .bad_sum = true, .err = error.Checksum },
        .{ .slots = &.{ 27, 9999 }, .magic = ext4.orphan_block_magic, .csum = false, .bad_sum = false, .err = error.Orphans },
    };
    for (cases) |c| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        orphanFileDisk(d, c.slots, c.magic, c.csum, c.bad_sum);
        try testing.expectError(c.err, scrubbed(&sim, d, &.{"SILOTOKEN-"}));
    }
}

test "an orphan file that is empty, has a hole, no link, or whose size is not its blocks fails the scrub" {
    const Shape = enum { empty, part_block, hole, short_map, past_size, no_link };
    for (std.enums.values(Shape)) |shape| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        orphanFileDisk(d, &.{27}, ext4.orphan_block_magic, false, false);
        image.setBlockUsed(d, orphan_block + 1, true);
        switch (shape) {
            .empty => image.writeInode(d, orphan_ino, 0x8180, 0, 1, 0, 0, orphan_gen),
            .part_block => image.writeInode(d, orphan_ino, 0x8180, block_size - 8, 1, orphan_block, 1, orphan_gen),
            // Its one block mapped at logical block 1: block 0 is a hole.
            .hole => {
                image.writeInode(d, orphan_ino, 0x8180, 2 * block_size, 1, orphan_block, 1, orphan_gen);
                std.mem.writeInt(u32, inodeBytes(d, orphan_ino)[40 + 12 ..][0..4], 1, .little);
            },
            .short_map => image.writeInode(d, orphan_ino, 0x8180, 2 * block_size, 1, orphan_block, 1, orphan_gen),
            // mke2fs gives the orphan file one link; one with none is a deleted file.
            .no_link => image.writeInode(d, orphan_ino, 0x8180, block_size, 0, orphan_block, 1, orphan_gen),
            .past_size => {
                @memcpy(d[(orphan_block + 1) * block_size ..][0..block_size], d[orphan_block * block_size ..][0..block_size]);
                image.writeInode(d, orphan_ino, 0x8180, block_size, 1, orphan_block, 2, orphan_gen);
            },
        }
        if (scrubbed(&sim, d, &.{"SILOTOKEN-"})) |_| {
            std.debug.print("shape {t}\n", .{shape});
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.Orphans, err);
    }
}

test "an orphan file is checked even with no orphan in it, and a forged one fails the scrub" {
    // A sound orphan file with orphan_present clear: read, and the scrub goes on.
    {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        orphanFileDiskWith(d, &.{}, ext4.orphan_block_magic, true, false, false);
        _ = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
    }
    // The inode the superblock names, a file of anything else: its blocks have no magic, or
    // its checksums fail. Never passed over as an orphan file.
    for ([_]struct { magic: u32, bad_sum: bool, err: anyerror }{
        .{ .magic = 0, .bad_sum = false, .err = error.Orphans },
        .{ .magic = ext4.orphan_block_magic, .bad_sum = true, .err = error.Checksum },
    }) |c| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        orphanFileDiskWith(d, &.{}, c.magic, true, c.bad_sum, false);
        try testing.expectError(c.err, scrubbed(&sim, d, &.{"SILOTOKEN-"}));
    }
}

/// A file of two blocks, 53 and 55, with block 54 between them another file's.
fn twoBlockFile(d: []u8) !void {
    image.writeInodeExtents(d, 26, 0x8180, 2 * block_size, 1, &.{ .{ 53, 1 }, .{ 55, 1 } }, 1);
    image.setInodeUsed(d, 26, true);
    for ([_]u64{ 53, 54, 55 }) |b| image.setBlockUsed(d, b, true);
    try image.addEntry(d, image.root_block, 26, "chat.log", 1);
    @memset(d[54 * block_size ..][0..block_size], 'x');
}

test "a token whose whole prefix ends one block and whose body starts another is overwritten" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    try twoBlockFile(d);
    @memcpy(d[54 * block_size - 10 ..][0..10], "SILOTOKEN-");
    @memcpy(d[55 * block_size ..][0..12], "v1bodysecret");
    const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
    try testing.expect(std.mem.indexOf(u8, out, "bodysecret") == null);
}

test "a private key across a file's blocks goes, and the text after it stays" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    try twoBlockFile(d);
    const key = "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAkeybodyone+/\nAAAAkeybodytwo==\n-----END OPENSSH PRIVATE KEY-----\nKEEP THIS TEXT";
    const split = 40;
    @memcpy(d[54 * block_size - split ..][0..split], key[0..split]);
    @memcpy(d[55 * block_size ..][0 .. key.len - split], key[split..]);
    const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
    try testing.expect(std.mem.indexOf(u8, out, "keybodyone") == null);
    try testing.expect(std.mem.indexOf(u8, out, "keybodytwo") == null);
    try testing.expect(std.mem.indexOf(u8, out, "KEEP THIS TEXT") != null);
}

/// Gives directory block `b` of directory `dir` the tail that holds its checksum.
fn addDirTail(d: []u8, b: u64) void {
    const blk = d[b * block_size ..][0..block_size];
    var at: usize = 0;
    // The last record gives up the block's last 12 bytes.
    for (0..block_size / 8) |_| {
        const rec = std.mem.readInt(u16, blk[at + 4 ..][0..2], .little);
        if (at + rec == block_size) {
            std.mem.writeInt(u16, blk[at + 4 ..][0..2], rec - 12, .little);
            break;
        }
        at += rec;
    }
    const t = blk[block_size - 12 ..];
    @memset(t, 0);
    std.mem.writeInt(u16, t[4..6], 12, .little);
    t[7] = 0xDE;
}

fn inodeBytes(d: []u8, ino: u32) []u8 {
    return d[image.itable_block * block_size + (ino - 1) * image.inode_size ..][0..image.inode_size];
}

test "secrets are removed as ext4 removes files, and every checksum holds" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    const root = image.root_block;
    try image.makeDir(d, 13, 40, image.root_ino, root, "etc");
    try image.makeDir(d, 14, 41, 13, 40, "ssh");
    try image.makeFile(d, 15, 42, 41, "ssh_host_rsa_key", "hostkeysecret");
    try image.makeDir(d, 17, 44, image.root_ino, root, "root");
    try image.makeDir(d, 18, 45, 17, 44, ".codex");
    try image.makeFile(d, 19, 46, 45, "auth.json", "codexsecret");
    try image.makeFile(d, 20, 47, 44, ".claude.json", "claudesecret");
    // A second name of the same file, which stays as an empty file.
    try image.addEntry(d, root, 20, "backup.json", 1);
    std.mem.writeInt(u16, inodeBytes(d, 20)[26..28], 2, .little);
    image.sealChecksums(d);
    const sb = d[1024..2048];
    const seed = meta_csum.seed(sb);
    for ([_]u64{ 41, 44, 45 }) |b| addDirTail(d, b);
    const dirs = [_]struct { b: u64, ino: u32 }{ .{ .b = 41, .ino = 14 }, .{ .b = 44, .ino = 17 }, .{ .b = 45, .ino = 18 } };
    for (dirs) |x| meta_csum.sealDirBlock(meta_csum.inodeSeed(seed, x.ino, 1), d[x.b * block_size ..][0..block_size]);
    for (1..30) |i| meta_csum.sealInode(seed, @intCast(i), inodeBytes(d, @intCast(i)));
    meta_csum.sealSuper(sb);

    const out = try testing.allocator.dupe(u8, try scrubbed(&sim, d, &.{"SILOTOKEN-"}));
    defer testing.allocator.free(out);
    for ([_][]const u8{ "hostkeysecret", "codexsecret", "claudesecret" }) |secret| {
        try testing.expect(std.mem.indexOf(u8, out, secret) == null);
    }
    const osb = out[1024..2048];
    try testing.expect(meta_csum.superOk(osb));
    for (dirs) |x| try testing.expect(meta_csum.dirBlockOk(meta_csum.inodeSeed(seed, x.ino, 1), out[x.b * block_size ..][0..block_size]));
    for (1..30) |i| try testing.expect(meta_csum.inodeOk(seed, @intCast(i), inodeBytes(out, @intCast(i))));
    // Each removed file is on the orphan list with no size: the fork's kernel deletes the two
    // with no name left and empties the one that keeps its second name.
    var on_list: [3]u32 = undefined;
    var n: usize = 0;
    var ino = ext4.le32(osb, 0xE8);
    while (ino != 0 and n < on_list.len) : (n += 1) {
        on_list[n] = ino;
        const b = inodeBytes(out, ino);
        try testing.expectEqual(@as(u32, 0), ext4.le32(b, 4));
        ino = ext4.le32(b, 20);
    }
    try testing.expectEqual(@as(u32, 0), ino);
    std.mem.sort(u32, on_list[0..n], {}, std.sort.asc(u32));
    try testing.expectEqualSlices(u32, &.{ 15, 19, 20 }, on_list[0..n]);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, inodeBytes(out, 15)[26..28], .little));
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, inodeBytes(out, 20)[26..28], .little));
    // The names are gone from their blocks; the second name stays.
    var it: ext4.Dirents = .{ .block = out[44 * block_size ..][0..block_size] };
    while (try it.next()) |e| try testing.expect(!std.mem.eql(u8, e.name, ".claude.json"));
    var it2: ext4.Dirents = .{ .block = out[root * block_size ..][0..block_size] };
    var kept = false;
    while (try it2.next()) |e| kept = kept or std.mem.eql(u8, e.name, "backup.json");
    try testing.expect(kept);
}

/// A `metadata_csum` disk with `/root/.claude.json`; its directory block's tail is as `tail` says.
const Tail = enum { none, good, bad };

fn checksummedLogin(d: []u8, tail: Tail) !void {
    try image.makeDir(d, 17, 44, image.root_ino, image.root_block, "root");
    try image.makeFile(d, 20, 47, 44, ".claude.json", "claudesecret");
    image.sealChecksums(d);
    const seed = meta_csum.seed(d[1024..2048]);
    const blk = d[44 * block_size ..][0..block_size];
    switch (tail) {
        .none => {},
        .good, .bad => {
            addDirTail(d, 44);
            meta_csum.sealDirBlock(meta_csum.inodeSeed(seed, 17, 1), blk);
        },
    }
    switch (tail) {
        .bad => blk[block_size - 4] ^= 1,
        .none, .good => {},
    }
    for (1..30) |i| meta_csum.sealInode(seed, @intCast(i), inodeBytes(d, @intCast(i)));
    meta_csum.sealSuper(d[1024..2048]);
}

test "on a checksummed filesystem, a directory block with no checksum tail or a bad one fails the scrub" {
    for ([_]Tail{ .none, .bad }) |tail| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        try checksummedLogin(d, tail);
        try testing.expectError(error.Checksum, scrubbed(&sim, d, &.{"SILOTOKEN-"}));
    }
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    try checksummedLogin(d, .good);
    const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
    try testing.expect(std.mem.indexOf(u8, out, "claudesecret") == null);
}

/// A file at blocks 30 and on holding `bytes`.
fn bigFile(d: []u8, bytes: []const u8) !void {
    const n = (bytes.len + block_size - 1) / block_size;
    image.writeInodeExtents(d, 26, 0x8180, bytes.len, 1, &.{.{ 30, n }}, 1);
    image.setInodeUsed(d, 26, true);
    for (30..30 + n) |b| image.setBlockUsed(d, b, true);
    try image.addEntry(d, image.root_block, 26, "keys.txt", 1);
    @memcpy(d[30 * block_size ..][0..bytes.len], bytes);
}

test "a private key longer than 16 KiB goes whole, and the text after it stays" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "notes\n-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00FF\n\n");
    while (text.items.len < 24 * 1024) try text.appendSlice(testing.allocator, "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo0123456789+/\n");
    try text.appendSlice(testing.allocator, "-----END RSA PRIVATE KEY-----\nKEEP THIS TEXT\n");
    try bigFile(d, text.items);
    const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
    try testing.expect(std.mem.indexOf(u8, out, "QUJDREVG") == null);
    try testing.expect(std.mem.indexOf(u8, out, "PRIVATE KEY") == null);
    try testing.expect(std.mem.indexOf(u8, out, "KEEP THIS TEXT") != null);
}

test "a private key with no end past 256 KiB fails the scrub" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testing.allocator.alloc(u8, 112 * block_size);
    defer testing.allocator.free(d);
    try image.format(d, true);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "-----BEGIN RSA PRIVATE KEY-----\n");
    while (text.items.len < 72 * block_size) try text.appendSlice(testing.allocator, "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo0123456789+/\n");
    try bigFile(d, text.items[0 .. 72 * block_size]);
    try testing.expectError(error.Pem, scrubbed(&sim, d, &.{"SILOTOKEN-"}));
}

test "an orphan list that names a free inode fails the scrub" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    // Inode 27 is free: not in the inode bitmap, all zeros.
    std.mem.writeInt(u32, d[1024 + 0xE8 ..][0..4], 27, .little);
    try testing.expectError(error.Orphans, scrubbed(&sim, d, &.{"SILOTOKEN-"}));
    // In the bitmap, but with no mode: as free.
    var sim2 = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim2.deinit();
    image.setInodeUsed(d, 27, true);
    try testing.expectError(error.Orphans, scrubbed(&sim2, d, &.{"SILOTOKEN-"}));
}

test "a private key with punctuation in its body goes whole, in one block or across two" {
    for ([_]usize{ 100, block_size - 30 }) |at| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        try text.appendNTimes(testing.allocator, 'n', at);
        try text.appendSlice(testing.allocator, "\n-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAone!bang\n# comment; (x)\nAAAAtwo?\n-----END OPENSSH PRIVATE KEY-----\nKEEP THIS TEXT\n");
        try bigFile(d, text.items);
        const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
        for ([_][]const u8{ "AAAAone", "bang", "comment", "AAAAtwo", "PRIVATE KEY" }) |left| {
            if (std.mem.indexOf(u8, out, left) != null) {
                std.debug.print("still there at {d}: {s}\n", .{ at, left });
                return error.TestUnexpectedResult;
            }
        }
        try testing.expect(std.mem.indexOf(u8, out, "KEEP THIS TEXT") != null);
    }
}

test "a key's end line across the edge of a window is read whole, and the text after it stays" {
    // The file-order pass reads 64 blocks at a time, and wipes up to 80 bytes short of their end.
    const cutoff = 64 * block_size - 80;
    for ([_]usize{ 1, 3, 8, 9 }) |k| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testing.allocator.alloc(u8, 112 * block_size);
        defer testing.allocator.free(d);
        try image.format(d, true);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        try text.appendNTimes(testing.allocator, 'n', 200 * 1024);
        try text.appendSlice(testing.allocator, "\n-----BEGIN OPENSSH PRIVATE KEY-----\n");
        while (text.items.len < cutoff - k - 1) try text.append(testing.allocator, 'Q');
        try text.append(testing.allocator, '\n');
        text.shrinkRetainingCapacity(cutoff - k);
        try text.appendSlice(testing.allocator, "-----END OPENSSH PRIVATE KEY-----\nKEEP THIS TEXT\n");
        // More of the file, so a window ends inside the key.
        try text.appendNTimes(testing.allocator, 't', 2 * block_size);
        try bigFile(d, text.items);
        const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
        try testing.expect(std.mem.indexOf(u8, out, "QQQQ") == null);
        try testing.expect(std.mem.indexOf(u8, out, "PRIVATE KEY") == null);
        if (std.mem.indexOf(u8, out, "KEEP THIS TEXT\n") == null) {
            std.debug.print("text after the key lost with its end line {d} bytes before the edge\n", .{k});
            return error.TestUnexpectedResult;
        }
    }
}

/// Makes file `ino` a regular file mapped by ext2's block map, not extents, as mke2fs makes the
/// resize inode: `direct` its first twelve blocks (0 a hole), then single, double and triple
/// indirect blocks.
fn blockMapFile(d: []u8, ino: u32, size: u64, direct: []const u32, ind: u32, dind: u32, tind: u32) void {
    image.writeInode(d, ino, 0x8180, size, 1, 0, 0, 1);
    const b = inodeBytes(d, ino);
    std.mem.writeInt(u32, b[32..36], 0, .little);
    @memset(b[40..100], 0);
    for (direct, 0..) |p, i| std.mem.writeInt(u32, b[40 + 4 * i ..][0..4], p, .little);
    std.mem.writeInt(u32, b[40 + 48 ..][0..4], ind, .little);
    std.mem.writeInt(u32, b[40 + 52 ..][0..4], dind, .little);
    std.mem.writeInt(u32, b[40 + 56 ..][0..4], tind, .little);
    image.setInodeUsed(d, ino, true);
}

/// Writes pointer `i` of the index block `b`.
fn pointTo(d: []u8, b: u64, i: usize, to: u32) void {
    std.mem.writeInt(u32, d[b * block_size + 4 * i ..][0..4], to, .little);
}

test "a file mapped by indirect blocks, as the resize inode, is read in its own order and left as it is" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    // Inode 7: one double indirect block (40), one indirect block (41), three leaves out of order.
    blockMapFile(d, 7, 4299210752, &.{}, 0, 40, 0);
    pointTo(d, 40, 0, 41);
    for ([_]u32{ 44, 42, 43 }, 0..) |leaf, i| pointTo(d, 41, i, leaf);
    for (40..45) |b| image.setBlockUsed(d, b, true);
    for (42..45) |b| @memset(d[b * block_size ..][0..block_size], @intCast(b));
    const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
    try testing.expectEqualSlices(u8, d[40 * block_size .. 45 * block_size], out[40 * block_size .. 45 * block_size]);
}

test "a token split between a direct block and the first indirect one is overwritten" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    // Logical block 11 at 45, logical block 12 through the indirect block 46 at 47.
    var direct: [12]u32 = @splat(0);
    direct[11] = 45;
    blockMapFile(d, 26, 13 * block_size, &direct, 46, 0, 0);
    pointTo(d, 46, 0, 47);
    for (45..48) |b| image.setBlockUsed(d, b, true);
    try image.addEntry(d, image.root_block, 26, "chat.log", 1);
    @memset(d[45 * block_size ..][0..block_size], 'x');
    @memcpy(d[46 * block_size - 7 ..][0..7], "SILOTOK");
    @memcpy(d[47 * block_size ..][0..15], "EN-v1fragsecret");
    const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
    try testing.expect(std.mem.indexOf(u8, out, "fragsecret") == null);
    try testing.expect(std.mem.indexOf(u8, out, "SILOTOK") == null);
    // The indirect block keeps its pointer.
    try testing.expectEqual(@as(u32, 47), ext4.le32(out, 46 * block_size));
}

test "a hole between two blocks of a block-mapped file ends what reads on" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    blockMapFile(d, 26, 3 * block_size, &.{ 45, 0, 47 }, 0, 0, 0);
    for ([_]u64{ 45, 47 }) |b| image.setBlockUsed(d, b, true);
    try image.addEntry(d, image.root_block, 26, "chat.log", 1);
    @memset(d[45 * block_size ..][0..block_size], 'x');
    @memcpy(d[46 * block_size - 7 ..][0..7], "SILOTOK");
    @memcpy(d[47 * block_size ..][0..12], "EN-v1keepers");
    const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
    try testing.expect(std.mem.indexOf(u8, out, "EN-v1keepers") != null);
}

test "a block-mapped file with a pointer past the disk, or a tree that loops, fails the scrub" {
    const Case = enum { leaf_past, index_past, loop };
    for (std.enums.values(Case)) |case| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        switch (case) {
            .leaf_past => blockMapFile(d, 26, block_size, &.{9999}, 0, 0, 0),
            .index_past => blockMapFile(d, 26, 13 * block_size, &.{}, 9999, 0, 0),
            // A double indirect block whose every pointer is itself: read over and over.
            .loop => {
                blockMapFile(d, 26, 1 << 40, &.{}, 0, 40, 0);
                for (0..block_size / 4) |i| pointTo(d, 40, i, 40);
                image.setBlockUsed(d, 40, true);
            },
        }
        try testing.expectError(error.Extent, scrubbed(&sim, d, &.{"SILOTOKEN-"}));
    }
}

/// A disk of 112 blocks with file 26 of `bytes` at block 30: `head`, then binary bytes, no `-`
/// among them, to `len`.
fn binaryDisk(head: []const u8, len: usize) ![]u8 {
    const d = try testing.allocator.alloc(u8, 112 * block_size);
    errdefer testing.allocator.free(d);
    try image.format(d, true);
    const bytes = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(bytes);
    for (bytes, 0..) |*b, i| {
        const v: u8 = @truncate(i *% 37 +% (i >> 9));
        b.* = if (v == '-') 0 else v;
    }
    @memcpy(bytes[0..head.len], head);
    try bigFile(d, bytes);
    return d;
}

test "a private key's markers in a program's bytes, with no key after them, are left as they are" {
    const heads = [_][]const u8{
        // libcrypto's .rodata: no end of line after the header, then no end line at all.
        "-----BEGIN ENCRYPTED PRIVATE KEY-----\x00\x00\x00Cannot decrypt PEM-encoded private key\x00",
        // sshd's and ssh-keygen's .rodata: the two markers, NUL bytes between.
        "-----BEGIN OPENSSH PRIVATE KEY-----\n\x00\x00\x00\x00-----END OPENSSH PRIVATE KEY-----\n\x00",
        "-----BEGIN OPENSSH PRIVATE KEY-------END OPENSSH PRIVATE KEY----\x00",
        // A .pyc: the header and its end of line, then marshaled bytes and no end line.
        "-----BEGIN OPENSSH PRIVATE KEY-----\nr\xa6\x00\x00\x00",
        // Python source: the marker as a literal.
        "    b\"-----BEGIN OPENSSH PRIVATE KEY-----\",\n",
    };
    for (heads) |head| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try binaryDisk(head, 76 * block_size);
        defer testing.allocator.free(d);
        const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
        try testing.expectEqualSlices(u8, d[30 * block_size ..][0 .. 76 * block_size], out[30 * block_size ..][0 .. 76 * block_size]);
    }
}

test "a private key goes whole with CR LF, a blank line, a header line, or a NUL on a later line" {
    const keys = [_][]const u8{
        "-----BEGIN RSA PRIVATE KEY-----\r\nTUlJRXBRSUJBQUtD\r\nZm9vYmFy\r\n-----END RSA PRIVATE KEY-----\r\n",
        "-----BEGIN PRIVATE KEY-----\n\nTUlJRXBRSUJBQUtD\n-----END PRIVATE KEY-----\n",
        "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00FF\n\nTUlJRXBRSUJBQUtD\n-----END RSA PRIVATE KEY-----\n",
        "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXk+/AAA=\nTUlJ\x00RXBRSUJBQUtD\n-----END OPENSSH PRIVATE KEY-----\n",
    };
    for (keys) |key| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        var text: [512]u8 = undefined;
        const body = try std.fmt.bufPrint(&text, "before {s}after", .{key});
        try image.makeFile(d, 26, 30, image.root_block, "key.pem", body);
        const out = try scrubbed(&sim, d, &.{"SILOTOKEN-"});
        for ([_][]const u8{ "BEGIN", "TUlJ", "PRIVATE KEY", "Proc-Type" }) |gone| {
            if (std.mem.indexOf(u8, out, gone) != null) {
                std.debug.print("still there: {s} of {s}\n", .{ gone, key[0..20] });
                return error.TestUnexpectedResult;
            }
        }
        try testing.expect(std.mem.indexOf(u8, out, "before ") != null);
        try testing.expect(std.mem.indexOf(u8, out, "after") != null);
    }
}

test "the pass over the disk writes back only the blocks it changed" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    const size = 3 * 1024 * 1024;
    const bytes = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(bytes);
    @memset(bytes, 'x');
    // A token across the edge of two blocks, and one in the last block.
    const at = 1536 * 1024 - 6;
    @memcpy(bytes[at..][0..21], "ghp_0123456789abcdef ");
    @memcpy(bytes[size - 30 ..][0..21], "ghp_fedcba9876543210 ");
    try s.pwrite(h, bytes, 0);
    try s.fullsync(h);
    try overwriteTokens(testing.allocator, s, h, size, &.{"ghp_"});
    var written: usize = 0;
    for (sim.pending.items) |ch| switch (ch) {
        .write => |w| {
            try testing.expect(w.off % block_size == 0 and w.bytes.len % block_size == 0);
            written += w.bytes.len;
        },
        .entry => {},
    };
    try testing.expectEqual(@as(usize, 3 * block_size), written);
    const out = sim.contents("fork.tmp").?;
    try testing.expect(!holdsToken(out, &.{"ghp_"}));
    try testing.expectEqual(@as(usize, size - 42), std.mem.count(u8, out, "x"));
}

test "a block-mapped file whose data names one of its own index blocks fails the scrub, the block untouched" {
    const Case = enum { direct_names_indirect, leaf_names_double };
    for (std.enums.values(Case)) |case| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        const index_block: u64 = switch (case) {
            // Logical block 0 is the single indirect block itself.
            .direct_names_indirect => blk: {
                blockMapFile(d, 26, 13 * block_size, &.{46}, 46, 0, 0);
                pointTo(d, 46, 0, 47);
                image.setBlockUsed(d, 47, true);
                break :blk 46;
            },
            // A leaf of the double indirect block's tree is that block.
            .leaf_names_double => blk: {
                blockMapFile(d, 26, 1 << 30, &.{}, 0, 40, 0);
                pointTo(d, 40, 0, 41);
                pointTo(d, 41, 0, 40);
                image.setBlockUsed(d, 41, true);
                break :blk 40;
            },
        };
        image.setBlockUsed(d, index_block, true);
        @memcpy(d[index_block * block_size + 2048 ..][0..17], "SILOTOKEN-v1inner");
        try image.addEntry(d, image.root_block, 26, "chat.log", 1);
        const before = d[index_block * block_size ..][0..block_size].*;
        try testing.expectError(error.Extent, scrubbed(&sim, d, &.{"SILOTOKEN-"}));
        const s = sim.storage();
        const h = try s.open("fork.tmp");
        defer s.close(h);
        var after: [block_size]u8 = undefined;
        try s.preadExact(h, &after, index_block * block_size);
        try testing.expectEqualSlices(u8, &before, &after);
    }
}
