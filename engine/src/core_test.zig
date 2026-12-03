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

    /// Applies one input, and holds the state it leaves to every invariant.
    fn run(h: *Harness, raw: input.Raw) !void {
        const in = try input.validate(&raw);
        const before = core.invariants.marksOf(h.state);
        try core.apply(h.state, &in, &h.out);
        try h.state.check();
        try core.invariants.checkFollows(&before, h.state);
    }

    fn register(h: *Harness) !ids.SessionId {
        try h.run(.{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } });
        return switch (h.out.answer.?) {
            .registered => |id| id,
            .reply => error.TestUnexpectedResult,
        };
    }

    fn call(h: *Harness, session: ids.SessionId, number: u64, c: api.MutationCall) !api.Reply {
        return h.callAs(.host, h.state.history, session, number, c);
    }

    fn callAs(h: *Harness, origin: api.CallerOrigin, history: ids.HistoryId, session: ids.SessionId, number: u64, c: api.MutationCall) !api.Reply {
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
        try fresh.check();
        try h.follower.view().check();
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

fn setupCall(name: []const u8) !api.MutationCall {
    return .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init(name), .network_mode = .limited } } };
}

fn hostCall(comptime action: enum { allow, revoke }, computer: ids.ComputerId, host: []const u8) !api.MutationCall {
    const change: api.HostChange = .{ .computer = computer, .host = try api.Host.init(host) };
    return .{ .network = switch (action) {
        .allow => .{ .allow_host = change },
        .revoke => .{ .revoke_host = change },
    } };
}

fn secretAdd(name: []const u8, host: []const u8, value: []const u8) !api.MutationCall {
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init(host));
    return .{ .secrets = .{ .add = .{
        .name = try api.SecretName.init(name),
        .allowed_hosts = hosts,
        .value = try api.SecretValue.init(value),
    } } };
}

/// A harness with a session and one computer set up.
fn withComputer(h: *Harness) !struct { session: ids.SessionId, base: ids.ComputerId, next: u64 } {
    const s = try h.register();
    const base = (try acceptedOf(try h.call(s, 1, try setupCall("main")))).computer.computer;
    try h.driverOk();
    return .{ .session = s, .base = base, .next = 2 };
}

/// A computer set up and started: its helper is of generation 1, and programs inside it may ask
/// for links.
fn withRunning(h: *Harness) !struct { session: ids.SessionId, base: ids.ComputerId, next: u64 } {
    const m = try withComputer(h);
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.driverOk();
    return .{ .session = m.session, .base = m.base, .next = m.next + 1 };
}

/// A link a program inside `computer`'s helper of generation 1 asked to open.
fn asked(computer: ids.ComputerId, url: []const u8) !input.Raw {
    return .{ .observation = .{ .link_requested = .{ .computer = computer, .helper_gen = 1, .url = try api.Url.init(url) } } };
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
    const base = first.computer.computer;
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
    const start: api.MutationCall = .{ .computers = .{ .start = .{ .computer = base } } };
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
    const m = try withComputer(&h);
    const start: api.MutationCall = .{ .computers = .{ .start = .{ .computer = m.base } } };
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
    try testing.expectEqualStrings("github", added.secret.name.slice());
    try testing.expectEqual(@as(u16, 1), added.secret.allowed_hosts.len);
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
    const m = try withRunning(&h);
    const s = m.session;

    const added = try acceptedOf(try h.call(s, 3, try secretAdd("github", "api.github.com", "ghp_secret_value")));
    const attached = try acceptedOf(try h.call(s, 4, .{ .secrets = .{ .attach = .{
        .secret = added.secret.secret,
        .computer = m.base,
        .env_var = try api.EnvVar.init("GITHUB_TOKEN"),
    } } }));
    try testing.expectEqualStrings("silo-secret-1", attached.attachment.placeholder.slice());
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 5, try hostCall(.allow, m.base, "pypi.org")));
    try h.driverOk();
    try h.follow();
    try testing.expectEqual(@as(u16, 1), h.state.attachments.len);
    try testing.expectEqual(@as(u16, 1), h.state.computers.items[0].hosts.len);
    // Each change took the next policy number, and the helper confirmed both.
    try testing.expectEqual(@as(u64, 2), h.state.computers.items[0].policy_epoch);
    try testing.expectEqual(@as(u64, 2), h.state.computers.items[0].acked_epoch);

    // The callback port is read from the link's own `redirect_uri`.
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:50946/callback"));
    const link = h.state.links.items[0].id;
    try testing.expectEqual(@as(?u16, 50946), h.state.links.items[0].callback_port);
    const approved = try acceptedOf(try h.call(s, 6, .{ .links = .{ .approve = .{ .link = link } } }));
    // The browser comes back to the port of the `redirect_uri`, on your Mac.
    try testing.expectEqual(@as(u16, 50946), approved.link_callback.host_port);
    try testing.expectEqual(@as(u16, 50946), h.state.ports.items[0].guest_port);
    // The port is bound first; the link is opened only once it is.
    switch (h.lastEffect().effect) {
        .open_port => {},
        else => return error.TestUnexpectedResult,
    }
    try h.driverOk();
    switch (h.lastEffect().effect) {
        .open_link => {},
        else => return error.TestUnexpectedResult,
    }
    try h.driverOk();
    try h.follow();
    try h.run(.{ .observation = .{ .port_finished = .{ .port = approved.link_callback.port } } });
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expectEqual(refused(.not_supported_in_mvp), try h.call(s, 7, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 3000, .kind = .forward } } }));

    // A link left unanswered expires with the clock, which the core asks for.
    try h.run(try asked(m.base, "https://example.com"));
    try testing.expectEqual(@as(?u64, limits.link_ttl_ns), h.out.deadline_awake_ns);
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns + 1 } });
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try h.follow();
}

test "a callback port that cannot be bound is bound again until its link's time passes" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A8085%2Fcb"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const first = h.lastEffect();
    try h.finish(first, .{ .failed = .port_busy });
    // The same operation binds again once its wait passed, with an effect of its own: the first
    // answer no longer finds anything.
    try testing.expectEqual(@as(usize, 0), h.out.effects.len);
    try tickToDeadline(&h);
    const again = h.lastEffect();
    try testing.expect(again.id != first.id and again.op == first.op);
    try testing.expectEqual(@as(u16, 1), h.state.operations.len);
    try h.finish(first, .ok);
    try testing.expectEqual(@as(u16, 1), h.state.operations.len);
    // Once the link's time passed, a failed bind ends the operation and the port.
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns } });
    try h.finish(again, .{ .failed = .port_busy });
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "a stop cancels its computer's links and closes its ports; an old helper's word is not heard" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://example.com/a"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 8085, .kind = .oneshot_callback } } }));
    try h.driverOk();
    try testing.expectEqual(@as(u16, 1), h.state.links.len);
    try testing.expectEqual(@as(u16, 1), h.state.ports.len);
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.driverOk();
    // A link asked by the helper of the run that ended is not kept, nor one of a stopped computer.
    try h.run(try asked(m.base, "https://example.com/b"));
    try testing.expect(!h.out.changed);
    _ = try acceptedOf(try h.call(m.session, m.next + 2, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.driverOk();
    try testing.expectEqual(@as(u32, 2), h.state.computers.items[0].helper_gen);
    try h.run(try asked(m.base, "https://example.com/c"));
    try testing.expect(!h.out.changed);
    // The exit of the first helper says nothing of the second.
    try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
    try testing.expect(!h.out.changed);
    try testing.expectEqual(api.ComputerState.running, h.state.computers.items[0].state);
    // The second's exit stops the computer.
    try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 2 } } });
    try testing.expectEqual(api.ComputerState.stopped, h.state.computers.items[0].state);
    try h.follow();
}

test "a start that gave up leaves the computer not observed until its helper is seen gone" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.finish(h.lastEffect(), .gave_up);
    try testing.expectEqual(api.ComputerState.not_observed, h.state.computers.items[0].state);
    // Nothing is launched beside a helper that may live, and nothing reads its disk.
    try testing.expectEqual(refused(.invalid_state), try h.call(m.session, m.next + 1, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try testing.expectEqual(refused(.invalid_state), try h.call(m.session, m.next + 2, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try testing.expectEqual(refused(.computer_running), try h.call(m.session, m.next + 3, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
    try testing.expectEqual(api.ComputerState.stopped, h.state.computers.items[0].state);
    try h.follow();
}

test "a narrowing is in force from its call, and a failed driver never undoes it" {
    var h = try Harness.init();
    defer h.deinit();
    // A helper runs: a narrowing is asked of it until it applies it.
    const m = try withRunning(&h);
    const s = m.session;
    _ = try acceptedOf(try h.call(s, 3, try hostCall(.allow, m.base, "pypi.org")));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 4, try hostCall(.revoke, m.base, "pypi.org")));
    try testing.expectEqual(@as(u16, 0), h.state.computers.items[0].hosts.len);
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 0), h.state.computers.items[0].hosts.len);
    // The helper has not confirmed it, and it is asked again.
    try testing.expectEqual(@as(u64, 2), h.state.computers.items[0].policy_epoch);
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    try tickToDeadline(&h);
    try h.driverOk();
    try testing.expectEqual(@as(u64, 2), h.state.computers.items[0].acked_epoch);
    _ = try acceptedOf(try h.call(s, 5, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } }));
    try testing.expectEqual(api.NetworkMode.closed, h.state.computers.items[0].network_mode);
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    try testing.expectEqual(api.NetworkMode.closed, h.state.computers.items[0].network_mode);
    try tickToDeadline(&h);
    try h.driverOk();
    // A widening is in force only once the helper applied it.
    _ = try acceptedOf(try h.call(s, 6, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .open } } }));
    try testing.expectEqual(api.NetworkMode.closed, h.state.computers.items[0].network_mode);
    try h.driverOk();
    try testing.expectEqual(api.NetworkMode.open, h.state.computers.items[0].network_mode);
    try testing.expectEqual(@as(u64, 4), h.state.computers.items[0].acked_epoch);
    try h.follow();
}

test "a secret is deleted once every helper that held it wiped it, asked again until then" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    const added = try acceptedOf(try h.call(s, 3, try secretAdd("github", "api.github.com", "ghp_secret_value")));
    try testing.expectEqual(api.secretValueDigest(&secret_key, "ghp_secret_value"), h.state.secret_digests.items[0].value_digest);
    _ = try acceptedOf(try h.call(s, 4, .{ .secrets = .{ .attach = .{ .secret = added.secret.secret, .computer = m.base, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 5, .{ .secrets = .{ .delete = .{ .secret = added.secret.secret } } }));
    const first = h.lastEffect();
    try testing.expectEqual(@as(usize, 1), first.effect.delete_secret.holders.len);
    try h.finish(first, .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 1), h.state.secrets.len);
    try tickToDeadline(&h);
    try testing.expect(h.lastEffect().id != first.id);
    try h.driverOk();
    try testing.expectEqual(@as(u16, 0), h.state.secrets.len);
    try testing.expectEqual(@as(u16, 0), h.state.secret_digests.len);
    try testing.expectEqual(@as(u16, 0), h.state.attachments.len);
    try h.follow();
}

test "a restore and a drop each take a checkpoint first, and swap or drop only once it is taken" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    const cp = (try acceptedOf(try h.call(s, 2, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }))).checkpoint.checkpoint;
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 3, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = cp } } }));
    const save = h.lastEffect();
    try testing.expectEqual(api.CheckpointTrigger.before_restore, save.effect.create_checkpoint.trigger);
    // Nothing is forked of a computer being restored.
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, 4, .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = save.effect.create_checkpoint.checkpoint, .name = try api.ComputerName.init("early") } } }));
    try h.finish(save, .ok);
    try testing.expectEqual(@as(?ids.CheckpointId, save.effect.create_checkpoint.checkpoint), h.state.computers.items[0].last_checkpoint);
    const swap = h.lastEffect();
    try testing.expectEqual(save.effect.create_checkpoint.checkpoint, swap.effect.restore_checkpoint.save);
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, cp), h.state.computers.items[0].last_checkpoint);
    try testing.expectEqual(api.ComputerState.stopped, h.state.computers.items[0].state);

    // A save that cannot be taken ends the restore, and nothing is swapped.
    _ = try acceptedOf(try h.call(s, 5, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = cp } } }));
    try h.finish(h.lastEffect(), .{ .failed = .disk_too_small });
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    try testing.expectEqual(@as(?ids.CheckpointId, cp), h.state.computers.items[0].last_checkpoint);

    _ = try acceptedOf(try h.call(s, 6, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    try testing.expectEqual(api.CheckpointTrigger.before_drop, h.lastEffect().effect.create_checkpoint.trigger);
    try h.driverOk();
    switch (h.lastEffect().effect) {
        .drop_computer => {},
        else => return error.TestUnexpectedResult,
    }
    try h.driverOk();
    try testing.expectEqual(@as(u16, 0), h.state.computers.len);
    try h.follow();
}

test "a callback port is held by one computer of your Mac at a time" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    _ = try acceptedOf(try h.call(m.session, 3, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    const fork = (try acceptedOf(try h.call(m.session, 4, .{ .checkpoints = .{ .fork = .{
        .computer = m.base,
        .checkpoint = ids.make(ids.CheckpointId, 1),
        .name = try api.ComputerName.init("fork"),
    } } }))).computer.computer;
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, 5, .{ .computers = .{ .start = .{ .computer = fork } } }));
    try h.driverOk();
    for ([_]ids.ComputerId{ m.base, fork }) |c| {
        try h.run(try asked(c, "https://accounts.example.com/auth?redirect_uri=http://localhost:50946/cb"));
    }
    _ = try acceptedOf(try h.call(m.session, 6, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    try testing.expectEqual(refused(.port_busy), try h.call(m.session, 7, .{ .links = .{ .approve = .{ .link = h.state.links.items[1].id } } }));
}

test "a one-shot port that finishes before its opening is answered closes" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const opened = try acceptedOf(try h.call(m.session, 3, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 8085, .kind = .oneshot_callback } } }));
    const open_effect = h.lastEffect();
    try h.run(.{ .observation = .{ .port_finished = .{ .port = opened.port.port } } });
    try testing.expect(h.out.changed);
    try h.finish(open_effect, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();

    // During a close, a finished port that fails to close still closes.
    const again = try acceptedOf(try h.call(m.session, 4, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 8085, .kind = .oneshot_callback } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, 5, .{ .ports = .{ .close = .{ .port = again.port.port } } }));
    const close_effect = h.lastEffect();
    try h.run(.{ .observation = .{ .port_finished = .{ .port = again.port.port } } });
    try h.finish(close_effect, .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "effects under way on the same thing are refused, and their room is kept" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    var n: u64 = 2;

    _ = try acceptedOf(try h.call(s, n, try hostCall(.allow, m.base, "pypi.org")));
    n += 1;
    const allow_effect = h.lastEffect();
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, try hostCall(.revoke, m.base, "pypi.org")));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, try hostCall(.allow, m.base, "pypi.org")));
    n += 1;
    _ = try acceptedOf(try h.call(s, n, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } }));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .open } } }));
    n += 1;

    // A fork with something under way is not dropped.
    _ = try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    n += 1;
    try h.driverOk();
    const fork = (try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.ComputerName.init("f") } } }))).computer.computer;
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
    const secret = (try acceptedOf(try h.call(s, n, try secretAdd("token", "api.github.com", "v")))).secret.secret;
    n += 1;
    const attach: api.MutationCall = .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.base, .env_var = try api.EnvVar.init("TOKEN") } } };
    _ = try acceptedOf(try h.call(s, n, attach));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .secrets = .{ .detach = .{ .secret = secret, .computer = m.base } } }));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .secrets = .{ .delete = .{ .secret = secret } } }));
    n += 1;
    const other = (try acceptedOf(try h.call(s, n, try secretAdd("other", "pypi.org", "v")))).secret.secret;
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .secrets = .{ .attach = .{ .secret = other, .computer = m.base, .env_var = try api.EnvVar.init("TOKEN") } } }));
    n += 1;

    // The first allow still completes into its kept room.
    try h.finish(allow_effect, .ok);
    try testing.expectEqual(@as(u16, 1), h.state.computers.items[0].hosts.len);
    try h.follow();
}

test "hosts being allowed count against the table before the driver answers" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    var n: u64 = 2;
    var name: [16]u8 = undefined;
    // Some allows are left under way at the end, as many as the table of operations takes
    // beside one more: the last refusal is then for want of room for a host, not an operation.
    const under_way: usize = @min(limits.operations - 1, 8);
    for (0..limits.allowed_hosts_per_computer) |i| {
        _ = try acceptedOf(try h.call(m.session, n, try hostCall(.allow, m.base, try std.fmt.bufPrint(&name, "h{d}.example.com", .{i}))));
        n += 1;
        if (i < limits.allowed_hosts_per_computer - under_way) try h.driverOk();
    }
    try testing.expectEqual(@as(u16, under_way), h.state.operations.len);
    try testing.expect(!h.state.operations.isFull());
    try testing.expectEqual(refused(.table_full), try h.call(m.session, n, try hostCall(.allow, m.base, "one-more.example.com")));
    // Every allow completes: room was kept for each.
    while (h.state.operations.len > 0) try h.finish(h.state.operations.items[0].effectRow(), .ok);
    try testing.expectEqual(@as(u16, limits.allowed_hosts_per_computer), h.state.computers.items[0].hosts.len);
    try h.follow();
}

test "a checkpoint that failed or is still being made is never restored or forked" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const cp = (try acceptedOf(try h.call(m.session, 2, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }))).checkpoint.checkpoint;
    const create = h.lastEffect();
    try testing.expectEqual(refused(.unknown_checkpoint), try h.call(m.session, 3, .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = cp, .name = try api.ComputerName.init("f") } } }));
    try h.finish(create, .{ .failed = .disk_too_small });
    // The failure carries its name.
    const record = h.state.ring.get(h.state.ring.last).?;
    try testing.expectEqualDeep(api.OperationOutcome{ .failed = .disk_too_small }, record.event.operation_finished.outcome);
    try testing.expectEqual(refused(.unknown_checkpoint), try h.call(m.session, 4, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = cp } } }));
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
    try testing.expectEqual(@as(u64, 3), h.out.events.?.last - h.out.events.?.first);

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
    // Each computer has its share of pending links: enough computers run to fill the table.
    const s = try h.register();
    var n: u64 = 1;
    for (0..(limits.links + limits.links_per_computer - 1) / limits.links_per_computer) |i| {
        var name_buf: [8]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "c{d}", .{i});
        const c = (try acceptedOf(try h.call(s, n, try setupCall(name)))).computer.computer;
        try h.driverOk();
        _ = try acceptedOf(try h.call(s, n + 1, .{ .computers = .{ .start = .{ .computer = c } } }));
        try h.driverOk();
        n += 2;
        for (0..limits.links_per_computer) |_| try h.run(try asked(c, "https://example.com"));
    }
    try testing.expectEqual(@as(u16, limits.links), h.state.links.len);
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns } });
    try testing.expectEqual(@as(u64, limits.link_expiries_per_tick), h.out.events.?.last - h.out.events.?.first + 1);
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

    // Format 3, with its checksum made: refused by name, never dropped as a tail.
    var newer = log.slots[0];
    std.mem.writeInt(u16, newer[32..34], 3, .little);
    codec.resealSlot(newer[0..slot.len]);
    var body: input.Body = undefined;
    try testing.expectError(error.VersionUnsupported, codec.decodeSlot(newer[0..slot.len], &body));
    try testing.expectError(error.VersionUnsupported, codec.replay(.none, back, saved, &.{newer[0..slot.len]}));
    // Format 3 without its checksum: damage.
    newer = log.slots[0];
    std.mem.writeInt(u16, newer[32..34], 3, .little);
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
    // A state is saved as format 6, and a slot as format 2: each has its own version.
    try testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, state_copy[8..10], .little));
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, log.slots[0][32..34], .little));
    // Format 7, without and then with its checksum made.
    std.mem.writeInt(u16, state_copy[8..10], 7, .little);
    try testing.expectError(error.StateDamaged, codec.decodeState(state_copy, back));
    codec.resealState(state_copy);
    try testing.expectError(error.VersionUnsupported, codec.decodeState(state_copy, back));
    // Formats 1 to 4, the layouts of before: refused by name, never read as damage. Format 2
    // held a role on each computer, format 3 events that did not name their computer, and
    // format 4 no helper generation, policy number or secret digest.
    for ([_]u16{ 1, 2, 3, 4, 5 }) |older| {
        std.mem.writeInt(u16, state_copy[8..10], older, .little);
        codec.resealState(state_copy);
        try testing.expectError(error.VersionUnsupported, codec.decodeState(state_copy, back));
        try testing.expectError(error.VersionUnsupported, codec.replay(.none, back, state_copy, &.{}));
    }
    std.mem.writeInt(u16, state_copy[8..10], 6, .little);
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

test "AUDIT-A: an address written in hex, in octal or in fewer parts is refused as a host" {
    // Most read, by `inet_aton` and the resolvers built on it, as a loopback, private or
    // link-local address, the cloud's metadata service among them; `8.8.8.0x8` reads as a public
    // address in another spelling. `a.0x1` and `example.1e` are no address `inet_aton` reads, and
    // are refused only because their last label starts with a digit.
    for ([_][]const u8{
        "0x7f.0x0.0x0.0x1", "0x7f000001",        "0x7f.0x1",            "0177.0.0.0x1",
        "0xa.0x0.0x0.0x1",  "0xc0.0xa8.0x1.0x1", "0xa9.0xfe.0xa9.0xfe", "0xa9fea9fe",
        "8.8.8.0x8",        "a.0x1",             "example.1e",
    }) |host| {
        if (input.validHost(host)) {
            std.debug.print("taken as a host: {s}\n", .{host});
            return error.TestUnexpectedResult;
        }
    }
    // A name whose other labels start with a digit is still a name.
    for ([_][]const u8{ "1password.com", "0x.example.com", "123.example.org", "a.b1" }) |host| {
        try testing.expect(input.validHost(host));
    }
}

test "CLI-AUDIT-4: a name of one label and an address no one reaches from the internet are refused as a host" {
    // A name of one label is found by the Mac's own search domains and hosts file, never by a
    // public resolver: `ip6-localhost` and `ip6-loopback` are loopback in a Linux hosts file,
    // `broadcasthost` is 255.255.255.255 in the Mac's, and a Mac's own name is one label.
    // The addresses are those IANA's special-purpose registry says are not reachable from the
    // internet, beyond the ranges refused already: IETF protocol assignments, the three
    // documentation ranges, and the benchmarking range, which proxies on a Mac use for the
    // addresses they make up.
    for ([_][]const u8{
        "ip6-localhost", "ip6-loopback", "broadcasthost",  "router",       "polarzero-mbp",
        "192.0.0.8",     "192.0.2.1",    "198.18.0.1",     "198.19.255.1", "198.51.100.7",
        "203.0.113.9",   "192.0.0.170",  "198.18.255.255",
    }) |host| {
        if (input.validHost(host)) {
            std.debug.print("taken as a host: {s}\n", .{host});
            return error.TestUnexpectedResult;
        }
    }
    // Their neighbours are public.
    for ([_][]const u8{ "192.0.1.1", "192.0.3.1", "198.17.255.1", "198.20.0.1", "198.51.99.1", "203.0.112.1", "203.0.114.1", "a.b" }) |host| {
        try testing.expect(input.validHost(host));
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
    // A read never reads as a request, whatever frame carries it.
    const read: api.Read = .{ .history = h.state.history, .call = .{ .computers = .list } };
    const read_bytes = try api.encodeToBuffer(api.Read, &read, &buf);
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = header(.request, 1, 1, read_bytes), .sealed = read_bytes } }));

    try testing.expectError(error.InvalidHost, h.callAs(.host, h.state.history, ids.make(ids.SessionId, 1), 1, try hostCall(.allow, ids.make(ids.ComputerId, 1), "127.0.0.1")));
    try testing.expectEqual(api.ErrorCode.invalid_host, input.refusal(error.InvalidHost));

    const start: api.Request = .{ .history = h.state.history, .call = .{ .computers = .{ .start = .{ .computer = ids.make(ids.ComputerId, 1) } } } };
    const start_bytes = try api.encodeToBuffer(api.Request, &start, &buf);
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = header(.request, 1, 0, start_bytes), .sealed = start_bytes } }));
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = header(.request, 0, 1, start_bytes), .sealed = start_bytes } }));
    var raw: input.Raw = .{ .frame = .{ .origin = .host, .header = header(.request, 1, 1, start_bytes), .sealed = start_bytes } };
    for ([_]u16{ 1, 2, 4 }) |other| {
        raw.frame.header.version = other;
        try testing.expectError(error.VersionUnsupported, input.validate(&raw));
    }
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
    try testing.expectError(error.InvalidInput, input.validate(&.{ .observation = .{ .link_requested = .{ .computer = ids.make(ids.ComputerId, 1), .helper_gen = 1, .url = url } } }));
    var body: input.Body = .{ .request = .{
        .origin = .host,
        .history = h.state.history,
        .session = ids.make(ids.SessionId, 1),
        .number = 1,
        .content_hash = @splat(0),
        .call = .{ .computers_setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .open } },
    } };
    body.request.call.computers_setup.name.len = 999;
    try testing.expectError(error.InvalidInput, input.fromLog(&body));
}

// ---------------------------------------------------------------------------------------------
// Round 2: races with a drop, rollback of a client's view, the log
// ---------------------------------------------------------------------------------------------

/// The base computer with a checkpoint, and a stopped fork of it.
fn withFork(h: *Harness) !struct { session: ids.SessionId, base: ids.ComputerId, fork: ids.ComputerId, next: u64 } {
    const m = try withComputer(h);
    _ = try acceptedOf(try h.call(m.session, 2, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    const fork = (try acceptedOf(try h.call(m.session, 3, .{ .checkpoints = .{ .fork = .{
        .computer = m.base,
        .checkpoint = ids.make(ids.CheckpointId, 1),
        .name = try api.ComputerName.init("fork"),
    } } }))).computer.computer;
    try h.driverOk();
    return .{ .session = m.session, .base = m.base, .fork = fork, .next = 4 };
}

test "a computer being forked from is not dropped" {
    var h = try Harness.init();
    defer h.deinit();
    const f = try withFork(&h);
    // A second fork is made from the first one; while it is under way, its source stays.
    _ = try acceptedOf(try h.call(f.session, f.next, .{ .checkpoints = .{ .fork = .{
        .computer = f.fork,
        .checkpoint = ids.make(ids.CheckpointId, 1),
        .name = try api.ComputerName.init("grandchild"),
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
    const saving = h.lastEffect();
    var n = f.next + 1;
    const calls = [_]api.MutationCall{
        .{ .checkpoints = .{ .fork = .{ .computer = f.fork, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.ComputerName.init("late") } } },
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
    // A link it asks to open is not kept: it does not run.
    try h.run(try asked(f.fork, "https://example.com"));
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    // Its save is taken, then it is dropped.
    try h.finish(saving, .ok);
    try h.driverOk();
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

// ---------------------------------------------------------------------------------------------
// A computer being set up
// ---------------------------------------------------------------------------------------------

test "nothing starts on a computer that is still being set up" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    const base = (try acceptedOf(try h.call(s, 1, try setupCall("main")))).computer.computer;
    const setup_effect = h.lastEffect();
    try testing.expectEqual(api.ComputerState.setting_up, h.state.computers.items[0].state);

    // Every call that would start something on it is refused until its setup is answered.
    const secret = (try acceptedOf(try h.call(s, 2, try secretAdd("token", "api.github.com", "v")))).secret.secret;
    const calls = [_]api.MutationCall{
        .{ .ports = .{ .open = .{ .computer = base, .guest_port = 8080, .kind = .oneshot_callback } } },
        try hostCall(.allow, base, "pypi.org"),
        try hostCall(.revoke, base, "pypi.org"),
        .{ .network = .{ .set_mode = .{ .computer = base, .mode = .open } } },
        .{ .secrets = .{ .attach = .{ .secret = secret, .computer = base, .env_var = try api.EnvVar.init("TOKEN") } } },
        .{ .secrets = .{ .detach = .{ .secret = secret, .computer = base } } },
        .{ .checkpoints = .{ .create = .{ .computer = base, .label = null } } },
        .{ .checkpoints = .{ .restore = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1) } } },
        .{ .checkpoints = .{ .fork = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.ComputerName.init("early") } } },
        .{ .computers = .{ .start = .{ .computer = base } } },
    };
    var n: u64 = 3;
    for (calls) |c| {
        const reply = try h.call(s, n, c);
        n += 1;
        if (!std.meta.eql(reply, refused(.operation_under_way))) {
            std.debug.print("not refused on a computer being set up: {s}\n", .{@tagName(c)});
            return error.TestUnexpectedResult;
        }
    }
    // Nor is it dropped while it is being made.
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .computers = .{ .drop = .{ .computer = base } } }));
    n += 1;
    // A link it asks to open is not kept: no helper of it runs yet.
    try h.run(.{ .observation = .{ .link_requested = .{ .computer = base, .helper_gen = 0, .url = try api.Url.init("https://example.com/?redirect_uri=http://localhost:8085") } } });
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expectEqual(@as(u16, 1), h.state.operations.len);

    // The setup fails: the computer goes with its link, and nothing is left under way for it.
    try h.finish(setup_effect, .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 0), h.state.computers.len);
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    try h.follow();
}

// ---------------------------------------------------------------------------------------------
// Controls: every cell of the table
// ---------------------------------------------------------------------------------------------

const moves = core.moves;

/// What a control does to a computer in one state, written out by hand: the table is held
/// against it, cell by cell.
fn expectedStep(control: moves.Control, state: api.ComputerState) moves.Step {
    const invalid: moves.Step = .{ .refused = .invalid_state };
    switch (control) {
        .start => return if (state == .stopped) .{ .moves = .{ .during = .starting, .done = .{ .state = .running } } } else invalid,
        .stop => return if (state == .running or state == .paused or state == .not_observed) .{ .moves = .{ .during = .stopping, .done = .{ .state = .stopped } } } else invalid,
        .pause => return if (state == .running) .{ .moves = .{ .during = .pausing, .done = .{ .state = .paused } } } else invalid,
        .@"resume" => return if (state == .paused) .{ .moves = .{ .during = .resuming, .done = .{ .state = .running } } } else invalid,
        .drop => {
            if (state == .stopped) return .{ .moves = .{ .during = .dropping, .done = .removed } };
            if (state == .running or state == .paused or state == .not_observed) return .{ .refused = .computer_running };
            return invalid;
        },
    }
}

/// How a computer came to be: every computer is a peer, and the table holds of both alike.
const Origin = enum { set_up, forked };

/// A harness with a computer of `origin` brought to `state` by the calls a caller would make,
/// the last of them left under way when the state is one between two others.
const Brought = struct { h: Harness, session: ids.SessionId, computer: ids.ComputerId, next: u64, held: bool };

fn bring(origin: Origin, state: api.ComputerState) !Brought {
    var h = try Harness.init();
    errdefer h.deinit();
    const s = try h.register();
    var n: u64 = 1;
    const base = (try acceptedOf(try h.call(s, n, try setupCall("main")))).computer.computer;
    n += 1;
    var computer = base;
    switch (origin) {
        .set_up => if (state == .setting_up) return .{ .h = h, .session = s, .computer = computer, .next = n, .held = true },
        .forked => {
            try h.driverOk();
            _ = try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .create = .{ .computer = base, .label = null } } }));
            n += 1;
            try h.driverOk();
            computer = (try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .fork = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.ComputerName.init("fork") } } }))).computer.computer;
            n += 1;
            if (state == .setting_up) return .{ .h = h, .session = s, .computer = computer, .next = n, .held = true };
        },
    }
    try h.driverOk();
    // From stopped, the calls that lead to `state`; the last is left under way when `held`.
    const ref: api.ComputerRef = .{ .computer = computer };
    const start: api.MutationCall = .{ .computers = .{ .start = ref } };
    const stop: api.MutationCall = .{ .computers = .{ .stop = ref } };
    const pause: api.MutationCall = .{ .computers = .{ .pause = ref } };
    const unpause: api.MutationCall = .{ .computers = .{ .@"resume" = ref } };
    const drop: api.MutationCall = .{ .computers = .{ .drop = ref } };
    const restore: api.MutationCall = .{ .checkpoints = .{ .restore = .{ .computer = computer, .checkpoint = ids.make(ids.CheckpointId, 1) } } };
    const Path = struct { calls: []const api.MutationCall, held: bool };
    const path: Path = switch (state) {
        .setting_up => unreachable,
        .stopped => .{ .calls = &.{}, .held = false },
        .starting => .{ .calls = &.{start}, .held = true },
        .running => .{ .calls = &.{start}, .held = false },
        .stopping => .{ .calls = &.{ start, stop }, .held = true },
        .pausing => .{ .calls = &.{ start, pause }, .held = true },
        .paused => .{ .calls = &.{ start, pause }, .held = false },
        .resuming => .{ .calls = &.{ start, pause, unpause }, .held = true },
        .dropping => .{ .calls = &.{drop}, .held = true },
        // A computer set up from nothing has no checkpoint until one is taken of it.
        // A start that gave up.
        .not_observed => .{ .calls = &.{start}, .held = true },
        .restoring => blk: {
            if (origin == .set_up) {
                _ = try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .create = .{ .computer = base, .label = null } } }));
                n += 1;
                try h.driverOk();
            }
            break :blk .{ .calls = &.{restore}, .held = true };
        },
    };
    for (path.calls, 0..) |c, i| {
        _ = try acceptedOf(try h.call(s, n, c));
        n += 1;
        if (!path.held or i + 1 < path.calls.len) try h.driverOk();
    }
    var held = path.held;
    if (state == .not_observed) {
        try h.finish(h.lastEffect(), .gave_up);
        held = false;
    }
    try testing.expectEqual(state, h.state.computers.items[state_index(&h, computer)].state);
    return .{ .h = h, .session = s, .computer = computer, .next = n, .held = held };
}

fn state_index(h: *const Harness, computer: ids.ComputerId) usize {
    for (h.state.computers.constSlice(), 0..) |*c, i| {
        if (c.id == computer) return i;
    }
    unreachable;
}

fn controlCall(control: moves.Control, computer: ids.ComputerId) api.MutationCall {
    const ref: api.ComputerRef = .{ .computer = computer };
    return .{ .computers = switch (control) {
        .start => .{ .start = ref },
        .stop => .{ .stop = ref },
        .pause => .{ .pause = ref },
        .@"resume" => .{ .@"resume" = ref },
        .drop => .{ .drop = ref },
    } };
}

test "every control, for a computer set up and one forked, in every state, with every outcome" {
    var moved: usize = 0;
    var cells: usize = 0;
    for (std.enums.values(moves.Control)) |control| {
        for (std.enums.values(Origin)) |origin| {
            for (std.enums.values(api.ComputerState)) |state| {
                // The table says what this hand-written copy says, for this cell.
                const expected = expectedStep(control, state);
                try testing.expectEqualDeep(expected, moves.step(control, state));
                for (std.enums.values(moves.Outcome)) |outcome| {
                    cells += 1;
                    const want_end: moves.End = switch (expected) {
                        .refused => .{ .state = state },
                        .moves => |m| switch (outcome) {
                            .done => m.done,
                            .failed => .{ .state = state },
                            // A start or a stop that gave up may leave a helper running.
                            .gave_up => if (control == .start or control == .stop) .{ .state = .not_observed } else .{ .state = state },
                        },
                    };
                    try testing.expectEqualDeep(want_end, moves.end(control, state, outcome));

                    // The core does what the cell says, from a state reached by real calls.
                    var b = try bring(origin, state);
                    defer b.h.deinit();
                    errdefer std.debug.print("{s} of a computer {s} that is {s}, driver {s}\n", .{ @tagName(control), @tagName(origin), @tagName(state), @tagName(outcome) });
                    const before = b.h.digest();
                    const reply = try b.h.call(b.session, b.next, controlCall(control, b.computer));
                    const told: api.ErrorCode = switch (expected) {
                        .moves => |m| {
                            try testing.expect(!b.held);
                            _ = try acceptedOf(reply);
                            const row = &b.h.state.computers.items[state_index(&b.h, b.computer)];
                            try testing.expectEqual(m.during, row.state);
                            const answer: core.effects.DriverOutcome = switch (outcome) {
                                .done => .ok,
                                .failed => .{ .failed = .failed },
                                .gave_up => .gave_up,
                            };
                            // A drop takes its save first: once taken, the drop itself is
                            // answered. A save that is not taken ends the drop.
                            if (control == .drop and outcome == .done) try b.h.driverOk();
                            try b.h.finish(b.h.lastEffect(), answer);
                            switch (want_end) {
                                .state => |s| try testing.expectEqual(s, b.h.state.computers.items[state_index(&b.h, b.computer)].state),
                                .removed => for (b.h.state.computers.constSlice()) |*c| try testing.expect(c.id != b.computer),
                            }
                            try testing.expectEqual(@as(u16, 0), b.h.state.operations.len);
                            try b.h.follow();
                            moved += 1;
                            continue;
                        },
                        // A computer being made or dropped answers nothing but that, and one
                        // held by an operation is told that first.
                        .refused => |code| if (state == .setting_up or state == .dropping)
                            .operation_under_way
                        else if (b.held) .operation_under_way else code,
                    };
                    try testing.expectEqual(refused(told), reply);
                    // A refused control changes nothing but the session's last reply.
                    try testing.expectEqual(state, b.h.state.computers.items[state_index(&b.h, b.computer)].state);
                    try testing.expect(!std.mem.eql(u8, &before, &b.h.digest()));
                    try b.h.follow();
                }
            }
        }
    }
    // 5 controls, 2 origins, 11 states, 3 outcomes. 14 of the 110 cells move a computer: start
    // from stopped, stop from running, paused and not observed, pause from running, resume from
    // paused and drop from stopped, each for a computer set up and one forked.
    try testing.expectEqual(@as(usize, 330), cells);
    try testing.expectEqual(@as(usize, 42), moved);
}

// ---------------------------------------------------------------------------------------------
// Forks and checkpoints
// ---------------------------------------------------------------------------------------------

test "a fork takes its source's network mode, and none of its hosts, checkpoints or operations" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    _ = try acceptedOf(try h.call(s, 2, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 3, try hostCall(.allow, m.base, "pypi.org")));
    try h.driverOk();
    const cp = (try acceptedOf(try h.call(s, 4, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }))).checkpoint.checkpoint;
    try h.driverOk();
    // The base computer is held by an operation while the fork is made.
    _ = try acceptedOf(try h.call(s, 5, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    const forked = try acceptedOf(try h.call(s, 6, .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = cp, .name = try api.ComputerName.init("fork") } } }));
    const fork = &h.state.computers.items[1];
    try testing.expectEqual(forked.computer.computer, fork.id);
    try testing.expectEqualStrings("fork", fork.name.slice());
    try testing.expectEqual(@as(?ids.ComputerId, m.base), fork.parent_computer);
    try testing.expectEqual(api.ComputerState.setting_up, fork.state);
    try testing.expectEqual(api.NetworkMode.closed, fork.network_mode);
    try testing.expectEqual(@as(?ids.CheckpointId, null), fork.last_checkpoint);
    try testing.expectEqual(@as(?ids.CheckpointId, cp), fork.parent_checkpoint);
    try testing.expectEqual(@as(?ids.OperationId, forked.computer.op), fork.op);
    try testing.expectEqual(@as(u16, 0), fork.hosts.len);
    try h.follow();
}

test "every computer is a peer: any number set up, one name each, and any dropped while its forks stay" {
    var h = try Harness.init();
    defer h.deinit();
    const f = try withFork(&h);
    var n = f.next;
    // Another computer is set up from nothing beside the first, under a name of its own.
    const second = (try acceptedOf(try h.call(f.session, n, try setupCall("second")))).computer.computer;
    n += 1;
    try h.driverOk();
    const row = &h.state.computers.items[state_index(&h, second)];
    try testing.expectEqual(@as(?ids.ComputerId, null), row.parent_computer);
    try testing.expectEqual(@as(?ids.CheckpointId, null), row.parent_checkpoint);
    // A name already taken, by a computer set up or forked, is refused.
    for ([_][]const u8{ "main", "fork", "second" }) |taken| {
        try testing.expectEqual(refused(.invalid_input), try h.call(f.session, n, try setupCall(taken)));
        n += 1;
    }
    try testing.expectEqual(@as(u16, 3), h.state.computers.len);

    // The computer the fork was made from is dropped like any other; the fork keeps naming it.
    _ = try acceptedOf(try h.call(f.session, n, .{ .computers = .{ .drop = .{ .computer = f.base } } }));
    n += 1;
    // Its save is taken, then it is dropped.
    try h.driverOk();
    try h.driverOk();
    for (h.state.computers.constSlice()) |*c| try testing.expect(c.id != f.base);
    const fork = &h.state.computers.items[state_index(&h, f.fork)];
    try testing.expectEqual(@as(?ids.ComputerId, f.base), fork.parent_computer);
    try testing.expectEqual(@as(?ids.CheckpointId, ids.make(ids.CheckpointId, 1)), fork.parent_checkpoint);
    // Its name is free again.
    _ = try acceptedOf(try h.call(f.session, n, try setupCall("main")));
    try h.driverOk();
    try h.follow();
}

/// The checkpoint the last event says its computer was at before.
fn lastParent(h: *const Harness) !?ids.CheckpointId {
    var seq = h.out.events.?.first;
    while (seq <= h.out.events.?.last) : (seq += 1) {
        switch (h.state.ring.get(seq).?.event) {
            .computer_checkpoint => |e| return e.parent,
            else => {},
        }
    }
    return error.TestUnexpectedResult;
}

test "a checkpoint's parent is the one its computer was at: after a restore, and in a fork" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    const create: api.MutationCall = .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } };
    const cp1 = (try acceptedOf(try h.call(s, 2, create))).checkpoint.checkpoint;
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, null), try lastParent(&h));
    const cp2 = (try acceptedOf(try h.call(s, 3, create))).checkpoint.checkpoint;
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, cp1), try lastParent(&h));
    // The computer goes back to the first; the next checkpoint descends from it, not from the
    // second.
    _ = try acceptedOf(try h.call(s, 4, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = cp1 } } }));
    // The restore's save descends from the second.
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, cp2), try lastParent(&h));
    const save = h.state.computers.items[0].last_checkpoint;
    try h.driverOk();
    try testing.expectEqual(save, try lastParent(&h));
    _ = try acceptedOf(try h.call(s, 5, create));
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, cp1), try lastParent(&h));
    // The first checkpoint of a fork descends from the checkpoint the fork was made from.
    const fork = (try acceptedOf(try h.call(s, 6, .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = cp2, .name = try api.ComputerName.init("fork") } } }))).computer.computer;
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 7, .{ .checkpoints = .{ .create = .{ .computer = fork, .label = null } } }));
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, cp2), try lastParent(&h));
    try h.follow();
}

test "a saved state that reads and is not one the engine could be in is refused as damaged" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    _ = try acceptedOf(try h.call(m.session, 3, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 8080, .kind = .oneshot_callback } } }));
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    _ = try codec.decodeState(try codec.encodeState(h.state, 1, saved_buf), back);

    // The port goes while the operation that opens it stays: what a port opened during a setup
    // that then failed used to leave. Its checksum is made, so only the state itself is wrong.
    h.state.ports.len = 0;
    try testing.expectError(error.RowMissing, h.state.check());
    const damaged = try codec.encodeState(h.state, 1, saved_buf);
    try testing.expectError(error.StateDamaged, codec.decodeState(damaged, back));
    try testing.expectError(error.StateDamaged, codec.replay(.none, back, damaged, &.{}));
}

// ---------------------------------------------------------------------------------------------
// A helper's exit while an operation holds its computer, policy numbers, holders of a secret,
// retries and callback ports
// ---------------------------------------------------------------------------------------------

/// The exit of `computer`'s current helper.
fn exitOf(h: *const Harness, computer: ids.ComputerId) input.Raw {
    const row = h.state.computers.items[state_index(h, computer)];
    return .{ .observation = .{ .computer_exited = .{ .computer = computer, .helper_gen = row.helper_gen } } };
}

/// Ticks the clock to when the core asked for it: an effect that waits to be asked again goes
/// out.
fn tickToDeadline(h: *Harness) !void {
    const due = h.out.deadline_awake_ns orelse return error.TestUnexpectedResult;
    try h.run(.{ .clock = .{ .awake_ns = due } });
}

fn stateOf(h: *const Harness, computer: ids.ComputerId) api.ComputerState {
    return h.state.computers.items[state_index(h, computer)].state;
}

test "a helper that exits while an operation holds its computer leaves it stopped once the operation ends" {
    const Case = enum { starting, stopping, pausing, resuming, restoring, checkpoint };
    for (std.enums.values(Case)) |case| {
        for ([_]core.effects.DriverOutcome{ .ok, .{ .failed = .failed }, .gave_up }) |answer| {
            var h = try Harness.init();
            defer h.deinit();
            errdefer std.debug.print("{s}, driver {s}\n", .{ @tagName(case), @tagName(answer) });
            const m = try withComputer(&h);
            const s = m.session;
            var n = m.next;
            if (case != .starting) {
                _ = try acceptedOf(try h.call(s, n, .{ .computers = .{ .start = .{ .computer = m.base } } }));
                n += 1;
                try h.driverOk();
            }
            if (case == .resuming or case == .restoring) {
                const call: api.MutationCall = if (case == .resuming)
                    .{ .computers = .{ .pause = .{ .computer = m.base } } }
                else
                    .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } };
                _ = try acceptedOf(try h.call(s, n, call));
                n += 1;
                try h.driverOk();
            }
            const call: api.MutationCall = switch (case) {
                .starting => .{ .computers = .{ .start = .{ .computer = m.base } } },
                .stopping => .{ .computers = .{ .stop = .{ .computer = m.base } } },
                .pausing => .{ .computers = .{ .pause = .{ .computer = m.base } } },
                .resuming => .{ .computers = .{ .@"resume" = .{ .computer = m.base } } },
                .restoring => .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } },
                .checkpoint => .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } },
            };
            _ = try acceptedOf(try h.call(s, n, call));
            // A restore's save is taken first; its swap is what is answered below.
            if (case == .restoring) try h.driverOk();
            const effect = h.lastEffect();
            // The helper that exits is the one the computer is under once the operation ends: a
            // swap that fails did not run, and leaves the one it would have replaced.
            // A swap that runs, or may have, leaves the computer under the helper it launched.
            const swap_runs = case == .restoring and answer != .failed;
            try h.run(if (swap_runs)
                .{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 2 } } }
            else
                exitOf(&h, m.base));
            try h.finish(effect, answer);
            try testing.expectEqual(@as(u16, 0), h.state.operations.len);
            try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
            try h.follow();
        }
    }
}

test "an exit of the helper a restore replaced does not stop the computer the restore started again" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    const old_exit = exitOf(&h, m.base);
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
    // The restore launches a helper of its own with its swap, asked once its save is taken.
    try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
    try h.driverOk();
    const swap = h.lastEffect();
    try testing.expectEqual(@as(u32, 2), swap.effect.restore_checkpoint.helper_gen);
    try h.run(old_exit);
    try h.finish(swap, .ok);
    try testing.expectEqual(@as(u32, 2), h.state.computers.items[0].helper_gen);
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try h.run(old_exit);
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
}

test "a policy number is confirmed only once every change before it is applied" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    _ = try acceptedOf(try h.call(s, 3, try hostCall(.allow, m.base, "pypi.org")));
    try h.driverOk();
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    // The revoke (2) is under way when the allow (3) is applied: 3 is not confirmed past 2.
    _ = try acceptedOf(try h.call(s, 4, try hostCall(.revoke, m.base, "pypi.org")));
    const revoke = h.lastEffect();
    _ = try acceptedOf(try h.call(s, 5, try hostCall(.allow, m.base, "crates.io")));
    try h.driverOk();
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    // The revoke fails: it is asked again, and the number stays below it.
    try h.finish(revoke, .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 1), h.state.operations.len);
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    try h.follow();
}

test "a start confirms the policy its helper is launched with" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    _ = try acceptedOf(try h.call(m.session, 2, try hostCall(.allow, m.base, "pypi.org")));
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    try testing.expectEqual(@as(u64, 0), h.state.computers.items[0].acked_epoch);
    _ = try acceptedOf(try h.call(m.session, 3, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.driverOk();
    try testing.expectEqual(h.state.computers.items[0].policy_epoch, h.state.computers.items[0].acked_epoch);
    try h.follow();
}

test "a detach never confirmed is asked again, and its computer holds the value until it is" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    const secret = (try acceptedOf(try h.call(s, 3, try secretAdd("tok", "api.github.com", "v-1")))).secret.secret;
    _ = try acceptedOf(try h.call(s, 4, .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.base, .env_var = try api.EnvVar.init("TOK") } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 5, .{ .secrets = .{ .detach = .{ .secret = secret, .computer = m.base } } }));
    // The detach gives up again and again: it is asked again each time, never given up.
    for (0..limits.retries_max + 4) |_| {
        try h.finish(h.lastEffect(), .gave_up);
        try testing.expectEqual(@as(u16, 1), h.state.operations.len);
        try testing.expect(holder(&h, secret, m.base) != null);
        try tickToDeadline(&h);
    }
    const detach = h.lastEffect();
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, 6, .{ .secrets = .{ .delete = .{ .secret = secret } } }));
    try h.finish(detach, .ok);
    try testing.expect(holder(&h, secret, m.base) == null);
    _ = try acceptedOf(try h.call(s, 7, .{ .secrets = .{ .delete = .{ .secret = secret } } }));
    try testing.expectEqual(@as(usize, 0), h.lastEffect().effect.delete_secret.holders.len);
}

test "a failed deletion is asked again only once its wait has passed, and a holder dropped meanwhile is left out" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    const secret = (try acceptedOf(try h.call(s, 2, try secretAdd("tok", "api.github.com", "v-1")))).secret.secret;
    _ = try acceptedOf(try h.call(s, 3, .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.base, .env_var = try api.EnvVar.init("TOK") } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 4, .{ .secrets = .{ .delete = .{ .secret = secret } } }));
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    // Nothing is asked of the driver at once: the core waits for the clock.
    try testing.expectEqual(@as(usize, 0), h.out.effects.len);
    const due = h.out.deadline_awake_ns orelse return error.TestUnexpectedResult;
    try testing.expect(due > h.state.awake_ns);
    // The computer that held it is dropped meanwhile.
    _ = try acceptedOf(try h.call(s, 5, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    try h.driverOk();
    try h.driverOk();
    try h.run(.{ .clock = .{ .awake_ns = due } });
    try testing.expectEqual(@as(usize, 1), h.out.effects.len);
    try testing.expectEqual(@as(usize, 0), h.lastEffect().effect.delete_secret.holders.len);
    try h.driverOk();
    try testing.expectEqual(@as(u16, 0), h.state.secrets.len);
}

test "a link with a callback is approved only once its port is bound, and expires if it never is" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    try testing.expectEqual(@as(u16, 1), h.state.links.len);
    // Binding fails until the link's time passes: the link expires, the port closes, and no
    // browser is ever sent to it.
    var steps: usize = 0;
    while (h.state.operations.len > 0 and steps < 64) : (steps += 1) {
        if (h.out.effects.len > 0) {
            switch (h.lastEffect().effect) {
                .open_link => return error.TestUnexpectedResult,
                else => {},
            }
            try h.finish(h.lastEffect(), .{ .failed = .port_busy });
        } else try h.run(.{ .clock = .{ .awake_ns = @max(h.state.awake_ns + limits.link_ttl_ns / 4, h.out.deadline_awake_ns orelse 0) } });
    }
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "a callback port bound once its link is gone is closed, and the browser never sent" {
    const Gone = enum { expired, stopped_and_started, closed };
    for (std.enums.values(Gone)) |gone| {
        var h = try Harness.init();
        defer h.deinit();
        errdefer std.debug.print("{s}\n", .{@tagName(gone)});
        const m = try withRunning(&h);
        const s = m.session;
        try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
        _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
        const bind = h.lastEffect();
        switch (gone) {
            .expired => try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns + 1 } }),
            .stopped_and_started => {
                _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
                try h.driverOk();
                _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .start = .{ .computer = m.base } } }));
                try h.driverOk();
            },
            .closed => _ = try acceptedOf(try h.call(s, m.next + 1, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } })),
        }
        try h.finish(bind, .ok);
        for (h.out.effects.constSlice()) |*row| switch (row.effect) {
            .open_link => return error.TestUnexpectedResult,
            else => {},
        };
        for (h.state.ports.constSlice()) |*p| try testing.expect(p.state != .open);
        try h.follow();
    }
}

test "an open callback port closes once its time passes" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    try h.driverOk();
    try h.driverOk();
    try testing.expectEqual(api.PortState.open, h.state.ports.items[0].state);
    try h.run(.{ .clock = .{ .awake_ns = 4 * limits.link_ttl_ns } });
    try testing.expect(h.state.ports.len == 0 or h.state.ports.items[0].state == .closing);
    try h.follow();
}

test "no fork is made of a computer being restored or not observed" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    _ = try acceptedOf(try h.call(m.session, 2, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, 3, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
    const save = h.lastEffect();
    const fork_call: api.MutationCall = .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.ComputerName.init("f") } } };
    try testing.expectEqual(refused(.operation_under_way), try h.call(m.session, 4, fork_call));
    try h.finish(save, .ok);
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, 5, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.finish(h.lastEffect(), .gave_up);
    try testing.expectEqual(refused(.invalid_state), try h.call(m.session, 6, fork_call));
}

// ---------------------------------------------------------------------------------------------
// A restore's save before its swap, narrowings and deletions asked again until they hold, a
// secret being deleted, a port bound late, and policy failures around a start
// ---------------------------------------------------------------------------------------------

/// Restores checkpoint 1 of `m.base`, a computer that runs, after taking it: the restore's save
/// is out with its driver when this returns.
fn restoreRunning(h: *Harness, m: anytype) !core.EffectRow {
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
    return h.lastEffect();
}

test "a helper that exits while a restore's save is taken stops its computer when the save fails" {
    for ([_]core.effects.DriverOutcome{ .{ .failed = .failed }, .gave_up }) |answer| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withRunning(&h);
        const save = try restoreRunning(&h, m);
        // The helper the computer runs under until the swap is still the one of generation 1.
        try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
        try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
        try h.finish(save, answer);
        try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
        try h.follow();
    }
}

test "a restore whose save fails leaves its computer under the helper it had, heard as before" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const save = try restoreRunning(&h, m);
    try h.finish(save, .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
    // A link its programs ask for is heard, and so is its exit.
    try h.run(try asked(m.base, "https://accounts.example.com/auth"));
    try testing.expectEqual(@as(u16, 1), h.state.links.len);
    try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    try h.follow();
}

/// Fails the effect out with its driver `times` times, each time waiting until it is asked
/// again, and checks no wait is longer than `limits.retry_wait_max_ns`.
fn failAgainAndAgain(h: *Harness, times: usize) !void {
    for (0..times) |_| {
        try h.finish(h.lastEffect(), .{ .failed = .failed });
        const due = h.out.deadline_awake_ns orelse return error.TestUnexpectedResult;
        try testing.expect(due - h.state.awake_ns <= limits.retry_wait_max_ns);
        try tickToDeadline(h);
    }
}

test "a narrowing and a deletion are asked again however often they fail, and hold once applied" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    _ = try acceptedOf(try h.call(s, m.next, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } }));
    try failAgainAndAgain(&h, limits.retries_max + 3);
    try h.driverOk();
    const c = h.state.computers.items[0];
    try testing.expectEqual(c.policy_epoch, c.acked_epoch);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);

    const added = try acceptedOf(try h.call(s, m.next + 1, try secretAdd("github", "api.github.com", "ghp_secret_value")));
    _ = try acceptedOf(try h.call(s, m.next + 2, .{ .secrets = .{ .attach = .{ .secret = added.secret.secret, .computer = m.base, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, m.next + 3, .{ .secrets = .{ .delete = .{ .secret = added.secret.secret } } }));
    try failAgainAndAgain(&h, limits.retries_max + 3);
    try h.driverOk();
    try testing.expectEqual(@as(u16, 0), h.state.secrets.len);
    try testing.expectEqual(@as(u16, 0), h.state.holders.len);
    try h.follow();
}

test "a computer started while its secret is being deleted is never handed the secret" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    const added = try acceptedOf(try h.call(s, m.next, try secretAdd("github", "api.github.com", "ghp_secret_value")));
    const secret = added.secret.secret;
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.base, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    try h.driverOk();
    // A stopped computer holds no value: the deletion has no helper to wipe.
    _ = try acceptedOf(try h.call(s, m.next + 3, .{ .secrets = .{ .delete = .{ .secret = secret } } }));
    const deletion = h.lastEffect();
    try testing.expectEqual(@as(usize, 0), deletion.effect.delete_secret.holders.len);
    // From the deletion on, the secret is attached nowhere: no helper launched is handed it.
    for (h.state.attachments.constSlice()) |*a| try testing.expect(a.secret != secret);
    _ = try acceptedOf(try h.call(s, m.next + 4, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.driverOk();
    try testing.expect(holder(&h, secret, m.base) == null);
    try h.finish(deletion, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.secrets.len);
    try h.follow();
}

test "a secret attached to a computer that does not run is held by no helper" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    const added = try acceptedOf(try h.call(s, m.next, try secretAdd("github", "api.github.com", "ghp_secret_value")));
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .secrets = .{ .attach = .{ .secret = added.secret.secret, .computer = m.base, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    try h.driverOk();
    try testing.expect(holder(&h, added.secret.secret, m.base) == null);
    // A start that fails launches no helper that keeps it.
    _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try testing.expect(holder(&h, added.secret.secret, m.base) != null);
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    try testing.expect(holder(&h, added.secret.secret, m.base) == null);
}

fn holder(h: *const Harness, secret: ids.SecretId, computer: ids.ComputerId) ?usize {
    for (h.state.holders.constSlice(), 0..) |*row, i| {
        if (row.secret == secret and row.computer == computer) return i;
    }
    return null;
}

test "a callback port bound while a stop that then fails holds its computer is closed" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const bind = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    const stop = h.lastEffect();
    try h.finish(bind, .ok);
    // The port is bound into a helper that may outlive the stop: it is closed there.
    var close: ?core.EffectRow = null;
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .close_port => close = row,
        else => {},
    };
    const closing = close orelse return error.TestUnexpectedResult;
    try h.finish(stop, .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try h.finish(closing, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "a start confirms only the policy it read: a failure after it stays, one before it is forgotten" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    // Changes 1 and 2 fail around a start launched with policy 1.
    _ = try acceptedOf(try h.call(s, m.next, try hostCall(.allow, m.base, "pypi.org")));
    const one = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    const start = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 2, try hostCall(.allow, m.base, "crates.io")));
    const two = h.lastEffect();
    try h.finish(one, .{ .failed = .failed });
    try h.finish(two, .{ .failed = .failed });
    try h.finish(start, .ok);
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    // Change 3 is applied; change 2 failed after the start read its policy, so 3 is not
    // confirmed past it.
    _ = try acceptedOf(try h.call(s, m.next + 3, try hostCall(.allow, m.base, "npmjs.org")));
    try h.driverOk();
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    try h.follow();
}

test "a failure of a change a start already read whole never holds back the changes after it" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    _ = try acceptedOf(try h.call(s, m.next, try hostCall(.allow, m.base, "pypi.org")));
    const one = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.driverOk();
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    // The answer to change 1 comes after the start read it.
    try h.finish(one, .{ .failed = .failed });
    _ = try acceptedOf(try h.call(s, m.next + 2, try hostCall(.allow, m.base, "crates.io")));
    try h.driverOk();
    try testing.expectEqual(@as(u64, 2), h.state.computers.items[0].acked_epoch);
    try h.follow();
}

test "a restore whose swap fails leaves its computer under the helper it ran under, whose exit then stops it" {
    for ([_]bool{ false, true }) |exits| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withRunning(&h);
        const save = try restoreRunning(&h, m);
        try h.finish(save, .ok);
        const swap = h.lastEffect();
        try testing.expectEqual(@as(u32, 2), swap.effect.restore_checkpoint.helper_gen);
        if (exits) try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
        try h.finish(swap, .{ .failed = .failed });
        try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
        if (exits) {
            try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
        } else {
            try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
            try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
            try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
        }
        try h.follow();
    }
}

test "a bind waiting to be asked again once its link is gone ends, and is not asked again" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    try h.finish(h.lastEffect(), .{ .failed = .port_busy });
    // The bind waits; meanwhile the link's time passes.
    try testing.expectEqual(@as(u16, 1), h.state.operations.len);
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns + 1 } });
    for (h.out.effects.constSlice()) |*row| switch (row.effect) {
        .open_port => return error.TestUnexpectedResult,
        else => {},
    };
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    for (h.state.operations.constSlice()) |*op| switch (op.work) {
        .bind_callback => return error.TestUnexpectedResult,
        else => {},
    };
    try h.follow();
}

test "failures past those a mark keeps, a start between them, then more: the state holds and reads back" {
    const Case = struct { fails: u64, whole: u64, then: u64 };
    for ([_]Case{ .{ .fails = 6, .whole = 2, .then = 7 }, .{ .fails = 5, .whole = 4, .then = 6 } }) |case| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withComputer(&h);
        // Policy numbers up to the last failure are given out.
        h.state.computers.items[0].policy_epoch = case.then;
        const mark = &h.state.computer_marks.items[0];
        var e: u64 = 1;
        while (e <= case.fails) : (e += 1) mark.fail(e);
        mark.readWhole(case.whole);
        mark.fail(case.then);
        try h.state.check();
        const saved = try testing.allocator.alloc(u8, codec.state_size_max);
        defer testing.allocator.free(saved);
        const bytes = try codec.encodeState(h.state, 1, saved);
        const back = try testing.allocator.create(State);
        defer testing.allocator.destroy(back);
        _ = try codec.decodeState(bytes, back);
        // No failure above the one read whole is forgotten: the lowest still counts.
        try testing.expectEqual(@as(?u64, case.whole + 1), back.computer_marks.items[0].lowestFailed());
        _ = m;
    }
}

test "a bind that once gave up and then failed until its tries end closes its port, its outcome unknown" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    const bind_op = (try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }))).link_callback.op;
    try h.finish(h.lastEffect(), .gave_up);
    var ended: ?api.OperationOutcome = null;
    var steps: usize = 0;
    var close = false;
    while (ended == null and steps < 64) : (steps += 1) {
        try tickToDeadline(&h);
        // A bind is asked again while its link waits; once its time passed it ends on the tick.
        if (h.out.effects.len > 0) switch (h.lastEffect().effect) {
            .open_port => try h.finish(h.lastEffect(), .{ .failed = .port_busy }),
            else => {},
        };
        for (h.out.effects.constSlice()) |*row| switch (row.effect) {
            .close_port => close = true,
            else => {},
        };
        var seq = h.state.ring.last;
        while (seq > 0) : (seq -= 1) {
            const record = h.state.ring.get(seq) orelse break;
            switch (record.event) {
                .operation_finished => |f| if (f.op == bind_op) {
                    ended = f.outcome;
                    break;
                },
                else => {},
            }
        }
    }
    try testing.expectEqualDeep(api.OperationOutcome{ .failed = .outcome_unknown }, ended orelse return error.TestUnexpectedResult);
    try testing.expect(close);
    try h.follow();
}

test "a generation a failed swap gave out is never given again, and the computer keeps its own until a swap runs" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const save = try restoreRunning(&h, m);
    try h.finish(save, .ok);
    const swap = h.lastEffect();
    try testing.expectEqual(@as(u32, 2), swap.effect.restore_checkpoint.helper_gen);
    // While the swap is out the computer is under the helper it ran under.
    try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
    try h.finish(swap, .{ .failed = .failed });
    try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
    // The next restore's swap launches generation 3, never 2 again.
    _ = try acceptedOf(try h.call(m.session, m.next + 2, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
    try h.driverOk();
    try testing.expectEqual(@as(u32, 3), h.lastEffect().effect.restore_checkpoint.helper_gen);
    try h.driverOk();
    try testing.expectEqual(@as(u32, 3), h.state.computers.items[0].helper_gen);
    // No helper_gen told ever went back.
    var last: u32 = 0;
    for (1..h.state.ring.last + 1) |seq| {
        const record = h.state.ring.get(seq) orelse continue;
        switch (record.event) {
            .computer_epochs => |e| {
                try testing.expect(e.helper_gen >= last);
                last = e.helper_gen;
            },
            else => {},
        }
    }
    try h.follow();
}

test "a callback port the old helper bound while a swap that then fails is out is closed" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const bind = h.lastEffect();
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, m.next + 2, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
    try h.driverOk();
    const swap = h.lastEffect();
    try h.finish(bind, .ok);
    var close: ?core.EffectRow = null;
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .close_port => close = row,
        else => {},
    };
    _ = close orelse return error.TestUnexpectedResult;
    try h.finish(swap, .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try h.follow();
}

test "a close that fails while a stop that then fails holds the computer keeps the port, and is asked again" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const bind = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    const stop = h.lastEffect();
    try h.finish(bind, .ok);
    var close: ?core.EffectRow = null;
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .close_port => close = row,
        else => {},
    };
    try h.finish(close orelse return error.TestUnexpectedResult, .{ .failed = .failed });
    // The helper may outlive the stop: the port is kept, and its close asked again.
    try testing.expectEqual(@as(u16, 1), h.state.ports.len);
    try h.finish(stop, .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try testing.expectEqual(@as(u16, 1), h.state.ports.len);
    try tickToDeadline(&h);
    var again: ?core.EffectRow = null;
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .close_port => again = row,
        else => {},
    };
    try h.finish(again orelse return error.TestUnexpectedResult, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "both helpers exit while a swap is out: the computer is stopped whether the swap fails or runs" {
    for ([_]core.effects.DriverOutcome{ .{ .failed = .failed }, .ok }) |answer| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withRunning(&h);
        const save = try restoreRunning(&h, m);
        try h.finish(save, .ok);
        const swap = h.lastEffect();
        // As the driver's sink hands them over: the replaced helper's exit, then the new one's.
        try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
        try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = swap.effect.restore_checkpoint.helper_gen } } });
        try h.finish(swap, answer);
        try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
        try h.follow();
    }
}

/// The `close_port` among the effects the last input put out.
fn closeOut(h: *const Harness) ?core.EffectRow {
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .close_port => return row,
        else => {},
    };
    return null;
}

test "a close asked again while a stop or a swap held the computer ends once that stop or swap ran, never sent" {
    const Held = enum { stop, swap };
    for (std.enums.values(Held)) |held| {
        var h = try Harness.init();
        defer h.deinit();
        errdefer std.debug.print("{s}\n", .{@tagName(held)});
        const m = try withRunning(&h);
        const s = m.session;
        try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
        _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
        const bind = h.lastEffect();
        const holding: core.EffectRow = switch (held) {
            .stop => blk: {
                _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
                break :blk h.lastEffect();
            },
            .swap => blk: {
                _ = try acceptedOf(try h.call(s, m.next + 1, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
                try h.driverOk();
                _ = try acceptedOf(try h.call(s, m.next + 2, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
                try h.driverOk();
                break :blk h.lastEffect();
            },
        };
        try h.finish(bind, .ok);
        try h.finish(closeOut(&h) orelse return error.TestUnexpectedResult, .{ .failed = .failed });
        // The close waits to be asked again; the stop or the swap runs meanwhile.
        try h.finish(holding, .ok);
        // Nothing waits for the clock any more; a tick sends no close all the same.
        try h.run(.{ .clock = .{ .awake_ns = h.state.awake_ns + core.limits.retry_wait_max_ns } });
        try testing.expect(closeOut(&h) == null);
        try testing.expectEqual(@as(u16, 0), h.state.ports.len);
        try testing.expectEqual(@as(u16, 0), h.state.operations.len);
        try h.follow();
    }
}

test "a close asked again while a stop or a swap held the computer ends with that stop or swap, at once" {
    const Held = enum { stop, swap };
    for (std.enums.values(Held)) |held| {
        var h = try Harness.init();
        defer h.deinit();
        errdefer std.debug.print("{s}\n", .{@tagName(held)});
        const m = try withRunning(&h);
        const s = m.session;
        try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
        _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
        const bind = h.lastEffect();
        const holding: core.EffectRow = switch (held) {
            .stop => blk: {
                _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
                break :blk h.lastEffect();
            },
            .swap => blk: {
                _ = try acceptedOf(try h.call(s, m.next + 1, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
                try h.driverOk();
                _ = try acceptedOf(try h.call(s, m.next + 2, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
                try h.driverOk();
                break :blk h.lastEffect();
            },
        };
        try h.finish(bind, .ok);
        try h.finish(closeOut(&h) orelse return error.TestUnexpectedResult, .{ .failed = .failed });
        // The stop or the swap runs; no tick of the clock follows.
        const before_end = h.state.ring.last;
        try h.finish(holding, .ok);
        try testing.expectEqual(@as(u16, 0), h.state.ports.len);
        // The close ends after what held the computer: its port closed, then itself.
        var told: [2]?std.meta.Tag(api.Event) = .{ null, null };
        var k: usize = 0;
        var seq = before_end + 1;
        var holding_done = false;
        while (seq <= h.state.ring.last) : (seq += 1) {
            const event = h.state.ring.get(seq).?.event;
            switch (event) {
                .operation_finished => |f| if (f.op == holding.op) {
                    holding_done = true;
                    continue;
                },
                else => {},
            }
            if (!holding_done) continue;
            switch (event) {
                .port_closed, .operation_finished => if (k < 2) {
                    told[k] = std.meta.activeTag(event);
                    k += 1;
                },
                else => {},
            }
        }
        try testing.expectEqual(@as(?std.meta.Tag(api.Event), .port_closed), told[0]);
        try testing.expectEqual(@as(?std.meta.Tag(api.Event), .operation_finished), told[1]);
        try testing.expectEqual(@as(u16, 0), h.state.operations.len);
        // The same port opens again at once, and a stopped computer is dropped at once.
        switch (held) {
            .stop => {
                _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .start = .{ .computer = m.base } } }));
                try h.driverOk();
                _ = try acceptedOf(try h.call(s, m.next + 3, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 8085, .kind = .oneshot_callback } } }));
                try h.driverOk();
                _ = try acceptedOf(try h.call(s, m.next + 4, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
                try h.driverOk();
                _ = try acceptedOf(try h.call(s, m.next + 5, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
            },
            .swap => _ = try acceptedOf(try h.call(s, m.next + 3, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 8085, .kind = .oneshot_callback } } })),
        }
        try h.follow();
    }
}

/// Approves `n` links of `m.base` with callbacks, binds each port while a stop holds the
/// computer, fails each port's close, then fails the stop: the computer runs again, a close of
/// each port waiting to be asked again. Returns the next call number.
fn closesWaiting(h: *Harness, m: anytype, n: usize) !u64 {
    var number = m.next;
    var binds: [3]core.EffectRow = undefined;
    for (0..n) |i| {
        var buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "https://accounts.example.com/auth?redirect_uri=http://localhost:{d}/cb", .{8085 + i});
        try h.run(try asked(m.base, url));
        _ = try acceptedOf(try h.call(m.session, number, .{ .links = .{ .approve = .{ .link = h.state.links.items[h.state.links.len - 1].id } } }));
        number += 1;
        binds[i] = h.lastEffect();
    }
    _ = try acceptedOf(try h.call(m.session, number, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    number += 1;
    const stop = h.lastEffect();
    for (binds[0..n]) |bind| {
        try h.finish(bind, .ok);
        try h.finish(closeOut(h) orelse return error.TestUnexpectedResult, .{ .failed = .failed });
    }
    try h.finish(stop, .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.running, stateOf(h, m.base));
    return number;
}

test "a checkpoint whose helper exited ends the run of a computer full of links and waiting closes in one input" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    var number = try closesWaiting(&h, m, 3);
    for (0..limits.links_per_computer) |_| try h.run(try asked(m.base, "https://accounts.example.com/auth"));
    _ = try acceptedOf(try h.call(m.session, number, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    number += 1;
    const checkpoint = h.lastEffect();
    try h.run(exitOf(&h, m.base));
    try h.finish(checkpoint, .ok);
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    try h.follow();
}

test "a helper that exits by itself takes the closes waiting for it along, at once" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const number = try closesWaiting(&h, m, 1);
    try h.run(exitOf(&h, m.base));
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    _ = try acceptedOf(try h.call(m.session, number, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    try h.follow();
}

test "a computer whose stop ran while a close of its port waited is dropped at once" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const bind = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    const stop = h.lastEffect();
    try h.finish(bind, .ok);
    try h.finish(closeOut(&h) orelse return error.TestUnexpectedResult, .{ .failed = .failed });
    try h.finish(stop, .ok);
    // No tick of the clock: the drop is taken.
    _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    try h.follow();
}

test "a tick that expires every link while binds waiting for them are due tells no more than one input holds" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    var number: u64 = 1;
    // Computers that run, enough to hold every link the table has.
    const count = (limits.links + limits.links_per_computer - 1) / limits.links_per_computer;
    var computers: [limits.computers]ids.ComputerId = undefined;
    for (0..count) |c| {
        var name_buf: [8]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "c{d}", .{c});
        computers[c] = (try acceptedOf(try h.call(s, number, try setupCall(name)))).computer.computer;
        number += 1;
        try h.driverOk();
        _ = try acceptedOf(try h.call(s, number, .{ .computers = .{ .start = .{ .computer = computers[c] } } }));
        number += 1;
        try h.driverOk();
    }
    // Binds waiting to be asked again, each for a link, and links that only wait: every link
    // the table holds.
    const binds = @min(9, limits.links / 2, limits.ports_per_computer);
    for (0..limits.links) |i| {
        const computer = computers[i % count];
        var url_buf: [128]u8 = undefined;
        const url = if (i < binds)
            try std.fmt.bufPrint(&url_buf, "https://accounts.example.com/auth?redirect_uri=http://localhost:{d}/cb", .{8085 + i})
        else
            "https://accounts.example.com/auth";
        try h.run(try asked(computer, url));
        if (i < binds) {
            _ = try acceptedOf(try h.call(s, number, .{ .links = .{ .approve = .{ .link = h.state.links.items[h.state.links.len - 1].id } } }));
            number += 1;
            try h.finish(h.lastEffect(), .{ .failed = .port_busy });
        }
    }
    try testing.expectEqual(@as(u16, limits.links), h.state.links.len);
    // Every link's time passes, and every bind's wait: one tick ends no more binds than its
    // bound, and asks for the clock again at once for the rest.
    const now = limits.link_ttl_ns + 1;
    try h.run(.{ .clock = .{ .awake_ns = now } });
    try testing.expectEqual(@as(usize, binds - limits.waits_ended_per_tick), h.state.operations.len);
    try testing.expectEqual(@as(usize, binds - limits.waits_ended_per_tick), h.state.ports.len);
    try testing.expectEqual(@as(?u64, now), h.out.deadline_awake_ns);
    // The core takes as many ticks as it asks.
    var ticks: usize = 0;
    while (h.out.deadline_awake_ns) |due| : (ticks += 1) {
        if (ticks > 64) return error.TestUnexpectedResult;
        try h.run(.{ .clock = .{ .awake_ns = @max(due, h.state.awake_ns) } });
    }
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}
