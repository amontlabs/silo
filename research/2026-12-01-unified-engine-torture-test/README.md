# The unified engine branch under torture: threads, hostile peers, fuzzers and simulators

Agent, 2 December 2026, on polarzero's Mac (arm64, 16 cores, Darwin 25.5.0, Zig 0.17.1). Target:
`chore/unify-engine-hardening` at `d06b90227`, the six engine hardening branches and four patches
of 1 December on one branch. Every run below built that commit unchanged, in a scratch checkout,
unless a row says "with the fixes".

## Verdict

The branch survived almost everything. 14 runs of 8 to 16 threads on the C interface, in Debug and
ReleaseSafe, found no deadlock, no leak, no torn output and no call that outlived its close. The
fuzzers found no host, URL or command line that breaks a rule of the code. The simulators held
every law over 20.3 million core inputs and 239,829 simulated crashes.

Two defects came out, each with a test that fails on `d06b90227` and a patch that makes it pass:

- **W5C-1: the engine closes a connection still owed answers while idle ones are open.** When
  all 64 connections are taken, the engine closes one to make room for a new caller. It picks the
  one active least recently, whatever it is owed. A peer that sent its reads and has not taken
  their answers yet is often that one, though 63 connections owed nothing are open. A client sends
  its read again. A script that shut its side for writing cannot, and its answers are lost.
- **W5C-2: the source check lets 21 more forms through.** Zig 0.17 renamed `std.mem.indexOf` to
  `std.mem.find`, so `std.mem.find(u8, @tagName(s), "run")` passes where `indexOf` is refused.
  `parseInt(...) catch @as(u32, 0)` passes where `catch 0` is refused. `std.Options.debug_io`
  hands the core an `Io` of the process, which reads the system's entropy, the disk and the clock.
  The patch refuses all 21 forms, each with a planted file.

One decision is challenged: when every connection is busy, the engine closes a busy one to let a
new caller in, and its answers are lost. Refusing the new caller would lose nothing. See "A
challenge" under W5C-1.

Four things seen are left as they are, under "Seen, not changed": a flood of local peers fills the
engine's queue of connections, and `silo_client_open` then fails at once; a value percent-encoded
five times survives redaction, which undoes four levels by design; `validHost` takes names under
`home.arpa` and `internal`; and the engine does not compile for Linux, on `main` as on this branch.

## W5C-1: a connection still owed answers is closed while idle ones are open

### Where

`engine/src/loop/server.zig:441-454` at `d06b90227`, `Engine.freeSlot`:

```zig
fn freeSlot(self: *Engine) ?*Conn {
    var idlest: ?*Conn = null;
    for (&self.conns) |*c| {
        if (!c.live()) return c;
        if (c.follow != null or c.frame_started_ns != null) continue;
        if (idlest == null or c.last_active_ns < idlest.?.last_active_ns) idlest = c;
    }
    ...
```

Its comment says idle connections never keep a caller out. The code closes any connection that
neither follows nor is in the middle of a frame, idle or not. A connection's `last_active_ns`
moves when the engine reads from it or its socket takes bytes. A peer that has not read its
answers for a moment has a full socket buffer, so its time is older than that of a connection that
just said hello.

What the close costs depends on the peer:

- a client (`client.zig`) sends its read, or its call with the same number, again;
- a script that sent its frames and shut its side for writing (W2B-4) cannot: its answers are
  gone, and the outcome of a mutating call it sent is unknown to it.

### Reproducer

Two tests in `engine/test/auth_hostile.zig` of the patch, `W5C-1: a peer that shut its side and is
still owed answers is not closed to make room while idle connections are open` and `W5C-1: a peer
owed answers it has not read yet is not closed to make room while idle connections are open`:

1. a peer says hello, sends 2,000 `engine status` reads, shuts its side for writing or not, and
   reads nothing yet;
2. once the engine has read every frame, 63 other peers connect and say hello, owed nothing;
3. a 65th peer connects, so the engine must close one connection;
4. the first peer reads its 2,000 answers.

On `d06b90227` both fail, 3 runs of 3:

```
79 of 2000 reads answered: the engine closed the script (shut) to make room, with 63 connections owed nothing open
79 of 2000 reads answered: the engine closed the script (open) to make room, with 63 connections owed nothing open
```

Run them with `zig build test-auth -Dtest-filter=W5C-1` after applying the test half of the patch.

### Fix

[`w5c-1-half-closed-peer-closed-to-make-room.patch`](w5c-1-half-closed-peer-closed-to-make-room.patch),
against `d06b90227`. `freeSlot` closes the connection whose close loses least, and among those
alike the one active least recently:

| Loss | The connection |
|---|---|
| 0 | is owed nothing, and nothing from its peer waits to be read |
| 1 | is owed answers, or frames from its peer wait to be read: a client asks again |
| 2 | its peer ended its side and it is still owed answers |

Followers and connections in the middle of a frame are still never closed for it. When every
candidate has a loss of 2, the engine still closes one, so 64 such peers cannot keep a caller out.
A draining peer that stops reading is closed by its own deadline, 5 seconds after its last byte
left (`deadlineOf`), as before. Whether frames wait to be read is asked of the kernel, with
`FIONREAD`, through a new `socket.bytesWaiting`; the engine asks it only when its 64 connections
are taken and a caller comes.

A first patch ranked only draining connections last. Under the 156-peer flood it lost more answers
than `d06b90227`: connections whose peers had sent frames not yet read, or had answers not yet
taken, were then closed in their place. Hence the three levels.

With the patch both tests pass 3 runs of 3, and the suite passes (see "What the patches were
checked with"). Near capacity, in phase c below, on the same seeds, it cuts the answers
lost from 138 in 7 sessions to 31 in 2.

### A challenge: a full engine closes a busy connection rather than refuse the new one

The patch does not help once nearly every connection is busy. With 156 peers, the engine closed
277,223 connections in 120 seconds with the patch, and 97% of the scripts that shut their side
lost answers, as 94% did without it. 31 healthy calls failed: 26 with `EngineUnreachable` and 5
with `OutcomeUnknown`. Closing a busy connection loses work already sent. Refusing the new caller
loses nothing: its connection is closed before it sent anything, and `EngineUnreachable` is safe to
retry.

A concrete case: `xargs -P 100 silo computers start ...` from a script. Today, some of those
commands can get `outcome_unknown` (exit 2), when their connection is closed after their call was
sent and every try to connect again meets a full queue. With the newcomer refused, those commands
would fail with `engine_unreachable` (exit 3) before sending anything.

What I would put in its place: `freeSlot` closes only a connection of loss 0, and otherwise the
new connection is closed. The cost: 64 connections that stay busy keep callers out. Each busy
state already has a bound: a frame must arrive within 5 seconds, a draining peer must take a byte
every 5 seconds, a queue past 8 MiB is closed, and a connection that does nothing is closed after
10 minutes. A reader that stopped reading, before its queue reaches 8 MiB, would hold its place up
to those 10 minutes. This is the owner's call; the patch keeps today's rule.

## W5C-2: 21 forms the source check lets through

Each form was written as a file under `src/` of a scratch copy and run through `zig build
check-source`, which reported "0 refused forms" for it. Each is now a planted file of the patch:

| Rule | Forms that passed on `d06b90227` | Planted file |
|---|---|---|
| `tag_comparison` | `std.mem.find`, `findLast`, `findPos`, `std.ascii.findIgnoreCase`, `std.mem.count`, `findDiff`, `lessThan` on `@tagName(s)` and a text written out. `find` is Zig 0.17's name for `indexOf`, which is refused | `tag_comparison-find.zig`, `-find_last`, `-find_ignore_case`, `-count`, `-find_diff`, `-less_than` |
| `tag_comparison` | `@tagName(s)[0] == 'r'`, `@tagName(s).len == 7`, and `eql(u8, @tagName(s)[0..3], "run")` | `-name_byte`, `-name_len`, `-name_slice` |
| `print_or_log` | `std.debug.lockStderr(&buf)`, which hands out a writer to standard error; `std.debug.dumpCurrentStackTrace`; `std.options.logFn`, what `std.log` calls | `print_or_log-lock_stderr.zig`, `-dump`, `-options` |
| `io_import` (core), `direct_os_call` (loop, recorder) | `std.Options.debug_io.random(buf)`: an `Io` of the process, which also opens files, reads the clock and sleeps | `io_import-debug_io.zig`, `direct_os_call-debug_io.zig` |
| `silent_orelse_return` | `x orelse return {};`, which is `orelse return;` | `silent_orelse_return-return_void.zig` |
| `catch_empty` | `catch \|err\| { _ = err; }`, outside the core | `catch_empty-discard.zig` |
| `failure_as_zero` | `catch @as(u32, 0)`, `catch blk: { break :blk 0; }`, `catch 0x0` | `failure_as_zero-as.zig`, `-block`, `-hex` |
| `unchecked_cast` | `@fieldParentPtr("b", p)`: a pointer to the struct a field is said to be in, which nothing checks | `unchecked_cast-field_parent.zig` |
| `wrapping_arithmetic` | `@reduce(.Add, v)` and `.Mul`, which wrap on integers | `wrapping_arithmetic-reduce.zig` |

With the 21 files planted, the check of `d06b90227` says "121 planted files, 119 missed": 119
pairs of a file and a place its rule holds in.

### Fix

[`w5c-2-source-check-21-forms.patch`](w5c-2-source-check-21-forms.patch), against `d06b90227`, in
`engine/check/` only:

- the text comparisons include Zig 0.17's `find` family, `count`, `findDiff`, `lessThan` and their
  case-insensitive forms;
- a tag's name read in part, a byte, a slice or its length, is a tag's name;
- `std.debug`'s `lockStd*` and `dump*` are prints; `std.options` and `std.Options` are a log, and
  are refused with the parts of `std` the core and the loop never reach;
- `return {}` is a bare return; a `catch` or `else |err|` whose block only discards its capture
  is empty; 0 written in any base, as `@as(T, 0)` or as what a labeled block breaks with, is 0;
- `@fieldParentPtr` is an unchecked cast, and `@reduce(.Add, ...)` and `@reduce(.Mul, ...)` wrap.

The check's test of forms that must pass now also holds `std.mem.find` and `count` on a text that
is not a tag's name, `@tagName(a).len + 1`, `@reduce(.Max, v)` and a `catch |err| switch (err)`.
With the patch: "50 files of src …, 0 refused forms; 121 planted files, 0 missed".

Four forms still pass with the patch, on purpose:

| Form | Why it is left |
|---|---|
| `@memcpy(std.mem.asBytes(&out), std.mem.asBytes(&in))` in the core: bytes of one type read as another | `asBytes` is how values are wiped; telling a copy between types from a wipe needs types the check does not read |
| `// todo:` in lower case | the rule names `TODO` and `FIXME` |
| `catch return;` outside the core | `secret_input.zig` uses it on purpose to stop draining a terminal |
| `std.debug.lockStderr` in the loop and the recorder | `direct_os_call` there lists the parts of `std` that call the system; `std.debug` writes only to standard error |

This supports the challenge in `2026-12-01-engine-unified-hardening-and-counter-4a-4c`: the list
grew from 100 to 121 files in one day. 7 of the 21 planted files come from Zig 0.17: its new
names for `indexOf` and its kin (`find`, `findLast`, `findIgnoreCase`, `findDiff`), and its new
`Io` (`std.Options.debug_io`, twice, and `std.debug.lockStderr`). A list of the parts of `std`
the core may use would have refused all of the `std` forms here by default.

## Results

### 1. The C interface from 8 to 16 threads

The harness ([`torture-harnesses.patch`](torture-harnesses.patch), `engine/torture/c_hammer.zig`)
runs `libsilo_client`'s calls from 8 or 16 threads, each with a 512 KiB stack as an app's thread
has, against one of three engines:

- **live**: the engine's loop with the mock driver, in the process;
- **proxy**: the same engine behind a socket that passes bytes, stalls for up to 3 seconds,
  drops the connection part way through a frame, resets it, trickles bytes one at a time, or
  stops taking connections, switching every 20 ms to 3 seconds;
- **restart**: `silo-e2e-engine` as its own process, killed with SIGKILL every 0.3 to 1.5 seconds
  and started again on the same data.

Six handles are shared by the threads. Each thread calls, at random: `silo_client_open`,
`silo_client_close`, `silo_engine_snapshot`, `silo_engine_follow` with a time of 0 to 24 ms or
-1, `silo_computers_setup`, `silo_secrets_add`, `silo_computers_drop`, `silo_secrets_delete`,
`silo_engine_status`, `silo_computers_list`, `silo_secrets_list`, a handle never issued, and
`silo_buf_free` of a buffer the library never issued. Another thread calls `silo_client_deinit`
then `silo_client_init` every 0.3 to 3.75 seconds while calls run. Before each call its
`SiloAccepted` or `SiloFollow` is filled with `0xAA`. After it:

- a failed call has every field 0 and no buffer; an accepted one fills only the fields its kind
  fills, never with `0xAA`; every JSON buffer is valid JSON that starts with `{"v":2`;
- a follow of kind `EVENTS` holds as many records as it says, any other kind holds none;
- every status message frees once; `silo_secrets_add` wipes the caller's value;
- a close and a `deinit` return within 2 seconds, and a call they woke returns within 2 seconds
  of them;
- a watchdog stops the run, with every thread's stack, if a call outlives its bound;
- at the end the library's and the engine's `DebugAllocator` report no leak, and the process has
  as many descriptors open as it started with.

| Run | Build | Threads × iterations | Calls | `deinit`s, slowest | Calls woken by a close or `deinit`, slowest | Other | Peak RSS | Result |
|---|---|---|---|---|---|---|---|---|
| live, no `deinit` | ReleaseSafe | 16 × 2,500 | 12,686 | 0 | 475, 7 ms | 1,303 follows of events | 61 MiB | pass |
| live, `deinit` ~1.2 s | ReleaseSafe | 16 × 2,500 | 9,512 | 219, 15 ms | 1,482, 13 ms | | 59 MiB | pass |
| live, `deinit` ~0.6 s | ReleaseSafe | 8 × 2,500 | 7,963 | 434, 15 ms | 1,935, 15 ms | | 58 MiB | pass |
| proxy, `deinit` ~2.5 s | ReleaseSafe | 16 × 2,000 | 8,606 | 127, 11 ms | 874, 11 ms | 2,539 connections, 428 dropped mid-frame, 208 reset, 17,156 stalled turns | 57 MiB | pass |
| proxy, no `deinit` | ReleaseSafe | 8 × 1,500 | 7,779 | 0 | 294, 11 ms | 1,232 connections, 282 dropped, 190 reset | 56 MiB | pass |
| restart, `deinit` ~2.5 s | ReleaseSafe | 16 × 2,000 | 10,472 | 37, 20 ms | 183, 17 ms | 97 SIGKILLs and restarts | 35 MiB | pass |
| live, racing closes, `deinit` ~0.9 s | ReleaseSafe | 16 × 1,500 | 5,762 | 150, 10 ms | 896, 7 ms | 77 closes of a handle left in use, 69 found it open | 53 MiB | pass |
| live, no `deinit` | Debug | 16 × 2,500 | 12,966 | 0 | 481, 13 ms | 1,404 follows of events | 95 MiB | pass |
| live, `deinit` ~1.2 s | Debug | 16 × 2,500 | 9,638 | 244, 16 ms | 1,575, 15 ms | | 92 MiB | pass |
| live, `deinit` ~0.6 s | Debug | 8 × 2,500 | 8,178 | 520, 21 ms | 1,848, 18 ms | | 84 MiB | pass |
| proxy, `deinit` ~2.5 s | Debug | 16 × 2,000 | 8,883 | 106, 15 ms | 831, 14 ms | 2,271 connections, 267 dropped, 174 reset, 15,889 stalled turns | 104 MiB | pass |
| proxy, no `deinit` | Debug | 8 × 1,500 | 7,764 | 0 | 314, 7 ms | 1,149 connections, 187 dropped, 212 reset | 97 MiB | pass |
| restart, `deinit` ~2.5 s | Debug | 16 × 2,000 | 10,157 | 47, 25 ms | 291, 18 ms | 121 SIGKILLs and restarts | 53 MiB | pass |
| live, racing closes, `deinit` ~0.9 s | Debug | 16 × 1,500 | 6,155 | 108, 4 ms | 693, 15 ms | 76 closes of a handle left in use, 70 found it open | 83 MiB | pass |

In every run: 0 leaks in either allocator, 3 descriptors open before and after, no close slower
than 3 ms, no watchdog stop, and no stack overflow on 512 KiB in Debug. In all, 126,521 calls
and 1,992 `deinit`s. An iteration that found its slot empty or claimed counts, but makes
no call, so calls are fewer than iterations.

### 2. Hostile peers on the engine's socket

The harness (`engine/torture/hostile_peers.zig`) runs the engine's loop in the process and starts
peers on its Unix socket, each on its own thread, each with one behavior:

- **half-close, reads**: hello, 1 to 60 reads in one burst, `shutdown(SHUT_WR)`, then every
  answer read to the end of the stream;
- **half-close, calls**: hello, register, 1 to 24 mutating calls in one burst, the same;
- **one byte**: the hello and a read sent one byte at a time, then shut or not;
- **partial and reset**: a frame cut short, then a close or a reset (`SO_LINGER` 0);
- **bad frames**: wrong magic, version, kind, CRC, size, a reserved byte, a body that is not its
  kind with a right CRC;
- **slow reader**: snapshots asked for and never read;
- **follower**: follows for 1 to 8 seconds, resyncs when told, sometimes resets;
- **racing caller** and **healthy caller**: a `Client` that sets up and drops computers, or
  reads the status, timed.

Four mixes ran, each in ReleaseSafe and in Debug:

- **a**: 56 peers, under the engine's 64 connections: half-close, one byte, partial and reset,
  bad frames, healthy callers;
- **b**: 156 peers at once, with 68 followers, 6 slow readers and 8 racing callers;
- **c**: 61 peers, 57 of them followers, past the 56 the engine keeps, with a slow reader, a
  half-close peer and two callers: near capacity;
- **d**: 5 peers, 2 of them slow readers, and no mutating caller, so the loop turns fast and a
  reader that never reads meets the 8 MiB cap.

"Owed" counts the answers owed to the half-close and one-byte peers. "Closed" counts what the
engine closed: bad frames / to make room / past 8 MiB / followers past 56.

| Run | Peers, s | Owed | Lost | Closed | Healthy calls: failed, p50, max | Result |
|---|---|---|---|---|---|---|
| a, ReleaseSafe | 56, 90 | 4,987 | 0 | 276 / 0 / 0 / 0 | 100: 0, 2.1 s, 7.7 s | pass |
| a, Debug | 56, 90 | 9,101 | 0 | 505 / 6 / 0 / 0 | 209: 0, 1.4 s, 4.6 s | pass |
| b, ReleaseSafe | 156, 120 | 145,688 | 133,549 in 4,535 sessions | 3,833 / 77,885 / 0 / 0 | 262: 13, 0.15 s, 6.9 s | W5C-1, the challenge |
| b, Debug | 156, 120 | 13,008 | 1,639 in 75 sessions | 684 / 1,244 / 0 / 0 | 320: 4, 0.19 s, 5.9 s | W5C-1, the challenge |
| b, ReleaseSafe, with the W5C-1 patch | 156, 120 | 533,906 | 513,335 in 17,216 sessions | 13,188 / 277,223 / 0 / 0 | 271: 31, 0.14 s, 9.3 s | the challenge |
| c, ReleaseSafe | 61, 90 | 2,702 | 0 | 0 / 32 / 0 / 65 | 469: 0, 26 ms, 1.9 s | pass |
| c, ReleaseSafe, with the patch | 61, 90 | 6,909 | 0 | 0 / 3 / 1 / 166 | 1,025: 0, 18 ms, 0.9 s | pass |
| c, Debug, seeds 306 and 310 to 312 | 61, 4 × 90 | 11,788 | 189 in 9 sessions | 0 / 137 / 0 / 246 | 1,821: 0, 32 ms, 3.2 s | W5C-1 |
| c, Debug, with the patch, seeds 310 to 312 | 61, 3 × 90 | 8,201 | 31 in 2 sessions | 0 / 81 / 0 / 186 | 1,290: 0, 33 ms, 3.2 s | the challenge |
| d, ReleaseSafe | 5, 45 | 50,477 | 0 | 0 / 0 / 14 / 0 | 2,341: 0, 6 ms, 0.17 s | pass |
| d, Debug | 5, 45 | 45,614 | 0 | 0 / 0 / 10 / 0 | 1,999: 0, 11 ms, 0.9 s | pass |

On the same seeds 310 to 312, phase c in Debug lost 138 answers in 7 sessions without the patch
and 31 in 2 with it. Those 2 sessions were closed when the 57 followers left no connection owed
nothing: the case of the challenge.

In all 21 runs of this harness, smoke runs and a first version of the patch among them: the
engine's loop never returned, its state held its invariants when it
stopped, its allocator leaked nothing, and the process had 3 descriptors open before and after. No
session saw its answers out of order. No bad frame was answered as a read: in the runs without
the patch, 48 bodies with a right CRC that decode to no read got a refusal by name.

A healthy call waits behind every input queued in the same turn of the loop, and each mutating
input costs an `F_FULLFSYNC`. In phase a, 10 peers send up to 24 calls in one burst, while other
engines of this campaign synced the same disk: hence 2 to 8 seconds. Phase d, with no mutating
burst, stays under 0.9 seconds. Every healthy call that failed failed in phase b, after 1.2 to 8.6
seconds. The run with the patch recorded why: 26 were `EngineUnreachable`, when the client's tries
to connect again met a full queue, and 5 were `OutcomeUnknown`.

### 3. Fuzzers, with fixed seeds

| Target | What was run | Count | Result |
|---|---|---|---|
| `validHost` (CLI-AUDIT-4), every IPv4 address | all 2³² addresses in dotted decimal, against a table written here from the IANA special-purpose registry | 4,294,967,296; 3,702,258,688 taken | every taken address is globally reachable unicast. 2 reachable ones are refused, `192.0.0.9` and `192.0.0.10`, as the code refuses all of `192.0.0.0/24` |
| `validHost`, mutated strings | 54 seed strings of loopback, hex, octal, short forms, IPv6, `%`, controls, local names, mutated; 180 s, seed 5001 | 26,570,752 strings, 4,844,483 taken | every taken string is lowercase letters, digits, dots and dashes, has two labels or is a dotted quad, is not `localhost`, `.local` or `.localhost`; `inet_pton(AF_INET6)` reads none; whatever `inet_aton`, `inet_pton` and `getaddrinfo(AI_NUMERICHOST)` read as an address (1,738,013 each) is a canonical dotted quad that is globally reachable |
| `inputs.redactObservation` (P1, W3-P2) | URLs holding 1 to 4 values, some overlapping, as they are, as JSON writes them, in 4 base64 forms, percent-encoded 1 to 4 times by 4 encoders, parts at different depths, around stray `%`, bad escapes, `+` and NUL; 180 s, seed 5002 | 11,143,000 URLs, 26,743,814 values placed | every URL kept (1,020,668) or redacted (2,331,002) holds no form of any value, as it is or with its escapes undone 1 to 4 times by a decoder written here, `+` read as a space or not. Every dropped URL (7,791,330) is wiped |
| `inputs.seal` and `guardSecrets` (P2) | `secrets.add` calls whose name or hosts hold a form of the value, or not; a quarter with body bytes changed and the CRC made right | 1,114,300 calls, 551,046 refused | no call whose name or hosts hold its value is sealed; no empty value is sealed; no sealed body holds the value; no panic |
| `command/parse.zig`, `command.run`, `jsonl.zig` (W4A-J1) | command lines from the command's own words with C0, C1, bidi, bad UTF-8 and long words, run in the process against a live engine, a directory with no engine and none; 4 × 180 s, seeds 5003 to 5006 | 212,974 parsed alone; 126,892 run, 81,243 with `--json`, 80,833 JSON lines checked, 82 MB printed | no panic; every byte printed is safe for a terminal (`support.unsafeForTerminal`); every `--json` line is one JSON object starting with its `"v"`; no word given to `secrets add` after its action, and no value read, is printed |
| `secret_input.zig` from a pipe | 0 to 4,155 bytes of letters, `\r`, `\n` and random bytes | 34,860 | each value is the bytes less one `\n` or `\r\n`, or `Empty`, or `TooLong` when longer than 4,096 |
| `secret_input.zig` at a prompt (CLI-AUDIT-3) | keystrokes typed into a pseudo-terminal that then hangs up: values then Enter, marked pastes, bytes with no line end, anything; 150 s, seed 5007, and in the 4 runs above | 249,487, 83,607 values taken | 43,777 streams had no line end and no Ctrl-C or Ctrl-\: every one was refused. Every value typed or pasted whole was read exactly; no value holds a control key or a paste mark |

In all, 624,213 command lines, pipe streams and keystroke streams.

### 4. The simulators

| Command | Seeds | Steps | Result |
|---|---|---|---|
| `sim` | 1,000,001 to 1,000,320 | 50,000 each | every law held over 11,429,425 inputs, and the exhaustive search over 12,000 states each time; peak RSS 111 MiB |
| `sim-tiny` | 1,000,001 to 1,000,320 | 50,000 each | every law held over 8,868,918 inputs; peak RSS 36 MiB |
| `loop-sim` | 5,000,001 to 5,000,004; 6,000,001, 6,100,001, 6,200,001, 6,300,001, 48 each; 6,400,001 and 6,500,001, 32 each with 5,000 steps and stride 3 | 2,000 or 5,000 per history | exit 0 every time: 61,826 runs, 60,498 faults struck, 239,829 crashes, 3,321,623 inputs acknowledged, 46,538 values redacted, 16,970,235,838 bytes scanned for secrets; peak RSS 488 MiB |

The `loop-sim` runs took 11 minutes, 6 at once. The step `zig build loop-sim` caps seeds at 4,
so the binary was run directly with more.

### What the patches were checked with

On a fresh checkout of `d06b90227` with both patches applied:

| Command | Result |
|---|---|
| `zig build check-source -Drerun=true` | "50 files of src …, 0 refused forms; 121 planted files, 0 missed; 0 rules without a planted file" |
| `zig build test --summary all -Drerun=true` | 52/52 steps, 486 of 487 tests passed, 1 skipped: the skip the check lists. The two W5C-1 tests are the 2 more than the branch's 485 |
| `zig build test-auth -Dtest-filter=W5C-1`, 3 times | 2 of 2 passed each time |
| `zig build install -Dtarget=x86_64-linux-gnu` and `aarch64-linux-gnu` | the 5 errors of `d06b90227` in `sys.zig`, none in the patch (see "Seen, not changed") |

## Running it again

Apply [`torture-harnesses.patch`](torture-harnesses.patch) to `d06b90227`, then in `engine/`:
`zig build torture e2e-engine --prefix ../out` (add `-Doptimize=debug` for Debug). The harnesses
write their engines' data under `/tmp/silo-wave5c-torture/d/`, which must exist. The runs above
were:

```
c-hammer live 16 2500 101                                   # HAMMER_DEINIT_MS=0
c-hammer live 16 2500 102                                   # HAMMER_DEINIT_MS=1200
c-hammer proxy 16 2000 104                                  # HAMMER_DEINIT_MS=2500
c-hammer restart 16 2000 105 ../out/bin/silo-e2e-engine     # HAMMER_DEINIT_MS=2500
hostile-peers b 120 302
fuzz-host 5001 180 6
fuzz-redact 5002 180 6
fuzz-command 5003 180                                       # and 5004 to 5006; 5007 150 pty
sim 1000001 32 50000                                        # the built sim, sim-tiny and loop-sim
loop-sim 6000001 48 2000 1
```

## Seen, not changed

- **A flood of local peers fills the engine's queue of connections.** The listening socket takes
  64 waiting connections, and the loop takes 16 a turn. With 156 peers, `connect` was refused
  284,813 times in 120 seconds, and 18,915 `Client.open` calls failed at once: opening connects
  once and does not try again, where a call tries 50 times. Any process of the same user can do
  this, and could stop the engine anyway. A retry in `open` would help an app started during such
  a flood.
- **Redaction undoes four levels of escapes.** A value percent-encoded five times survived in
  490,237 of 2,041,024 URLs that held one. That is `escape_levels_max = 4` in `inputs.zig`, as
  designed. Standard encoders that read `+` one way at one level and the other way at the next
  were caught every time (156,675 URLs).
- **The engine does not compile for Linux with Zig 0.17.1.** `zig build install
  -Dtarget=x86_64-linux-gnu` fails on `main` (`2b847a3b7`) with 4 errors in `src/io/sys.zig`:
  `std.c.fstat`, `std.c.fstatat` and `std.c.getentropy` are `void` for that target. This branch adds
  a fifth, the `fstat` of `regularFile` (`sys.zig:108`, Track 6's P4). `aarch64-linux-gnu` fails the
  same way. No error comes from the W5C-1 patch's `FIONREAD`.
- **`validHost` takes local-use names.** `nas.home.arpa` (RFC 8375) and `printer.internal` (the
  top-level domain ICANN reserved for private use) pass. Its comment says local names are refused,
  and a single label is refused for the same reason: such a name is found by the Mac's own
  resolver and names a machine near it. A name in public DNS can point to a private address too,
  so only the boundary, which sees the address, can close this whole.

## What was verified and what was not

- **Verified by a run:** every row of the tables. W5C-1's two tests fail 3 runs of 3 on
  `d06b90227` and pass 3 of 3 with the patch. The 21 forms pass the check of `d06b90227` and are
  refused by the patched one, and 26 of the 30 forms first tried are refused by it. Both patches
  apply cleanly to `d06b90227`, alone and together. The harnesses apply to a fresh checkout of `d06b90227` as
  [`torture-harnesses.patch`](torture-harnesses.patch), and `zig build torture` then builds all
  five.
- **Read, not run:** that a draining connection that stops reading is still closed by its own
  deadline with the W5C-1 patch, which `deadlineOf` shows. Why the 17 healthy calls of phase b
  without the patch failed: those runs did not record the error, and the timing matches the
  client's tries running out. The `xargs -P 100 silo` case of the challenge, and what its
  alternative would cost: no such patch was built.
- **Not run:** the full `tools/ci/check.sh`, which runs at merge; any test on Linux, where the
  engine does not compile; the Mac app against the patched library. In the proxy runs, stalls
  lasted up to 3 seconds, below the client's 30-second time limit, so no call ran into that limit.
  In the first 12 runs of the C interface, two threads never closed one handle at the same moment;
  the two racing-close runs were added for that.
