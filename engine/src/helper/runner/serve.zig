//! The helper's control socket served to every connection at once: the engine's commands, the
//! monitors that wait for what the helper sends unasked, and `silo proxy`'s `connect`.
//!
//! Each connection is served by `control.Session` on a thread of its own, at most `conns_max` at
//! once; one past that is closed as soon as it is taken. A connection becomes a monitor once the
//! answer to its `ping` is sent: every event the helper sends unasked (`link_requested`,
//! `port_finished`) then goes to each monitor, never waiting on one that does not read. A reply
//! and an event to one connection are written under its own lock, so neither cuts the other.
//! Reads wait as long as the peer stays: a monitor sends nothing between events. `stop` ends every
//! connection and returns once each thread has.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");

const c = std.c;
const sys = io.sys;
const control = daemon.control;
const json = daemon.control_json;

pub const Fd = sys.Fd;

/// Connections served at once.
pub const conns_max = 16;
/// How long one write to a monitor may wait before the monitor is ended.
pub const monitor_send_ms = 200;

/// What answers the commands of a connection.
pub const Target = struct {
    ctx: *anyopaque,
    /// Decides one command, `connect` aside; `conn` is the connection it came on.
    command_fn: *const fn (ctx: *anyopaque, conn: *Conn, cmd: *const control.Command) control.Reply,
    /// A new connection to `port` of the computer; null refuses.
    connect_fn: *const fn (ctx: *anyopaque, port: u16) ?Fd,
    /// The write end of the engine's lifeline, handed over once; null refuses.
    lifeline_fn: ?*const fn (ctx: *anyopaque) ?Fd = null,
};

pub const Conn = struct {
    server: *Server,
    fd: Fd,
    /// The answer to its `ping` was sent: it gets every event sent unasked.
    monitor: std.atomic.Value(bool) = .init(false),
    /// Held across every write to `fd`: the session's replies and the server's events.
    write_mutex: sys.Mutex = .{},
    /// The session's thread has returned: the connection can be joined and freed.
    done: std.atomic.Value(bool) = .init(false),
    end: control.End = .failed,
    thread: std.Thread = undefined,
    session: control.Session = .{},

    fn handler(conn: *Conn) control.Handler {
        return .{
            .ctx = conn,
            .command_fn = command,
            .connect_fn = connect,
            .lifeline_fn = if (conn.server.target.lifeline_fn != null) lifeline else null,
            .replied_fn = replied,
        };
    }

    fn lifeline(ctx: *anyopaque) ?Fd {
        const conn: *Conn = @ptrCast(@alignCast(ctx));
        const t = conn.server.target;
        const f = t.lifeline_fn orelse return null;
        return f(t.ctx);
    }

    /// A `ping` answered: from now on the connection gets every event, each after that answer.
    fn replied(ctx: *anyopaque, cmd: *const control.Command) void {
        const conn: *Conn = @ptrCast(@alignCast(ctx));
        switch (cmd.*) {
            .ping => {
                // A write to a monitor waits at most this long. macOS lets a send to a Unix
                // socket whose peer stopped reading wait in spite of MSG_DONTWAIT: the bound is
                // what keeps an event from holding up the server.
                const tv: c.timeval = .{ .sec = 0, .usec = monitor_send_ms * 1000 };
                _ = c.setsockopt(conn.fd, c.SOL.SOCKET, c.SO.SNDTIMEO, &tv, @sizeOf(c.timeval));
                conn.monitor.store(true, .release);
            },
            else => {},
        }
    }

    fn command(ctx: *anyopaque, cmd: *const control.Command) control.Reply {
        const conn: *Conn = @ptrCast(@alignCast(ctx));
        const t = conn.server.target;
        return t.command_fn(t.ctx, conn, cmd);
    }

    fn connect(ctx: *anyopaque, port: u16) ?Fd {
        const conn: *Conn = @ptrCast(@alignCast(ctx));
        const t = conn.server.target;
        return t.connect_fn(t.ctx, port);
    }

    fn run(conn: *Conn) void {
        conn.end = conn.session.serve(conn.fd, conn.server.uid, 0, conn.handler());
        conn.done.store(true, .release);
        conn.server.wake.signal();
    }
};

pub const StartError = error{ NoWake, ThreadFailed };

pub const Server = struct {
    gpa: std.mem.Allocator,
    listener: control.Listener,
    target: Target,
    uid: sys.Uid,
    wake: sys.Wake = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Guards `slots` and every write of an event.
    mutex: sys.Mutex = .{},
    slots: [conns_max]?*Conn = @splat(null),
    thread: ?std.Thread = null,
    /// Connections closed at once for want of a slot or of memory.
    turned_away: u64 = 0,

    /// Serves `listener`, which it owns from here, until `stop`.
    pub fn start(s: *Server) StartError!void {
        s.wake = sys.Wake.init() catch return error.NoWake;
        s.thread = std.Thread.spawn(.{}, loop, .{s}) catch {
            s.wake.deinit();
            return error.ThreadFailed;
        };
    }

    /// Stops taking connections, ends every one served, waits for their threads, and closes the
    /// listener, which removes its socket file.
    pub fn stop(s: *Server) void {
        s.stopping.store(true, .release);
        s.wake.signal();
        if (s.thread) |t| t.join();
        s.thread = null;
        // Every connection leaves the slots under the lock, so no event is written to one being
        // freed; each is then ended and joined outside it, since a session may wait for it.
        var ending: [conns_max]?*Conn = @splat(null);
        s.mutex.lock();
        for (&s.slots, &ending) |*slot, *e| {
            const conn = slot.* orelse continue;
            _ = c.shutdown(conn.fd, 2);
            e.* = conn;
            slot.* = null;
        }
        s.mutex.unlock();
        for (ending) |e| {
            const conn = e orelse continue;
            s.free(conn);
        }
        s.listener.close();
        s.wake.deinit();
    }

    /// Sends `r` to every monitor. One that cannot take it now is ended rather than waited on.
    pub fn push(s: *Server, r: control.Reply) void {
        var buf: [control.frame_max]u8 = undefined;
        const line = json.writeLine(&buf, r) catch |err| switch (err) {
            // An event the helper makes always fits a frame and is plain text.
            error.TooLong, error.BadText => return,
        };
        s.mutex.lock();
        defer s.mutex.unlock();
        for (s.slots) |slot| {
            const conn = slot orelse continue;
            if (!conn.monitor.load(.acquire) or conn.done.load(.acquire)) continue;
            // A reply being written to the monitor is waited for, briefly: it is bounded by the
            // monitor's own send time. One that does not end in that time, or a monitor that does
            // not read, is ended rather than waited on: no event ever holds up the server.
            if (!lockWithin(&conn.write_mutex, monitor_send_ms + 100)) {
                _ = c.shutdown(conn.fd, 2);
                continue;
            }
            defer conn.write_mutex.unlock();
            if (!sendNow(conn.fd, line)) _ = c.shutdown(conn.fd, 2);
        }
    }

    /// How many connections are served now.
    pub fn served(s: *Server) usize {
        s.mutex.lock();
        defer s.mutex.unlock();
        var n: usize = 0;
        for (s.slots) |slot| n += @intFromBool(slot != null);
        return n;
    }

    fn loop(s: *Server) void {
        var fds = [_]io.socket.PollFd{
            .{ .fd = s.listener.fd, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = s.wake.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        while (!s.stopping.load(.acquire)) {
            const ready = io.socket.pollMany(&fds, 1000) catch |err| switch (err) {
                // A poll that fails would fail again at once: the loop waits a turn instead.
                error.PollFailed => {
                    sys.sleepMs(100);
                    continue;
                },
            };
            if (fds[1].revents != 0) s.wake.drain();
            s.reap();
            if (ready == 0 or fds[0].revents == 0) continue;
            while (true) {
                const next = s.listener.accept() catch |err| switch (err) {
                    // No descriptor left, or the socket failed: what waits is taken next turn.
                    error.TooManyOpen, error.AcceptFailed => break,
                };
                s.take(next orelse break);
            }
        }
    }

    /// Serves `fd` on a thread of its own, or closes it when no slot or no memory is left.
    fn take(s: *Server, fd: Fd) void {
        s.mutex.lock();
        defer s.mutex.unlock();
        const at = for (s.slots, 0..) |slot, i| {
            if (slot == null) break i;
        } else {
            s.turned_away += 1;
            sys.close(fd);
            return;
        };
        const conn = s.gpa.create(Conn) catch {
            s.turned_away += 1;
            sys.close(fd);
            return;
        };
        conn.* = .{ .server = s, .fd = fd };
        conn.session.write_lock = &conn.write_mutex;
        conn.thread = std.Thread.spawn(.{}, Conn.run, .{conn}) catch {
            s.gpa.destroy(conn);
            s.turned_away += 1;
            sys.close(fd);
            return;
        };
        s.slots[at] = conn;
    }

    /// Joins and frees every connection whose session ended.
    fn reap(s: *Server) void {
        s.mutex.lock();
        defer s.mutex.unlock();
        for (&s.slots) |*slot| {
            const conn = slot.* orelse continue;
            if (!conn.done.load(.acquire)) continue;
            s.free(conn);
            slot.* = null;
        }
    }

    fn free(s: *Server, conn: *Conn) void {
        conn.thread.join();
        sys.close(conn.fd);
        s.gpa.destroy(conn);
    }
};

/// Takes `m` within `ms`; false when another thread held it all that time.
fn lockWithin(m: *sys.Mutex, ms: u32) bool {
    var waited: u32 = 0;
    while (!m.tryLock()) {
        if (waited >= ms) return false;
        sys.sleepMs(1);
        waited += 1;
    }
    return true;
}

/// Writes `bytes` whole without waiting; false when the peer cannot take them now, all of
/// them, or left. A line cut short is never finished: the caller ends the connection.
fn sendNow(fd: Fd, bytes: []const u8) bool {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = c.send(fd, bytes[done..].ptr, bytes.len - done, c.MSG.DONTWAIT | nosignal);
        if (n > 0) {
            done += @intCast(n);
            continue;
        }
        switch (c.errno(n)) {
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

const nosignal: u32 = switch (@import("builtin").os.tag) {
    .linux => std.os.linux.MSG.NOSIGNAL,
    else => 0,
};
