//! libkrun's write hook over the delta store and the journal's observer
//! (`checkpoint-per-system-v2`, `file-changes-from-outside-v2`).
//!
//! Before each change libkrun makes to the disk, `before` hands it to the store, which copies the
//! blocks the open checkpoint has not into its batch; when the change must wait for that batch,
//! the batch is flushed there and then, on libkrun's worker thread, so that no change touches
//! `disk.raw` before the bytes it replaces are on the drive. libkrun then lands the change
//! itself: the store is told to forget it, never to land it.
//!
//! The observer is told only what landed, never what is about to: the bytes of a write as
//! `written` hands them on, once they are on the disk (asked for only while an observer reads the
//! disk), and the zeros of a write of zeroes or a discard once `done` says it succeeded (patch
//! 0024). A change that failed tells it nothing more.
//!
//! A moment is a swap between two changes (`checkpoint-per-system-v2`). From `before` letting a
//! change through until `done` says it is over, landed or failed, a change is in flight; libkrun
//! makes one change at a time and calls `done` after every change `before` let through, so
//! `takeMoment` waits for that one change, never for the guest's next one. A moment asked for
//! comes first: `before` lets no new change through while one waits, so a guest that writes
//! without a pause never keeps it waiting past the change in flight.
//!
//! A copy or a flush that fails fails the change and pauses the store; `paused_by_fault` tells
//! the helper's control loop to pause the computer. A change past the disk's end is refused and
//! pauses nothing.
//!
//! The observer reads filesystem blocks of 4 KiB from `fs_offset` on the disk. A write that
//! starts inside a block says that part as a `partial_block` gap and hands on the blocks after
//! it, never shifted to another block; the observer says a part past the last whole block the
//! same way. A write of zeroes or a discard is handed to it as the zeros that landed, up to
//! `zeroes_read_max` bytes, and as a `zeroes_unread` gap past that.
//!
//! Every function takes `mutex`: libkrun's worker thread calls `before`, `written` and `done`,
//! the helper's control thread `takeMoment`, `flushDisk` and `unpause`.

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
    /// Changes libkrun said failed after `before` let them through.
    failed_after: u64 = 0,
    /// Moments that waited for a change in flight.
    moments_waited: u64 = 0,
};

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
    /// A change was let through and libkrun has not said it is done.
    in_flight: bool = false,
    /// Moments waiting for the change in flight: `before` lets no new change through meanwhile.
    moment_waiters: u32 = 0,
    /// Signalled when the change in flight is done, and when a moment was made.
    settled: io.sys.Cond = .{},
    stats: Stats = .{},

    /// Frees the hook's condition, once the machine stopped and no thread calls it.
    pub fn deinit(self: *Hook) void {
        self.settled.deinit();
    }

    /// The hook libkrun is given. The `BlockHook` must stay at one address while the machine
    /// runs, and so must `self`.
    pub fn blockHook(self: *Hook) krun.BlockHook {
        return .{ .ctx = self, .before = before, .written = written, .done = done };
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
        // A moment asked for is made before the next change.
        while (self.moment_waiters > 0) self.settled.wait(&self.mutex);
        switch (kind) {
            .write => self.stats.writes += 1,
            .write_zeroes => self.stats.zeroes += 1,
            .discard => self.stats.discards += 1,
        }
        // A change of nothing changes nothing; libkrun still says when it is done.
        if (len == 0) return self.letThrough(kind);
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
        return self.letThrough(kind);
    }

    /// The change goes on to the disk: in flight until `done`. A write's bytes are asked for
    /// only while an observer reads them.
    fn letThrough(self: *Hook, kind: krun.WriteKind) krun.HookVerdict {
        self.in_flight = true;
        switch (kind) {
            .write => if (self.observer != null) {
                self.stats.captures += 1;
                return .capture;
            },
            .write_zeroes, .discard => {},
        }
        return .proceed;
    }

    /// Fails a change the store did not let through: libkrun calls no `done` for it. Only a
    /// change past the disk's end leaves the computer running: anything else is a copy or a
    /// flush that failed, and the store is paused.
    fn refuse(self: *Hook, id: u64, err: delta.Error) krun.HookVerdict {
        self.store.forget(id);
        self.stats.failed += 1;
        switch (err) {
            error.OutOfRange => {},
            else => self.paused_by_fault = true,
        }
        return .fail;
    }

    /// Bytes of a captured write, on the disk already.
    fn written(ctx: *anyopaque, offset: u64, data: []const u8) void {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stats.written_calls += 1;
        if (self.observer) |obs| self.observe(obs, offset, data);
    }

    /// The change in flight is over. The zeros of a write of zeroes or a discard that succeeded
    /// are what the disk now holds; one that failed changed what it changed, unknown, and the
    /// observer reads on from the next change it sees. A write's bytes came through `written`.
    fn done(ctx: *anyopaque, kind: krun.WriteKind, offset: u64, len: u64, ok: bool) void {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!ok) self.stats.failed_after += 1;
        switch (kind) {
            .write => {},
            .write_zeroes, .discard => if (ok) {
                if (self.observer) |obs| self.zeroesLanded(obs, offset, len);
            },
        }
        self.in_flight = false;
        self.settled.broadcast();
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

    /// A write of zeroes or a discard that landed: zeros, handed to the observer as they read, in
    /// pieces that end on blocks.
    fn zeroesLanded(self: *Hook, obs: *observer.Observer, offset: u64, len: u64) void {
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

    /// A checkpoint's moment, made between two changes: once the change in flight, if any, is
    /// done. libkrun's worker makes the change it let through in one call to the disk and then
    /// says so, so the wait lasts that call, landed or failed.
    pub fn takeMoment(self: *Hook, id: u64) delta.Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.in_flight) self.stats.moments_waited += 1;
        self.moment_waiters += 1;
        defer {
            self.moment_waiters -= 1;
            // `before` waits for the moment: it goes on, made or refused.
            self.settled.broadcast();
        }
        while (self.in_flight) self.settled.wait(&self.mutex);
        try self.store.moment(id);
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
