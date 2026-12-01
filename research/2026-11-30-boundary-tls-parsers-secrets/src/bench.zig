//! `boundary-bench`: what the boundary's own work costs, on this machine, with no network.
//!
//! It times each piece on bodies of 100 KB, 1 MB and 10 MB that look like what passes: JSON as a
//! registry or an API sends it, and a model's stream of events. Each line is the best of the
//! rounds asked for, in megabytes a second and in microseconds for a 16 KiB piece, the size TLS
//! delivers. The build is the one the helper ships with: runtime safety checks on.
//!
//! ```
//! boundary-bench [<rounds>]
//! ```

const std = @import("std");
const c = std.c;
const match = @import("match.zig");
const scan = @import("scan.zig");
const redact = @import("redact.zig");
const guard = @import("guard.zig");
const decode = @import("decode.zig");
const facts = @import("facts.zig");
const call = @import("call.zig");
const http1 = @import("http1.zig");
const swap = @import("swap.zig");
const mint = @import("mint.zig");
const clienthello = @import("clienthello.zig");
const json = @import("json.zig");

extern fn silo_bench_compress(kind: c_int, in: [*]const u8, in_len: usize, out: [*]u8, out_cap: usize, flush_every: usize) usize;

const gpa = std.heap.c_allocator;
const piece_len = 16 * 1024;

fn now() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    _ = c.write(1, text.ptr, text.len);
}

var rounds: usize = 7;

/// The best time of `rounds` runs of `f(ctx)`, in nanoseconds.
fn best(ctx: anytype, comptime f: anytype) u64 {
    var least: u64 = std.math.maxInt(u64);
    for (0..rounds) |_| {
        const start = now();
        f(ctx);
        least = @min(least, now() - start);
    }
    return least;
}

fn report(what: []const u8, body: []const u8, bytes: usize, ns: u64) void {
    const mb = @as(f64, @floatFromInt(bytes)) / 1e6;
    const seconds = @as(f64, @floatFromInt(ns)) / 1e9;
    const per_piece = @as(f64, @floatFromInt(ns)) / 1e3 * @as(f64, piece_len) / @as(f64, @floatFromInt(bytes));
    say("{s:<46} {s:<10} {d:>9.0} MB/s {d:>8.2} us per 16 KiB {d:>9.2} ms in all", .{ what, body, mb / seconds, per_piece, seconds * 1e3 });
}

// Bodies.

const words = [_][]const u8{ "name", "version", "description", "dependencies", "resolved", "integrity", "tarball", "license", "repository", "maintainers", "express", "lodash", "typescript", "https://registry.npmjs.org/", "sha512-", "MIT", "1.2.3", "^4.17.21", "node", "engines" };

/// JSON as a registry sends it: nested objects of short keys and values, with long hashes.
fn makeJson(size: usize, seed: u64) []u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(gpa, "{\"versions\":{") catch unreachable;
    var n: usize = 0;
    while (out.items.len < size - 200) : (n += 1) {
        var buf: [400]u8 = undefined;
        var hash: [64]u8 = undefined;
        for (&hash) |*h| h.* = std.base64.standard_alphabet_chars[r.uintLessThan(usize, 64)];
        const entry = std.fmt.bufPrint(&buf, "{s}\"{d}.{d}.{d}\":{{\"{s}\":\"{s}\",\"{s}\":{{\"{s}\":\"{s}\",\"{s}\":\"sha512-{s}==\"}},\"{s}\":{d},\"{s}\":[\"{s}\",\"{s}\"]}}", .{
            if (n == 0) "" else ",\n",               r.uintLessThan(u8, 20),                  r.uintLessThan(u8, 50),                  n,
            words[r.uintLessThan(usize, words.len)], words[r.uintLessThan(usize, words.len)], words[r.uintLessThan(usize, words.len)], words[r.uintLessThan(usize, words.len)],
            words[r.uintLessThan(usize, words.len)], words[r.uintLessThan(usize, words.len)], hash,                                    words[r.uintLessThan(usize, words.len)],
            r.int(u32),                              words[r.uintLessThan(usize, words.len)], words[r.uintLessThan(usize, words.len)], words[r.uintLessThan(usize, words.len)],
        }) catch unreachable;
        out.appendSlice(gpa, entry) catch unreachable;
    }
    out.appendSlice(gpa, "}}") catch unreachable;
    return out.toOwnedSlice(gpa) catch unreachable;
}

/// A model's reply as a stream of events, in Anthropic's format: text in small pieces, a tool
/// call now and then, and the counts at the end.
fn makeEvents(size: usize, seed: u64) []u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(gpa, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_01\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-fable-5-2\",\"content\":[],\"usage\":{\"input_tokens\":2500,\"cache_read_input_tokens\":90000,\"cache_creation_input_tokens\":1200,\"output_tokens\":1}}}\n\n") catch unreachable;
    var index: usize = 0;
    while (out.items.len < size - 600) : (index += 1) {
        var buf: [512]u8 = undefined;
        const tool = index % 8 == 7;
        const start = if (tool)
            std.fmt.bufPrint(&buf, "event: content_block_start\ndata: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"toolu_{d}\",\"name\":\"bash\",\"input\":{{}}}}}}\n\n", .{ index, index }) catch unreachable
        else
            std.fmt.bufPrint(&buf, "event: content_block_start\ndata: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}\n\n", .{index}) catch unreachable;
        out.appendSlice(gpa, start) catch unreachable;
        for (0..40) |_| {
            if (out.items.len >= size - 600) break;
            const a = words[r.uintLessThan(usize, words.len)];
            const b = words[r.uintLessThan(usize, words.len)];
            const delta = if (tool)
                std.fmt.bufPrint(&buf, "event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"{s} {s}\"}}}}\n\n", .{ index, a, b }) catch unreachable
            else
                std.fmt.bufPrint(&buf, "event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"text_delta\",\"text\":\" {s} {s}\"}}}}\n\n", .{ index, a, b }) catch unreachable;
            out.appendSlice(gpa, delta) catch unreachable;
        }
        const stop = std.fmt.bufPrint(&buf, "event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{index}) catch unreachable;
        out.appendSlice(gpa, stop) catch unreachable;
    }
    out.appendSlice(gpa, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":4096}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n") catch unreachable;
    return out.toOwnedSlice(gpa) catch unreachable;
}

/// A request to a model: a long conversation, as an agent program sends it on each turn.
fn makeRequest(size: usize, seed: u64) []u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(gpa, "{\"model\":\"claude-fable-5-2\",\"max_tokens\":32000,\"stream\":true,\"thinking\":{\"type\":\"adaptive\"},\"tools\":[{\"name\":\"bash\",\"input_schema\":{\"type\":\"object\"}}],\"messages\":[") catch unreachable;
    var n: usize = 0;
    while (out.items.len < size - 400) : (n += 1) {
        var buf: [1200]u8 = undefined;
        var text: [700]u8 = undefined;
        var at: usize = 0;
        while (at < 640) {
            const w = words[r.uintLessThan(usize, words.len)];
            @memcpy(text[at..][0..w.len], w);
            text[at + w.len] = ' ';
            at += w.len + 1;
        }
        const entry = if (n % 2 == 0)
            std.fmt.bufPrint(&buf, "{s}{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_{d}\",\"content\":\"{s}\"}}]}}", .{ if (n == 0) "" else ",", n, text[0..at] }) catch unreachable
        else
            std.fmt.bufPrint(&buf, ",{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}},{{\"type\":\"tool_use\",\"id\":\"toolu_{d}\",\"name\":\"bash\",\"input\":{{\"command\":\"ls -la\"}}}}]}}", .{ text[0..at], n + 1 }) catch unreachable;
        out.appendSlice(gpa, entry) catch unreachable;
    }
    out.appendSlice(gpa, "]}") catch unreachable;
    return out.toOwnedSlice(gpa) catch unreachable;
}

fn randomToken(r: std.Random, prefix: []const u8, len: usize) []u8 {
    const out = gpa.alloc(u8, len) catch unreachable;
    @memcpy(out[0..prefix.len], prefix);
    for (out[prefix.len..]) |*b| b.* = std.base64.url_safe_alphabet_chars[r.uintLessThan(usize, 62)];
    return out;
}

/// A set of `n` secrets shaped like API keys, with a placeholder of the same shape for each.
fn makeSet(n: usize, mode: match.Mode, len: usize) match.Set {
    var prng = std.Random.DefaultPrng.init(0x5ec2e7 + n);
    const r = prng.random();
    const ins = gpa.alloc(match.SecretIn, n) catch unreachable;
    for (ins) |*in| in.* = .{ .value = randomToken(r, "sk-ant-" ++ "api03-", len), .mask = randomToken(r, "sk-ant-" ++ "api03-", len) };
    return match.Set.init(gpa, ins, .{ .mode = mode }) catch unreachable;
}

// What is timed.

const Sink = struct {
    hits: usize = 0,
    pub fn hit(s: *Sink, _: usize, _: u32) void {
        s.hits += 1;
    }
};

const Copy = struct { body: []const u8, out: []u8 };
fn runCopy(x: Copy) void {
    var at: usize = 0;
    while (at < x.body.len) : (at += piece_len) {
        const n = @min(piece_len, x.body.len - at);
        @memcpy(x.out[at..][0..n], x.body[at..][0..n]);
    }
    std.mem.doNotOptimizeAway(x.out[x.body.len - 1]);
}

const Scan = struct { set: *const match.Set, body: []const u8 };
fn runScan(x: Scan) void {
    var sink: Sink = .{};
    x.set.table.scan(x.body, &sink);
    std.mem.doNotOptimizeAway(sink.hits);
}

const Redact = struct { r: *redact.Redactor, body: []const u8, piece: usize };
fn runRedact(x: Redact) void {
    x.r.reset();
    var at: usize = 0;
    var total: usize = 0;
    while (at < x.body.len) : (at += x.piece) {
        const n = @min(x.piece, x.body.len - at);
        x.r.content(x.body[at..][0..n]) catch unreachable;
        const ready = x.r.ready();
        total += ready.len;
        x.r.consume(ready.len);
    }
    x.r.finish();
    total += x.r.ready().len;
    x.r.consume(x.r.ready().len);
    std.mem.doNotOptimizeAway(total);
}

const Discard = struct {
    total: usize = 0,
    pub fn plain(d: *Discard, bytes: []const u8) void {
        d.total += bytes.len;
    }
};

const Guarded = struct { set: *const match.Set, coded: []const u8, coding: decode.Coding };
fn runGuard(x: Guarded) void {
    var g = guard.Guard.init(gpa, x.set, x.coding, 1 << 34) catch unreachable;
    defer g.deinit(gpa);
    var sink: Discard = .{};
    var at: usize = 0;
    while (at < x.coded.len) : (at += piece_len) {
        g.content(x.coded[at..][0..@min(piece_len, x.coded.len - at)], &sink);
        if (g.verdict() == .cut) unreachable;
    }
    std.mem.doNotOptimizeAway(sink.total);
}

fn runDecode(x: Guarded) void {
    var dec = decode.Decoder.init(x.coding, 1 << 34) catch unreachable;
    defer dec.deinit();
    var scratch: [64 * 1024]u8 = undefined;
    var sink: Discard = .{};
    var at: usize = 0;
    while (at < x.coded.len) : (at += piece_len) {
        dec.feed(x.coded[at..][0..@min(piece_len, x.coded.len - at)], &scratch, &sink) catch unreachable;
    }
    std.mem.doNotOptimizeAway(sink.total);
}

const NoFacts = struct {
    n: usize = 0,
    pub fn fact(s: *NoFacts, _: facts.Fact) void {
        s.n += 1;
    }
};

const Parse = struct { body: []const u8, side: facts.Side, framing: call.Framing };
fn runParse(x: Parse) void {
    var sink: NoFacts = .{};
    var body: call.Body(NoFacts) = undefined;
    body.init(.anthropic_messages, x.side, x.framing, &sink);
    var at: usize = 0;
    while (at < x.body.len) : (at += piece_len) body.plain(x.body[at..][0..@min(piece_len, x.body.len - at)]);
    body.finish();
    if (body.unread != 0) unreachable;
    std.mem.doNotOptimizeAway(sink.n);
}

const Tokens = struct {
    n: usize = 0,
    pub fn event(s: *Tokens, _: json.Event) void {
        s.n += 1;
    }
};
fn runTokenize(body: []const u8) void {
    var t: json.Tokenizer = .{};
    var sink: Tokens = .{};
    t.feed(body, &sink) catch unreachable;
    std.mem.doNotOptimizeAway(sink.n);
}

fn runStdJson(body: []const u8) void {
    var scanner = std.json.Scanner.initCompleteInput(gpa, body);
    defer scanner.deinit();
    var n: usize = 0;
    while (true) {
        const token = scanner.next() catch unreachable;
        if (token == .end_of_document) break;
        n += 1;
    }
    std.mem.doNotOptimizeAway(n);
}

/// Zig's own decoders, which pull their input: timed on a whole body, for comparison.
const StdDecode = struct { coded: []const u8, coding: decode.Coding, out: []u8 };
fn runStdDecode(x: StdDecode) void {
    var in: std.Io.Reader = .fixed(x.coded);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var total: usize = 0;
    switch (x.coding) {
        .gzip => {
            var d: std.compress.flate.Decompress = .init(&in, .gzip, &window);
            total = d.reader.readSliceShort(x.out) catch unreachable;
        },
        .zstd => {
            const zwindow = gpa.alloc(u8, 16 * 1024 * 1024) catch unreachable;
            defer gpa.free(zwindow);
            var d: std.compress.zstd.Decompress = .init(&in, zwindow, .{ .window_len = 8 * 1024 * 1024 });
            total = d.reader.readSliceShort(x.out) catch unreachable;
        },
        else => unreachable,
    }
    std.mem.doNotOptimizeAway(total);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var it = init.args.iterate();
    _ = it.next();
    if (it.next()) |text| rounds = std.fmt.parseInt(usize, text, 10) catch 7;

    say("boundary-bench: best of {d} rounds, safety checks on, codecs {s}", .{ rounds, decode.versions() });
    const sizes = [_]struct { name: []const u8, bytes: usize }{ .{ .name = "100 KB", .bytes = 100_000 }, .{ .name = "1 MB", .bytes = 1_000_000 }, .{ .name = "10 MB", .bytes = 10_000_000 } };

    var set1_runs = makeSet(1, .runs, 108);
    var set5_runs = makeSet(5, .runs, 108);
    var set50_runs = makeSet(50, .runs, 108);
    var set1_whole = makeSet(1, .whole, 108);
    var set50_whole = makeSet(50, .whole, 108);
    say("windows looked for: 1 secret {d}, 5 secrets {d}, 50 secrets {d} (any 12 in a row); 1 secret {d}, 50 secrets {d} (whole values)", .{
        set1_runs.table.grams.len, set5_runs.table.grams.len, set50_runs.table.grams.len, set1_whole.table.grams.len, set50_whole.table.grams.len,
    });

    for (sizes) |size| {
        const body = makeJson(size.bytes, 1);
        const events = makeEvents(size.bytes, 2);
        const out = gpa.alloc(u8, body.len) catch unreachable;
        say("", .{});
        report("copy, nothing else", size.name, body.len, best(Copy{ .body = body, .out = out }, runCopy));
        report("search only, 1 secret, 12 in a row", size.name, body.len, best(Scan{ .set = &set1_runs, .body = body }, runScan));
        report("search only, 50 secrets, 12 in a row", size.name, body.len, best(Scan{ .set = &set50_runs, .body = body }, runScan));

        inline for (.{ .{ "JSON, 1 secret, 12 in a row", &set1_runs }, .{ "JSON, 5 secrets, 12 in a row", &set5_runs }, .{ "JSON, 50 secrets, 12 in a row", &set50_runs }, .{ "JSON, 1 secret, whole values", &set1_whole }, .{ "JSON, 50 secrets, whole values", &set50_whole } }) |case| {
            var r = redact.Redactor.init(gpa, case[1], piece_len) catch unreachable;
            report("removal: " ++ case[0], size.name, body.len, best(Redact{ .r = &r, .body = body, .piece = piece_len }, runRedact));
            r.deinit(gpa);
        }
        {
            var r = redact.Redactor.init(gpa, &set1_runs, piece_len) catch unreachable;
            report("removal: events, 1 secret, 12 in a row", size.name, events.len, best(Redact{ .r = &r, .body = events, .piece = piece_len }, runRedact));
            report("removal: events in pieces of 200 bytes", size.name, events.len, best(Redact{ .r = &r, .body = events, .piece = 200 }, runRedact));
            r.deinit(gpa);
        }

        const coded = gpa.alloc(u8, body.len + 4096) catch unreachable;
        inline for (.{ .{ "gzip", decode.Coding.gzip, 1 }, .{ "zstd", decode.Coding.zstd, 4 }, .{ "brotli", decode.Coding.br, 5 } }) |case| {
            const n = silo_bench_compress(case[2], body.ptr, body.len, coded.ptr, coded.len, 0);
            const wire = coded[0..n];
            var name: [64]u8 = undefined;
            const label = std.fmt.bufPrint(&name, "{s} ({d}% of plain)", .{ size.name, n * 100 / body.len }) catch unreachable;
            const decode_ns = best(Guarded{ .set = &set1_runs, .coded = wire, .coding = case[1] }, runDecode);
            const guard_ns = best(Guarded{ .set = &set1_runs, .coded = wire, .coding = case[1] }, runGuard);
            // Counted in the plain bytes that come out, which is what the search reads.
            report("decode only: " ++ case[0], label, body.len, decode_ns);
            report("decode and search: " ++ case[0] ++ ", 1 secret", label, body.len, guard_ns);
        }
        {
            // Events compressed with a flush after each piece, as a host streams them.
            const n = silo_bench_compress(1, events.ptr, events.len, coded.ptr, coded.len, 2000);
            report("decode and search: gzip events, flushed", size.name, events.len, best(Guarded{ .set = &set1_runs, .coded = coded[0..n], .coding = .gzip }, runGuard));
        }
        if (size.bytes <= 1_000_000) {
            // Zig's own decoders on the same bytes, read whole.
            inline for (.{ .{ "gzip", decode.Coding.gzip, 1 }, .{ "zstd", decode.Coding.zstd, 4 } }) |case| {
                const n = silo_bench_compress(case[2], body.ptr, body.len, coded.ptr, coded.len, 0);
                report("decode only, Zig's own: " ++ case[0], size.name, body.len, best(StdDecode{ .coded = coded[0..n], .coding = case[1], .out = out }, runStdDecode));
            }
        }

        const request = makeRequest(size.bytes, 3);
        report("read a reply's events into facts", size.name, events.len, best(Parse{ .body = events, .side = .reply, .framing = .events }, runParse));
        report("read a request's JSON into facts", size.name, request.len, best(Parse{ .body = request, .side = .request, .framing = .json }, runParse));
        report("JSON tokenizer alone", size.name, request.len, best(request, runTokenize));
        report("Zig's own JSON scanner, for comparison", size.name, request.len, best(request, runStdJson));
        {
            // A request's body searched for placeholders, as every body is.
            var det_set = makeSet(8, .whole, 108);
            var det = redact.Detector.init(gpa, &det_set) catch unreachable;
            const Detect = struct { d: *redact.Detector, body: []const u8 };
            const ns = best(Detect{ .d = &det, .body = request }, struct {
                fn run(x: Detect) void {
                    x.d.reset();
                    var at: usize = 0;
                    while (at < x.body.len) : (at += piece_len) x.d.feed(x.body[at..][0..@min(piece_len, x.body.len - at)]);
                }
            }.run);
            report("search a request's body for 8 placeholders", size.name, request.len, ns);
            det.deinit(gpa);
            det_set.deinit(gpa);
        }
    }

    // The small things: once per request, per connection, per new host.
    say("", .{});
    {
        const head = "POST /v1/messages?beta=true HTTP/1.1\r\nHost: api.anthropic.com\r\nAccept: application/json\r\nX-Stainless-Retry-Count: 0\r\nX-Stainless-Timeout: 600\r\nX-Stainless-Lang: js\r\nX-Stainless-Package-Version: 0.71.0\r\nX-Stainless-OS: Linux\r\nX-Stainless-Arch: arm64\r\nX-Stainless-Runtime: node\r\nX-Stainless-Runtime-Version: v24.3.0\r\nanthropic-dangerous-direct-browser-access: true\r\nanthropic-version: 2023-06-01\r\nx-api-key: sk-ant-" ++ "api03-PLACEHOLDERc1xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\r\nx-app: cli\r\nUser-Agent: claude-cli/2.1.331 (external, cli)\r\ncontent-type: application/json\r\nanthropic-beta: claude-code-20250219,interleaved-thinking-2025-05-14\r\naccept-language: *\r\nsec-fetch-mode: cors\r\naccept-encoding: gzip, deflate, br, zstd\r\ncontent-length: 184220\r\n\r\n";
        const secrets = [_]swap.Secret{.{ .name = "anthropic", .computer = "c1", .placeholder = "sk-ant-" ++ "api03-PLACEHOLDERc1xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", .value = "sk-ant-" ++ "api03-R3alV4lue0123456789abcdefR3alV4lue0123456789abcdefR3alV4lue0123456789abcdefR3alV4lue0123456789ab", .hosts = &.{"api.anthropic.com"}, .places = &.{.{ .header = "x-api-key" }} }};
        var out: [8192]u8 = undefined;
        var scratch: [8192]u8 = undefined;
        const Ctx = struct { out: []u8, scratch: []u8 };
        const n = 200_000;
        const ns = best(Ctx{ .out = &out, .scratch = &scratch }, struct {
            fn run(x: Ctx) void {
                for (0..n) |_| {
                    var request: http1.Request = undefined;
                    request.parse(head, "api.anthropic.com", 443) catch unreachable;
                    const result = swap.swap(head, &request, .{ .computer = "c1", .host = "api.anthropic.com" }, &secrets, x.out, x.scratch) catch unreachable;
                    std.mem.doNotOptimizeAway(result.head.len);
                }
            }
        }.run);
        say("a request's head of {d} bytes and 21 headers, read strictly and swapped: {d:.2} us", .{ head.len, @as(f64, @floatFromInt(ns)) / 1e3 / n });
    }
    {
        var record: std.ArrayList(u8) = .empty;
        clienthello.build(gpa, &record, .{ .padding = 1200 }) catch unreachable;
        const n = 1_000_000;
        const ns = best(record.items, struct {
            fn run(bytes: []const u8) void {
                for (0..n) |_| {
                    const hello = clienthello.parse(bytes) catch unreachable;
                    std.mem.doNotOptimizeAway(hello.server_name.?.len);
                }
            }
        }.run);
        say("a ClientHello of {d} bytes read: {d:.3} us", .{ record.items.len, @as(f64, @floatFromInt(ns)) / 1e3 / n });
    }
    {
        var authority = mint.Authority.create(gpa, @splat(7), "bench", 1_796_000_000, 3650) catch unreachable;
        const key = mint.KeyPair.generateDeterministic(@splat(9)) catch unreachable;
        const n = 200;
        const Ctx = struct { authority: *const mint.Authority, key: mint.KeyPair };
        const ns = best(Ctx{ .authority = &authority, .key = key }, struct {
            fn run(x: Ctx) void {
                for (0..n) |i| {
                    var serial: [16]u8 = @splat(1);
                    serial[15] = @truncate(i);
                    const der = mint.leafCertificate(gpa, x.authority, x.key.public_key, "api.anthropic.com", serial, 1_796_000_000, 30) catch unreachable;
                    gpa.free(der);
                }
            }
        }.run);
        say("a host's certificate made and signed (ECDSA P-256, Zig's standard library): {d:.1} us", .{@as(f64, @floatFromInt(ns)) / 1e3 / n});
        const key_ns = best({}, struct {
            fn run(_: void) void {
                for (0..n) |i| {
                    var seed: [32]u8 = @splat(3);
                    seed[0] = @truncate(i);
                    const k = mint.KeyPair.generateDeterministic(seed) catch unreachable;
                    std.mem.doNotOptimizeAway(k.public_key);
                }
            }
        }.run);
        say("a new P-256 key: {d:.1} us", .{@as(f64, @floatFromInt(key_ns)) / 1e3 / n});
    }
    inline for (.{ .{ 1, match.Mode.runs }, .{ 50, match.Mode.runs }, .{ 128, match.Mode.runs }, .{ 128, match.Mode.whole } }) |case| {
        const start = now();
        var set = makeSet(case[0], case[1], 108);
        const ns = now() - start;
        say("the tables of {d} secrets of 108 bytes, {t}: built in {d:.2} ms, {d} windows, {d} KiB", .{ case[0], case[1], @as(f64, @floatFromInt(ns)) / 1e6, set.table.grams.len, (set.table.grams.len * @sizeOf(scan.Gram) + set.table.slots.len * 4 + set.table.filter.len * 8) / 1024 });
        set.deinit(gpa);
    }
    set1_runs.deinit(gpa);
    set5_runs.deinit(gpa);
    set50_runs.deinit(gpa);
    set1_whole.deinit(gpa);
    set50_whole.deinit(gpa);
    return 0;
}
