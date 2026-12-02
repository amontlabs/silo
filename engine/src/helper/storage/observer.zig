//! The live ext4 jbd2 commit tap (`file-changes-from-outside-v2`): the disk source's facts, read
//! off libkrun's write hook from the bytes each write landed with (the hook's bounce buffer, so
//! root inside cannot change them after they are read), and said as `matcher.FileFact`s.
//!
//! A write to the journal is kept until its transaction commits; the transaction is then read
//! with every checksum the journal carries (`jbd2.zig`) and its blocks compared with the last
//! committed copy of each:
//!
//! - an inode table block gives, for each inode that changed, a `create` (an inode taken into
//!   use and named in the same transaction) or a `change` of its mode, size, time or blocks; a
//!   change of blocks also names the data blocks it allocated, as file data;
//! - a directory block gives a `link`, an `unlink` or a `rename` for each name added or removed;
//! - any other block of the filesystem's own is `unowned`.
//!
//! Every fact of a journal block has `metadata = true`. A data block written in place gives a
//! `write` of the file whose extents hold it, or `unowned`. A fact read from a journal without
//! checksums says `checksum_unchecked`.
//!
//! What it cannot follow is an explicit gap, never a silence: a journal block of a transaction
//! already applied, a metadata block written outside the journal that no commit accounts for, a
//! transaction or a structure the readers refuse, a name longer than a fact holds, a table full.
//! Every table is fixed at the start, every loop bounded by one.

const std = @import("std");
const matcher = @import("matcher");
const ext4 = @import("ext4.zig");
const jbd2 = @import("jbd2.zig");

const types = matcher.types;
const FileFact = types.FileFact;
const block_size = ext4.block_size;
const Block = ext4.Block;

pub const Limits = struct {
    /// Journal blocks kept while their transaction has not committed.
    journal_blocks: u32 = 1024,
    /// Last committed copies of metadata blocks.
    shadows: u32 = 512,
    /// Directory blocks known, with their directory.
    dir_blocks: u32 = 2048,
    /// Extents of files known, with their file.
    owners: u32 = 4096,
};

pub const GapReason = enum {
    /// The journal's superblock or the journal inode cannot be read: nothing is followed.
    journal,
    /// A transaction the reader refuses: a checksum, a block type, a count.
    transaction,
    /// A journal block of a transaction already applied.
    replayed_transaction,
    /// A metadata block written in place that no committed copy accounts for.
    metadata_outside_journal,
    /// An inode, an extent tree or a directory block the reader refuses.
    structure,
    /// A name longer than a fact holds.
    name_too_long,
    /// A table of the observer is full.
    table_full,
    /// The log was followed again from a later transaction.
    resync,
};

pub const Gap = struct { reason: GapReason, block: u64 = 0, commit: types.Tid = 0 };

pub const Event = union(enum) {
    fact: struct { commit: types.Tid, fact: FileFact, checksum_unchecked: bool },
    gap: Gap,
};

/// Where the observer's events go.
pub const Sink = struct {
    ctx: *anyopaque,
    emit: *const fn (*anyopaque, Event) void,
};

const Slot = struct { block: u64, data: Block };
const DirBlock = struct { block: u64, ino: u32 };
const Owner = struct { start: u64, len: u64, ino: u32, gen: u32 };

pub const Observer = struct {
    gpa: std.mem.Allocator,
    sink: Sink,
    dev: u32,
    geo: ext4.Geo,
    reader: ext4.Reader,
    sup: ?jbd2.Super,
    /// The filesystem block of each journal position.
    jmap: []u64,
    /// Kept journal blocks, by position: an index into `jcache`, or none.
    jslot: []?u32,
    jcache: []Slot,
    jfree: std.ArrayList(u32) = .empty,
    next_start: u32 = 0,
    next_seq: u32 = 0,
    stalled: bool = false,
    shadows: []Slot,
    shadow_count: usize = 0,
    dirs: []DirBlock,
    dir_count: usize = 0,
    owners: []Owner,
    owner_count: usize = 0,
    txn: *jbd2.Txn,
    /// Inodes taken into use by the transaction being applied, not yet named.
    created: [64]u32 = undefined,
    created_count: usize = 0,

    pub const Error = ext4.Error || error{OutOfMemory};

    /// Starts on the filesystem as `reader` reads it at boot. A journal it cannot read is a gap,
    /// and the observer then says only gaps and in-place data.
    pub fn init(gpa: std.mem.Allocator, reader: ext4.Reader, sink: Sink, dev: u32, limits: Limits) Error!Observer {
        var b0: Block = undefined;
        try reader.get(0, &b0);
        var geo = try ext4.Geo.parse(gpa, b0[1024..2048], reader);
        errdefer geo.deinit(gpa);
        var self: Observer = .{
            .gpa = gpa,
            .sink = sink,
            .dev = dev,
            .geo = geo,
            .reader = reader,
            .sup = null,
            .jmap = &.{},
            .jslot = &.{},
            .jcache = try gpa.alloc(Slot, limits.journal_blocks),
            .shadows = try gpa.alloc(Slot, limits.shadows),
            .dirs = try gpa.alloc(DirBlock, limits.dir_blocks),
            .owners = try gpa.alloc(Owner, limits.owners),
            .txn = try gpa.create(jbd2.Txn),
        };
        for (0..limits.journal_blocks) |i| try self.jfree.append(gpa, @intCast(limits.journal_blocks - 1 - i));
        self.openJournal() catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => self.gap(.{ .reason = .journal }),
        };
        return self;
    }

    pub fn deinit(self: *Observer) void {
        self.geo.deinit(self.gpa);
        self.gpa.free(self.jmap);
        self.gpa.free(self.jslot);
        self.gpa.free(self.jcache);
        self.jfree.deinit(self.gpa);
        self.gpa.free(self.shadows);
        self.gpa.free(self.dirs);
        self.gpa.free(self.owners);
        self.gpa.destroy(self.txn);
    }

    fn openJournal(self: *Observer) Error!void {
        if (self.geo.journal_ino == 0) return error.Inode;
        const ino = try self.inode(self.geo.journal_ino, null);
        var exts: [64]ext4.Extent = undefined;
        var tree: [64]u64 = undefined;
        const got = try ext4.extents(&self.geo, &ino, self.reader, &exts, &tree);
        var total: u64 = 0;
        for (exts[0..got.extents]) |e| {
            if (e.lblk != total) return error.Extent;
            total += e.len;
        }
        if (total == 0 or total > jbd2.journal_max) return error.Extent;
        self.jmap = try self.gpa.alloc(u64, @intCast(total));
        var at: usize = 0;
        for (exts[0..got.extents]) |e| {
            for (0..e.len) |k| {
                self.jmap[at] = e.pblk + k;
                at += 1;
            }
        }
        var jsb: Block = undefined;
        try self.reader.get(self.jmap[0], &jsb);
        const sup = jbd2.Super.parse(&jsb) orelse return error.Superblock;
        if (sup.maxlen > self.jmap.len) return error.Superblock;
        self.jslot = try self.gpa.alloc(?u32, sup.maxlen);
        @memset(self.jslot, null);
        self.sup = sup;
        self.next_start = if (sup.start != 0) sup.start else sup.first;
        self.next_seq = sup.sequence;
    }

    fn gap(self: *Observer, g: Gap) void {
        self.sink.emit(self.sink.ctx, .{ .gap = g });
    }

    fn fact(self: *Observer, commit: types.Tid, f: FileFact) void {
        const unchecked = if (self.sup) |s| !s.checksummed() else true;
        self.sink.emit(self.sink.ctx, .{ .fact = .{ .commit = commit, .fact = f, .checksum_unchecked = unchecked } });
    }

    /// The journal position of filesystem block `b`, if it is one.
    fn journalPos(self: *const Observer, b: u64) ?u32 {
        if (self.sup == null) return null;
        for (self.jmap, 0..) |m, i| {
            if (m == b) return @intCast(i);
        }
        return null;
    }

    // --- The hook.

    /// A write the guest landed: `bytes` from filesystem block `first`, whole blocks.
    pub fn written(self: *Observer, first: u64, bytes: []const u8) void {
        const n = bytes.len / block_size;
        var commit_seen = false;
        for (0..n) |i| {
            const b = first + i;
            const data: *const Block = bytes[i * block_size ..][0..block_size];
            if (self.journalPos(b)) |pos| {
                if (self.keepJournal(pos, data)) commit_seen = true;
                continue;
            }
            self.inPlace(b, data);
        }
        if (commit_seen) self.drain();
    }

    /// Keeps a journal block; returns whether it is a commit block.
    fn keepJournal(self: *Observer, pos: u32, data: *const Block) bool {
        if (pos == 0) return false;
        const is_journal = ext4.be32(data, 0) == jbd2.magic;
        if (is_journal) {
            const seq = ext4.be32(data, 8);
            // A transaction older than the next one is applied already: a block of it now is a
            // rewrite the kernel never makes.
            if (seqBefore(seq, self.next_seq)) {
                self.gap(.{ .reason = .replayed_transaction, .block = self.jmap[pos], .commit = seq });
                return false;
            }
        }
        const slot = if (self.jslot[pos]) |s| s else blk: {
            const s = self.jfree.pop() orelse {
                self.gap(.{ .reason = .table_full, .block = self.jmap[pos] });
                return false;
            };
            self.jslot[pos] = s;
            break :blk s;
        };
        self.jcache[slot] = .{ .block = pos, .data = data.* };
        return is_journal and ext4.be32(data, 4) == jbd2.block_commit;
    }

    fn get(ctx: *anyopaque, pos: u32) ?*const Block {
        const self: *Observer = @ptrCast(@alignCast(ctx));
        if (pos >= self.jslot.len) return null;
        const s = self.jslot[pos] orelse return null;
        return &self.jcache[s].data;
    }

    fn forget(self: *Observer, pos: u32) void {
        if (pos >= self.jslot.len) return;
        const s = self.jslot[pos] orelse return;
        self.jslot[pos] = null;
        self.jfree.appendAssumeCapacity(s);
    }

    /// Applies every transaction committed, in order.
    fn drain(self: *Observer) void {
        const sup = self.sup orelse return;
        // Each turn applies one transaction or stops; at most one pass round the log.
        for (0..sup.maxlen) |_| {
            if (self.stalled and !self.resync()) return;
            switch (jbd2.parseTxn(&sup, .{ .ctx = self, .get = get }, self.next_start, self.next_seq, self.txn)) {
                .done => {
                    self.apply(self.txn);
                    var pos = self.txn.start;
                    for (0..self.txn.blocks_read) |_| {
                        self.forget(pos);
                        pos = sup.next(pos);
                    }
                    self.next_start = self.txn.end;
                    self.next_seq +%= 1;
                },
                .missing, .not_here => return,
                .bad => {
                    self.gap(.{ .reason = .transaction, .commit = self.next_seq });
                    self.stalled = true;
                },
            }
        }
    }

    /// After a transaction it could not read, follows the log again from the oldest later
    /// descriptor kept, and says so.
    fn resync(self: *Observer) bool {
        var best: ?struct { pos: u32, seq: u32 } = null;
        for (self.jslot, 0..) |s, pos| {
            const slot = s orelse continue;
            const d = &self.jcache[slot].data;
            if (ext4.be32(d, 0) != jbd2.magic or ext4.be32(d, 4) != jbd2.block_descriptor) continue;
            const seq = ext4.be32(d, 8);
            if (!seqBefore(self.next_seq, seq)) continue;
            if (best) |b| {
                if (!seqBefore(seq, b.seq)) continue;
            }
            best = .{ .pos = @intCast(pos), .seq = seq };
        }
        const b = best orelse return false;
        self.next_start = b.pos;
        self.next_seq = b.seq;
        self.stalled = false;
        self.gap(.{ .reason = .resync, .commit = b.seq });
        return true;
    }

    fn seqBefore(a: u32, b: u32) bool {
        const d: i32 = @bitCast(a -% b);
        return d < 0;
    }

    // --- Writes in place.

    fn inPlace(self: *Observer, b: u64, data: *const Block) void {
        if (self.isMetadata(b)) {
            // The kernel writes a block in place after its commit: the bytes are the committed
            // ones, or the block was never journaled since the start.
            const s = self.shadowOf(b) orelse {
                self.gap(.{ .reason = .metadata_outside_journal, .block = b });
                return;
            };
            if (!std.mem.eql(u8, &self.shadows[s].data, data)) self.gap(.{ .reason = .metadata_outside_journal, .block = b });
            return;
        }
        var f: FileFact = .{ .op = .unowned };
        if (self.ownerOf(b)) |o| {
            f.op = .write;
            f.file = .{ .dev = self.dev, .ino = o.ino, .gen = o.gen };
        }
        f.ranges[0] = .{ .start = b, .len = 1 };
        f.range_count = 1;
        self.fact(0, f);
    }

    fn isMetadata(self: *const Observer, b: u64) bool {
        if (self.geo.isStaticMeta(b)) return true;
        return self.dirOf(b) != null;
    }

    fn shadowOf(self: *const Observer, b: u64) ?usize {
        for (self.shadows[0..self.shadow_count], 0..) |s, i| {
            if (s.block == b) return i;
        }
        return null;
    }

    fn dirOf(self: *const Observer, b: u64) ?u32 {
        for (self.dirs[0..self.dir_count]) |d| {
            if (d.block == b) return d.ino;
        }
        return null;
    }

    fn ownerOf(self: *const Observer, b: u64) ?Owner {
        for (self.owners[0..self.owner_count]) |o| {
            if (b >= o.start and b - o.start < o.len) return o;
        }
        return null;
    }

    /// The last committed copy of `b`, from the boot disk the first time.
    fn previous(self: *Observer, b: u64, out: *Block) bool {
        if (self.shadowOf(b)) |s| {
            out.* = self.shadows[s].data;
            return true;
        }
        self.reader.get(b, out) catch return false;
        return true;
    }

    fn remember(self: *Observer, b: u64, data: *const Block) void {
        if (self.shadowOf(b)) |s| {
            self.shadows[s].data = data.*;
            return;
        }
        if (self.shadow_count == self.shadows.len) {
            self.gap(.{ .reason = .table_full, .block = b });
            return;
        }
        self.shadows[self.shadow_count] = .{ .block = b, .data = data.* };
        self.shadow_count += 1;
    }

    // --- Transactions.

    fn apply(self: *Observer, t: *const jbd2.Txn) void {
        self.created_count = 0;
        var data: Block = undefined;
        // Inodes first: a directory's inode names the blocks its entries are in.
        for ([_]bool{ true, false }) |inodes| {
            for (t.tagSlice()) |tag| {
                const copy = get(self, tag.pos) orelse continue;
                jbd2.Txn.dataOf(tag, copy, &data);
                if (!self.geo.within(tag.fs_block, 1)) {
                    if (inodes) self.gap(.{ .reason = .structure, .block = tag.fs_block, .commit = t.seq });
                    continue;
                }
                const first_ino = self.geo.itableInode(tag.fs_block);
                if ((first_ino != null) != inodes) continue;
                var old: Block = undefined;
                const had = self.previous(tag.fs_block, &old);
                if (first_ino) |ino| {
                    if (had) self.inodeBlock(t.seq, tag.fs_block, ino, &old, &data) else self.gap(.{ .reason = .structure, .block = tag.fs_block, .commit = t.seq });
                } else if (self.dirOf(tag.fs_block)) |dir| {
                    if (had) self.dirBlock(t.seq, tag.fs_block, dir, &old, &data) else self.gap(.{ .reason = .structure, .block = tag.fs_block, .commit = t.seq });
                } else {
                    var f: FileFact = .{ .op = .unowned, .metadata = true };
                    f.ranges[0] = .{ .start = tag.fs_block, .len = 1 };
                    f.range_count = 1;
                    self.fact(t.seq, f);
                }
                self.remember(tag.fs_block, &data);
            }
        }
        // An inode taken into use that no name in the transaction named.
        for (self.created[0..self.created_count]) |ino| {
            const n = self.inode(ino, null) catch continue;
            self.fact(t.seq, .{ .op = .create, .file = .{ .dev = self.dev, .ino = ino, .gen = n.generation }, .mode = n.mode, .size = n.size, .metadata = true });
        }
    }

    /// Inode `ino` as the shadow or the disk holds it, or as `block` holds it.
    fn inode(self: *Observer, ino: u32, block: ?*const Block) Error!ext4.Inode {
        const loc = try self.geo.inodeLoc(ino);
        if (block) |b| return ext4.Inode.parse(b[loc.off..][0..self.geo.inode_size]);
        var b: Block = undefined;
        if (!self.previous(loc.block, &b)) return error.Unreadable;
        return ext4.Inode.parse(b[loc.off..][0..self.geo.inode_size]);
    }

    fn inodeBlock(self: *Observer, seq: u32, b: u64, first: u32, old: *const Block, new: *const Block) void {
        const size = self.geo.inode_size;
        const per = block_size / size;
        for (0..per) |i| {
            const ino: u32 = first + @as(u32, @intCast(i));
            const ob = old[i * size ..][0..size];
            const nb = new[i * size ..][0..size];
            if (std.mem.eql(u8, ob, nb)) continue;
            const o = ext4.Inode.parse(ob) catch continue;
            const n = ext4.Inode.parse(nb) catch continue;
            const key: types.FileKey = .{ .dev = self.dev, .ino = ino, .gen = n.generation };
            self.learn(seq, ino, &n);
            const blocks_moved = !std.mem.eql(u8, &o.iblock, &n.iblock) and n.inUse();
            if (!o.inUse() and n.inUse()) {
                if (self.created_count < self.created.len) {
                    self.created[self.created_count] = ino;
                    self.created_count += 1;
                } else self.fact(seq, .{ .op = .create, .file = key, .mode = n.mode, .size = n.size, .metadata = true });
                if (blocks_moved) self.blocksChanged(seq, key, &n);
                continue;
            }
            const what: types.What = .{
                .size = o.size != n.size,
                .mode = o.mode != n.mode,
                .mtime = o.mtime != n.mtime,
            };
            var f: FileFact = .{ .op = .change, .file = key, .what = what, .mode = n.mode, .size = n.size, .metadata = true };
            f.ranges[0] = .{ .start = b, .len = 1 };
            f.range_count = 1;
            self.fact(seq, f);
            if (blocks_moved) self.blocksChanged(seq, key, &n);
        }
    }

    /// A change of a file's blocks: the data blocks its extents now hold, as file data.
    fn blocksChanged(self: *Observer, seq: u32, key: types.FileKey, n: *const ext4.Inode) void {
        var exts: [types.limits.ranges_per_fact]ext4.Extent = undefined;
        var tree: [ext4.depth_max * 4]u64 = undefined;
        const got = ext4.extents(&self.geo, n, self.reader, &exts, &tree) catch {
            self.gap(.{ .reason = .structure, .commit = seq });
            return;
        };
        var f: FileFact = .{ .op = .change, .file = key, .what = .{ .blocks = true }, .mode = n.mode, .size = n.size };
        for (exts[0..got.extents], 0..) |e, i| f.ranges[i] = .{ .start = e.pblk, .len = e.len };
        f.range_count = @intCast(got.extents);
        self.fact(seq, f);
    }

    /// Learns where a file's data and a directory's entries lie.
    fn learn(self: *Observer, seq: u32, ino: u32, n: *const ext4.Inode) void {
        // What the inode held before is no longer its own.
        var i: usize = 0;
        while (i < self.owner_count) {
            if (self.owners[i].ino == ino) {
                self.owners[i] = self.owners[self.owner_count - 1];
                self.owner_count -= 1;
            } else i += 1;
        }
        i = 0;
        while (i < self.dir_count) {
            if (self.dirs[i].ino == ino) {
                self.dirs[i] = self.dirs[self.dir_count - 1];
                self.dir_count -= 1;
            } else i += 1;
        }
        if (!n.inUse()) return;
        var exts: [64]ext4.Extent = undefined;
        var tree: [ext4.depth_max * 4]u64 = undefined;
        const got = ext4.extents(&self.geo, n, self.reader, &exts, &tree) catch {
            self.gap(.{ .reason = .structure, .commit = seq });
            return;
        };
        switch (n.kind()) {
            .dir => for (exts[0..got.extents]) |e| {
                for (0..e.len) |k| {
                    if (self.dir_count == self.dirs.len) {
                        self.gap(.{ .reason = .table_full, .commit = seq });
                        return;
                    }
                    self.dirs[self.dir_count] = .{ .block = e.pblk + k, .ino = ino };
                    self.dir_count += 1;
                }
            },
            .file, .link, .other => for (exts[0..got.extents]) |e| {
                if (self.owner_count == self.owners.len) {
                    self.gap(.{ .reason = .table_full, .commit = seq });
                    return;
                }
                self.owners[self.owner_count] = .{ .start = e.pblk, .len = e.len, .ino = ino, .gen = n.generation };
                self.owner_count += 1;
            },
        }
    }

    const Name = struct { ino: u32, name: []const u8 };

    fn entries(block: *const Block, out: []Name) ext4.Error!usize {
        var it: ext4.Dirents = .{ .block = block };
        var n: usize = 0;
        while (try it.next()) |e| {
            if (n == out.len) return error.Dirent;
            out[n] = .{ .ino = e.ino, .name = e.name };
            n += 1;
        }
        return n;
    }

    fn has(list: []const Name, x: Name) bool {
        for (list) |y| {
            if (y.ino == x.ino and std.mem.eql(u8, y.name, x.name)) return true;
        }
        return false;
    }

    fn dirBlock(self: *Observer, seq: u32, b: u64, dir: u32, old: *const Block, new: *const Block) void {
        var ob: [block_size / 8]Name = undefined;
        var nb: [block_size / 8]Name = undefined;
        const on = entries(old, &ob) catch return self.gap(.{ .reason = .structure, .block = b, .commit = seq });
        const nn = entries(new, &nb) catch return self.gap(.{ .reason = .structure, .block = b, .commit = seq });
        const olds = ob[0..on];
        const news = nb[0..nn];
        for (news) |e| {
            if (has(olds, e)) continue;
            const entry = self.entryOf(seq, b, dir, e.name) orelse continue;
            // The same inode named before under another name in this block: a rename.
            const moved = for (olds) |o| {
                if (o.ino == e.ino and !has(news, o)) break o;
            } else null;
            const n = self.inode(e.ino, null) catch {
                self.gap(.{ .reason = .structure, .block = b, .commit = seq });
                continue;
            };
            const key: types.FileKey = .{ .dev = self.dev, .ino = e.ino, .gen = n.generation };
            var f: FileFact = .{ .op = .link, .file = key, .mode = n.mode, .size = n.size, .entry = entry, .metadata = true };
            f.ranges[0] = .{ .start = b, .len = 1 };
            f.range_count = 1;
            if (moved) |m| {
                f.op = .rename;
                f.old = self.entryOf(seq, b, dir, m.name) orelse continue;
            } else if (self.takeCreated(e.ino)) {
                f.op = .create;
            }
            self.fact(seq, f);
        }
        for (olds) |o| {
            if (has(news, o)) continue;
            // A name moved within the block was said as a rename.
            const renamed = for (news) |e| {
                if (e.ino == o.ino and !has(olds, e)) break true;
            } else false;
            if (renamed) continue;
            const entry = self.entryOf(seq, b, dir, o.name) orelse continue;
            const n = self.inode(o.ino, null) catch {
                self.gap(.{ .reason = .structure, .block = b, .commit = seq });
                continue;
            };
            var f: FileFact = .{ .op = .unlink, .file = .{ .dev = self.dev, .ino = o.ino, .gen = n.generation }, .entry = entry, .metadata = true };
            f.ranges[0] = .{ .start = b, .len = 1 };
            f.range_count = 1;
            self.fact(seq, f);
        }
    }

    fn entryOf(self: *Observer, seq: u32, b: u64, dir: u32, name: []const u8) ?types.Entry {
        const n = types.Name.of(name) catch {
            self.gap(.{ .reason = .name_too_long, .block = b, .commit = seq });
            return null;
        };
        return .{ .parent = dir, .name = n };
    }

    fn takeCreated(self: *Observer, ino: u32) bool {
        for (self.created[0..self.created_count], 0..) |c, i| {
            if (c != ino) continue;
            self.created[i] = self.created[self.created_count - 1];
            self.created_count -= 1;
            return true;
        }
        return false;
    }
};

// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const image = @import("image.zig");

pub const Recorder = struct {
    events: std.ArrayList(Event) = .empty,
    gpa: std.mem.Allocator,

    fn emit(ctx: *anyopaque, e: Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.events.append(self.gpa, e) catch return;
    }

    pub fn sink(self: *Recorder) Sink {
        return .{ .ctx = self, .emit = emit };
    }

    pub fn gaps(self: *const Recorder) usize {
        var n: usize = 0;
        for (self.events.items) |e| switch (e) {
            .gap => n += 1,
            .fact => {},
        };
        return n;
    }

    pub fn find(self: *const Recorder, op: types.FileOp) ?FileFact {
        for (self.events.items) |e| switch (e) {
            .fact => |f| {
                const have: usize = @backingInt(f.fact.op);
                const want: usize = @backingInt(op);
                if (have == want) return f.fact;
            },
            .gap => {},
        };
        return null;
    }
};

pub const MemReader = struct {
    img: []const u8,
    fn read(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const self: *MemReader = @ptrCast(@alignCast(ctx));
        if (b >= self.img.len / block_size) return error.Unreadable;
        out.* = self.img[@intCast(b * block_size)..][0..block_size].*;
    }
    pub fn reader(self: *MemReader) ext4.Reader {
        return .{ .ctx = self, .read = read };
    }
};

test "a file made, written and renamed is said as facts of its transaction" {
    const gpa = testing.allocator;
    const disk = try gpa.alloc(u8, 64 * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    const boot = try gpa.dupe(u8, disk);
    defer gpa.free(boot);
    var mr: MemReader = .{ .img = boot };
    var rec: Recorder = .{ .gpa = gpa };
    defer rec.events.deinit(gpa);
    var obs = try Observer.init(gpa, mr.reader(), rec.sink(), 7, .{});
    defer obs.deinit();
    try testing.expectEqual(@as(usize, 0), rec.gaps());

    // The guest makes /notes.txt with one block of data at 30.
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    image.writeInode(logical, 11, 0x81A4, 10, 1, 30, 1, 5);
    image.setInodeUsed(logical, 11, true);
    image.setBlockUsed(logical, 30, true);
    try image.addEntry(logical, image.root_block, 11, "notes.txt", 1);
    image.writeInode(logical, image.root_ino, 0x41ED, block_size, 2, image.root_block, 1, 9);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{ image.inodeBlock(11), image.root_block, image.bbitmap_block, image.ibitmap_block }, &touched, gpa);
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
    const made = rec.find(.create).?;
    try testing.expectEqual(@as(u64, 11), made.file.?.ino);
    try testing.expectEqual(@as(u32, 5), made.file.?.gen);
    try testing.expectEqualStrings("notes.txt", made.entry.?.name.slice());
    try testing.expect(made.metadata);
    try testing.expect(rec.find(.unowned).?.metadata);
    try testing.expectEqual(@as(usize, 0), rec.gaps());

    // Its data lands in place: a write of the file, not metadata.
    var data: Block = @splat(0x61);
    obs.written(30, &data);
    const w = rec.find(.write).?;
    try testing.expectEqual(@as(u64, 11), w.file.?.ino);
    try testing.expect(!w.metadata);

    // The checkpoint writes the committed blocks in place: no gap.
    touched.clearRetainingCapacity();
    try j.checkpoint(logical, disk, &.{ image.inodeBlock(11), image.root_block }, &touched, gpa);
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
    try testing.expectEqual(@as(usize, 0), rec.gaps());

    // A metadata block written in place with bytes no commit holds is a gap.
    var forged = disk[image.root_block * block_size ..][0..block_size].*;
    forged[100] ^= 1;
    obs.written(image.root_block, &forged);
    try testing.expectEqual(@as(usize, 1), rec.gaps());

    // A rename in the next transaction.
    rec.events.clearRetainingCapacity();
    image.removeEntry(logical, image.root_block, "notes.txt");
    try image.addEntry(logical, image.root_block, 11, "plan.txt", 1);
    touched.clearRetainingCapacity();
    try j.commit(logical, disk, &.{image.root_block}, &touched, gpa);
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
    const r = rec.find(.rename).?;
    try testing.expectEqualStrings("plan.txt", r.entry.?.name.slice());
    try testing.expectEqualStrings("notes.txt", r.old.?.name.slice());

    // A journal block of the transaction already applied, written again: a gap.
    rec.events.clearRetainingCapacity();
    const pos = touched.items[touched.items.len - 1];
    obs.written(pos, disk[pos * block_size ..][0..block_size]);
    try testing.expectEqual(@as(usize, 1), rec.gaps());
}

test "a torn transaction is a gap, and the log is followed again" {
    const gpa = testing.allocator;
    const disk = try gpa.alloc(u8, 64 * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    const boot = try gpa.dupe(u8, disk);
    defer gpa.free(boot);
    var mr: MemReader = .{ .img = boot };
    var rec: Recorder = .{ .gpa = gpa };
    defer rec.events.deinit(gpa);
    var obs = try Observer.init(gpa, mr.reader(), rec.sink(), 7, .{});
    defer obs.deinit();
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    image.setBlockUsed(logical, 40, true);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa);
    // The data block is torn.
    disk[(image.journal_block + 2) * block_size + 9] ^= 0xFF;
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
    try testing.expectEqual(@as(usize, 1), rec.gaps());
    image.setBlockUsed(logical, 41, true);
    touched.clearRetainingCapacity();
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa);
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
    try testing.expectEqual(@as(usize, 2), rec.gaps());
    try testing.expect(rec.find(.unowned) != null);
}
