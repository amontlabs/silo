//! A managed computer's sign-ins (`sign-in-from-a-computer`): the links its `BROWSER` command
//! sends, and the one-shot callback ports the engine opens on the Mac.
//!
//! - **Links.** The guest's `BROWSER` connects to the Mac's vsock port `browser_port`, which
//!   libkrun connects to `{computer}/signin.sock`, and writes one `SILK` frame. The link is read
//!   again here (`signin.browser.decode`) and only a link that reads is sent to the monitors as
//!   `link_requested`. Nothing is opened here: the engine asks the owner first.
//! - **Callback ports.** `open_port` binds the link's `redirect_uri` port on the Mac's loopback
//!   (`signin.listener`), served on a thread of its own until `close_port`. Its one forward goes to
//!   the same port in the computer through the Mac's vsock port `callback_port`, which libkrun
//!   connects to the guest's port of the same number: the helper writes `SILC`, the port in two
//!   bytes, most significant first, then the browser's request, ends its side, and hands the reply
//!   back as it comes. When the forward is done, `port_finished` goes to the monitors, and again
//!   when the port closes before one came.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const signin = @import("signin");
const serve = @import("serve.zig");

const c = std.c;
const sys = io.sys;
const control = daemon.control;
const listener = signin.listener;

pub const Fd = sys.Fd;

/// The vsock port the guest's `BROWSER` writes its link to, on the Mac.
pub const browser_port: u32 = 2201;
/// The vsock port in the guest that passes a callback to the program waiting on its loopback.
pub const callback_port: u32 = 2202;
/// The callback ports open at once.
pub const ports_max = 4;
/// What a forward's exchange waits for each read or write of the guest.
const exchange_timeout_ms = 10_000;
/// What a forward's exchange takes in all: a guest that sends its reply a byte at a time never
/// holds the port's one thread longer.
const exchange_total_ms = 15_000;
/// What a link's sender has to write its frame.
const frame_timeout_ms = 2_000;

/// The links sent by the guest's `BROWSER`, read off `{computer}/signin.sock`.
pub const Links = struct {
    server: *serve.Server,
    listener: control.Listener,
    wake: sys.Wake = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// Frames that did not read as a link a Mac opens.
    refused: u64 = 0,
    /// Senders that did not finish their frame in `frame_timeout_ms`.
    timed_out: u64 = 0,
    sent: u64 = 0,

    pub fn start(l: *Links) error{ NoWake, ThreadFailed }!void {
        l.wake = sys.Wake.init() catch return error.NoWake;
        l.thread = std.Thread.spawn(.{}, loop, .{l}) catch {
            l.wake.deinit();
            return error.ThreadFailed;
        };
    }

    pub fn stop(l: *Links) void {
        l.stopping.store(true, .release);
        l.wake.signal();
        if (l.thread) |t| t.join();
        l.thread = null;
        l.listener.close();
        l.wake.deinit();
    }

    fn loop(l: *Links) void {
        var fds = [_]io.socket.PollFd{
            .{ .fd = l.listener.fd, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = l.wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        while (!l.stopping.load(.acquire)) {
            const ready = io.socket.pollMany(&fds, 1000) catch |err| switch (err) {
                error.PollFailed => {
                    sys.sleepMs(100);
                    continue;
                },
            };
            if (fds[1].revents != 0) l.wake.drain();
            if (ready == 0 or fds[0].revents == 0) continue;
            // A stop is heard between two connections: no flood of them holds it up.
            while (!l.stopping.load(.acquire)) {
                const next = l.listener.accept() catch |err| switch (err) {
                    error.TooManyOpen, error.AcceptFailed => break,
                };
                const fd = next orelse break;
                defer sys.close(fd);
                l.readOne(fd);
            }
        }
    }

    /// Reads one frame from `fd`, and sends its link to the monitors when it reads. The frame has
    /// `frame_timeout_ms` in all, however its bytes are spread, and a stop ends the wait for it:
    /// a sender that writes a byte at a time never holds the links, nor their stop.
    fn readOne(l: *Links, fd: Fd) void {
        // macOS gives an accepted socket the listener's O_NONBLOCK and Linux does not: it is
        // set, so a read takes what is there and the waits are `waitReady`'s.
        io.socket.setNonBlocking(fd) catch |err| switch (err) {
            error.NonBlockingFailed => {
                l.refused += 1;
                return;
            },
        };
        var buf: [signin.browser.frame_max]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const began = sys.tryAwakeNs() catch |err| switch (err) {
            error.ClockFailed => return,
        };
        const until = began + @as(u64, frame_timeout_ms) * std.time.ns_per_ms;
        var got: usize = 0;
        while (got < buf.len) {
            if (signin.browser.decode(buf[0..got])) |d| {
                l.sent += 1;
                l.server.push(.{ .link_requested = .{ .url = d.link } });
                return;
            } else |err| switch (err) {
                error.Incomplete => {},
                else => {
                    l.refused += 1;
                    return;
                },
            }
            switch (waitReady(fd, io.socket.poll_in, &l.wake, &l.stopping, until)) {
                .ready => {},
                .stopping => return,
                .timed_out => {
                    l.timed_out += 1;
                    return;
                },
            }
            // The socket the listener gave does not wait: what is there is read.
            const n = io.socket.recvSome(fd, buf[got..]) catch return;
            const more = n orelse continue;
            if (more == 0) break;
            got += more;
        }
        if (signin.browser.decode(buf[0..got])) |d| {
            l.sent += 1;
            l.server.push(.{ .link_requested = .{ .url = d.link } });
        } else |_| {
            l.refused += 1;
        }
    }
};

pub const Waited = enum { ready, stopping, timed_out };

/// Waits until `fd` is ready for `events`, `stopping` is set (its `wake` signalled), or the
/// awake time reaches `until_ns`. A clock or a wait that fails is a time run out.
pub fn waitReady(fd: Fd, events: i16, wake: *sys.Wake, stopping: *const std.atomic.Value(bool), until_ns: u64) Waited {
    while (true) {
        if (stopping.load(.acquire)) return .stopping;
        const now = sys.tryAwakeNs() catch |err| switch (err) {
            error.ClockFailed => return .timed_out,
        };
        if (now >= until_ns) return .timed_out;
        const ms: i32 = @intCast(@min((until_ns - now) / std.time.ns_per_ms + 1, 1000));
        var fds = [_]io.socket.PollFd{
            .{ .fd = fd, .events = events, .revents = 0 },
            .{ .fd = wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        _ = io.socket.pollMany(&fds, ms) catch |err| switch (err) {
            error.PollFailed => return .timed_out,
        };
        // A stop comes first, even when the socket is ready too. The wake is drained here;
        // `stopping`, set before it was signalled, says why.
        if (fds[1].revents != 0) wake.drain();
        if (stopping.load(.acquire)) return .stopping;
        if (fds[0].revents != 0) return .ready;
    }
}

/// One callback port, served on its own thread.
pub const Port = struct {
    ports: *Ports,
    id: u64,
    port: listener.Listener = .{},
    thread: std.Thread = undefined,
    closing: std.atomic.Value(bool) = .init(false),
    /// `port_finished` was sent for it.
    finished: std.atomic.Value(bool) = .init(false),

    fn hooks(p: *Port) listener.Hooks {
        return .{ .ctx = p, .exchange = exchange, .finished = onFinished };
    }

    fn run(p: *Port) void {
        while (!p.closing.load(.acquire)) {
            p.port.pump(200) catch break;
        }
        p.port.close();
    }

    fn onFinished(ctx: *anyopaque, _: listener.PortFinished) void {
        const p: *Port = @ptrCast(@alignCast(ctx));
        p.finish();
    }

    fn finish(p: *Port) void {
        if (p.finished.swap(true, .acq_rel)) return;
        p.ports.server.push(.{ .port_finished = .{ .port_id = p.id } });
    }

    fn exchange(ctx: *anyopaque, request: []const u8, reply: listener.Reply) listener.ExchangeError!void {
        const p: *Port = @ptrCast(@alignCast(ctx));
        const start_ns = sys.tryAwakeNs() catch return error.UpstreamFailed;
        const deadline_ns = start_ns + exchange_total_ms * std.time.ns_per_ms;
        const fd = io.socket.connect(p.ports.callbackPath()) catch return error.UpstreamFailed;
        defer sys.close(fd);
        io.socket.setTimeouts(fd, exchange_timeout_ms);
        var head: [6]u8 = undefined;
        @memcpy(head[0..4], "SILC");
        std.mem.writeInt(u16, head[4..6], p.port.port, .big);
        io.socket.sendAll(fd, &head) catch return error.UpstreamFailed;
        io.socket.sendAll(fd, request) catch return error.UpstreamFailed;
        _ = c.shutdown(fd, 1);
        var buf: [16 * 1024]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        var any = false;
        while (true) {
            const now = sys.tryAwakeNs() catch return error.UpstreamFailed;
            if (now >= deadline_ns) return error.UpstreamFailed;
            const left_ms: u32 = @intCast(@min((deadline_ns - now) / std.time.ns_per_ms + 1, exchange_timeout_ms));
            io.socket.setTimeouts(fd, left_ms);
            const n = io.socket.recvSome(fd, &buf) catch return error.UpstreamFailed;
            const got = n orelse return error.UpstreamFailed;
            if (got == 0) break;
            any = true;
            reply.write(buf[0..got]) catch return error.UpstreamFailed;
        }
        if (!any) return error.UpstreamFailed;
    }
};

/// The callback ports of one computer.
pub const Ports = struct {
    gpa: std.mem.Allocator,
    server: *serve.Server,
    callback_buf: sys.PathBuf = @splat(0),
    callback_len: usize = 0,
    mutex: sys.Mutex = .{},
    slots: [ports_max]?*Port = @splat(null),
    /// `closeAll` began: no port opens any more, so none outlives the ports.
    closed: bool = false,

    pub fn init(p: *Ports, gpa: std.mem.Allocator, server: *serve.Server, dir: []const u8) error{NameTooLong}!void {
        p.* = .{ .gpa = gpa, .server = server };
        const path = try sys.pathZ(&p.callback_buf, "{s}/callback.sock", .{dir});
        p.callback_len = path.len;
    }

    fn callbackPath(p: *const Ports) []const u8 {
        return p.callback_buf[0..p.callback_len];
    }

    pub const OpenError = error{ BadLink, BadId, InUse, Full, OpenFailed, OutOfMemory, ThreadFailed, Closed };

    /// Opens the callback port `link_text`'s `redirect_uri` names, as port `id`.
    pub fn open(p: *Ports, id: u64, link_text: []const u8) OpenError!void {
        const link = signin.url.parse(link_text) catch return error.BadLink;
        const id32 = std.math.cast(u32, id) orelse return error.BadId;
        p.mutex.lock();
        defer p.mutex.unlock();
        if (p.closed) return error.Closed;
        var free: ?usize = null;
        for (p.slots, 0..) |slot, i| {
            const s = slot orelse {
                if (free == null) free = i;
                continue;
            };
            if (s.id == id) return error.InUse;
        }
        const at = free orelse return error.Full;
        const port = try p.gpa.create(Port);
        port.* = .{ .ports = p, .id = id };
        port.port.open(listener.Config.of(&link, id32), port.hooks()) catch {
            p.gpa.destroy(port);
            return error.OpenFailed;
        };
        port.thread = std.Thread.spawn(.{}, Port.run, .{port}) catch {
            port.port.close();
            p.gpa.destroy(port);
            return error.ThreadFailed;
        };
        p.slots[at] = port;
    }

    /// Closes port `id`: its thread ends and its sockets close. A port that never forwarded is
    /// finished now. A port not open is closed already.
    pub fn close(p: *Ports, id: u64) void {
        const port = blk: {
            p.mutex.lock();
            defer p.mutex.unlock();
            for (&p.slots) |*slot| {
                const s = slot.* orelse continue;
                if (s.id != id) continue;
                slot.* = null;
                break :blk s;
            }
            return;
        };
        p.end(port);
    }

    fn end(p: *Ports, port: *Port) void {
        port.closing.store(true, .release);
        port.thread.join();
        port.finish();
        p.gpa.destroy(port);
    }

    pub fn isOpen(p: *Ports, id: u64) bool {
        p.mutex.lock();
        defer p.mutex.unlock();
        for (p.slots) |slot| {
            const s = slot orelse continue;
            if (s.id == id) return true;
        }
        return false;
    }

    /// Closes every port, and refuses every open from now on.
    pub fn closeAll(p: *Ports) void {
        p.mutex.lock();
        p.closed = true;
        p.mutex.unlock();
        for (0..ports_max) |i| {
            const port = blk: {
                p.mutex.lock();
                defer p.mutex.unlock();
                const s = p.slots[i] orelse continue;
                p.slots[i] = null;
                break :blk s;
            };
            p.end(port);
        }
    }
};
