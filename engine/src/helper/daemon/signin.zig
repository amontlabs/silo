//! A one-shot callback port of a sign-in from a computer (`sign-in-from-a-computer`): once you
//! approve link L, the helper listens on the Mac's `localhost:P` for the browser's one callback
//! and forwards it into the computer that asked, and only that run of it.
//!
//! - **BindFirst, BothFamilies.** The port is bound on every address `localhost` names
//!   (`127.0.0.1` and `::1`) before the helper says it listens, or on none: a program that holds
//!   one of them would otherwise take the callback.
//! - **Match.** Only a request on the callback's path whose `state` is the link's takes the port;
//!   a favicon, a probe, a wrong path or a wrong `state` gets 404 and takes nothing.
//! - **AtomicTake.** The port is taken once: of two requests accepted together, one is forwarded.
//! - **StopCloses, RestoreCloses.** A stop, a restore or the port's time passing closes it.
//! - **BindOnce, RetryBind.** A link's port is bound at most once: an ask repeated after its port
//!   was taken or closed binds nothing, while one repeated after a failed bind tries again.

const std = @import("std");

pub const state_len = 32;

pub const Port = struct {
    port: u16,
    /// The computer and the run of it that asked: the callback goes there and nowhere else.
    computer: u64,
    run: u64,
    path: []const u8,
    state: [state_len]u8,
    status: Status = .asked,

    pub const Status = enum { asked, bound, taken, closed };

    /// The two binds of `localhost`: bound only when both succeeded. A port bound on one family
    /// alone is let go by the caller and asked again (RetryBind).
    pub fn bound(p: *Port, v4_ok: bool, v6_ok: bool) bool {
        switch (p.status) {
            .asked => {},
            .bound, .taken, .closed => return false,
        }
        if (!(v4_ok and v6_ok)) return false;
        p.status = .bound;
        return true;
    }

    pub const Answer = union(enum) {
        /// Forward the request into this computer's run, and close the port.
        forward: struct { computer: u64, run: u64 },
        not_found,
    };

    /// A request the listener accepted: forwarded once, when it is the callback.
    pub fn request(p: *Port, path: []const u8, state: []const u8) Answer {
        switch (p.status) {
            .bound => {},
            .asked, .taken, .closed => return .not_found,
        }
        if (!std.mem.eql(u8, path, p.path)) return .not_found;
        if (state.len != state_len) return .not_found;
        if (!std.crypto.timing_safe.eql([state_len]u8, state[0..state_len].*, p.state)) return .not_found;
        p.status = .taken;
        return .{ .forward = .{ .computer = p.computer, .run = p.run } };
    }

    /// A stop, a restore or the port's time passing.
    pub fn close(p: *Port) void {
        p.status = .closed;
    }

    pub fn listening(p: *const Port) bool {
        return switch (p.status) {
            .bound => true,
            .asked, .taken, .closed => false,
        };
    }
};

/// What the helper does with an ask to open the port of the link of `effect`.
pub const Ask = enum {
    /// Bind the port: the first ask of this link, or one after a bind that failed.
    bind,
    /// Say again that the port listens: the ask was repeated while it does.
    ack,
    /// Nothing: an older link's ask, or this link's port was bound already and is gone.
    ignore,
};

/// The asks a helper had: the newest link asked, and the newest whose port was bound.
pub const Asks = struct {
    asked: u64 = 0,
    bound: u64 = 0,

    pub fn on(a: *Asks, effect: u64, listening: bool) Ask {
        if (effect < a.asked) return .ignore;
        a.asked = effect;
        if (effect != a.bound) return .bind;
        return if (listening) .ack else .ignore;
    }

    pub fn didBind(a: *Asks, effect: u64) void {
        a.bound = effect;
    }
};

const testing = std.testing;

fn port() Port {
    return .{ .port = 4321, .computer = 7, .run = 3, .path = "/callback", .state = @splat('s') };
}

test "a port listens only once both families are bound" {
    var p = port();
    try testing.expect(!p.bound(true, false));
    try testing.expect(!p.listening());
    try testing.expect(!p.bound(false, true));
    try testing.expect(p.bound(true, true));
    try testing.expect(p.listening());
    try testing.expect(!p.bound(true, true));
}

test "the callback is forwarded once, into the run that asked, and nothing else takes the port" {
    var p = port();
    const state: [state_len]u8 = @splat('s');
    try testing.expect(p.request("/callback", &state) == .not_found);
    _ = p.bound(true, true);
    try testing.expect(p.request("/favicon.ico", &state) == .not_found);
    try testing.expect(p.request("/callback", "short") == .not_found);
    const wrong: [state_len]u8 = @splat('t');
    try testing.expect(p.request("/callback", &wrong) == .not_found);
    try testing.expect(p.listening());
    switch (p.request("/callback", &state)) {
        .forward => |f| {
            try testing.expectEqual(@as(u64, 7), f.computer);
            try testing.expectEqual(@as(u64, 3), f.run);
        },
        .not_found => return error.TestUnexpectedResult,
    }
    // The retry the browser sends, accepted at the same time: nothing.
    try testing.expect(p.request("/callback", &state) == .not_found);
    var q = port();
    _ = q.bound(true, true);
    q.close();
    try testing.expect(q.request("/callback", &state) == .not_found);
}

test "a link's port is bound once, and a failed bind is tried again" {
    var a: Asks = .{};
    try testing.expect(a.on(5, false) == .bind);
    // The bind failed: the engine's resend tries again.
    try testing.expect(a.on(5, false) == .bind);
    a.didBind(5);
    try testing.expect(a.on(5, true) == .ack);
    // Taken or closed: a resend binds nothing.
    try testing.expect(a.on(5, false) == .ignore);
    try testing.expect(a.on(4, false) == .ignore);
    try testing.expect(a.on(6, false) == .bind);
}
