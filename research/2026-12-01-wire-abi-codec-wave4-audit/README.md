# The wire format, the C interface and the four readers of `mvp-api-v2`, and the source check's 13 more forms, 1 December 2026

## Executive verdict

The binary codec, the frame header and the JSON encoder hold. No input made them panic, read
past a buffer, or accept two encodings of one value. The 22 events, the 32 named failures, every
row and every read reply have the same fields, the same optional fields, the same integer widths
and the same numbers in Zig, in the C header, in the Swift client and in the `silo` command. The
C header compiles cleanly as C99, C11, C17 and C++17 with every warning an error.

Two things drift, both low:

- **W4A-J1.** `silo --json` writes the path of an export, the text of an export and an error's
  message with `std.json`'s own string writer, not with `json.writeString`, which the C interface
  uses for the same values. A path holding a byte that is not UTF-8 comes out as an array of
  numbers, which breaks the schema `silo --llms` gives the line. A C1 control or a bidi control
  in it reaches the terminal unescaped.
- **W4A-C1.** Nine mutating calls of the C interface refuse a bad name, host, mode, label, value
  or kind before they reach the engine, and return without clearing the caller's `SiloAccepted`.
  Every other failure of the same calls clears it.

Both are fixed in the second commit of this branch.

Wave 3B's 13 forms that pass Track 6's source check are closed by
`source-check-97-planted-against-a21471548.patch`. On a clean `a21471548`, it reports 97
planted files, 0 missed, and 0 refused forms in `src/`. To get there, three places in the core
that leave on a missing row on purpose now write that case as an `else` of its own. Wave 3B found
one of them, `core.zig:820`. The other two are `core.zig:1024` and `core.zig:1045`.

| Severity | Finding | Where | State |
|---|---|---|---|
| Medium | W3-SC: 13 forms Track 6's source check misses (Wave 3B) | `check/source_check.zig` at `a21471548` | closed by a patch against `a21471548`, 97/97 caught, 0 refused in `src/` |
| Low | W4A-J1: `silo --json` writes a path, an export's text and an error's message unescaped, and as an array of numbers when not UTF-8 | `engine/src/command/jsonl.zig:52`, `:86`, `:90` | reproducer in commit 1, **fixed** in commit 2 |
| Low | W4A-C1: nine mutating C calls leave `out` as it was when they refuse before the engine | `engine/src/client/c.zig:758` to `:953` | reproducer in commit 1, **fixed** in commit 2 |
| None | the binary codec, the frame header, `api.digest`, `json.zig` and `printable.zig` | `core/codec.zig`, `protocol/api.zig`, `io/` | read line by line, and a new property checked over 36,000 changed messages |
| Plan challenge | times in nanoseconds are JSON numbers past 2^53, which `jq` 1.6 and any JavaScript reader round | `record-queried-with-ordinary-tools` | for the owner |

- **Branch:** `audit/wire-abi-codec`, from `main` at `b12568396`.
- **Machine:** arm64 Mac, Darwin 25.5.0, Zig 0.17.1, Apple clang, Swift of Xcode on macOS 26.
- **Commits:** the first adds this report, the reproducers and the patch. The second fixes W4A-J1
  and W4A-C1. Each reproducer fails on the first and passes on the second.

### Fixed in follow-up commit

| Finding | Fix | Shown by |
|---|---|---|
| W4A-J1 | `jsonl.zig` writes every string it is handed (an export's text, its path, an error's name and message) with `json.writeString`, as the C interface does | `W4A-J1` in `test/command_test.zig` |
| W4A-C1 | each of the nine calls clears `out` first, through `clearAccepted`, as `mutate` already did for every other failure | `W4A-C1` in `test/c_api_test.zig` |

After the fixes, `zig build test-c-api` passed 31 of 31 tests, `zig build test-command` 24 of
24, the unit tests of `jsonl.zig` and `c.zig` 12 of 12, and `zig build check-source` reported 0
refused forms. No other branch touches `jsonl.zig`. Wave 2B
(`audit/wave2b-security-resilience`) changes `c.zig`'s follow, snapshot and buffers, not these
nine calls; the change to `c.zig` applies over Wave 2B's without a conflict (`patch --dry-run`).

## `mvp-api-v2` in its four places

The protocol is defined once, in `protocol/api.zig`. `io/json.zig` writes its values as JSON. The
C interface (`client/c.zig`, `include/silo_client.h`) hands that JSON to the app, which reads it
with `app/Sources/SiloClient`. The `silo` command (`command/`) prints the same values as JSON
lines and describes them in `silo --llms`. The app's `CSiloClient` includes the engine's header
itself (`csilo_client.h` is one `#include`), so there is one header, not two.

Each row below was read in all four places. "Same" means the same field names, the same optional
fields, the same integer widths and the same numbers.

| Value | Zig (`api.zig`, written by `json.zig`) | C (`silo_client.h`, `c.zig`) | Swift (`SiloClient/`) | `silo` (`jsonl.zig`, `manifest.zig`) | State |
|---|---|---|---|---|---|
| Frame header, kinds, CRC-32C, body at most 65,536 bytes | `Header`, `Kind` 1–12 | not seen by C | not seen by Swift | not seen | Zig only |
| Named failures 1–34, none at 13 and 18 | `ErrorCode` | `SILO_*`, every name checked by `c_api_test` | `SiloErrorCode.table`, 32 names and numbers | `failure.zig`, every `switch` exhaustive | same |
| The client's failures 1001–1011 | `c.Code` | `SILO_INVALID_HANDLE` … `SILO_HISTORY_CHANGED` | same table | the command's own failure names, which the C interface does not have | same |
| `NetworkMode` 1–3, `PortKind` 1–2, `ExportFormat` 1–3 | enums | `SILO_NETWORK_*`, `SILO_PORT_*`, `SILO_EXPORT_*` | `rawCode` of each | words | same; every value now checked by `W4A: every word and bit` |
| `RecordIs` 1–3, `RecordKind` bits 0–6 | enums | `SILO_RECORD_*`, `SILO_RECORD_KIND_*` | `RecordFilter`, `RecordQueryKind.bit` | `--is`, `--kind` | same; now checked |
| Follow kinds 0–2 | `follow_none` … | `SILO_FOLLOW_*` | read through the header's names | `follow` lines `state`, `event`, `resync` | same |
| `SiloAccepted`, `SiloFollow`, `SiloOpt*`, `SiloStr`, `SiloBuf`, `SiloStatus` | `extern struct` | sizes 72, 56, 16/16/8, 16, 16, 24; checked by `c_api_test` and by `_Static_assert` | read field by field; 0 is absent | not used | same |
| The 47 exported functions | `export fn` | declarations; each argument and result type checked by `c_api_test` | called through `CSiloClient` | not used | same |
| An accepted call | `Accepted`, a union | the struct, and for a secret `details_json`: `secret`, `secret_name`, `allowed_hosts`, `placeholder` | `SecretAcceptedDetails` | `{"kind":"secret","data":{"secret","name","allowed_hosts"}}` | two forms by design; the secret's name is `secret_name` in C and `name` in `silo` |
| The whole state | `Projection`: `history` as 32 hex digits, `seq`, six lists of rows | `silo_engine_snapshot` | `SiloProjection` | `engine follow` line `state` | same |
| Rows: computer, secret, attachment, link, port, operation | `ComputerRow` … `OperationRow` | in the snapshot | `ComputerRow` … `OperationRow` | in lists and lines | same, `callback_port: ?u16` and `requested_awake_ns: u64` included |
| 22 events | `Event`, `{"kind","data"}` | `events_json` | `SiloEventKind`, 22 names; each payload | `follow` line `event` | same |
| An operation's end | `OperationOutcome`: `{"kind":"done"}` or `{"kind":"failed","data":"<name>"}` | in events | `OperationOutcome`, engine codes only | same | same |
| Reads: status, computers, ssh, hosts, secrets, checkpoints, diff, links, ports, record head and check, receipts | the `ReadReply` cases | `{"v":2,...}`; a paged list as `{"v":2,"rows":[...]}` | `EngineStatus`, `ComputerSummary`, `SshInfo`, `HostLists`, `SecretSummary`, `CheckpointRow`, `DiffRow`, `RecordHead`, `RecordVerify`, `ReceiptSummary`, `ReceiptDetail` | one line per value, or per row | same |
| Record lines | the recorder's line, `"v":1` | JSON lines, as stored | `RecordLine`; the event's `computer` and `kind` as `computer_id`, `operation_kind`, `port_kind` | printed as stored | same |
| An export written to a path | `ExportResult.written` | `json.writeString`: `"/a/r�.md"` | `ExportOutput.written` | `std.json`: `[47,97,...]` | **W4A-J1**, fixed |
| Ids, numbers and times | `u64` ids, `i64` times in ns, `u16` ports, `u32` counts | JSON numbers | `UInt64`, `Int64`, `UInt16`, `UInt32` | JSON numbers; the schema gives each integer's range | same; see the plan challenge on numbers past 2^53 |

## Confirmed bugs

### W4A-J1. Low: `silo --json` writes some strings unescaped, and as numbers when they are not UTF-8

`jsonl.zig` writes most values through `json.writeVersioned`, as the C interface does. Three
lines are written by hand, and their strings go through `std.json.Stringify.write`:

- `exportWritten`, the path the engine wrote an export to (`jsonl.zig:52`, called from
  `calls.zig:626`);
- `exportText`, the text of an export (`jsonl.zig:52`, from `calls.zig:614`);
- `errorLine`, the error's name and message (`jsonl.zig:86`, `:90`).

`std.json` writes a `[]const u8` that is not valid UTF-8 as an array of numbers. It writes a C1
control, a bidi control or U+2028 as the raw bytes. `json.writeString` writes the first as
U+FFFD and escapes the others, which `printable.zig` says every writer of text does.

The engine takes any destination path without a zero byte (`server.zig:1569`). A path with a
right-to-left override or a C1 control is valid UTF-8, and a Mac takes it. A path with a byte that
is not UTF-8 is taken on Linux. The line then breaks the schema `silo --llms` gives it, where
`data` is a string.

```
error: 'command_test.test.W4A-J1: silo --json writes a path, an export's text and an error as libsilo_client writes text' failed:
       exportWritten(/data/r\xff.md):
         silo --json: {"v":2,"kind":"written","data":[47,100,97,116,97,47,114,255,46,109,100]}
         the C interface: {"v":2,"kind":"written","data":"/data/r�.md"}
       exportWritten(/data/\xe2\x80\xaedm.exe):
         silo --json: {"v":2,"kind":"written","data":"/data/\xe2\x80\xaedm.exe"}
         the C interface: {"v":2,"kind":"written","data":"/data/‮dm.exe"}
       ...
       expected 0, found 6
```

The text of an export that the engine renders today is already escaped by `receipts/`, so in
practice only the path reaches this. The error's message is built from escaped words. The fix
covers all three, so that no line of `jsonl.zig` depends on what its caller escaped.

### W4A-C1. Low: a mutating C call refused before the engine leaves `out` as it was

`mutate` clears `out` before it calls the engine, so every failure the engine or the connection
causes leaves `out` with no field filled and `details_json` as `{NULL, 0}`. Nine calls check
their arguments first and return before `mutate`:

| Call | Line | Refused |
|---|---|---|
| `silo_computers_setup` | `c.zig:758`, `:759` | a name too long, an unknown mode |
| `silo_network_set_mode` | `c.zig:803` | an unknown mode |
| `silo_network_allow_host`, `silo_network_revoke_host` | `c.zig:815`, `:821` | a host too long |
| `silo_secrets_add` | `c.zig:848` to `:861` | a value or a name too long, too many hosts |
| `silo_secrets_attach` | `c.zig:882` | an env var too long |
| `silo_checkpoints_create` | `c.zig:902` | a label too long |
| `silo_checkpoints_fork` | `c.zig:919` | a name too long |
| `silo_ports_open` | `c.zig:953` | an unknown kind |

A caller that reuses one `SiloAccepted` sees the ids of its last call after a failed one. A
caller that frees `details_json` whatever the status, as `LiveSiloClient` does, frees stack
garbage. The library's buffer table catches that as `SILO_INVALID_BUFFER`, so nothing is
corrupted. The Swift client is not affected today: it zeroes `out` before each call.

```
error: 'c_api_test.test.W4A-C1: a mutating call refused before it reaches the engine leaves its out cleared' failed:
       setup, a name too long: status 4, out left as it was (op aaaaaaaaaaaaaaaa, details_json.ptr u8@aaaaaaaaaaaaaaaa)
       ...
       ports_open, no such kind: status 4, out left as it was (op aaaaaaaaaaaaaaaa, details_json.ptr u8@aaaaaaaaaaaaaaaa)
       expected 0, found 12
```

## What holds

### The binary codec and the frame

`protocol/api.zig` and `core/codec.zig` were read line by line. Each way of attacking them that
the brief names, and what stops it:

- **Two encodings of one value.** A bool reads only 0 or 1, an optional's presence byte only 0
  or 1, an enum or a union's tag only a known number, a text or a list only a length up to its
  bound, and every reader refuses trailing bytes. A text writes only its `len` bytes and a list
  only its `len` items, so no padding and no stale item is ever written, hashed or sent.
  `api.digest`, which tells a repeated call apart (`input.zig:161`), hashes that encoding, so two
  equal calls always have one digest.
- **Lengths and overflow.** `Reader.take` and `BufferWriter.writeAll` compare against what is
  left, so no sum overflows. A header's body size is refused past 65,536 before anything is read.
  The saved state's and a slot's headers are read only after their checksum holds, every
  reserved byte must be zero, and a slot's size is checked against the slot.
- **Stack and memory.** Decoding allocates nothing. Its recursion follows the types, which are
  not recursive. A union or an optional is decoded in place, never through a copy.
- **A secret's value in a failed decode.** `decodeAll` wipes `out` on every failure, and `seal`
  wipes its scratch request.

A new test, `W4A: bytes changed anywhere in a message read as nothing, or as the value they
encode`, takes 9 valid messages (requests, a read, events, replies), changes each 4,000 times
(a byte set to 0, 1, 2, 0x7f, 0x80 or 0xff, a random byte, a flipped bit, the end cut, a byte
added) and decodes the result as each of the seven message types. The fuzz target's round trip
now also asserts that what decodes whole encodes back to the same bytes. On `main`, all 252,000
decodes passed: no panic, and no accepted bytes that encode differently.

### The JSON encoder

`io/json.zig` and `io/printable.zig` were read line by line. Every string a value of the protocol
holds goes through `writeString`. It writes every byte that is not UTF-8 as U+FFFD, a lone or
encoded surrogate among them, since `std.unicode.utf8Decode` refuses those. It escapes every
control character, DEL, every C1 control, U+2028 and U+2029, bidi controls and every
default-ignorable character. A character past U+FFFF that is escaped becomes a surrogate pair.
Integers are written in full. No value is a float, so no `NaN` and no negative zero. A union is
`{"kind","data"}`, so a payload's own `kind` never repeats the case's. Nesting follows the
types, at most a few levels. The Swift client refuses JSON nested deeper than 64.

Two things that are not bugs today:

- `json.rfc3339` writes a time before 1970 as `1970-01-01T00:00:00.000000000Z`. Only a Mac clock
  set before 1970 makes one.
- `recorder.zig:539` and `:546` write a line's `kind` and the name of a source outside the engine
  with `std.json` too. Only the engine's own events are written in what ships, so both are tag
  names. A probe that writes lines later should go through `json.writeString`.

### The C header

Every exported function's argument and result types, and every struct's size and offsets, are
already held against the library by `c_api_test.zig` through the header as `translate-c` reads
it. The new `W4A: every word and bit the header names` adds every enum value and record kind bit,
of which only one value per enum was checked before. The header was also compiled on its own:

```
clang -std=c99|c11|c17 -Wall -Wextra -Werror -Wpedantic -Wstrict-prototypes -Wmissing-prototypes \
  -Wconversion -Wsign-conversion -Wcast-qual -Wundef -Wshadow -fsyntax-only     -> clean
clang++ -std=c++17 -Wall -Wextra -Werror -Wpedantic                              -> clean
_Static_assert sizes: SiloStr 16, SiloBuf 16, SiloStatus 24, SiloAccepted 72,
  SiloOptI64 16, SiloOptU64 16, SiloOptU32 8, SiloFollow 56, enum 4             -> hold
```

`SiloOptI64` and `SiloOptU64` hold 7 bytes of padding after `present`, and `SiloFollow` 4 after
`kind` and 4 after `events`. Both sides lay them out the same way, and no reader reads them.

### The Swift client

Every `Decodable` of `Models.swift`, `Events.swift`, `RecordLine.swift` and `SiloError.swift` was
compared with its Zig type field by field (the table above). `JSONDecoder` reads `UInt64` and
`Int64` exactly, so no id or time loses precision. `JSONValue` keeps a record line's other fields
as written, with `Int64` first and then `UInt64`. The engine writes no float, so `Double` is never
reached. `WireModelTests`, `RecordLineCompatTests` and `ErrorCodeTests` decode answers a real
engine gave; their result is under "What was verified".

### The integers past 2^53

Times in nanoseconds since 1970 are about 1.76 × 10^18, past 2^53 (about 9 × 10^15). So are
`requested_awake_ns` after about 104 days awake, and any `u64` the protocol may hold. The engine
writes them as JSON numbers, which Zig and Swift read exactly. `jq` 1.7.1 on this Mac keeps them
when it prints or compares them, and rounds them in arithmetic:

```
$ echo '{"t":1764357641123456789}' | jq -c '.t, .t+0'
1764357641123456789
1764357641123456800
```

`jq` 1.6, which Ubuntu 22.04 ships, rounds them when it prints them too. A JavaScript reader
rounds them on parse. See "Plan challenges".

## The source check: 97 planted files, 0 missed

`reproducers-against-a21471548.patch` of Wave 3B adds 13 planted files. On a clean `a21471548`,
the check reports "97 planted files, 29 missed", reproduced here. Each miss is a planted file in
a zone where its rule holds. `source-check-97-planted-against-a21471548.patch` holds those 13
files, the changes to `check/source_check.zig`, and the change to `src/core/core.zig`. Applied to
a fresh checkout of `a21471548`:

```
source check: 50 files of src (15 core, 1 protocol, 7 loop, 2 recorder, 1 drivers, 2 client,
11 command, 1 receipts, 7 io, 2 program, 1 tests), 0 refused forms; 97 planted files, 0 missed;
0 rules without a planted file
every check runs: 23 modules, 22 run their tests, 0 of them reaching none; 60 files hold tests,
0 that nothing runs; 0 skips not listed; 0 tests inside a container; 0 links
```

What each change closes:

| Planted | What the check now reads |
|---|---|
| `print_or_log-std_renamed`, `io_import-std_renamed`, `direct_os_call-std_renamed` | `std` under any name the file gives it, and a name given to that name, as `std` (`std_names`) |
| `io_import-field_builtin`, `direct_os_call-field_builtin` | `@field(x, "name")` with the name written out, as `x.name`, for `std`, `sys` and every other access the check holds (`checkField`) |
| `direct_os_call-dynlib` | `std.DynLib` and `std.dynamic_library` as parts that reach the system |
| `direct_os_call-asm` | `asm` refused where `direct_os_call` or `io_import` holds |
| `panic-extra` | every function of `std.debug` whose name starts with `panic` |
| `tag_comparison-tag_name` | `eql` of `@tagName` or `@errorName` with a name written out. `eql` of a tag's name with another text is a lookup by name, as `text.zig:149` and `recorder.zig:724` do, and stays |
| `unchecked_cast-bytes_as_value` | `bytesAsValue`, `bytesAsSlice` and `bytesToValue` outside `checked.zig`. `asBytes`, which only gives a value's bytes, stays: the core wipes with it |
| `unchecked_cast-union` | an `extern` or `packed` union outside `checked.zig` |
| `silent_orelse_return-if_null` | `if (x == null) return;`, which is `orelse return;` |
| `silent_orelse_return-if_capture` | `if (find(...)) |row| { ... }` with no `else`, when it is the last statement of a function. Then the missing row leaves the function, as `orelse return;` does. The same `if` with more of the function after it is not refused |

The check's own tests grow by two: forms close to a refused one that must pass (an `else` that
says why a missing row is fine, a lookup with more to do after it, `== null` that returns an
error, `eql` of a tag's name with another text, `asBytes`, a plain union, an `extern` struct),
and `std` under another name and through `@field`, with `std.fs.path` and `std.Io.Writer`
reached that way allowed. All 20 tests of `check/source_check.zig` pass.

### `if (x == null) return;` in the core

Wave 3B found `core.zig:820` and called it intended. The new rule finds two more of the same
form, also intended:

- `core.zig:1024`: an observation about a computer the engine no longer holds;
- `core.zig:1045`: an observation about a port the engine no longer holds.

The check cannot tell these apart from the planted file: the plant is `core.zig:1045` with other
names. So the patch changes how the three are written, not what they do. Each puts the case where
the row is found in the `if`, and the case where it is missing in an `else` that says why nothing
changes:

```zig
.port_finished => |ref| if (state_mod.indexOf(&state.ports, ref.port)) |index| {
    ...
} else {
    // What a driver saw of a port the engine no longer holds changes nothing.
},
```

The `if` with `else` is the form `catch` already requires of a failure. It is narrower than Wave
3B's proposal, where `driverResult` returns whether it applied the result, and changes no
function's type. On the patched tree, `zig build sim` and `zig build sim-tiny` with 8 seeds of
20,000 steps held every law. The engine's tests on driver results, ports and links passed but
for `W3-P4`, which fails on `a21471548` with Wave 3B's patch whatever this change does.

`main` and `a21471548` have the same `src/core/`, `src/protocol/`, `src/command/` and
`src/client/`, so the change to `core.zig` applies to `main` as it is.

## Plan challenges

- **`record-queried-with-ordinary-tools`: numbers past 2^53.** The decision says the command's
  JSON lines are read with `jq` or a database. Every time in nanoseconds is past 2^53, which is
  as far as a double holds an integer exactly. `jq` 1.6 prints `1764357641123456800` for a
  checkpoint created at `…789`. `jq` 1.7.1 prints it right, and still rounds `.ended_ns -
  .started_ns`. A JavaScript reader rounds every one of them on parse. Proposed: every time the
  command prints also as RFC 3339 text, as record lines already write `time`. Or the decision
  says that the numbers are exact only to a reader that reads 64-bit integers. Ids stay small,
  since they count from 1.
- **The secret's name in an accepted call.** The C interface's `details_json` names it
  `secret_name`; the protocol and `silo --json` name it `name`. The app reads `secretName`. The
  two forms are deliberate (`c.zig`'s test pins the C one), but one value has two names in two
  places a program reads. Proposed: say in `mvp-api` which form a program reads, or name it
  `name` in both at the next version of the C interface's JSON.

## What was verified and what was not

- **Verified by a test or a run:**
  - W4A-J1 and W4A-C1 fail on the first commit and pass on the second.
  - The codec property passed over 252,000 decodes on `main`.
  - `zig build test-fuzz` passed with the stronger round trip on every corpus: 38 of 38 tests.
  - The header compiled under C99, C11, C17 and C++17, and its `_Static_assert` sizes held.
  - Every enum value and kind bit of the header matches the protocol (`W4A: every word and bit`).
  - On `a21471548` with Wave 3B's patch, the check reported 29 missed. With the patch of this
    report, on a fresh checkout, it reported 97 planted, 0 missed, and 0 refused in `src/`. All
    20 tests of `check/source_check.zig` passed.
  - `zig build sim` and `zig build sim-tiny` (8 seeds, 20,000 steps) held every law on the
    patched core.
  - `jq` 1.7.1's rounding.
  - The Swift decoding suites: see the final line of this list.
- **Read, not run:** the engine taking a destination path with a C1 or bidi control and writing
  to it (`server.zig:1569`); the Swift client's marshalling of every C call
  (`LiveSiloClient.swift`); the recorder's `kind` and source name being tag names in what ships;
  `jq` 1.6's output, from its documented use of doubles.
- **Not covered:** `LiveSiloClient` under concurrency, the app's views, `SecureSecretField` and
  `bundle-app.sh`, which Wave 3F holds; the full `tools/ci/check.sh`, which the orchestrator runs
  at merge; `zig build test-fuzz --fuzz`, which this Mac's Zig does not run.
- **Swift:** `swift test --filter "WireModelTests|RecordLineCompatTests|ErrorCodeTests"` on
  `main`, after `app/Scripts/build-engine-lib.sh`: 42 tests in 9 suites passed (`ErrorCodeTests`,
  `EventTests`, `HistoryIdTests`, `JSONValueTests`, `PathTests`, `ProjectionTests`,
  `ReadModelTests`, `RecordLineCompatTests`, `RecordLineTests`). No Swift file changes here.
