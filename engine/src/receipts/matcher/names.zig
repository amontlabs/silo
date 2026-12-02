//! The names of each file on the disk, commit by commit, as the disk source shows them. A name
//! is a directory's inode and an entry name, so a directory renamed changes no name below it.
//! The disk goes back with a restore: a count opened by one starts from its parent's names at the
//! commit of the checkpoint's moment.

const std = @import("std");
const types = @import("types.zig");
const counts_mod = @import("counts.zig");

const Count = types.Count;
const Tid = types.Tid;
const FileKey = types.FileKey;
const Entry = types.Entry;
const limits = types.limits;
const Error = types.Error;
const Counts = counts_mod.Counts;

pub const NameSet = struct {
    items: [limits.names_per_file]Entry = undefined,
    len: u8 = 0,

    pub fn slice(self: *const NameSet) []const Entry {
        return self.items[0..self.len];
    }

    pub fn has(self: *const NameSet, e: *const Entry) bool {
        for (self.slice()) |*x| {
            if (x.eql(e)) return true;
        }
        return false;
    }

    pub fn add(self: *NameSet, e: Entry) Error!void {
        if (self.has(&e)) return;
        if (self.len == limits.names_per_file) return error.TooMany;
        self.items[self.len] = e;
        self.len += 1;
    }

    pub fn remove(self: *NameSet, e: *const Entry) void {
        var i: u8 = 0;
        while (i < self.len) {
            if (self.items[i].eql(e)) {
                self.items[i] = self.items[self.len - 1];
                self.len -= 1;
            } else i += 1;
        }
    }

    pub fn eql(a: *const NameSet, b: *const NameSet) bool {
        if (a.len != b.len) return false;
        for (a.slice()) |*x| {
            if (!b.has(x)) return false;
        }
        return true;
    }
};

const Step = struct { count: Count, file: FileKey, commit: Tid, after: NameSet };
const Known = struct { file: FileKey, entry: Entry };

pub const Names = struct {
    known: [limits.known_names]Known = undefined,
    known_len: u32 = 0,
    steps: [limits.name_steps]Step = undefined,
    step_len: u32 = 0,

    /// A name the disk showed before the first count's first commit.
    pub fn knownAtStart(self: *Names, file: FileKey, entry: Entry) Error!void {
        if (self.known_len == limits.known_names) return error.TooMany;
        self.known[self.known_len] = .{ .file = file, .entry = entry };
        self.known_len += 1;
    }

    /// The file's names once commit `commit` of count `count` was applied.
    pub fn at(self: *const Names, counts: *const Counts, count: Count, file: FileKey, commit: Tid) Error!NameSet {
        var c = count;
        var limit = commit;
        var hops: u32 = 0;
        while (hops <= counts.len) : (hops += 1) {
            var best: ?*const Step = null;
            for (self.steps[0..self.step_len]) |*s| {
                if (s.count != c or !s.file.eql(file) or s.commit > limit) continue;
                if (best == null or s.commit >= best.?.commit) best = s;
            }
            if (best) |s| return s.after;
            const info = try counts.infoConst(c);
            const p = info.parent orelse break;
            c = p.count;
            limit = p.commit;
        }
        var set: NameSet = .{};
        for (self.known[0..self.known_len]) |k| {
            if (k.file.eql(file)) try set.add(k.entry);
        }
        return set;
    }

    /// Applies one commit's facts: what it removes first, then what it gives.
    pub fn apply(self: *Names, counts: *const Counts, count: Count, commit: Tid, facts: []const types.FileFact) Error!void {
        for (facts, 0..) |*f, i| {
            const file = f.file orelse continue;
            switch (f.op) {
                .create, .link, .unlink, .rename => {},
                .change, .write, .unowned => continue,
            }
            // Once per file and commit.
            const seen = for (facts[0..i]) |*g| {
                const gf = g.file orelse continue;
                switch (g.op) {
                    .create, .link, .unlink, .rename => {},
                    .change, .write, .unowned => continue,
                }
                if (gf.eql(file)) break true;
            } else false;
            if (seen) continue;
            var names = try self.at(counts, count, file, commit -| 1);
            for (facts) |*g| {
                const gf = g.file orelse continue;
                if (!gf.eql(file)) continue;
                switch (g.op) {
                    .unlink => if (g.entry) |*e| names.remove(e),
                    .rename => if (g.old) |*e| names.remove(e),
                    .create, .link, .change, .write, .unowned => {},
                }
            }
            for (facts) |*g| {
                const gf = g.file orelse continue;
                if (!gf.eql(file)) continue;
                switch (g.op) {
                    .create, .link, .rename => if (g.entry) |e| try names.add(e),
                    .unlink, .change, .write, .unowned => {},
                }
            }
            if (self.step_len == limits.name_steps) return error.TooMany;
            self.steps[self.step_len] = .{ .count = count, .file = file, .commit = commit, .after = names };
            self.step_len += 1;
        }
    }
};

const testing = std.testing;

test "names follow commits, and a restored count starts from its parent's" {
    var counts: Counts = .{};
    const boot = try counts.open(null, 0, 0);
    var n: Names = .{};
    const k: FileKey = .{ .dev = 1, .ino = 10, .gen = 1 };
    const a: Entry = .{ .parent = 2, .name = try .of("a") };
    const b: Entry = .{ .parent = 2, .name = try .of("b") };
    try n.knownAtStart(k, a);
    try n.apply(&counts, boot, 5, &.{.{ .op = .rename, .file = k, .entry = b, .old = a }});
    try testing.expect((try n.at(&counts, boot, k, 4)).has(&a));
    try testing.expect((try n.at(&counts, boot, k, 5)).has(&b));
    try testing.expect(!(try n.at(&counts, boot, k, 5)).has(&a));
    const restored = try counts.open(boot, 3, 4);
    try testing.expect((try n.at(&counts, restored, k, 9)).has(&a));
}
