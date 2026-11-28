//! Tests of the core, through its one way in. They live outside `core/` so the source check
//! reads only what ships.

const std = @import("std");
const api = @import("protocol/api.zig");
const core = @import("core/core.zig");

const ids = core.ids;
const input = core.input;
const events = core.events;
const codec = core.codec;
const limits = core.limits;
const projection = core.projection;
const State = core.State;
const testing = std.testing;

const secret_key: [32]u8 = @splat(7);

const Harness = struct {
    state: *State,
    follower: *projection.Follower,
    out: core.Outputs = .{},
    buf: [8192]u8 = undefined,
    sealed_buf: [8192]u8 = undefined,

    fn init() !Harness {
        const state = try testing.allocator.create(State);
        state.init(ids.make(ids.HistoryId, 7));
        const follower = try testing.allocator.create(projection.Follower);
        follower.reset(state);
        return .{ .state = state, .follower = follower };
    }

    fn deinit(h: *Harness) void {
        testing.allocator.destroy(h.state);
        testing.allocator.destroy(h.follower);
    }

    fn run(h: *Harness, raw: input.Raw) !void {
        const in = try input.validate(&raw);
        try core.apply(h.state, &in, &h.out);
    }

    fn register(h: *Harness) !ids.SessionId {
        try h.run(.{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } });
        return switch (h.out.answer.?) {
            .registered => |id| id,
            .reply => error.TestUnexpectedResult,
        };
    }

    fn call(h: *Harness, session: ids.SessionId, number: u64, c: api.Call) !api.Reply {
        return h.callAs(.host, h.state.history, session, number, c);
    }

    fn callAs(h: *Harness, origin: api.CallerOrigin, history: ids.HistoryId, session: ids.SessionId, number: u64, c: api.Call) !api.Reply {
        const request: api.Request = .{ .history = history, .call = c };
        const body = try api.encodeToBuffer(api.Request, &request, &h.buf);
        const head = header(.request, ids.raw(session), number, body);
        // The transport seals the body; only the sealed body reaches the core.
        const scratch = try testing.allocator.create(api.Request);
        defer testing.allocator.destroy(scratch);
        const sealed = try api.seal(&secret_key, head, body, &h.sealed_buf, scratch);
        try h.run(.{ .frame = .{ .origin = origin, .header = head, .sealed = sealed.body } });
        return switch (h.out.answer.?) {
            .reply => |r| r,
            .registered => error.TestUnexpectedResult,
        };
    }

    fn lastEffect(h: *Harness) core.EffectRow {
        return h.out.effects.constSlice()[0];
    }

    fn finish(h: *Harness, row: core.EffectRow, outcome: core.effects.DriverOutcome) !void {
        try h.run(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = outcome } });
    }

    fn driverOk(h: *Harness) !void {
        try h.finish(h.lastEffect(), .ok);
    }

    /// Brings the client up to date, one event at a time, and checks its view equals the
    /// engine's state.
    fn follow(h: *Harness) !void {
        var batch: events.Batch = undefined;
        while (h.follower.view().seq != h.state.lastEvent()) {
            switch (events.read(.none, &h.state.ring, h.state.history, h.follower.view().history, h.follower.view().seq, &batch)) {
                .events => for (batch.constSlice()) |*record| try h.follower.receive(h.state.history, record),
                .resync => h.follower.reset(h.state),
            }
        }
        const fresh = try testing.allocator.create(projection.Projection);
        defer testing.allocator.destroy(fresh);
        fresh.fill(h.state);
        try testing.expectEqualSlices(u8, &projection.digest(fresh), &projection.digest(h.follower.view()));
    }

    fn digest(h: *const Harness) [32]u8 {
        return api.digest(State, h.state);
    }
};

fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
    return .{
        .version = api.version,
        .kind = kind,
        .body_size = @intCast(body.len),
        .body_crc = api.crc32c(body),
        .session = session,
        .number = number,
    };
}

fn acceptedOf(reply: api.Reply) !api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => |code| {
            std.debug.print("refused: {s}\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        },
    };
}

fn refused(code: api.ErrorCode) api.Reply {
    return .{ .refused = code };
}

fn setupCall(name: []const u8) !api.Call {
    return .{ .computers = .{ .setup = .{ .name = try api.Name.init(name), .network_mode = .limited } } };
}

fn hostCall(comptime action: enum { allow, revoke }, computer: ids.ComputerId, host: []const u8) !api.Call {
    const change: api.HostChange = .{ .computer = computer, .host = try api.Host.init(host) };
    return .{ .network = switch (action) {
        .allow => .{ .allow_host = change },
        .revoke => .{ .revoke_host = change },
    } };
}

fn secretAdd(name: []const u8, host: []const u8, value: []const u8) !api.Call {
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init(host));
    return .{ .secrets = .{ .add = .{
        .name = try api.SecretName.init(name),
        .allowed_hosts = hosts,
        .value = try api.SecretValue.init(value),
    } } };
}

/// A harness with a session and main set up.
fn withMain(h: *Harness) !struct { session: ids.SessionId, main: ids.ComputerId, next: u64 } {
    const s = try h.register();
    const main = (try acceptedOf(try h.call(s, 1, try setupCall("main")))).computer.?;
    try h.driverOk();
    return .{ .session = s, .main = main, .next = 2 };
}

// ---------------------------------------------------------------------------------------------
// Sessions and callers
// ---------------------------------------------------------------------------------------------

test "a call runs once, its repeat changes nothing, and a client follows every change" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    try h.follow();

    const first = try acceptedOf(try h.call(s, 1, try setupCall("main")));
    const main = first.computer.?;
    const setup_effect = h.lastEffect();
    try h.follow();

    // The reply is lost; the caller repeats the call while the operation is still under way.
    const before_seq = h.state.ring.last;
    const before = h.digest();
    try testing.expectEqualDeep(api.Reply{ .accepted = first }, try h.call(s, 1, try setupCall("main")));
    try testing.expect(!h.out.changed);
    try testing.expectEqual(@as(u16, 0), h.out.effects.len);
    try testing.expectEqual(before_seq, h.state.ring.last);
    try testing.expectEqualSlices(u8, &before, &h.digest());

    // The same number with other content, and a number past the next, are refused.
    try testing.expectEqual(refused(.content_differs), try h.call(s, 1, try setupCall("other")));
    try testing.expectEqual(refused(.invalid_input), try h.call(s, 3, try setupCall("other")));
    try testing.expectEqualSlices(u8, &before, &h.digest());

    try h.finish(setup_effect, .ok);
    try h.follow();
    const start: api.Call = .{ .computers = .{ .start = .{ .computer = main } } };
    _ = try acceptedOf(try h.call(s, 2, start));
    try h.driverOk();
    try h.follow();
    try testing.expectEqual(refused(.number_too_low), try h.call(s, 1, try setupCall("main")));
    try testing.expectEqual(api.ComputerState.running, h.state.computers.items[0].state);

    // A refused call is answered, numbered, and kept for its repeat.
    try testing.expectEqual(refused(.invalid_state), try h.call(s, 3, start));
    try testing.expectEqual(refused(.invalid_state), try h.call(s, 3, start));
    try h.follow();

    // A stale driver result changes nothing.
    try h.finish(setup_effect, .ok);
    try testing.expect(!h.out.changed);
}

test "a call from inside a computer never reads or uses a session of your Mac" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withMain(&h);
    const start: api.Call = .{ .computers = .{ .start = .{ .computer = m.main } } };
    const before = h.digest();

    // Replaying the host's last number does not hand out its cached reply.
    try testing.expectEqual(refused(.not_allowed), try h.callAs(.computer, h.state.history, m.session, 1, try setupCall("main")));
    // Taking the host's next number does not consume it.
    try testing.expectEqual(refused(.not_allowed), try h.callAs(.computer, h.state.history, m.session, 2, start));
    try testing.expect(!h.out.changed);
    try testing.expectEqualSlices(u8, &before, &h.digest());
    // The host's next number is still free.
    _ = try acceptedOf(try h.call(m.session, 2, start));

    // A computer cannot register either.
    try h.run(.{ .frame = .{ .origin = .computer, .header = header(.register, 0, 0, ""), .sealed = "" } });
    try testing.expectEqual(refused(.not_allowed), h.out.answer.?.reply);
}

test "a session of an older history is evicted, never taken for the new history's session" {
    var h = try Harness.init();
    defer h.deinit();
    const old = try h.register();
    _ = try acceptedOf(try h.call(old, 1, try setupCall("main")));
    const old_history = h.state.history;

    // The engine is rebuilt; its first session has the same id as the old one.
    h.state.init(ids.make(ids.HistoryId, 8));
    const fresh = try h.register();
    try testing.expectEqual(old, fresh);
    const before = h.digest();
    try testing.expectEqual(refused(.session_evicted), try h.callAs(.host, old_history, old, 1, try setupCall("main")));
    try testing.expectEqualSlices(u8, &before, &h.digest());
    _ = try acceptedOf(try h.call(fresh, 1, try setupCall("main")));
}

test "a repeated secrets.add with another value is refused as content_differs" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    const added = try acceptedOf(try h.call(s, 1, try secretAdd("github", "api.github.com", "ghp_first")));
    try testing.expectEqualStrings("github", added.secret_name.?.slice());
    try testing.expectEqual(@as(u16, 1), added.allowed_hosts.?.len);
    try testing.expectEqualDeep(api.Reply{ .accepted = added }, try h.call(s, 1, try secretAdd("github", "api.github.com", "ghp_first")));
    try testing.expectEqual(refused(.content_differs), try h.call(s, 1, try secretAdd("github", "api.github.com", "ghp_other")));

    // Sealing hands the value to the transport, and the core only its digest.
    const request: api.Request = .{ .history = h.state.history, .call = try secretAdd("x", "pypi.org", "the-value-bytes") };
    const body = try api.encodeToBuffer(api.Request, &request, &h.buf);
    const scratch = try testing.allocator.create(api.Request);
    defer testing.allocator.destroy(scratch);
    const sealed = try api.seal(&secret_key, header(.request, ids.raw(s), 2, body), body, &h.sealed_buf, scratch);
    try testing.expectEqualStrings("the-value-bytes", sealed.secret_value.?);
    try testing.expect(std.mem.indexOf(u8, sealed.body, "the-value-bytes") == null);
    // A body that was never sealed is refused, never read as a sealed one.
    try testing.expectError(error.InvalidInput, h.run(.{ .frame = .{ .origin = .host, .header = header(.request, ids.raw(s), 2, body), .sealed = body } }));

    // The value is in no saved byte of the core.
    const saved = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved);
    const bytes = try codec.encodeState(h.state, 1, saved);
    try testing.expect(std.mem.indexOf(u8, bytes, "ghp_first") == null);
}

// ---------------------------------------------------------------------------------------------
// Links, ports, secrets and hosts
// ---------------------------------------------------------------------------------------------

test "links, callback ports, secrets and hosts follow their events" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withMain(&h);
    const s = m.session;

    const added = try acceptedOf(try h.call(s, 2, try secretAdd("github", "api.github.com", "ghp_secret_value")));
    const attached = try acceptedOf(try h.call(s, 3, .{ .secrets = .{ .attach = .{
        .secret = added.secret.?,
        .computer = m.main,
        .env_var = try api.EnvVar.init("GITHUB_TOKEN"),
    } } }));
    try testing.expectEqualStrings("silo-secret-1", attached.placeholder.?.slice());
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 4, try hostCall(.allow, m.main, "pypi.org")));
    try h.driverOk();
    try h.follow();
    try testing.expectEqual(@as(u16, 1), h.state.attachments.len);
    try testing.expectEqual(@as(u16, 1), h.state.computers.items[0].hosts.len);

    try h.run(.{ .observation = .{ .link_requested = .{
        .computer = m.main,
        .url = try api.Url.init("https://accounts.example.com/auth?redirect_uri=http://localhost:50946/callback"),
        .callback_port = 50946,
    } } });
    const link = h.state.links.items[0].id;
    const approved = try acceptedOf(try h.call(s, 5, .{ .links = .{ .approve = .{ .link = link } } }));
    // The browser comes back to the port of the `redirect_uri`, on your Mac.
    try testing.expectEqual(@as(u16, 50946), approved.host_port.?);
    try testing.expectEqual(@as(u16, 50946), h.state.ports.items[0].guest_port);
    try h.driverOk();
    try h.follow();
    try h.run(.{ .observation = .{ .port_finished = .{ .port = approved.port.? } } });
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expectEqual(refused(.not_supported_in_mvp), try h.call(s, 6, .{ .ports = .{ .open = .{ .computer = m.main, .guest_port = 3000, .kind = .forward } } }));

    // A link left unanswered expires with the clock, which the core asks for.
    try h.run(.{ .observation = .{ .link_requested = .{ .computer = m.main, .url = try api.Url.init("https://example.com"), .callback_port = null } } });
    try testing.expectEqual(@as(?u64, limits.link_ttl_ns), h.out.deadline_awake_ns);
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns + 1 } });
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try h.follow();
}

test "a callback port is held by one computer of your Mac at a time" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withMain(&h);
    _ = try acceptedOf(try h.call(m.session, 2, .{ .checkpoints = .{ .create = .{ .computer = m.main, .label = null } } }));
    try h.driverOk();
    const fork = (try acceptedOf(try h.call(m.session, 3, .{ .checkpoints = .{ .fork = .{
        .computer = m.main,
        .checkpoint = ids.make(ids.CheckpointId, 1),
        .name = try api.Name.init("fork"),
    } } }))).computer.?;
    try h.driverOk();
    for ([_]ids.ComputerId{ m.main, fork }) |c| {
        try h.run(.{ .observation = .{ .link_requested = .{
            .computer = c,
            .url = try api.Url.init("https://accounts.example.com/auth"),
            .callback_port = 50946,
        } } });
    }
    _ = try acceptedOf(try h.call(m.session, 4, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    try testing.expectEqual(refused(.port_busy), try h.call(m.session, 5, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
}

test "a one-shot port that finishes before its opening is answered closes" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withMain(&h);
    const opened = try acceptedOf(try h.call(m.session, 2, .{ .ports = .{ .open = .{ .computer = m.main, .guest_port = 8085, .kind = .oneshot_callback } } }));
    const open_effect = h.lastEffect();
    try h.run(.{ .observation = .{ .port_finished = .{ .port = opened.port.? } } });
    try testing.expect(h.out.changed);
    try h.finish(open_effect, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();

    // During a close, a finished port that fails to close still closes.
    const again = try acceptedOf(try h.call(m.session, 3, .{ .ports = .{ .open = .{ .computer = m.main, .guest_port = 8085, .kind = .oneshot_callback } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, 4, .{ .ports = .{ .close = .{ .port = again.port.? } } }));
    const close_effect = h.lastEffect();
    try h.run(.{ .observation = .{ .port_finished = .{ .port = again.port.? } } });
    try h.finish(close_effect, .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "effects under way on the same thing are refused, and their room is kept" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withMain(&h);
    const s = m.session;
    var n: u64 = 2;

    _ = try acceptedOf(try h.call(s, n, try hostCall(.allow, m.main, "pypi.org")));
    n += 1;
    const allow_effect = h.lastEffect();
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, try hostCall(.revoke, m.main, "pypi.org")));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, try hostCall(.allow, m.main, "pypi.org")));
    n += 1;
    _ = try acceptedOf(try h.call(s, n, .{ .network = .{ .set_mode = .{ .computer = m.main, .mode = .closed } } }));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .network = .{ .set_mode = .{ .computer = m.main, .mode = .open } } }));
    n += 1;

    // A fork with something under way is not dropped.
    _ = try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .create = .{ .computer = m.main, .label = null } } }));
    n += 1;
    try h.driverOk();
    const fork = (try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .fork = .{ .computer = m.main, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.Name.init("f") } } }))).computer.?;
    n += 1;
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, n, try hostCall(.allow, fork, "crates.io")));
    n += 1;
    const fork_allow = h.lastEffect();
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .computers = .{ .drop = .{ .computer = fork } } }));
    n += 1;
    try h.finish(fork_allow, .ok);
    _ = try acceptedOf(try h.call(s, n, .{ .computers = .{ .drop = .{ .computer = fork } } }));
    n += 1;

    // Secrets: attach and detach of one pair, and a delete, never race.
    const secret = (try acceptedOf(try h.call(s, n, try secretAdd("token", "api.github.com", "v")))).secret.?;
    n += 1;
    const attach: api.Call = .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.main, .env_var = try api.EnvVar.init("TOKEN") } } };
    _ = try acceptedOf(try h.call(s, n, attach));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .secrets = .{ .detach = .{ .secret = secret, .computer = m.main } } }));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .secrets = .{ .delete = .{ .secret = secret } } }));
    n += 1;
    const other = (try acceptedOf(try h.call(s, n, try secretAdd("other", "pypi.org", "v")))).secret.?;
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .secrets = .{ .attach = .{ .secret = other, .computer = m.main, .env_var = try api.EnvVar.init("TOKEN") } } }));
    n += 1;

    // The first allow still completes into its kept room.
    try h.finish(allow_effect, .ok);
    try testing.expectEqual(@as(u16, 1), h.state.computers.items[0].hosts.len);
    try h.follow();
}

test "hosts being allowed count against the table before the driver answers" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withMain(&h);
    var n: u64 = 2;
    var name: [16]u8 = undefined;
    for (0..limits.allowed_hosts_per_computer) |i| {
        _ = try acceptedOf(try h.call(m.session, n, try hostCall(.allow, m.main, try std.fmt.bufPrint(&name, "h{d}.example.com", .{i}))));
        n += 1;
    }
    try testing.expectEqual(refused(.table_full), try h.call(m.session, n, try hostCall(.allow, m.main, "one-more.example.com")));
    // Every allow completes: room was kept for each.
    while (h.state.effects.len > 0) try h.finish(h.state.effects.items[0], .ok);
    try testing.expectEqual(@as(u16, limits.allowed_hosts_per_computer), h.state.computers.items[0].hosts.len);
    try h.follow();
}

test "a checkpoint that failed or is still being made is never restored or forked" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withMain(&h);
    const cp = (try acceptedOf(try h.call(m.session, 2, .{ .checkpoints = .{ .create = .{ .computer = m.main, .label = null } } }))).checkpoint.?;
    const create = h.lastEffect();
    try testing.expectEqual(refused(.unknown_checkpoint), try h.call(m.session, 3, .{ .checkpoints = .{ .fork = .{ .computer = m.main, .checkpoint = cp, .name = try api.Name.init("f") } } }));
    try h.finish(create, .{ .failed = .disk_too_small });
    // The failure carries its name.
    const record = h.state.ring.get(h.state.ring.last).?;
    try testing.expectEqualDeep(api.OperationOutcome{ .failed = .disk_too_small }, record.event.operation_finished.outcome);
    try testing.expectEqual(refused(.unknown_checkpoint), try h.call(m.session, 4, .{ .checkpoints = .{ .restore = .{ .computer = m.main, .checkpoint = cp } } }));
    try h.follow();
}

// ---------------------------------------------------------------------------------------------
// Events and following
// ---------------------------------------------------------------------------------------------

test "a client applies an input's events only once they have all arrived" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    try h.follow();
    var hosts: api.SecretHosts = .{};
    for ([_][]const u8{ "a.example.com", "b.example.com", "c.example.com" }) |host| try hosts.append(try api.Host.init(host));
    _ = try acceptedOf(try h.call(s, 1, .{ .secrets = .{ .add = .{ .name = try api.SecretName.init("s"), .allowed_hosts = hosts, .value = try api.SecretValue.init("v") } } }));
    try testing.expectEqual(@as(u64, 3), h.out.last_event - h.out.first_event);

    var batch: events.Batch = undefined;
    try testing.expectEqual(events.Read.events, events.read(.none, &h.state.ring, h.state.history, h.follower.view().history, h.follower.view().seq, &batch));
    const before = projection.digest(h.follower.view());
    for (batch.constSlice()[0..3]) |*record| {
        try h.follower.receive(h.state.history, record);
        // Part of an input is never shown.
        try testing.expectEqualSlices(u8, &before, &projection.digest(h.follower.view()));
    }
    try h.follower.receive(h.state.history, &batch.constSlice()[3]);
    try testing.expectEqual(@as(u16, 3), h.follower.view().secrets.items[0].hosts.len);

    // A gap, or another history, is refused.
    try testing.expectError(error.Gap, h.follower.receive(h.state.history, &batch.constSlice()[3]));
    try testing.expectError(error.HistoryMismatch, h.follower.receive(ids.make(ids.HistoryId, 99), &batch.constSlice()[0]));

    // A read from inside an input starts again from the whole state.
    try testing.expectEqual(events.Read.resync, events.read(.none, &h.state.ring, h.state.history, h.state.history, ids.make(ids.EventSeq, h.state.ring.last - 1), &batch));
}

test "a tick expires at most one message of links, and asks for the clock again" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withMain(&h);
    for (0..limits.links) |_| {
        try h.run(.{ .observation = .{ .link_requested = .{ .computer = m.main, .url = try api.Url.init("https://example.com"), .callback_port = null } } });
    }
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns } });
    try testing.expectEqual(@as(u64, limits.link_expiries_per_tick), h.out.last_event - h.out.first_event + 1);
    try testing.expectEqual(@as(?u64, limits.link_ttl_ns), h.out.deadline_awake_ns);
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns } });
    try testing.expect(h.out.changed);
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try testing.expectEqual(@as(?u64, null), h.out.deadline_awake_ns);
    try h.follow();
}

test "a read of the ring never hands out a hole" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    var number: u64 = 1;
    while (h.state.ring.last < limits.events + 10) : (number += 1) {
        _ = try h.call(s, number, .{ .computers = .{ .start = .{ .computer = ids.make(ids.ComputerId, 99) } } });
    }
    var batch: events.Batch = undefined;
    const history = h.state.history;
    try testing.expectEqual(events.Read.resync, events.read(.none, &h.state.ring, history, history, ids.make(ids.EventSeq, 1), &batch));
    try testing.expectEqual(events.Read.resync, events.read(.none, &h.state.ring, history, ids.make(ids.HistoryId, 8), h.state.lastEvent(), &batch));
    try testing.expectEqual(events.Read.resync, events.read(.none, &h.state.ring, history, history, ids.make(ids.EventSeq, h.state.ring.last + 1), &batch));
    const oldest = h.state.ring.oldest();
    try testing.expectEqual(events.Read.events, events.read(.none, &h.state.ring, history, history, ids.make(ids.EventSeq, oldest), &batch));
    try testing.expectEqual(oldest + 1, ids.raw(batch.items[0].seq));
}

// ---------------------------------------------------------------------------------------------
// The saved state and the log
// ---------------------------------------------------------------------------------------------

const Log = struct {
    slots: [6][limits.log_slot_size]u8 = undefined,
    used: [6][]u8 = undefined,
    len: usize = 0,

    fn write(log: *Log, h: *Harness, save: u64, raw: input.Raw) !void {
        const in = try input.validate(&raw);
        try core.apply(h.state, &in, &h.out);
        log.used[log.len] = try codec.encodeSlot(.{ .input = h.state.last_input, .save = save, .history = h.state.history, .wall_ns = 0, .awake_ns = 0 }, &in.body, &log.slots[log.len]);
        log.len += 1;
    }

    fn view(log: *Log) []const []const u8 {
        return log.used[0..log.len];
    }
};

test "a saved state and its log replay to the same state, over the slots of older saves" {
    var h = try Harness.init();
    defer h.deinit();
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);

    // Save 1, and three inputs after it.
    var log: Log = .{};
    const save1 = try testing.allocator.dupe(u8, try codec.encodeState(h.state, 1, saved_buf));
    defer testing.allocator.free(save1);
    const register: input.Raw = .{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } };
    for (0..3) |_| try log.write(&h, 1, register);
    const after_three = h.digest();
    const r1 = try codec.replay(.none, back, save1, log.view());
    try testing.expectEqual(@as(usize, 3), r1.applied);
    try testing.expectEqualSlices(u8, &after_three, &api.digest(State, back));

    // Save 2; the log starts again at its first slot, over the slots of save 1.
    const save2 = try testing.allocator.dupe(u8, try codec.encodeState(h.state, 2, saved_buf));
    defer testing.allocator.free(save2);
    log.len = 0;
    try log.write(&h, 2, register);
    const after_one = h.digest();
    log.len = 3;
    const r2 = try codec.replay(.none, back, save2, log.view());
    try testing.expectEqual(@as(usize, 1), r2.applied);
    try testing.expectEqualSlices(u8, &after_one, &api.digest(State, back));

    // A torn write at slot 1, over a slot of save 1, is dropped.
    var torn = log.slots[1];
    torn[60] ^= 0xff;
    log.used[1] = torn[0..log.used[1].len];
    const r3 = try codec.replay(.none, back, save2, log.view());
    try testing.expect(r3.dropped_torn_tail);
    try testing.expectEqualSlices(u8, &after_one, &api.digest(State, back));

    // A slot of save 2 after a hole is damage, not a tail.
    var later: [limits.log_slot_size]u8 = undefined;
    const later_in = try input.validate(&register);
    const later_used = try codec.encodeSlot(.{ .input = 9, .save = 2, .history = h.state.history, .wall_ns = 0, .awake_ns = 0 }, &later_in.body, &later);
    const holed = [_][]const u8{ log.used[0], torn[0..log.used[1].len], later_used };
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save2, &holed));
    const stale_then_current = [_][]const u8{ log.used[0], log.used[2], later_used };
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save2, &stale_then_current));
    // A slot of save 2 with the wrong number is damage.
    const wrong_number = [_][]const u8{later_used};
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save2, &wrong_number));
}

test "a slot or a state of another format is refused by name, and damage is never read as one" {
    var h = try Harness.init();
    defer h.deinit();
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    const saved = try codec.encodeState(h.state, 1, saved_buf);

    var log: Log = .{};
    try log.write(&h, 1, .{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } });
    const slot = log.used[0];

    // Format 2, with its checksum made: refused by name, never dropped as a tail.
    var newer = log.slots[0];
    std.mem.writeInt(u16, newer[32..34], 2, .little);
    codec.resealSlot(newer[0..slot.len]);
    var body: input.Body = undefined;
    try testing.expectError(error.VersionUnsupported, codec.decodeSlot(newer[0..slot.len], &body));
    try testing.expectError(error.VersionUnsupported, codec.replay(.none, back, saved, &.{newer[0..slot.len]}));
    // Format 2 without its checksum: damage.
    newer = log.slots[0];
    std.mem.writeInt(u16, newer[32..34], 2, .little);
    try testing.expectError(error.Torn, codec.decodeSlot(newer[0..slot.len], &body));
    // Reserved bytes set, with the checksum made: damage.
    var reserved = log.slots[0];
    reserved[34] = 1;
    codec.resealSlot(reserved[0..slot.len]);
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, saved, &.{reserved[0..slot.len]}));
    // A body that does not read, with the checksum made: damage, never a tail.
    var bad_body = log.slots[0];
    bad_body[codec.slot_header_size] = 0xee;
    codec.resealSlot(bad_body[0..slot.len]);
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, saved, &.{bad_body[0..slot.len]}));

    const state_copy = try testing.allocator.dupe(u8, saved);
    defer testing.allocator.free(state_copy);
    std.mem.writeInt(u16, state_copy[8..10], 2, .little);
    try testing.expectError(error.StateDamaged, codec.decodeState(state_copy, back));
    codec.resealState(state_copy);
    try testing.expectError(error.VersionUnsupported, codec.decodeState(state_copy, back));
    std.mem.writeInt(u16, state_copy[8..10], 1, .little);
    state_copy[12] = 1;
    codec.resealState(state_copy);
    try testing.expectError(error.StateDamaged, codec.decodeState(state_copy, back));
    state_copy[12] = 0;
    state_copy[200] ^= 1;
    try testing.expectError(error.StateDamaged, codec.decodeState(state_copy, back));
}

// ---------------------------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------------------------

test "hosts: public names and addresses pass, local ones are refused" {
    for ([_][]const u8{ "api.example.com", "a.b", "x-1.example.org", "8.8.8.8", "1.1.1.1" }) |host| {
        try testing.expect(input.validHost(host));
    }
    for ([_][]const u8{
        "",            "localhost",   "printer.local", "a.localhost", "127.0.0.1",  "10.1.2.3",
        "172.16.0.1",  "192.168.1.1", "169.254.1.1",   "0.0.0.0",     "100.64.0.1", "224.0.0.1",
        "Example.com", "a..b",        "-a.com",        "a.com.",      "*.a.com",    "a.com:443",
        "1.2.3",       "1.2.3.4.5",   "01.2.3.4",      "a.123",       "256.1.1.1",
    }) |host| {
        try testing.expect(!input.validHost(host));
    }
}

test "names, variables, labels and urls" {
    try testing.expect(input.validComputerName("main"));
    try testing.expect(!input.validComputerName("Main"));
    try testing.expect(!input.validComputerName("1main"));
    try testing.expect(input.validEnvVar("GITHUB_TOKEN"));
    try testing.expect(!input.validEnvVar("github_token"));
    try testing.expect(input.validUrl("https://example.com/auth?x=1"));
    try testing.expect(!input.validUrl("file:///etc/passwd"));
    try testing.expect(!input.validUrl("https://"));
}

test "reads, bad hosts, bad numbers, bad lengths and versions are refused" {
    var h = try Harness.init();
    defer h.deinit();
    var buf: [1024]u8 = undefined;
    const read: api.Request = .{ .history = h.state.history, .call = .{ .computers = .list } };
    const read_bytes = try api.encodeToBuffer(api.Request, &read, &buf);
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = header(.request, 1, 1, read_bytes), .sealed = read_bytes } }));

    try testing.expectError(error.InvalidHost, h.callAs(.host, h.state.history, ids.make(ids.SessionId, 1), 1, try hostCall(.allow, ids.make(ids.ComputerId, 1), "127.0.0.1")));
    try testing.expectEqual(api.ErrorCode.invalid_host, input.refusal(error.InvalidHost));

    const start: api.Request = .{ .history = h.state.history, .call = .{ .computers = .{ .start = .{ .computer = ids.make(ids.ComputerId, 1) } } } };
    const start_bytes = try api.encodeToBuffer(api.Request, &start, &buf);
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = header(.request, 1, 0, start_bytes), .sealed = start_bytes } }));
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = header(.request, 0, 1, start_bytes), .sealed = start_bytes } }));
    var raw: input.Raw = .{ .frame = .{ .origin = .host, .header = header(.request, 1, 1, start_bytes), .sealed = start_bytes } };
    raw.frame.header.version = 2;
    try testing.expectError(error.VersionUnsupported, input.validate(&raw));
    // A frame whose checksum fails never gets sealed.
    var bad_crc = header(.request, 1, 1, start_bytes);
    bad_crc.body_crc +%= 1;
    const scratch = try testing.allocator.create(api.Request);
    defer testing.allocator.destroy(scratch);
    var sealed_buf: [1024]u8 = undefined;
    try testing.expectError(error.CrcMismatch, api.seal(&secret_key, bad_crc, start_bytes, &sealed_buf, scratch));
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = header(.register, 1, 0, ""), .sealed = "" } }));

    // A length past its bound is refused before anything reads the text.
    var url = try api.Url.init("https://example.com");
    url.len = api.Url.capacity + 1;
    try testing.expectError(error.InvalidInput, input.validate(&.{ .observation = .{ .link_requested = .{ .computer = ids.make(ids.ComputerId, 1), .url = url, .callback_port = null } } }));
    var body: input.Body = .{ .request = .{
        .origin = .host,
        .history = h.state.history,
        .session = ids.make(ids.SessionId, 1),
        .number = 1,
        .content_hash = @splat(0),
        .call = .{ .computers_setup = .{ .name = try api.Name.init("main"), .network_mode = .open } },
    } };
    body.request.call.computers_setup.name.len = 999;
    try testing.expectError(error.InvalidInput, input.fromLog(&body));
}

// ---------------------------------------------------------------------------------------------
// Round 2: races with a drop, rollback of a client's view, the log
// ---------------------------------------------------------------------------------------------

/// Main with a checkpoint, and a stopped fork of it.
fn withFork(h: *Harness) !struct { session: ids.SessionId, main: ids.ComputerId, fork: ids.ComputerId, next: u64 } {
    const m = try withMain(h);
    _ = try acceptedOf(try h.call(m.session, 2, .{ .checkpoints = .{ .create = .{ .computer = m.main, .label = null } } }));
    try h.driverOk();
    const fork = (try acceptedOf(try h.call(m.session, 3, .{ .checkpoints = .{ .fork = .{
        .computer = m.main,
        .checkpoint = ids.make(ids.CheckpointId, 1),
        .name = try api.Name.init("fork"),
    } } }))).computer.?;
    try h.driverOk();
    return .{ .session = m.session, .main = m.main, .fork = fork, .next = 4 };
}

test "a computer being forked from is not dropped" {
    var h = try Harness.init();
    defer h.deinit();
    const f = try withFork(&h);
    // A second fork is made from the first one; while it is under way, its source stays.
    _ = try acceptedOf(try h.call(f.session, f.next, .{ .checkpoints = .{ .fork = .{
        .computer = f.fork,
        .checkpoint = ids.make(ids.CheckpointId, 1),
        .name = try api.Name.init("grandchild"),
    } } }));
    const making = h.lastEffect();
    try testing.expectEqual(refused(.operation_under_way), try h.call(f.session, f.next + 1, .{ .computers = .{ .drop = .{ .computer = f.fork } } }));
    try h.finish(making, .ok);
    _ = try acceptedOf(try h.call(f.session, f.next + 2, .{ .computers = .{ .drop = .{ .computer = f.fork } } }));
    try h.follow();
}

test "nothing new starts on a computer being dropped" {
    var h = try Harness.init();
    defer h.deinit();
    const f = try withFork(&h);
    _ = try acceptedOf(try h.call(f.session, f.next, .{ .computers = .{ .drop = .{ .computer = f.fork } } }));
    const dropping = h.lastEffect();
    var n = f.next + 1;
    const calls = [_]api.Call{
        .{ .checkpoints = .{ .fork = .{ .computer = f.fork, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.Name.init("late") } } },
        try hostCall(.allow, f.fork, "pypi.org"),
        try hostCall(.revoke, f.fork, "pypi.org"),
        .{ .network = .{ .set_mode = .{ .computer = f.fork, .mode = .open } } },
        .{ .checkpoints = .{ .create = .{ .computer = f.fork, .label = null } } },
        .{ .checkpoints = .{ .restore = .{ .computer = f.fork, .checkpoint = ids.make(ids.CheckpointId, 1) } } },
        .{ .ports = .{ .open = .{ .computer = f.fork, .guest_port = 3000, .kind = .oneshot_callback } } },
    };
    for (calls) |c| {
        try testing.expectEqual(refused(.operation_under_way), try h.call(f.session, n, c));
        n += 1;
    }
    try h.run(.{ .observation = .{ .link_requested = .{ .computer = f.fork, .url = try api.Url.init("https://example.com"), .callback_port = null } } });
    try testing.expectEqual(refused(.operation_under_way), try h.call(f.session, n, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    try h.finish(dropping, .ok);
    try testing.expectEqual(@as(u16, 1), h.state.computers.len);
    try h.follow();
}

test "an input whose last event fails leaves the client's view as it was" {
    var h = try Harness.init();
    defer h.deinit();
    const before = projection.digest(h.follower.view());
    const seq = ids.raw(h.follower.view().seq);
    const added: api.EventRecord = .{
        .seq = ids.make(ids.EventSeq, seq + 1),
        .ends_input = false,
        .event = .{ .secret_added = .{ .secret = ids.make(ids.SecretId, 1), .name = try api.SecretName.init("s") } },
    };
    // The host is said to belong to a secret the client never saw.
    const broken: api.EventRecord = .{
        .seq = ids.make(ids.EventSeq, seq + 2),
        .ends_input = true,
        .event = .{ .secret_host = .{ .secret = ids.make(ids.SecretId, 9), .host = try api.Host.init("pypi.org") } },
    };
    try h.follower.receive(h.state.history, &added);
    try testing.expectError(error.UnknownRow, h.follower.receive(h.state.history, &broken));
    try testing.expectEqualSlices(u8, &before, &projection.digest(h.follower.view()));
    try testing.expectEqual(@as(u16, 0), h.follower.view().secrets.len);
}

test "a log slot of a newer save, or one that does not read, is damage" {
    var h = try Harness.init();
    defer h.deinit();
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    const save1 = try testing.allocator.dupe(u8, try codec.encodeState(h.state, 1, saved_buf));
    defer testing.allocator.free(save1);

    const register: input.Raw = .{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } };
    var log: Log = .{};
    try log.write(&h, 1, register);
    // A slot of save 2 where the log of save 1 ends: the saved state is older than its log.
    var newer: Log = .{};
    try newer.write(&h, 2, register);
    const with_newer = [_][]const u8{ log.used[0], newer.used[0] };
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save1, &with_newer));
    const only_newer = [_][]const u8{newer.used[0]};
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save1, &only_newer));

    // A slot of an older history past the end reads, or is damage.
    var other: Log = .{};
    h.state.init(ids.make(ids.HistoryId, 3));
    try other.write(&h, 1, register);
    const with_other = [_][]const u8{ log.used[0], other.used[0] };
    _ = try codec.replay(.none, back, save1, &with_other);
    var unreadable = other.slots[0];
    unreadable[codec.slot_header_size] = 0xee;
    codec.resealSlot(unreadable[0..other.used[0].len]);
    const with_unreadable = [_][]const u8{ log.used[0], unreadable[0..other.used[0].len] };
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save1, &with_unreadable));
}
