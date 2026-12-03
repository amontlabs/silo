//! The kernel's reports and the disk source's facts, fed to the matcher (`reports-matched-to-facts`,
//! `matching-reports-to-facts-v2`, `file-changes-from-outside-v2`).
//!
//! Reports come from the report rings (`helper_daemon.ring_drain`), one `Record` at a time, each
//! decoded field by field as Silo's kernel writes it (`vm/kernel/patches/0001` to `0007`):
//!
//!   kind          report pser    what the matcher is told
//!   fork          tid (creator)  child = pser, thread = SILO_F_THREAD
//!   exec          pser           argv = the record's text, cut after its last whole argument
//!   exit          pser           a process's exit; a thread's (SILO_F_THREAD) is no exit of it
//!   create, link, unlink, rename_over
//!                 pser           name: file (dev, ino, gen), tid, entry (aux = directory, text)
//!   rename        pser           name: entry (aux, new name), old (old directory, old name), from
//!                                the text `new\0old\0` and the old directory's 8 bytes, little
//!                                endian
//!   tmpfile       pser           name: no entry
//!   setattr       pser           mode = aux & 0xffff, size = aux >> 16 (none when at the
//!                                kernel's limit, 2^48 - 1)
//!   write, mmap_write, mmap_shared
//!                 pser           write: file, tid, mapped for the two mappings
//!   sync          pser           sync: file, next_tid = aux32, head = the number below which the
//!                                file ring's records came, at the head word in aux
//!   blkwrite      pser           blkwrite: offset = ino, len = aux, whatever aux32's way
//!   tcp_syn       pser           flow: v4 ino = saddr | daddr << 32, v6 ino and aux = daddr;
//!                                gen = sport | dport << 16; isn = tid
//!   udp_send      pser           flow as tcp_syn's, IPv4 only
//!   egress        pser (0)       proto = aux32 (6, 17), flow as tcp_syn's, isn = tid, UDP's
//!                                original sport = aux >> 32 when SILO_F_UDP
//!   connect       pser           proto by dev (SOCK_STREAM, SOCK_DGRAM); aux32 = family << 16 |
//!                                port; v4 ino = daddr, v6 ino and aux = daddr
//!   ptrace, memwrite
//!                 pser           touch: target = tid, the tracee's or the target's serial
//!   cgroup, rawsock              nothing: no body of the matcher holds them, counted
//!
//! Addresses keep their network order in memory, so the bytes of `ino` and `aux` read little
//! endian are the address in order; ports are in host order. An address is given to the matcher
//! as IPv6, IPv4 mapped (`::ffff:a.b.c.d`).
//!
//! The matcher reads both rings on one scale of numbers. The kernel numbers each ring's slots on
//! its own, pieces among them, so the bridge gives the numbers: one to each record it is handed,
//! in the order the rings are drained, and one to each record the kernel said it dropped or the
//! reader passed over just before it, each told to the matcher as lost in the record's ring
//! before the matcher hears the ring is drained past it. A slot passed over may have been a
//! piece: it is counted lost as a record, which can only widen a gap. A record the matcher
//! cannot hold (a table full, a text longer than it keeps, a name with no text) is lost the
//! same way at its own number, never dropped unsaid. A loss the matcher cannot hold either stops
//! `drained` before it: no fact after it is ever decided in that count.
//!
//! A record reserved before the last restore or fork (`stale`) is not fed to the new count; the
//! drops it carries are counted lost in it, since nothing says which count they belonged to.
//!
//! The disk source's facts come from the journal's observer, a transaction at a time. They are
//! held until `flushFacts`, which the helper calls after it drained the rings: the mark a commit
//! carries is the bridge's next number then, at or past every report of the acts behind it. A
//! data block written in place (the observer's commit 0) joins the next commit the observer
//! delivers, the first by which the disk holds it. The matcher has no input for a gap of the
//! disk source: the bridge counts one as a report lost in the file ring at the next number, so
//! every fact whose window reaches it is unattributed (`gap`) rather than matched on what the
//! observer could not read.

const std = @import("std");
const daemon = @import("helper_daemon");
const matcher = @import("matcher");
const storage = @import("storage");

const ring_drain = daemon.ring_drain;
const observer = storage.observer;
const types = matcher.types;
const Number = types.Number;
const Count = types.Count;
const Tid = types.Tid;
const FileFact = types.FileFact;

/// What the bridge did with what it was handed, for the helper's own counters.
pub const Stats = struct {
    /// Records handed, stale or not.
    records: u64 = 0,
    /// Reports the matcher took.
    reports: u64 = 0,
    /// Records reserved before the last restore or fork, not fed.
    stale_skipped: u64 = 0,
    /// Records the kernel dropped, as the records after them said, counted lost.
    dropped: u64 = 0,
    /// Records whose drop count reached the kernel's limit: at least one more was counted lost.
    dropped_more: u64 = 0,
    /// Slots the reader passed over, counted lost.
    passed_over: u64 = 0,
    /// Numbers counted lost for drops a stale record carried.
    stale_lost: u64 = 0,
    /// A thread's exit, which is no process's.
    thread_exits: u64 = 0,
    /// Cgroup moves: runs are found by the chain of creators, not by cgroups.
    cgroup: u64 = 0,
    /// Raw and packet sockets made: no body of the matcher holds them, so a packet such a socket
    /// sends has no report and its fact is unattributed (`no_report`).
    rawsock: u64 = 0,
    /// A `connect` of a socket neither TCP nor UDP: nothing it says joins a fact.
    connect_other: u64 = 0,
    /// A record of a kind no report has, or with fields no kernel writes: counted lost.
    malformed: u64 = 0,
    /// A name report whose name did not come whole, is longer than the matcher keeps, or is
    /// missing: counted lost.
    names_lost: u64 = 0,
    /// An exec whose arguments were cut to the last whole one the matcher keeps.
    argv_cut: u64 = 0,
    /// A raw block change of a way the kernel does not name (aux32 past 4): still a change.
    blk_unknown_way: u64 = 0,
    /// The matcher refused a report: counted lost.
    too_many: u64 = 0,
    unknown_count: u64 = 0,
    too_long: u64 = 0,
    matcher_other: u64 = 0,
    /// A loss the matcher could not hold: `drained` stops before it.
    losses_unheld: u64 = 0,

    /// Facts of the disk source handed, and those read from a journal with no checksums.
    disk_facts: u64 = 0,
    disk_unchecked: u64 = 0,
    /// Commits fed to the matcher.
    disk_commits: u64 = 0,
    /// Gaps of the disk source, each counted lost at a number.
    disk_gaps: u64 = 0,
    /// Facts the bridge could not hold until `flushFacts`, or the matcher refused: each a gap.
    disk_dropped: u64 = 0,
    /// Facts of data written in place that no commit followed before a restore or a fork.
    disk_orphans: u64 = 0,
};

/// File-ring records whose numbers are kept, to read a sync's head.
pub const seqs_kept = 512;
/// Facts held until `flushFacts`, and the commits among them.
pub const facts_held = 1024;
pub const commits_held = 64;
/// Facts of data written in place, held until a commit follows.
pub const in_place_held = 256;

/// The number of each recent record of the file ring, by its 32-bit sequence number.
const Seqs = struct {
    seq: [seqs_kept]u32 = undefined,
    first: [seqs_kept]Number = undefined,
    start: usize = 0,
    len: usize = 0,
    /// A record was let go to make room.
    evicted: bool = false,

    fn put(s: *Seqs, seq: u32, n: Number) void {
        if (s.len == seqs_kept) {
            s.start = (s.start + 1) % seqs_kept;
            s.len -= 1;
            s.evicted = true;
        }
        const at = (s.start + s.len) % seqs_kept;
        s.seq[at] = seq;
        s.first[at] = n;
        s.len += 1;
    }

    /// The first number of the first record at or past `head`, the gaps before it included;
    /// null when it may have been let go, or no record is.
    fn below(s: *const Seqs, head: u32) ?Number {
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const at = (s.start + i) % seqs_kept;
            // Sequence numbers wrap: `seq` is at or past `head` when it is less than half the
            // space after it.
            if (s.seq[at] -% head < 0x8000_0000) {
                if (i == 0 and s.evicted) return null;
                return s.first[at];
            }
        }
        return null;
    }
};

const Batch = struct { tid: Tid, from: usize, len: usize };

/// What one record says, for the matcher.
const Decoded = union(enum) {
    report: struct { pser: types.Serial, body: types.Body },
    /// Nothing for the matcher; its number is drained.
    none,
    /// It could have said something the matcher cannot be told: its number is lost.
    lost,
};

pub const Bridge = struct {
    m: *matcher.Matcher,
    count: Count,
    /// The number the next record gets.
    next: Number,
    /// The number the count opened at: a sync whose head is not known reads from it.
    start: Number,
    /// The first number of a loss the matcher could not hold: `drained` never reaches past it.
    held: ?Number = null,
    stats: Stats = .{},
    seqs: Seqs = .{},
    facts: [facts_held]FileFact = undefined,
    fact_len: usize = 0,
    batches: [commits_held]Batch = undefined,
    batch_len: usize = 0,
    in_place: [in_place_held]FileFact = undefined,
    in_place_len: usize = 0,
    /// The record line of the next fact: facts take lines in the order `flushFacts` feeds them.
    next_line: u64,

    /// A bridge over `m`, at the count `m` has open, with the record's next fact at `first_line`.
    pub fn init(m: *matcher.Matcher, first_line: u64) types.Error!Bridge {
        const c = m.count();
        const start = (try m.counts.infoConst(c)).start;
        return .{ .m = m, .count = c, .next = start, .start = start, .next_line = first_line };
    }

    /// The number the next record gets: the kernel's next number, as a checkpoint's moment and
    /// a fact's mark say it, once the rings are drained.
    pub fn kernelNext(self: *const Bridge) Number {
        return self.next;
    }

    pub fn sink(self: *Bridge) ring_drain.Sink {
        return .{ .ctx = self, .record = recordOf };
    }

    fn recordOf(ctx: *anyopaque, r: *const ring_drain.Record) void {
        const self: *Bridge = @ptrCast(@alignCast(ctx));
        self.onRecord(r);
    }

    // --- Reports.

    pub fn onRecord(self: *Bridge, r: *const ring_drain.Record) void {
        self.stats.records += 1;
        const ring = matcherRing(r.ring);
        const lost = lossBefore(r);
        if (r.stale) {
            self.stats.stale_skipped += 1;
            if (lost > 0) {
                self.stats.stale_lost += lost;
                self.lose(ring, lost);
            }
            self.settle();
            return;
        }
        self.stats.dropped += r.gap_before;
        if (r.gap_more) self.stats.dropped_more += 1;
        self.stats.passed_over += r.passed_over_before;
        const first = self.next;
        if (lost > 0) self.lose(ring, lost);
        const n = self.next;
        self.next += 1;
        switch (r.ring) {
            .file => self.seqs.put(@truncate(r.seq), first),
            .proc => {},
        }
        switch (self.decode(r)) {
            .report => |rep| self.feed(ring, n, rep.pser, rep.body),
            .none => {},
            .lost => self.loseAt(ring, n, 1),
        }
        self.settle();
    }

    /// Numbers lost just before a record: what the kernel dropped, at least one more when its
    /// count reached the limit, and the slots the reader passed over.
    fn lossBefore(r: *const ring_drain.Record) u64 {
        return @as(u64, r.gap_before) + @intFromBool(r.gap_more) + r.passed_over_before;
    }

    fn matcherRing(ring: ring_drain.Ring) types.Ring {
        return switch (ring) {
            .proc => .lifecycle,
            .file => .act,
        };
    }

    /// `len` numbers from the next one on are lost in `ring`.
    fn lose(self: *Bridge, ring: types.Ring, len: u64) void {
        const from = self.next;
        self.next += len;
        self.loseAt(ring, from, len);
    }

    fn loseAt(self: *Bridge, ring: types.Ring, from: Number, len: u64) void {
        self.m.lost(self.count, ring, from, len) catch |err| switch (err) {
            error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => {
                self.stats.losses_unheld += 1;
                if (self.held) |h| {
                    if (from < h) self.held = from;
                } else self.held = from;
            },
        };
    }

    /// Tells the matcher every number below the next is drained or lost, up to a loss it could
    /// not hold.
    fn settle(self: *Bridge) void {
        const through = if (self.held) |h| @min(h, self.next) else self.next;
        self.m.drained(self.count, through) catch |err| switch (err) {
            error.UnknownCount, error.TooMany, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
        };
    }

    fn feed(self: *Bridge, ring: types.Ring, n: Number, pser: types.Serial, body: types.Body) void {
        self.m.report(.{ .count = self.count, .n = n, .pser = pser, .body = body }) catch |err| {
            switch (err) {
                error.TooMany => self.stats.too_many += 1,
                error.UnknownCount => self.stats.unknown_count += 1,
                error.TooLong => self.stats.too_long += 1,
                error.AlreadyDecided, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
            }
            self.loseAt(ring, n, 1);
            return;
        };
        self.stats.reports += 1;
    }

    fn decode(self: *Bridge, r: *const ring_drain.Record) Decoded {
        const pser: types.Serial = r.pser;
        const v6 = r.flags & ring_drain.f_v6 != 0;
        switch (r.kind) {
            .fork => return .{ .report = .{
                .pser = r.tid,
                .body = .{ .fork = .{ .child = r.pser, .thread = r.flags & ring_drain.f_thread != 0 } },
            } },
            .exec => {
                const argv = self.argvOf(r);
                return .{ .report = .{ .pser = pser, .body = .{ .exec = .{ .argv = argv } } } };
            },
            .exit => {
                if (r.flags & ring_drain.f_thread != 0) {
                    self.stats.thread_exits += 1;
                    return .none;
                }
                return .{ .report = .{ .pser = pser, .body = .exit } };
            },
            .create => return self.named(r, .create),
            .link => return self.named(r, .link),
            .unlink => return self.named(r, .unlink),
            .rename_over => return self.named(r, .rename_over),
            .rename => return self.renamed(r),
            .tmpfile => return .{ .report = .{ .pser = pser, .body = .{ .name = .{
                .op = .tmpfile,
                .file = fileOf(r),
                .tid = r.tid,
                .entry = .{ .parent = r.aux, .name = .{} },
            } } } },
            .setattr => {
                const size = r.aux >> 16;
                return .{ .report = .{ .pser = pser, .body = .{ .setattr = .{
                    .file = fileOf(r),
                    .tid = r.tid,
                    .mode = @intCast(r.aux & 0xffff),
                    .size = if (size == size_limit) null else size,
                } } } };
            },
            .write => return .{ .report = .{ .pser = pser, .body = .{ .write = .{ .file = fileOf(r), .tid = r.tid } } } },
            .mmap_write, .mmap_shared => return .{ .report = .{ .pser = pser, .body = .{ .write = .{ .file = fileOf(r), .tid = r.tid, .mapped = true } } } },
            .sync => return .{ .report = .{ .pser = pser, .body = .{ .sync = .{
                .file = fileOf(r),
                .next_tid = r.aux32,
                .head = self.seqs.below(@truncate(r.aux)) orelse self.start,
            } } } },
            .blkwrite => {
                if (r.aux32 > blk_ways) self.stats.blk_unknown_way += 1;
                return .{ .report = .{ .pser = pser, .body = .{ .blkwrite = .{ .offset = r.ino, .len = r.aux } } } };
            },
            .tcp_syn => return .{ .report = .{ .pser = pser, .body = .{ .tcp_syn = .{ .flow = flowOf(r, v6), .isn = r.tid } } } },
            .udp_send => {
                if (v6) return self.malformed();
                return .{ .report = .{ .pser = pser, .body = .{ .udp_send = .{ .flow = flowOf(r, false) } } } };
            },
            .egress => {
                const proto: types.Proto = switch (r.aux32) {
                    ip_tcp => .tcp,
                    ip_udp => .udp,
                    else => return self.malformed(),
                };
                const original: ?u16 = if (r.flags & ring_drain.f_udp != 0) @intCast((r.aux >> 32) & 0xffff) else null;
                return .{ .report = .{ .pser = pser, .body = .{ .egress = .{
                    .proto = proto,
                    .flow = flowOf(r, v6),
                    .isn = r.tid,
                    .original_sport = original,
                } } } };
            },
            .connect => {
                const proto: types.Proto = switch (r.dev) {
                    sock_stream => .tcp,
                    sock_dgram => .udp,
                    else => {
                        self.stats.connect_other += 1;
                        return .none;
                    },
                };
                const family = r.aux32 >> 16;
                const want: u32 = if (v6) af_inet6 else af_inet;
                if (family != want) return self.malformed();
                const dst = if (v6) v6Of(r.ino, r.aux) else v4Of(@truncate(r.ino));
                return .{ .report = .{ .pser = pser, .body = .{ .connect = .{
                    .proto = proto,
                    .flow = .{ .dst = dst, .dport = @intCast(r.aux32 & 0xffff) },
                } } } };
            },
            .ptrace, .memwrite => return .{ .report = .{ .pser = pser, .body = .{ .touch = .{ .target = r.tid } } } },
            .cgroup => {
                self.stats.cgroup += 1;
                return .none;
            },
            .rawsock => {
                self.stats.rawsock += 1;
                return .none;
            },
            .piece => return self.malformed(),
            _ => return self.malformed(),
        }
    }

    fn malformed(self: *Bridge) Decoded {
        self.stats.malformed += 1;
        return .lost;
    }

    /// The arguments of an exec, up to the last whole one the matcher keeps: an argument cut by
    /// the kernel's limit, a missing piece or the matcher's is never given as a whole one.
    fn argvOf(self: *Bridge, r: *const ring_drain.Record) types.Text {
        const text = if (r.flags & ring_drain.f_fault != 0) "" else r.text;
        const window = text[0..@min(text.len, types.limits.text)];
        const end = if (std.mem.findScalarLast(u8, window, 0)) |last| last + 1 else 0;
        if (end < text.len) self.stats.argv_cut += 1;
        var argv: types.Text = .{};
        @memcpy(argv.buf[0..end], window[0..end]);
        argv.len = @intCast(end);
        return argv;
    }

    fn named(self: *Bridge, r: *const ring_drain.Record, op: types.NameOp) Decoded {
        const name = nameOf(r.text, r.text_whole) orelse {
            self.stats.names_lost += 1;
            return .lost;
        };
        return .{ .report = .{ .pser = r.pser, .body = .{ .name = .{
            .op = op,
            .file = fileOf(r),
            .tid = r.tid,
            .entry = .{ .parent = r.aux, .name = name },
        } } } };
    }

    fn renamed(self: *Bridge, r: *const ring_drain.Record) Decoded {
        const parts = renameOf(r.text, r.text_whole) orelse {
            self.stats.names_lost += 1;
            return .lost;
        };
        return .{ .report = .{ .pser = r.pser, .body = .{ .name = .{
            .op = .rename,
            .file = fileOf(r),
            .tid = r.tid,
            .entry = .{ .parent = r.aux, .name = parts.new },
            .old = .{ .parent = parts.old_dir, .name = parts.old },
        } } } };
    }

    // --- Facts of the disk.

    pub fn onDiskEvent(self: *Bridge, ev: observer.Event) void {
        switch (ev) {
            .fact => |f| {
                self.stats.disk_facts += 1;
                if (f.checksum_unchecked) self.stats.disk_unchecked += 1;
                if (f.commit == 0) {
                    if (self.in_place_len == in_place_held) return self.diskGap(1);
                    self.in_place[self.in_place_len] = f.fact;
                    self.in_place_len += 1;
                    return;
                }
                self.hold(f.commit, f.fact);
            },
            .gap => self.diskGap(0),
        }
    }

    /// A fact the observer could not give, or one the bridge could not keep: a gap at the next
    /// number, which every fact flushed from now on has in its window.
    fn diskGap(self: *Bridge, dropped: u64) void {
        self.stats.disk_gaps += 1;
        self.stats.disk_dropped += dropped;
        self.lose(.act, 1);
        self.settle();
    }

    fn hold(self: *Bridge, tid: Tid, fact: FileFact) void {
        const open_new = if (self.batch_len == 0) true else self.batches[self.batch_len - 1].tid != tid;
        if (open_new) {
            if (self.batch_len == commits_held or self.fact_len + self.in_place_len + 1 > facts_held) {
                const dropped = 1 + self.in_place_len;
                self.in_place_len = 0;
                return self.diskGap(dropped);
            }
            self.batches[self.batch_len] = .{ .tid = tid, .from = self.fact_len, .len = 0 };
            self.batch_len += 1;
            // Data written in place before this commit is on the disk by it.
            const b = &self.batches[self.batch_len - 1];
            @memcpy(self.facts[self.fact_len..][0..self.in_place_len], self.in_place[0..self.in_place_len]);
            self.fact_len += self.in_place_len;
            b.len += self.in_place_len;
            self.in_place_len = 0;
        }
        if (self.fact_len == facts_held) return self.diskGap(1);
        self.facts[self.fact_len] = fact;
        self.fact_len += 1;
        self.batches[self.batch_len - 1].len += 1;
    }

    /// Feeds the commits held, each with the bridge's next number as its mark. The helper calls
    /// it once it drained the rings after the facts were seen.
    pub fn flushFacts(self: *Bridge) void {
        var newest: ?Tid = null;
        for (self.batches[0..self.batch_len]) |b| {
            const facts = self.facts[b.from..][0..b.len];
            if (self.m.commit(self.count, b.tid, self.next, self.next_line, facts)) |_| {
                self.next_line += facts.len;
                self.stats.disk_commits += 1;
                newest = if (newest) |t| @max(t, b.tid) else b.tid;
            } else |err| switch (err) {
                error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => self.diskGap(facts.len),
            }
        }
        self.batch_len = 0;
        self.fact_len = 0;
        if (newest) |t| self.m.delivered(self.count, t) catch |err| switch (err) {
            error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
        };
    }

    // --- The rings.

    /// Drains both rings, at most `budget` slots of each, and settles.
    pub fn drainRings(self: *Bridge, reader: *ring_drain.Reader, region: ring_drain.Region, budget: usize) [2]ring_drain.Stop {
        const a = reader.drain(region, .proc, budget, self.sink());
        const b = reader.drain(region, .file, budget, self.sink());
        self.settle();
        return .{ a, b };
    }

    /// A restore to the checkpoint whose moment is `to`, or a fork from it, while the computer is
    /// paused: drains what the paused guest left in both rings, feeds the facts held, opens the
    /// new count once the disk source delivered every commit up to `disk_head`, and changes the
    /// rings' generation so that a record reserved before is stale. The new count's numbers go on
    /// from the moment's. Nothing changes when the matcher refuses: the computer stays paused.
    pub fn onRestoreOrFork(self: *Bridge, reader: *ring_drain.Reader, region: ring_drain.Region, to: types.Moment, disk_head: Tid) matcher.Error!Count {
        var rounds: usize = 0;
        const budget: usize = @intCast(@max(reader.layout.nslots[0], reader.layout.nslots[1]));
        while (true) : (rounds += 1) {
            const stops = self.drainRings(reader, region, budget);
            if (isEmpty(stops[0]) and isEmpty(stops[1])) break;
            // A record whose pieces never come is passed over after `stall_drains_max` drains.
            if (rounds > ring_drain.stall_drains_max + 1) return error.RingNotDrained;
        }
        self.flushFacts();
        const c = try self.m.restore(to, self.next, disk_head);
        _ = reader.bumpGeneration(region);
        self.count = c;
        self.next = to.kernel;
        self.start = to.kernel;
        self.held = null;
        self.seqs = .{};
        self.stats.disk_orphans += self.in_place_len;
        self.in_place_len = 0;
        return c;
    }
};

fn isEmpty(stop: ring_drain.Stop) bool {
    return switch (stop) {
        .empty => true,
        .pieces_pending, .budget => false,
    };
}

/// setattr's size is cut at 2^48 - 1: that value says only "this or more".
const size_limit: u64 = (1 << 48) - 1;
/// blkwrite's ways (`enum silo_blk_op`): write, discard, secure erase, zero-out, punch.
const blk_ways = 4;
const ip_tcp = 6;
const ip_udp = 17;
const af_inet = 2;
const af_inet6 = 10;
const sock_stream = 1;
const sock_dgram = 2;

fn fileOf(r: *const ring_drain.Record) types.FileKey {
    return .{ .dev = r.dev, .ino = r.ino, .gen = r.gen };
}

/// An IPv4 address the kernel copied in network order into a 32-bit field, IPv4 mapped.
pub fn v4Of(raw: u32) u128 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, raw, .little);
    return 0xffff_0000_0000 | @as(u128, std.mem.readInt(u32, &bytes, .big));
}

/// An IPv6 address whose bytes 0 to 7 the kernel copied into `lo` and 8 to 15 into `hi`.
pub fn v6Of(lo: u64, hi: u64) u128 {
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], lo, .little);
    std.mem.writeInt(u64, bytes[8..16], hi, .little);
    return std.mem.readInt(u128, &bytes, .big);
}

/// The flow of a `tcp_syn`, `udp_send` or `egress`: ports in `gen`, addresses in `ino` (and
/// `aux` for IPv6, where only the destination is said).
fn flowOf(r: *const ring_drain.Record, v6: bool) types.Flow {
    const sport: u16 = @intCast(r.gen & 0xffff);
    const dport: u16 = @intCast(r.gen >> 16);
    if (v6) return .{ .dst = v6Of(r.ino, r.aux), .sport = sport, .dport = dport };
    return .{
        .src = v4Of(@truncate(r.ino)),
        .sport = sport,
        .dst = v4Of(@truncate(r.ino >> 32)),
        .dport = dport,
    };
}

/// An entry's name, when it came whole, is not empty and the matcher keeps it.
fn nameOf(text: []const u8, whole: bool) ?types.Name {
    if (!whole or text.len == 0) return null;
    return types.Name.of(text) catch |err| switch (err) {
        error.TooLong, error.TooMany, error.UnknownCount, error.AlreadyDecided => null,
    };
}

pub const Rename = struct { new: types.Name, old: types.Name, old_dir: u64 };

/// A rename's text as patch 0001 writes it: the new name, a NUL, the old name, a NUL, and the
/// old directory's inode number in 8 bytes, little endian.
pub fn renameOf(text: []const u8, whole: bool) ?Rename {
    if (!whole or text.len < 4 + 8) return null;
    const names = text[0 .. text.len - 8];
    const old_dir = std.mem.readInt(u64, text[text.len - 8 ..][0..8], .little);
    if (names[names.len - 1] != 0) return null;
    const both = names[0 .. names.len - 1];
    const nul = std.mem.findScalar(u8, both, 0) orelse return null;
    const old = both[nul + 1 ..];
    if (std.mem.findScalar(u8, old, 0) != null) return null;
    return .{
        .new = nameOf(both[0..nul], true) orelse return null,
        .old = nameOf(old, true) orelse return null,
        .old_dir = old_dir,
    };
}
