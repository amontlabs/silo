# The engine's hardening on one branch, and a secret's value a repeated add gave back to the server's answers

2 December 2026, on polarzero's Mac (macOS 26, Zig 0.17.1). Branch `fix/engine-hardening-v2`, on
`main` at `6a4680290`. That commit changes nothing under `engine/` since `2b847a3b7`, the base of
every branch combined here.

This branch puts every engine fix of the audits of 1 and 2 December on one tree, in five commits
that each build. The fifth commit answers the question Wave 6A left open: can `loop/server.zig`
hand out a secret's value through a follower's replay of the ring or through `engine.snapshot`?
It could, after a restart, and the fifth commit fixes it.

The earlier reports stay on the branches they came from. This page names them by branch and
commit.

## What each commit holds

| Commit | From | What it brings |
|---|---|---|
| 1 | `chore/unify-engine-hardening` `d06b90227`; Wave 5C's two patches on `test/unified-engine-torture` `4c06f9789` | Track 3 CLI-AUDIT-1 to 4, Wave 2B W2B-1 to 5, Track 6 P1 to P4, SC, T, V1 to V5, Wave 3B L1 and escapes undone to four levels, Wave 4A W4A-J1 and W4A-C1, Wave 4C W4C-1, W4C-3 and W3-2. W5C-1: `freeSlot` closes the connection whose close loses least, read with `FIONREAD`. W5C-2: the source check refuses 21 more forms (121 planted files) |
| 2 | `fix/engine-dir-flock-and-linux-ci` `1cb636f09` and its `linux-sys-unify-fix.patch` | W4C-2: a `flock` on the data directory's own descriptor, and a stop with `DataDirectoryGone` once `fstat` of that descriptor and `stat` of its path differ. L-1 (`statx`, `getrandom`, `regularFile` through `statAt`), L-2 (the kernel's 60-byte `termios` on Linux), L-3 (the C API tests add glibc's 256 KiB to an app thread's stack) |
| 3 | `fix/engine-dos-indexing` `6e6ea6e28` and `audit/wave6a-counter-engine-index` `6fa86cee8` | Reads from an index of the record in blocks of about 64 KiB, an index of each computer's checkpoints and receipts, the forms of each value made once, hosts of an export found in a map. W6A-1: `checkpoints.list` and `receipts.list` refuse a page whose label holds a secret's value. W6A-3's tests |
| 4 | `test/server-socket-oom-audit` `fbe64973b` and Wave 6A's `server-oom-warm-index-against-fbe64973b.patch` | S1 and S2 in `acceptOne`, `test/server_oom_test.zig`, W6A-2. The sweep's fixture fitted to the tiny limits, below |
| 5 | this page | The fix below, its test, and this page |

## What combining them needed

- **`runtime.zig`.** Commits 1 and 2 both change it. `OpenError` keeps `RecordLinesLost` (P3), and
  `InputError` gains `DataDirectoryGone` and `ReadFailed` (W4C-2). The tests of both are kept.
- **The three `core.zig` lines.** On `main`, `core.zig:820`, `:1024` and `:1045` read
  `if (x == null) return;`, which the 121-form check refuses as `silent_orelse_return`. Commit 1
  takes `core.zig` from `d06b90227`, which already writes these three places as
  `if (x) |v| ... else { ... }`. That is why Wave 5C saw 0 refused forms on `d06b90227` and Wave 6C
  saw 3 on `main`. The final tree has 0.
- **`server_oom_test.zig` never ran with the tiny limits.** `zig build test -Dlimits_profile=tiny`,
  which `tools/ci/check.sh engine` runs, failed it with `secrets refused: table_full`. The fixture
  adds 12 secrets and one more per step (the tiny limit is 4), makes three computers and a fourth
  per step (the limit is 3), and follows 400 events back (the tiny ring holds 32). It failed the
  same way with commit 5's change set aside. The fixture now takes at most the limit of secrets but one, makes
  `spare` the same computer as `side` when a third would leave no room, and follows at most half
  the ring. With the prod limits nothing changes.

## A secret's value given back by a repeated `secrets.add`

### The direct order is refused

A checkpoint labelled `deploy tok-earlier-5e0d2c`, then `secrets.add` of `tok-earlier-5e0d2c`: the
add is refused with `invalid_input`. `inputs.refused` refuses a `secrets.add` whose value is
already in text the state holds, and the label's `computer_checkpoint` event in the ring is such
text. A follower that replays the ring therefore never meets a value the vault holds in this
order. A value is in the vault only after this check, with one exception.

### The exception: a repeat after a restart

The vault is held only in memory, so a restart empties it. A client whose `secrets.add` was
flushed but not answered sends it again with the same session and number. The engine answers with
the first reply, and `inputs.keepRepeatedValue` puts the value back in the vault. It did so
without looking at the state.

Between the restart and that repeat, the vault holds nothing, so no text is refused. The case in
the test of commit 5 (`server.zig`, "no event a follower replays and no read's answer holds a value
the vault holds, when text held the value before the vault did"):

1. `secrets.add` of `tok-9f3a2b7c11d04e`, accepted.
2. The engine stops and starts again. The vault is empty.
3. Another client takes a checkpoint labelled `deploy tok-9f3a2b7c11d04e`, makes a computer named
   `tok-9f3a2b7c11d04e`, and allows the host `tok-9f3a2b7c11d04e.example.com`. All are accepted.
4. The first client sends its `secrets.add` again and gets its first reply.

Without the fix, the value is back in the vault and five things the server sends hold it:

```
a follower from event 5 is sent a value the vault holds
.{ .engine = .{ .snapshot = void } } is answered with a value the vault holds
.{ .computers = .{ .list = void } } is answered with a value the vault holds
.{ .computers = .{ .get = .{ .computer = @fromBackingInt(2) } } } is answered with a value the vault holds
.{ .network = .{ .list_hosts = .{ .computer = @fromBackingInt(1) } } } is answered with a value the vault holds
expected 0, found 5
```

The follower is sent the `computer_checkpoint` event with the label. That is path (a) of Wave 6A.
`checkpoints.list` is already refused by W6A-1, as the record line of the label holds the value.

Path (b) of Wave 6A, a pending checkpoint's label in `engine.snapshot`, does not exist:
`Projection.fill` copies only the id, the computer and the kind of each operation under way, never
its effect. `engine.snapshot` does hold computer names, hosts, the variables secrets are attached
as and link URLs. In the case above it handed out the value through the name and the host.

### The fix

`keepRepeatedValue` now leaves the value out of the vault when text the state holds already holds
it. It uses `stateHoldsValue`, the check that refuses a new `secrets.add` of that value. For the
user:

- the repeated `secrets.add` still gets its first reply, `accepted`;
- the secret is as it is after any restart before its value is given again: attaching it fails by
  name (`server.zig`, `issue`);
- a new `secrets.add` of the value is refused with `invalid_input` while the state's text holds it,
  as before.

With this, the vault never holds a value that text of the state holds. Every answer and event the
server makes from the state is covered at once: the follower's replay, `engine.snapshot`, the
lists, and a repeated call's first reply (`SecretAccepted` carries a name and hosts).

I first tried a check of every answer and event before it leaves. `auth_hostile.zig`'s canary test
failed with it. A link URL held the engine's placeholder `silo-secret-1`, and a secret of value `1`
made the check refuse the follower and the snapshot. That check would also refuse `engine.snapshot`
for as long as a computer named with the value exists, and the app would have no view of the
state. So the fix went to the place the value enters the vault.

### What stays as it is

The label, name and host typed while the vault was empty are in the record and in the state as
typed. The engine held no value then. `engine/sim/loop_sim.zig`'s first comment states this boundary
for text that enters after a restart.

### For the owner

The fix applies `inputs.refused`'s existing rule to the one path that skipped it, with no new
check. It does change one thing a client sees: a `secrets.add` answered `accepted` on its repeat
can leave its secret without a value. If that should instead be refused, or reported, it is a
decision for the owner.

## What `server_oom_test` costs

The test binary alone, prod limits: 16.5 s and 1,049,264,128 bytes of peak RSS. Within
`zig build test`: 19 s and 1 GB with the prod limits, 22 s and 916 MB with the tiny ones.

The engine's memory in the test goes through `testing.allocator`. Zig 0.17.1's `SafeAllocator`
never reuses memory it gave out. With `std.heap.c_allocator` under the test's counting allocator
instead, the binary took 14.1 s and 968 MB. So the allocator is not what makes the peak, and no
cheap change lowers it without changing the sweep. The sweep is left whole.

## Results on the branch's last commit

| Check | Result |
|---|---|
| `cc -std=c11 -Wall -Wextra -Werror -fsyntax-only include/silo_client.h`, and `-std=c99`, and `c++ -std=c++17` | pass, all three |
| `zig build` | pass |
| `zig build check-source -Drerun=true` | 51 files of src, 0 refused forms; 121 planted files, 0 missed; 0 rules without a planted file; 26 modules, 24 run their tests, 0 of them reaching none; 62 files hold tests, 0 that nothing runs; 0 skips not listed |
| `zig build test --summary all -Drerun=true` | 57/57 steps; 509 of 510 tests passed, 1 skipped; 24 test steps, none with 0 tests |
| the same with `-Dlimits_profile=tiny` | 57/57 steps; 509 of 510 tests passed, 1 skipped; 24 test steps, none with 0 tests |
| `zig build test-c-api -Doptimize=debug` | 35 of 35 passed |
| `zig build sim` | seeds 1 to 16, 20,000 steps each: every law held over 229,527 inputs; all 283 buckets met; explore: every law held on every transition |
| `zig build sim-tiny` | every law held over 177,593 inputs; all 283 buckets met; explore: every law held on every transition |
| `zig build loop-sim` | 11,049 runs, 11,025 faults struck, no violation |
| `zig build -Dtarget=x86_64-linux-gnu`, `-Dtarget=aarch64-linux-gnu` | both build |

The skipped test is the one `check-source` lists: `record_version_test.zig` writes the fixture of an
old record only when `SILO_WRITE_RECORD_FIXTURE` names where.

Each commit builds. Commits 1 to 3 passed `check-source` and `zig build test` with the prod limits
(486, 494 and 507 tests passed, each with the one skip). Commit 4 passed both with both limits
(508). The tiny limits were not run on commits 1 to 3.

## Not verified

- **Linux natively.** The Linux machine Wave 6C used is reachable but has no Zig 0.17.1 now. Only
  the two cross-builds above ran.
- **The Mac app.** It was not built or run against this engine.
