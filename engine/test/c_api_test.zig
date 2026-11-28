//! The C interface (`engine-client`), called through its exported symbols as the app calls them,
//! under `std.testing.allocator`, which fails a test that leaks a byte:
//!
//! - the header's numbers and layouts are the library's;
//! - every handle is checked on every call, and every buffer is freed once;
//! - two clients follow a live engine in lockstep, through a resync;
//! - a call sent again after the engine stopped mid-call is carried out once;
//! - a receipt exports the same way from the C interface as the engine renders it;
//! - `silo_secrets_add` wipes the caller's copy of the value.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const silo = @import("silo_client");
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
    inline for (.{ .{ silo.SiloStr, h.SiloStr }, .{ silo.SiloBuf, h.SiloBuf }, .{ silo.SiloStatus, h.SiloStatus }, .{ silo.SiloAccepted, h.SiloAccepted }, .{ silo.SiloOptI64, h.SiloOptI64 }, .{ silo.SiloOptU32, h.SiloOptU32 }, .{ silo.SiloFollow, h.SiloFollow } }) |pair| {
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
    defer r.stop(gpa) catch {};

    try expectOk(silo.silo_client_open(str(tmp.path()), &handle));
    var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    try expectOk(silo.silo_engine_status(handle, &out));
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "\"version\":1") != null);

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
    defer if (running) r.stop(gpa) catch {};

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
    try expectCode(@backingInt(api.ErrorCode.already_set_up), silo.silo_computers_setup(b, str("other"), h.SILO_NETWORK_OPEN, &acc));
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
    // A's session belonged to the old history. Its first call finds the engine rebuilt, is not
    // sent into the new history, and says its outcome is unknown; the next one runs.
    try expectCode(@backingInt(api.ErrorCode.outcome_unknown), silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_OPEN, &acc));
    try expectOk(silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_OPEN, &acc));
    try expectLockstep(a, b, r.engine, tmp.path());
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
    defer r.stop(gpa) catch {};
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
    try expectCode(@backingInt(api.ErrorCode.already_set_up), silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
}

test "a receipt exports from the C interface as the engine renders it" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-receipt");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    defer r.stop(gpa) catch {};
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    defer _ = silo.silo_client_close(a);

    var acc: silo.SiloAccepted = undefined;
    try expectOk(silo.silo_computers_setup(a, str("main"), h.SILO_NETWORK_LIMITED, &acc));
    const main = acc.computer;
    try support.waitIdle(tmp.path());
    try expectOk(silo.silo_checkpoints_create(a, main, str("before"), &acc));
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
    try testing.expect(std.mem.startsWith(u8, bufText(&out), "{\"v\":1,\"kind\":\"receipt\",\"receipt\":2,"));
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
    try testing.expect(std.mem.startsWith(u8, diffs, "{\"v\":1,\"diffs\":["));
    try expectOk(silo.silo_receipts_export(a, second, h.SILO_EXPORT_BUNDLE, true, true, str(dest), &out));
    try expectOk(silo.silo_buf_free(&out));
    var file_buf: sys.PathBuf = undefined;
    const md_file = try sys.readFileAlloc(gpa, try sys.pathZ(&file_buf, "{s}/receipt.md", .{dest}), 1 << 20);
    defer gpa.free(md_file);
    try testing.expectEqualStrings(md, md_file);
    for ([_][]const u8{ "record.jsonl", "diffs.json" }) |name| {
        _ = try sys.stat(try sys.pathZ(&file_buf, "{s}/{s}", .{ dest, name }));
    }
    try expectCode(@backingInt(api.ErrorCode.unknown_receipt), silo.silo_receipts_export(a, 99, h.SILO_EXPORT_MARKDOWN, false, false, no_str, &out));
}

test "silo_secrets_add wipes the caller's copy of the value" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-secret");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    defer r.stop(gpa) catch {};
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
}

fn seqOf(snapshot: []const u8) !u64 {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, snapshot, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, 1), parsed.value.object.get("v").?.integer);
    return @intCast(parsed.value.object.get("seq").?.integer);
}

test "a follow after a snapshot hands out the next event, never one past it" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-baseline");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    defer r.stop(gpa) catch {};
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
                try testing.expectEqual(@as(i64, 1), parsed.value.object.get("v").?.integer);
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
    defer r.stop(gpa) catch {};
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
}

test "the record's kinds and limits, and the details of a secret" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-record");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    defer r.stop(gpa) catch {};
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
    try expectOk(silo.silo_record_query(a, 1, none, none, .{ .present = false, .value = 0 }, h.SILO_RECORD_ALL, .{ .present = true, .value = 0 }, &out));
    try testing.expectEqual(@as(usize, 0), out.len);
    try expectOk(silo.silo_buf_free(&out));
    try expectOk(silo.silo_record_query(a, 1, none, none, .{ .present = true, .value = h.SILO_RECORD_KIND_CONTROL }, h.SILO_RECORD_FACT, .{ .present = true, .value = 2 }, &out));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, bufText(&out), "\n"));
    try expectOk(silo.silo_buf_free(&out));
    try expectOk(silo.silo_record_query(a, 1, none, none, .{ .present = true, .value = h.SILO_RECORD_KIND_REPORT }, h.SILO_RECORD_ALL, .{ .present = false, .value = 0 }, &out));
    try testing.expectEqual(@as(usize, 0), out.len);
    try expectOk(silo.silo_buf_free(&out));
    try expectCode(@backingInt(api.ErrorCode.unknown_computer), silo.silo_ports_list(a, 99, &out));
    // The handle is checked before anything else, even for a query of no line.
    try expectCode(@backingInt(silo.Code.invalid_handle), silo.silo_record_query(a + 100, 1, none, none, .{ .present = false, .value = 0 }, h.SILO_RECORD_ALL, .{ .present = true, .value = 0 }, &out));
}
