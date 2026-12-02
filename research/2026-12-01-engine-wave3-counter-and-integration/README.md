# Engine, wave 3: the persistence audit's fixes attacked, the three engine branches merged, 1 December 2026

## Executive verdict

The three engine branches of 1 December merge into `main` in sequence. The only conflict is the
row each adds to `research/README.md`. The merged tree passes the source check with its 84 planted
files, every test, both simulators of the core and `loop-sim`.

Track 6's fixes (`a21471548`, branch `audit/engine-persistence-verification`) do what they claim
for every case its report names. Three of them can still be got around:

- **P2:** a value escaped twice, as a URL nested in another URL's query holds it, is kept and
  written to the log. A four-line change fixes it (`escape-levels-against-a21471548.patch`).
- **P3:** a computer's record that lost its last segment and its `head` while the engine was
  stopped starts again and reads intact, 4 lines short.
- **SC and T:** 13 more forms pass the source check, and a directory of `src/` that is a link
  is skipped. Five of the forms are ones an author writes by mistake.

The vault on `main` also misses a value inside a larger base64 text, as HTTP Basic credentials
hold it.

On `main`, L1 is reproduced and fixed. A stop between a file written whole and its rename left a
copy of the seal key in `engine/`, and a copy of a scope's `head`. No start removed them. Now
each start does.

`report-never-stored-as-fact` holds on `main` today only because nothing but the engine's own
events writes to the record. The recorder's type accepts a line a probe told as a fact.
Enforcing it changes the record's line format, so it waits for the owner.

`core.zig:820` (`if (found == null) return;`, cited as 819 by the plan audit) is intended: a
driver's result for an operation no longer under way changes nothing. It is also the refused
`orelse return;` written another way, and the source check still lets it through.

| Severity | Finding | Where | State |
|---|---|---|---|
| Medium | W3-P2a: a value escaped twice is kept | Track 6's fix of P2 | reproducer and fix as patches against `a21471548` |
| Medium | W3-P3: a computer's record cut short starts again and reads whole | Track 6's fix of P3 | reproducer as a patch against `a21471548`; needs a design choice |
| Medium | W3-SC: 13 forms the source check misses, and a linked directory it skips | Track 6's fix of SC and T | 13 planted files as a patch against `a21471548` |
| Low | W3-B64: a value inside a larger base64 text is not found by the vault | `main` and Track 6 | reproducer as a patch against `a21471548`; plan challenge |
| Low | L1: a stop leaves copies of the seal key and of record files | `main` | **fixed on this branch** |
| Low | W3-P4: a socket where a file goes is refused as `read_failed`, not `insecure_permissions` | Track 6's fix of P4 | reproducer only |
| No bug today | `report-never-stored-as-fact`: the type allows a probe's line as a fact, and nothing that ships writes one | `main` | reproducer as a patch against `main`; plan challenge |

- **Branch:** `audit/engine-wave3b-counter-audit`, from `main` at `d83c1a5c0`.
- **Machine:** arm64 Mac, Darwin 25.5.0, Zig 0.17.1.
- **Commits:** the first adds the reproducer of L1 and this report; the second fixes L1. The L1
  reproducer fails on the first and passes on the second.

### Fixed in follow-up commit

| Finding | Fix | Shown by |
|---|---|---|
| L1 | `Sys.removeNewFiles` removes from a directory every file named as `writeFileAtomic` names its new file: `.new-` and 1 to 16 lower-case hex digits. `Runtime.open` calls it on the data directory and on `engine/`, through `datadir.removeNewFiles`, once the lock is held and before the seal key is read. `Scope.openWithSys` calls it on the scope's directory before the scope is read. The removals are not flushed: one a crash undoes is removed by the next start | the reproducer in `loop/runtime.zig`; a test in `io/sim_sys.zig` that only such names go |

Not swept: the scopes of an earlier history, which the engine never opens again, and the
folders an export writes to, which are outside the data directory.

## The three engine branches, merged

The trial ran in a throwaway clone. Each step started from the result of the one before:

| Step | Result |
|---|---|
| `main` at `d83c1a5c0` | |
| merge `audit/silo-cli-hardening` (`ae3df11df`) | clean |
| merge `audit/wave2b-security-resilience` (`f1b610751`) | clean. Both branches change `Client.send` in `client/client.zig`, in different lines, and git joins them: a reconnect that fails after a try wrote the call whole is `OutcomeUnknown` in both |
| `git apply` of `after-ae3df11df.patch` from Wave 2B's folder | applies cleanly to `command/command.zig` and `test/command_test.zig` |
| merge `audit/engine-persistence-verification` (`a21471548`) | one conflict: `research/README.md`, where both Wave 1's and Track 6's rows are added after the same line. Keeping both rows resolves it. No file of `engine/` conflicts |

On the merged tree, in `engine/`:

| Command | Result |
|---|---|
| `zig build check-source --summary all` | passes. "50 files of src, 0 refused forms; 84 planted files, 0 missed; 0 rules without a planted file". "23 modules, 22 run their tests; 60 files hold tests, 0 that nothing runs; 0 tests inside a container; 0 links". So no Zig line of Track 3 or Wave 2B breaks any of Track 6's 18 new rules |
| `zig build test --summary all` | 52/52 steps, 470 of 471 tests passed, 1 skipped (the record fixture's writer, skipped on purpose) |
| `zig build sim -Dseeds=8 -Dsteps=20000` | every law held over 114,180 inputs |
| `zig build sim-tiny -Dseeds=8 -Dsteps=20000` | every law held over 88,508 inputs |
| `zig build loop-sim -Dseeds=4` | exit 0: 10,653 runs, 10,629 faults struck, 17,280 crashes |

So the three branches can be merged in this order: Wave 1, Wave 2B, Wave 2B's patch, Track 6.
Each `research/README.md` row conflict is resolved by keeping both rows. This branch adds a fourth
row at the same place, and conflicts the same way.

This branch's fix of L1 changes `io/sys.zig`, which Track 6 changes too, in another function.
Applied onto the merged tree with `git apply --3way`, it changes five files of `engine/` with no
conflict:

| Command, on the merged tree with this branch | Result |
|---|---|
| `zig build check-source --summary all` | passes: 0 refused forms in `src/`, 84 planted files, 0 missed. The fix meets Track 6's 18 new rules |
| `zig build test --summary all -Drerun=true` | 52/52 steps, 472 of 473 tests passed, 1 skipped: the 470 above and this branch's 2 |
| `zig build test-persistence --summary all` | passes: Track 6's `record_lines_lost` check holds with the new files removed first |
| `zig build loop-sim -Dseeds=4` | exit 0: 10,698 runs, 10,674 faults struck, 17,346 crashes |

## On the second commit

In `engine/`, on this branch:

| Command | Result |
|---|---|
| `zig build test -Dtest-filter="a stop between a file written whole"` | fails on the first commit (2 copies left), passes on the second |
| `zig build check-source --summary all` | 0 refused forms; 66 planted files, 0 missed |
| `zig build test --summary all -Drerun=true` | 50/50 steps, 456 of 457 tests passed, 1 skipped as before. Among them `test/oom_test.zig`, which fails in turn the new allocation of `Scope.openWithSys` |
| `zig build sim -Dseeds=8 -Dsteps=20000` | every law held over 114,180 inputs |
| `zig build sim-tiny -Dseeds=8 -Dsteps=20000` | every law held over 88,508 inputs |
| `zig build loop-sim -Dseeds=4` | exit 0: 10,698 runs, 10,674 faults struck, 17,345 crashes |

## Track 6's fixes, attacked

The attacks ran on a copy of `a21471548`, as tests added to its `test/persistence_test.zig`
and files added to its `check/planted/`. `reproducers-against-a21471548.patch` holds them all.
Applied to a clean `a21471548`, `zig build check-source` reports "97 planted files, 29 missed",
and `zig build test-persistence -Dtest-filter=W3` fails 4 of its 5 tests.

| Fix | Tried | Holds? |
|---|---|---|
| P1, `guardSecrets` | A secret's name allows only letters, digits, `_`, `-` and `.`, and a host only lower-case letters, digits, `-` and `.` (`input.zig:295`, `:341`). So a name or a host can hold no `%`, no `\` and no `+` or `/`: the percent-encoded, JSON-escaped and standard base64 forms cannot be written there. Every form that can (the value, its URL-safe base64, padded or not) is checked. Read, not run: a name holding the value in hex, or half the value in the name and half in a host, is accepted. Neither is a form `secret-values` names | Yes |
| P2, percent-encoded links | Hex digits of either case or mixed, `%ZZ` right before the value, one byte escaped and the rest as it is, `+` as a space, the value's base64 escaped, every byte escaped: each dropped, or kept with the value replaced by its placeholder. The value escaped twice (`%252F`): **kept** (W3-P2a). The value in base64 inside a larger base64 text: **kept** (W3-B64, not a gap of this fix) | No: W3-P2a |
| P3, `record_lines_lost` | False negative: a computer's scope that lost its last segment and its `head`, after its lines left the ring: **the start goes on** (W3-P3). A middle segment or the first segment taken: `Damaged`, from the recorder's own numbering. The engine's scope cut short past the ring: `record_lines_lost`, by the check's first test. False positive: none found. A fresh start returns before the check (`ring.last == 0`). A new history starts with no computer (`State.init` empties the table), so no computer of the state lacks its `computer_added` line in the new history's scopes. `loop-sim` on the merged tree crashed the engine 17,280 times, and never tripped it | No: W3-P3 |
| P4, files that are not regular | A dangling link and a directory at `engine/seal.key`: `insecure_permissions` at once. A Unix socket: `read_failed` at once, since `open` itself fails on a socket before the new check looks (W3-P4). Nothing waits | Yes; the name differs for a socket |
| SC, 18 forms | 13 more forms pass (table below). `@import("root")` in the core is refused | No: W3-SC |
| T | A test inside a struct that a function returns is refused. A `src/` directory that is a link is skipped: the check read 51 files with a linked directory holding a `@truncate` in `src/core/`, said "0 links", and passed it | No for directories |
| V1 | `loop-sim` keeps every secret id that took a value, under any name (read) | Yes |
| V2 | `link_requested_escaped` escapes the value once. W3-P2a is out of its reach | Yes, for what it claims |
| V3 | Still open: no history of `loop-sim` takes a file away while the engine is stopped. W3-P3 is out of its reach | Not addressed by Track 6, as its report says |
| V4 | The vault's test value's four base64 forms differ, and the test asserts it (read) | Yes |
| V5 | A violation in the scripted history is printed by its property (read) | Yes |

### W3-P2a. Medium: a value escaped twice in a URL is kept, and written to the log

A sign-in page takes the URL to go back to in its query, escaped. When that URL itself holds the
value escaped, the value's `/` becomes `%2F`, then `%252F`. `escapedHoldsValue` undoes one level,
which leaves `%2F`, and finds no form.

```
https://login.example.com/?continue=https%3A%2F%2Fapp.example.com%2Fcb%3Fkey%3DwJalrXUtnFEMI%252FK7MDENG%252BbPxRfiCY%253D
```

```
error: 'persistence_test.test.W3-P2: a value escaped twice, as a URL nested in a query holds it, is never kept' failed:
       the value escaped twice is in /data/engine/log; 1 links kept
```

`escape-levels-against-a21471548.patch` undoes the escapes again, up to four levels, until a pass
changes nothing. With it, this test passes, the rest of `test-persistence` passes as before but
for W3-B64, W3-P3 and W3-P4, `zig build test-loop-sim` passes, and the `inputs` tests pass.

### W3-P3. Medium: a computer's record cut short while the engine was stopped starts again, and reads whole

Track 6's check looks at a computer's scope only when it holds no line at all. A scope that
still holds lines but lost its last ones is not looked at. In the test, `main` writes 184 lines
over several segments of 4 KiB, then the ring turns over with events of no computer. While the
engine is stopped, the scope's last segment and its `head` go, as a restore of the scope from an
older copy leaves it.

```
error: 'persistence_test.test.W3-P3: a computer's record cut short, its last segment and head taken, stops the start' failed:
       the start went on; c1 held 184 lines and now reads intact with 180
```

The engine cannot see this from the ring alone: it needs to know the last event of each
computer. The state could keep it in each computer's row, which changes the saved state's
format. The start could also read it from the engine's own scope, which holds every event. Both
are a design choice, so this is not fixed here.

### W3-SC. Medium: 13 forms the source check misses

Each is a planted file of `reproducers-against-a21471548.patch`, named for its rule.

| Plant | What passes | Zones | Written by mistake? |
|---|---|---|---|
| `tag_comparison-tag_name` | `std.mem.eql(u8, @tagName(s), "running")` | the 7 zones where the rule holds | Yes |
| `silent_orelse_return-if_null` | `if (found == null) return;`, as `core.zig:820` | core | Yes |
| `silent_orelse_return-if_capture` | `if (find(rows, id)) \|row\| { ... }` with no `else` | core | Yes |
| `unchecked_cast-bytes_as_value` | `std.mem.bytesAsValue(u32, std.mem.asBytes(x)).*` | core | Yes |
| `panic-extra` | `std.debug.panicExtra(...)` | core, protocol, command | Yes |
| `unchecked_cast-union` | a value written to one field of an `extern union` and read from another | core | Rarely |
| `print_or_log-std_renamed` | `const zstd = @import("std"); zstd.log.info(...)` | core, protocol, command | No |
| `io_import-std_renamed` | `zstd.Thread.spawn(...)` | core, protocol | No |
| `io_import-field_builtin` | `@field(std, "heap").page_allocator` | core, protocol | No |
| `direct_os_call-std_renamed` | `zstd.posix.unlink(path)` | loop, recorder | No |
| `direct_os_call-field_builtin` | `@field(std, "posix").unlink(path)` | loop, recorder | No |
| `direct_os_call-dynlib` | `std.DynLib.open(...)`, then `lookup(..., "unlink")` | loop, recorder | No |
| `direct_os_call-asm` | `asm volatile ("svc #0x80" ...)` | loop, recorder | No |

The check knows `std` only by that name or as `@import("std")`. A file that names it otherwise,
or reaches a part through `@field`, is read as if it used no part of `std`. Only `src/command/text.zig:149`
of today's tree compares `@tagName`, and only `core.zig:820` writes `if (x == null) return;`.

What would close each, for the agent that takes it on:

- `std` under another name: treat every name given `@import("std")` or `std` as `std`, as
  Track 6 did for `sys`; or refuse such a name.
- `@field` with a string on `std` or `sys`: read it as the field access it is.
- `std.DynLib` and `std.dynamic_library`: add them to the parts that reach the system.
- `asm`: refuse it outside `src/io/`.
- `panicExtra`: refuse every `panic` function of `debug`, not only `panic`.
- `@tagName` compared: refuse it where tags may not be compared.
- `std.mem.bytesAsValue`, `asBytes` and the unions: refuse them in the core outside
  `checked.zig`, as the casts are.
- `if (x == null) return;` and an `if` with no `else`: under "Plan challenges", since the core
  uses the first on purpose.
- A linked directory: refuse every link under `src/`, not only a linked file.

### W3-B64. Low: a value inside a larger base64 text is not found

HTTP Basic credentials are `base64("user:" + password)`. When the bytes before the value are not
a multiple of three, the value's base64 inside the text shares no run with its base64 alone. The
vault looks for the value's base64 alone, in every alphabet, padded or not. So
`https://login.example.com/cb?auth=` followed by the credentials is kept as it came:

```
error: 'persistence_test.test.W3-P2: a value in base64 inside a larger base64 text, as Basic credentials hold it, is never kept' failed:
       the credentials that hold the value are in /data/engine/log; 1 links kept
```

The vault's forms are the same on `main`, and the same forms check every call (`refused`) and
filter every record line. Finding the value at the two other offsets is known practice: encode it
after one and after two bytes, and drop the characters those bytes touch. The shorter runs this
finds raise the odds of redacting text that only looks like a value, which is why the form
belongs in `secret-values` first ("Plan challenges").

### W3-P4. Low: a socket at a file's place is refused as `read_failed`

Track 6 says the engine refuses anything but a regular file as `insecure_permissions`. On a Mac,
`open` of a Unix socket fails with its own error before the new check runs. The start stops at
once, as `read_failed`. Nothing waits, which is what P4 was about.

```
socket at engine/seal.key: error.ReadFailed
dangling link at engine/seal.key: error.InsecurePermissions
directory at engine/seal.key: error.InsecurePermissions
```

## Bugs on `main`

### L1. Low: a stop between a file written whole and its rename leaves a copy, of the seal key among them

`Sys.writeFileAtomic` writes `.new-<random>` beside its target, then renames it. The start
writes `engine/seal.key` and `engine/log` this way every time, and every input with record lines
writes each scope's `head` this way. A stop before the rename leaves the new file, and no start
removed it. The store removed only `engine/state.tmp`.

Reproducer, `engine/src/loop/runtime.zig`, "a stop between a file written whole and its rename
leaves no copy once the engine started again, the seal key's among them". The simulated machine
stops before the seal key's rename at a start, then before a `head`'s rename after an input:

```
/data/engine/.new-16e9453ed54a88ba is left, 32 bytes: a copy of the seal key
/data/record/h18bae5b30d334bd085fea5c90363f221/c1/.new-791032d9a4f72ef3 is left, 102 bytes: a copy
expected 0, found 2
```

A copy of the seal key stays when the key itself is removed or replaced, and copies pile up
with each stop. A segment that recovery rewrites is up to 64 MiB, so a stop there leaves a copy
that size.

### `report-never-stored-as-fact`: the recorder's type allows a probe's line as a fact

`Scope.append(time, is, kind, source, fields)` takes `is` and `source` separately, and
`Source.outside` is any name. Checked by a test (`report-as-fact-reproducer-against-main.patch`,
not committed):

```
error: 'recorder.test.W3: a line a probe told is never stored as a fact' failed:
       written: {"v":1,"seq":1,...,"computer":"c1","source":{"outside":"probe"},"is":"fact","kind":"agent_summary","n":1}
```

Every caller, read:

| Caller | Writes |
|---|---|
| `loop/recording.zig:270`, the only one that ships | `.fact`, from an engine event |
| `test/e2e_engine.zig:500`, the Mac app's end-to-end engine | `fact` or `report`, as its `record` command says, under `outside: "e2e"` |
| `test/command_test.zig:1832-1835` | `.report` under `outside: "probe"`, `.fact` under `outside: "boundary"` |
| `test/record_version_test.zig:182-183`, the old record kept readable | the same two |
| `app/Tests/SiloAppTests/EpistemicTests.swift:13-16` | lines whose source is `outside: "probe"` by default, some with `is: "fact"` |

So no line of a report is stored as a fact on `main`: nothing that ships writes one. The source
does not decide `is`, though, and the property says a type checks it. Making the source decide
needs three things the owner has not ruled on:

- a probe's line names its source as `"outside"` today, and a probe runs inside, so the line
  format needs a source kind for inside (`"inside": "probe"`), and a new version of the line;
- the old record of `record_version_test.zig` keeps its lines as they are;
- the e2e engine's `record` command, which the app's end-to-end tests drive, names the source
  kind instead of `fact` or `report`.

Not fixed here: "Plan challenges".

### `core.zig:820`

```zig
// A result for an effect no longer under way, or for another operation, changes nothing: a
// driver may answer twice, or answer an engine that has since started again.
const found = operationOfEffect(state, r.effect);
if (found == null) return;
```

The behavior is intended and right: a late or repeated driver result must change nothing. It is
not a bug. What it shows is that the source check refuses a spelling, not a meaning, as the plan
audit said: `silent_orelse_return-if_null` passes it.

## Plan challenges

- **`secret-values`: base64 inside a larger base64 text.** The decision says the value is
  removed "as base64". The commonest place a secret is in base64 is HTTP Basic credentials, where
  it follows `user:` inside one base64 text. A search for the value's own base64 misses it two
  times in three (W3-B64). The decision should say whether "as base64" covers it. If it does, the
  vault and the boundary each search three offsets. Hex is the same question for a form the owner
  has not weighed: it is an encoding anyone reads back, not a changed value such as reversed or
  hashed, and HMAC keys are often written in it.
- **`report-never-stored-as-fact`.** The plan audit proposed that the source decides `is`. Doing
  it changes the line format, since a probe's line names its source `outside`
  ("`report-never-stored-as-fact`" above). Proposed: three kinds of source in the type, an engine
  event, something outside the computer and something inside it; `append` takes the source and
  derives `is`; the line format gets `"inside"` for the third kind under a new version, and the
  old record keeps its version. The e2e engine's `record` command then takes the source kind.
- **`core-forgets-no-case` and `core.zig:820`.** The core needs a way to say "this row may be
  missing, and that is right" that a check can tell apart from forgetting. Proposed:
  `driverResult` says what it did, applied or stale, as a value its caller `switch`es on. Then
  the check refuses every bare `return` after a row is found missing, `if (x == null) return;`
  among them.
- **`losses-show` and W3-P3.** Track 6 raised what the engine does when its record lost lines.
  The check it added sees a lost scope but not a scope cut short. Seeing that needs each
  computer's last event, kept in the state or read from the engine's scope at each start. Either
  is a choice about the saved state's format or the start's cost.

## What was verified and what was not

- **Verified by a test or a run:** the merge and every result of its table; L1 on `main` and its
  fix; W3-P2a, W3-B64, W3-P3, W3-P4 and every W3-SC plant on a clean `a21471548`; the six
  percent-encoded forms that hold; the T cases; `@import("root")` refused; the recorder writing
  a probe's line as a fact.
- **Read, not run:** P1's hex and split cases; V1, V4 and V5; every caller of `Scope.append`; the
  false-positive cases of P3, beyond what `loop-sim` ran.
- **Not covered:** the boundary, which is not built; the Swift app beyond its fixture; the fuzz
  targets, which no change here touches.
