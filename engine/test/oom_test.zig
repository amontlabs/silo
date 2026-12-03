//! Every allocation that can fail, failed (`tigerstyle-by-place`: the loop, the recorder and the
//! client allocate under a cap, and never swallow a failure). Each entry point that allocates
//! is run once for every allocation it makes, that allocation failing: it must return
//! `OutOfMemory`, free everything it took, close every descriptor it opened and stop on no
//! assertion. One that carries on after an allocation failed, without saying so, is caught too
//! (`SwallowedOutOfMemoryError`).
//!
//! The entry points run so: the vault's redaction; JSON of a whole state, plain and through a
//! filter; receipts read, rendered and bundled, from lines whose text must be escaped; a scope of the record opened with lines past its
//! head, written, committed, queried whole and from its blocks, a line of it read again, and
//! verified; a store replayed with the record caught up;
//! the runtime (`loop/runtime.zig`) opened, given a call of every kind that allocates on its way
//! to the disk (a computer, whose record opens its scope, a secret, a labelled checkpoint, whose
//! label the record learns from its effect, a host), driver results, a URL a secret's value is
//! taken out of, a tick, then stopped and opened again; the client, its read client and its C
//! interface opened with no engine; a client's call, read of the whole state and read against a
//! live engine, after which the same client must carry on as if nothing had failed; and the
//! `silo` command against a live engine: its reads of the status, the whole state, rows, pages,
//! the record of a computer and the engine's own, a receipt and its exports, and a mutating call,
//! each with nothing leaked, its JSON lines whole, the engine's events moved by what it carried
//! out alone, never an unknown outcome, and the command run again unfailed after. The server's
//! answers to reads and exports are run so by a test of
//! `loop/server.zig`, which reaches them without a socket; the server on its socket, by
//! `test/server_oom_test.zig`.
//!
//! The core, the protocol's codec and the saved formats allocate nothing: they read into and
//! write from buffers given to them. They are reached here through the store and the record,
//! which allocate those buffers.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const receipts = @import("receipts");
const loop = @import("loop");
const client_mod = @import("client");
const silo = @import("silo_client");
const drivers = @import("drivers");
const support = @import("support");
const command = @import("command");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const json = io.json;
const SimSys = io.sim_sys.SimSys;
const Vault = loop.secret_vault.Vault;
const testing = std.testing;

/// The machine of one run: allocated by the test's own allocator, never the one that fails, so
/// that only the code under test meets the failure.
fn machine() SimSys {
    return .init(testing.allocator, .{});
}

/// Fails unless every descriptor the code under test opened is closed.
fn expectClosed(sim: *const SimSys) !void {
    if (sim.openFds() != 0) return error.DescriptorLeaked;
}

const value = "TOPSECRET_ALPHA_9999";

// ---------------------------------------------------------------------------------------------
// The vault, JSON, receipts
// ---------------------------------------------------------------------------------------------

fn vaultRedact(gpa: std.mem.Allocator) !void {
    var v = try Vault.init(gpa);
    defer v.deinit();
    try v.put(@fromBackingInt(1), value);
    try v.put(@fromBackingInt(2), "ALPHA_9999_TAILPIECE");
    const text = "u=" ++ value ++ "&b=VE9QU0VDUkVUX0FMUEhBXzk5OTk&o=TOPSECRET_ALPHA_9999_TAILPIECE";
    const out = try v.redact(gpa, text);
    defer gpa.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "ALPHA") == null);
}

test "the vault's redaction, every allocation failed" {
    try testing.checkAllAllocationFailures(testing.allocator, vaultRedact, .{});
}

fn jsonOfState(gpa: std.mem.Allocator, state: *const core.State) !void {
    const view = try gpa.create(core.projection.Projection);
    defer gpa.destroy(view);
    view.fill(state);
    const bytes = try json.alloc(gpa, core.projection.Projection, view);
    defer gpa.free(bytes);
    try testing.expect(bytes.len > 0);
}

/// A filter that allocates for every string, as the record's does.
const Upper = struct {
    fn filter(_: *const anyopaque, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]u8 {
        const out = try gpa.dupe(u8, text);
        for (out) |*c| c.* = std.ascii.toUpper(c.*);
        return out;
    }
};

fn jsonFiltered(gpa: std.mem.Allocator, state: *const core.State) !void {
    const view = try gpa.create(core.projection.Projection);
    defer gpa.destroy(view);
    view.fill(state);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    const marker: u8 = 0;
    json.writeFiltered(&jw, core.projection.Projection, view, .{ .ctx = &marker, .filter_fn = Upper.filter, .gpa = gpa }) catch |err| switch (err) {
        // The writer and the filter fail only for memory.
        error.WriteFailed => return error.OutOfMemory,
    };
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"MAIN\"") != null);
}

test "JSON of a whole state, plain and through a filter that allocates, every allocation failed" {
    const state = try testing.allocator.create(core.State);
    defer testing.allocator.destroy(state);
    core.invariants.fixture(state);
    try testing.checkAllAllocationFailures(testing.allocator, jsonOfState, .{state});
    try testing.checkAllAllocationFailures(testing.allocator, jsonFiltered, .{state});
}

const record_text =
    \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1,"label":"first"}
    \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"pypi.org","bytes_out":10,"bytes_in":2000}
    \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:01:30.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"fact","kind":"file_change","path":"/src/a.zig"}
    \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:01:40.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"a|b<i>``\u009b\u202e","bytes_out":1,"bytes_in":2}
    \\{"v":1,"seq":5,"prev":"00","time":"2026-11-28T10:01:50.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"fact","kind":"file_change","path":"```</code>\u2028\udb40\udc41"}
    \\{"v":1,"seq":6,"prev":"00","time":"2026-11-28T10:02:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"agent_summary","text":"I fixed the tests."}
    \\{"v":1,"seq":7,"prev":"00","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"engine_event":9},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":2,"parent":1}
    \\
;

fn receiptsEveryFormat(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try receipts.parseLines(a, record_text);
    const all = try receipts.marks(a, lines);
    const r = try receipts.receiptEndingAt("c1", lines, all, 2);
    for ([_]receipts.Format{ .markdown, .jsonl }) |format| {
        const text = try receipts.render(a, &r, format, true, true);
        try testing.expect(text.len > 0);
    }
    const b = try receipts.bundle(a, &r, true, true);
    try testing.expect(b.receipt_md.len > 0);
}

test "receipts read, rendered and bundled, every allocation failed" {
    try testing.checkAllAllocationFailures(testing.allocator, receiptsEveryFormat, .{});
}

// ---------------------------------------------------------------------------------------------
// The recorder
// ---------------------------------------------------------------------------------------------

const Note = struct {
    n: u64,

    pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
        try jw.objectField("n");
        try jw.write(f.n);
    }
};

const t0: i64 = 1_764_288_000_000_000_000;

/// A scope with committed lines over three segments, and two lines past its head, as a stop
/// leaves them: its open recovers them.
fn writtenScope(sim: *SimSys) !void {
    sim.mkdirDurable("/r");
    const ops = sim.ops();
    var scope = try recorder.Scope.openWithSys(testing.allocator, &ops, "/r/c1", 1);
    defer scope.close();
    scope.segment_size_max = 400;
    for (1..9) |n| try scope.append(t0 + @as(i64, @intCast(n)), "note", .{ .outside_fact = .recorder }, Note{ .n = n });
    try scope.commit();
    try scope.append(t0 + 10, "note", .{ .outside_fact = .recorder }, Note{ .n = 10 });
    try scope.append(t0 + 11, "note", .{ .outside_fact = .recorder }, Note{ .n = 11 });
    scope.closeFd();
}

fn scopeLife(gpa: std.mem.Allocator) !void {
    var sim = machine();
    defer sim.deinit();
    try writtenScope(&sim);
    const ops = sim.ops();
    // What the scope opened is closed whether it ends well or not.
    scopeWork(gpa, &ops) catch |err| {
        try expectClosed(&sim);
        return err;
    };
    try expectClosed(&sim);
}

fn scopeWork(gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    {
        var scope = try recorder.Scope.openWithSys(gpa, ops, "/r/c1", 1);
        defer scope.close();
        scope.segment_size_max = 400;
        try scope.append(t0 + 12, "note", .{ .outside_fact = .recorder }, Note{ .n = 12 });
        try scope.commit();
        const report = try scope.verify();
        try testing.expectEqual(recorder.Outcome.intact, report.outcome);
        // A page from the blocks that hold it, over two segments, and a line of it read again.
        var lines: std.ArrayList(u8) = .empty;
        defer lines.deinit(gpa);
        const from_blocks = try scope.query(gpa, .{ .after_seq = 3, .limit = 5 }, &lines);
        try testing.expectEqual(@as(?u64, 8), from_blocks.next_seq);
        const First = struct {
            at: ?recorder.Located = null,
            fn take(f: *@This(), line: *const recorder.Line) recorder.QueryError!bool {
                f.at = line.at;
                return false;
            }
        };
        var first: First = .{};
        try scope.walk(gpa, 10, .{}, &first, First.take);
        const again = try scope.readLine(gpa, first.at.?);
        defer gpa.free(again);
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const page = try recorder.queryWithSys(gpa, ops, "/r/c1", 1, .{ .limit = 5 }, &out);
    try testing.expectEqual(@as(u64, 5), page.lines);
    const report = try recorder.verifyWithSys(gpa, ops, "/r/c1", 1);
    try testing.expectEqual(@as(u64, 11), report.lines);
    _ = (try recorder.readHeadFileWithSys(gpa, ops, "/r/c1")).?;
}

test "a scope opened with lines past its head, written, committed, queried and verified, every allocation failed" {
    try testing.checkAllAllocationFailures(testing.allocator, scopeLife, .{});
}

// ---------------------------------------------------------------------------------------------
// The store and the record of the engine
// ---------------------------------------------------------------------------------------------

fn registerBody() core.input.Body {
    return .{ .register = .{ .origin = .host } };
}

/// A data directory whose store holds a save and inputs after it, and whose record holds their
/// events but the last input's, as a stop between the log and the record leaves them.
fn writtenData(sim: *SimSys) !void {
    const gpa = testing.allocator;
    const ops = sim.ops();
    var dir = try loop.datadir.openWithSys(&ops, "/data");
    defer dir.release();
    var store = try loop.store_mod.Store.open(gpa, &dir, 2);
    defer store.deinit();
    var vault = try Vault.init(gpa);
    defer vault.deinit();
    var rec = try loop.recording.Recording.open(gpa, &dir, &vault, @backingInt(store.state.history));
    defer rec.close();
    const out = try gpa.create(core.Outputs);
    defer gpa.destroy(out);
    for (0..5) |i| {
        const body = registerBody();
        const in = try core.input.fromLog(&body);
        try core.apply(store.state, &in, out);
        const wall = try store.append(&in.body);
        if (i < 4) try rec.record(store.state, out.events.?, wall);
        try store.saveIfDue();
    }
}

fn startEngineData(gpa: std.mem.Allocator) !void {
    var sim = machine();
    defer sim.deinit();
    try writtenData(&sim);
    const ops = sim.ops();
    startWork(gpa, &ops) catch |err| {
        try expectClosed(&sim);
        return err;
    };
    try expectClosed(&sim);
}

fn startWork(gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    var dir = try loop.datadir.openWithSys(ops, "/data");
    defer dir.release();
    var store = try loop.store_mod.Store.open(gpa, &dir, 2);
    defer store.deinit();
    var vault = try Vault.init(gpa);
    defer vault.deinit();
    var rec = try loop.recording.Recording.open(gpa, &dir, &vault, @backingInt(store.state.history));
    defer rec.close();
    // The record catches up with the input its lines did not reach.
    try rec.catchUp(store.state, store.last_wall_ns);
    try testing.expectEqual(store.state.ring.last, rec.engine_scope.last_engine_event);
    const out = try gpa.create(core.Outputs);
    defer gpa.destroy(out);
    const body = registerBody();
    const in = try core.input.fromLog(&body);
    try core.apply(store.state, &in, out);
    const wall = try store.append(&in.body);
    try rec.record(store.state, out.events.?, wall);
    try store.state.check();
}

test "a store replayed and a record caught up and written, every allocation failed" {
    try testing.checkAllAllocationFailures(testing.allocator, startEngineData, .{});
}

// ---------------------------------------------------------------------------------------------
// The runtime: every input the server takes, in the order it takes them
// ---------------------------------------------------------------------------------------------

const Runtime = loop.runtime.Runtime;

/// What the runtime hands out: the answer to the last call.
const Sink = struct {
    answered: ?loop.runtime.Answer = null,

    pub fn applied(_: *Sink, _: *const core.State) void {}
    pub fn answer(s: *Sink, a: loop.runtime.Answer) void {
        s.answered = a;
    }
    pub fn publish(_: *Sink, _: *const core.Outputs) void {}
};

/// A caller of a runtime, as a client on the socket.
const Caller = struct {
    rt: *Runtime,
    sink: Sink = .{},
    session: u64 = 0,
    number: u64 = 1,
    body: *[api.body_size_max]u8,

    fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
        return .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = session, .number = number };
    }

    fn register(c: *Caller) !void {
        try c.rt.call(.host, header(.register, 0, 0, ""), "", &c.sink);
        c.session = @backingInt(c.sink.answered.?.registered);
    }

    fn call(c: *Caller, m: api.MutationCall) !void {
        const request: api.Request = .{ .history = c.rt.state().history, .call = m };
        const body = try api.encodeToBuffer(api.Request, &request, c.body);
        try c.rt.call(.host, header(.request, c.session, c.number, body), body, &c.sink);
        switch (c.sink.answered.?) {
            .reply => c.number += 1,
            .refused, .registered => return error.TestUnexpectedResult,
        }
    }

    /// The driver answers every effect under way: done.
    fn drive(c: *Caller) !void {
        var rows: [core.limits.operations]core.EffectRow = undefined;
        var n: usize = 0;
        for (c.rt.state().operations.constSlice()) |*op| {
            rows[n] = op.effectRow();
            n += 1;
        }
        for (rows[0..n]) |*row| try c.rt.fromDriver(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .ok } }, &c.sink);
    }
};

fn runtimeLife(gpa: std.mem.Allocator) !void {
    var sim = machine();
    defer sim.deinit();
    const ops = sim.ops();
    runtimeWork(gpa, &ops) catch |err| {
        try expectClosed(&sim);
        return err;
    };
    try expectClosed(&sim);
}

/// A start, every kind of input that allocates on its way to the disk, a clean stop, and a start
/// that learns again what the inputs left under way.
fn runtimeWork(gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    const body = try testing.allocator.create([api.body_size_max]u8);
    defer testing.allocator.destroy(body);
    const rt = try gpa.create(Runtime);
    defer gpa.destroy(rt);
    try rt.open(gpa, ops, .{ .data = "/data", .segment_size_max = 600 });
    var open = true;
    defer if (open) rt.close(.crash);
    var c: Caller = .{ .rt = rt, .body = body };
    try c.register();
    // A computer: the record opens its scope.
    try c.call(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    try c.drive();
    const main = rt.state().computers.items[0].id;
    // It runs, so a program inside it may ask for a link.
    try c.call(.{ .computers = .{ .start = .{ .computer = main } } });
    try c.drive();
    // A secret: the vault keeps its value.
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    try c.call(.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("github"), .allowed_hosts = hosts, .value = try api.SecretValue.init(value) } } });
    // A checkpoint with a label, still being made when the engine stops.
    try c.call(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("first") } } });
    try c.call(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("pypi.org") } } });
    // A URL that holds the value: the vault takes it out. A word the runtime drops for want of
    // memory to do it is its way of saying so.
    try rt.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main, .helper_gen = 1, .url = try api.Url.init("https://login.example.com/?code=" ++ value) } } }, &c.sink);
    if (rt.stats.dropped != 0) return error.OutOfMemory;
    try testing.expectEqual(@as(u64, 1), rt.stats.redacted);
    try rt.tick(try ops.awakeNs(), &c.sink);
    // Made after the start that follows a clean stop: its event carries its label, which its
    // line is made from.
    open = false;
    rt.close(.clean);
    try rt.open(gpa, ops, .{ .data = "/data", .segment_size_max = 600 });
    open = true;
    try c.drive();
    var seq = rt.state().ring.last;
    const reached = while (seq > 0) : (seq -= 1) {
        const r = rt.state().ring.get(seq) orelse break null;
        switch (r.event) {
            .computer_checkpoint => |e| break e,
            else => {},
        }
    } else null;
    try testing.expectEqualStrings("first", reached.?.label.?.slice());
    try testing.expect(reached.?.taken);
}

test "the runtime: a start, every input that allocates, a stop and a start again, every allocation failed" {
    try testing.checkAllAllocationFailures(testing.allocator, runtimeLife, .{});
}

// ---------------------------------------------------------------------------------------------
// The client and its C interface
// ---------------------------------------------------------------------------------------------

fn clientWithNoEngine(gpa: std.mem.Allocator) !void {
    var tmp_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&tmp_buf, "/tmp/silo-oom-none-{d}", .{std.c.getpid()});
    const c = client_mod.Client.open(gpa, data, .{ .retries = 0, .io_timeout_ms = 100 }) catch |err| switch (err) {
        error.EngineUnreachable => null,
        error.OutOfMemory => return error.OutOfMemory,
        error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => return err,
    };
    if (c) |found| {
        found.close();
        return error.TestUnexpectedResult;
    }
    const r = client_mod.ReadClient.open(gpa, data, .{ .retries = 0, .io_timeout_ms = 100 }) catch |err| switch (err) {
        error.EngineUnreachable => return,
        error.OutOfMemory => return error.OutOfMemory,
        error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => return err,
    };
    r.close();
    return error.TestUnexpectedResult;
}

test "a client that finds no engine, every allocation failed" {
    try testing.checkAllAllocationFailures(testing.allocator, clientWithNoEngine, .{});
}

/// The status of a call, as the allocation that failed in it shows: `out_of_memory`, or a failure
/// with no message, whose message is the one allocation it could not make.
fn statusOf(st: silo.SiloStatus) !void {
    var s = st;
    defer _ = silo.silo_buf_free(&s.message);
    if (s.code == @backingInt(silo.Code.out_of_memory)) return error.OutOfMemory;
    if (s.code != 0 and s.message.ptr == null) return error.OutOfMemory;
}

fn cInterfaceWithNoEngine(gpa: std.mem.Allocator) !void {
    silo.useAllocator(gpa);
    defer silo.useAllocator(null);
    try statusOf(silo.silo_client_init());
    defer {
        const st = silo.silo_client_deinit();
        if (st.code != 0) std.debug.panic("silo_client_deinit: {d}: a handle or a buffer was left open", .{st.code});
    }
    var tmp_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&tmp_buf, "/tmp/silo-oom-none-{d}", .{std.c.getpid()});
    var handle: silo.SiloClient = 0;
    // No engine: the open fails by name, its message a buffer the caller frees.
    const st = silo.silo_client_open(.{ .ptr = data.ptr, .len = data.len }, &handle);
    try statusOf(st);
    try testing.expectEqual(@as(silo.SiloClient, 0), handle);
}

test "the C interface's open with no engine, every allocation failed" {
    try testing.checkAllAllocationFailures(testing.allocator, cInterfaceWithNoEngine, .{});
}

/// A call, a read of the whole state and a read, each answered as it should be.
fn clientSteps(c: *client_mod.Client, gpa: std.mem.Allocator, computer: api.ComputerId, mode: api.NetworkMode) !void {
    const set: api.MutationCall = .{ .network = .{ .set_mode = .{ .computer = computer, .mode = mode } } };
    switch (try c.call(&set)) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("set_mode refused: {s}\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        },
    }
    switch (try c.snapshot()) {
        .ok => |whole| gpa.destroy(whole),
        .refused => |code| {
            std.debug.print("snapshot refused: {s}\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        },
    }
    const list = try c.readReply(&.{ .computers = .list });
    defer gpa.destroy(list);
    try testing.expectEqual(std.meta.Tag(api.ReadReply).computers_list, api.tagOf(api.ReadReply, list));
}

test "a client against a live engine, every allocation failed, then carrying on" {
    const gpa = testing.allocator;
    var tmp = try support.TmpDir.make("oom-client");
    defer tmp.remove();
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var running = true;
    defer if (running) r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
    const computer = blk: {
        const c = try client_mod.Client.open(gpa, tmp.path(), .{});
        defer c.close();
        const setup: api.MutationCall = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } };
        const id = (try c.call(&setup)).accepted.computer.computer;
        // Secrets with long hosts, so the whole state comes in more than one message, and a
        // read of it can be cut short with the rest of it still on the connection.
        const secrets = @min(core.limits.secrets, 40);
        for (0..secrets) |i| {
            var hosts: api.SecretHosts = .{};
            for (0..api.secret_hosts_max) |j| {
                var host_buf: [api.Host.capacity]u8 = undefined;
                const label: [60]u8 = @splat('a' + @as(u8, @intCast(j)));
                try hosts.append(try api.Host.init(try std.fmt.bufPrint(&host_buf, "s{d}{s}.{s}.{s}.example.com", .{ i, label, label, label })));
            }
            var name_buf: [16]u8 = undefined;
            var value_buf: [24]u8 = undefined;
            const add: api.MutationCall = .{ .secrets = .{ .add = .{
                .name = try api.SecretName.init(try std.fmt.bufPrint(&name_buf, "secret{d}", .{i})),
                .allowed_hosts = hosts,
                .value = try api.SecretValue.init(try std.fmt.bufPrint(&value_buf, "tok_{d}_value", .{i})),
            } } };
            _ = (try c.call(&add)).accepted.secret;
        }
        if (core.limits.secrets >= 40) {
            const whole = try c.read(&.{ .engine = .snapshot });
            defer whole.deinit(gpa);
            try testing.expect(whole.bytes.len > api.ChunkBytes.capacity);
        }
        break :blk id;
    };
    const modes = [_]api.NetworkMode{ .open, .closed, .limited };
    var k: usize = 0;
    while (true) : (k += 1) {
        var failing: std.testing.FailingAllocator = .init(gpa, .{});
        const c = try client_mod.Client.open(failing.allocator(), tmp.path(), .{ .retry_delay_ms = 10, .io_timeout_ms = 5000 });
        defer c.close();
        // Allocation `k` from here on fails, whichever of the three it is in.
        failing.fail_index = failing.alloc_index + k;
        try support.waitIdle(tmp.path());
        clientSteps(c, failing.allocator(), computer, modes[k % modes.len]) catch |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        };
        const failed = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        // The same client carries on: a call that took a number is never sent again as another
        // call, and a read cut short leaves nothing for the next one to read.
        try support.waitIdle(tmp.path());
        try clientSteps(c, failing.allocator(), computer, modes[(k + 1) % modes.len]);
        if (!failed) break;
    }
    running = false;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// The command
// ---------------------------------------------------------------------------------------------

/// The number of the engine's last event, read without a session, so that reading it moves
/// nothing.
fn lastEvent(reads: *client_mod.ReadClient) !u64 {
    const r = try reads.readReply(&.{ .engine = .status });
    defer testing.allocator.destroy(r);
    return switch (client_mod.replyAs(.engine_status, r)) {
        .answer => |st| @backingInt(st.event_seq),
        .refused, .other => error.TestUnexpectedResult,
    };
}

/// Runs the command line `args` with `gpa`, its output written apart from it.
fn runCommand(gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer.Allocating) error{OutOfMemory}!?command.failure.Failure {
    var err_buf: [4096]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    const env: io.default_data.TestEnv = .{ .pairs = &.{} };
    const world: command.World = .{ .gpa = gpa, .out = &out.writer, .err = &err, .env = env.env(), .stdin = -1, .cwd = "/tmp" };
    const req = command.parse.parse(args);
    return command.execute(&world, &req);
}

/// Each line of `text` is one JSON object with its version: the record's own for a line of the
/// record, the form's for any other.
fn expectWholeLines(text: []const u8, version: u16) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
        defer parsed.deinit();
        try testing.expectEqual(@as(i64, version), parsed.value.object.get("v").?.integer);
    }
}

test "the command against a live engine, every allocation failed, then carrying on" {
    const gpa = testing.allocator;
    var tmp = try support.TmpDir.make("oom-command");
    defer tmp.remove();
    var out_dir = try support.TmpDir.make("oom-command-out");
    defer out_dir.remove();
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var running = true;
    defer if (running) r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
    const d = tmp.path();
    // A computer and two checkpoints of it: receipt 2 ends at the second.
    for ([_][]const []const u8{
        &.{ "--data", d, "computers", "setup", "main", "limited" },
        &.{ "--data", d, "checkpoints", "create", "1", "--label", "before" },
        &.{ "--data", d, "checkpoints", "create", "1" },
    }) |args| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try testing.expectEqual(@as(?command.failure.Failure, null), try runCommand(gpa, args, &out));
        try support.waitIdle(d);
    }
    var dest_buf: sys.PathBuf = undefined;
    const dest = try out_dir.sub(&dest_buf, "receipt.md");
    const reads = try client_mod.ReadClient.open(gpa, d, .{});
    defer reads.close();
    const Case = struct { args: []const []const u8, json: ?u16 = null, mutates: bool = false };
    const cases = [_]Case{
        .{ .args = &.{ "engine", "status", "--json" }, .json = 3 },
        .{ .args = &.{ "engine", "snapshot" } },
        .{ .args = &.{ "computers", "list" } },
        .{ .args = &.{ "checkpoints", "list", "1" } },
        .{ .args = &.{ "record", "query", "1" } },
        .{ .args = &.{ "record", "query", "--json" }, .json = 1 },
        .{ .args = &.{ "receipts", "get", "2" } },
        .{ .args = &.{ "receipts", "export", "2" } },
        .{ .args = &.{ "receipts", "export", "2", "--dest-path", dest, "--json" }, .json = 3 },
        .{ .args = &.{ "network", "allow_host", "1", "pypi.org", "--json" }, .json = 3, .mutates = true },
    };
    for (cases) |case| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "--data", d });
        try full.appendSlice(gpa, case.args);
        var k: usize = 0;
        while (true) : (k += 1) {
            errdefer std.debug.print("silo {s} {s}, allocation {d} failed\n", .{ case.args[0], case.args[1], k });
            var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = k });
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            const before = try lastEvent(reads);
            const got = runCommand(failing.allocator(), full.items, &out);
            const moved = try lastEvent(reads) - before;
            if (!failing.has_induced_failure) {
                // Every allocation the command makes was failed in turn: this run failed none.
                try testing.expectEqual(@as(?command.failure.Failure, null), try got);
                if (case.json) |v| try expectWholeLines(out.written(), v);
                break;
            }
            if (got) |failed| {
                const f = failed orelse return error.TestUnexpectedResult;
                switch (f) {
                    .out_of_memory => {},
                    // Never a call sent and its outcome unknown, nor any other failure.
                    else => {
                        std.debug.print("failed with {s}\n", .{command.failure.nameOf(f)});
                        return error.TestUnexpectedResult;
                    },
                }
            } else |err| switch (err) {
                error.OutOfMemory => {},
            }
            // A read moves no event. A mutating call whose allocation failed was never sent:
            // at most its session was opened.
            if (case.mutates) try testing.expect(moved <= 1) else try testing.expectEqual(@as(u64, 0), moved);
            // The same command, run again unfailed, does what it is asked.
            var again: std.Io.Writer.Allocating = .init(gpa);
            defer again.deinit();
            const before_again = try lastEvent(reads);
            try testing.expectEqual(@as(?command.failure.Failure, null), try runCommand(gpa, full.items, &again));
            if (case.json) |v| try expectWholeLines(again.written(), v);
            if (!case.mutates) try testing.expectEqual(before_again, try lastEvent(reads));
        }
    }
    // And the engine answers as before.
    var status: std.Io.Writer.Allocating = .init(gpa);
    defer status.deinit();
    try testing.expectEqual(@as(?command.failure.Failure, null), try runCommand(gpa, &.{ "--data", d, "engine", "status", "--json" }, &status));
    try expectWholeLines(status.written(), 3);
    running = false;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Planted: what the sweep catches
// ---------------------------------------------------------------------------------------------

fn swallows(gpa: std.mem.Allocator) !void {
    const buf = gpa.alloc(u8, 16) catch return;
    gpa.free(buf);
}

test "planted: an allocation failure carried on from without a word is caught" {
    try testing.expectError(error.SwallowedOutOfMemoryError, testing.checkAllAllocationFailures(testing.allocator, swallows, .{}));
}

fn opensThenFails(gpa: std.mem.Allocator) !void {
    var sim = machine();
    defer sim.deinit();
    sim.mkdirDurable("/r");
    const ops = sim.ops();
    const fd = try ops.open("/r/f", .write_create);
    const buf = gpa.alloc(u8, 16) catch |err| {
        try expectClosed(&sim);
        return err;
    };
    defer gpa.free(buf);
    ops.close(fd);
}

test "planted: a descriptor left open when an allocation fails is caught" {
    try testing.expectError(error.DescriptorLeaked, testing.checkAllAllocationFailures(testing.allocator, opensThenFails, .{}));
}
