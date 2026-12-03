//! The parts of a fork's scrub that read ext4's files (`scrub.zig`):
//!
//! - main's private SSH host keys (`/etc/ssh/ssh_host_*_key`) and the login files of the agents
//!   Silo knows, under `/root` and every `/home/*`, are removed as ext4 removes a file: their
//!   blocks punched, their name dropped, one link fewer, no size, and the inode on the orphan
//!   list, every checksum written again. The fork's kernel deletes them at mount, or empties a
//!   file another hard link still names. The fork makes its own host keys and signs in on its
//!   own (`fork-identity`, `SiloLoginIsolation`'s `RemoveFile`);
//! - the files on the orphan list or in the orphan file, open after their last name went, have
//!   their blocks punched;
//!   a file being truncated has those past its end punched. The list stays: the fork's kernel
//!   finishes the deletions at mount and frees the blocks;
//! - every regular file is read in the order of its own blocks, so a token or a private key split
//!   across blocks that are not next to each other on the disk is overwritten on every side.
//!
//! Every directory, inode and extent tree is the guest's: each walk is bounded, a path has a
//! fixed length, and a structure the reader refuses fails the scrub.

const std = @import("std");
const io_mod = @import("io.zig");
const ext4 = @import("ext4.zig");
const meta_csum = @import("csum.zig");

const StorageIo = io_mod.StorageIo;
const block_size = ext4.block_size;
const Block = ext4.Block;

/// The most blocks of one directory read.
const dir_blocks_max = 4096;
/// The most extents of one file read.
const file_extents_max = 4096;
/// The most homes under `/home` scrubbed; a disk with more fails the scrub.
const homes_max = 1024;
/// The most inodes followed on the orphan list and named by the orphan file, together.
const orphans_max = 65536;
/// The most blocks of the orphan file read; mke2fs makes it a few hundred at most.
const orphan_blocks_max = 4096;
pub const root_ino = 2;

pub const Error = io_mod.Error || ext4.Error || error{
    OutOfMemory,
    TooMany,
    /// The orphan list loops, names no inode, or is longer than any filesystem's; or the orphan
    /// file is not a file, has a block with no magic, or names an inode past the filesystem.
    Orphans,
    /// A private key with no end runs past `pem_cap`.
    Pem,
    /// On a filesystem that keeps metadata checksums, a block to change has no checksum or a
    /// wrong one: the scrub does not seal what it cannot trust.
    Checksum,
};

/// The login files of the agents Silo knows, under a home.
const login_files = [_][]const []const u8{
    &.{ ".codex", "auth.json" },
    &.{ ".claude", ".credentials.json" },
    &.{".claude.json"},
    &.{ ".gemini", "oauth_creds.json" },
};

pub const Fs = struct {
    gpa: std.mem.Allocator,
    s: StorageIo,
    h: io_mod.Handle,
    geo: *const ext4.Geo,
    reader: ext4.Reader,
    /// The filesystem keeps metadata checksums, from this seed.
    sums: bool,
    seed: u32,
    exts: []ext4.Extent,
    /// The superblock as the scrub leaves it: the orphan list grows as files are removed.
    sb: [1024]u8,
    /// The inodes on the orphan list.
    orphans: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// The orphan file, once `checkOrphanFile` found it whole; 0 before, or when there is none.
    orphan_file: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, s: StorageIo, h: io_mod.Handle, geo: *const ext4.Geo, reader: ext4.Reader, sb: []const u8) Error!Fs {
        return .{
            .gpa = gpa,
            .s = s,
            .h = h,
            .geo = geo,
            .reader = reader,
            .sums = meta_csum.metadataCsum(sb),
            .seed = meta_csum.seed(sb),
            .exts = try gpa.alloc(ext4.Extent, file_extents_max),
            .sb = sb[0..1024].*,
        };
    }

    pub fn deinit(self: *Fs) void {
        self.gpa.free(self.exts);
        self.orphans.deinit(self.gpa);
    }

    /// Whether inode `ino` is marked in use in its group's inode bitmap.
    fn allocated(self: *Fs, ino: u32) Error!bool {
        const g = (ino - 1) / self.geo.ipg;
        if (g >= self.geo.groups.len) return false;
        if (self.geo.groups[g].flags & ext4.bg_inode_uninit != 0) return false;
        var bitmap: Block = undefined;
        try self.reader.get(self.geo.groups[g].ibitmap, &bitmap);
        const i = (ino - 1) % self.geo.ipg;
        return bitmap[i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0;
    }

    fn lastOrphan(self: *const Fs) u32 {
        return ext4.le32(&self.sb, 0xE8);
    }

    /// Puts `ino` at the head of the orphan list, its next in its deletion time, and writes the
    /// superblock with its checksum.
    fn addOrphan(self: *Fs, ino: u32, inode: []u8) Error!void {
        std.mem.writeInt(u32, inode[20..24], self.lastOrphan(), .little);
        std.mem.writeInt(u32, self.sb[0xE8..0xEC], ino, .little);
        if (self.sums) meta_csum.sealSuper(&self.sb);
        try self.s.pwrite(self.h, &self.sb, 1024);
        try self.orphans.put(self.gpa, ino, {});
    }

    const Loaded = struct { inode: ext4.Inode, block: u64, off: usize };

    fn load(self: *Fs, ino: u32, raw: *Block) Error!Loaded {
        const loc = try self.geo.inodeLoc(ino);
        try self.reader.get(loc.block, raw);
        return .{ .inode = try ext4.Inode.parse(raw[loc.off..][0..self.geo.inode_size]), .block = loc.block, .off = loc.off };
    }

    /// The extents of `inode`, in the order of its blocks.
    fn extentsOf(self: *Fs, inode: *const ext4.Inode) Error![]const ext4.Extent {
        var tree: [64]u64 = undefined;
        const got = try ext4.extents(self.geo, inode, self.reader, self.exts, &tree);
        return self.exts[0..got.extents];
    }

    /// Calls `visit` with each live entry of directory `dir`, and the block that holds it,
    /// until it returns true.
    fn entries(self: *Fs, dir: u32, ctx: anytype, comptime visit: fn (@TypeOf(ctx), u64, ext4.Dirent) Error!bool) Error!void {
        var raw: Block = undefined;
        const d = try self.load(dir, &raw);
        switch (d.inode.kind()) {
            .dir => {},
            .file, .link, .other => return,
        }
        var tree: [64]u64 = undefined;
        var exts: [64]ext4.Extent = undefined;
        const got = try ext4.extents(self.geo, &d.inode, self.reader, &exts, &tree);
        var seen: usize = 0;
        var block: Block = undefined;
        for (exts[0..got.extents]) |e| {
            for (0..e.len) |k| {
                seen += 1;
                if (seen > dir_blocks_max) return error.TooMany;
                try self.reader.get(e.pblk + k, &block);
                var it: ext4.Dirents = .{ .block = &block };
                while (try it.next()) |entry| {
                    if (try visit(ctx, e.pblk + k, entry)) return;
                }
            }
        }
    }

    /// The inode named `name` in directory `dir`, or null.
    pub fn lookup(self: *Fs, dir: u32, name: []const u8) Error!?u32 {
        const Find = struct {
            name: []const u8,
            found: ?u32 = null,
            fn visit(f: *@This(), _: u64, e: ext4.Dirent) Error!bool {
                if (!std.mem.eql(u8, e.name, f.name)) return false;
                f.found = e.ino;
                return true;
            }
        };
        var f: Find = .{ .name = name };
        try self.entries(dir, &f, Find.visit);
        return f.found;
    }

    /// The inode at `path` under `dir`, or null when a part is missing.
    fn walk(self: *Fs, dir: u32, path: []const []const u8) Error!?u32 {
        var at = dir;
        for (path) |part| at = (try self.lookup(at, part)) orelse return null;
        return at;
    }

    /// Punches every block of `inode` from logical block `from` on.
    fn punchFrom(self: *Fs, inode: *const ext4.Inode, from: u64) Error!void {
        for (try self.extentsOf(inode)) |e| {
            const end = @as(u64, e.lblk) + e.len;
            if (end <= from) continue;
            const skip = if (from > e.lblk) from - e.lblk else 0;
            try self.s.punch(self.h, (e.pblk + skip) * block_size, (e.len - skip) * block_size);
        }
    }

    /// Removes the name `name` of file `ino` in directory `dir` as ext4 removes a file: its blocks
    /// punched, its size 0, one link fewer, and the inode on the orphan list. The fork's kernel
    /// finishes at mount: it deletes an inode with no link left, and truncates one that keeps
    /// another name, which reads as an empty file. Inode, directory block and superblock keep
    /// their checksums.
    fn remove(self: *Fs, dir: u32, ino: u32, name: []const u8) Error!void {
        var raw: Block = undefined;
        const f = try self.load(ino, &raw);
        switch (f.inode.kind()) {
            .file => {},
            .dir, .link, .other => return,
        }
        try self.punchFrom(&f.inode, 0);
        try self.dropName(dir, ino, name);
        // The block may have been rewritten by the name's removal: read it again.
        try self.reader.get(f.block, &raw);
        const b = raw[f.off..][0..self.geo.inode_size];
        const links = std.mem.readInt(u16, b[26..28], .little);
        std.mem.writeInt(u16, b[26..28], if (links > 0) links - 1 else 0, .little);
        std.mem.writeInt(u32, b[4..8], 0, .little);
        std.mem.writeInt(u32, b[108..112], 0, .little);
        if (!self.orphans.contains(ino)) try self.addOrphan(ino, b);
        if (self.sums) meta_csum.sealInode(self.seed, ino, b);
        try self.s.pwrite(self.h, &raw, f.block * block_size);
    }

    /// Removes the entry `name` of `ino` from directory `dir`.
    fn dropName(self: *Fs, dir: u32, ino: u32, name: []const u8) Error!void {
        const Find = struct {
            name: []const u8,
            ino: u32,
            block: ?u64 = null,
            fn visit(f: *@This(), b: u64, e: ext4.Dirent) Error!bool {
                if (e.ino != f.ino or !std.mem.eql(u8, e.name, f.name)) return false;
                f.block = b;
                return true;
            }
        };
        var f: Find = .{ .name = name, .ino = ino };
        try self.entries(dir, &f, Find.visit);
        const b = f.block orelse return;
        var block: Block = undefined;
        try self.reader.get(b, &block);
        // On a checksummed filesystem the block must carry its tail and a checksum that holds:
        // a block sealed again after a change would otherwise turn a broken one into a valid one.
        var dir_seed: u32 = 0;
        if (self.sums) {
            var raw: Block = undefined;
            const d = try self.load(dir, &raw);
            dir_seed = meta_csum.inodeSeed(self.seed, dir, d.inode.generation);
            if (!meta_csum.hasDirTail(&block) or !meta_csum.dirBlockOk(dir_seed, &block)) return error.Checksum;
        }
        // The record goes to the one before it, as ext4 deletes; the first of a block is marked
        // unused with inode 0.
        var at: usize = 0;
        var prev: ?usize = null;
        const removed = for (0..block_size / 8) |_| {
            if (at + 8 > block_size) break false;
            const rec = std.mem.readInt(u16, block[at + 4 ..][0..2], .little);
            const nl = block[at + 6];
            if (rec < 8 or at + rec > block_size or 8 + @as(usize, nl) > rec) return error.Dirent;
            if (ext4.le32(&block, at) == ino and std.mem.eql(u8, block[at + 8 ..][0..nl], name)) {
                if (prev) |p| {
                    const prec = std.mem.readInt(u16, block[p + 4 ..][0..2], .little);
                    std.mem.writeInt(u16, block[p + 4 ..][0..2], prec + rec, .little);
                    @memset(block[at..][0 .. 8 + @as(usize, nl)], 0);
                } else {
                    std.mem.writeInt(u32, block[at..][0..4], 0, .little);
                    @memset(block[at + 8 ..][0..nl], 0);
                }
                break true;
            }
            prev = at;
            at += rec;
        } else false;
        if (!removed) return;
        if (self.sums) meta_csum.sealDirBlock(dir_seed, &block);
        try self.s.pwrite(self.h, &block, b * block_size);
    }

    /// Removes main's private host keys and its agents' login files.
    pub fn removeSecrets(self: *Fs) Error!void {
        if (try self.walk(root_ino, &.{ "etc", "ssh" })) |ssh| try self.removeHostKeys(ssh);
        if (try self.lookup(root_ino, "root")) |home| try self.removeLogins(home);
        const homes = (try self.lookup(root_ino, "home")) orelse return;
        var list: std.ArrayList(u32) = .empty;
        defer list.deinit(self.gpa);
        const Homes = struct {
            fs: *Fs,
            list: *std.ArrayList(u32),
            fn visit(h: *@This(), _: u64, e: ext4.Dirent) Error!bool {
                if (h.list.items.len == homes_max) return error.TooMany;
                try h.list.append(h.fs.gpa, e.ino);
                return false;
            }
        };
        var hv: Homes = .{ .fs = self, .list = &list };
        try self.entries(homes, &hv, Homes.visit);
        for (list.items) |home| try self.removeLogins(home);
    }

    fn removeHostKeys(self: *Fs, ssh: u32) Error!void {
        // Names first, then the removals: a removal rewrites the block being read.
        var found: [64]struct { ino: u32, name: [256]u8, len: usize } = undefined;
        const Keys = struct {
            found: @TypeOf(&found),
            n: usize = 0,
            fn visit(k: *@This(), _: u64, e: ext4.Dirent) Error!bool {
                if (!std.mem.startsWith(u8, e.name, "ssh_host_") or !std.mem.endsWith(u8, e.name, "_key")) return false;
                if (k.n == k.found.len) return error.TooMany;
                k.found[k.n] = .{ .ino = e.ino, .name = undefined, .len = e.name.len };
                @memcpy(k.found[k.n].name[0..e.name.len], e.name);
                k.n += 1;
                return false;
            }
        };
        var keys: Keys = .{ .found = &found };
        try self.entries(ssh, &keys, Keys.visit);
        for (found[0..keys.n]) |*k| try self.remove(ssh, k.ino, k.name[0..k.len]);
    }

    fn removeLogins(self: *Fs, home: u32) Error!void {
        for (login_files) |path| {
            const dir = (try self.walk(home, path[0 .. path.len - 1])) orelse continue;
            const name = path[path.len - 1];
            const ino = (try self.lookup(dir, name)) orelse continue;
            try self.remove(dir, ino, name);
        }
    }

    /// Punches the blocks of the files on the orphan list, then checks the orphan file and
    /// punches those it names: all of a file with no name left, those past the end of a file
    /// being truncated.
    pub fn emptyOrphans(self: *Fs) Error!void {
        const seen = &self.orphans;
        var ino = self.lastOrphan();
        var raw: Block = undefined;
        for (0..orphans_max) |_| {
            if (ino == 0) return if (self.geo.feature_compat & ext4.compat_orphan_file != 0) self.checkOrphanFile();
            if (ino > self.geo.inodes_count) return error.Orphans;
            if ((try seen.getOrPut(self.gpa, ino)).found_existing) return error.Orphans;
            // An orphan is an inode in use: allocated in its group's bitmap, with a mode. A free
            // one names no file, and its deletion time is no next.
            if (!try self.allocated(ino)) return error.Orphans;
            const f = try self.load(ino, &raw);
            if (f.inode.mode == 0) return error.Orphans;
            const from = if (f.inode.links == 0) 0 else f.inode.size / block_size + @intFromBool(f.inode.size % block_size != 0);
            switch (f.inode.kind()) {
                .file, .dir => try self.punchFrom(&f.inode, from),
                .link, .other => {},
            }
            // An orphan's next is kept in its deletion time.
            ino = f.inode.dtime;
        }
        return error.Orphans;
    }

    /// Checks the orphan file whole, and when it may hold entries (orphan_present) punches the
    /// blocks of the files they name, as `emptyOrphans` does for the list. The orphan file is a
    /// regular file in use with a link, as mke2fs makes it, whose size is a whole number of
    /// blocks, at most `orphan_blocks_max`, each mapped from its first with no hole, each with the
    /// magic and, on a checksummed filesystem, its own checksum. Only once all of that holds is it the orphan file that
    /// `fileOrderPass` leaves alone. The orphan file is left as it is: the fork's kernel finishes
    /// those deletions at mount. Its entries are written outside the journal, so one can still
    /// name an inode whose deletion the journal replayed: a free inode is passed over.
    fn checkOrphanFile(self: *Fs) Error!void {
        const ino = self.geo.orphan_ino;
        var raw: Block = undefined;
        const of = try self.load(ino, &raw);
        if (!try self.allocated(ino) or of.inode.mode == 0 or of.inode.links == 0) return error.Orphans;
        switch (of.inode.kind()) {
            .file => {},
            .dir, .link, .other => return error.Orphans,
        }
        if (of.inode.size == 0 or of.inode.size % block_size != 0) return error.Orphans;
        const blocks = of.inode.size / block_size;
        if (blocks > orphan_blocks_max) return error.Orphans;
        // The extents are copied out: punching an orphan reads its own into `self.exts`.
        const exts = try self.gpa.dupe(ext4.Extent, try self.extentsOf(&of.inode));
        defer self.gpa.free(exts);
        var next: u64 = 0;
        for (exts) |e| {
            if (e.lblk != next) return error.Orphans;
            next += e.len;
        }
        if (next != blocks) return error.Orphans;
        var ob: Block = undefined;
        for (exts) |e| {
            for (0..e.len) |k| {
                const pblk = e.pblk + k;
                try self.reader.get(pblk, &ob);
                if (ext4.le32(&ob, ext4.orphan_block_magic_at) != ext4.orphan_block_magic) return error.Orphans;
                if (self.sums and !meta_csum.orphanBlockOk(self.seed, ino, of.inode.generation, pblk, &ob)) return error.Checksum;
            }
        }
        self.orphan_file = ino;
        if (!self.geo.orphan_present) return;
        for (exts) |e| {
            for (0..e.len) |k| {
                try self.reader.get(e.pblk + k, &ob);
                try self.emptyOrphanBlock(&ob);
            }
        }
    }

    /// Punches the blocks of the files one block of the orphan file names.
    fn emptyOrphanBlock(self: *Fs, ob: *const Block) Error!void {
        var raw: Block = undefined;
        for (0..ext4.orphan_block_slots) |slot| {
            const ino = ext4.le32(ob, slot * 4);
            if (ino == 0) continue;
            if (ino > self.geo.inodes_count) return error.Orphans;
            if (self.orphans.contains(ino)) continue;
            if (self.orphans.count() >= orphans_max) return error.Orphans;
            if (!try self.allocated(ino)) continue;
            const f = try self.load(ino, &raw);
            if (f.inode.mode == 0) continue;
            try self.orphans.put(self.gpa, ino, {});
            const from = if (f.inode.links == 0) 0 else f.inode.size / block_size + @intFromBool(f.inode.size % block_size != 0);
            switch (f.inode.kind()) {
                .file, .dir => try self.punchFrom(&f.inode, from),
                .link, .other => {},
            }
        }
    }

    /// Reads every regular file in the order of its blocks and overwrites each token and private
    /// key in it, also those that run from one block into another wherever on the disk the two
    /// lie. It runs before the pass over the disk in its own order, which would cut a token at the
    /// end of a block and leave its rest in the file's next block.
    pub fn fileOrderPass(self: *Fs, tokens: []const []const u8) Error!void {
        var bitmap: Block = undefined;
        var raw: Block = undefined;
        const stream = try self.gpa.create(Stream);
        defer self.gpa.destroy(stream);
        for (self.geo.groups, 0..) |g, gi| {
            if (g.flags & ext4.bg_inode_uninit != 0) continue;
            try self.reader.get(g.ibitmap, &bitmap);
            for (0..self.geo.ipg) |i| {
                if (bitmap[i / 8] & (@as(u8, 1) << @intCast(i % 8)) == 0) continue;
                const ino: u32 = @intCast(gi * self.geo.ipg + i + 1);
                // The orphan file, once checked whole, holds inode numbers under a checksum and no
                // token: its blocks are not rewritten.
                if (ino == self.orphan_file) continue;
                const f = try self.load(ino, &raw);
                switch (f.inode.kind()) {
                    .file => {},
                    .dir, .link, .other => continue,
                }
                if (!f.inode.inUse()) continue;
                stream.n = 0;
                stream.carry = .{};
                stream.next = 0;
                if (f.inode.flags & (ext4.extents_flag | ext4.inline_flag) == 0) {
                    try self.blockMapPass(stream, tokens, &f.inode.iblock);
                } else {
                    for (try self.extentsOf(&f.inode)) |e| try self.feedRun(stream, tokens, e.lblk, e.pblk, e.len);
                }
                try self.flush(stream, tokens, true);
            }
        }
    }

    /// Puts block `pblk`, the file's logical block `lblk`, in `stream`, after the blocks before it
    /// in the file's order. A hole ends what reads on: the bytes before it are scanned to their
    /// end.
    fn feed(self: *Fs, stream: *Stream, tokens: []const []const u8, lblk: u64, pblk: u64) Error!void {
        if (stream.n > 0 and lblk != stream.next) try self.flush(stream, tokens, true);
        if (stream.n == stream_blocks) try self.flush(stream, tokens, false);
        try self.reader.get(pblk, stream.block(stream.n));
        stream.pblk[stream.n] = pblk;
        stream.n += 1;
        stream.next = lblk + 1;
    }

    /// Feeds the `len` blocks from `pblk`, the file's logical blocks from `lblk`, as `feed` feeds
    /// each in turn, reading as many as the stream has room for in one read.
    fn feedRun(self: *Fs, stream: *Stream, tokens: []const []const u8, lblk: u64, pblk: u64, len: u64) Error!void {
        var k: u64 = 0;
        while (k < len) {
            if (stream.n > 0 and lblk + k != stream.next) try self.flush(stream, tokens, true);
            if (stream.n == stream_blocks) try self.flush(stream, tokens, false);
            const take: usize = @intCast(@min(len - k, stream_blocks - stream.n));
            // Read as the block reader reads: a block it could not get is unreadable.
            self.s.preadExact(self.h, stream.bytes[stream.n * block_size ..][0 .. take * block_size], (pblk + k) * block_size) catch return error.Unreadable;
            for (0..take) |j| stream.pblk[stream.n + j] = pblk + k + j;
            stream.n += take;
            k += take;
            stream.next = lblk + k;
        }
    }

    /// Feeds a file mapped by ext2's block map, not extents (the resize inode mke2fs makes, or a
    /// file the guest turned back): its twelve direct blocks, then its single, double and triple
    /// indirect trees, in the file's order. Every pointer is the guest's. Its index blocks are
    /// read first, each once: one named twice fails, so a tree that loops ends. Then the data
    /// blocks are fed, and one that is an index block of the file fails, so no index block is
    /// ever scanned or rewritten as data. A pointer past the filesystem fails, and so does a walk
    /// that reads more than `block_map_max` blocks in all, so a tree forged huge ends.
    fn blockMapPass(self: *Fs, stream: *Stream, tokens: []const []const u8, iblock: *const [60]u8) Error!void {
        var map: BlockMap = .{ .fs = self, .stream = stream, .tokens = tokens };
        defer map.indexes.deinit(self.gpa);
        for (1..4) |depth| try map.collect(ext4.le32(iblock, 44 + 4 * depth), @intCast(depth));
        for (0..12) |i| try map.data(i, ext4.le32(iblock, 4 * i));
        var lblk: u64 = 12;
        for (1..4) |depth| try map.index(ext4.le32(iblock, 44 + 4 * depth), @intCast(depth), &lblk);
    }

    /// Scans the blocks of `stream` for what starts in them, all of them when `all`, else all but
    /// the last few, which a key that starts earlier can still run into; writes those it changed
    /// and keeps the rest at the front.
    fn flush(self: *Fs, stream: *Stream, tokens: []const []const u8, all: bool) Error!void {
        const keep: usize = if (all) 0 else @min(stream.n, look_blocks);
        const done = stream.n - keep;
        var dirty: [stream_blocks]bool = @splat(false);
        _ = try scrubWindow(stream.bytes[0 .. stream.n * block_size], done * block_size, tokens, dirty[0..stream.n], &stream.carry, all);
        // A key that runs on goes on in the next window, which starts `done` blocks later; a
        // hole or the file's end ends it.
        if (all) {
            stream.carry = .{};
        } else if (stream.carry.active) {
            stream.carry.at -= done * block_size;
        }
        for (0..done) |b| {
            if (dirty[b]) try self.s.pwrite(self.h, stream.block(b), stream.pblk[b] * block_size);
        }
        for (0..keep) |b| {
            stream.block(b).* = stream.block(done + b).*;
            stream.pblk[b] = stream.pblk[done + b];
            // A block kept and already changed is written when it leaves.
            if (dirty[done + b]) try self.s.pwrite(self.h, stream.block(b), stream.pblk[b] * block_size);
        }
        stream.n = keep;
    }
};

/// The longest token overwritten past its prefix.
pub const token_span_max = 512;
/// The longest prefix of a token.
pub const prefix_max = 64;
/// How far past a block a key that starts in it is read before the window moves on.
pub const pem_max = 16384;
/// The blocks a key that starts in a block can run into.
const look_blocks = pem_max / block_size + 1;
/// The blocks of a file read at once in its own order.
const stream_blocks = 64;

const Stream = struct {
    bytes: [stream_blocks * block_size]u8,
    pblk: [stream_blocks]u64,
    n: usize,
    carry: Carry,
    /// The logical block that follows the last one put in.
    next: u64,

    fn block(self: *Stream, i: usize) *Block {
        return self.bytes[i * block_size ..][0..block_size];
    }
};

/// The most blocks, index and data, read of one file mapped by ext2's block map. The resize inode
/// of a 512 GiB filesystem reads under 4096.
const block_map_max = 65536;
/// The pointers in one index block.
const pointers = block_size / 4;

/// One walk of a block map, and its count of blocks read.
const BlockMap = struct {
    fs: *Fs,
    stream: *Stream,
    tokens: []const []const u8,
    read: u32 = 0,
    /// The file's index blocks, single, double and triple.
    indexes: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn take(w: *BlockMap, blk: u32) Error!void {
        if (!w.fs.geo.within(blk, 1)) return error.Extent;
        w.read += 1;
        if (w.read > block_map_max) return error.Extent;
    }

    /// Records index block `blk`, `depth` levels above the data, and the index blocks below it.
    fn collect(w: *BlockMap, blk: u32, depth: u8) Error!void {
        if (blk == 0) return;
        try w.take(blk);
        if ((try w.indexes.getOrPut(w.fs.gpa, blk)).found_existing) return error.Extent;
        if (depth == 1) return;
        var ib: Block = undefined;
        try w.fs.reader.get(blk, &ib);
        for (0..pointers) |i| try w.collect(ext4.le32(&ib, 4 * i), depth - 1);
    }

    /// Logical block `lblk` at `blk`; 0 is a hole.
    fn data(w: *BlockMap, lblk: u64, blk: u32) Error!void {
        if (blk == 0) return;
        if (w.indexes.contains(blk)) return error.Extent;
        try w.take(blk);
        try w.fs.feed(w.stream, w.tokens, lblk, blk);
    }

    /// The tree of index block `blk`, `depth` levels above the data, from logical block `lblk`.
    fn index(w: *BlockMap, blk: u32, depth: u8, lblk: *u64) Error!void {
        const span = std.math.pow(u64, pointers, depth);
        if (blk == 0) {
            lblk.* += span;
            return;
        }
        try w.take(blk);
        var ib: Block = undefined;
        try w.fs.reader.get(blk, &ib);
        for (0..pointers) |i| {
            const p = ext4.le32(&ib, 4 * i);
            if (depth == 1) {
                try w.data(lblk.*, p);
                lblk.* += 1;
            } else {
                try w.index(p, depth - 1, lblk);
            }
        }
    }
};

/// Zeros `window[i..end]` and marks the 4 KiB blocks it touches in `dirty`.
fn wipe(window: []u8, i: usize, end: usize, dirty: []bool) void {
    @memset(window[i..end], 0);
    if (end == i) return;
    for (i / block_size..(end - 1) / block_size + 1) |b| {
        if (b < dirty.len) dirty[b] = true;
    }
}

/// The longest private key wiped with no `-----END` line: past it the scrub fails.
pub const pem_cap = 256 * 1024;
/// The bytes a window keeps unwiped at its end while a key runs on, so the next window reads
/// an end line split across the two whole.
const pem_line = 80;

/// A private key that runs past the end of a window into the next.
pub const Carry = struct {
    active: bool = false,
    /// Where the wipe stopped, in the window it stopped in; the caller moves it into the next.
    at: usize = 0,
    /// The bytes of the key wiped so far.
    wiped: usize = 0,
};

/// Wipes the private key from `from` through its `-----END ... PRIVATE KEY-----` line, whatever
/// lies between: base64, header lines, comments, punctuation. With no end line in the window's
/// usable part, it wipes that part and `carry` says where to go on; in the last window, it wipes
/// to the end. Returns where the wipe ended. A key wiped past `pem_cap` with no end fails.
fn wipePem(window: []u8, from: usize, final: bool, dirty: []bool, carry: *Carry) error{Pem}!usize {
    const end_marker = "-----END ";
    const tail = "PRIVATE KEY-----";
    const limit = if (final or window.len < pem_line) window.len else window.len - pem_line;
    carry.active = false;
    var found: ?usize = null;
    var search = from;
    // Each turn looks at one "-----END " past the last: at most one per byte of the window.
    while (search < limit) {
        // Searched in the whole window: an end line that starts before the cut and runs across it
        // is read whole here. One that starts after the cut is left, unwiped, to the next window.
        const e = std.mem.indexOfPos(u8, window, search, end_marker) orelse break;
        if (e >= limit) break;
        const line = window[e..@min(window.len, e + pem_line)];
        const line_end = std.mem.indexOfScalar(u8, line, '\n') orelse line.len;
        if (std.mem.indexOf(u8, line[0..line_end], tail)) |t| {
            found = e + t + tail.len;
            break;
        }
        search = e + end_marker.len;
    }
    const end = found orelse limit;
    if (found == null and !final) {
        carry.active = true;
        carry.at = limit;
    }
    if (end > from) {
        carry.wiped += end - from;
        wipe(window, from, end, dirty);
    }
    if (carry.wiped > pem_cap) return error.Pem;
    return end;
}

/// The most bytes of blank lines read between a key's first line and its body, and of the
/// body's first line.
const pem_body_look = 128;

/// Whether the `-----BEGIN ` at `i` starts a private key, as a PEM file writes one: on its own
/// line, `-----BEGIN <label>PRIVATE KEY-----` with a label of capitals, digits, spaces and dashes,
/// then the end of the line; after any lines of spaces only, a first line of printable ASCII and
/// spaces with something printed, ended by LF or CR LF: no tab, no lone CR, no other control.
/// Programs and Python's compiled files hold the markers with no key after them: a NUL or a quote
/// after the header, or binary bytes where the body would be. A key once started is wiped through
/// its end line whatever its later lines hold.
fn pemStart(window: []const u8, i: usize) bool {
    const tail = "PRIVATE KEY-----";
    const label = i + "-----BEGIN ".len;
    const t = std.mem.indexOfPos(u8, window[0..@min(window.len, i + pem_line)], label, tail) orelse return false;
    for (window[label..t]) |ch| {
        if (!std.ascii.isUpper(ch) and !std.ascii.isDigit(ch) and ch != ' ' and ch != '-') return false;
    }
    var at = t + tail.len;
    if (at < window.len and window[at] == '\r') at += 1;
    if (at >= window.len or window[at] != '\n') return false;
    at += 1;
    // Blank lines, spaces and an end of line each, within `pem_body_look` bytes.
    const blank_end = @min(window.len, at + pem_body_look);
    while (true) {
        var j = at;
        while (j < blank_end and window[j] == ' ') j += 1;
        if (j < blank_end and window[j] == '\n') {
            at = j + 1;
        } else if (j + 1 < blank_end and window[j] == '\r' and window[j + 1] == '\n') {
            at = j + 2;
        } else break;
    }
    // The first line of the body: spaces and printable ASCII, ended by LF or CR LF.
    const line_end = @min(window.len, at + pem_body_look);
    var printed = false;
    var k = at;
    while (k < line_end) : (k += 1) {
        switch (window[k]) {
            '\n' => break,
            '\r' => {
                if (k + 1 < window.len and window[k + 1] == '\n') break;
                return false;
            },
            ' ' => {},
            0x21...0x7E => printed = true,
            else => return false,
        }
    }
    return printed;
}

/// Whether any of `tokens` starts in `window[0..starts]`, read through to the window's end. One
/// pass for them all: 16 bytes at a time are held against the tokens' first bytes, and only where
/// one matches are the tokens that start with it compared.
fn anyTokenStarts(window: []const u8, starts: usize, tokens: []const []const u8) bool {
    var first: [256]bool = @splat(false);
    var bytes: [8]u8 = undefined;
    var n: usize = 0;
    for (tokens) |t| {
        if (t.len == 0 or first[t[0]]) continue;
        first[t[0]] = true;
        if (n < bytes.len) bytes[n] = t[0];
        n += 1;
    }
    if (n == 0) return false;
    const lanes = 16;
    const V = @Vector(lanes, u8);
    var i: usize = 0;
    if (n <= bytes.len) {
        while (i + lanes <= starts) : (i += lanes) {
            const v: V = window[i..][0..lanes].*;
            var hit: V = @splat(0);
            for (bytes[0..n]) |b| hit |= @select(u8, v == @as(V, @splat(b)), @as(V, @splat(1)), @as(V, @splat(0)));
            if (@reduce(.Or, hit) == 0) continue;
            for (i..i + lanes) |k| {
                if (first[window[k]] and tokenAt(window, k, tokens)) return true;
            }
        }
    }
    while (i < starts) : (i += 1) {
        if (first[window[i]] and tokenAt(window, i, tokens)) return true;
    }
    return false;
}

fn tokenAt(window: []const u8, i: usize, tokens: []const []const u8) bool {
    for (tokens) |t| {
        if (std.mem.startsWith(u8, window[i..], t)) return true;
    }
    return false;
}

/// Overwrites every token and private key that starts in `window[0..starts]`, reading what
/// follows up to the window's end, and first the rest of a key `carry` says runs on into it.
/// `final` says no window follows. Marks the blocks it changed in `dirty`; returns whether any.
pub fn scrubWindow(window: []u8, starts: usize, tokens: []const []const u8, dirty: []bool, carry: *Carry, final: bool) error{Pem}!bool {
    // Nothing starts in bytes that are all zero, and most of a disk is.
    if (!carry.active and std.mem.allEqual(u8, window[0..starts], 0)) return false;
    var any = false;
    var from: usize = 0;
    if (carry.active) {
        from = try wipePem(window, carry.at, final, dirty, carry);
        any = true;
    }
    // A token's bytes are never zero and a wipe writes only zeros: where no token starts in the
    // window as read, none starts after any wipe, and the scan of each token in turn is skipped.
    if (anyTokenStarts(window, starts, tokens)) for (tokens) |t| {
        var at: usize = 0;
        while (at < starts) {
            const i = std.mem.indexOfPos(u8, window, at, t) orelse break;
            if (i >= starts) break;
            var end = i + t.len;
            while (end < window.len and end - i < t.len + token_span_max and tokenChar(window[end])) end += 1;
            wipe(window, i, end, dirty);
            any = true;
            at = end;
        }
    };
    const begin = "-----BEGIN ";
    while (from < starts and !carry.active) {
        // The next "-----BEGIN " from `from`: each dash in turn, found a vector at a time.
        const i = blk: {
            var d = from;
            while (std.mem.indexOfScalarPos(u8, window[0..starts], d, '-')) |dash| : (d = dash + 1) {
                if (std.mem.startsWith(u8, window[dash..], begin)) break :blk dash;
            }
            break;
        };
        if (!pemStart(window, i)) {
            from = i + begin.len;
            continue;
        }
        carry.wiped = 0;
        from = try wipePem(window, i, final, dirty, carry);
        any = true;
    }
    return any;
}

/// Whether `c` can be part of a token after its prefix.
pub fn tokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
}

const testing = std.testing;

/// `scrubWindow` as it was before its fast paths: a scan of the window per token and per key
/// header. The fast one must do the same on every window.
fn scrubWindowRef(window: []u8, starts: usize, tokens: []const []const u8, dirty: []bool, carry: *Carry, final: bool) error{Pem}!bool {
    var any = false;
    var from: usize = 0;
    if (carry.active) {
        from = try wipePem(window, carry.at, final, dirty, carry);
        any = true;
    }
    for (tokens) |t| {
        var at: usize = 0;
        while (at < starts) {
            const i = std.mem.indexOfPos(u8, window, at, t) orelse break;
            if (i >= starts) break;
            var end = i + t.len;
            while (end < window.len and end - i < t.len + token_span_max and tokenChar(window[end])) end += 1;
            wipe(window, i, end, dirty);
            any = true;
            at = end;
        }
    }
    const begin = "-----BEGIN ";
    while (from < starts and !carry.active) {
        const i = std.mem.indexOfPos(u8, window, from, begin) orelse break;
        if (i >= starts) break;
        if (!pemStart(window, i)) {
            from = i + begin.len;
            continue;
        }
        carry.wiped = 0;
        from = try wipePem(window, i, final, dirty, carry);
        any = true;
    }
    return any;
}

test "the scrub's fast window scan does what the scan of each token in turn does" {
    const tokens = [_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "sk-ant-", "xoxb-", "xoxp-", "ya29." };
    const pieces = [_][]const u8{
        "ghp_",                                                                   "ghp_abc",     "github_pat_11AB", "glpat-x", "sk-ant-api03-k",                                                                   "xoxb-1-2", "ya29.a0", "gh", "g", "sk-", "x",
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ\n-----END RSA PRIVATE KEY-----\n", "-----BEGIN ", "-----",           "-",       "-----BEGIN OPENSSH PRIVATE KEY-----\n\x00\x00-----END OPENSSH PRIVATE KEY-----\n", "\x00",     "\n",      " ",
    };
    const window_len = 3 * block_size;
    var prng = std.Random.DefaultPrng.init(0x5c4b);
    const r = prng.random();
    var a: [window_len]u8 = undefined;
    var b: [window_len]u8 = undefined;
    for (0..4000) |round| {
        // Zeros, text or binary bytes, then pieces at the lanes' edges and anywhere.
        switch (round % 3) {
            0 => @memset(&a, 0),
            1 => for (&a) |*x| {
                x.* = 0x20 + r.uintLessThan(u8, 95);
            },
            else => r.bytes(&a),
        }
        for ([_]usize{ 0, 15, 16, 17, 31, 32 }) |at| {
            if (r.boolean()) {
                const p = pieces[r.uintLessThan(usize, pieces.len)];
                @memcpy(a[at..][0..p.len], p);
            }
        }
        for (0..r.uintLessThan(usize, 12)) |_| {
            const p = pieces[r.uintLessThan(usize, pieces.len)];
            const at = r.uintLessThan(usize, window_len - p.len);
            @memcpy(a[at..][0..p.len], p);
        }
        b = a;
        const starts = r.uintLessThan(usize, window_len + 1);
        const final = r.boolean();
        var da: [3]bool = @splat(false);
        var db: [3]bool = @splat(false);
        var ca: Carry = .{};
        var cb: Carry = .{};
        if (r.uintLessThan(u8, 8) == 0) {
            ca = .{ .active = true, .at = r.uintLessThan(usize, window_len), .wiped = 0 };
            cb = ca;
        }
        const ra = scrubWindow(&a, starts, &tokens, &da, &ca, final);
        const rb = scrubWindowRef(&b, starts, &tokens, &db, &cb, final);
        if (ra) |x| try testing.expectEqual(try rb, x) else |err| try testing.expectError(err, rb);
        try testing.expectEqualSlices(u8, &b, &a);
        try testing.expectEqualSlices(bool, &db, &da);
        try testing.expectEqual(cb, ca);
    }
}

test "a key's body starts with a line of printable text and spaces, after blank lines only" {
    const keys = [_][]const u8{
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJRXBRSUJBQUtD\n",
        "-----BEGIN RSA PRIVATE KEY-----\r\nTUlJRXBRSUJBQUtD\r\n",
        "-----BEGIN PRIVATE KEY-----\n\n\r\n  \nTUlJRXBRSUJBQUtD\n",
        "-----BEGIN RSA PRIVATE KEY-----\n  Proc-Type: 4,ENCRYPTED\n",
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ",
    };
    for (keys) |k| try testing.expect(pemStart(k, 0));
    const not_keys = [_][]const u8{
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ\tRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\n\tTUlJRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ\rRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ\x0bRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ\x0cRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\n\x0b\nTUlJRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\n\x0cTUlJRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\n   \n",
    };
    for (not_keys) |k| {
        if (pemStart(k, 0)) {
            std.debug.print("taken for a key: {any}\n", .{k[32..]});
            return error.TestUnexpectedResult;
        }
    }
}
