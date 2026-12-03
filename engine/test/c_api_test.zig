//! The C interface (`engine-client`), called through its exported symbols as the app calls them,
//! under `std.testing.allocator`, which fails a test that leaks a byte:
//!
//! - the header's numbers and layouts are the library's;
//! - every handle is checked on every call, and every buffer is freed once;
//! - two clients follow a live engine in lockstep, through a resync;
//! - a call sent again after the engine stopped mid-call is carried out once;
//! - a receipt exports the same way from the C interface as the engine renders it;
//! - `silo_secrets_add` wipes the caller's copy of the value, and leaves no 8 bytes of it in a
//!   row on the caller's stack;
//! - a call sent again after a drop never ends in a refusal it may not deserve, and a number that
//!   left is never used for another call;
//! - a follow given a time below -1 is an invalid argument, and a close ends a call that waits for
//!   an engine that is gone at once;
//! - a handle is pinned to the history it opened on: after a rebuild its calls and reads fail
//!   with `SILO_HISTORY_CHANGED`, or `SILO_OUTCOME_UNKNOWN` for a call written before it, while a
//!   follow resyncs into the new history;
//! - a call queued behind a close returns `SILO_HANDLE_CLOSED` without reaching the engine, and
//!   a call whose request the engine reads, or whose reply it writes, after its handle was
//!   closed returns `SILO_OUTCOME_UNKNOWN`, never an acceptance;
//! - a call an engine took whole has an unknown outcome whatever the engine then at its socket
//!   says, a snapshot never waits behind a follow that connects again, and a call woken by
//!   `silo_client_deinit` returns a status whose message is still there to read.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const silo = @import("silo_client");
const client_mod = @import("client");
const h = @import("silo_client_h");
const support = @import("support");

const api = engine.api;
const sys = io.sys;
const testing = std.testing;
const gpa = testing.allocator;

fn str(s: []const u8) silo.SiloStr {
    return .{ .ptr = s.ptr, .len = s.len };
}

const no_str: silo.SiloStr = .{ .ptr = null, .len = 0 };

/// Fails unless `st` is SILO_OK; frees its message either way.
fn expectOk(st: silo.SiloStatus) !void {
    var s = st;
    defer _ = silo.silo_buf_free(&s.message);
    if (s.code != 0) {
        const msg = if (s.message.ptr) |p| p[0..s.message.len] else "";
        std.debug.print("status {d}: {s}\n", .{ s.code, msg });
        return error.TestUnexpectedResult;
    }
}

fn expectCode(code: i32, st: silo.SiloStatus) !void {
    var s = st;
    defer _ = silo.silo_buf_free(&s.message);
    try testing.expectEqual(code, s.code);
}

fn bufText(b: *const silo.SiloBuf) []const u8 {
    return if (b.ptr) |p| p[0..b.len] else "";
}

fn begin() !void {
    silo.useAllocator(gpa);
    try expectOk(silo.silo_client_init());
}

fn end() !void {
    try expectOk(silo.silo_client_deinit());
    silo.useAllocator(null);
}

/// Stops the library at the end of a test, failing loudly if a handle or a buffer was left open.
fn endChecked() void {
    const st = silo.silo_client_deinit();
    silo.useAllocator(null);
    if (st.code != 0) std.debug.panic("silo_client_deinit: {d}: a handle or a buffer was left open", .{st.code});
}

fn upper(comptime s: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: [s.len]u8 = undefined;
        for (s, 0..) |ch, i| out[i] = std.ascii.toUpper(ch);
        const final = out;
        return &final;
    }
}

test "the header's numbers and layouts are the library's" {
    inline for (@typeInfo(api.ErrorCode).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(api.ErrorCode, name))), @as(i64, @field(h, "SILO_" ++ upper(name))));
    }
    inline for (@typeInfo(silo.Code).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(silo.Code, name))), @as(i64, @field(h, "SILO_" ++ upper(name))));
    }
    inline for (.{ .{ silo.SiloStr, h.SiloStr }, .{ silo.SiloBuf, h.SiloBuf }, .{ silo.SiloStatus, h.SiloStatus }, .{ silo.SiloAccepted, h.SiloAccepted }, .{ silo.SiloOptI64, h.SiloOptI64 }, .{ silo.SiloOptU32, h.SiloOptU32 }, .{ silo.SiloOptU64, h.SiloOptU64 }, .{ silo.SiloFollow, h.SiloFollow } }) |pair| {
        try testing.expectEqual(@sizeOf(pair[1]), @sizeOf(pair[0]));
        inline for (@typeInfo(pair[0]).@"struct".field_names) |f| {
            try testing.expectEqual(@offsetOf(pair[1], f), @offsetOf(pair[0], f));
        }
    }
    try testing.expectEqual(@as(i64, @backingInt(api.NetworkMode.closed)), @as(i64, h.SILO_NETWORK_CLOSED));
    try testing.expectEqual(@as(i64, @backingInt(api.PortKind.forward)), @as(i64, h.SILO_PORT_FORWARD));
    try testing.expectEqual(@as(i64, @backingInt(api.ExportFormat.bundle)), @as(i64, h.SILO_EXPORT_BUNDLE));
    try testing.expectEqual(@as(i64, silo.follow_resync), @as(i64, h.SILO_FOLLOW_RESYNC));
    try testing.expectEqual(@as(i64, api.version), @as(i64, h.SILO_PROTOCOL_VERSION));
}

test "W4A: every word and bit the header names has the protocol's number" {
    inline for (@typeInfo(api.NetworkMode).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(api.NetworkMode, name))), @as(i64, @field(h, "SILO_NETWORK_" ++ upper(name))));
    }
    try testing.expectEqual(@as(i64, @backingInt(api.PortKind.oneshot_callback)), @as(i64, h.SILO_PORT_ONESHOT_CALLBACK));
    try testing.expectEqual(@as(i64, @backingInt(api.PortKind.forward)), @as(i64, h.SILO_PORT_FORWARD));
    inline for (@typeInfo(api.ExportFormat).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(api.ExportFormat, name))), @as(i64, @field(h, "SILO_EXPORT_" ++ upper(name))));
    }
    inline for (@typeInfo(api.RecordIs).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(api.RecordIs, name))), @as(i64, @field(h, "SILO_RECORD_" ++ upper(name))));
    }
    inline for (@typeInfo(api.RecordKind).@"enum".field_names) |name| {
        try testing.expectEqual(@as(u64, 1) << @backingInt(@field(api.RecordKind, name)), @as(u64, @field(h, "SILO_RECORD_KIND_" ++ upper(name))));
    }
    try testing.expectEqual(@as(i64, silo.follow_none), @as(i64, h.SILO_FOLLOW_NONE));
    try testing.expectEqual(@as(i64, silo.follow_events), @as(i64, h.SILO_FOLLOW_EVENTS));
    // Every word has its number in the header, and no number two words.
    try testing.expectEqual(3, @typeInfo(api.NetworkMode).@"enum".field_names.len);
    try testing.expectEqual(2, @typeInfo(api.PortKind).@"enum".field_names.len);
    try testing.expectEqual(7, @typeInfo(api.RecordKind).@"enum".field_names.len);
}

const c1_name_too_long: [api.ComputerName.capacity + 1]u8 = @splat('n');
const c1_secret_name_too_long: [api.SecretName.capacity + 1]u8 = @splat('s');
const c1_host_too_long: [api.Host.capacity + 1]u8 = @splat('h');
const c1_env_too_long: [api.EnvVar.capacity + 1]u8 = @splat('E');
const c1_label_too_long: [api.Label.capacity + 1]u8 = @splat('l');

test "W4A-C1: a mutating call refused before it reaches the engine leaves its out cleared" {
    try begin();
    defer endChecked();
    // Each refusal the library makes itself, from what the call was given, on a handle that
    // does not even exist: what `out` held before is left as it was.
    const Case = struct { what: []const u8, call: *const fn (out: *silo.SiloAccepted) silo.SiloStatus };
    const cases = [_]Case{
        .{ .what = "setup, a name too long", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                return silo.silo_computers_setup(1, str(&c1_name_too_long), @backingInt(api.NetworkMode.open), out);
            }
        }.f },
        .{ .what = "setup, no such network mode", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                return silo.silo_computers_setup(1, str("main"), 9, out);
            }
        }.f },
        .{ .what = "set_mode, no such network mode", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                return silo.silo_network_set_mode(1, 1, 0, out);
            }
        }.f },
        .{ .what = "allow_host, a host too long", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                return silo.silo_network_allow_host(1, 1, str(&c1_host_too_long), out);
            }
        }.f },
        .{ .what = "revoke_host, a host too long", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                return silo.silo_network_revoke_host(1, 1, str(&c1_host_too_long), out);
            }
        }.f },
        .{ .what = "secrets_add, a name too long", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                var v = "value".*;
                const one_host = [_]silo.SiloStr{str("api.example.com")};
                return silo.silo_secrets_add(1, str(&c1_secret_name_too_long), &one_host, one_host.len, &v, v.len, out);
            }
        }.f },
        .{ .what = "secrets_add, more hosts than a secret holds", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                var v = "value".*;
                const too_many_hosts: [api.secret_hosts_max + 1]silo.SiloStr = @splat(str("api.example.com"));
                return silo.silo_secrets_add(1, str("token"), &too_many_hosts, too_many_hosts.len, &v, v.len, out);
            }
        }.f },
        .{ .what = "secrets_add, a value too long", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                const one_host = [_]silo.SiloStr{str("api.example.com")};
                var value_too_long: [api.SecretValue.capacity + 1]u8 = @splat('v');
                return silo.silo_secrets_add(1, str("token"), &one_host, one_host.len, &value_too_long, value_too_long.len, out);
            }
        }.f },
        .{ .what = "secrets_attach, an env var too long", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                return silo.silo_secrets_attach(1, 1, 1, str(&c1_env_too_long), out);
            }
        }.f },
        .{ .what = "checkpoints_create, a label too long", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                return silo.silo_checkpoints_create(1, 1, str(&c1_label_too_long), out);
            }
        }.f },
        .{ .what = "checkpoints_fork, a name too long", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                return silo.silo_checkpoints_fork(1, 1, 1, str(&c1_name_too_long), out);
            }
        }.f },
        .{ .what = "ports_open, no such kind", .call = struct {
            fn f(out: *silo.SiloAccepted) silo.SiloStatus {
                return silo.silo_ports_open(1, 1, 8080, 7, out);
            }
        }.f },
    };
    var failures: usize = 0;
    for (cases) |case| {
        // What a caller's `out` holds from before: a stack slot, or the answer to its last call.
        var out: silo.SiloAccepted = undefined;
        @memset(std.mem.asBytes(&out), 0xaa);
        var st = case.call(&out);
        defer _ = silo.silo_buf_free(&st.message);
        try testing.expect(st.code != 0);
        // A failed call fills no field, and hands out no buffer, as `mutate` leaves every call
        // the engine refuses.
        if (!std.meta.eql(out, std.mem.zeroes(silo.SiloAccepted))) {
            std.debug.print("{s}: status {d}, out left as it was (op {x}, details_json.ptr {?*})\n", .{ case.what, st.code, out.op, out.details_json.ptr });
            failures += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

test "every handle is checked on every call, and every buffer is freed once" {
    const not_init: i32 = @backingInt(silo.Code.not_initialized);
    try expectCode(@backingInt(silo.Code.invalid_argument), silo.silo_engine_status(1, null));
    var stray: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    try expectCode(not_init, silo.silo_engine_status(1, &stray));
    try begin();
    try expectCode(@backingInt(silo.Code.already_initialized), silo.silo_client_init());

    var tmp = try support.TmpDir.make("c-handles");
    defer tmp.remove();
    var handle: silo.SiloClient = 0;
    // No engine runs there yet.
    try expectCode(@backingInt(api.ErrorCode.engine_unreachable), silo.silo_client_open(str(tmp.path()), &handle));
    try testing.expectEqual(@as(u64, 0), handle);

    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};

    try expectOk(silo.silo_client_open(str(tmp.path()), &handle));
    var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    try expectOk(silo.silo_engine_status(handle, &out));
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "\"version\":3") != null);

    // A copy of a buffer freed already is refused, and so is the same struct freed twice.
    const copy = out;
    try expectOk(silo.silo_buf_free(&out));
    try testing.expect(out.ptr == null);
    try expectOk(silo.silo_buf_free(&out));
    var copy2 = copy;
    try expectCode(@backingInt(silo.Code.invalid_buffer), silo.silo_buf_free(&copy2));
    var bogus_bytes: [4]u8 = .{ 1, 2, 3, 4 };
    var bogus: silo.SiloBuf = .{ .ptr = &bogus_bytes, .len = 4 };
    try expectCode(@backingInt(silo.Code.invalid_buffer), silo.silo_buf_free(&bogus));
    try expectCode(@backingInt(silo.Code.invalid_argument), silo.silo_buf_free(null));

    // Handles the library never issued, and one it closed.
    var acc: silo.SiloAccepted = undefined;
    try expectCode(@backingInt(silo.Code.invalid_handle), silo.silo_computers_start(0, 1, &acc));
    try expectCode(@backingInt(silo.Code.invalid_handle), silo.silo_computers_start(handle + 100, 1, &acc));
    try expectCode(@backingInt(silo.Code.invalid_argument), silo.silo_computers_start(handle, 1, null));
    try expectCode(@backingInt(api.ErrorCode.unknown_computer), silo.silo_computers_start(handle, 1, &acc));
    try expectOk(silo.silo_client_close(handle));
    try expectCode(@backingInt(silo.Code.handle_closed), silo.silo_computers_start(handle, 1, &acc));
    try expectCode(@backingInt(silo.Code.handle_closed), silo.silo_client_close(handle));

    // A stop with a handle and a buffer still open frees them and says so.
    try expectOk(silo.silo_client_open(str(tmp.path()), &handle));
    try expectOk(silo.silo_computers_list(handle, &out));
    try testing.expectEqual(@as(usize, 1), silo.liveBuffers());
    try expectCode(@backingInt(silo.Code.left_open), silo.silo_client_deinit());
    try expectCode(not_init, silo.silo_client_close(handle));
    silo.useAllocator(null);
    stopped = true;
    try r.stop(gpa);
}

/// Follows until the client's state is at event `seq` of `history`.
fn followTo(handle: silo.SiloClient, history: u128, seq: u64) !silo.SiloFollow {
    var f: silo.SiloFollow = undefined;
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        try expectOk(silo.silo_engine_follow(handle, 50, &f));
        try expectOk(silo.silo_buf_free(&f.events_json));
        const same_history = f.history_hi == @as(u64, @intCast(history >> 64)) and f.history_lo == @as(u64, @truncate(history));
        if (same_history and f.seq > seq) {
            std.debug.print("a client is at {d}, past the engine's {d}\n", .{ f.seq, seq });
            return error.TestUnexpectedResult;
        }
        if (same_history and f.seq == seq) return f;
        if (tries > 400) return error.Timeout;
    }
}

fn snapshotOf(handle: silo.SiloClient) ![]u8 {
    var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    try expectOk(silo.silo_engine_snapshot(handle, &out));
    defer _ = silo.silo_buf_free(&out);
    return gpa.dupe(u8, bufText(&out));
}

/// Waits for the engine to be idle, then for both clients to reach its last event, and holds
/// their states against each other.
fn expectLockstep(a: silo.SiloClient, b: silo.SiloClient, e: *loop.Engine, data: []const u8) !void {
    try support.waitIdle(data);
    const last = e.state().ring.last;
    const history: u128 = @backingInt(e.state().history);
    const fa = try followTo(a, history, last);
    const fb = try followTo(b, history, last);
    try testing.expectEqual(fa.seq, fb.seq);
    try testing.expectEqual(fa.history_lo, fb.history_lo);
    const sa = try snapshotOf(a);
    defer gpa.free(sa);
    const sb = try snapshotOf(b);
    defer gpa.free(sb);
    try testing.expectEqualStrings(sa, sb);
}

test "two clients follow a live engine in lockstep, through a resync" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-lockstep");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var running = true;
    errdefer if (running) r.stop(gpa) catch {};

    var a: silo.SiloClient = 0;
    var b: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    try expectOk(silo.silo_client_open(str(tmp.path()), &b));
    defer _ = silo.silo_client_close(b);
    var f: silo.SiloFollow = undefined;
    try expectOk(silo.silo_engine_follow(b, 0, &f));
    try testing.expectEqual(silo.follow_resync, f.kind);
    try expectOk(silo.silo_buf_free(&f.events_json));

    var acc: silo.SiloAccepted = undefined;
    try expectOk(silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    const main = acc.computer;
    try testing.expect(main != 0);
    try expectLockstep(a, b, r.engine, tmp.path());
    try expectOk(silo.silo_network_allow_host(b, main, str("pypi.org"), &acc));
    try expectOk(silo.silo_network_allow_host(a, main, str("api.github.com"), &acc));
    try expectCode(@backingInt(api.ErrorCode.invalid_host), silo.silo_network_allow_host(a, main, str("127.0.0.1"), &acc));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), silo.silo_computers_setup(b, str("main"), h.SILO_NETWORK_OPEN, &acc));
    try expectLockstep(a, b, r.engine, tmp.path());

    // B's events carry the change A made, numbered.
    try expectOk(silo.silo_network_set_mode(a, main, h.SILO_NETWORK_CLOSED, &acc));
    var tries: u32 = 0;
    var saw_mode = false;
    while (!saw_mode and tries < 200) : (tries += 1) {
        try expectOk(silo.silo_engine_follow(b, 50, &f));
        if (std.mem.indexOf(u8, bufText(&f.events_json), "\"kind\":\"network_mode\"") != null) saw_mode = true;
        try expectOk(silo.silo_buf_free(&f.events_json));
    }
    if (!saw_mode) std.debug.print("no network_mode event\n", .{});
    try testing.expect(saw_mode);
    try expectLockstep(a, b, r.engine, tmp.path());
    const snap = try snapshotOf(b);
    defer gpa.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "\"network_mode\":\"closed\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\"pypi.org\"") != null);

    // The engine is rebuilt from nothing: a new history. Both clients start again from its
    // whole state, and never apply an event of the old history to it.
    running = false;
    try r.stop(gpa);
    support.removeTree(gpa, tmp.path());
    try sys.mkdirPrivate(tmp.path());
    r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    running = true;
    var resynced = false;
    tries = 0;
    while (!resynced and tries < 200) : (tries += 1) {
        try expectOk(silo.silo_engine_follow(b, 50, &f));
        if (f.kind == silo.follow_resync) resynced = true;
        try expectOk(silo.silo_buf_free(&f.events_json));
    }
    if (!resynced) std.debug.print("no resync\n", .{});
    try testing.expect(resynced);
    const history: u128 = @backingInt(r.engine.state().history);
    try testing.expectEqual(@as(u64, @truncate(history)), f.history_lo);
    // A is pinned to the old history. Its next call cannot be written on the old connection,
    // finds the engine rebuilt, and fails with SILO_HISTORY_CHANGED; so does every call after
    // it. A handle opened again works in the new history.
    try expectCode(@backingInt(silo.Code.history_changed), silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_OPEN, &acc));
    try expectCode(@backingInt(silo.Code.history_changed), silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_OPEN, &acc));
    try expectOk(silo.silo_client_close(a));
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    try expectOk(silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_OPEN, &acc));
    try expectLockstep(a, b, r.engine, tmp.path());
    running = false;
    try r.stop(gpa);
}

/// Rebuilds the engine `r` runs from nothing: it starts again in a new history.
fn rebuild(r: **support.Running, mock: *drivers.MockDriver, data: [:0]const u8) !void {
    try r.*.stop(gpa);
    support.removeTree(gpa, data);
    try sys.mkdirPrivate(data);
    r.* = try support.Running.start(gpa, .{ .data = data, .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
}

/// Follows until a follow says `RESYNC` in `history`.
fn followResyncInto(handle: silo.SiloClient, history: u128) !void {
    var f: silo.SiloFollow = undefined;
    var tries: u32 = 0;
    while (tries < 200) : (tries += 1) {
        try expectOk(silo.silo_engine_follow(handle, 50, &f));
        try expectOk(silo.silo_buf_free(&f.events_json));
        const in_history = f.history_hi == @as(u64, @intCast(history >> 64)) and f.history_lo == @as(u64, @truncate(history));
        if (f.kind == silo.follow_resync and in_history) return;
    }
    std.debug.print("no resync into the new history\n", .{});
    return error.TestUnexpectedResult;
}

/// A handle that mutated, one that only read and one that follows, through a rebuild: the first
/// two never reach the new history, the third resyncs into it.
fn pinnedThroughRebuild() !void {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-pinned");
    defer tmp.remove();
    // On the heap, so the stack a thread runs this on is the library's, not the mock's.
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var running = true;
    errdefer if (running) r.stop(gpa) catch {};
    const history_changed: i32 = @backingInt(silo.Code.history_changed);
    const none: silo.SiloOptI64 = .{ .present = false, .value = 0 };

    var mutator: silo.SiloClient = 0;
    var reader: silo.SiloClient = 0;
    var follower: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &mutator));
    try expectOk(silo.silo_client_open(str(tmp.path()), &reader));
    try expectOk(silo.silo_client_open(str(tmp.path()), &follower));
    var acc: silo.SiloAccepted = undefined;
    var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    try expectOk(silo.silo_computers_setup(mutator, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    try testing.expectEqual(@as(u64, 1), acc.computer);
    try support.waitIdle(tmp.path());
    try expectOk(silo.silo_computers_list(reader, &out));
    try expectOk(silo.silo_buf_free(&out));
    const old_history: u128 = @backingInt(r.engine.state().history);
    _ = try followTo(follower, old_history, r.engine.state().ring.last);

    try rebuild(&r, mock, tmp.path());
    const new_history: u128 = @backingInt(r.engine.state().history);
    try testing.expect(new_history != old_history);

    // The mutation cannot be written on the old connection, and finds the engine rebuilt. It and
    // every call and read after it fail, even the second mutation, whose computer id 1 and
    // session id 1 name rows of the new history.
    try expectCode(history_changed, silo.silo_computers_setup(mutator, str("main"), h.SILO_NETWORK_OPEN, &acc));
    try expectCode(history_changed, silo.silo_computers_start(mutator, 1, &acc));
    try expectCode(history_changed, silo.silo_engine_status(mutator, &out));
    // A read first: it fails, and so do the mutations after it.
    try expectCode(history_changed, silo.silo_engine_status(reader, &out));
    try expectCode(history_changed, silo.silo_computers_list(reader, &out));
    try expectCode(history_changed, silo.silo_secrets_list(reader, &out));
    try expectCode(history_changed, silo.silo_record_query(reader, 0, none, none, .{ .present = false, .value = 0 }, h.SILO_RECORD_ALL, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    try expectCode(history_changed, silo.silo_receipts_export(reader, 1, h.SILO_EXPORT_MARKDOWN, false, false, no_str, &out));
    try expectCode(history_changed, silo.silo_computers_setup(reader, str("main"), h.SILO_NETWORK_OPEN, &acc));
    try testing.expectEqual(@as(usize, 0), silo.liveBuffers());
    // The follow is not pinned: it says the engine was rebuilt, with the new history.
    try followResyncInto(follower, new_history);

    // Nothing of the two pinned handles reached the new history: no session, no computer.
    try testing.expectEqual(@as(usize, 0), r.engine.state().sessions.len);
    try testing.expectEqual(@as(usize, 0), r.engine.state().computers.len);

    // Closed and opened again, a handle works in the new history.
    try expectOk(silo.silo_client_close(mutator));
    try expectOk(silo.silo_client_close(reader));
    try expectOk(silo.silo_client_open(str(tmp.path()), &mutator));
    try expectOk(silo.silo_computers_setup(mutator, str("main"), h.SILO_NETWORK_OPEN, &acc));
    try testing.expectEqual(@as(u64, 1), acc.computer);
    try expectOk(silo.silo_client_close(mutator));
    try expectOk(silo.silo_client_close(follower));
    running = false;
    try r.stop(gpa);
}

test "a handle is pinned to the history it opened on, and a follow resyncs into the new one" {
    try pinnedThroughRebuild();
}

fn pinnedOnThread(failed: *?anyerror) void {
    pinnedThroughRebuild() catch |err| {
        failed.* = err;
    };
}

test "a rebuild seen by a handle fits the stack an app's thread has" {
    for ([_]usize{ app_thread_stack, app_thread_stack / 2 }) |stack_size| {
        var failed: ?anyerror = null;
        const thread = try spawnWithStack(stack_size, pinnedOnThread, .{&failed});
        thread.join();
        if (failed) |err| {
            std.debug.print("on a stack of {d} bytes\n", .{stack_size});
            return err;
        }
    }
}

test "a call written before the engine was rebuilt has an unknown outcome, and the next fails with SILO_HISTORY_CHANGED" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-mid-rebuild");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    // The engine stops right after it flushes the setup, the second input after the register,
    // before its reply leaves.
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .crash_after_flushes = 2 });
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    var pending: Pending = .{ .handle = a };
    const t = try std.Thread.spawn(.{}, Pending.run, .{&pending});
    try r.waitCrash(gpa);
    // The engine comes back rebuilt from nothing while the call waits to send it again.
    support.removeTree(gpa, tmp.path());
    try sys.mkdirPrivate(tmp.path());
    r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    t.join();
    // Carried out in the old history, or not: unknown. The next call fails at once.
    try expectCode(@backingInt(api.ErrorCode.outcome_unknown), pending.status);
    var acc: silo.SiloAccepted = undefined;
    try expectCode(@backingInt(silo.Code.history_changed), silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    // Neither reached the new history.
    try testing.expectEqual(@as(usize, 0), r.engine.state().sessions.len);
    try testing.expectEqual(@as(usize, 0), r.engine.state().computers.len);
    stopped = true;
    try r.stop(gpa);
}

const Queued = struct {
    handle: silo.SiloClient,
    status: silo.SiloStatus = undefined,
    done: std.atomic.Value(bool) = .init(false),

    fn setup(self: *Queued) void {
        var acc: silo.SiloAccepted = undefined;
        self.status = silo.silo_computers_setup(self.handle, str("main"), h.SILO_NETWORK_LIMITED, &acc);
        self.finish();
    }

    fn start(self: *Queued) void {
        var acc: silo.SiloAccepted = undefined;
        self.status = silo.silo_computers_start(self.handle, 1, &acc);
        self.finish();
    }

    fn finish(self: *Queued) void {
        self.done.store(true, .release);
    }

    /// Whether the call returned within `ms`.
    fn returnedWithin(self: *Queued, ms: u32) bool {
        var waited: u32 = 0;
        while (!self.done.load(.acquire)) : (waited += 5) {
            if (waited >= ms) return false;
            sys.sleepMs(5);
        }
        return true;
    }
};

test "a call queued behind a close returns SILO_HANDLE_CLOSED without reaching the engine" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-queued");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    // In the engine's place, a socket that takes connections and never answers.
    try r.stop(gpa);
    var sock_buf: sys.PathBuf = undefined;
    const listen_fd = try io.socket.listen(try loop.datadir.socketPathOf(&sock_buf, tmp.path()));
    defer sys.close(listen_fd);
    var first: Queued = .{ .handle = a };
    const t1 = try std.Thread.spawn(.{}, Queued.setup, .{&first});
    // Once it connected there, the first call waits for a welcome, holding the handle's lock.
    try testing.expect(try io.socket.pollReadable(listen_fd, 5000));
    const conn = (try io.socket.acceptNext(listen_fd)) orelse return error.TestUnexpectedResult;
    defer sys.close(conn);
    // The second takes the handle, then waits behind the first.
    var second: Queued = .{ .handle = a };
    const t2 = try std.Thread.spawn(.{}, Queued.start, .{&second});
    var tries: u32 = 0;
    while (silo.callsIn(a) < 2) : (tries += 1) {
        if (tries > 5000) return error.Timeout;
        sys.sleepMs(1);
    }
    try testing.expect(!first.done.load(.acquire));
    try expectOk(silo.silo_client_close(a));
    // The first gives up at once, though its retries had seconds left.
    const prompt = first.returnedWithin(1000);
    t1.join();
    t2.join();
    if (!prompt) std.debug.print("the first call went on retrying after the close\n", .{});
    try testing.expect(prompt);
    try testing.expect(first.status.code != 0);
    try expectOk(silo.silo_buf_free(&first.status.message));
    // The second never reached the client: closed, not unreachable, and nothing connected for it.
    try expectCode(@backingInt(silo.Code.handle_closed), second.status);
    try testing.expect(!try io.socket.pollReadable(listen_fd, 0));
}

/// An engine at the socket that welcomes and registers, then holds the call it is sent until
/// the test lets it go: it reads the request only then, or reads it at once and replies only
/// then. Its reply accepts the call.
const HeldCallEngine = struct {
    listen_fd: sys.Fd,
    buf: *io.socket.FrameBuf,
    reply: *api.ReplyBody,
    /// Whether the request is read only once the engine is let go.
    read_late: bool,
    thread: std.Thread = undefined,
    /// The request is on the engine's side of the socket, read or not.
    holding: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    /// The engine read the request whole and wrote its acceptance.
    replied: std.atomic.Value(bool) = .init(false),

    fn serve(self: *HeldCallEngine) void {
        self.run() catch |err| std.debug.print("the held engine: {t}\n", .{err});
    }

    fn expectKind(self: *HeldCallEngine, fd: sys.Fd, kind: api.Kind) !api.Header {
        var count: u64 = 0;
        return switch (io.socket.readFrame(fd, self.buf, &count)) {
            .message => |m| if (m.header.kind == kind) m.header else error.UnexpectedKind,
            .closed, .bad, .refuse => error.Closed,
        };
    }

    fn waitReleased(self: *HeldCallEngine) !void {
        var waited: u32 = 0;
        while (!self.released.load(.acquire)) : (waited += 1) {
            if (waited > 5000) return error.Timeout;
            sys.sleepMs(1);
        }
    }

    fn run(self: *HeldCallEngine) !void {
        if (!try io.socket.pollReadable(self.listen_fd, 5000)) return error.Timeout;
        const fd = (try io.socket.acceptNext(self.listen_fd)) orelse return error.Timeout;
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        _ = try self.expectKind(fd, .hello);
        const w: api.Welcome = .{ .version = api.version, .history = @fromBackingInt(0xc105e), .last_event = @fromBackingInt(0), .nonce = @splat(0) };
        try io.socket.sendMessage(fd, self.buf, .welcome, 0, 0, &io.socket.no_nonce, &w);
        _ = try self.expectKind(fd, .register);
        const r: api.Registered = .{ .session = @fromBackingInt(1) };
        try io.socket.sendMessage(fd, self.buf, .registered, 1, 0, &io.socket.no_nonce, &r);
        if (!try io.socket.pollReadable(fd, 5000)) return error.Timeout;
        var request: api.Header = undefined;
        if (self.read_late) {
            self.holding.store(true, .release);
            try self.waitReleased();
            request = try self.expectKind(fd, .request);
        } else {
            request = try self.expectKind(fd, .request);
            self.holding.store(true, .release);
            try self.waitReleased();
        }
        self.reply.* = .{ .call = .{ .accepted = .{ .op = @fromBackingInt(7) } } };
        // The client's side is shut: the write may fail, or land where nothing reads it.
        io.socket.sendMessage(fd, self.buf, .reply, request.session, request.number, &io.socket.no_nonce, self.reply) catch {};
        self.replied.store(true, .release);
    }
};

/// A call written whole, held by the engine, then its handle closed and the engine let go.
fn heldCallClosed(read_late: bool) !void {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-held-close");
    defer tmp.remove();
    var pbuf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&pbuf, "run"));
    var engine_at: HeldCallEngine = .{
        .listen_fd = try io.socket.listen(try loop.datadir.socketPathOf(&pbuf, tmp.path())),
        .buf = try gpa.create(io.socket.FrameBuf),
        .reply = try gpa.create(api.ReplyBody),
        .read_late = read_late,
    };
    defer {
        sys.close(engine_at.listen_fd);
        gpa.destroy(engine_at.buf);
        gpa.destroy(engine_at.reply);
    }
    engine_at.thread = try std.Thread.spawn(.{}, HeldCallEngine.serve, .{&engine_at});
    var joined = false;
    defer if (!joined) {
        engine_at.released.store(true, .release);
        engine_at.thread.join();
    };
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    var call: Queued = .{ .handle = a };
    var caller: ?std.Thread = null;
    var spawned = false;
    var closed = false;
    var status_freed = false;
    // Every way out closes the handle, which wakes the call, lets the engine go, joins both
    // threads and frees the call's status, before anything they point to goes.
    defer {
        if (!closed) _ = silo.silo_client_close(a);
        if (!joined) {
            engine_at.released.store(true, .release);
            engine_at.thread.join();
            joined = true;
        }
        if (caller) |th| th.join();
        if (spawned and !status_freed) _ = silo.silo_buf_free(&call.status.message);
    }
    caller = try std.Thread.spawn(.{}, Queued.start, .{&call});
    spawned = true;
    var tries: u32 = 0;
    while (!engine_at.holding.load(.acquire)) : (tries += 1) {
        if (tries > 5000) return error.Timeout;
        sys.sleepMs(1);
    }
    try testing.expect(!call.done.load(.acquire));
    try expectOk(silo.silo_client_close(a));
    closed = true;
    engine_at.released.store(true, .release);
    engine_at.thread.join();
    joined = true;
    caller.?.join();
    caller = null;
    try testing.expect(engine_at.replied.load(.acquire));
    if (call.status.code != @backingInt(api.ErrorCode.outcome_unknown)) {
        std.debug.print("a call closed while the engine held it ended with {d} ({s}), not SILO_OUTCOME_UNKNOWN\n", .{ call.status.code, bufText(&call.status.message) });
        return error.TestUnexpectedResult;
    }
    status_freed = true;
    try expectOk(silo.silo_buf_free(&call.status.message));
    try testing.expectEqual(@as(usize, 0), silo.liveBuffers());
    // The closed handle connected nowhere again.
    try testing.expect(!try io.socket.pollReadable(engine_at.listen_fd, 0));
}

test "a call whose request the engine reads after its handle was closed returns SILO_OUTCOME_UNKNOWN, never an acceptance" {
    try heldCallClosed(true);
}

test "a call whose acceptance the engine writes after its handle was closed returns SILO_OUTCOME_UNKNOWN, never an acceptance" {
    try heldCallClosed(false);
}

const Pending = struct {
    handle: silo.SiloClient,
    status: silo.SiloStatus = undefined,
    accepted: silo.SiloAccepted = undefined,

    fn run(self: *Pending) void {
        self.status = silo.silo_computers_setup(self.handle, str("main"), h.SILO_NETWORK_LIMITED, &self.accepted);
    }
};

test "a call sent again after the engine stopped mid-call is carried out once" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-retry");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    // The engine stops right after it flushes the setup, the second input after the register,
    // before its reply leaves.
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .crash_after_flushes = 2 });
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);

    var pending: Pending = .{ .handle = a };
    const t = try std.Thread.spawn(.{}, Pending.run, .{&pending});
    try r.waitCrash(gpa);
    r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    t.join();
    try expectOk(pending.status);
    try testing.expectEqual(@as(u64, 1), pending.accepted.computer);
    try support.waitIdle(tmp.path());

    // One computer, set up once.
    const st = r.engine.state();
    try testing.expectEqual(@as(u16, 1), st.computers.len);
    try testing.expectEqual(api.ComputerState.stopped, st.computers.items[0].state);
    try testing.expectEqual(@as(u64, 2), st.next.computer);
    var acc: silo.SiloAccepted = undefined;
    try expectCode(@backingInt(api.ErrorCode.invalid_input), silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    stopped = true;
    try r.stop(gpa);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

/// Fails if a directory a bundle was made in is left beside `dir`'s entries.
fn expectNothingStaged(dir: [:0]const u8) !void {
    const names = try sys.listDir(gpa, dir);
    defer sys.freeNames(gpa, names);
    for (names) |n| try testing.expect(!std.mem.startsWith(u8, n, ".silo-export-"));
}

test "a receipt exports from the C interface as the engine renders it" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-receipt");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);

    var acc: silo.SiloAccepted = undefined;
    try expectOk(silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    const main = acc.computer;
    try support.waitIdle(tmp.path());
    try expectOk(silo.silo_checkpoints_create(a, main, str("before"), &acc));
    const first = acc.checkpoint;
    try support.waitIdle(tmp.path());
    try expectOk(silo.silo_network_allow_host(a, main, str("pypi.org"), &acc));
    try support.waitIdle(tmp.path());
    try expectOk(silo.silo_checkpoints_create(a, main, no_str, &acc));
    const second = acc.checkpoint;
    try support.waitIdle(tmp.path());

    var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    try expectOk(silo.silo_checkpoints_list(a, main, &out));
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "\"label\":\"before\"") != null);
    try expectOk(silo.silo_buf_free(&out));
    try expectOk(silo.silo_receipts_list(a, main, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "\"to\":2") != null);
    try expectOk(silo.silo_buf_free(&out));

    try expectOk(silo.silo_receipts_export(a, second, h.SILO_EXPORT_MARKDOWN, false, false, no_str, &out));
    const md = try gpa.dupe(u8, bufText(&out));
    defer gpa.free(md);
    try expectOk(silo.silo_buf_free(&out));
    try testing.expect(std.mem.startsWith(u8, md, "# Receipt 2\n"));
    try testing.expect(std.mem.indexOf(u8, md, "host_allowed") != null);
    try testing.expect(std.mem.indexOf(u8, md, "## Reports (unverified)") != null);
    // The same receipt exports to the same bytes.
    try expectOk(silo.silo_receipts_export(a, second, h.SILO_EXPORT_MARKDOWN, false, false, no_str, &out));
    try testing.expectEqualStrings(md, bufText(&out));
    try expectOk(silo.silo_buf_free(&out));

    try expectOk(silo.silo_receipts_export(a, second, h.SILO_EXPORT_JSONL, true, true, no_str, &out));
    try testing.expect(std.mem.startsWith(u8, bufText(&out), "{\"v\":2,\"kind\":\"receipt\",\"receipt\":2,"));
    try expectOk(silo.silo_buf_free(&out));

    // The engine writes exports outside its own data.
    var out_dir = try support.TmpDir.make("c-receipt-out");
    defer out_dir.remove();
    var inside_buf: sys.PathBuf = undefined;
    try expectCode(@backingInt(api.ErrorCode.not_allowed), silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, true, true, str(try tmp.sub(&inside_buf, "export")), &out));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), silo.silo_receipts_export(a, second, h.SILO_EXPORT_MARKDOWN, false, false, str("relative/receipt.md"), &out));
    // A directory that holds the data is refused: a bundle put there would move the data.
    const parent = std.fs.path.dirname(tmp.path()).?;
    try expectCode(@backingInt(api.ErrorCode.not_allowed), silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, false, false, str(parent), &out));
    // On a volume that ignores case, the data directory written in other case is still it.
    const base = std.fs.path.basename(tmp.path());
    var upper_name: [96]u8 = undefined;
    const up = std.ascii.upperString(upper_name[0..base.len], base);
    var upper_dir_buf: sys.PathBuf = undefined;
    const upper_dir = try sys.pathZ(&upper_dir_buf, "{s}/{s}", .{ parent, up });
    const ignores_case = if (sys.stat(upper_dir)) |_| true else |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => false,
    };
    if (ignores_case) {
        var upper_buf: sys.PathBuf = undefined;
        try expectCode(@backingInt(api.ErrorCode.not_allowed), silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, false, false, str(try sys.pathZ(&upper_buf, "{s}/export", .{upper_dir})), &out));
    }
    var dest_buf: sys.PathBuf = undefined;
    const dest = try out_dir.sub(&dest_buf, "export");
    try expectCode(@backingInt(silo.Code.invalid_argument), silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, false, false, no_str, &out));
    try expectOk(silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, true, true, str(dest), &out));
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "\"kind\":\"written\"") != null);
    try expectOk(silo.silo_buf_free(&out));
    // A second export of the bundle takes the place of the first in one step.
    try expectOk(silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, false, true, str(dest), &out));
    try expectOk(silo.silo_buf_free(&out));
    var gone_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&gone_buf, "{s}/record.jsonl", .{dest})));
    var diffs_buf: sys.PathBuf = undefined;
    const diffs = try sys.readFileAlloc(gpa, try sys.pathZ(&diffs_buf, "{s}/diffs.json", .{dest}), 1 << 20);
    defer gpa.free(diffs);
    try testing.expect(std.mem.startsWith(u8, diffs, "{\"v\":2,\"diffs\":["));
    try expectOk(silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, true, true, str(dest), &out));
    try expectOk(silo.silo_buf_free(&out));
    var file_buf: sys.PathBuf = undefined;
    const md_file = try sys.readFileAlloc(gpa, try sys.pathZ(&file_buf, "{s}/receipt.md", .{dest}), 1 << 20);
    defer gpa.free(md_file);
    try testing.expectEqualStrings(md, md_file);
    for ([_][]const u8{ "record.jsonl", "diffs.json" }) |name| {
        _ = try sys.stat(try sys.pathZ(&file_buf, "{s}/{s}", .{ dest, name }));
    }

    // A bundle takes the place of an empty directory or of an earlier bundle, never of a
    // directory that holds anything else: the swap would hide it and remove its files named as a
    // bundle's. Exported by receipt or between two checkpoints, the directory stays as it was.
    const Kept = enum { file, directory, link };
    const kept = [_]struct { name: []const u8, kind: Kept }{
        .{ .name = "notes.txt", .kind = .file },
        .{ .name = "sub", .kind = .directory },
        .{ .name = "diffs.json", .kind = .directory },
        .{ .name = "receipt.md", .kind = .link },
    };
    for (kept, 0..) |k, i| {
        var name_buf: [32]u8 = undefined;
        var held_buf: sys.PathBuf = undefined;
        const held = try out_dir.sub(&held_buf, try std.fmt.bufPrint(&name_buf, "held-{d}", .{i}));
        try sys.mkdirExclusive(held);
        // A file of the user's beside what is kept, named as a bundle's.
        try sys.writeFileAtomic(held, "record.jsonl", "mine\n");
        var entry_buf: sys.PathBuf = undefined;
        const entry = try sys.pathZ(&entry_buf, "{s}/{s}", .{ held, k.name });
        switch (k.kind) {
            .file => try sys.writeFileAtomic(held, k.name, "mine\n"),
            .directory => try sys.mkdirExclusive(entry),
            .link => try testing.expectEqual(@as(c_int, 0), std.c.symlink("record.jsonl", entry.ptr)),
        }
        try expectCode(@backingInt(api.ErrorCode.not_allowed), silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, true, true, str(held), &out));
        try expectCode(@backingInt(api.ErrorCode.not_allowed), silo.silo_receipts_export_between(a, main, first, second, h.SILO_EXPORT_BUNDLE, true, true, str(held), &out));
        const names = try sys.listDir(gpa, held);
        defer sys.freeNames(gpa, names);
        try testing.expectEqual(@as(usize, 2), names.len);
        const mine = try sys.readFileAlloc(gpa, try sys.pathZ(&file_buf, "{s}/record.jsonl", .{held}), 1 << 10);
        defer gpa.free(mine);
        try testing.expectEqualStrings("mine\n", mine);
        if (k.kind == .file) {
            const notes = try sys.readFileAlloc(gpa, entry, 1 << 10);
            defer gpa.free(notes);
            try testing.expectEqualStrings("mine\n", notes);
        }
        const info = try sys.stat(entry);
        try testing.expectEqual(@as(sys.Info.Kind, switch (k.kind) {
            .file => .file,
            .directory => .directory,
            .link => .symlink,
        }), info.kind);
    }
    try expectNothingStaged(out_dir.path());
    // A directory that holds files named as a bundle's but no receipt.md, one that cannot be
    // read, and one whose receipt.md is not a regular file are not earlier bundles.
    {
        var only_buf: sys.PathBuf = undefined;
        const only = try out_dir.sub(&only_buf, "only-record");
        try sys.mkdirExclusive(only);
        try sys.writeFileAtomic(only, "record.jsonl", "mine\n");
        try expectCode(@backingInt(api.ErrorCode.not_allowed), silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, true, true, str(only), &out));
        const mine = try sys.readFileAlloc(gpa, try sys.pathZ(&file_buf, "{s}/record.jsonl", .{only}), 1 << 10);
        defer gpa.free(mine);
        try testing.expectEqualStrings("mine\n", mine);
        const names = try sys.listDir(gpa, only);
        defer sys.freeNames(gpa, names);
        try testing.expectEqual(@as(usize, 1), names.len);
    }
    // Root reads every directory, whatever its mode.
    if (sys.geteuid() != 0) {
        var shut_buf: sys.PathBuf = undefined;
        const shut = try out_dir.sub(&shut_buf, "unreadable");
        try sys.mkdirExclusive(shut);
        try sys.chmod(shut, 0);
        defer sys.chmod(shut, 0o700) catch |err| switch (err) {
            error.WriteFailed => @panic("the test directory cannot be given back its mode"),
        };
        try expectCode(@backingInt(api.ErrorCode.not_allowed), silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, false, false, str(shut), &out));
    }
    {
        var fifo_dir_buf: sys.PathBuf = undefined;
        const fifo_dir = try out_dir.sub(&fifo_dir_buf, "fifo");
        try sys.mkdirExclusive(fifo_dir);
        var fifo_buf: sys.PathBuf = undefined;
        const fifo = try sys.pathZ(&fifo_buf, "{s}/receipt.md", .{fifo_dir});
        try testing.expectEqual(@as(c_int, 0), mkfifo(fifo.ptr, 0o600));
        try expectCode(@backingInt(api.ErrorCode.not_allowed), silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, false, false, str(fifo_dir), &out));
        try testing.expectEqual(sys.Info.Kind.other, (try sys.stat(fifo)).kind);
    }
    try expectNothingStaged(out_dir.path());
    // An empty directory takes a bundle, by receipt and between two checkpoints.
    for (0..2) |i| {
        var name_buf: [32]u8 = undefined;
        var empty_buf: sys.PathBuf = undefined;
        const empty = try out_dir.sub(&empty_buf, try std.fmt.bufPrint(&name_buf, "empty-{d}", .{i}));
        try sys.mkdirExclusive(empty);
        if (i == 0) {
            try expectOk(silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, false, false, str(empty), &out));
        } else {
            try expectOk(silo.silo_receipts_export_between(a, main, first, second, h.SILO_EXPORT_BUNDLE, false, false, str(empty), &out));
        }
        try expectOk(silo.silo_buf_free(&out));
        _ = try sys.stat(try sys.pathZ(&file_buf, "{s}/receipt.md", .{empty}));
    }
    try expectNothingStaged(out_dir.path());
    // A file or a link at the path is never written over by a bundle.
    try sys.writeFileAtomic(out_dir.path(), "plain", "mine\n");
    var plain_buf: sys.PathBuf = undefined;
    const plain = try out_dir.sub(&plain_buf, "plain");
    try expectCode(@backingInt(api.ErrorCode.invalid_input), silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, false, false, str(plain), &out));
    {
        const mine = try sys.readFileAlloc(gpa, plain, 1 << 10);
        defer gpa.free(mine);
        try testing.expectEqualStrings("mine\n", mine);
    }
    var link_buf: sys.PathBuf = undefined;
    const link = try out_dir.sub(&link_buf, "link");
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(dest.ptr, link.ptr));
    try expectCode(@backingInt(api.ErrorCode.not_allowed), silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, false, false, str(link), &out));
    try testing.expectEqual(sys.Info.Kind.symlink, (try sys.stat(link)).kind);
    // The bundle the link points to keeps every file of its last export.
    for ([_][]const u8{ "receipt.md", "record.jsonl", "diffs.json" }) |name| {
        try testing.expectEqual(sys.Info.Kind.file, (try sys.stat(try sys.pathZ(&file_buf, "{s}/{s}", .{ dest, name }))).kind);
    }
    try expectNothingStaged(out_dir.path());
    try expectCode(@backingInt(api.ErrorCode.unknown_receipt), silo.silo_receipts_export(a, 99, h.SILO_EXPORT_MARKDOWN, false, false, no_str, &out));
    stopped = true;
    try r.stop(gpa);
}

test "silo_secrets_add wipes the caller's copy of the value" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-secret");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);

    var value = "ghp_0123456789abcdef".*;
    const hosts = [_]silo.SiloStr{str("api.github.com")};
    var acc: silo.SiloAccepted = undefined;
    try expectOk(silo.silo_secrets_add(a, str("github"), &hosts, hosts.len, &value, value.len, &acc));
    try testing.expect(acc.secret != 0);
    try testing.expect(std.mem.indexOf(u8, bufText(&acc.details_json), "\"secret_name\":\"github\"") != null);
    try expectOk(silo.silo_buf_free(&acc.details_json));
    for (value) |byte| try testing.expectEqual(@as(u8, 0), byte);

    // A refused add wipes it too.
    var again = "ghp_other".*;
    try expectCode(@backingInt(api.ErrorCode.duplicate_secret_name), silo.silo_secrets_add(a, str("github"), &hosts, hosts.len, &again, again.len, &acc));
    for (again) |byte| try testing.expectEqual(@as(u8, 0), byte);

    var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    try expectOk(silo.silo_secrets_list(a, &out));
    defer _ = silo.silo_buf_free(&out);
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "\"github\"") != null);
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "ghp_") == null);
    stopped = true;
    try r.stop(gpa);
}

fn seqOf(snapshot: []const u8) !u64 {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, snapshot, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, api.version), parsed.value.object.get("v").?.integer);
    return @intCast(parsed.value.object.get("seq").?.integer);
}

/// How far below a thread's first frame its stack is searched: well within the 512 KiB it is
/// started with.
const scanned_stack = 384 * 1024;

const SecretScan = struct {
    data: []const u8,
    name: []const u8,
    host: []const u8 = "api.github.com",
    /// The status the call ends with: 0 when it is carried out, else the refusal it gets before
    /// it is sent.
    code: i32 = 0,
    /// Leaves part of the value on the stack after the call, as a call that forgot to wipe it
    /// would: the search must find it.
    plant: Plant,
    /// Where the stack holds 8 bytes of the value in a row: a whole copy, or a piece of one.
    pieces: usize = 0,
    failed: ?anyerror = null,
};

const scanned_value = "tok_SCAN_7781_value";

/// What a scan leaves of the value on the stack: nothing, a whole copy, or only 8 bytes of it
/// in a row, as a register spilled with part of the value would.
const Plant = enum { none, whole, piece };

/// Leaves a copy of `value` in a frame that returns without wiping it.
noinline fn leaveCopy(value: []const u8) void {
    var local: [64]u8 = undefined;
    @memcpy(local[0..value.len], value);
    std.mem.doNotOptimizeAway(&local);
}

fn addThenScanThread(s: *SecretScan) void {
    var first: u8 = 0;
    addThenScan(s, @intFromPtr(&first)) catch |err| {
        s.failed = err;
    };
}

/// The fewest bytes of the value in a row the search counts as a piece of it.
const piece_len = 8;

/// Adds a secret, then counts the places on the stack below this frame that hold 8 bytes of its
/// value in a row, before any other call writes over them: a register spilled with part of the
/// value counts as much as a whole copy. A copy the call's own later frames wrote over is not
/// seen.
fn addThenScan(s: *SecretScan, top: usize) !void {
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(s.data), &a));
    defer _ = silo.silo_client_close(a);
    var value = scanned_value.*;
    const hosts = [_]silo.SiloStr{str(s.host)};
    var acc: silo.SiloAccepted = undefined;
    const st = lib("silo_secrets_add")(a, str(s.name), &hosts, hosts.len, &value, value.len, &acc);
    switch (s.plant) {
        .none => {},
        .whole => leaveCopy(scanned_value),
        .piece => leaveCopy(scanned_value[5..][0..piece_len]),
    }
    var here: u8 = 0;
    const low = top - scanned_stack;
    const stack: [*]const volatile u8 = @ptrFromInt(low);
    var i: usize = 0;
    while (i + piece_len <= @intFromPtr(&here) - low) : (i += 1) {
        const found = for (0..scanned_value.len - piece_len + 1) |at| {
            var j: usize = 0;
            while (j < piece_len and stack[i + j] == scanned_value[at + j]) j += 1;
            if (j == piece_len) break true;
        } else false;
        if (found) s.pieces += 1;
    }
    if (s.code != 0) return expectCode(s.code, st);
    try expectOk(st);
    try expectOk(silo.silo_buf_free(&acc.details_json));
}

test "silo_secrets_add leaves no 8 bytes of the value in a row on the caller's stack" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-secret-stack");
    defer tmp.remove();
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const cases = [_]SecretScan{
        .{ .data = tmp.path(), .name = "scanned", .plant = .none },
        .{ .data = tmp.path(), .name = "planted", .plant = .whole },
        .{ .data = tmp.path(), .name = "piece", .plant = .piece },
        // Refused before it is sent, after the call was encoded and validated: a host the
        // engine does not take. A plant is found there too.
        .{ .data = tmp.path(), .name = "local", .host = "localhost", .code = @backingInt(api.ErrorCode.invalid_host), .plant = .none },
        .{ .data = tmp.path(), .name = "local-planted", .host = "localhost", .code = @backingInt(api.ErrorCode.invalid_host), .plant = .whole },
    };
    for (cases) |case| {
        var s = case;
        const thread = try spawnWithStack(app_thread_stack, addThenScanThread, .{&s});
        thread.join();
        if (s.failed) |err| return err;
        // A whole copy planted holds a piece of the value at each of its first bytes, and a
        // piece planted alone is found as well.
        const planted = switch (s.plant) {
            .none => false,
            .whole, .piece => true,
        };
        if ((s.pieces != 0) != planted) {
            std.debug.print("{s}: {d} places on the stack hold {d} bytes of the value in a row, with {t} planted\n", .{ s.name, s.pieces, piece_len, s.plant });
            return error.TestUnexpectedResult;
        }
    }
    stopped = true;
    try r.stop(gpa);
}

const RefuseScan = struct {
    client: *client_mod.Client,
    call: *const api.MutationCall,
    plant: Plant,
    code: ?api.ErrorCode = null,
    pieces: usize = 0,
};

fn refuseThenScanThread(s: *RefuseScan) void {
    var first: u8 = 0;
    refuseThenScan(s, @intFromPtr(&first));
}

/// Asks the client whether it refuses `s.call` before sending it, then counts the places on the
/// stack below this frame that hold 8 bytes of the value in a row. The call is on the heap: a
/// copy found on the stack is one checking it left there.
fn refuseThenScan(s: *RefuseScan, top: usize) void {
    s.code = s.client.refusedBeforeSending(s.call);
    switch (s.plant) {
        .none => {},
        .whole => leaveCopy(scanned_value),
        .piece => leaveCopy(scanned_value[5..][0..piece_len]),
    }
    var here: u8 = 0;
    const low = top - scanned_stack;
    const stack: [*]const volatile u8 = @ptrFromInt(low);
    var i: usize = 0;
    while (i + piece_len <= @intFromPtr(&here) - low) : (i += 1) {
        const found = for (0..scanned_value.len - piece_len + 1) |at| {
            var j: usize = 0;
            while (j < piece_len and stack[i + j] == scanned_value[at + j]) j += 1;
            if (j == piece_len) break true;
        } else false;
        if (found) s.pieces += 1;
    }
}

test "a secrets.add refused before it is sent leaves no 8 bytes of the value in a row on the stack" {
    var tmp = try support.TmpDir.make("c-secret-refused-stack");
    defer tmp.remove();
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .role = .app });
    defer cl.close();
    // On the heap, so that the only copies on the stack are those checking it made.
    const c = try gpa.create(api.MutationCall);
    defer gpa.destroy(c);
    for ([_]struct { name: []const u8, host: []const u8, code: api.ErrorCode }{
        // The name holds the value: refused before the call is encoded.
        .{ .name = "named_" ++ scanned_value, .host = "api.github.com", .code = .invalid_input },
        // A host the engine does not take: refused once the call is encoded and validated.
        .{ .name = "local", .host = "localhost", .code = .invalid_host },
    }) |case| for ([_]Plant{ .none, .whole }) |plant| {
        c.* = .{ .secrets = .{ .add = .{ .name = try .init(case.name), .allowed_hosts = .{}, .value = try .init(scanned_value) } } };
        defer std.crypto.secureZero(u8, std.mem.asBytes(c));
        try api.caseOf(api.SecretsMutation, "add", api.caseOf(api.MutationCall, "secrets", c)).allowed_hosts.append(try .init(case.host));
        var s: RefuseScan = .{ .client = cl, .call = c, .plant = plant };
        const thread = try spawnWithStack(app_thread_stack, refuseThenScanThread, .{&s});
        thread.join();
        try testing.expectEqual(@as(?api.ErrorCode, case.code), s.code);
        if ((s.pieces != 0) != (plant != .none)) {
            std.debug.print("{s}: {d} places on the stack hold {d} bytes of the value in a row, with {t} planted\n", .{ case.name, s.pieces, piece_len, plant });
            return error.TestUnexpectedResult;
        }
    };
    stopped = true;
    try r.stop(gpa);
}

test "a follow after a snapshot hands out the next event, never one past it" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-baseline");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    var b: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &b));
    defer _ = silo.silo_client_close(b);

    var round: usize = 0;
    while (round < 5) : (round += 1) {
        const snap = try snapshotOf(a);
        defer gpa.free(snap);
        const n = try seqOf(snap);
        // Another client changes the state after the snapshot.
        var acc: silo.SiloAccepted = undefined;
        if (round == 0) {
            try expectOk(silo.silo_computers_setup(b, str("main"), h.SILO_NETWORK_LIMITED, &acc));
        } else {
            // A host not yet allowed, so that the call changes the state.
            const hosts = [_][]const u8{ "", "pypi.org", "crates.io", "8.8.8.8", "registry.npmjs.org" };
            try expectOk(silo.silo_network_allow_host(b, 1, str(hosts[round]), &acc));
        }
        var f: silo.SiloFollow = undefined;
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            try expectOk(silo.silo_engine_follow(a, 100, &f));
            defer _ = silo.silo_buf_free(&f.events_json);
            if (f.kind == silo.follow_resync) break;
            if (f.kind == silo.follow_events) {
                // The first event handed out is the one right after the snapshot.
                const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&f.events_json), .{});
                defer parsed.deinit();
                try testing.expectEqual(@as(i64, api.version), parsed.value.object.get("v").?.integer);
                const first = parsed.value.object.get("events").?.array.items[0].object.get("seq").?.integer;
                try testing.expectEqual(@as(i64, @intCast(n + 1)), first);
                break;
            }
            if (tries > 100) {
                std.debug.print("round {d}: kind {d} seq {d} after snapshot at {d}\n", .{ round, f.kind, f.seq, n });
                return error.Timeout;
            }
        }
    }
    stopped = true;
    try r.stop(gpa);
}

const BlockedFollow = struct {
    handle: silo.SiloClient,
    status: silo.SiloStatus = undefined,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *BlockedFollow) void {
        var f: silo.SiloFollow = undefined;
        self.status = silo.silo_engine_follow(self.handle, -1, &f);
        _ = silo.silo_buf_free(&f.events_json);
        self.done.store(true, .release);
    }
};

test "a close or a stop wakes a call waiting on another thread" {
    try begin();
    var tmp = try support.TmpDir.make("c-wake");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    const snap = try snapshotOf(a);
    gpa.free(snap);

    // A follow that would wait for ever, woken by a close.
    var blocked: BlockedFollow = .{ .handle = a };
    const t = try std.Thread.spawn(.{}, BlockedFollow.run, .{&blocked});
    sys.sleepMs(100);
    if (blocked.done.load(.acquire)) std.debug.print("follow returned at once: {d}\n", .{blocked.status.code});
    try testing.expect(!blocked.done.load(.acquire));
    try expectOk(silo.silo_client_close(a));
    t.join();
    try testing.expect(blocked.status.code != 0);
    _ = silo.silo_buf_free(&blocked.status.message);
    try expectCode(@backingInt(silo.Code.handle_closed), silo.silo_client_close(a));

    // The same with the whole library stopped under it: the stop waits for the call.
    var c: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &c));
    try testing.expect(c > a);
    const snap2 = try snapshotOf(c);
    gpa.free(snap2);
    var blocked2: BlockedFollow = .{ .handle = c };
    const t2 = try std.Thread.spawn(.{}, BlockedFollow.run, .{&blocked2});
    sys.sleepMs(100);
    try expectCode(@backingInt(silo.Code.left_open), silo.silo_client_deinit());
    t2.join();
    try testing.expect(blocked2.done.load(.acquire));
    silo.useAllocator(null);

    // A handle is never issued twice, across a stop and a start.
    try begin();
    var d: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &d));
    try testing.expect(d > c);
    try expectCode(@backingInt(silo.Code.handle_closed), silo.silo_client_close(c));
    try expectOk(silo.silo_client_close(d));
    try end();
    stopped = true;
    try r.stop(gpa);
}

test "the record's kinds and limits, and the details of a secret" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-record");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    var acc: silo.SiloAccepted = undefined;
    try expectOk(silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    try support.waitIdle(tmp.path());

    var value = "tok_details".*;
    const hosts = [_]silo.SiloStr{str("api.github.com")};
    try expectOk(silo.silo_secrets_add(a, str("gh"), &hosts, hosts.len, &value, value.len, &acc));
    try expectOk(silo.silo_buf_free(&acc.details_json));
    const secret = acc.secret;
    try expectOk(silo.silo_secrets_attach(a, secret, 1, str("GH_TOKEN"), &acc));
    try testing.expect(std.mem.indexOf(u8, bufText(&acc.details_json), "silo-secret-") != null);
    try expectOk(silo.silo_buf_free(&acc.details_json));
    try support.waitIdle(tmp.path());

    const none: silo.SiloOptI64 = .{ .present = false, .value = 0 };
    var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    try expectOk(silo.silo_record_query(a, 1, none, none, .{ .present = false, .value = 0 }, h.SILO_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    try testing.expectEqual(@as(usize, 0), out.len);
    try expectOk(silo.silo_buf_free(&out));
    try expectOk(silo.silo_record_query(a, 1, none, none, .{ .present = true, .value = h.SILO_RECORD_KIND_CONTROL }, h.SILO_RECORD_FACT, .{ .present = true, .value = 2 }, .{ .present = false, .value = 0 }, &out));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, bufText(&out), "\n"));
    try expectOk(silo.silo_buf_free(&out));
    try expectOk(silo.silo_record_query(a, 1, none, none, .{ .present = true, .value = h.SILO_RECORD_KIND_REPORT }, h.SILO_RECORD_ALL, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    try testing.expectEqual(@as(usize, 0), out.len);
    try expectOk(silo.silo_buf_free(&out));
    try expectCode(@backingInt(api.ErrorCode.unknown_computer), silo.silo_ports_list(a, 99, &out));
    // The handle is checked before anything else, even for a query of no line.
    try expectCode(@backingInt(silo.Code.invalid_handle), silo.silo_record_query(a + 100, 1, none, none, .{ .present = false, .value = 0 }, h.SILO_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    stopped = true;
    try r.stop(gpa);
}

test "a query of no line still names an unknown computer" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-limit0");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    const none: silo.SiloOptI64 = .{ .present = false, .value = 0 };
    var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    defer _ = silo.silo_buf_free(&out);
    try expectCode(@backingInt(api.ErrorCode.unknown_computer), silo.silo_record_query(a, 99, none, none, .{ .present = false, .value = 0 }, h.SILO_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    stopped = true;
    try r.stop(gpa);
}

/// The engine's wall clock in the test below, which the test sets back as macOS can.
var stepped_wall_ns: std.atomic.Value(i64) = .init(0);

fn steppedWallNs(_: *anyopaque) sys.ClockError!i64 {
    return stepped_wall_ns.load(.acquire);
}

/// The seq and the time of one line a record query handed out.
const SeqTime = struct { seq: u64, time_ns: i64 };

/// The seq and the time of each line of `lines`, in order.
fn seqTimes(lines: []const u8) ![]SeqTime {
    var all: std.ArrayList(SeqTime) = .empty;
    errdefer all.deinit(gpa);
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(struct { seq: u64, time: []const u8 }, gpa, line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const time_ns = io.json.parseRfc3339(parsed.value.time) orelse return error.TestUnexpectedResult;
        try all.append(gpa, .{ .seq = parsed.value.seq, .time_ns = time_ns });
    }
    return all.toOwnedSlice(gpa);
}

/// The lines of `lines` after the one whose seq is `after`, as they are.
fn linesAfter(lines: []const u8, after: u64) ![]const u8 {
    var at: usize = 0;
    while (at < lines.len) {
        const stop = std.mem.indexOfScalarPos(u8, lines, at, '\n') orelse return error.TestUnexpectedResult;
        const one = try seqTimes(lines[at .. stop + 1]);
        defer gpa.free(one);
        if (one[0].seq > after) return lines[at..];
        at = stop + 1;
    }
    return lines[lines.len..];
}

test "a record query after a line hands out the lines past it, whatever the wall clock did" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-after-seq");
    defer tmp.remove();
    const t0: i64 = 1_800_000_000_000_000_000;
    stepped_wall_ns.store(t0, .release);
    var vtable = sys.real.vtable.*;
    vtable.wallNs = steppedWallNs;
    const ops: sys.Sys = .{ .ctx = sys.real.ctx, .vtable = &vtable };
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &ops });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    var acc: silo.SiloAccepted = undefined;
    try expectOk(silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    try support.waitIdle(tmp.path());

    const none: silo.SiloOptI64 = .{ .present = false, .value = 0 };
    const all_kinds: silo.SiloOptU64 = .{ .present = false, .value = 0 };
    const no_limit: silo.SiloOptU32 = .{ .present = false, .value = 0 };
    const from_start: silo.SiloOptU64 = .{ .present = false, .value = 0 };
    var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    defer _ = silo.silo_buf_free(&out);

    const held = try takeText(silo.silo_record_query(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, from_start, &out), &out);
    defer gpa.free(held);
    const held_lines = try seqTimes(held);
    defer gpa.free(held_lines);
    try testing.expect(held_lines.len > 0);
    const last_held = held_lines[held_lines.len - 1];

    // The wall clock steps back an hour; the lines written next are older than the last one held.
    stepped_wall_ns.store(t0 - 3_600 * std.time.ns_per_s, .release);
    try expectOk(silo.silo_network_allow_host(a, 1, str("pypi.org"), &acc));
    try support.waitIdle(tmp.path());
    try expectOk(silo.silo_network_revoke_host(a, 1, str("pypi.org"), &acc));
    try support.waitIdle(tmp.path());

    const whole = try takeText(silo.silo_record_query(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, from_start, &out), &out);
    defer gpa.free(whole);
    const whole_lines = try seqTimes(whole);
    defer gpa.free(whole_lines);
    try testing.expect(whole_lines.len > held_lines.len);
    const head = whole_lines[whole_lines.len - 1].seq;

    // From the last line's time, the new lines are not there: their times are before it.
    {
        const since = try takeText(silo.silo_record_query(a, 1, .{ .present = true, .value = last_held.time_ns }, none, all_kinds, h.SILO_RECORD_ALL, no_limit, from_start, &out), &out);
        defer gpa.free(since);
        const since_lines = try seqTimes(since);
        defer gpa.free(since_lines);
        for (since_lines) |l| try testing.expect(l.seq <= last_held.seq);
    }
    // After the last line's seq, they all are, in order, though older than the line before them.
    {
        const after = try takeText(silo.silo_record_query(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, .{ .present = true, .value = last_held.seq }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings(try linesAfter(whole, last_held.seq), after);
        const after_lines = try seqTimes(after);
        defer gpa.free(after_lines);
        try testing.expectEqual(whole_lines.len - held_lines.len, after_lines.len);
        for (after_lines, 1..) |l, i| {
            try testing.expectEqual(last_held.seq + i, l.seq);
            try testing.expect(l.time_ns < last_held.time_ns);
        }
    }
    // After 0 is the whole record.
    {
        const after = try takeText(silo.silo_record_query(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, .{ .present = true, .value = 0 }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings(whole, after);
    }
    // After the head, or past it, is no line, and no failure.
    inline for (.{ 0, 1, 1000 }) |past| {
        const after = try takeText(silo.silo_record_query(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, .{ .present = true, .value = head + past }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings("", after);
    }
    // With a limit, the first lines past it.
    {
        const after = try takeText(silo.silo_record_query(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, .{ .present = true, .value = 1 }, .{ .present = true, .value = last_held.seq }, &out), &out);
        defer gpa.free(after);
        const after_lines = try seqTimes(after);
        defer gpa.free(after_lines);
        try testing.expectEqual(@as(usize, 1), after_lines.len);
        try testing.expectEqual(last_held.seq + 1, after_lines[0].seq);
    }
    // With limit 0 and after_seq: no line, and no failure.
    {
        const after = try takeText(silo.silo_record_query(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = true, .value = last_held.seq }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings("", after);
    }
    // With a time too: only the lines that pass both filters.
    {
        try testing.expect(held_lines.len >= 2);
        const after = try takeText(silo.silo_record_query(a, 1, .{ .present = true, .value = t0 }, none, all_kinds, h.SILO_RECORD_ALL, no_limit, .{ .present = true, .value = held_lines[0].seq }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings(try linesAfter(held, held_lines[0].seq), after);
    }

    // A record of several pages, read from a line in the middle, with and without a limit.
    var opened: usize = 0;
    while (true) : (opened += 1) {
        try testing.expect(opened < 5_000);
        if (opened % 50 == 0) {
            const text = try takeText(silo.silo_record_query(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, from_start, &out), &out);
            defer gpa.free(text);
            if (text.len > 3 * @as(usize, api.RecordText.capacity)) break;
        }
        try expectOk(silo.silo_network_allow_host(a, 1, str("pypi.org"), &acc));
        try support.waitIdle(tmp.path());
        try expectOk(silo.silo_network_revoke_host(a, 1, str("pypi.org"), &acc));
        try support.waitIdle(tmp.path());
    }
    try support.waitIdle(tmp.path());
    const long = try takeText(silo.silo_record_query(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, from_start, &out), &out);
    defer gpa.free(long);
    const long_lines = try seqTimes(long);
    defer gpa.free(long_lines);
    const middle = long_lines[long_lines.len / 3].seq;
    const rest = try linesAfter(long, middle);
    try testing.expect(rest.len > api.RecordText.capacity);
    // Page by page: the pages, put together, are the same lines, and there is more than one.
    {
        var pages: Pages = .{};
        defer pages.deinit();
        try expectOk(silo.silo_record_query_pages(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, from_start, Pages.on, &pages));
        try testing.expect(pages.count > 1);
        try testing.expect(pages.each_ends_a_line);
        try testing.expectEqualStrings(long, pages.text.items);
    }
    {
        var pages: Pages = .{};
        defer pages.deinit();
        try expectOk(silo.silo_record_query_pages(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, .{ .present = true, .value = middle }, Pages.on, &pages));
        try testing.expectEqualStrings(rest, pages.text.items);
    }
    {
        const after = try takeText(silo.silo_record_query(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, .{ .present = true, .value = middle }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings(rest, after);
    }
    {
        const rest_lines = std.mem.count(u8, rest, "\n");
        const limit: u32 = @intCast(rest_lines - 1);
        const after = try takeText(silo.silo_record_query(a, 1, none, none, all_kinds, h.SILO_RECORD_ALL, .{ .present = true, .value = limit }, .{ .present = true, .value = middle }, &out), &out);
        defer gpa.free(after);
        const last_start = std.mem.lastIndexOfScalar(u8, rest[0 .. rest.len - 1], '\n').? + 1;
        try testing.expectEqualStrings(rest[0..last_start], after);
    }
    stopped = true;
    try r.stop(gpa);
}

test "a snapshot after an input that failed is the last whole state, and the next follow starts again" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-half");
    defer tmp.remove();
    const broken = [_]api.EventRecord{
        .{ .seq = @fromBackingInt(1), .ends_input = false, .event = .{ .secret_added = .{ .secret = @fromBackingInt(1), .name = try api.SecretName.init("s") } } },
        .{ .seq = @fromBackingInt(2), .ends_input = true, .event = .{ .secret_host = .{ .secret = @fromBackingInt(9), .host = try api.Host.init("pypi.org") } } },
    };
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{ &broken, &.{} });
    defer fake.stop();
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);

    const whole = try snapshotOf(a);
    defer gpa.free(whole);
    try testing.expectEqual(@as(u64, 0), try seqOf(whole));
    // The input that cannot be applied arrives: the follow fails, by name.
    var f: silo.SiloFollow = undefined;
    var st = silo.silo_engine_follow(a, 2000, &f);
    _ = silo.silo_buf_free(&f.events_json);
    try testing.expectEqual(@as(i32, @backingInt(silo.Code.protocol_violation)), st.code);
    _ = silo.silo_buf_free(&st.message);

    const after = try snapshotOf(a);
    defer gpa.free(after);
    if (!std.mem.eql(u8, whole, after)) std.debug.print("the snapshot after the input that failed is at event {d}: {s}\n", .{ try seqOf(after), after });
    try testing.expectEqualStrings(whole, after);
    // The caller holds a state the client can no longer follow from: the next follow says so.
    try expectOk(silo.silo_engine_follow(a, 2000, &f));
    _ = silo.silo_buf_free(&f.events_json);
    try testing.expectEqual(silo.follow_resync, f.kind);
}

test "the C interface is the app's: its calls and its follows say so" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-role");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{&.{}});
    defer fake.stop();
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    var f: silo.SiloFollow = undefined;
    try expectOk(silo.silo_engine_follow(a, 2000, &f));
    _ = silo.silo_buf_free(&f.events_json);
    var roles_buf: [16]api.ClientRole = undefined;
    const roles = fake.rolesSeen(&roles_buf);
    // One hello for the calls, one for the follower.
    try testing.expect(roles.len >= 2);
    for (roles) |role| try testing.expectEqual(api.ClientRole.app, role);
}

test "AUDIT-C: a follow that waits less than -1 ms is an invalid argument, and the process lives" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-timeout");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{&.{}});
    defer fake.stop();
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    var f: silo.SiloFollow = undefined;
    // The first follow makes the follower; the waits come after it.
    try expectOk(silo.silo_engine_follow(a, 0, &f));
    try expectOk(silo.silo_buf_free(&f.events_json));
    for ([_]i32{ -2, -1000, std.math.minInt(i32) }) |timeout_ms| {
        try expectCode(@backingInt(silo.Code.invalid_argument), silo.silo_engine_follow(a, timeout_ms, &f));
        try testing.expectEqual(silo.follow_none, f.kind);
        try testing.expect(f.events_json.ptr == null);
    }
    // The handle still follows.
    try expectOk(silo.silo_engine_follow(a, 0, &f));
    try expectOk(silo.silo_buf_free(&f.events_json));
}

test "AUDIT-M: a call sent again after a drop and answered session_evicted or number_too_low has an unknown outcome" {
    for ([_]api.ErrorCode{ .session_evicted, .number_too_low }) |code| {
        try begin();
        defer endChecked();
        var tmp = try support.TmpDir.make("c-retry-refused");
        defer tmp.remove();
        const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{});
        defer fake.stop();
        // The first send is carried out, and the connection drops before its reply. When it is
        // sent again the engine no longer knows the session, or took a later number since: it
        // cannot give the first reply.
        fake.answerRequests(&.{ .close, .{ .reply = .{ .refused = code } } });
        var a: silo.SiloClient = 0;
        try expectOk(silo.silo_client_open(str(tmp.path()), &a));
        defer _ = silo.silo_client_close(a);
        var acc: silo.SiloAccepted = undefined;
        try expectCode(@backingInt(api.ErrorCode.outcome_unknown), silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
        // The number is never used for another call: the next goes in a session of its own.
        try expectCode(@backingInt(api.ErrorCode.not_supported_in_mvp), silo.silo_computers_setup(a, str("other"), h.SILO_NETWORK_LIMITED, &acc));
        var seen_buf: [16][2]u64 = undefined;
        const seen = fake.requestsSeen(&seen_buf);
        try testing.expectEqual(@as(usize, 3), seen.len);
        try testing.expectEqualSlices(u64, &.{ 1, 1 }, &seen[1]);
        try testing.expectEqualSlices(u64, &.{ 2, 1 }, &seen[2]);
    }
}

test "AUDIT-N: a call whose reply does not read leaves its number to no other call" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-garbled");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{});
    defer fake.stop();
    // The engine took the call, and its reply does not read: the call may have been carried out.
    fake.answerRequests(&.{.garbage});
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    var acc: silo.SiloAccepted = undefined;
    try expectCode(@backingInt(silo.Code.protocol_violation), silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    try expectCode(@backingInt(api.ErrorCode.not_supported_in_mvp), silo.silo_network_allow_host(a, 1, str("pypi.org"), &acc));
    var seen_buf: [16][2]u64 = undefined;
    const seen = fake.requestsSeen(&seen_buf);
    try testing.expectEqual(@as(usize, 2), seen.len);
    try testing.expectEqualSlices(u64, &.{ 1, 1 }, &seen[0]);
    // Not number 1 of session 1 again, which the engine would refuse as content_differs.
    try testing.expectEqualSlices(u64, &.{ 2, 1 }, &seen[1]);
}

test "AUDIT-N: a call that runs out of memory once it was sent leaves the next call its own number" {
    var tmp = try support.TmpDir.make("eng-oom-after-send");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    const cl = try client_mod.Client.open(failing.allocator(), tmp.path(), .{});
    defer cl.close();
    // Every allocation from here fails: none may come between the call leaving and its reply.
    failing.fail_index = failing.alloc_index;
    const setup: api.MutationCall = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } };
    _ = cl.call(&setup) catch |err| switch (err) {
        error.OutOfMemory => {},
        else => return err,
    };
    failing.fail_index = std.math.maxInt(usize);
    try support.waitIdle(tmp.path());
    // The engine carried the setup out: an unrelated call is carried out too, never refused
    // as a repeat of it.
    const allow: api.MutationCall = .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("pypi.org") } } };
    const reply = try cl.call(&allow);
    switch (reply) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("the next call was refused: {t}\n", .{code});
            return error.TestUnexpectedResult;
        },
    }
    stopped = true;
    try r.stop(gpa);
}

test "a call after an unknown outcome opens its session on a new connection when the engine closed the one it had" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-unknown-idle");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{});
    defer fake.stop();
    // The first send is carried out and the connection drops before its reply. Sent again, the
    // call finds its session evicted: its outcome is unknown, and its connection stays open.
    fake.answerRequests(&.{ .close, .{ .reply = .{ .refused = .session_evicted } } });
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    var acc: silo.SiloAccepted = undefined;
    try expectCode(@backingInt(api.ErrorCode.outcome_unknown), silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    // The engine closes that connection, idle since.
    fake.closeConnections();
    // Every call after it is answered: the first opens a session of its own on a new connection.
    for (0..3) |_| try expectCode(@backingInt(api.ErrorCode.not_supported_in_mvp), silo.silo_computers_setup(a, str("other"), h.SILO_NETWORK_LIMITED, &acc));
    var seen_buf: [16][2]u64 = undefined;
    const seen = fake.requestsSeen(&seen_buf);
    try testing.expectEqual(@as(usize, 5), seen.len);
    for ([_][2]u64{ .{ 1, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 2, 2 }, .{ 2, 3 } }, seen) |want, got| try testing.expectEqualSlices(u64, &want, &got);
}

fn closedIdle(e: *const loop.Engine) bool {
    return e.stats.load(.closed_idle) >= 1;
}

test "a call whose session was evicted and whose connection was closed while idle is carried out in a new session" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-evicted-idle");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .idle_timeout_ms = 300 });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    // As many clients as the engine keeps sessions, each opening one: the handle's session, used
    // longest ago, is evicted.
    for (0..engine.core.limits.sessions) |_| {
        const other = try client_mod.Client.open(gpa, tmp.path(), .{});
        other.close();
    }
    // The engine closes the handle's connection, idle too long.
    try support.waitFor(10_000, r.engine, closedIdle);
    // The call fails to leave on that connection, leaves on a new one, finds its session
    // evicted, and is carried out in a session of its own.
    var acc: silo.SiloAccepted = undefined;
    try expectOk(silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    try testing.expectEqual(@as(u64, 1), acc.computer);
    try support.waitIdle(tmp.path());
    try testing.expectEqual(@as(u16, 1), r.engine.state().computers.len);
    stopped = true;
    try r.stop(gpa);
}

/// A read on a handle whose engine is gone, which the client tries again and again.
const RetryingRead = struct {
    handle: silo.SiloClient,
    status: silo.SiloStatus = undefined,

    fn run(self: *RetryingRead) void {
        var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
        self.status = silo.silo_engine_status(self.handle, &out);
        _ = silo.silo_buf_free(&out);
    }
};

test "AUDIT-D: a close and a stop of the library end a call that waits for an engine that is gone, at once" {
    try begin();
    var tmp = try support.TmpDir.make("c-gone");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    var b: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &b));
    try r.stop(gpa);

    // The engine is gone: each read connects again, and again, for retries × retry_delay_ms.
    var on_a: RetryingRead = .{ .handle = a };
    const ta = try std.Thread.spawn(.{}, RetryingRead.run, .{&on_a});
    sys.sleepMs(250);
    var t0 = try sys.tryAwakeNs();
    try expectOk(silo.silo_client_close(a));
    ta.join();
    const close_ms = (try sys.tryAwakeNs() - t0) / std.time.ns_per_ms;
    try testing.expect(on_a.status.code != 0);
    _ = silo.silo_buf_free(&on_a.status.message);

    var on_b: RetryingRead = .{ .handle = b };
    const tb = try std.Thread.spawn(.{}, RetryingRead.run, .{&on_b});
    sys.sleepMs(250);
    t0 = try sys.tryAwakeNs();
    try expectCode(@backingInt(silo.Code.left_open), silo.silo_client_deinit());
    const deinit_ms = (try sys.tryAwakeNs() - t0) / std.time.ns_per_ms;
    tb.join();
    silo.useAllocator(null);
    try testing.expect(on_b.status.code != 0);
    if (close_ms >= 1000 or deinit_ms >= 1000) {
        std.debug.print("a close took {d} ms to end its call, a stop {d} ms\n", .{ close_ms, deinit_ms });
        return error.TestUnexpectedResult;
    }
}

// ---------------------------------------------------------------------------------------------
// Calls across an engine replaced, a follow that connects again, and a library that stops
// ---------------------------------------------------------------------------------------------

/// An engine that takes one call whole and goes away before it answers, and a newer engine at its
/// socket that speaks no version of the client's: an engine updated while a call was under way.
const ReplacedEngine = struct {
    listen_fd: sys.Fd,
    buf: *io.socket.FrameBuf,
    thread: std.Thread = undefined,
    /// Whether the first engine read the call whole.
    took_call: std.atomic.Value(bool) = .init(false),

    fn serve(self: *ReplacedEngine) void {
        self.first() catch |err| std.debug.print("the first engine: {t}\n", .{err});
        self.newer() catch |err| std.debug.print("the newer engine: {t}\n", .{err});
    }

    fn next(self: *ReplacedEngine) !sys.Fd {
        if (!try io.socket.pollReadable(self.listen_fd, 5000)) return error.Timeout;
        const fd = (try io.socket.acceptNext(self.listen_fd)) orelse return error.Timeout;
        io.socket.setTimeouts(fd, 5000);
        return fd;
    }

    fn expectKind(self: *ReplacedEngine, fd: sys.Fd, kind: api.Kind) !void {
        var count: u64 = 0;
        switch (io.socket.readFrame(fd, self.buf, &count)) {
            .message => |m| if (m.header.kind != kind) return error.UnexpectedKind,
            .closed, .bad, .refuse => return error.Closed,
        }
    }

    /// Welcomes, registers, and reads the call whole, then closes without a reply.
    fn first(self: *ReplacedEngine) !void {
        const fd = try self.next();
        defer sys.close(fd);
        try self.expectKind(fd, .hello);
        const w: api.Welcome = .{ .version = api.version, .history = @fromBackingInt(0xfa4e), .last_event = @fromBackingInt(0), .nonce = @splat(0) };
        try io.socket.sendMessage(fd, self.buf, .welcome, 0, 0, &io.socket.no_nonce, &w);
        try self.expectKind(fd, .register);
        const r: api.Registered = .{ .session = @fromBackingInt(1) };
        try io.socket.sendMessage(fd, self.buf, .registered, 1, 0, &io.socket.no_nonce, &r);
        try self.expectKind(fd, .request);
        self.took_call.store(true, .release);
    }

    /// Refuses the hello of the connection that comes next, as an engine of another version.
    fn newer(self: *ReplacedEngine) !void {
        const fd = try self.next();
        defer sys.close(fd);
        try self.expectKind(fd, .hello);
        const e: api.ErrorMsg = .{ .code = .version_unsupported };
        try io.socket.sendMessage(fd, self.buf, .error_msg, 0, 0, &io.socket.no_nonce, &e);
    }
};

test "W2B-2: a call an engine took whole before a newer one replaced it has an unknown outcome, whatever the newer one says" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-replaced");
    defer tmp.remove();
    var pbuf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&pbuf, "run"));
    var engine_at: ReplacedEngine = .{
        .listen_fd = try io.socket.listen(try loop.datadir.socketPathOf(&pbuf, tmp.path())),
        .buf = try gpa.create(io.socket.FrameBuf),
    };
    defer {
        sys.close(engine_at.listen_fd);
        gpa.destroy(engine_at.buf);
    }
    engine_at.thread = try std.Thread.spawn(.{}, ReplacedEngine.serve, .{&engine_at});
    defer engine_at.thread.join();
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    var acc: silo.SiloAccepted = undefined;
    var st = silo.silo_computers_start(a, 1, &acc);
    defer _ = silo.silo_buf_free(&st.message);
    try testing.expect(engine_at.took_call.load(.acquire));
    // The engine that went away read the call whole: it may have carried it out. What the
    // engine now at the socket speaks says nothing of that.
    if (st.code != @backingInt(api.ErrorCode.outcome_unknown)) {
        std.debug.print("a call the engine took whole ended with {d} ({s}), not SILO_OUTCOME_UNKNOWN\n", .{ st.code, bufText(&st.message) });
        return error.TestUnexpectedResult;
    }
}

/// A snapshot on a thread of its own, as the app's interface asks for one while another thread
/// follows.
const SnapshotCall = struct {
    handle: silo.SiloClient,
    status: silo.SiloStatus = undefined,
    out: silo.SiloBuf = .{ .ptr = null, .len = 0 },
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *SnapshotCall) void {
        self.status = silo.silo_engine_snapshot(self.handle, &self.out);
        self.done.store(true, .release);
    }
};

test "W2B-3: a snapshot never waits behind a follow that connects again to an engine that does not answer" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-wedged");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{});
    var fake_stopped = false;
    defer if (!fake_stopped) fake.stop();
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    var a_open = true;
    defer if (a_open) {
        _ = silo.silo_client_close(a);
    };
    // The follower is made, and the caller holds its state.
    const first = try snapshotOf(a);
    defer gpa.free(first);

    // The engine goes away, and its socket is taken by one that takes connections and never
    // answers them: an engine stopped in a debugger, or held up in a long write.
    fake.stop();
    fake_stopped = true;
    var pbuf: sys.PathBuf = undefined;
    const wedged = try io.socket.listen(try loop.datadir.socketPathOf(&pbuf, tmp.path()));
    defer sys.close(wedged);
    // A follow sees its connection closed; the next connects again, and waits for a welcome.
    var f: silo.SiloFollow = undefined;
    try expectOk(silo.silo_engine_follow(a, 0, &f));
    _ = silo.silo_buf_free(&f.events_json);
    var reconnecting: BlockedFollow = .{ .handle = a };
    const tf = try std.Thread.spawn(.{}, BlockedFollow.run, .{&reconnecting});
    sys.sleepMs(300);

    // The state the caller holds is there to hand out: a snapshot needs no engine.
    var snap: SnapshotCall = .{ .handle = a };
    const ts = try std.Thread.spawn(.{}, SnapshotCall.run, .{&snap});
    var waited: u32 = 0;
    while (!snap.done.load(.acquire) and waited < 1000) : (waited += 10) sys.sleepMs(10);
    const held = !snap.done.load(.acquire);
    // A close wakes the follow, and with it anything waiting behind it.
    try expectOk(silo.silo_client_close(a));
    a_open = false;
    tf.join();
    ts.join();
    _ = silo.silo_buf_free(&reconnecting.status.message);
    _ = silo.silo_buf_free(&snap.status.message);
    _ = silo.silo_buf_free(&snap.out);
    if (held) {
        std.debug.print("a snapshot still waited after {d} ms, behind a follow that connects again\n", .{waited});
        return error.TestUnexpectedResult;
    }
}

test "W2B-5: a call woken by silo_client_deinit returns a status whose message is still there to read" {
    try begin();
    var tmp = try support.TmpDir.make("c-stop-message");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var c: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &c));
    const snap = try snapshotOf(c);
    gpa.free(snap);
    var blocked: BlockedFollow = .{ .handle = c };
    const t = try std.Thread.spawn(.{}, BlockedFollow.run, .{&blocked});
    sys.sleepMs(100);
    try expectCode(@backingInt(silo.Code.left_open), silo.silo_client_deinit());
    t.join();
    silo.useAllocator(null);
    stopped = true;
    try r.stop(gpa);
    // The woken call returned after the stop: its status is its caller's, who reads its message
    // as the header says. A message the stop already freed would be memory no longer the
    // caller's, which the test's allocator fills with 0xaa.
    try testing.expect(blocked.status.code != 0);
    const message = bufText(&blocked.status.message);
    for (message) |ch| {
        if (!(std.ascii.isLower(ch) or ch == '_')) {
            std.debug.print("the message of a call woken by the stop reads {x}: memory the stop freed\n", .{message});
            return error.TestUnexpectedResult;
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Every exported function
// ---------------------------------------------------------------------------------------------

/// Every function the library exports, as the header declares them.
const exported = [_][]const u8{
    "silo_client_init",         "silo_client_deinit",           "silo_buf_free",           "silo_client_open",
    "silo_client_close",        "silo_engine_status",           "silo_engine_snapshot",    "silo_engine_follow",
    "silo_computers_setup",     "silo_computers_list",          "silo_computers_get",      "silo_computers_start",
    "silo_computers_stop",      "silo_computers_pause",         "silo_computers_resume",   "silo_computers_drop",
    "silo_computers_ssh_info",  "silo_network_set_mode",        "silo_network_allow_host", "silo_network_revoke_host",
    "silo_network_list_hosts",  "silo_secrets_add",             "silo_secrets_list",       "silo_secrets_attach",
    "silo_secrets_detach",      "silo_secrets_delete",          "silo_checkpoints_create", "silo_checkpoints_list",
    "silo_checkpoints_restore", "silo_checkpoints_fork",        "silo_checkpoints_diff",   "silo_links_list_pending",
    "silo_links_approve",       "silo_links_deny",              "silo_ports_list",         "silo_ports_open",
    "silo_ports_close",         "silo_record_query",            "silo_record_query_pages", "silo_record_head",
    "silo_record_verify",       "silo_receipts_list",           "silo_receipts_get",       "silo_receipts_get_between",
    "silo_receipts_export",     "silo_receipts_export_between",
};

fn isExported(comptime name: []const u8) bool {
    for (exported) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

test "the library exports the functions the header declares, and no other" {
    comptime {
        @setEvalBranchQuota(100_000);
        var count: usize = 0;
        for (@typeInfo(silo).@"struct".decl_names) |name| {
            if (!std.mem.startsWith(u8, name, "silo_")) continue;
            count += 1;
            if (!isExported(name)) @compileError("an exported function no test calls: " ++ name);
            if (!@hasDecl(h, name)) @compileError("an exported function the header does not declare: " ++ name);
        }
        if (count != exported.len) @compileError("the tests name a function the library does not export");
        for (@typeInfo(h).@"struct".decl_names) |name| {
            if (std.mem.startsWith(u8, name, "silo_") and !isExported(name)) @compileError("the header declares a function the library does not export: " ++ name);
        }
    }
    try testing.expectEqual(@as(usize, 46), exported.len);
}

/// Whether the library's type `Z` and the header's type `C` are the same to C: integers of one
/// size and sign, pointers to the same type with the same `const`, and structs of the same
/// fields at the same offsets.
fn sameToC(comptime Z: type, comptime C: type) bool {
    @setEvalBranchQuota(100_000);
    return switch (@typeInfo(Z)) {
        .int => |zi| switch (@typeInfo(C)) {
            .int => |ci| zi.bits == ci.bits and zi.signedness == ci.signedness,
            else => false,
        },
        .bool => C == bool,
        .void => C == void,
        .optional => |o| switch (@typeInfo(o.child)) {
            .pointer => sameToC(o.child, C),
            else => false,
        },
        .pointer => |zp| switch (@typeInfo(C)) {
            .pointer => |cp| zp.attrs.@"const" == cp.attrs.@"const" and (zp.child == anyopaque and cp.child == anyopaque or sameToC(zp.child, cp.child)),
            .optional => |co| sameToC(Z, co.child),
            else => false,
        },
        .@"struct" => |zs| switch (@typeInfo(C)) {
            .@"struct" => |cs| blk: {
                if (zs.layout != .@"extern" or cs.layout != .@"extern" or @sizeOf(Z) != @sizeOf(C)) break :blk false;
                if (zs.field_names.len != cs.field_names.len) break :blk false;
                for (zs.field_names, zs.field_types, cs.field_names, cs.field_types) |zn, zt, cn, ct| {
                    if (!std.mem.eql(u8, zn, cn) or @offsetOf(Z, zn) != @offsetOf(C, cn) or !sameToC(zt, ct)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        },
        // A callback the caller passes, such as `SiloRecordPageFn`.
        .@"fn" => |zf| switch (@typeInfo(C)) {
            .@"fn" => |cf| blk: {
                if (zf.param_types.len != cf.param_types.len or zf.attrs.varargs or cf.attrs.varargs) break :blk false;
                if (!std.meta.eql(zf.attrs.@"callconv", cf.attrs.@"callconv")) break :blk false;
                for (zf.param_types, cf.param_types) |zt, ct| {
                    if (!sameToC(zt.?, ct.?)) break :blk false;
                }
                break :blk sameToC(zf.return_type.?, cf.return_type.?);
            },
            else => false,
        },
        else => false,
    };
}

test "every function the library exports has the type the header declares" {
    comptime {
        @setEvalBranchQuota(1_000_000);
        for (exported) |name| {
            const z = @typeInfo(@TypeOf(@field(silo, name))).@"fn";
            const c = @typeInfo(@TypeOf(@field(h, name))).@"fn";
            if (z.param_types.len != c.param_types.len) @compileError(name ++ " takes another number of arguments than the header says");
            if (z.attrs.varargs or c.attrs.varargs) @compileError(name ++ " takes a variable number of arguments");
            if (!std.meta.eql(z.attrs.@"callconv", c.attrs.@"callconv")) @compileError(name ++ " is not called as the header says");
            for (z.param_types, c.param_types, 0..) |zt, ct, i| {
                if (!sameToC(zt.?, ct.?)) @compileError(std.fmt.comptimePrint("{s}: argument {d} is {s} in the library and {s} in the header", .{ name, i, @typeName(zt.?), @typeName(ct.?) }));
            }
            if (!sameToC(z.return_type.?, c.return_type.?)) @compileError(name ++ " returns another type than the header says");
        }
    }
    // The comparison itself tells types apart.
    try testing.expect(comptime sameToC(silo.SiloStatus, h.SiloStatus));
    try testing.expect(comptime !sameToC(silo.SiloOptU32, h.SiloOptU64));
    try testing.expect(comptime !sameToC(i32, u32));
    try testing.expect(comptime !sameToC(*silo.SiloBuf, [*c]const h.SiloBuf));
    try testing.expect(comptime !sameToC(silo.SiloOptI64, h.SiloOptU64));
    try testing.expect(comptime sameToC(silo.SiloRecordPageFn, h.SiloRecordPageFn));
    try testing.expect(comptime !sameToC(*const fn ([*c]const u8, u32, ?*anyopaque) callconv(.c) void, h.SiloRecordPageFn));
}

/// Which exported functions the test below called.
var called: [exported.len]bool = @splat(false);

/// The exported function `name`, noted as called.
fn lib(comptime name: []const u8) *const @TypeOf(@field(silo, name)) {
    const index = comptime for (exported, 0..) |known, i| {
        if (std.mem.eql(u8, known, name)) break i;
    } else @compileError("not an exported function: " ++ name);
    called[index] = true;
    // Read back through a volatile pointer, so each call goes to the exported function as the
    // app's do, never inlined into the test, whose stack it then runs on.
    var entry: *const @TypeOf(@field(silo, name)) = &@field(silo, name);
    const through: *volatile *const @TypeOf(@field(silo, name)) = &entry;
    return through.*;
}

/// Frees `out` through the library and fails unless the call that filled it was SILO_OK.
/// What `silo_record_query_pages` handed out: every page's lines, put together.
const Pages = struct {
    text: std.ArrayList(u8) = .empty,
    count: usize = 0,
    each_ends_a_line: bool = true,

    fn on(lines: [*c]const u8, len: usize, ctx: ?*anyopaque) callconv(.c) void {
        const self: *Pages = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
        if (len == 0 or lines[len - 1] != '\n') self.each_ends_a_line = false;
        self.text.appendSlice(gpa, lines[0..len]) catch @panic("out of memory in a test");
    }

    fn deinit(self: *Pages) void {
        self.text.deinit(gpa);
    }
};

test "silo_record_query_pages refuses no callback, and a refused query hands out no page" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-pages");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);
    const none: silo.SiloOptI64 = .{ .present = false, .value = 0 };
    const all_kinds: silo.SiloOptU64 = .{ .present = false, .value = 0 };
    const no_limit: silo.SiloOptU32 = .{ .present = false, .value = 0 };
    const from_start: silo.SiloOptU64 = .{ .present = false, .value = 0 };
    var pages: Pages = .{};
    defer pages.deinit();
    try expectCode(@backingInt(silo.Code.invalid_argument), silo.silo_record_query_pages(a, 0, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, from_start, null, &pages));
    try expectCode(@backingInt(api.ErrorCode.unknown_computer), silo.silo_record_query_pages(a, 99, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, from_start, Pages.on, &pages));
    try expectCode(@backingInt(silo.Code.invalid_handle), silo.silo_record_query_pages(a + 100, 0, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, from_start, Pages.on, &pages));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), silo.silo_record_query_pages(a, 0, none, none, all_kinds, 99, no_limit, from_start, Pages.on, &pages));
    try testing.expectEqual(@as(usize, 0), pages.count);
    // The engine's own record, read whole: one page, a line per event.
    try expectOk(silo.silo_record_query_pages(a, 0, none, none, all_kinds, h.SILO_RECORD_ALL, no_limit, from_start, Pages.on, &pages));
    try testing.expect(pages.count >= 1 and pages.each_ends_a_line);
    // A limit of 0 is no line, and no page is handed out.
    const before = pages.count;
    try expectOk(silo.silo_record_query_pages(a, 0, none, none, all_kinds, h.SILO_RECORD_ALL, .{ .present = true, .value = 0 }, from_start, Pages.on, &pages));
    try testing.expectEqual(before, pages.count);
    stopped = true;
    try r.stop(gpa);
}

fn takeText(st: silo.SiloStatus, out: *silo.SiloBuf) ![]u8 {
    try expectOk(st);
    defer _ = lib("silo_buf_free")(out);
    return gpa.dupe(u8, bufText(out));
}

fn expectHolds(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) == null) {
        std.debug.print("`{s}` is not in: {s}\n", .{ needle, text });
        return error.TestUnexpectedResult;
    }
}

fn expectLacks(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) != null) {
        std.debug.print("`{s}` is in: {s}\n", .{ needle, text });
        return error.TestUnexpectedResult;
    }
}

/// Waits until the engine lists `count` pending links.
fn pendingLinks(a: silo.SiloClient, count: usize) ![]u8 {
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
        const text = try takeText(lib("silo_links_list_pending")(a, &out), &out);
        if (std.mem.count(u8, text, "\"requested_awake_ns\"") == count) return text;
        gpa.free(text);
        if (tries > 400) return error.Timeout;
        sys.sleepMs(5);
    }
}

fn idOf(text: []const u8, row: usize) !u64 {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    return @intCast(parsed.value.object.get("rows").?.array.items[row].object.get("id").?.integer);
}

test "every exported function is called, and answers as the engine does" {
    try everyFunction();
}

/// The stack of a thread Swift or GCD starts on macOS, from which the app calls the library.
const app_thread_stack = 512 * 1024;

/// Starts `f` on a thread whose code has `usable` bytes of stack. glibc carves a thread's static
/// thread-local storage out of the stack it is given, and among it is the 256 KiB signal stack of
/// Zig's standard library (`std.options.signal_stack_size`); macOS keeps thread-local storage
/// apart from the stack.
fn spawnWithStack(usable: usize, comptime f: anytype, args: anytype) !std.Thread {
    const tls: usize = if (builtin.os.tag == .linux) @intCast(std.options.signal_stack_size orelse 0) else 0;
    return std.Thread.spawn(.{ .stack_size = usable + tls }, f, args);
}

fn everyFunctionOnThread(failed: *?anyerror) void {
    everyFunction() catch |err| {
        failed.* = err;
    };
}

test "every exported function runs on a thread with the stack an app's thread has" {
    // Half of it too, so a call that grows towards the bound is seen before it reaches it.
    for ([_]usize{ app_thread_stack, app_thread_stack / 2 }) |stack_size| {
        var failed: ?anyerror = null;
        const thread = try spawnWithStack(stack_size, everyFunctionOnThread, .{&failed});
        thread.join();
        if (failed) |err| {
            std.debug.print("on a stack of {d} bytes\n", .{stack_size});
            return err;
        }
    }
}

/// Calls every exported function against a live engine, and holds each answer to the engine's.
fn everyFunction() !void {
    // Each run shows on its own that it called every function.
    called = @splat(false);
    silo.useAllocator(gpa);
    try expectOk(lib("silo_client_init")());
    var stopped = false;
    defer if (!stopped) endChecked();
    var tmp = try support.TmpDir.make("c-all");
    defer tmp.remove();
    // On the heap, so the stack a thread runs this on is the library's, not the mock's.
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var engine_stopped = false;
    errdefer if (!engine_stopped) r.stop(gpa) catch {};
    var a: silo.SiloClient = 0;
    try expectOk(lib("silo_client_open")(str(tmp.path()), &a));
    var open = true;
    defer if (open) {
        _ = silo.silo_client_close(a);
    };
    const data = tmp.path();
    const unknown_computer: i32 = @backingInt(api.ErrorCode.unknown_computer);
    const none: silo.SiloOptI64 = .{ .present = false, .value = 0 };
    var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    var acc: silo.SiloAccepted = undefined;

    // engine
    {
        const status = try takeText(lib("silo_engine_status")(a, &out), &out);
        defer gpa.free(status);
        try expectHolds(status, "\"v\":3,\"version\":3,");
        try expectHolds(status, "\"computers_count\":0");
    }

    // computers
    try expectOk(lib("silo_computers_setup")(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    const main = acc.computer;
    try testing.expect(main != 0 and acc.op != 0);
    try testing.expectEqual(@as(u64, 0), acc.secret | acc.checkpoint | acc.link | acc.port);
    try support.waitIdle(data);
    {
        const list = try takeText(lib("silo_computers_list")(a, &out), &out);
        defer gpa.free(list);
        try expectHolds(list, "\"name\":\"main\",\"state\":\"stopped\"");
        try expectHolds(list, "\"parent_computer\":null,\"parent_checkpoint\":null");
    }
    try expectCode(@backingInt(api.ErrorCode.invalid_state), lib("silo_computers_pause")(a, main, &acc));
    const steps = .{
        .{ .name = "start", .state = "running" },
        .{ .name = "pause", .state = "paused" },
        .{ .name = "resume", .state = "running" },
        .{ .name = "stop", .state = "stopped" },
    };
    inline for (steps) |step| {
        try expectOk(lib("silo_computers_" ++ step.name)(a, main, &acc));
        try testing.expect(acc.op != 0);
        try support.waitIdle(data);
        const got = try takeText(lib("silo_computers_get")(a, main, &out), &out);
        defer gpa.free(got);
        try expectHolds(got, "\"id\":1,\"name\":\"main\"");
        try expectHolds(got, "\"state\":\"" ++ step.state ++ "\"");
    }
    try expectCode(unknown_computer, lib("silo_computers_get")(a, 99, &out));
    try expectCode(@backingInt(api.ErrorCode.not_supported_in_mvp), lib("silo_computers_ssh_info")(a, main, &out));
    try expectCode(unknown_computer, lib("silo_computers_ssh_info")(a, 99, &out));

    // network
    try expectOk(lib("silo_network_set_mode")(a, main, h.SILO_NETWORK_CLOSED, &acc));
    try support.waitIdle(data);
    try expectOk(lib("silo_network_allow_host")(a, main, str("pypi.org"), &acc));
    try testing.expect(acc.op != 0);
    try support.waitIdle(data);
    // A host already allowed: accepted, and nothing is started.
    try expectOk(lib("silo_network_allow_host")(a, main, str("pypi.org"), &acc));
    try testing.expectEqual(@as(u64, 0), acc.op);
    {
        const hosts = try takeText(lib("silo_network_list_hosts")(a, main, &out), &out);
        defer gpa.free(hosts);
        try expectHolds(hosts, "\"allowed\":[\"pypi.org\"]");
    }
    try expectOk(lib("silo_network_revoke_host")(a, main, str("pypi.org"), &acc));
    try support.waitIdle(data);
    {
        const hosts = try takeText(lib("silo_network_list_hosts")(a, main, &out), &out);
        defer gpa.free(hosts);
        try expectHolds(hosts, "\"allowed\":[]");
        const got = try takeText(lib("silo_computers_get")(a, main, &out), &out);
        defer gpa.free(got);
        try expectHolds(got, "\"network_mode\":\"closed\"");
    }
    try expectCode(unknown_computer, lib("silo_network_list_hosts")(a, 99, &out));
    try expectCode(@backingInt(api.ErrorCode.invalid_host), lib("silo_network_revoke_host")(a, main, str("localhost"), &acc));

    // secrets
    var value = "tok_0123456789".*;
    const secret_hosts = [_]silo.SiloStr{str("api.github.com")};
    try expectOk(lib("silo_secrets_add")(a, str("github"), &secret_hosts, secret_hosts.len, &value, value.len, &acc));
    const secret = acc.secret;
    try testing.expect(secret != 0 and acc.op == 0);
    try expectHolds(bufText(&acc.details_json), "\"secret_name\":\"github\",\"allowed_hosts\":[\"api.github.com\"]");
    try expectOk(lib("silo_buf_free")(&acc.details_json));
    try expectOk(lib("silo_secrets_attach")(a, secret, main, str("GITHUB_TOKEN"), &acc));
    try testing.expect(acc.op != 0 and acc.secret == secret and acc.computer == main);
    try expectHolds(bufText(&acc.details_json), "\"placeholder\":\"silo-secret-1\"");
    try expectOk(lib("silo_buf_free")(&acc.details_json));
    try support.waitIdle(data);
    {
        const list = try takeText(lib("silo_secrets_list")(a, &out), &out);
        defer gpa.free(list);
        try expectHolds(list, "\"name\":\"github\"");
        try expectHolds(list, "\"attached_computers\":[1]");
        try expectLacks(list, "tok_");
    }
    try expectOk(lib("silo_secrets_detach")(a, secret, main, &acc));
    try support.waitIdle(data);
    {
        const list = try takeText(lib("silo_secrets_list")(a, &out), &out);
        defer gpa.free(list);
        try expectHolds(list, "\"attached_computers\":[]");
    }
    // Nothing is attached any more: a second detach has nothing to take away.
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("silo_secrets_detach")(a, secret, main, &acc));
    try expectOk(lib("silo_secrets_delete")(a, secret, &acc));
    try support.waitIdle(data);
    {
        const list = try takeText(lib("silo_secrets_list")(a, &out), &out);
        defer gpa.free(list);
        try testing.expectEqualStrings("{\"v\":3,\"rows\":[]}", list);
    }
    try expectCode(@backingInt(api.ErrorCode.unknown_secret), lib("silo_secrets_delete")(a, secret, &acc));

    // checkpoints
    try expectOk(lib("silo_checkpoints_create")(a, main, str("first"), &acc));
    const cp1 = acc.checkpoint;
    try testing.expect(cp1 != 0 and acc.op != 0);
    try support.waitIdle(data);
    try expectOk(lib("silo_checkpoints_create")(a, main, no_str, &acc));
    const cp2 = acc.checkpoint;
    try support.waitIdle(data);
    try expectOk(lib("silo_checkpoints_restore")(a, main, cp1, &acc));
    try testing.expect(acc.op != 0);
    try support.waitIdle(data);
    try expectCode(@backingInt(api.ErrorCode.unknown_checkpoint), lib("silo_checkpoints_restore")(a, main, 99, &acc));
    try expectOk(lib("silo_checkpoints_create")(a, main, no_str, &acc));
    const cp3 = acc.checkpoint;
    try support.waitIdle(data);
    {
        const list = try takeText(lib("silo_checkpoints_list")(a, main, &out), &out);
        defer gpa.free(list);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, list, .{});
        defer parsed.deinit();
        const rows = parsed.value.object.get("rows").?.array.items;
        // The restore saved where it was first: that save descends from the second.
        try testing.expectEqual(@as(usize, 4), rows.len);
        try testing.expectEqualStrings("first", rows[0].object.get("label").?.string);
        try testing.expect(rows[0].object.get("parent").? == .null);
        try testing.expectEqual(@as(i64, @intCast(cp1)), rows[1].object.get("parent").?.integer);
        try testing.expectEqual(@as(i64, @intCast(cp2)), rows[2].object.get("parent").?.integer);
        // Taken after going back to the first: it descends from the first, not the second.
        try testing.expectEqual(@as(i64, @intCast(cp3)), rows[3].object.get("id").?.integer);
        try testing.expectEqual(@as(i64, @intCast(cp1)), rows[3].object.get("parent").?.integer);
    }
    try expectOk(lib("silo_checkpoints_fork")(a, main, cp2, str("fork"), &acc));
    const fork = acc.computer;
    try testing.expect(fork != 0 and fork != main and acc.op != 0);
    try support.waitIdle(data);
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("silo_checkpoints_fork")(a, main, cp2, str("fork"), &acc));
    try expectCode(@backingInt(api.ErrorCode.not_supported_in_mvp), lib("silo_checkpoints_diff")(a, main, cp1, cp2, &out));
    try expectCode(@backingInt(api.ErrorCode.unknown_checkpoint), lib("silo_checkpoints_diff")(a, main, cp1, 99, &out));
    try expectCode(unknown_computer, lib("silo_checkpoints_diff")(a, 99, cp1, cp2, &out));
    {
        const got = try takeText(lib("silo_computers_get")(a, fork, &out), &out);
        defer gpa.free(got);
        try expectHolds(got, "\"name\":\"fork\",\"state\":\"stopped\",\"network_mode\":\"closed\"");
        var needle_buf: [64]u8 = undefined;
        try expectHolds(got, try std.fmt.bufPrint(&needle_buf, "\"parent_computer\":{d},\"parent_checkpoint\":{d}", .{ main, cp2 }));
    }
    // A fork of the fork, whose receipts run back through the fork once it is dropped.
    try expectOk(lib("silo_checkpoints_create")(a, fork, no_str, &acc));
    const cp4 = acc.checkpoint;
    try support.waitIdle(data);
    try expectOk(lib("silo_checkpoints_fork")(a, fork, cp4, str("grand"), &acc));
    const grand = acc.computer;
    try support.waitIdle(data);
    try expectOk(lib("silo_checkpoints_create")(a, grand, no_str, &acc));
    const cp5 = acc.checkpoint;
    try support.waitIdle(data);

    // links: only a computer that runs and is not closed asks.
    try expectOk(lib("silo_network_set_mode")(a, main, h.SILO_NETWORK_LIMITED, &acc));
    try expectOk(lib("silo_computers_start")(a, main, &acc));
    try support.waitIdle(data);
    for ([_][]const u8{ "https://example.com/auth", "https://example.com/auth", "https://example.com/auth?redirect_uri=http://localhost:50946/cb" }) |url| {
        try mock.observe(.{ .link_requested = .{ .computer = @fromBackingInt(main), .helper_gen = 2, .url = try api.Url.init(url) } });
    }
    const links = try pendingLinks(a, 3);
    defer gpa.free(links);
    try expectHolds(links, "\"url\":\"https://example.com/auth\"");
    const link1 = try idOf(links, 0);
    const link2 = try idOf(links, 1);
    const link3 = try idOf(links, 2);
    try expectOk(lib("silo_links_approve")(a, link1, &acc));
    try testing.expect(acc.link == link1 and acc.op != 0 and acc.port == 0);
    try expectOk(lib("silo_links_deny")(a, link2, &acc));
    try testing.expect(acc.link == link2 and acc.op == 0);
    // A link with a callback: the port of its `redirect_uri`, on your Mac as in the computer.
    try expectOk(lib("silo_links_approve")(a, link3, &acc));
    try testing.expect(acc.link == link3 and acc.port != 0);
    try testing.expectEqual(@as(u16, 50946), acc.host_port);
    const callback_port = acc.port;
    try support.waitIdle(data);
    gpa.free(try pendingLinks(a, 0));
    try expectCode(@backingInt(api.ErrorCode.unknown_link), lib("silo_links_approve")(a, link1, &acc));
    try expectCode(@backingInt(api.ErrorCode.unknown_link), lib("silo_links_deny")(a, link2, &acc));

    // ports
    try expectOk(lib("silo_ports_open")(a, main, 8080, h.SILO_PORT_ONESHOT_CALLBACK, &acc));
    const port = acc.port;
    try testing.expect(port != 0 and acc.op != 0);
    try testing.expectEqual(engine.core.limits.host_port_first, acc.host_port);
    try support.waitIdle(data);
    try expectCode(@backingInt(api.ErrorCode.port_busy), lib("silo_ports_open")(a, main, 8080, h.SILO_PORT_ONESHOT_CALLBACK, &acc));
    try expectCode(@backingInt(api.ErrorCode.not_supported_in_mvp), lib("silo_ports_open")(a, main, 8081, h.SILO_PORT_FORWARD, &acc));
    {
        const of_main = try takeText(lib("silo_ports_list")(a, main, &out), &out);
        defer gpa.free(of_main);
        try expectHolds(of_main, "\"guest_port\":8080,\"host_port\":49152,\"kind\":\"oneshot_callback\",\"state\":\"open\"");
        try expectHolds(of_main, "\"guest_port\":50946,\"host_port\":50946");
        const of_fork = try takeText(lib("silo_ports_list")(a, fork, &out), &out);
        defer gpa.free(of_fork);
        try testing.expectEqualStrings("{\"v\":3,\"rows\":[]}", of_fork);
        const of_all = try takeText(lib("silo_ports_list")(a, 0, &out), &out);
        defer gpa.free(of_all);
        try testing.expectEqualStrings(of_main, of_all);
    }
    try expectOk(lib("silo_ports_close")(a, port, &acc));
    try testing.expect(acc.op != 0);
    try expectOk(lib("silo_ports_close")(a, callback_port, &acc));
    try support.waitIdle(data);
    {
        const of_all = try takeText(lib("silo_ports_list")(a, 0, &out), &out);
        defer gpa.free(of_all);
        try testing.expectEqualStrings("{\"v\":3,\"rows\":[]}", of_all);
    }
    try expectCode(@backingInt(api.ErrorCode.unknown_port), lib("silo_ports_close")(a, port, &acc));

    // A computer is dropped once nothing is under way on it, whatever it was made from.
    try expectOk(lib("silo_computers_drop")(a, fork, &acc));
    try testing.expect(acc.op != 0);
    try support.waitIdle(data);
    {
        const list = try takeText(lib("silo_computers_list")(a, &out), &out);
        defer gpa.free(list);
        try expectLacks(list, "\"name\":\"fork\"");
        try expectHolds(list, "\"name\":\"main\"");
    }
    try expectCode(unknown_computer, lib("silo_computers_drop")(a, fork, &acc));

    // record
    {
        const lines = try takeText(lib("silo_record_query")(a, main, none, none, .{ .present = false, .value = 0 }, h.SILO_RECORD_ALL, .{ .present = true, .value = 5 }, .{ .present = false, .value = 0 }, &out), &out);
        defer gpa.free(lines);
        try testing.expectEqual(@as(usize, 5), std.mem.count(u8, lines, "\n"));
        // Record lines keep the version of the record, whatever the protocol's.
        try testing.expect(std.mem.startsWith(u8, lines, "{\"v\":1,\"seq\":1,"));
        try expectHolds(lines, "\"kind\":\"computer_added\"");
        const checkpoints = try takeText(lib("silo_record_query")(a, main, none, none, .{ .present = true, .value = h.SILO_RECORD_KIND_CONTROL }, h.SILO_RECORD_FACT, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out), &out);
        defer gpa.free(checkpoints);
        // A checkpoint's line names the checkpoint its computer was at before.
        try expectHolds(checkpoints, "\"kind\":\"computer_checkpoint\"");
        try expectHolds(checkpoints, "\"checkpoint\":4,\"parent\":1,\"taken\":true");
        // A query of no line, or of an unknown computer, is the engine's to answer.
        const no_line = try takeText(lib("silo_record_query")(a, main, none, none, .{ .present = false, .value = 0 }, h.SILO_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = false, .value = 0 }, &out), &out);
        defer gpa.free(no_line);
        try testing.expectEqualStrings("", no_line);
        try expectCode(unknown_computer, lib("silo_record_query")(a, 99, none, none, .{ .present = false, .value = 0 }, h.SILO_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = false, .value = 0 }, &out));
        try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("silo_record_query")(a, main, none, none, .{ .present = false, .value = 0 }, 99, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out));
        // Page by page, the same lines.
        var pages: Pages = .{};
        defer pages.deinit();
        try expectOk(lib("silo_record_query_pages")(a, main, none, none, .{ .present = false, .value = 0 }, h.SILO_RECORD_ALL, .{ .present = true, .value = 5 }, .{ .present = false, .value = 0 }, Pages.on, &pages));
        try testing.expectEqualStrings(lines, pages.text.items);
    }
    {
        const head = try takeText(lib("silo_record_head")(a, main, &out), &out);
        defer gpa.free(head);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, head, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("seq").?.integer > 10);
        try testing.expectEqual(@as(usize, 64), parsed.value.object.get("hash").?.string.len);
        try testing.expect(parsed.value.object.get("time_ns").?.integer > 0);
        const verified = try takeText(lib("silo_record_verify")(a, main, &out), &out);
        defer gpa.free(verified);
        try expectHolds(verified, "\"ok\":true,\"checked_lines\":");
        try expectHolds(verified, "\"first_bad_seq\":null");
    }
    try expectCode(unknown_computer, lib("silo_record_head")(a, 99, &out));
    try expectCode(unknown_computer, lib("silo_record_verify")(a, 99, &out));
    // Computer 0: the engine's own record, which holds the events of every computer.
    {
        const lines = try takeText(lib("silo_record_query")(a, 0, none, none, .{ .present = false, .value = 0 }, h.SILO_RECORD_ALL, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out), &out);
        defer gpa.free(lines);
        try expectHolds(lines, "\"computer\":\"engine\"");
        try expectHolds(lines, "\"kind\":\"computer_dropped\"");
        try expectLacks(lines, "\"computer\":\"c1\"");
        const head = try takeText(lib("silo_record_head")(a, 0, &out), &out);
        defer gpa.free(head);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, head, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("seq").?.integer >= @as(i64, @intCast(std.mem.count(u8, lines, "\n"))));
        const verified = try takeText(lib("silo_record_verify")(a, 0, &out), &out);
        defer gpa.free(verified);
        try expectHolds(verified, "\"ok\":true,\"checked_lines\":");
    }

    // receipts: each is named by the checkpoint that ends it, the restore's save among them.
    {
        const list = try takeText(lib("silo_receipts_list")(a, main, none, none, &out), &out);
        defer gpa.free(list);
        try testing.expectEqual(@as(usize, 4), std.mem.count(u8, list, "\"title\""));
        try expectHolds(list, "\"title\":\"Until checkpoint 1, first\"");
        const got = try takeText(lib("silo_receipts_get")(a, cp2, &out), &out);
        defer gpa.free(got);
        try expectHolds(got, "\"summary\":{\"id\":2,\"computer\":1,\"from\":1,\"to\":2,");
        try expectLacks(got, "unverified");
        // Every fact fits: none is left out, and none is made up to say so.
        try expectHolds(got, "],\"omitted_facts\":0}");
        try expectLacks(got, "more facts");
        const between = try takeText(lib("silo_receipts_get_between")(a, main, cp1, cp3, &out), &out);
        defer gpa.free(between);
        try expectHolds(between, "\"from\":1,\"to\":4,");
        const md = try takeText(lib("silo_receipts_export")(a, cp2, h.SILO_EXPORT_MARKDOWN, false, false, no_str, &out), &out);
        defer gpa.free(md);
        try testing.expect(std.mem.startsWith(u8, md, "# Receipt 2\n"));
        // Written to a file by the engine, the answer names where.
        var export_dir = try support.TmpDir.make("c-all-export");
        defer export_dir.remove();
        var dest_buf: sys.PathBuf = undefined;
        const dest = try export_dir.sub(&dest_buf, "receipt.md");
        const written = try takeText(lib("silo_receipts_export")(a, cp2, h.SILO_EXPORT_MARKDOWN, false, false, str(dest), &out), &out);
        defer gpa.free(written);
        try expectHolds(written, "\"kind\":\"written\",\"data\":\"");
        try expectHolds(written, dest);
        const file = try sys.readFileAlloc(gpa, dest, 1 << 20);
        defer gpa.free(file);
        try testing.expectEqualStrings(md, file);
    }
    try expectCode(@backingInt(api.ErrorCode.unknown_receipt), lib("silo_receipts_get")(a, 99, &out));
    try expectCode(@backingInt(api.ErrorCode.unknown_checkpoint), lib("silo_receipts_get_between")(a, main, 98, 99, &out));
    try expectCode(unknown_computer, lib("silo_receipts_get_between")(a, 99, cp1, cp2, &out));
    try expectCode(unknown_computer, lib("silo_receipts_list")(a, 99, none, none, &out));
    try expectCode(@backingInt(api.ErrorCode.unknown_receipt), lib("silo_receipts_export")(a, 99, h.SILO_EXPORT_JSONL, true, false, no_str, &out));
    // From a checkpoint of `main` to one of `grand`, through `fork`, dropped since.
    {
        const across = try takeText(lib("silo_receipts_get_between")(a, grand, cp1, cp5, &out), &out);
        defer gpa.free(across);
        var needle_buf: [64]u8 = undefined;
        try expectHolds(across, try std.fmt.bufPrint(&needle_buf, "\"computer\":{d},\"from\":{d},\"to\":{d},", .{ grand, cp1, cp5 }));
        const md = try takeText(lib("silo_receipts_export_between")(a, grand, cp1, cp5, h.SILO_EXPORT_MARKDOWN, true, false, no_str, &out), &out);
        defer gpa.free(md);
        var title_buf: [32]u8 = undefined;
        try testing.expect(std.mem.startsWith(u8, md, try std.fmt.bufPrint(&title_buf, "# Receipt {d}\n", .{cp5})));
        try expectHolds(md, "- From checkpoint 1, ");
        // Its record holds lines of the three computers, oldest first.
        const at_main = std.mem.indexOf(u8, md, "\"computer\":\"c1\"").?;
        const at_fork = std.mem.indexOf(u8, md, "\"computer\":\"c2\"").?;
        const at_grand = std.mem.indexOf(u8, md, "\"computer\":\"c3\"").?;
        try testing.expect(at_main < at_fork and at_fork < at_grand);
        const one = try takeText(lib("silo_receipts_export_between")(a, main, cp1, cp3, h.SILO_EXPORT_JSONL, false, false, no_str, &out), &out);
        defer gpa.free(one);
        var head_buf: [64]u8 = undefined;
        try testing.expect(std.mem.startsWith(u8, one, try std.fmt.bufPrint(&head_buf, "{{\"v\":2,\"kind\":\"receipt\",\"receipt\":{d},", .{cp3})));
    }
    // Taken of `main` after the fork, which the fork never had.
    try expectCode(@backingInt(api.ErrorCode.unknown_checkpoint), lib("silo_receipts_get_between")(a, grand, cp3, cp5, &out));
    try expectCode(@backingInt(api.ErrorCode.unknown_checkpoint), lib("silo_receipts_export_between")(a, grand, cp3, cp5, h.SILO_EXPORT_MARKDOWN, false, false, no_str, &out));
    try expectCode(unknown_computer, lib("silo_receipts_export_between")(a, 99, cp1, cp5, h.SILO_EXPORT_MARKDOWN, false, false, no_str, &out));
    try expectCode(@backingInt(silo.Code.invalid_argument), lib("silo_receipts_export_between")(a, grand, cp1, cp5, h.SILO_EXPORT_BUNDLE, false, false, no_str, &out));

    // The whole state, then the next change as events after it.
    const snap = try takeText(lib("silo_engine_snapshot")(a, &out), &out);
    defer gpa.free(snap);
    const at = try seqOf(snap);
    try testing.expectEqual(r.engine.state().ring.last, at);
    try expectHolds(snap, "\"computers\":[{\"id\":1,\"name\":\"main\"");
    try expectHolds(snap, "\"operations\":[]");
    try expectOk(lib("silo_network_allow_host")(a, main, str("crates.io"), &acc));
    try support.waitIdle(data);
    var follow: silo.SiloFollow = undefined;
    var events: std.ArrayList(u8) = .empty;
    defer events.deinit(gpa);
    var tries: u32 = 0;
    while (std.mem.indexOf(u8, events.items, "\"kind\":\"host_allowed\"") == null) : (tries += 1) {
        if (tries > 200) return error.Timeout;
        try expectOk(lib("silo_engine_follow")(a, 50, &follow));
        defer _ = lib("silo_buf_free")(&follow.events_json);
        // The caller holds the snapshot: it is handed events, never told to start again.
        try testing.expect(follow.kind != silo.follow_resync);
        try events.appendSlice(gpa, bufText(&follow.events_json));
    }
    var first_buf: [32]u8 = undefined;
    try expectHolds(events.items, try std.fmt.bufPrint(&first_buf, "{{\"seq\":{d},", .{at + 1}));
    try expectHolds(events.items, "\"host\":\"crates.io\"");

    try expectOk(lib("silo_client_close")(a));
    open = false;
    try expectCode(@backingInt(silo.Code.handle_closed), lib("silo_engine_status")(a, &out));
    stopped = true;
    try expectOk(lib("silo_client_deinit")());
    silo.useAllocator(null);

    for (exported, called) |name, was_called| {
        if (!was_called) {
            std.debug.print("never called: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
    engine_stopped = true;
    try r.stop(gpa);
}

/// A snapshot or a follow on its own thread: the first call of a handle, which makes its
/// follower.
const Connecting = struct {
    handle: silo.SiloClient,
    follow: bool,
    status: silo.SiloStatus = undefined,
    returned_ns: u64 = 0,

    fn run(self: *Connecting) void {
        if (self.follow) {
            var f: silo.SiloFollow = undefined;
            self.status = silo.silo_engine_follow(self.handle, -1, &f);
            _ = silo.silo_buf_free(&f.events_json);
        } else {
            var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
            self.status = silo.silo_engine_snapshot(self.handle, &out);
            _ = silo.silo_buf_free(&out);
        }
        self.returned_ns = sys.tryAwakeNs() catch |err| switch (err) {
            error.ClockFailed => std.math.maxInt(u64),
        };
    }
};

/// Takes the next connection on `listen_fd` and waits for its hello, which is never answered.
fn helloFrom(listen_fd: sys.Fd) !sys.Fd {
    try testing.expect(try io.socket.pollReadable(listen_fd, 5000));
    const conn = (try io.socket.acceptNext(listen_fd)) orelse return error.TestUnexpectedResult;
    errdefer sys.close(conn);
    try testing.expect(try io.socket.pollReadable(conn, 5000));
    return conn;
}

test "W3-2: a close wakes a snapshot, and a stop a follow, whose follower is still connecting" {
    try begin();
    var tmp = try support.TmpDir.make("c-connecting");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    var b: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &b));
    // In the engine's place, a socket that takes connections and never answers.
    try r.stop(gpa);
    var sock_buf: sys.PathBuf = undefined;
    const listen_fd = try io.socket.listen(try loop.datadir.socketPathOf(&sock_buf, tmp.path()));
    defer sys.close(listen_fd);

    // The handle's first snapshot makes its follower: it connects, says hello, and waits for a
    // welcome. A close on another thread wakes it.
    var snap: Connecting = .{ .handle = a, .follow = false };
    const t1 = try std.Thread.spawn(.{}, Connecting.run, .{&snap});
    const conn1 = try helloFrom(listen_fd);
    defer sys.close(conn1);
    const closed_at = try sys.tryAwakeNs();
    try expectOk(silo.silo_client_close(a));
    t1.join();
    const close_ms = (snap.returned_ns -| closed_at) / std.time.ns_per_ms;
    try expectCode(@backingInt(silo.Code.handle_closed), snap.status);

    // The handle's first follow makes its follower too. A stop of the whole library wakes it,
    // and waits for it to return.
    var fol: Connecting = .{ .handle = b, .follow = true };
    const t2 = try std.Thread.spawn(.{}, Connecting.run, .{&fol});
    const conn2 = try helloFrom(listen_fd);
    defer sys.close(conn2);
    const stopped_at = try sys.tryAwakeNs();
    try expectCode(@backingInt(silo.Code.left_open), silo.silo_client_deinit());
    const stop_ms = ((try sys.tryAwakeNs()) -| stopped_at) / std.time.ns_per_ms;
    t2.join();
    silo.useAllocator(null);
    try testing.expect(fol.status.code != 0);

    if (close_ms >= 1000 or stop_ms >= 1000) {
        std.debug.print("W3-2: the snapshot returned {d} ms after the close, the stop took {d} ms\n", .{ close_ms, stop_ms });
        return error.TestUnexpectedResult;
    }
}
