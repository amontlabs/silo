//! What the matcher reads and what it writes: the kernel's reports, the facts of the disk source
//! and of the boundary, the lines that say where the computer is, and the opinions. Reports and
//! facts come in; opinions go out, into a store of their own (`opinion-stored-apart`): no type
//! here lets an opinion be written into a fact or a report.

const std = @import("std");

/// A count of the kernel's reports (`matching-reports-to-facts-v2`). The matcher opens one at the
/// boot and one more at every restore and every fork, once the paused guest's ring is drained. It
/// lives outside the computer and never goes back; a report matches a fact only in its own count.
pub const Count = u32;
/// A report's number in its count. The kernel gives a number to every report, also to one a full
/// ring drops, so a lost report leaves an exact gap. The kernel's next number is guest state: a
/// restore takes it back, which is why a number alone names nothing across a restore.
pub const Number = u64;
/// A process's serial number, 64 bits, never reused within a boot (`processes-from-inside-linux-v2`).
/// 0 is no serial: the process came past the last one.
pub const Serial = u64;
/// An ext4 journal transaction, or a commit of the disk source. Guest state too.
pub const Tid = u32;
/// A run, as the helper numbered it when it put the run's launch value in.
pub const RunId = u32;

pub const limits = struct {
    pub const reports = 16384;
    pub const facts = 8192;
    pub const commits = 4096;
    pub const processes = 4096;
    pub const launches = 64;
    pub const touches = 64;
    pub const counts = 64;
    pub const gaps = 256;
    pub const moments = 128;
    pub const marks = 256;
    pub const name_steps = 4096;
    pub const known_names = 1024;
    pub const names_per_file = 4;
    pub const ranges_per_fact = 4;
    pub const text = 192;
    pub const name = 255;
    /// The longest walk up a process's creators.
    pub const walk = processes;
};

pub const Error = error{
    /// A table of the matcher is full: the caller stops feeding it and records a gap.
    TooMany,
    /// A report or a fact names a count the matcher never opened.
    UnknownCount,
    /// An opinion was already written for this fact or report (`OpinionsFinal`).
    AlreadyDecided,
    /// A text is longer than the matcher keeps.
    TooLong,
};

/// Bytes of a bounded length, held in place.
pub fn Bytes(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        buf: [capacity]u8 = @splat(0),
        len: u16 = 0,

        pub fn of(text: []const u8) Error!Self {
            if (text.len > capacity) return error.TooLong;
            var b: Self = .{};
            @memcpy(b.buf[0..text.len], text);
            b.len = @intCast(text.len);
            return b;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn eql(a: *const Self, b: *const Self) bool {
            return std.mem.eql(u8, a.slice(), b.slice());
        }
    };
}

pub const Name = Bytes(limits.name);
pub const Text = Bytes(limits.text);

/// A file in one count: device, inode and generation. Inode numbers come back after a restore,
/// so a key is compared only within a count.
pub const FileKey = struct {
    dev: u32,
    ino: u64,
    gen: u32,

    pub fn eql(a: FileKey, b: FileKey) bool {
        return a.dev == b.dev and a.ino == b.ino and a.gen == b.gen;
    }
};

/// A name of a file: its directory's inode and its entry name. Keys of names never hold a path,
/// so a directory renamed changes no name below it.
pub const Entry = struct {
    parent: u64,
    name: Name,

    pub fn eql(a: *const Entry, b: *const Entry) bool {
        return a.parent == b.parent and a.name.eql(&b.name);
    }
};

pub const Proto = enum { tcp, udp };

/// The addresses and ports of a flow. Addresses are IPv6, IPv4 mapped.
pub const Flow = struct {
    src: u128 = 0,
    sport: u16 = 0,
    dst: u128,
    dport: u16,
};

pub const NameOp = enum { create, tmpfile, link, unlink, rename, rename_over };

/// What a report says. A report is what a program inside said about itself: unverified, never a
/// fact (`never-shown-as-a-fact`).
pub const Body = union(enum) {
    /// A process made another. A thread is not a process.
    fork: struct { child: Serial, thread: bool = false },
    /// A process ran a program, with the arguments it chose (`exec -a` lies freely).
    exec: struct { argv: Text },
    exit: void,
    /// A name of a file made, removed or moved, in the transaction it joined.
    name: struct { op: NameOp, file: FileKey, tid: Tid, entry: Entry, old: ?Entry = null },
    /// An attribute changed: the mode or the size it left.
    setattr: struct { file: FileKey, tid: Tid, mode: ?u16 = null, size: ?u64 = null },
    /// Content written, through `write(2)` or a shared mapping, in the transaction its last
    /// change of time or size joined.
    write: struct { file: FileKey, tid: Tid, mapped: bool = false },
    /// A sync of a file that returned: the transaction that commits after it, and the number
    /// below which the writes it settles were reported.
    sync: struct { file: FileKey, next_tid: Tid, head: Number },
    /// A write to the raw block device, by byte offset and length on the disk.
    blkwrite: struct { offset: u64, len: u64 },
    /// A TCP socket's SYN, with its initial sequence number.
    tcp_syn: struct { flow: Flow, isn: u32 },
    /// A UDP socket's first send, with its source port.
    udp_send: struct { flow: Flow },
    /// The device's report of a packet leaving: its flow as the boundary sees it, and for UDP
    /// the source port the socket had before Docker's translation.
    egress: struct { proto: Proto, flow: Flow, isn: u32 = 0, original_sport: ?u16 = null },
    /// A `connect(2)`: no source port, so it joins nothing.
    connect: struct { proto: Proto, flow: Flow },
    /// One process attached to another with `ptrace`, or wrote its memory from outside
    /// (`process_vm_writev`, `/proc/PID/mem`). Every later report of the target can be the
    /// attacher's.
    touch: struct { target: Serial },
};

/// The ring a report travels in. The kernel keeps process lifecycle reports in a ring of their
/// own, so a flood of file or socket reports cannot break a run's chain of processes
/// (`sources-number-their-lines-v2`). The matcher reads both on one scale of numbers.
pub const Ring = enum {
    /// `fork`, `exec`, `exit`, `ptrace` and remote memory writes: who a process is.
    lifecycle,
    /// Files and sockets: what a process did.
    act,

    pub fn of(body: Body) Ring {
        return switch (body) {
            .fork, .exec, .exit, .touch => .lifecycle,
            .name, .setattr, .write, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .connect => .act,
        };
    }
};

pub const Report = struct {
    count: Count,
    n: Number,
    /// The process that made the report; 0 when it had no serial.
    pser: Serial,
    body: Body,
};

/// What changed in a `change` fact.
pub const What = packed struct(u8) {
    size: bool = false,
    blocks: bool = false,
    mode: bool = false,
    mtime: bool = false,
    _pad: u4 = 0,
};

/// A range of 4 KiB blocks of the partition.
pub const Blocks = struct { start: u64, len: u64 };

pub const block_size: u64 = 4096;

pub const FileOp = enum { create, change, write, unowned, link, unlink, rename };

/// A fact of the disk source, seen from outside the computer.
pub const FileFact = struct {
    op: FileOp,
    /// Absent for `unowned` blocks.
    file: ?FileKey = null,
    what: What = .{},
    mode: u16 = 0,
    size: u64 = 0,
    /// The name made (`create`, `link`, `rename`'s new one) or removed (`unlink`).
    entry: ?Entry = null,
    /// `rename`'s old name.
    old: ?Entry = null,
    ranges: [limits.ranges_per_fact]Blocks = @splat(.{ .start = 0, .len = 0 }),
    range_count: u8 = 0,
    /// Its blocks are the filesystem's own (inodes, directories, extent trees), not data: the
    /// disk source says so. A change of a file's blocks names the data blocks it allocated.
    metadata: bool = false,

    pub fn blocks(self: *const FileFact) []const Blocks {
        return self.ranges[0..self.range_count];
    }

    /// Whether it shows the file's content changed.
    pub fn isContent(self: *const FileFact) bool {
        return switch (self.op) {
            .create, .write => true,
            .change => self.what.size or self.what.blocks,
            .unowned, .link, .unlink, .rename => false,
        };
    }

    /// Whether it cuts the file to nothing: a change of size to 0 that lands no data.
    pub fn isTruncate(self: *const FileFact) bool {
        return switch (self.op) {
            .change => self.what.size and !self.what.blocks and self.size == 0,
            .create, .write, .unowned, .link, .unlink, .rename => false,
        };
    }

    /// Whether the blocks it names are the filesystem's own rather than a file's data.
    pub fn isMetadata(self: *const FileFact) bool {
        return self.metadata and self.range_count > 0;
    }

    /// Whether it lands the file's data: a write in place, or a change of its blocks.
    pub fn landsData(self: *const FileFact) bool {
        return switch (self.op) {
            .write => true,
            .change => self.what.blocks,
            .create, .unowned, .link, .unlink, .rename => false,
        };
    }
};

/// A fact of the boundary: a connection's first packet, after IP reassembly.
pub const Connection = struct {
    proto: Proto,
    flow: Flow,
    isn: u32 = 0,
    /// The boundary's own number for the line.
    boundary_n: u64,
};

pub const FactBody = union(enum) {
    file: struct { commit: Tid, fact: FileFact },
    connection: Connection,
};

/// A fact as the recorder wrote it, with the count the helper had open and the helper's mark:
/// the kernel's next number when the fact was seen. Every report of the act behind it is
/// numbered below the mark.
pub const Fact = struct {
    /// The fact's line in the record.
    line: u64,
    count: Count,
    mark: Number,
    body: FactBody,
};

/// A checkpoint's moment: where every source stood when the disk was captured. The guest runs on
/// past it; the line is written later, once the sources delivered what came before the moment.
pub const Moment = struct {
    count: Count,
    /// The kernel's next number at the moment. A fact's gap window starts here.
    kernel: Number,
    /// The kernel's next number when the line was written: later than `kernel` while the guest
    /// ran on. Never a window's start.
    kernel_at_line: Number,
    /// The last transaction the guest began before the moment. A fact of a later commit comes
    /// after the moment, though the disk source may deliver a fact of an earlier one after it.
    commit: Tid,
    /// The boundary's last number at the moment: the boundary sees a packet as it passes.
    boundary: u64,
};

/// Why a fact is not attributed to a run.
pub const Reason = enum {
    /// A kernel gap in the fact's window could have held its report.
    gap,
    /// No report accounts for it, and the kernel count had no gap in its window: the sign of a
    /// hidden act.
    no_report,
    /// Reports of more than one run account for it. A fact is never shared out.
    several_runs,
    /// The process behind its report belongs to no run.
    no_run,
    /// The process's serial was given twice: from the second fork on, it names no one process.
    serial_reused,
    /// The process had no serial.
    no_serial,
};

/// An opinion of a fact. Until the ring is drained past the fact's mark it has none: it is not
/// matched yet, and nothing is stored. Then exactly one is written, once.
pub const FactOpinion = union(enum) {
    /// Reports of one run, and of no other, account for it. Unverified: matched is not seen.
    matched: RunId,
    unattributed: Reason,
    /// The process behind its report was touched by another (`ptrace`, a remote memory write):
    /// the report may be the toucher's. Never attributed to the touched process's run.
    unverified_touched,

    pub fn eql(a: FactOpinion, b: FactOpinion) bool {
        return switch (a) {
            .matched => |r| switch (b) {
                .matched => |s| r == s,
                .unattributed, .unverified_touched => false,
            },
            .unattributed => |r| switch (b) {
                .unattributed => |s| r == s,
                .matched, .unverified_touched => false,
            },
            .unverified_touched => switch (b) {
                .unverified_touched => true,
                .matched, .unattributed => false,
            },
        };
    }
};

/// Why a report gets no opinion.
pub const Silence = enum {
    /// Not a filesystem the disk source reads (tmpfs, another device).
    not_read_from_outside,
    /// Its transaction did not commit before the computer stopped.
    not_committed,
    /// A kernel gap may have cut the reports of its transaction.
    kernel_gap,
    /// Created and removed, or never named, within one transaction.
    cancelled_out,
    /// No sync, and the disk showed no content change before its count closed.
    count_closed,
    /// No fact the comparer could hold it against.
    nothing_to_compare,
    /// The disk source could not read a transaction up to its own: what the disk shows of it is
    /// not known.
    disk_gap,
};

/// An opinion of a report.
pub const ReportOpinion = union(enum) {
    matched: void,
    mismatch: void,
    none: Silence,
};
