//! libkrun's write hook over the delta store and the journal's observer
//! (`checkpoint-per-system-v2`, `file-changes-from-outside-v2`).
//!
//! Before each change libkrun makes to the disk, `before` hands it to the store, which copies the
//! blocks the open checkpoint has not into its batch; when the change must wait for that batch,
//! the batch is flushed there and then, on libkrun's worker thread, so that no change touches
//! `disk.raw` before the bytes it replaces are on the drive. libkrun then lands the change
//! itself: the store is told to forget it, never to land it.
//!
//! A write's bytes are always asked for (`capture`): libkrun hands them to `written` once they
//! landed, which hands them to the observer and tells the hook the write is done. A moment is a
//! swap between two hook calls (`checkpoint-per-system-v2`): asked for while a change libkrun was
//! let through may still be landing, it waits for the hook's next call, when the disk's worker,
//! which makes one change at a time, is done with it. libkrun says nothing when a write of zeroes
//! or a discard has landed: one keeps a moment waiting until the disk's next change.
//!
//! A copy or a flush that fails fails the change and pauses the store; `paused_by_fault` tells
//! the helper's control loop to pause the computer. A change past the disk's end is refused and
//! pauses nothing.
//!
//! The observer reads filesystem blocks of 4 KiB from `fs_offset` on the disk. A write that
//! starts inside a block says that part as a `partial_block` gap and hands on the blocks after
//! it, never shifted to another block; the observer says a part past the last whole block the
//! same way. A write of zeroes or a discard is handed to it as the zeros that land, up to
//! `zeroes_read_max` bytes, and as a `zeroes_unread` gap past that.
//!
//! Every function takes `mutex`: libkrun's worker thread calls `before` and `written`, the
//! helper's control thread `takeMoment`, `flushDisk` and `unpause`.

const std = @import("std");
const daemon = @import("helper_daemon");
const storage = @import("storage");
const io = @import("io");

const krun = daemon.krun;
const delta = storage.delta;
const observer = storage.observer;

const block_size: u64 = storage.ext4.block_size;

/// The largest write of zeroes or discard handed to the observer block by block.
pub const zeroes_read_max: u64 = 16 << 20;
/// Zeros handed to the observer in pieces of this size.
const zero_chunk: [64 * storage.ext4.block_size]u8 = @splat(0);

pub const Stats = struct {
    writes: u64 = 0,
    zeroes: u64 = 0,
    discards: u64 = 0,
    /// Writes whose bytes were asked for.
    captures: u64 = 0,
    /// Changes failed.
    failed: u64 = 0,
    written_calls: u64 = 0,
    /// Parts of a block said as gaps: the head the hook passed over, the tail the observer did.
    partial_block_gaps: u64 = 0,
    /// Bytes outside the filesystem the observer reads.
    outside_fs: u64 = 0,
    /// Writes of zeroes or discards too large to read block by block.
    zeroes_unread: u64 = 0,
    /// Moments that waited for a change to land, and those that failed when made.
    moments_deferred: u64 = 0,
    moment_failures: u64 = 0,
};

/// Where a moment asked for stands.
pub const MomentState = enum {
    /// Made: the next `flushDisk` takes it.
    taken,
    /// A change may still be landing: made at the disk's next hook call.
    deferred,
};

/// A moment made late that failed.
pub const MomentFailure = struct { id: u64, err: delta.Error };

/// A change libkrun was let through, which may not have landed yet.
const Landing = struct { len: u64, got: u64 = 0 };

pub const Hook = struct {
    mutex: io.sys.Mutex = .{},
    store: *storage.Store,
    /// Null while no observer reads the disk: a base being prepared, or an observer that could
    /// not start.
    observer: ?*observer.Observer = null,
    /// Where the filesystem the observer reads starts on the disk, in bytes.
    fs_offset: u64 = 0,
    next_req_id: u64 = 1,
    /// A copy or a flush failed: the helper pauses the computer.
    paused_by_fault: bool = false,
    landing: ?Landing = null,
    /// A moment waiting for the change in flight to land.
    deferred: ?u64 = null,
    moment_failed: ?MomentFailure = null,
    stats: Stats = .{},

    /// The hook libkrun is given. The `BlockHook` must stay at one address while the machine
    /// runs, and so must `self`.
    pub fn blockHook(self: *Hook) krun.BlockHook {
        return .{ .ctx = self, .before = before, .written = written };
    }

    fn of(ctx: *anyopaque) *Hook {
        return @ptrCast(@alignCast(ctx));
    }

    fn deltaKind(kind: krun.WriteKind) delta.Kind {
        return switch (kind) {
            .write => .write,
            .write_zeroes => .write_zeroes,
            .discard => .discard,
        };
    }

    fn before(ctx: *anyopaque, kind: krun.WriteKind, offset: u64, len: u64) krun.HookVerdict {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        // The disk's worker makes one change at a time: the last one has landed.
        self.landed();
        switch (kind) {
            .write => self.stats.writes += 1,
            .write_zeroes => self.stats.zeroes += 1,
            .discard => self.stats.discards += 1,
        }
        // A change of nothing changes nothing.
        if (len == 0) return .proceed;
        const id = self.next_req_id;
        self.next_req_id += 1;
        const state = self.store.submit(id, deltaKind(kind), offset, len) catch |err| return self.refuse(id, err);
        switch (state) {
            .released => {},
            .waiting => {
                self.store.flushBatch() catch |err| return self.refuse(id, err);
                const now = self.store.state(id) catch |err| return self.refuse(id, err);
                switch (now) {
                    .released => {},
                    .waiting, .failed => return self.refuse(id, error.NotReleased),
                }
            },
            .failed => return self.refuse(id, error.NotReleased),
        }
        // libkrun lands the change once this returns.
        self.store.forget(id);
        self.landing = .{ .len = len };
        switch (kind) {
            .write => {
                self.stats.captures += 1;
                return .capture;
            },
            .write_zeroes, .discard => {
                if (self.observer) |obs| self.zeroesLanding(obs, offset, len);
                return .proceed;
            },
        }
    }

    /// Fails a change the store did not let through. Only a change past the disk's end leaves
    /// the computer running: anything else is a copy or a flush that failed, and the store is
    /// paused.
    fn refuse(self: *Hook, id: u64, err: delta.Error) krun.HookVerdict {
        self.store.forget(id);
        self.stats.failed += 1;
        switch (err) {
            error.OutOfRange => {},
            else => self.paused_by_fault = true,
        }
        return .fail;
    }

    /// The change in flight has landed: a moment waiting for it is made.
    fn landed(self: *Hook) void {
        self.landing = null;
        const id = self.deferred orelse return;
        self.deferred = null;
        self.store.moment(id) catch |err| {
            self.stats.moment_failures += 1;
            self.moment_failed = .{ .id = id, .err = err };
        };
    }

    fn written(ctx: *anyopaque, offset: u64, data: []const u8) void {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stats.written_calls += 1;
        if (self.observer) |obs| self.observe(obs, offset, data);
        if (self.landing) |*l| {
            l.got += data.len;
            if (l.got >= l.len) self.landed();
        }
    }

    /// Hands the observer the bytes that land at disk offset `offset`, by whole filesystem blocks.
    fn observe(self: *Hook, obs: *observer.Observer, offset: u64, data: []const u8) void {
        if (data.len == 0) return;
        var bytes = data;
        var at = offset;
        if (at + bytes.len <= self.fs_offset) {
            self.stats.outside_fs += bytes.len;
            return;
        }
        if (at < self.fs_offset) {
            const skip: usize = @intCast(self.fs_offset - at);
            self.stats.outside_fs += skip;
            bytes = bytes[skip..];
            at = self.fs_offset;
        }
        var rel = at - self.fs_offset;
        const into = rel % block_size;
        if (into != 0) {
            // The rest of a block whose start this change does not hold: said, never read as a
            // block of its own.
            self.stats.partial_block_gaps += 1;
            obs.sink.emit(obs.sink.ctx, .{ .gap = .{ .reason = .partial_block, .block = rel / block_size } });
            const skip: usize = @intCast(block_size - into);
            if (bytes.len <= skip) return;
            bytes = bytes[skip..];
            rel += skip;
        }
        if (bytes.len % block_size != 0) self.stats.partial_block_gaps += 1;
        obs.written(rel / block_size, bytes);
    }

    /// A write of zeroes or a discard: what lands is zeros, handed to the observer as they will
    /// read, in pieces that end on blocks.
    fn zeroesLanding(self: *Hook, obs: *observer.Observer, offset: u64, len: u64) void {
        if (len > zeroes_read_max) {
            self.stats.zeroes_unread += 1;
            const block = if (offset >= self.fs_offset) (offset - self.fs_offset) / block_size else 0;
            obs.sink.emit(obs.sink.ctx, .{ .gap = .{ .reason = .zeroes_unread, .block = block } });
            return;
        }
        var at = offset;
        var left = len;
        while (left > 0) {
            const room: u64 = if (at < self.fs_offset)
                @min(self.fs_offset - at, zero_chunk.len)
            else
                zero_chunk.len - (at - self.fs_offset) % block_size;
            const n: usize = @intCast(@min(left, room));
            self.observe(obs, at, zero_chunk[0..n]);
            at += n;
            left -= n;
        }
    }

    // --- The helper's control thread.

    /// A checkpoint's moment, made between two hook calls: now when no change is landing, else
    /// at the disk's next hook call. One moment waits at a time.
    pub fn takeMoment(self: *Hook, id: u64) delta.Error!MomentState {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.landing != null) {
            if (self.deferred != null) return error.TooMany;
            self.deferred = id;
            self.stats.moments_deferred += 1;
            return .deferred;
        }
        try self.store.moment(id);
        return .taken;
    }

    /// `F_FULLFSYNC` of `disk.raw`: the moments it takes, copied into `out`. A flush that fails
    /// pauses the store, and the computer.
    pub fn flushDisk(self: *Hook, out: *[delta.moments_max]u64) delta.Error![]const u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const taken = self.store.flushDisk() catch |err| {
            self.paused_by_fault = true;
            return err;
        };
        @memcpy(out[0..taken.len], taken);
        return out[0..taken.len];
    }

    /// The computer goes on after a pause for a fault the helper dealt with.
    pub fn unpause(self: *Hook) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.store.unpause();
        self.paused_by_fault = false;
    }
};
