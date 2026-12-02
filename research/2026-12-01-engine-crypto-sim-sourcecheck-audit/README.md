# Engine audit: the record, the vault, the source check and the simulators, 1 December 2026

## Executive verdict

No simulator seed failed in 2,600 seeds of `sim`, 4,200 of `sim-tiny` and four long `loop-sim` runs, and the core's laws held on every input. The bugs are where the simulators never go. A secret's name can hold its own value in base64, and the engine writes it to the log. A value a library percent-encoded into a URL passes the vault. A record whose files were deleted while the engine was stopped is started again from the ring, and reads as whole. A FIFO in the data directory hangs the engine's start. The source check misses 18 ways of writing a refused form, a test declared inside a struct, and a `.zig` file that is a link. Three of the simulators' checks claim more than they exercise.

| Severity | Count | Findings |
|---|---|---|
| Critical | 0 | |
| High | 1 | P1 (a secret's name holds its value's base64, written to the log and the saved state) |
| Medium | 4 | P2 (percent-encoded value kept), P3 (record lost while stopped begins again), SC (18 source-check bypasses), T (tests that never run, and links the check never reads) |
| Low | 4 | P4 (FIFO hangs the start), L1 (`.new-*` files left by a crash, a copy of the seal key among them), L2 (a short value that its own placeholder holds makes record reads refused), L3 (segment names stop at 999,999) |
| Verifier blind spots | 5 | V1 to V5 |

- **Audited commit:** `4f4592326` (`audit/engine-persistence-verification`, equal to `main`).
- **Machine:** 16-core arm64 Mac, Darwin 25.5.0, Zig 0.17.1.
- **Scope:** `recorder/`, `loop/` (store, vault, data directory, runtime, record, inputs), `io/sys.zig`, `io/socket.zig`, `check/source_check.zig`, `sim/`, `test/fuzz_test.zig`. The CLI, the client's read path and the fixes of 30 November were audited by another agent at the same time and are not covered here.
- **Commits:** the first adds the reproducers and this report; the second fixes what is listed under "Fixed in follow-up commit". Every reproducer fails on the first and passes on the second.

### Fixed in follow-up commit

| Finding | Fix | Shown by |
|---|---|---|
| P1 | `guardSecrets` looks for every form the vault looks for (`secret_vault.Forms`), in the name and every host | `test-persistence`; `loop-sim`'s `addNamedByOwnBase64` |
| P2 | `redactObservation` drops and wipes a link whose URL, with its `%XX` escapes undone, and with `+` read as a space, still holds a value | `test-persistence`; `loop-sim`'s `link_requested_escaped` |
| P3 | `Recording.catchUp` stops the start with `RecordLinesLost` (`record_lines_lost`) when the engine's scope holds no line of an event older than the ring's oldest, or a computer of the state has no line and its `computer_added` left the ring | `test-persistence`, both scopes |
| P4 | `sys.open` opens without waiting and refuses anything but a regular file as `AccessDenied`, which `loadSealKey` names `insecure_permissions`; the descriptor it hands out waits again | `test-persistence`, on a real file system |
| SC | Each of the 18 forms is refused where its rule holds | `check-source`: 84 planted files, 0 missed, 0 refused forms in `src/` |
| T | A test inside a container and a `.zig` file that is a link fail the check; a file's own enums are tags when the tree is checked | the three tests in `check/source_check.zig` |
| V4 | The vault's test takes a value whose four base64 forms differ, and `loop-sim`'s URL holds all four | the planted vault without `standard_no_pad` now fails both |

`Vault.holdsValue`, which only the old guard called, is removed. L1, L2, L3 and the hardening items are not fixed: each needs a decision on its form, listed under "Plan challenges" or "Hardening recommendations".

## Confirmed bugs

### P1. High: a secret whose name is its own value in base64 is accepted, and the log and the saved state hold it

`inputs.guardSecrets` (`engine/src/loop/inputs.zig:47-68` at `4f4592326`) refuses a `secrets.add` whose name or hosts hold its value, but only as it is (`Vault.holdsValue`, a plain `indexOf`). Every other check of the engine looks for every form the vault knows: JSON-escaped, and base64 of both alphabets, padded or not. The vault does not know this value yet when the call is checked, so `refused()` does not catch it either.

A secret's name allows letters, digits, `-`, `_` and `.`, which is the URL-safe base64 alphabet without padding. So `secrets.add name=aHVudGVyMi10b2tlbg value=hunter2-token` is accepted. The name goes into the core's state, the slot of the log and the next saved state as it came. The record redacts it, since the vault holds the value by the time lines are written, but `engine/log` and `engine/state.*` keep it.

Reproducer, `engine/test/persistence_test.zig`, "a secret whose name holds the base64 of its own value is refused before it is written":

```
error: '...a secret whose name holds the base64 of its own value is refused before it is written' failed:
       accepted; the base64 of the value is in /data/engine/log
```

`loop-sim` did not catch it (V1). With the simulator's blind spot closed, it does:

```
seed 1: secret_never_written at step 115: a write holds a form of the value of npm: YWxwaGE5dGFpbHBpZWNl
```

Severity is high because it breaks `secret-never-written-down` ("never written to the record, a log or an event") with an ordinary call, and the value stays on disk in a form anyone decodes.

### P2. Medium: a value percent-encoded in a URL a program asked to open is kept, and written to the log, the state, an event and the record

`inputs.redactObservation` (`inputs.zig:250-274`) takes a secret's value out of a link's URL in the forms the vault knows. A library that puts a value in a query escapes every byte a URL reserves: an AWS secret key `wJalrXUtnFEMI/K7MDENG+bPxRfiCY=` becomes `wJalrXUtnFEMI%2FK7MDENG%2BbPxRfiCY%3D`. No form matches, so the URL is kept as it came. A browser undoes the escapes. This needs no hostile program, only a value with `/`, `+`, `=`, a space or `?`, which cloud keys and base64 tokens have.

Reproducer, "a value percent-encoded in a URL a program asked to open is never kept":

```
error: '...a value percent-encoded in a URL a program asked to open is never kept' failed:
       the percent-encoded value is in /data/engine/log; 2 links kept
```

With the simulator's new action (V2), the clean scripted history of `loop-sim` breaks:

```
the history with no fault breaks secret_never_written: a write holds a form of the value of github: TOP%22SECRET%5Ca%2B%2F-_~~~%3F%3F%3Falpha9
```

`secret-values` says a form the boundary does not look for, "such as reversed or hashed", is not covered. Percent-encoding is not in that class: it is what a library does on its own, and what the browser undoes.

### P3. Medium: a record whose files were taken away while the engine was stopped begins again from the ring, and reads as whole

`Scope.openWithSys` (`engine/src/recorder/recorder.zig:141-146`) makes a scope's directory when it is not there, and `Recording.catchUp` (`engine/src/loop/recording.zig:164-181`) writes the ring's events that a scope does not hold. Nothing compares what the record holds with what it should hold once the ring has turned over.

Delete `record/h<history>/engine/` while the engine is stopped, after more than 4,096 events: the start goes on, the engine's record begins at the ring's oldest event under number 1, and `record.verify` answers intact. Delete a computer's `c<id>/` after its first events left the ring: the start goes on, a query of its record answers an empty page, and its next event begins a new chain at number 1.

Reproducer, "a record that lost lines the ring no longer holds stops the start, never begins again empty":

```
engine: the start went on; the record now reads intact with 4096 lines, its first "source":{"engine_event":9,"history":"18bae5b30d
c1: the start went on; the record now reads damaged with 0 lines, its first no line
```

The recorder's own header says "A scope whose directory is not there is damage to a reader, never an empty record", and `losses-show` says a loss never looks whole. The engine itself breaks both on its next start.

### P4. Low: a FIFO in place of a file of the data directory hangs the engine's start

`sys.open` (`engine/src/io/sys.zig:55-98`) opens without `O_NONBLOCK` and does not look at what it opened. A FIFO at `engine/seal.key`, `engine/log`, `LAYOUT`, a scope's `head` or a segment makes `open(O_RDONLY)` wait for a writer, for ever. `checkPrivateFile` looks only after the open returns. The engine never says why it does not start. The data directory is 0700, so only the user's own processes can put one there.

Reproducer, "a file of the data directory that is not a regular file is refused at once, never waited on": a thread opens the FIFO's write end after 500 ms, so the test ends either way.

```
the start waited on the FIFO until a writer opened it, then said error.StateDamaged
```

### SC. Medium: 18 forms the source check is meant to refuse pass it

Each is a file in `engine/check/planted/`, named for its rule. On the first commit, `zig build check-source` reports `84 planted files, 76 missed` (a plant is checked in every zone its rule holds in).

| Plant | What passes | Why |
|---|---|---|
| `catch_empty-if_else` | `if (write()) \|_\| {} else \|_\| {}` | Only `catch` was read; an `if` on a failure swallows it the same way |
| `catch_wildcard-if_else` | `else \|err\| { _ = err; ... }` in the core | Same: the `else` of an `if` is a `catch` with no `switch` |
| `silent_orelse_return-block` | `orelse { return; }` | Only a bare `return` node was matched |
| `panic-debug` | `std.debug.panic(...)` | Only the builtin `@panic` was matched |
| `panic-trap` | `@trap()` | Not in the list; `@breakpoint` neither |
| `print_or_log-alias` | `const debug = std.debug; debug.print(...)` | `print` was refused only after a field access named `debug` |
| `inferred_error_set-anyerror` | `fn f() anyerror!u8` | Only `!T` was matched; `anyerror` names no failure either |
| `tag_comparison-as` | `@as(State, .running) == s` | `@as` hid the literal from `isTag` |
| `tag_comparison-const` | `const running: State = .running; s == running` | A constant that holds a tag was not a tag |
| `wrapping_arithmetic-overflow` | `@addWithOverflow(seq, 1)[0]` | The overflow builtins were not in the list |
| `saturating_arithmetic-lossy` | `std.math.lossyCast(u8, x)` | A saturating cast written as a call |
| `failure_as_zero-switch` | `parseInt(...) catch \|err\| switch (err) { ... => 0 }` | Only `catch 0` and `orelse 0` were matched |
| `direct_os_call-extern_builtin` | `@extern(*const fn ..., .{ .name = "unlink" })` | Only `extern fn` and `@cImport` were matched |
| `direct_os_call-alias` | `const os = io.sys; os.unlink(p)` | `sys` was recognized only by its name |
| `unchecked_cast-constcast` | `@constCast(x).* = 1` | Only four casts were listed |
| `unchecked_cast-ptrfromint` | `@ptrFromInt(addr)` | Same |
| `input_built_outside-bytes` | `std.mem.bytesToValue(input.Input, bytes)` | Only `std.mem.zeroes` was matched |
| `input_built_outside-alias` | `const In = input.Input; const in: In = undefined;` | `Input` was recognized only by its name |

Three of them reach the engine's own guarantees: `else |_| {}` and the overflow builtins defeat `core-forgets-no-case` and `tigerstyle-by-place` in the core, and `@extern` or another name for `sys` reaches the real machine from the loop, past `loop-sim`.

### T. Medium: tests that never run, and files the check never reads

- **A test inside a container runs only when a test names the container.** Measured with Zig 0.17.1: a file whose only other test passes reports "All 1 tests passed", and a `test` inside `const Helper = struct { ... }` never ran. `holdsTest` (`source_check.zig:1213`) and `checkTree` look only at the top of a file, so `every-check-runs` holds while the test is dead.
- **A `.zig` file of `src/` that is a link is never read.** `run` (`source_check.zig:980-981`) and `Files.readTree` (`:1104`) skip every entry that is not a regular file. The compiler follows the link and builds it.
- **A tag of an enum a file declares itself is not a tag when the tree is checked.** `run` gives each file the enums of the core and the protocol only (`:988`), while the planted files go through `checkSourceIn`, which adds the file's own (`:840-846`). `w == Which.a` in `loop/store.zig` passes the tree and is refused as a plant. The plants did not show the rule as the tree is checked.

Reproducers: three tests at the end of `check/source_check.zig`.

```
error: '...a tag of an enum a file declares is a tag in that file, as the check of the tree reads it' failed without output
error: '...a test inside a container is refused: it runs only when a test names the container' failed:
       src/core/state.zig: a test inside a container passed the check
error: '...a file of src reached through a link is refused, never skipped' failed without output
```

### L1. Low: a crash leaves `.new-*` files that nothing removes, a copy of the seal key among them

`Sys.writeFileAtomic` (`sys.zig:798-825`) writes `.new-<random>` beside its target and renames it. A crash between the two leaves the file, and no start removes it: the store removes only `engine/state.tmp`. The start rewrites `engine/log` and `engine/seal.key` this way every time, and recovery rewrites a whole segment of up to 64 MiB. So crashes leave copies of the log, of segments and of the seal key in `engine/` and the scopes. A copy of the seal key widens H of the 30 November audit. Found by reading; not reproduced.

### L2. Low: a value that its own placeholder holds makes every page of the record with a redacted line refused

A value such as `secret`, `silo` or `-` is accepted when no text of the state holds it. A URL that holds it is redacted to `silo-secret-<n>`, which still holds it. `textLeaks` in `server.zig` then refuses every page of the record holding that line with `not_allowed`. This is item 11 of the 30 November audit by another way. Found by reading; not reproduced.

### L3. Low: segment names stop at 999,999

`segmentName` writes `{d:0>6}`, and `segmentNumber` reads exactly six digits. Segment 1,000,000 is written as `1000000.silorec`, which no reader lists, and the next start fails as `Damaged`. At 64 MiB a segment, that is 64 TiB in one scope, so it is out of reach today. A smaller `segment_size_max` brings it closer.

## Verifier blind spots

### V1. `loop-sim` tied a value to the secret's name, so a value given under another name was never looked for

`seeWrite` (`engine/sim/loop_sim.zig:339-340`) and `Sink.applied` (`:569`) checked a value only while a secret named `github` or `npm` existed. P1 adds the value under another name, so no write of it was ever checked. The first commit keeps every secret id that took a value, under any name, and adds the scripted and random action `addNamedByOwnBase64`.

### V2. `loop-sim` never sent a percent-encoded value, and did not look for one

The first commit adds the action `link_requested_escaped`, in the scripted history and in 1% of random steps, and the percent-encoded form to the forms the check of writes looks for.

### V3. `loop-sim` never takes a file away while the engine is stopped

It crashes, cuts, zeroes and reorders writes, but no history deletes a scope, a head or a segment between two runs. P3 is out of its reach by construction. The reproducer in `test/persistence_test.zig` holds it instead.

### V4. Nothing checks the vault's unpadded standard base64

The vault's unit test (`secret_vault.zig:254-272`) says its value's base64 differs between the alphabets. It does not: `TOPSECRET_ALPHA_99?>` is `VE9QU0VDUkVUX0FMUEhBXzk5Pz4=` in both. `loop-sim`'s URL holds the standard form padded and the URL-safe form unpadded, and the padded form holds the unpadded one. Planted fault, not committed: the vault without `std.base64.standard_no_pad`.

```
vault without unpadded standard base64: loop-sim rc=0
  vault unit test rc=0
  fuzz corpus of the vault rc=0
```

Every check passed. A program that writes the value in unpadded standard base64 would get it past the vault.

With the second commit, the same planted fault fails both:

```
planted: loop-sim rc=1
the history with no fault breaks secret_never_written: a write holds a form of the value of github: VE9QIlNFQ1JFVFxhKy8tX35+fj8/P2FscGhhOQ
planted: vault test rc=1
error: 'secret_vault.test.a value in base64 of every alphabet, padded or not, is found and redacted' failed without output
```

### V5. A violation in `loop-sim`'s clean scripted history said only `error: Stopped`

`cleanCalls` (`loop_sim.zig:1251`) ran the history with `try w.run(action)`, so the error left before the violation was printed. The first commit stops the history and prints the property, as the output of P2 above shows.

## What was run

All of it on `4f4592326` or on the first commit, which changes no engine code.

| Command | Result |
|---|---|
| `sim <first> 250 50000`, first = 20001, 20251, 20501, 20751 | 4/4 exit 0; 1,000 seeds, 35,734,190 inputs, every law held |
| `sim-tiny`, the same seeds | 4/4 exit 0; 1,000 seeds, 27,728,411 inputs |
| `sim <first> 400 120000`, first = 40001, 40401, 40801, 41201 | 4/4 exit 0; 1,600 seeds, 137,323,945 inputs |
| `sim-tiny <first> 800 120000`, first = 50001, 50801, 51601, 52401 | 4/4 exit 0; 3,200 seeds, 212,959,920 inputs |
| `loop-sim 30001 24 4000 1`, `31001 24 4000 3`, `32001 8 20000 7`, `33001 200 2000 97` | 4/4 exit 0; 17,109 runs, 15,813 faults struck, 2,247,843 actions, 1,560,186 inputs acknowledged, 185,690 crashes |
| `zig build test-fuzz --fuzz=20M` on a copy of `4f4592326` | 21,323,542 runs over every target, 24,502 inputs kept, no failure, no crash file; stopped by me after 75 minutes (see "Fuzzing") |
| `zig build check-source` on the first commit | fails: 84 planted files, 76 missed |
| `zig build test-persistence` on the first commit | 0 of 4 pass |
| `zig build loop-sim -Dseeds=4` on the first commit | fails: `secret_never_written` |

Simulator totals: 4,800 seeds of the core's two simulators, 413,746,466 inputs, no law broken. Every seed is new: the 30 November audit ran seeds 1 to 200.

### Fuzzing

The fuzzer ran every target of `test/fuzz_test.zig` on a copy of `4f4592326` made with `git archive`, with its own cache, for 75 minutes beside the sweeps. Its coverage file read 21,323,542 runs, 24,502 inputs kept for new coverage and 27,581 instrumented program counters. No target failed and no crash input was saved. `--fuzz=20M` did not stop at 20 million runs, so I stopped it; the limit is not a total over the targets.

The targets already cover the formats this audit attacked: the saved state and the log's slots replayed, a segment's header, frames and lines, a scope's head, a scope opened, verified and queried over any bytes, and the vault's redaction. No new target was needed. The bugs found here are in what the engine accepts as valid, which fuzzing for crashes does not judge.

### On the second commit

| Command | Result |
|---|---|
| `zig build test --summary all -Drerun=true` | 52/52 steps, 22 test steps each ran tests, 461 of 462 passed, 1 skipped (the record fixture's writer, listed on purpose) |
| `zig build check-source` | 84 planted files, 0 missed; 0 refused forms in `src/`; 0 tests inside a container; 0 links |
| `zig build sim`, `zig build sim-tiny` (16 seeds, 20,000 steps) | exit 0 |
| `zig build loop-sim` (`1 4 2000 1`, what CI runs) | exit 0 |
| `loop-sim 60001 24 4000 1`, `61001 200 2000 97`, `62001 40 4000 113` | 3/3 exit 0; 12,177 runs, 10,845 faults struck, 1,843,891 actions, 1,230,035 inputs acknowledged, 153,552 crashes. No crash history trips `record_lines_lost` |
| `loop-sim 63001 12 20000 7` | stopped by me after 67 minutes with no output; not counted |
| Each fix taken out again, one at a time | P1 and P2: `loop-sim` breaks `secret_never_written`; V4: `loop-sim` and the vault's test fail |

## Reviewed and found sound

- **The chain of the record, while its `head` file stays.** Cutting a segment's tail, deleting or swapping a segment, a segment of another scope, a line changed or reordered, a time out of range, and a head that names another line are all refused by `verify`, `query` and the start. A torn frame is cut only after the head and only in the last segment. JSON field order and whitespace cannot matter: each line's hash covers its bytes. With the `head` file taken away too, a cut record reads whole: that is P3, and hardening item 2.
- **Socket authentication.** The engine reads the peer's user from the kernel (`getpeereid`, `SO_PEERCRED`) before it reads a byte, and `run/` is 0700, so the window between `bind` and `chmod` of the socket is closed to other users.
- **The vault's redaction of overlapping values.** A value inside another, one starting inside another's match, and a value that overlaps itself are each taken out whole, as the vault's tests and fuzz target show.
- **The store.** A cut slot, a damaged save, a save with no log, a log taken away and a save renamed over its twin all stop the start by name or replay correctly, as the store's sweeps show.

## Hardening recommendations

1. **Bind a line to its history.** A segment of `c1/` copied from one history's directory into another's verifies, since neither the segment's header nor the chain names the history. Put the history in the segment header in the record's next format.
2. **The chain detects damage, not a writer.** It is SHA-256 with no key. A process of the user can rewrite a scope and its `head` consistently, and after a start nothing shows it. The fix of P3 catches a scope taken away, not one cut and re-sealed. If the record is to show tampering by the user's own processes, the head needs a key the data directory does not hold, as H already asks of the seal key.
3. **Remove `.new-*` files at the start** (L1), in `engine/` and in every scope, before anything is read.
4. **A value is passed by value.** `Runtime.fromDriver` takes the program's word as `raw_in: input.Raw` and redacts a copy, so the bytes of the URL as the program sent it stay where the caller had them. Take it by pointer and wipe it, as `inputs.wipeAndDrop` does for a dropped URL.
5. **Refuse a value that a placeholder holds** (L2), or leave placeholders out when a page is checked for a leak.

## Plan challenges

- **`secret-values`.** It lists what is removed from host replies: the value as it is, in base64, or as a run of 12 or more of its characters. The engine's own redaction of URLs does not take the run of 12 characters, and nothing says which forms the engine looks for in what a program sends. The second commit drops a link whose URL holds a value once its `%XX` escapes are undone, rather than replace the value, which would need a map from decoded bytes back to escaped ones. The decision should name the forms the engine takes out, and say whether such a link is dropped or redacted.
- **`losses-show` and the record's own files.** The second commit makes a start that finds lines lost stop with `record_lines_lost`, as `record_ahead_of_engine` already does. `losses-show` is about sources that lose facts; it does not say what the engine does when its own record lost lines. Stopping protects the record's promise but leaves a user who deleted a scope to free space with an engine that does not start. A gap line, written once and then carried on from, may be the better answer. Either way, a way to go on needs to exist and be named.
- **`tigerstyle-by-place` in the core.** The source check still lets through `x.?`, which is `x orelse unreachable` written short, and `<<` on runtime values, which drops high bits as `*%` would. Both have uses in the core today. If they stay, the rule should say why they differ from `unreachable` and `*%`; otherwise the check should refuse them outside `checked.zig`.

## What was verified and what was not

- **Verified by a test or a run:** P1, P2, P3, P4, every SC plant and the three T cases fail on the first commit and pass on the second. V1, V2 and V5 are shown by `loop-sim`'s output on the first commit. V4 is shown by the planted fault above.
- **Not reproduced:** L1, L2 and L3 were found by reading.
- **Not covered:** the CLI and the client (another agent's audit), the drivers, receipts and the C library. P4 is the only finding that ran on a real file system; the others ran on the simulated machine.
