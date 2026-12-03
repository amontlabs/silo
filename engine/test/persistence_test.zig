//! The engine's runtime against cases the simulators do not generate: a secret's name that holds
//! its own value in another form the vault looks for, a value a library percent-encoded into a
//! URL, a record whose files were lost while the engine was stopped, and a data directory with
//! a file that is not a regular file where the engine reads one. The runtime runs on the
//! simulated machine, but for the last case, which needs the real one.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const recorder = @import("recorder");
const support = @import("support");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const SimSys = io.sim_sys.SimSys;
const Runtime = loop.runtime.Runtime;
const Answer = loop.runtime.Answer;
const testing = std.testing;
const gpa = testing.allocator;

/// A runtime on a simulated machine, with one session of the host, and the last answer it gave.
const Engine = struct {
    sim: SimSys,
    ops: sys.Sys,
    rt: Runtime,
    session: u64 = 0,
    number: u64 = 1,
    answered: ?Answer = null,
    body: [api.body_size_max]u8 = undefined,

    fn start(e: *Engine) !void {
        e.sim = .init(gpa, .{});
        e.ops = e.sim.ops();
        try e.rt.open(gpa, &e.ops, .{ .data = "/data" });
        try e.register();
    }

    fn register(e: *Engine) !void {
        e.answered = null;
        try e.rt.call(.host, header(.register, 0, 0, ""), "", e.sink());
        e.session = @backingInt(e.answered.?.registered);
        e.number = 1;
    }

    fn stop(e: *Engine) void {
        e.rt.close(.clean);
        e.sim.deinit();
    }

    fn sink(e: *Engine) Sink {
        return .{ .e = e };
    }

    const Sink = struct {
        e: *Engine,
        pub fn applied(_: Sink, _: *const core.State) void {}
        pub fn answer(s: Sink, a: Answer) void {
            s.e.answered = a;
        }
        pub fn publish(_: Sink, _: *const core.Outputs) void {}
    };

    fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
        return .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = session, .number = number };
    }

    fn send(e: *Engine, call: api.MutationCall) !Answer {
        const request: api.Request = .{ .history = e.rt.state().history, .call = call };
        const body = try api.encodeToBuffer(api.Request, &request, &e.body);
        e.answered = null;
        try e.rt.call(.host, header(.request, e.session, e.number, body), body, e.sink());
        const a = e.answered.?;
        switch (a) {
            .reply => e.number += 1,
            .refused, .registered => {},
        }
        return a;
    }

    /// The driver answers every effect under way: done.
    fn drive(e: *Engine) !void {
        var rows: [core.limits.operations]core.EffectRow = undefined;
        var n: usize = 0;
        for (e.rt.state().operations.constSlice()) |*op| {
            rows[n] = op.effectRow();
            n += 1;
        }
        for (rows[0..n]) |*row| try e.rt.fromDriver(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .ok } }, e.sink());
    }

    /// The path of the first file that holds `needle`, as reads see the files.
    fn fileHolding(e: *Engine, needle: []const u8, out: []u8) !?[]const u8 {
        const files = try e.sim.files(gpa);
        defer {
            for (files) |f| gpa.free(f.path);
            gpa.free(files);
        }
        for (files) |f| {
            if (std.mem.indexOf(u8, f.bytes, needle) != null) {
                const n = @min(out.len, f.path.len);
                @memcpy(out[0..n], f.path[0..n]);
                return out[0..n];
            }
        }
        return null;
    }
};

fn addSecret(name: []const u8, host: []const u8, value: []const u8) !api.MutationCall {
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init(host));
    return .{ .secrets = .{ .add = .{ .name = try api.SecretName.init(name), .allowed_hosts = hosts, .value = try api.SecretValue.init(value) } } };
}

test "a secret whose name holds the base64 of its own value is refused before it is written" {
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try e.start();
    defer e.stop();
    const value = "hunter2-token";
    // The URL-safe base64 of the value, unpadded, is a valid secret name: letters, digits, `-`
    // and `_`. Any form the vault looks for is the value written down.
    var name_buf: [64]u8 = undefined;
    const name = std.base64.url_safe_no_pad.Encoder.encode(&name_buf, value);
    const a = try e.send(try addSecret(name, "api.example.com", value));
    var path_buf: [256]u8 = undefined;
    const holder = try e.fileHolding(name, &path_buf);
    switch (a) {
        .refused => |code| try testing.expectEqual(api.ErrorCode.invalid_input, code),
        .reply, .registered => {
            std.debug.print("accepted; the base64 of the value is in {s}\n", .{holder orelse "no file"});
            return error.TestUnexpectedResult;
        },
    }
    try testing.expectEqual(@as(?[]const u8, null), holder);
    try testing.expectEqual(@as(usize, 0), e.rt.vault.count());
}

test "a value percent-encoded in a URL a program asked to open is never kept" {
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try e.start();
    defer e.stop();
    const main = switch (try e.send(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })) {
        .reply => |r| r.accepted.computer.computer,
        .refused, .registered => return error.TestUnexpectedResult,
    };
    try e.drive();
    // Only a computer that runs asks for a link: its helper is of generation 1.
    switch (try e.send(.{ .computers = .{ .start = .{ .computer = main } } })) {
        .reply => {},
        .refused, .registered => return error.TestUnexpectedResult,
    }
    try e.drive();
    // A value with characters a URL reserves, as cloud keys have: a library that puts it in a
    // query encodes them, so the URL never holds the value as it is.
    const value = "wJalrXUtnFEMI/K7MDENG+bPxRfiCY=";
    switch (try e.send(try addSecret("aws", "s3.amazonaws.com", value))) {
        .reply => {},
        .refused, .registered => return error.TestUnexpectedResult,
    }
    const encoded = "wJalrXUtnFEMI%2FK7MDENG%2BbPxRfiCY%3D";
    for ([_][]const u8{
        "https://login.example.com/cb?key=" ++ encoded,
        // Lowercase hex, which some encoders write.
        "https://login.example.com/cb?key=wJalrXUtnFEMI%2fK7MDENG%2bbPxRfiCY%3d",
    }) |url| {
        try e.rt.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main, .helper_gen = 1, .url = try api.Url.init(url) } } }, e.sink());
    }
    var path_buf: [256]u8 = undefined;
    if (try e.fileHolding("wJalrXUtnFEMI%2", &path_buf)) |holder| {
        std.debug.print("the percent-encoded value is in {s}; {d} links kept\n", .{ holder, e.rt.state().links.len });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(@as(usize, 0), e.rt.state().links.len);
}

test "a record that lost lines the ring no longer holds stops the start, never begins again empty" {
    // The engine's own scope, which holds every event, and a computer's.
    var went_on: usize = 0;
    for ([_]bool{ true, false }) |engine_scope| {
        const e = try gpa.create(Engine);
        defer gpa.destroy(e);
        e.sim = .init(gpa, .{});
        defer e.sim.deinit();
        e.ops = e.sim.ops();
        try e.rt.open(gpa, &e.ops, .{ .data = "/data" });
        try e.register();
        const main = switch (try e.send(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })) {
            .reply => |r| r.accepted.computer.computer,
            .refused, .registered => {
                e.rt.close(.clean);
                return error.TestUnexpectedResult;
            },
        };
        try e.drive();
        // The ring turns over: the computer's first events, and the engine's, leave it.
        while (e.rt.state().ring.oldest() <= 8) try e.register();
        // The engine stops cleanly, and the scope's files go while it is stopped, as a user or
        // a tool that cleans up would take them.
        var name_buf: [24]u8 = undefined;
        const scope = if (engine_scope) "engine" else recorder.scopeName(&name_buf, @backingInt(main));
        var dir_buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&dir_buf, "{s}/{s}", .{ e.rt.recording.rootZ(), scope });
        e.rt.close(.clean);
        e.sim.removeDurable(dir);
        if (e.rt.open(gpa, &e.ops, .{ .data = "/data" })) |_| {
            defer e.rt.close(.crash);
            // What a reader is now handed: a record that begins with an event of the middle.
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            const page = recorder.queryWithSys(gpa, &e.ops, dir, if (engine_scope) 0 else @backingInt(main), .{ .limit = 1 }, &out);
            const verified = try recorder.verifyWithSys(gpa, &e.ops, dir, if (engine_scope) 0 else @backingInt(main));
            const first = if (page) |_| out.items else |_| "";
            const source = if (std.mem.indexOf(u8, first, "\"source\"")) |at| first[at..@min(first.len, at + 48)] else "no line";
            std.debug.print("{s}: the start went on; the record now reads {t} with {d} lines, its first {s}\n", .{ scope, verified.outcome, verified.lines, source });
            went_on += 1;
        } else |err| try testing.expectEqual(error.RecordLinesLost, err);
    }
    try testing.expectEqual(@as(usize, 0), went_on);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

/// Opens the write end of a FIFO after a while, so that a reader blocked on it goes on.
const Unblocker = struct {
    path: [:0]const u8,
    began: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),

    fn run(u: *Unblocker) void {
        sys.sleepMs(500);
        u.began.store(true, .release);
        while (!u.done.load(.acquire)) {
            const fd = std.c.open(u.path.ptr, .{ .ACCMODE = .WRONLY, .NONBLOCK = true });
            if (fd >= 0) {
                sys.close(fd);
                return;
            }
            sys.sleepMs(5);
        }
    }
};

test "a file of the data directory that is not a regular file is refused at once, never waited on" {
    var tmp = try support.TmpDir.make("fifo");
    defer tmp.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try tmp.sub(&data_buf, "data");
    {
        var dir = try loop.datadir.open(data);
        defer dir.release();
        _ = try loop.datadir.loadSealKey(&dir);
    }
    var key_buf: sys.PathBuf = undefined;
    const key = try tmp.sub(&key_buf, "data/engine/seal.key");
    try sys.unlink(key);
    try testing.expectEqual(@as(c_int, 0), mkfifo(key.ptr, 0o600));

    var unblocker: Unblocker = .{ .path = key };
    const thread = try std.Thread.spawn(.{}, Unblocker.run, .{&unblocker});
    const got = blk: {
        var dir = try loop.datadir.open(data);
        defer dir.release();
        break :blk loop.datadir.loadSealKey(&dir);
    };
    const waited = unblocker.began.load(.acquire);
    unblocker.done.store(true, .release);
    thread.join();
    if (waited) {
        std.debug.print("the start waited on the FIFO until a writer opened it, then said {any}\n", .{got});
        return error.TestUnexpectedResult;
    }
    try testing.expectError(error.InsecurePermissions, got);
}

// ---------------------------------------------------------------------------------------------
// A secret's value in a link, escaped as one URL nested in another holds it
// ---------------------------------------------------------------------------------------------

test "W3-P2: a value escaped twice, as a URL nested in a query holds it, is never kept" {
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try e.start();
    defer e.stop();
    const main = switch (try e.send(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })) {
        .reply => |r| r.accepted.computer.computer,
        .refused, .registered => return error.TestUnexpectedResult,
    };
    try e.drive();
    // Only a computer that runs asks for a link: its helper is of generation 1.
    switch (try e.send(.{ .computers = .{ .start = .{ .computer = main } } })) {
        .reply => {},
        .refused, .registered => return error.TestUnexpectedResult,
    }
    try e.drive();
    const value = "wJalrXUtnFEMI/K7MDENG+bPxRfiCY=";
    switch (try e.send(try addSecret("aws", "s3.amazonaws.com", value))) {
        .reply => {},
        .refused, .registered => return error.TestUnexpectedResult,
    }
    // A sign-in page's `continue` holds the URL to go back to, escaped once more: the value's
    // own escapes become `%25XX`. The page undoes one level, the app it sends back to the other.
    const url = "https://login.example.com/?continue=https%3A%2F%2Fapp.example.com%2Fcb%3Fkey%3DwJalrXUtnFEMI%252FK7MDENG%252BbPxRfiCY%253D";
    try e.rt.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main, .helper_gen = 1, .url = try api.Url.init(url) } } }, e.sink());
    var path_buf: [256]u8 = undefined;
    if (try e.fileHolding("wJalrXUtnFEMI%252F", &path_buf)) |holder| {
        std.debug.print("the value escaped twice is in {s}; {d} links kept\n", .{ holder, e.rt.state().links.len });
        return error.TestUnexpectedResult;
    }
}

test "W3-P2: the forms Track 6 claims are each dropped" {
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try e.start();
    defer e.stop();
    const main = switch (try e.send(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })) {
        .reply => |r| r.accepted.computer.computer,
        .refused, .registered => return error.TestUnexpectedResult,
    };
    try e.drive();
    // Only a computer that runs asks for a link: its helper is of generation 1.
    switch (try e.send(.{ .computers = .{ .start = .{ .computer = main } } })) {
        .reply => {},
        .refused, .registered => return error.TestUnexpectedResult,
    }
    try e.drive();
    const value = "wJalrXUtnFEMI/K7MDENG+bPxRfiCY=";
    switch (try e.send(try addSecret("aws", "s3.amazonaws.com", value))) {
        .reply => {},
        .refused, .registered => return error.TestUnexpectedResult,
    }
    switch (try e.send(try addSecret("phrase", "api.example.com", "correct horse battery"))) {
        .reply => {},
        .refused, .registered => return error.TestUnexpectedResult,
    }
    // The value's standard base64 holds `+`, `/` or `=`; escaped, no form of it is found as it is.
    var b64_buf: [64]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&b64_buf, value);
    var esc_buf: [192]u8 = undefined;
    var esc_len: usize = 0;
    for (b64) |ch| {
        const s = switch (ch) {
            '+' => "%2B",
            '/' => "%2F",
            '=' => "%3D",
            else => &[_]u8{ch},
        };
        @memcpy(esc_buf[esc_len..][0..s.len], s);
        esc_len += s.len;
    }
    var b64_url_buf: [256]u8 = undefined;
    const b64_url = try std.fmt.bufPrint(&b64_url_buf, "https://login.example.com/cb?t={s}", .{esc_buf[0..esc_len]});
    var full_buf: [256]u8 = undefined;
    var full_len: usize = 0;
    for (value) |ch| full_len += (try std.fmt.bufPrint(full_buf[full_len..], "%{X:0>2}", .{ch})).len;
    var full_url_buf: [320]u8 = undefined;
    const full_url = try std.fmt.bufPrint(&full_url_buf, "https://login.example.com/cb?k={s}", .{full_buf[0..full_len]});
    const urls = [_][]const u8{
        // Mixed case.
        "https://login.example.com/cb?key=wJalrXUtnFEMI%2fK7MDENG%2BbPxRfiCY%3d",
        // An escape that does not read, right before the value.
        "https://login.example.com/cb?a=%ZZwJalrXUtnFEMI%2FK7MDENG%2BbPxRfiCY%3D",
        // One byte escaped, the others as they are.
        "https://login.example.com/cb?key=wJalrXUtnFEMI%2FK7MDENG+bPxRfiCY=",
        // `+` read as a space.
        "https://login.example.com/cb?q=correct+horse+battery",
        // The value's base64, escaped.
        b64_url,
        // Every byte escaped.
        full_url,
    };
    var kept: usize = 0;
    for (urls) |url| {
        try e.rt.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main, .helper_gen = 1, .url = try api.Url.init(url) } } }, e.sink());
        // A link kept with the value replaced by its placeholder is right: only the URL as it
        // came, in a file, is a leak.
        var path_buf: [256]u8 = undefined;
        if (try e.fileHolding(url[std.mem.indexOfScalar(u8, url, '=').? + 1 ..], &path_buf)) |holder| {
            std.debug.print("kept as it came, in {s}: {s}\n", .{ holder, url });
            kept += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), kept);
}
