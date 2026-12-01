//! The calls of Silo's libkrun patches (libkrun-patches/), compiled only with `-Dsilo=true`
//! against the header those patches generate. Every call goes through `include/libkrun.h`.
//!
//! Control commands (one line each, answered with one line):
//!   pause-wait / resume-wait     krun_vmm_handle_pause_wait / _resume_wait (5 s timeout),
//!                                answered with the milliseconds the call took
//!   range OFFSET LEN             registers a byte range of the root disk: the write hook asks
//!                                for the bytes of every write that touches it (return 1)
//!   drop-discards on|off         the write hook answers 2 to discards (they leave the disk as
//!                                it is) or 0
//!   hook-stats                   counts of what the hook saw and captured
//!   ring                         the shared ring's address and size in this process
//!   gvproxy-kill                 SIGKILL to the gvproxy this helper started on its socketpair
//!   gvproxy-start                starts it again, handed the same socketpair end (fd://3)
//!   inject N                     sends one N-byte frame of zeroes on libkrun's end of the
//!                                socketpair, as libkrun passes on whatever a guest's root posts

const std = @import("std");
const c = @import("krun");
const main = @import("main.zig");

extern "c" fn kill(pid: c_int, sig: c_int) c_int;
extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
extern "c" fn socketpair(domain: c_int, kind: c_int, protocol: c_int, fds: *[2]c_int) c_int;
extern "c" fn posix_spawn(pid: *c_int, path: [*:0]const u8, actions: ?*const anyopaque, attr: ?*const anyopaque, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn posix_spawn_file_actions_init(actions: *anyopaque) c_int;
extern "c" fn posix_spawn_file_actions_adddup2(actions: *anyopaque, fd: c_int, newfd: c_int) c_int;
extern "c" fn clock_gettime_nsec_np(clock: c_int) u64;
extern "c" fn send(fd: c_int, buf: [*]const u8, len: usize, flags: c_int) isize;
extern "c" var environ: [*:null]const ?[*:0]const u8;

const AF_UNIX = 1;
const SOCK_DGRAM = 2;
const SIGKILL = 9;

/// What the write hook saw, read by `hook-stats`. Written on the block worker's thread.
const Stats = struct {
    changes: [3]std.atomic.Value(u64) = .{ .init(0), .init(0), .init(0) },
    bytes: [3]std.atomic.Value(u64) = .{ .init(0), .init(0), .init(0) },
    asked: std.atomic.Value(u64) = .init(0),
    captured_bytes: std.atomic.Value(u64) = .init(0),
    captured_in_range: std.atomic.Value(u64) = .init(0),
    jbd2_blocks: std.atomic.Value(u64) = .init(0),
    dropped_discards: std.atomic.Value(u64) = .init(0),
};

const Range = struct { start: u64, end: u64 };

var stats: Stats = .{};
// A spin lock: the sections it guards copy a few ranges (Zig 0.17's std.atomic.Mutex has only
// tryLock and unlock).
var ranges_lock: std.atomic.Mutex = .unlocked;

fn lockRanges() void {
    while (!ranges_lock.tryLock()) std.atomic.spinLoopHint();
}
var ranges: [16]Range = undefined;
var nranges: usize = 0;
var drop_discards: std.atomic.Value(bool) = .init(false);
var ring_address: u64 = 0;
var ring_size: u64 = 0;

fn overlap(offset: u64, len: u64) ?Range {
    lockRanges();
    defer ranges_lock.unlock();
    for (ranges[0..nranges]) |r| {
        const start = @max(offset, r.start);
        const end = @min(offset + len, r.end);
        if (start < end) return .{ .start = start, .end = end };
    }
    return null;
}

/// Called before each change: 0 lets it land, 1 also asks for its bytes, 2 drops a discard.
fn writeHook(_: ?*const anyopaque, kind: u32, offset: u64, len: u64) callconv(.c) i32 {
    if (kind < 3) {
        _ = stats.changes[kind].fetchAdd(1, .monotonic);
        _ = stats.bytes[kind].fetchAdd(len, .monotonic);
    }
    if (kind == 2 and drop_discards.load(.monotonic)) {
        _ = stats.dropped_discards.fetchAdd(1, .monotonic);
        return 2;
    }
    if (kind == 0 and overlap(offset, len) != null) {
        _ = stats.asked.fetchAdd(1, .monotonic);
        return 1;
    }
    return 0;
}

/// Gets the bytes of each write the hook asked for, once they landed. Keeps only the part in a
/// registered range, and counts the 4 KiB blocks there that start with jbd2's magic number.
fn writtenHook(_: ?*const anyopaque, offset: u64, data: [*]const u8, len: u64) callconv(.c) void {
    _ = stats.captured_bytes.fetchAdd(len, .monotonic);
    const r = overlap(offset, len) orelse return;
    _ = stats.captured_in_range.fetchAdd(r.end - r.start, .monotonic);
    var block = std.mem.alignForward(u64, r.start, 4096);
    while (block + 4 <= r.end) : (block += 4096) {
        const at = data[block - offset ..][0..4];
        if (std.mem.readInt(u32, at, .big) == 0xC03B3998) _ = stats.jbd2_blocks.fetchAdd(1, .monotonic);
    }
}

pub fn addWriteHook(dev: c.KrunBlockDevice) void {
    var err: c.KrunError = null;
    _ = c.krun_block_device_set_write_hook(dev, @ptrCast(&writeHook), null, &err);
    main.check("krun_block_device_set_write_hook", err);
    _ = c.krun_block_device_set_written_hook(dev, @ptrCast(&writtenHook), &err);
    main.check("krun_block_device_set_written_hook", err);
}

pub fn addRing(builder: *c.KrunVmmBuilder, bytes: u64) void {
    c.krun_vmm_builder_silo_ring(builder, @intCast(bytes));
}

var gvproxy_path: ?[:0]const u8 = null;
var gvproxy_log: ?[:0]const u8 = null;
var gvproxy_pid: c_int = 0;
var gvproxy_fd: c_int = -1;
var libkrun_fd: c_int = -1;
var gvproxy_args: [24]?[*:0]const u8 = @splat(null);
var args_buf: [1024]u8 = @splat(0);

/// A datagram socketpair for the network card: libkrun gets one end, gvproxy the other as
/// fd://3. This helper keeps its end, so a new gvproxy can be handed the same link.
/// `args` are gvproxy's arguments after `-listen-vfkit fd://3 -log-file LOG`, separated by
/// spaces (default: Silo's, `-mtu 65520 -ssh-port -1 -tcp-time-wait 1s -sealed`).
pub fn netSocketpair(gvproxy: [:0]const u8, log: [:0]const u8, args: [:0]const u8) c_int {
    var fds: [2]c_int = undefined;
    if (socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) != 0) main.die("socketpair failed", .{});
    gvproxy_path = gvproxy;
    gvproxy_log = log;
    gvproxy_fd = fds[1];
    libkrun_fd = fds[0];
    const fixed = [_][*:0]const u8{ gvproxy, "-listen-vfkit", "fd://3", "-log-file", log };
    for (fixed, 0..) |a, i| gvproxy_args[i] = a;
    var n: usize = fixed.len;
    // The words of `args`, each made a C string in a copy that lives as long as the process
    // (the default is a literal, in read-only memory).
    if (args.len >= args_buf.len) main.die("--net-gvproxy-args too long", .{});
    @memcpy(args_buf[0..args.len], args);
    const buf: [*]u8 = &args_buf;
    var i: usize = 0;
    while (i < args.len and n + 1 < gvproxy_args.len) {
        while (i < args.len and buf[i] == ' ') : (i += 1) buf[i] = 0;
        if (i == args.len) break;
        gvproxy_args[n] = @ptrCast(buf + i);
        n += 1;
        while (i < args.len and buf[i] != ' ') i += 1;
    }
    while (i < args.len) : (i += 1) buf[i] = 0;
    startGvproxy();
    return fds[0];
}

fn startGvproxy() void {
    var actions: [128]u8 align(16) = undefined; // posix_spawn_file_actions_t is a pointer on macOS
    _ = posix_spawn_file_actions_init(&actions);
    _ = posix_spawn_file_actions_adddup2(&actions, gvproxy_fd, 3);
    const argv: [*:null]const ?[*:0]const u8 = @ptrCast(&gvproxy_args);
    if (posix_spawn(&gvproxy_pid, gvproxy_path.?, &actions, null, argv, environ) != 0) main.die("cannot start gvproxy", .{});
    main.say("gvproxy started: pid {d}", .{gvproxy_pid});
}

pub fn afterBuild(vmm: c.KrunVmm, o: main.Opts) void {
    ring_address = c.krun_vmm_silo_ring_address(vmm);
    ring_size = c.krun_vmm_silo_ring_size(vmm);
    if (o.ring_bytes > 0) main.say("ring: {d} bytes at 0x{x} in this process", .{ ring_size, ring_address });
}

fn ms(t0: u64) f64 {
    return @as(f64, @floatFromInt(clock_gettime_nsec_np(4) - t0)) / 1e6;
}

pub fn command(cmd: []const u8, handle: c.KrunVmmHandle, out: []u8) []const u8 {
    var it = std.mem.tokenizeScalar(u8, cmd, ' ');
    const verb = it.next() orelse return "unknown\n";
    var err: c.KrunError = null;
    defer if (err != null) c.krun_error_destroy(err);
    if (std.mem.eql(u8, verb, "pause-wait") or std.mem.eql(u8, verb, "resume-wait")) {
        const t0 = clock_gettime_nsec_np(4);
        const res = if (verb[0] == 'p') c.krun_vmm_handle_pause_wait(handle, 5000, &err) else c.krun_vmm_handle_resume_wait(handle, 5000, &err);
        return std.fmt.bufPrint(out, "{s} {d:.3}\n", .{ if (res == c.KRUN_RESULT_SUCCESS) "ok" else std.mem.span(c.krun_result_name_cstr(res)), ms(t0) }) catch "?\n";
    }
    if (std.mem.eql(u8, verb, "range")) {
        const off = std.fmt.parseInt(u64, it.next() orelse "", 10) catch return "bad range\n";
        const len = std.fmt.parseInt(u64, it.next() orelse "", 10) catch return "bad range\n";
        lockRanges();
        defer ranges_lock.unlock();
        if (nranges == ranges.len) return "too many ranges\n";
        ranges[nranges] = .{ .start = off, .end = off + len };
        nranges += 1;
        return "ok\n";
    }
    if (std.mem.eql(u8, verb, "drop-discards")) {
        drop_discards.store(std.mem.eql(u8, it.next() orelse "", "on"), .monotonic);
        return "ok\n";
    }
    if (std.mem.eql(u8, verb, "hook-stats")) {
        return std.fmt.bufPrint(out, "writes {d} ({d} B) write-zeroes {d} ({d} B) discards {d} ({d} B) dropped-discards {d} asked {d} captured {d} B in-range {d} B jbd2-blocks {d}\n", .{
            stats.changes[0].load(.monotonic), stats.bytes[0].load(.monotonic),
            stats.changes[1].load(.monotonic), stats.bytes[1].load(.monotonic),
            stats.changes[2].load(.monotonic), stats.bytes[2].load(.monotonic),
            stats.dropped_discards.load(.monotonic), stats.asked.load(.monotonic),
            stats.captured_bytes.load(.monotonic), stats.captured_in_range.load(.monotonic),
            stats.jbd2_blocks.load(.monotonic),
        }) catch "?\n";
    }
    if (std.mem.eql(u8, verb, "ring")) {
        return std.fmt.bufPrint(out, "0x{x} {d}\n", .{ ring_address, ring_size }) catch "?\n";
    }
    if (std.mem.eql(u8, verb, "gvproxy-kill")) {
        if (gvproxy_pid <= 0) return "no gvproxy\n";
        _ = kill(gvproxy_pid, SIGKILL);
        _ = waitpid(gvproxy_pid, null, 0);
        gvproxy_pid = 0;
        return "ok\n";
    }
    if (std.mem.eql(u8, verb, "inject")) {
        const n = std.fmt.parseInt(usize, it.next() orelse "", 10) catch return "bad inject\n";
        var frame: [64]u8 = @splat(0);
        if (n > frame.len) return "too long\n";
        const r = send(libkrun_fd, &frame, n, 0);
        return std.fmt.bufPrint(out, "sent {d}\n", .{r}) catch "?\n";
    }
    if (std.mem.eql(u8, verb, "gvproxy-start")) {
        if (gvproxy_path == null) return "no socketpair\n";
        startGvproxy();
        return std.fmt.bufPrint(out, "ok {d}\n", .{gvproxy_pid}) catch "?\n";
    }
    return "unknown\n";
}
