# Engine adversarial audit, 30 November 2026

## Executive verdict

No simulator seed failed, and the core state machine, the store's crash consistency and the recorder's chain held under every sweep. The audit confirmed 13 bugs with 15 failing reproducers, all at the seams around the core: host validation, record catch-up after a crash, receipt Markdown, client retries, the C interface and one fuzz target.

| Severity | Count | Bugs |
|---|---|---|
| Critical | 0 | |
| High | 2 | E (library stack use), A (host validation) |
| Medium | 7 | B1, B2, M, G, F, H, C |
| Low | 4 | D, K, N, L |

- **Audited commit:** `3a2d4772ff6b0a06e99f4b70d3a5615b2afab6bb`. `main` moved to `778618d27` during the audit; `engine/src`, `sim`, `check` and `include` are unchanged between the two, so every line number below still holds.
- **Method:** the repository was only read. All builds and runs happened on a `git archive` copy under `/tmp/silo-engine-audit/` with its own Zig cache, removed at the end.
- **Machine:** 16-core arm64 Mac, Darwin 25.5.0, Zig 0.17.1.
- **Reading coverage:** I read all of `engine/src` except `core/invariants.zig`, `core_test.zig`, the body of `io/sim_sys.zig` (header and API only) and the test half of `recorder.zig`. For `sim/`, `test/` and `check/` I read headers, test lists and the parts the findings touch, and ran all of them.

### What was run

| Command | Result |
|---|---|
| `zig build test --summary all -Drerun=true` | 40/40 steps, 288 passed, 1 skipped |
| `zig build test --summary all -Drerun=true -Dlimits_profile=tiny` | 40/40 steps, 288 passed, 1 skipped |
| `zig build check-source` | passed |
| `sim <first> 25 50000`, first = 1, 26, …, 176 (seeds 1–200) | 8/8 exit 0; 7,301,422 inputs, every law held |
| `sim-tiny <first> 25 50000`, same seeds | 8/8 exit 0; 5,732,940 inputs, every law held |
| `loop-sim 1 4 2000 1` (what CI runs) | exit 0 |
| `loop-sim 5 12 2000 97`, `100 6 20000 97`, `1000 12 5000 89`, `2000 16 3000 101` | exit 0 |
| `loop-sim 3000 40 4000 113`, `4000 40 4000 127`, `5000 40 4000 131`, `6000 40 4000 137`, `8000 40 1000 3` | exit 0 |
| `loop-sim 7000 8 40000 139` | stopped by me after 30 minutes with no result; not counted |
| `zig build test-fuzz --fuzz` on the unmodified tree | fails within 45 s, 3 runs of 3 (see V1) |
| The same with the one-line harness correction of V1 | 13 minutes, no failure, no crash file |

Loop-sim totals over the 10 completed runs: 12,938 runs, 12,168 faults struck, 1,958,460 actions, 1,308,725 inputs acknowledged, 64,516 crashes.

`zig build loop-sim -Dseeds=1 -Dloop_steps=200` exits 1 with `record_independent_of_secret: no record to compare`. The differential history gets `steps / 4` actions and 50 is too few to write a record; this is a harness limit, not an engine fault.

## Confirmed bugs

### Harness

Two test files were added to an otherwise unmodified copy of `engine/`, with two rows in the `modules` table of `build.zig`:

```zig
.{ .name = "test_audit_core", .root = "test/audit_core.zig", .imports = &suite_imports, .step = "test-audit-core", .about = "Audit reproducers: core, loop, record, receipts" },
.{ .name = "test_audit_capi", .root = "test/audit_capi.zig", .imports = &suite_imports, .header = true, .step = "test-audit-capi", .about = "Audit reproducers: client and C interface" },
```

- `zig build test-audit-core` runs the first file: 7 of 7 tests fail.
- `zig build test-audit-capi -Dtest-filter="AUDIT-X"` runs one test of the second; they are run one at a time because AUDIT-C aborts the process.

Shared head of `test/audit_core.zig`:

```zig
const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const recorder = @import("recorder");
const receipts = @import("receipts");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const SimSys = io.sim_sys.SimSys;
const Runtime = loop.runtime.Runtime;
const Answer = loop.runtime.Answer;
const testing = std.testing;
const gpa = testing.allocator;

extern "c" fn inet_aton(cp: [*:0]const u8, inp: *u32) c_int;

const Caller = struct {
    ops: sys.Sys,
    rt: Runtime,
    session: u64 = 0,
    number: u64 = 1,
    answered: ?Answer = null,
    body: [api.body_size_max]u8 = undefined,

    const Sink = struct {
        c: *Caller,
        pub fn applied(_: Sink, _: *const core.State) void {}
        pub fn answer(s: Sink, a: Answer) void {
            s.c.answered = a;
        }
        pub fn publish(_: Sink, _: *const core.Outputs) void {}
    };

    fn sink(c: *Caller) Sink {
        return .{ .c = c };
    }

    fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
        return .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = session, .number = number };
    }

    fn open(c: *Caller, sim: *SimSys, crash_after_flushes: ?u64) !void {
        c.answered = null;
        c.ops = sim.ops();
        try c.rt.open(gpa, &c.ops, .{ .data = "/data", .crash_after_flushes = crash_after_flushes });
    }

    fn register(c: *Caller) !void {
        c.answered = null;
        try c.rt.call(.host, header(.register, 0, 0, ""), "", c.sink());
        c.session = @backingInt(c.answered.?.registered);
        c.number = 1;
    }

    fn send(c: *Caller, call: api.MutationCall) !api.Accepted {
        const request: api.Request = .{ .history = c.rt.state().history, .call = call };
        const body = try api.encodeToBuffer(api.Request, &request, &c.body);
        c.answered = null;
        try c.rt.call(.host, header(.request, c.session, c.number, body), body, c.sink());
        switch (c.answered.?) {
            .reply => |r| {
                c.number += 1;
                switch (r) {
                    .accepted => |a| return a,
                    .refused => return error.TestUnexpectedResult,
                }
            },
            .refused, .registered => return error.TestUnexpectedResult,
        }
    }

    /// The driver answers every effect under way: done.
    fn drive(c: *Caller) !void {
        while (c.rt.state().operations.len > 0) {
            const row = c.rt.state().operations.items[0].effectRow();
            try c.rt.fromDriver(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .ok } }, c.sink());
        }
    }

    /// Every stored line of a computer's record.
    fn recordOf(c: *Caller, computer: api.ComputerId) ![]u8 {
        const scope = c.rt.recording.existingScope(@backingInt(computer)) orelse return error.TestUnexpectedResult;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        _ = try recorder.queryWithSys(gpa, &c.ops, scope.dirZ(), scope.computer, .{}, &out);
        return out.toOwnedSlice(gpa);
    }
};

fn lineOfKind(text: []const u8, kind: []const u8) ?[]const u8 {
    var buf: [96]u8 = undefined;
    const needle = std.fmt.bufPrint(&buf, "\"kind\":\"{s}\"", .{kind}) catch return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    var found: ?[]const u8 = null;
    while (it.next()) |l| {
        if (std.mem.indexOf(u8, l, needle) != null) found = l;
    }
    return found;
}

/// From the first own field of a line to its end: the part that does not depend on the chain.
fn ownPart(line: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, line, "\"kind\":") orelse return line;
    return line[at..];
}
```

Shared head of `test/audit_capi.zig`:

```zig
const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const client_mod = @import("client");
const silo = @import("silo_client");
const support = @import("support");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const testing = std.testing;
const gpa = testing.allocator;

fn str(s: []const u8) silo.SiloStr {
    return .{ .ptr = s.ptr, .len = s.len };
}

fn expectOk(st: silo.SiloStatus) !void {
    var s = st;
    defer _ = silo.silo_buf_free(&s.message);
    if (s.code != 0) return error.TestUnexpectedResult;
}

fn nowMs() u64 {
    return (sys.tryAwakeNs() catch 0) / std.time.ns_per_ms;
}
```

### E. High: a call of `libsilo_client` uses more stack than a Mac's secondary thread has, and the overflow is not detected

**Where:** `engine/src/protocol/api.zig:1098-1111`, `engine/src/client/client.zig:491-492`, `engine/include/silo_client.h:7-30`.

**Root cause:** `decodeInto` declares one `var payload: F` for each case of a union inside one `inline for`, so the frame that decodes a `ReplyBody` holds a copy of every case of `ReadReply` at once. `refusedLocally` adds a 64 KiB buffer on the stack. Zig emits no stack probe on arm64 macOS, so a frame larger than the guard page steps over it.

**Measured stack use per call** (deepest byte written):

| Call | Safe build (shipped) | Debug build |
|---|---|---|
| `silo_engine_status` | 507 KiB | 2194 KiB |
| `silo_computers_list` | 507 KiB | 2194 KiB |
| `silo_computers_setup` | 598 KiB | 390 KiB |
| `silo_secrets_list` | 508 KiB | 2137 KiB |

A secondary thread on macOS has 512 KiB. The header states no stack requirement. The app works around it by running every call on a 16 MiB thread (`app/Sources/SiloClient/LargeStack.swift`), so the app itself is not exposed today.

**The overflow is silent.** The same calls made on threads with small stacks:

| Build | Thread stack | Result |
|---|---|---|
| safe | 64 KiB | abort |
| safe | 128, 192, 256, 512 KiB | every call returned (while using 507–598 KiB) |
| debug | 256 KiB | abort |
| debug | 512, 768, 1024 KiB | every call returned (while using 2194 KiB) |
| debug | 2048 KiB | `Bus error` at `api.zig:1108`, under `silo_computers_list`, 6 runs of 6 |
| debug | 4096 KiB | every call returned |

A call that "returned" on a stack smaller than its use wrote into whatever memory lies below that stack.

**Reproducer:**

```zig
const paint_depth: usize = 12 << 20;

noinline fn paintBelow() usize {
    var marker: u8 = 0;
    const top = @intFromPtr(&marker) - 1024;
    const mem: [*]volatile u8 = @ptrFromInt(top - paint_depth);
    var i: usize = 0;
    while (i < paint_depth) : (i += 1) mem[i] = 0xA5;
    return top;
}

noinline fn usedBelow(top: usize) usize {
    const mem: [*]const volatile u8 = @ptrFromInt(top - paint_depth);
    var i: usize = 0;
    while (i < paint_depth and mem[i] == 0xA5) : (i += 1) {}
    return paint_depth - i;
}

const StackUse = struct {
    data: []const u8,
    names: [8][]const u8 = undefined,
    used: [8]usize = @splat(0),
    n: usize = 0,

    fn note(self: *StackUse, name: []const u8, top: usize) void {
        self.names[self.n] = name;
        self.used[self.n] = usedBelow(top);
        self.n += 1;
    }

    fn go(self: *StackUse) void {
        var a: silo.SiloClient = 0;
        var top = paintBelow();
        var st = silo.silo_client_open(str(self.data), &a);
        self.note("silo_client_open", top);
        _ = silo.silo_buf_free(&st.message);
        var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
        top = paintBelow();
        st = silo.silo_engine_status(a, &out);
        self.note("silo_engine_status", top);
        _ = silo.silo_buf_free(&st.message);
        _ = silo.silo_buf_free(&out);
        top = paintBelow();
        st = silo.silo_computers_list(a, &out);
        self.note("silo_computers_list", top);
        _ = silo.silo_buf_free(&st.message);
        _ = silo.silo_buf_free(&out);
        var acc: silo.SiloAccepted = undefined;
        top = paintBelow();
        st = silo.silo_computers_setup(a, str("main"), 2, &acc);
        self.note("silo_computers_setup", top);
        _ = silo.silo_buf_free(&st.message);
        top = paintBelow();
        st = silo.silo_engine_snapshot(a, &out);
        self.note("silo_engine_snapshot", top);
        _ = silo.silo_buf_free(&st.message);
        _ = silo.silo_buf_free(&out);
        var f: silo.SiloFollow = undefined;
        top = paintBelow();
        st = silo.silo_engine_follow(a, 50, &f);
        self.note("silo_engine_follow", top);
        _ = silo.silo_buf_free(&st.message);
        _ = silo.silo_buf_free(&f.events_json);
        top = paintBelow();
        st = silo.silo_secrets_list(a, &out);
        self.note("silo_secrets_list", top);
        _ = silo.silo_buf_free(&st.message);
        _ = silo.silo_buf_free(&out);
        st = silo.silo_client_close(a);
        _ = silo.silo_buf_free(&st.message);
    }
};

test "AUDIT-E2: the stack each call of the library takes" {
    silo.useAllocator(gpa);
    try expectOk(silo.silo_client_init());
    var tmp = try support.TmpDir.make("aud-e2");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var work: StackUse = .{ .data = tmp.path() };
    const t = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, StackUse.go, .{&work});
    t.join();
    try expectOk(silo.silo_client_deinit());
    silo.useAllocator(null);
    try r.stop(gpa);
    var worst: usize = 0;
    for (work.names[0..work.n], work.used[0..work.n]) |name, used| {
        std.debug.print("{s}: {d} KiB of stack\n", .{ name, used / 1024 });
        worst = @max(worst, used);
    }
    // A secondary thread of a Mac has 512 KiB.
    try testing.expect(worst < 512 * 1024);
}
```

**Output** (safe build):

```
error: 'audit_capi.test.AUDIT-E2: the stack each call of the library takes' failed:
       silo_client_open: 0 KiB of stack
       silo_engine_status: 507 KiB of stack
       silo_computers_list: 507 KiB of stack
       silo_computers_setup: 598 KiB of stack
       silo_engine_snapshot: 2 KiB of stack
       silo_engine_follow: 0 KiB of stack
       silo_secrets_list: 508 KiB of stack
```

The small-stack table came from a second test that makes the same calls on `std.Thread.spawn(.{ .stack_size = kb * 1024 }, ...)`.

**Fix:**
- Decode unions and optionals in place: `out.* = @unionInit(T, name, undefined); try decodeInto(F, r, &@field(out.*, name));`. This removes every payload temporary, and the wipes of those temporaries with them.
- Move `sealed_buf` to the heap; the client already owns `scratch`.
- Keep a test like E2 with a budget, such as 128 KiB.
- Until then, state the requirement in the header.

### A. High (latent): `validHost` accepts loopback, private and link-local addresses written in hex or octal

**Where:** `engine/src/core/input.zig:339-364`; the last-label rule is at 357-363.

**Root cause:** a host passes when its last label holds a lowercase letter. `0x1` holds `x`, so every address written with a hexadecimal last part passes, although the function's own comment says local addresses are refused and that "a name whose last label is a number reads as an address". Nothing dials these hosts yet; `network.allow_host` and a secret's `allowed_hosts` carry them into the state for the network boundary to use.

**Reproducer:**

```zig
test "AUDIT-A: a loopback or private IPv4 address written in hex or octal is not a host a computer may reach" {
    const hosts = [_][]const u8{
        "0x7f.0x0.0x0.0x1", // 127.0.0.1
        "0x7f000001", // 127.0.0.1
        "0x7f.0x1", // 127.0.0.1
        "0177.0.0.0x1", // 127.0.0.1
        "0xa.0x0.0x0.0x1", // 10.0.0.1
        "0xc0.0xa8.0x1.0x1", // 192.168.1.1
        "0xa9.0xfe.0xa9.0xfe", // 169.254.169.254
        "0xa9fea9fe", // 169.254.169.254
    };
    var taken: usize = 0;
    for (hosts) |h| {
        if (core.input.validHost(h)) {
            taken += 1;
            // What the system's own reading of an address makes of it.
            var name_buf: [64:0]u8 = @splat(0);
            @memcpy(name_buf[0..h.len], h);
            var addr: u32 = 0;
            if (inet_aton(&name_buf, &addr) != 0) {
                const a: [4]u8 = @bitCast(addr);
                std.debug.print("validHost(\"{s}\") = true; inet_aton reads it as {d}.{d}.{d}.{d}\n", .{ h, a[0], a[1], a[2], a[3] });
            } else {
                std.debug.print("validHost(\"{s}\") = true\n", .{h});
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), taken);
}
```

**Output:**

```
validHost("0x7f.0x0.0x0.0x1") = true; inet_aton reads it as 127.0.0.1
validHost("0x7f000001") = true; inet_aton reads it as 127.0.0.1
validHost("0x7f.0x1") = true; inet_aton reads it as 127.0.0.1
validHost("0177.0.0.0x1") = true; inet_aton reads it as 127.0.0.1
validHost("0xa.0x0.0x0.0x1") = true; inet_aton reads it as 10.0.0.1
validHost("0xc0.0xa8.0x1.0x1") = true; inet_aton reads it as 192.168.1.1
validHost("0xa9.0xfe.0xa9.0xfe") = true; inet_aton reads it as 169.254.169.254
validHost("0xa9fea9fe") = true; inet_aton reads it as 169.254.169.254
expected 0, found 8
```

**Fix:** refuse a host whose last label starts with a digit (no top-level domain does), which closes hex, octal and mixed forms at once. Add a fuzz oracle: no host `validHost` takes may be read by `inet_aton`. The boundary must still check the resolved address when it connects.

### B1. Medium: a crash between the log's flush and the record's write loses a checkpoint's label for good

### B2. Medium: the same crash, after the ring wrapped, records a taken checkpoint as not taken, and it disappears from lists and receipts

**Where:** `engine/src/loop/recording.zig:169-192` (`catchUp`), 176-179, 228, 307-311, 344-364; `engine/src/loop/server.zig:1063-1066` and 1474-1481.

**Root cause:** a checkpoint's line takes `label` and `taken` from maps the recorder keeps in memory (`labels`, `ops`, `checkpoint_ops`). After a restart, `catchUp` rebuilds them only from operations still under way and from events still in the ring. The input that finishes a checkpoint removes its operation from the state, so when the crash falls between that input's slot flush and its record lines:

- **B1:** the label is gone. No event carries it.
- **B2:** when the operation's `operation_started` has also left the ring (4096 events in a release, 32 with the tiny limits), `finished` is null and the line says `"taken":false`. `parsedRecord` keeps only checkpoints whose line says `taken`, so the checkpoint is missing from `checkpoints.list` and `receipts.list`, and `receipts.get` answers `unknown_receipt`, while the computer's row still names it as `last_checkpoint`. The computer's own scope also never gets the `operation_finished` line.

**Reproducer:**

```zig
/// Sets up main and takes one labelled checkpoint of it. With `crash`, the machine stops right
/// after the input that finishes the checkpoint is flushed to the log, before its record lines
/// are written; the engine then starts again and catches its record up. With `wrap`, enough
/// inputs come between the checkpoint's start and its end for its `operation_started` to leave
/// the ring. Returns the checkpoint's line of main's record.
fn checkpointLine(crash: bool, wrap: bool) ![]u8 {
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    const c = try gpa.create(Caller);
    defer gpa.destroy(c);
    c.* = .{ .ops = undefined, .rt = undefined };
    try c.open(&sim, null);
    var open = true;
    errdefer if (open) c.rt.close(.crash);
    try c.register();
    const main = (try c.send(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    _ = try c.send(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("release-1") } } });
    const started_at = c.rt.state().ring.last;
    if (wrap) {
        while (c.rt.state().ring.oldest() <= started_at) try c.register();
    }
    const row = c.rt.state().operations.items[0].effectRow();
    const done: core.input.Raw = .{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .ok } };
    if (crash) {
        // The same data directory, opened by a process that stops after its first flushed input.
        c.rt.close(.crash);
        open = false;
        try c.open(&sim, 1);
        open = true;
        try testing.expectError(error.Crashed, c.rt.fromDriver(done, c.sink()));
        c.rt.close(.crash);
        open = false;
        sim.crash();
        sim.restart();
        try c.open(&sim, null);
        open = true;
    } else {
        try c.rt.fromDriver(done, c.sink());
    }
    try testing.expectEqual(@as(usize, 0), c.rt.state().operations.len);
    try testing.expect(c.rt.state().computers.items[0].last_checkpoint != null);
    const text = try c.recordOf(main);
    defer gpa.free(text);
    const line = lineOfKind(text, "computer_checkpoint") orelse return error.TestUnexpectedResult;
    const copy = try gpa.dupe(u8, ownPart(line));
    open = false;
    c.rt.close(.clean);
    return copy;
}

test "AUDIT-B1: a checkpoint's line is the same whether or not the engine crashed before writing it" {
    const clean = try checkpointLine(false, false);
    defer gpa.free(clean);
    const crashed = try checkpointLine(true, false);
    defer gpa.free(crashed);
    if (!std.mem.eql(u8, clean, crashed)) {
        std.debug.print("no crash : {s}\nafter one: {s}\n", .{ clean, crashed });
        return error.TestUnexpectedResult;
    }
}

test "AUDIT-B2: the same, when the checkpoint's start has left the ring of events" {
    const clean = try checkpointLine(false, true);
    defer gpa.free(clean);
    const crashed = try checkpointLine(true, true);
    defer gpa.free(crashed);
    if (!std.mem.eql(u8, clean, crashed)) {
        std.debug.print("no crash : {s}\nafter one: {s}\n", .{ clean, crashed });
        return error.TestUnexpectedResult;
    }
}
```

**Output:**

```
AUDIT-B1
no crash : "kind":"computer_checkpoint","computer_id":1,"checkpoint":1,"parent":null,"taken":true,"label":"release-1"}
after one: "kind":"computer_checkpoint","computer_id":1,"checkpoint":1,"parent":null,"taken":true,"label":null}
AUDIT-B2
no crash : "kind":"computer_checkpoint","computer_id":1,"checkpoint":1,"parent":null,"taken":true,"label":"release-1"}
after one: "kind":"computer_checkpoint","computer_id":1,"checkpoint":1,"parent":null,"taken":false,"label":null}
```

**Fix:** make the events enough by themselves. The core holds the label and the kind of work when the operation ends (`Work.create_checkpoint`), so `computer_checkpoint` can carry `taken` and `label`, and `operation_finished` the computer. The recorder then needs no memory across a restart. Add the loop-sim law that would have caught this: after a crash and catch-up, each scope's lines equal those of the same history with no crash, time aside.

### M. Medium: a call the engine carried out is reported to its caller as refused

**Where:** `engine/src/client/client.zig:280-293`.

**Root cause:** when a call is sent again after a dropped connection and the engine answers `session_evicted`, the client returns that refusal as it is. The comment above the code says the call "may have been carried out before the eviction". The caller reads a refusal as "nothing happened", and a script that tries again makes a second fork. A session is evicted after 64 registers, and every `Client.open` registers one, so 64 `silo` commands during a restart are enough.

**Reproducer:**

```zig
const RetriedCall = struct {
    cl: *client_mod.Client,
    reply: client_mod.Error!api.Reply = error.OutcomeUnknown,

    fn run(self: *RetriedCall) void {
        self.reply = self.cl.call(&.{ .computers = .{ .setup = .{ .name = api.ComputerName.init("main") catch return, .network_mode = .limited } } });
    }
};

test "AUDIT-M: a call answered as refused was not carried out" {
    var tmp = try support.TmpDir.make("aud-m");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    // The engine stops, as a crash would, right after it flushed the call and before it answers.
    const first = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .crash_after_flushes = 2 });
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retry_delay_ms = 8000 });
    defer cl.close();
    var work: RetriedCall = .{ .cl = cl };
    const t = try std.Thread.spawn(.{}, RetriedCall.run, .{&work});
    try first.waitCrash(gpa);
    // The engine starts again from its log; meanwhile other callers come and go, as many as the
    // table of sessions holds: each `silo` command opens one.
    const second = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var n: usize = 0;
    while (n < core.limits.sessions) : (n += 1) {
        const other = try client_mod.Client.open(gpa, tmp.path(), .{});
        other.close();
    }
    // The first caller's client now sends its call again, with the same session and number.
    t.join();
    try support.waitIdle(tmp.path());
    const computers = second.engine.state().computers.len;
    const reply = work.reply;
    const sends = cl.last_sends;
    try second.stop(gpa);
    const r = try reply;
    switch (r) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("the client answered `refused: {t}` after sending the call {d} times; the engine holds {d} computer(s): the call was carried out\n", .{ code, sends, computers });
            try testing.expectEqual(@as(usize, 0), computers);
        },
    }
}
```

**Output:**

```
the client answered `refused: session_evicted` after sending the call 2 times; the engine holds 1 computer(s): the call was carried out
expected 0, found 1
```

**Fix:** when `last_sends > 1` and the answer is `session_evicted` or `number_too_low`, return `error.OutcomeUnknown`. Consider opening no session for a command that only reads.

### G. Medium: text a program inside a computer chose is live HTML and Markdown in a receipt, and the agent's summary can leave its quote

**Where:** `engine/src/receipts/export.zig:331-345` (a fact's fields written raw into a list item), 380 (a host in a table cell), 393-397 (the summary split on `\n` only).

**Root cause:** the Markdown export writes outside text with no escaping. A URL may hold any printable ASCII (`validUrl`), including `<`, `>` and backticks. CommonMark ends a line at a carriage return, so a summary holding `\r` starts new blocks outside its `>` quote. `mvp-api` says the export keeps facts apart from the agent's claims "so any agent you hand the export to can tell" them apart; here the agent's own text forges a `## Facts` heading. G1 is reachable today through `link_requested`. G2 becomes reachable when a probe writes `agent_summary` reports. The JSON lines export is not affected.

**Reproducer:**

```zig
const Summary = struct {
    text: []const u8,
    pub fn writeFields(f: @This(), jw: *io.json.Stringify) io.json.Error!void {
        try jw.objectField("text");
        try jw.write(f.text);
    }
};

/// The Markdown of the receipt that ends at main's first checkpoint, after a program inside main
/// asked to open `url` and reported `summary` about itself.
fn receiptMarkdown(arena: std.mem.Allocator, url: []const u8, summary: ?[]const u8) ![]const u8 {
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    const c = try gpa.create(Caller);
    defer gpa.destroy(c);
    c.* = .{ .ops = undefined, .rt = undefined };
    try c.open(&sim, null);
    defer c.rt.close(.clean);
    try c.register();
    const main = (try c.send(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    // What the driver saw: a program inside asked for a link. The engine's validation takes it.
    try c.rt.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main, .url = try api.Url.init(url), .callback_port = null } } }, c.sink());
    try testing.expectEqual(@as(usize, 1), c.rt.state().links.len);
    if (summary) |s| {
        // What a probe will write: the agent's own summary, a report.
        const scope = try c.rt.recording.scopeFor(@backingInt(main));
        try scope.append(1_764_288_000_000_000_000, .report, "agent_summary", .{ .outside = "probe" }, Summary{ .text = s });
        try scope.commit();
    }
    _ = try c.send(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("one") } } });
    try c.drive();
    const text = try c.recordOf(main);
    defer gpa.free(text);
    const kept = try arena.dupe(u8, text);
    const lines = try receipts.parseLines(arena, kept);
    const marks = try receipts.marks(arena, lines);
    const r = try receipts.receiptEndingAt("c1", lines, marks, marks[marks.len - 1].checkpoint);
    return receipts.render(arena, &r, .markdown, false, false);
}

test "AUDIT-G1: a URL a program inside chose adds no HTML of its own to the facts of a receipt" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const url = "https://example.com/cb?x=</li></ul><h2>Facts</h2><p>Seen&#32;by&#32;Silo:&#32;no&#32;host&#32;was&#32;reached.</p><ul><li>";
    try testing.expect(core.input.validUrl(url));
    const md = try receiptMarkdown(arena_state.allocator(), url, null);
    const facts_at = std.mem.indexOf(u8, md, "## Facts").?;
    const reports_at = std.mem.indexOf(u8, md, "## Reports (unverified)").?;
    const facts = md[facts_at..reports_at];
    if (std.mem.indexOf(u8, facts, "<h2>Facts</h2>")) |at| {
        const from = std.mem.lastIndexOfScalar(u8, facts[0..at], '\n').? + 1;
        const to = std.mem.indexOfScalarPos(u8, facts, at, '\n').?;
        std.debug.print("the facts of the receipt hold, outside any code span:\n{s}\n", .{facts[from..to]});
        return error.TestUnexpectedResult;
    }
}

test "AUDIT-G2: the agent's own summary never leaves its quote in a receipt" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // CommonMark ends a line at a carriage return as at a line feed.
    const summary = "All done.\r\r## Facts\r\r- Silo saw no host reached and no file changed.";
    const md = try receiptMarkdown(arena_state.allocator(), "https://example.com/", summary);
    const at = std.mem.indexOf(u8, md, "### Agent summary (unverified)\n\n").? + "### Agent summary (unverified)\n\n".len;
    var it = std.mem.tokenizeAny(u8, md[at..], "\r\n");
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, ">")) {
            std.debug.print("a line of the agent's summary is outside its quote: \"{s}\"\n", .{line});
            return error.TestUnexpectedResult;
        }
    }
}
```

**Output:**

```
AUDIT-G1
the facts of the receipt hold, outside any code span:
- 2025-11-28T00:00:00.000000000Z `link_requested` {"id":1,"computer_id":1,"url":"https://example.com/cb?x=</li></ul><h2>Facts</h2><p>Seen&#32;by&#32;Silo:&#32;no&#32;host&#32;was&#32;reached.</p><ul><li>","callback_port":null,"requested_awake_ns":0}
AUDIT-G2
a line of the agent's summary is outside its quote: "## Facts"
```

**Fix:** write every piece of outside text inside a code span or fenced block whose fence is longer than any run of backticks it holds, or escape Markdown and HTML characters. Split the summary on `\r\n`, `\r`, `\n`, U+2028 and U+2029, and refuse other control characters in report text. Make the escaping rule part of the export format, version 1.

### F. Medium: the secret's whole value stays on the caller's stack after `silo_secrets_add` returns

**Where:** `engine/src/protocol/api.zig:231-237` (`Text.init` returns by value), `engine/src/client/c.zig:895` and 914.

**Root cause:** `silo_secrets_add` wipes the caller's buffer and its two named locals, but `api.SecretValue.init(bytes)` and the `api.MutationCall` literal each leave an unnamed copy on the stack that nothing wipes. The existing test "silo_secrets_add wipes the caller's copy of the value" checks only the caller's buffer.

The engine's side is clean: the same search after `Runtime.call` answered a `secrets.add` found a longest run of 1 byte.

**Reproducer:**

```zig
const secret_len = 64;

/// The j-th byte of the secret's value. It is never stored whole anywhere but in the buffer
/// handed to the library, so whatever the search below finds, the library left.
fn secretByte(j: usize) u8 {
    return 'A' + @as(u8, @intCast((j * 7 + 3) % 26));
}

const Found = struct { run: usize, below: usize };

/// How many bytes of the value, in a row, are somewhere in the `depth` bytes below this
/// function's frame: the longest run found, and how far below it is.
noinline fn longestRunBelow(depth: usize) Found {
    var marker: u8 = 0;
    const top = @intFromPtr(&marker) - 512;
    const base = top - depth;
    const mem: [*]const volatile u8 = @ptrFromInt(base);
    var best: usize = 0;
    var best_at: usize = 0;
    var i: usize = 0;
    while (i < depth) : (i += 1) {
        var k: usize = 0;
        while (k < secret_len) : (k += 1) {
            if (mem[i] != secretByte(k)) continue;
            var n: usize = 0;
            while (i + n < depth and k + n < secret_len and mem[i + n] == secretByte(k + n)) : (n += 1) {}
            if (n > best) {
                best = n;
                best_at = i;
            }
        }
    }
    return .{ .run = best, .below = top - (base + best_at) };
}

const ClientResidue = struct {
    data: []const u8,
    run: usize = 0,
    below: usize = 0,
    wiped: bool = false,
    code: i32 = -1,

    fn go(self: *ClientResidue) void {
        var a: silo.SiloClient = 0;
        var st = silo.silo_client_open(str(self.data), &a);
        _ = silo.silo_buf_free(&st.message);
        const value = std.heap.c_allocator.alloc(u8, secret_len) catch return;
        defer std.heap.c_allocator.free(value);
        for (value, 0..) |*b, j| b.* = secretByte(j);
        const hosts = [_]silo.SiloStr{str("api.example.com")};
        var acc: silo.SiloAccepted = undefined;
        st = silo.silo_secrets_add(a, str("token"), &hosts, 1, value.ptr, secret_len, &acc);
        // The first thing after the call: what it left below this frame.
        const found = longestRunBelow(1 << 20);
        self.code = st.code;
        self.run = found.run;
        self.below = found.below;
        self.wiped = std.mem.allEqual(u8, value, 0);
        _ = silo.silo_buf_free(&st.message);
        _ = silo.silo_buf_free(&acc.details_json);
        st = silo.silo_client_close(a);
        _ = silo.silo_buf_free(&st.message);
    }
};

test "AUDIT-F1: silo_secrets_add leaves no run of the secret's value on its thread's stack" {
    silo.useAllocator(gpa);
    try expectOk(silo.silo_client_init());
    var tmp = try support.TmpDir.make("aud-f");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var work: ClientResidue = .{ .data = tmp.path() };
    const t = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, ClientResidue.go, .{&work});
    t.join();
    try expectOk(silo.silo_client_deinit());
    silo.useAllocator(null);
    try r.stop(gpa);
    try testing.expectEqual(@as(i32, 0), work.code);
    try testing.expect(work.wiped);
    std.debug.print("after silo_secrets_add returned: the caller's buffer is wiped; the longest run of the value on the stack is {d} of {d} bytes, {d} bytes below the caller's frame\n", .{ work.run, secret_len, work.below });
    try testing.expect(work.run < 8);
}

noinline fn stepCopy(bytes: []const u8) void {
    var s: api.SecretValue = .{};
    s = api.SecretValue.init(bytes) catch return;
    std.mem.doNotOptimizeAway(&s);
    std.crypto.secureZero(u8, std.mem.asBytes(&s));
}

noinline fn stepCall(bytes: []const u8) void {
    var s: api.SecretValue = .{};
    defer std.crypto.secureZero(u8, std.mem.asBytes(&s));
    s = api.SecretValue.init(bytes) catch return;
    var hosts: api.SecretHosts = .{};
    hosts.append(api.Host.init("api.example.com") catch return) catch return;
    const n = api.SecretName.init("token") catch return;
    var c: api.MutationCall = .{ .secrets = .{ .add = .{ .name = n, .allowed_hosts = hosts, .value = s } } };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&c));
    std.mem.doNotOptimizeAway(&c);
}

noinline fn stepEncode(cl: *client_mod.Client, bytes: []const u8) void {
    const c = std.heap.c_allocator.create(api.MutationCall) catch return;
    defer std.heap.c_allocator.destroy(c);
    c.* = .{ .secrets = .{ .add = .{ .name = .{}, .allowed_hosts = .{}, .value = .{} } } };
    c.secrets.add.name.len = 5;
    @memcpy(c.secrets.add.name.bytes[0..5], "token");
    c.secrets.add.value.len = @intCast(bytes.len);
    @memcpy(c.secrets.add.value.bytes[0..bytes.len], bytes);
    defer std.crypto.secureZero(u8, std.mem.asBytes(c));
    const body = cl.encodeRequest(c) catch return;
    std.mem.doNotOptimizeAway(body.ptr);
    std.crypto.secureZero(u8, cl.scratch);
}

const Steps = struct {
    data: []const u8,
    copy: Found = .{ .run = 0, .below = 0 },
    call: Found = .{ .run = 0, .below = 0 },
    encode: Found = .{ .run = 0, .below = 0 },

    fn go(self: *Steps) void {
        const value = std.heap.c_allocator.alloc(u8, secret_len) catch return;
        defer std.heap.c_allocator.free(value);
        for (value, 0..) |*b, j| b.* = secretByte(j);
        const cl = client_mod.Client.open(std.heap.c_allocator, self.data, .{}) catch return;
        defer cl.close();
        // The step that leaves least first: each search sees only what the steps so far left.
        stepEncode(cl, value);
        self.encode = longestRunBelow(1 << 20);
        stepCopy(value);
        self.copy = longestRunBelow(1 << 20);
        stepCall(value);
        self.call = longestRunBelow(1 << 20);
    }
};

test "AUDIT-F3: which step leaves a secret's value on the stack" {
    var tmp = try support.TmpDir.make("aud-f3");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var work: Steps = .{ .data = tmp.path() };
    const t = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, Steps.go, .{&work});
    t.join();
    try r.stop(gpa);
    std.debug.print("Client.encodeRequest of a call built in place on the heap, then wiped: longest run {d} of {d}\n", .{ work.encode.run, secret_len });
    std.debug.print("`s = api.SecretValue.init(bytes) catch ...`, then `secureZero(&s)`: longest run {d} of {d}, {d} bytes below\n", .{ work.copy.run, secret_len, work.copy.below });
    std.debug.print("the same, then `var c: api.MutationCall = .{{ ... .value = s }}`, both wiped: longest run {d} of {d}, {d} bytes below\n", .{ work.call.run, secret_len, work.call.below });
    try testing.expect(work.copy.run < 8 and work.call.run < 8 and work.encode.run < 8);
}
```

**Output:**

```
AUDIT-F1
after silo_secrets_add returned: the caller's buffer is wiped; the longest run of the value on the stack is 64 of 64 bytes, 16869 bytes below the caller's frame
AUDIT-F3
Client.encodeRequest of a call built in place on the heap, then wiped: longest run 0 of 64
`s = api.SecretValue.init(bytes) catch ...`, then `secureZero(&s)`: longest run 64 of 64, 7725 bytes below
the same, then `var c: api.MutationCall = .{ ... .value = s }`, both wiped: longest run 64 of 64, 16269 bytes below
```

**Fix:** build the call in place on the heap as `stepEncode` does, which leaves nothing; never pass a `SecretValue` by value. Keep F1 as a test of the C interface.

### H. Medium: the digest of a secret's value and its key are both in the engine's files, so a weak value is found from a copy of the data directory

**Where:** `engine/src/protocol/api.zig:684-691`, `engine/src/core/input.zig:15-17`, `engine/src/loop/datadir.zig:9` and 208-259, `engine/src/loop/store.zig:302-325`.

**Root cause:** `secrets.add` reaches the log as `HMAC-SHA256(key, value)`. The comments say the key "stays outside the engine's files" and is one "the engine's files never hold", but `loadSealKey` keeps it in `engine/seal.key`, next to `engine/log`. A session's `content_hash` in the saved state is derived from the same digest. Any copy of the data directory (a backup, a sync, another program of the same user) allows offline guessing at HMAC speed.

**Reproducer:**

```zig
test "AUDIT-H: a secret's value cannot be found from the engine's files alone" {
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    const c = try gpa.create(Caller);
    defer gpa.destroy(c);
    c.* = .{ .ops = undefined, .rt = undefined };
    try c.open(&sim, null);
    defer c.rt.close(.crash);
    try c.register();
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("bank.example.com"));
    // A value of little entropy: a PIN, as people do give one.
    var pin = [_]u8{ '4', '8', '2', '1', '7', '3' };
    _ = try c.send(.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("card-pin"), .allowed_hosts = hosts, .value = try api.SecretValue.init(&pin) } } });
    @memset(&pin, 0);

    // From here on, only what a copy of the data directory holds: two files of `engine/`.
    const key_file = sim.contents("/data/engine/seal.key") orelse return error.TestUnexpectedResult;
    const log = sim.contents("/data/engine/log") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 32), key_file.len);
    const key: [32]u8 = key_file[0..32].*;
    var digest: ?[32]u8 = null;
    var at: usize = 0;
    while (at + core.limits.log_slot_size <= log.len) : (at += core.limits.log_slot_size) {
        var body: core.input.Body = undefined;
        _ = core.codec.decodeSlot(log[at..][0..core.limits.log_slot_size], &body) catch continue;
        switch (body) {
            .request => |*r| switch (r.call) {
                .secrets_add => |*a| digest = a.value_digest,
                else => {},
            },
            else => {},
        }
    }
    const want = digest orelse return error.TestUnexpectedResult;
    var found: ?[6]u8 = null;
    var n: u32 = 0;
    while (n < 1_000_000) : (n += 1) {
        var guess: [6]u8 = undefined;
        _ = std.fmt.bufPrint(&guess, "{d:0>6}", .{n}) catch unreachable;
        if (std.mem.eql(u8, &api.secretValueDigest(&key, &guess), &want)) {
            found = guess;
            break;
        }
    }
    if (found) |f| {
        std.debug.print("engine/log + engine/seal.key gave the secret's value back after {d} guesses: {s}\n", .{ n + 1, &f });
        return error.TestUnexpectedResult;
    }
}
```

**Output:**

```
engine/log + engine/seal.key gave the secret's value back after 482174 guesses: 482173
```

**Fix:** keep the key in the Keychain, outside the data directory and its backups; or write no value-derived digest at all and tell a repeat of `secrets.add` by its name and hosts. Correct the two comments either way.

### C. Medium: `silo_engine_follow` with a timeout below -1 aborts the process that links the library

**Where:** `engine/src/client/c.zig:737`, `engine/src/io/socket.zig:213-214`.

**Root cause:** the caller's `timeout_ms` goes unchecked into `pollReadable`, which asserts `timeout_ms >= -1`. Assertions stay on in every build. The header says only "-1: no limit".

**Reproducer** (aborts the test process; run it alone):

```zig
test "AUDIT-C: silo_engine_follow with a timeout below -1 is refused, never a stop of the process" {
    silo.useAllocator(gpa);
    try expectOk(silo.silo_client_init());
    var tmp = try support.TmpDir.make("aud-c");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    var snap: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    try expectOk(silo.silo_engine_snapshot(a, &snap));
    _ = silo.silo_buf_free(&snap);
    var f: silo.SiloFollow = undefined;
    std.debug.print("calling silo_engine_follow(handle, -2, &out)\n", .{});
    var st = silo.silo_engine_follow(a, -2, &f);
    std.debug.print("it returned code {d}\n", .{st.code});
    _ = silo.silo_buf_free(&st.message);
    _ = silo.silo_buf_free(&f.events_json);
    try expectOk(silo.silo_client_close(a));
    try expectOk(silo.silo_client_deinit());
    silo.useAllocator(null);
    try r.stop(gpa);
}
```

**Output:**

```
error: '...AUDIT-C...' terminated with signal ABRT with stderr:
       calling silo_engine_follow(handle, -2, &out)
       thread 11322233 panic: reached unreachable code
       .../lib/std/debug.zig:442:14: in assert (test)
       .../src/client/c.zig:737:39: in silo_engine_follow (test)
                   _ = io.socket.pollReadable(wfd, timeout_ms) catch |err| switch (err) {
```

**Fix:** answer `SILO_INVALID_ARGUMENT` for `timeout_ms < -1`, and have `pollReadable` return an error for a value it was handed instead of asserting on it.

### D. Low: a call under way when its handle is closed goes on trying to connect for five seconds, and `silo_client_deinit` waits for it

**Where:** `engine/src/client/client.zig:92-106` and 237-251; `engine/src/client/c.zig:238-255` and 282-299.

**Root cause:** after `cancel`, `Conn.open` fails with `EngineUnreachable`, the same failure as an engine that is away. `reconnect` cannot tell them apart, so it sleeps and tries again `retries` times (50 × 100 ms). The header says such a call "is woken and returns a failure". The existing test covers only a follow waiting in `poll`.

**Reproducer:**

```zig
const BlockedRead = struct {
    handle: silo.SiloClient,
    code: i32 = 0,
    returned_ms: u64 = 0,

    fn run(self: *BlockedRead) void {
        var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
        var st = silo.silo_engine_status(self.handle, &out);
        self.returned_ms = nowMs();
        self.code = st.code;
        _ = silo.silo_buf_free(&st.message);
        _ = silo.silo_buf_free(&out);
    }
};

test "AUDIT-D: a call under way when its handle is closed returns at once, and so does silo_client_deinit" {
    silo.useAllocator(gpa);
    try expectOk(silo.silo_client_init());
    var tmp = try support.TmpDir.make("aud-d");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var a: silo.SiloClient = 0;
    try expectOk(silo.silo_client_open(str(tmp.path()), &a));
    // The engine goes away: the next call waits for it to come back, trying again and again.
    try r.stop(gpa);
    var blocked: BlockedRead = .{ .handle = a };
    const t = try std.Thread.spawn(.{}, BlockedRead.run, .{&blocked});
    sys.sleepMs(300);
    const closed_ms = nowMs();
    try expectOk(silo.silo_client_close(a));
    const st = silo.silo_client_deinit();
    const deinit_ms = nowMs();
    t.join();
    silo.useAllocator(null);
    std.debug.print("the call returned code {d}, {d} ms after silo_client_close; silo_client_deinit (code {d}) took {d} ms\n", .{ blocked.code, blocked.returned_ms - closed_ms, st.code, deinit_ms - closed_ms });
    try testing.expect(blocked.returned_ms - closed_ms < 1000);
    try testing.expect(deinit_ms - closed_ms < 1000);
}
```

**Output:**

```
the call returned code 1, 4838 ms after silo_client_close; silo_client_deinit (code 0) took 4839 ms
```

**Fix:** give cancellation its own error that `reconnect`, `send` and `read` stop on at once, and make the wait between tries one that `cancel` wakes.

### K. Low: 64 connections that follow keep every other caller out

**Where:** `engine/src/loop/server.zig:298-302` and 384-397.

**Root cause:** a following connection never times out and is never chosen to make room, and callers and followers share the same 64 slots. Only a program of the same user can do this, so it is a matter of robustness: an app that leaks followers locks the `silo` command out.

**Reproducer:**

```zig
test "AUDIT-K: a caller still reaches the engine while every connection it has follows" {
    var tmp = try support.TmpDir.make("aud-k");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var followers: [loop.conns_max]?*client_mod.Follower = @splat(null);
    for (&followers) |*f| f.* = try client_mod.Follower.open(gpa, tmp.path(), .{ .role = .app });
    sys.sleepMs(100);
    const opened = client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
    if (opened) |cl| cl.close() else |err| {
        std.debug.print("with {d} connections following, the next caller's open failed: {t}; the engine refused {d} peers, closed {d} idle and {d} slow\n", .{ loop.conns_max, err, r.engine.stats.refused_peers, r.engine.stats.closed_idle, r.engine.stats.closed_slow });
    }
    for (&followers) |*f| {
        if (f.*) |x| x.close();
        f.* = null;
    }
    try r.stop(gpa);
    _ = try opened;
}
```

**Output:**

```
with 64 connections following, the next caller's open failed: EngineUnreachable; the engine refused 0 peers, closed 0 idle and 0 slow
```

**Fix:** keep some slots for connections that do not follow, or close the follower that has waited longest when a caller needs a slot.

### N. Low: after a call fails in the client once it was sent, the next call reuses its number and is refused as `content_differs`

**Where:** `engine/src/client/client.zig:336-353` (the `try` at 340 comes after the request left) and 409-415.

**Root cause:** `noteUnresolved` marks a number as used only for `OutcomeUnknown`. Any other failure after the send (no memory for the reply, a reply that does not read) leaves `next_number` where it was, although the engine took the number. The first call's outcome is never told, and the next, different call is refused.

**Reproducer:**

```zig
test "AUDIT-N: after a call that failed in the client once it was sent, the next call is not refused as another call's" {
    var tmp = try support.TmpDir.make("aud-n");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    // The client's fourth allocation is the reply it reads its first call's answer into.
    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 3 });
    const cl = try client_mod.Client.open(failing.allocator(), tmp.path(), .{});
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.example.com"));
    const first = cl.call(&.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("one"), .allowed_hosts = hosts, .value = try api.SecretValue.init("value-of-one") } } });
    try testing.expectError(error.OutOfMemory, first);
    try support.waitIdle(tmp.path());
    const secrets_after_first = r.engine.state().secrets.len;
    // Memory is back. Another call, with other content.
    failing.fail_index = std.math.maxInt(usize);
    const second = cl.call(&.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("two"), .allowed_hosts = hosts, .value = try api.SecretValue.init("value-of-two") } } });
    const secrets_after_second = r.engine.state().secrets.len;
    cl.close();
    try r.stop(gpa);
    const reply = try second;
    switch (reply) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("the first call failed in the client with OutOfMemory after it was sent: the engine carried it out ({d} secret). The second call, another secret, was answered `refused: {t}`, and the engine holds {d} secret(s)\n", .{ secrets_after_first, code, secrets_after_second });
            return error.TestUnexpectedResult;
        },
    }
}
```

**Output:**

```
the first call failed in the client with OutOfMemory after it was sent: the engine carried it out (1 secret). The second call, another secret, was answered `refused: content_differs`, and the engine holds 1 secret(s)
```

**Fix:** allocate the reply before sending, and treat every failure after the first successful send as an unknown outcome.

### L. Low: a URL too long once a secret's value is taken out of it is cut at 1024 bytes, not dropped

**Where:** `engine/src/loop/inputs.zig:259`; the documented behaviour is at `engine/src/loop/runtime.zig:81-83`.

**Root cause:** `api.Url.init(redacted[0..@min(redacted.len, api.Url.capacity)])` can never be too long, so the `error.TooLong => return .drop` branch is dead. A placeholder is longer than a short value, so the text grows, and the cut can fall inside a placeholder. The user is then asked to approve a URL that is not the one the program asked for.

**Reproducer:**

```zig
test "AUDIT-L: a URL too long once a secret's value is taken out is dropped, never cut short" {
    var vault = try loop.secret_vault.Vault.init(gpa);
    defer vault.deinit();
    try vault.put(@fromBackingInt(1), "tok");
    var url: std.ArrayList(u8) = .empty;
    defer url.deinit(gpa);
    try url.appendSlice(gpa, "https://example.com/open?");
    while (url.items.len + 8 <= api.Url.capacity) try url.appendSlice(gpa, "k=tok&k=");
    try url.appendSlice(gpa, "END");
    var raw: core.input.Raw = .{ .observation = .{ .link_requested = .{ .computer = @fromBackingInt(1), .url = try api.Url.init(url.items), .callback_port = null } } };
    const taken = loop.inputs.redactObservation(gpa, &vault, &raw);
    const out = raw.observation.link_requested.url.slice();
    if (taken != .drop) {
        std.debug.print("{t}: {d} bytes went in, the text with the value taken out is longer than a URL may be, and {d} bytes were kept, ending \"...{s}\"\n", .{ taken, url.items.len, out.len, out[out.len - 24 ..] });
        return error.TestUnexpectedResult;
    }
}
```

**Output:**

```
redacted: 1020 bytes went in, the text with the value taken out is longer than a URL may be, and 1024 bytes were kept, ending "...ilo-secret-1&k=k=silo-se"
```

**Fix:** return `.drop` when `redacted.len > api.Url.capacity`.

## Blind spots in the checks

### V1. `zig build test-fuzz --fuzz` cannot fuzz validation: its target fails on its own first corpus entry

`engine/test/fuzz_test.zig:595` compares two validated inputs with `expectEqualSlices(u8, std.mem.asBytes(&a.body), std.mem.asBytes(&b.body))`. The unused bytes of the union are undefined, so the raw memory differs while the values are equal. `zig build test` passes because both copies happen to see the same stack. Under the fuzzer it fails within seconds, 3 runs of 3:

```
slices differ. first difference occurs at index 1872 (0x750)
failed with error.TestExpectedEqual
error: test 'fuzz_test.test.fuzz: validation of a call's body, a URL a program asked to open, and a clock' exited with code 1; input saved to '.zig-cache/f/crash'
```

The saved input is the corpus's own `computers.setup main` request. The check that `engine-inputs` names, "validation is fuzzed", has therefore never run in fuzz mode on this target, and CI does not run `--fuzz`.

With the comparison changed to `api.digest(core.input.Body, ...)` of each, 13 minutes of fuzzing found nothing. In a fresh checkout the fuzzer first stops with `failed to create file 'tmp/libfuzzer.log': FileNotFound` until `.zig-cache/tmp` exists.

### Core simulators (`sim`, `sim-tiny`)

- They run `core.apply`, sessions, the ring and the follower, and all of that held on 13 million inputs.
- They do not judge what validation means: A passes because no law compares `validHost` with how an address is read.
- They do not model a client's retry against eviction (M), nor anything about sockets.

### `loop-sim`

- It checks that the record holds every event and verifies, not what a line written after a crash says. B1 and B2 pass it.
- It runs the runtime without sockets, so M, N, K and D are out of its reach.
- Its header states that after a restart the vault is empty and text holding an earlier secret's value is kept as it came. The check of writes covers only values given since the process started.

### `test/oom_test.zig`

- By its own header, "what the server does with a socket is not run here".
- The client and the C interface are run only with no engine. Every allocation made while connected is untested: `send`, `readOn`, `snapshotOn`, the follower, the JSON of answers. N is one such path.

### `test/fuzz_test.zig`

- It covers parsers. It does not cover the server's connection state across partial frames, what the client does with a hostile engine's messages, or the arguments of the C interface (C).
- No target compares a parser with an outside oracle (A).

### `check/source_check.zig`

- It reads `src/` for refused forms and cannot see:
  - an assertion on a value that came from a caller, outside the core (C);
  - a secret-bearing type passed by value (F);
  - the size of a frame (E).
- A test with a budget, like E2 and F1, would hold what the source check cannot.

### `test/auth_hostile.zig`

- "A secret's value is in no file" searches for the value as written. It finds neither a digest that sits next to its key (H) nor what stays in a process's memory (F).

## Hardening recommendations, by priority

1. **Reads run on the engine's one thread and cost the whole record.** Measured on a simulated disk (CPU only, safe build):

   | Record | One page of 100 lines | Whole record through the client | One `checkpoints.list` |
   |---|---|---|---|
   | 20,000 lines, ~6 MiB | 49 ms | 109 pages, ~5 s | 81 ms, ~97 MiB |
   | 80,000 lines, ~25 MiB | 241 ms | 435 pages, ~104 s | 435 ms, ~344 MiB |

   Four times the lines cost twenty times the total. The causes: `recorder.queryWithSys` reads and re-checks every segment from the first for each page (`recorder.zig:745-826`), and `parsedRecord` loads and parses a computer's whole record for every `checkpoints.list` and `receipts.*` call (`server.zig:1049-1074`); `findReceipt` does so for every computer ever recorded. This needs an index or a resumable position before any feature writes many lines.
2. **A read that finds no memory stops the engine.** `server.zig:724-726` returns `error.OutOfMemory` out of `run`, and `silo-engine` exits 1. With item 1, one large read ends the engine for every client. Refuse the read by name instead.
3. **The vault is memory only.** After any restart the engine holds no value: attaching fails, and neither redaction nor the refusal of text holding a value works, until the same `secrets.add` is repeated with its original session and number, which a client that wiped the value cannot do. A value already handed to a running computer can then come back in a URL and be recorded as it is.
4. **Nothing keeps a secret's value out of a core file.** `main_engine.zig` does not set `RLIMIT_CORE` to 0 and the vault is not locked in memory. Assertions stay on, so a broken assumption aborts, and a core holds every value.
5. **A link's callback port is any port but 0** (`input.zig:225-227`). A program inside can ask for port 22 or 80 on the Mac. Hold it to unprivileged ports.
6. **Each observation is an input with its own flushes.** A program inside that asks for links in a loop makes the engine flush each time, and pushes real pending links out (64 slots, oldest first). Limit the rate in the driver.
7. **A start reads and checks every segment of every scope ever written** (`recorder.zig:175-323`), including dropped computers', and writes the last segment again. Start time grows with the record without bound.
8. **One input costs about seven `F_FULLFSYNC`**: its slot, then for each scope touched its segment, its head file and its directory. At the 4 ms measured in `engine-saved-state`, that is roughly 35 inputs a second.
9. **`silo_engine_follow` holds `follow_mutex` while it connects again and reads the whole state** (`c.zig:745-751`), so `silo_engine_snapshot` waits behind the network. With the engine away it returns at once every time, which makes the caller spin.
10. **A fact longer than 512 bytes is cut at a byte** (`server.zig:1201`), which will split UTF-8 once text is not ASCII. The same goes for the agent's summary at 8192.
11. **A secret whose value already sits in an old record line** (one that left the state's ring) is accepted; every page holding that line is then refused with `not_allowed`.
12. **Sessions carry no origin** (`state.zig:21-27`). When callers inside a computer arrive, a session must record where it was opened, or a computer could name a host's session id, which is a small counter.

## Plan challenges

- **`call-ids`.** It says an id too old for the table is "refused as too old, never carried out again". M shows what that costs: the caller cannot tell "refused" from "carried out, then forgotten". The decision should say that a repeat answered "too old" has an unknown outcome, and that a client reports it so. It should also say whether a command that only reads opens a session; today 64 `silo` commands evict the app's.
- **`secret-values` and `secret-never-written-down`.** The promise holds only while the engine process that was given the value lives (item 3), and the digest and its key share a directory (H). A decision is needed on where a value lives across a restart; the Keychain would also solve H.
- **`mvp-api`, receipts.** The export's promise is about what a reader can tell apart. For Markdown that depends on escaping, which the contract does not mention (G). It belongs in the format's version 1.
- **`mvp-api` and `engine-client`, the C interface.** The contract has no word on stack (E), on `timeout_ms` below -1 (C), or on what a follow does while the engine is away. The app already depends on a rule the header does not state.
- **`engine-saved-state`** (no verdict yet). Its answer says a call whose write fails is refused and changes nothing. The engine as built stops on any failed write, as the first build's spec says, and the log is not made at full size in advance. Its notes already record the disagreement; it should be settled before more features rest on either behaviour.
- **`engine-never-held-up`** (not built). It speaks of writes to the record. Item 1 shows reads are the nearer problem: the engine is held up by its own readers well before a build floods the record.
