# The engine's six hardening branches of 1 December on one branch, and Waves 4A and 4C checked again

Agent, 2 December 2026, on polarzero's Mac (arm64, Darwin 25.5.0, Zig 0.17.1). Branch
`chore/unify-engine-hardening`, from `main` at `2b847a3b7`.

This branch puts the engine fixes of six audit branches, and the four patches their reports
hold, on `main` in four commits, one per topic. The reports themselves stay on their branches.
Before that, Wave 4A (`audit/wire-abi-codec`, `af7d970d7`) and Wave 4C
(`audit/sys-simsys-driver-w3-2`, `8aca24e38`) were attacked again.

## Verdict

Every fix of Waves 4A and 4C does what its report says, on the combined tree too. Two problems
came out of the work:

- **Wave 4A's source check still lets three forms through.** With its patch the check reports 97
  planted files and 0 missed, but a directory of `src/` that is a link is still not read: Wave
  3B's T for directories, which the patch does not touch. Two near forms also pass: `@field` with
  a name built at compile time, and a tag's name compared with `startsWith`. All three are now
  refused, each with a planted file: 100 planted files, 0 missed.
- **Wave 4C's test of W4C-1 fails once Track 6 is in.** Track 6's fix of P4 makes `sys.open`
  refuse anything that is not a regular file, and the test opened `/dev/null` with it. The fix of
  W4C-1 calls the system's `open` itself and is not affected. The test now opens a regular file.

The four commits, in `engine/` only:

| Commit | Topic | From |
|---|---|---|
| `6a2b81beb` | `silo`'s command, its secret input, host validation and its JSON lines | Track 3 CLI-AUDIT-1 to 4 (`ae3df11df`), Wave 2B's `after-ae3df11df.patch` (W2B-1), Wave 4A's W4A-J1 |
| `d242a650c` | The client, the C interface and the server's socket | Wave 2B's W2B-2 to 5 (`f1b610751`), Wave 4C's `w3-2-connecting-follower-against-f1b610751.patch`, Wave 4A's W4A-C1 and its checks of the wire |
| `cffbedc1b` | The vault, the record, the data directory, the process's start and the mock driver | Track 6's P1 to P4 and V1, V2, V4, V5 (`a21471548`), Wave 3B's `escape-levels-against-a21471548.patch` and its two W3-P2 tests, Wave 3B's L1 (`27d5581aa`), Wave 4C's W4C-1 and W4C-3 |
| `a16795fc8` | The source check, with 100 planted files | Track 6's SC and T, Wave 4A's `source-check-97-planted-against-a21471548.patch` (Wave 3B's 13 forms and the three `else` in `core.zig`), and the three forms below |

Each commit builds and passes `zig build check-source test` on its own.

## Wave 4C, checked again

### W4C-1: descriptors 0, 1 and 2

`sys.openStandardFds()` walks 0, 1 and 2 in order and opens `/dev/null` on each one that is
closed. Every lower number is open by then, so `open` returns the one it wants. Each case the
brief named was run in a child process, which closes the descriptors, hardens itself as `main`
does, and opens a regular file:

| Closed at start | The file took | What happened |
|---|---|---|
| 0 alone | a number above 2 | 0 is `/dev/null` |
| 1 alone, 2 alone, 1 and 2, all three | a number above 2 | each closed one is `/dev/null` |
| none | the number it took before hardening | nothing was opened: no descriptor leaks |
| 1 and 2, with `RLIMIT_NOFILE` at 1, so `/dev/null` cannot be opened | — | `hardenProcess` returns `OpenFailed`; `main` then stops with exit 1 |

With the call to `openStandardFds` taken out, the same test fails at its first case: `closed { 0
}: … 102`, descriptor 0 still closed after hardening. These cases are now the W4C-1 test in
`main_engine.zig`. When `/dev/null` cannot be opened, `main` writes its message to descriptor 2,
which may be closed. Read in the code: `say` ignores a write that fails, and `main` still returns
1.

### W4C-3: the mock driver's lock

`observe` now holds the driver's lock while it puts the observation in the sink. A deadlock would
need some code that holds the sink's lock and then takes the driver's. None does:

- `Sink.complete`, `Sink.observe` and `Sink.take` take only the sink's lock and call nothing of a
  driver;
- the sink's wake is a pipe set non-blocking, so `signal` never waits while both locks are held;
- the loop takes from the sink and calls `issue` one after the other, never with the sink's lock
  held.

The order is the driver's lock, then the sink's, in `issue`, `release` and `observe`.

### W3-2 with Wave 2B's W2B-3 and W2B-5

In `followerOf`, the follower is made, then listed in its entry under `g.mutex`, then connected,
then taken out of the list under `g.mutex`, and only then closed or kept. Each moment a close or
`silo_client_deinit` can come:

| The stop comes | What happens |
|---|---|
| after `Follower.create`, before the follower is listed | the listing sees `closed` under the same lock, closes the follower and returns `SILO_HANDLE_CLOSED` |
| after it is listed, before `connect` starts | `interrupt` sets the connection's `cancelled`, which `Conn.open` reads before and after its `connect`: it returns at once |
| while `connect` waits for the engine | `interrupt` shuts the socket down: the read fails at once |
| while `connect` returns an error | the follower leaves the list before it is closed, so `interrupt` never reaches a freed follower |
| after it connected, before it is kept | the last check, under `g.mutex`, sees `closed` and closes it |

The call holds its entry the whole time, so `destroyEntry`'s assertion that no follower is still
listed holds. Locks are taken in one order everywhere: the entry's `wait_mutex`, its
`follow_mutex`, `g.mutex`, then a connection's `fd_mutex`. W3-2's test passes on the combined tree, beside W2B-3's and W2B-5's.

One thing seen, not changed. A call that finishes while `silo_client_deinit` runs cannot make a
buffer (W2B-5), and says `SILO_OUT_OF_MEMORY`. A `silo_secrets_add` the engine accepted, or a
read it answered, can report that. The header promises only "a failure with no message", and
the app is stopping when it calls `deinit`, so no test was written. A distinct failure for "the
library is stopping" would say it better.

## Wave 4A, checked again

- **W4A-J1 holds.** In `command/`, only constant words still go through `std.json`'s own writer:
  the kind of a line, `silo --version`'s fields and the schema `silo --llms` prints. Every string
  that comes from the engine or from the user goes through `json.writeString`.
- **W4A-C1 holds.** All 21 calls that take a `SiloAccepted` clear it before any return: the nine
  of the fix with `clearAccepted`, the rest through `mutate` or `computerCall`. Every call that
  takes a `SiloBuf` or a `SiloFollow` also clears it first.
- **The three `else` in `core.zig` change nothing.** Nothing follows the `switch` in
  `observation`, or the `if` in `driverResult`, so an `else` with no statement does what the old
  `return;` did. `sim` and `sim-tiny` hold every law on the combined tree.
- **The 97-file source check passes the combined tree:** 0 refused forms in the 50 files of
  `src/`. Every line of the six branches meets every rule.

### Three forms the 97-file check still let through

Each was first written as a file under `src/` and run through `zig build check-source`. It passed
there, and is now a planted file the check must refuse:

| Form | Passed in | Planted as |
|---|---|---|
| `src/core/linked`, a link to a directory holding `return @truncate(x);` | the check walked past it: "50 files … 0 refused forms … 0 links". The compiler builds what a file imports through it | the check's own test, "a directory of src or of the tests reached through a link is refused, never skipped": a link in `src/core/` and one in `test/` |
| `@field(std, "deb" ++ "ug").print(...)` and `@field(std, "pos" ++ "ix").unlink(...)` | core, protocol and command for the print; loop and recorder for `posix` | `print_or_log-field_computed.zig`, `direct_os_call-field_computed.zig` |
| `std.mem.startsWith(u8, @tagName(s), "run")` | the seven zones where tags may not be compared | `tag_comparison-tag_prefix.zig` |

Wave 4A's check reports "100 planted files, 12 missed" against the three new plants; this
branch's reports 0 missed. What changed in `check/source_check.zig`:

- both walkers, of `src/` and of the test tree, handle a link before they look at the name, so a
  linked directory is refused in `src/` and counted as a link in `test/`, `sim/` and `check/`;
- `@field` on `std`, `sys` or `std.debug` with a name that is not a string literal is held to
  `print_or_log`, `io_import` and `direct_os_call`: the check cannot read which part it reaches.
  `@field(value, name)` on a value stays allowed, as `json.zig` and `api.zig` use it;
- a tag's name compared with a text written out is refused through `eql`, `eqlIgnoreCase`,
  `startsWith`, `endsWith`, `indexOf`, `lastIndexOf`, `containsAtLeast`, `order` and their
  case-insensitive forms.

The check's test of forms that must pass now also holds `@field(r, f)` on a value and
`startsWith` on a text that is not a tag's name.

## What was done to put the branches together

| Step | Result |
|---|---|
| Track 3's engine diff, then `after-ae3df11df.patch`, then `jsonl.zig` and its test from Wave 4A | applied with no conflict |
| Wave 2B's engine diff, then the W3-2 patch, then Wave 4A's `c.zig`, `c_api_test.zig` and `fuzz_test.zig` | applied with no conflict. Track 3 and Wave 2B change different lines of `Client.send` |
| Track 6's engine diff without `check/`, the escape patch, L1, Wave 4C | applied with no conflict. W4C-1's test then failed: see the verdict. It now opens a regular file in a private directory of its own |
| Wave 3B's reproducers patch | only its two W3-P2 tests were taken. Its W3-P3, W3-P4 and W3-B64 tests fail until a design choice is made, so they stay on Wave 3B's branch. The comment above the two tests now says what they check |
| Track 6's `check/`, then `source-check-97-planted-against-a21471548.patch` | applied with no conflict: 97 planted files, 0 missed, 0 refused in `src/` |
| The three forms above | 100 planted files, 0 missed |

Left out on purpose: the reports and patches of the six branches, Track 6's wording change to
`guides/engineering.md`, and Wave 4C's `deferred/lock_removed_test.zig`, which fails until W4C-2
is decided.

## Results on the final tree

In `engine/`:

| Command | Result |
|---|---|
| `zig build check-source -Drerun=true` | "50 files of src …, 0 refused forms; 100 planted files, 0 missed; 0 rules without a planted file". "23 modules, 22 run their tests; 60 files hold tests, 0 that nothing runs; 0 skips not listed; 0 tests inside a container; 0 links" |
| `zig build test --summary all -Drerun=true` | 56/56 steps, 484 of 485 tests passed, 1 skipped: the skip the check lists |
| the reproducers of all six branches, by name | 46 of 46 passed |
| `zig build sim -Dseeds=16 -Dsteps=20000` | every law held over 229,527 inputs |
| `zig build sim-tiny -Dseeds=16 -Dsteps=20000` | every law held over 177,593 inputs |
| `zig build loop-sim -Dseeds=8` | exit 0: 10,698 runs, 10,674 faults struck, 17,346 crashes, 445,566 inputs acknowledged |
| `clang -std=c99`, `c11`, `c17` with `-Wall -Wextra -Werror -Wpedantic -Wconversion -Wsign-conversion -Wshadow` and more, and `clang++ -std=c++17 -Wall -Wextra -Werror -Wpedantic`, on `include/silo_client.h` | clean |

Against the app: `app/Scripts/build-engine-lib.sh safe`, then `zig build e2e-engine --prefix
../app/.zig-out`, then `swift test --filter "SiloClientTests|SiloE2ETests"` twice. Each run: 83
tests in 19 suites passed, none skipped. Among the suites were `FFI`, `Library`, `LiveEngine`,
`RealEngine`, `Regressions` and `SiloE2ETests`.

While the tests run, the check's tests of links print each link they find on standard error, and
`zig build` shows that output under "failed command". The step and its tests pass.

## Still open, not on this branch

| Id | Why |
|---|---|
| W3-P3: a computer's record cut short while the engine was stopped starts again whole | needs a design choice (Wave 3B) |
| W3-P4: a socket at the seal key's place is `read_failed`, not `insecure_permissions` | the reproducer only |
| W3-B64: a value inside a larger base64 text is not found | a plan challenge (Wave 3B) |
| W4C-2: a second engine runs once `engine/lock` is removed | a design choice (Wave 4C) |
| W4C-4: a signal during start kills the engine | read in the code only (Wave 4C) |
| `report-never-stored-as-fact` | changes the record's line format (Wave 3B) |

## A challenge to how the check is built

`check-must-catch-a-fault` is kept: each refused form has a planted file. The check lists what
the core may not reach in `std`, and each audit found more ways to reach it: 66 planted files on
`main`, 84 with Track 6, 97 with Wave 4A, 100 here. One case: `@field(std, "deb" ++ "ug")`
passed every one of the 97 files. In place of the list of refused parts, the core could have a
list of the parts of `std` it may use (`mem`, `math`, `meta`, `crypto` and a few more). Any
other access would be refused, and so would any access whose name the check cannot read. A new
way around the check would then fail by default.

## What was verified and what was not

- **Verified by a run:** each row of "Results on the final tree". W4C-1's six cases and its
  failure path. The new W4C-1 test fails with the fix taken out. The three new forms pass Wave
  4A's check and are refused by this one. Each commit passes `zig build check-source test` on
  its own.
- **Read, not run:** W4C-3's lock order. W3-2's interleavings, beyond the two its test drives.
  A finished call reporting `SILO_OUT_OF_MEMORY` while the library stops. The equivalence of the
  three `else` in `core.zig`, beyond what the simulators show.
- **Not run:** the full `tools/ci/check.sh`, which runs at merge; Linux.
