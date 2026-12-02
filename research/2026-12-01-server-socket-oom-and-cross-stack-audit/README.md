# The server on its socket with every allocation failed, and the unified branches run together, 1–2 December 2026

## Executive verdict

The engine's socket loop handles every failed allocation it meets, except when it takes a new
connection. There, two Low bugs were found. Both fail on `main` and on
`chore/unify-engine-hardening`, and both are fixed in the commit after this report's first
version:

- **S1.** A connection the engine cannot take for lack of memory is closed, and no counter says so.
- **S2.** With all 64 places taken, the engine closes the idlest connection to make room for the
  new one, then fails to allocate the new one's buffer. The idle client lost its connection for
  nothing.

Nothing else broke. Across 2,192 failed allocations the suite checked for a crash, a panic, a leak
of memory or of a descriptor, and a wedge. It also checked for a cut or corrupt frame on a
connection that stays, a gap in a follower's events, and a call carried out twice. None happened.

One more result is not a bug of the code but of the design today, and it is the largest risk this
audit found. Every allocation that a state-changing input makes happens while its record lines are
written, after its slot is flushed. If any one of them fails, the engine stops with
`out_of_memory`, for every client. That holds even for one failed allocation in a `register`.
Nothing is lost. At each of the 183 points where the engine stopped, it was started again, the
call sent again got its first reply, and the call was carried out once. See
[The engine stops for any input's record](#the-engine-stops-for-any-inputs-record) and the
[plan challenges](#plan-challenges).

Cross-stack, `engine/` from `chore/unify-engine-hardening` was run with `app/` from
`fix/mac-app-unified-hardening` and `4b37a5d5d` on top. All 290 Swift tests ran twice with the same
result. 289 passed, A and H among them with their known issue recorded, as expected. W3-2 failed
with "Known issue was not recorded": a close now wakes the snapshot within 0.3 s. Against `main`'s engine the
same test still waits 29.8 s. W3-2 is fixed end to end by the unify branch's `c.zig`, so its
`withKnownIssue` mark must be removed when that branch lands.

## What was run

Machine: polarzero's Mac, arm64, Darwin 25.5.0, Zig 0.17.1, safe builds. The Swift runs used
the toolchain on the same Mac.

| Command | Tree | Result |
|---|---|---|
| `SILO_OOM_TALLY=1 zig build test-server-oom -Drerun=true --summary all` | `main` `2b847a3b7` + the new suite | Fails: S1 and S2, nothing else. 61.7 s with the compile |
| The same | + the fix | 1/1 passed. The test ran 34 s, peak RSS 1 GB |
| `zig build check-source` | `main` + the suite | Passed |
| `zig build test-server-oom` | `chore/unify-engine-hardening` `d06b90227` + the suite | Fails with the same S1 and S2 |
| The same, and `zig build check-source` | + the fix | 1/1 passed in 27 s, and the source check passed with the branch's planted files |
| `git merge-tree --write-tree --merge-base 4b37a5d5d^ fix/mac-app-unified-hardening 4b37a5d5d` | | Clean |
| `app/Scripts/build-engine-lib.sh safe`, then `(cd engine && zig build e2e-engine --prefix ../app/.zig-out)` | unified scratch copy | Built in 15.4 s and 11.9 s |
| `(cd app && swift test)`, first run | unified scratch copy | 290 tests in 53 suites. 289 passed, 2 of them with their known issue (A, H). 1 failed (W3-2). 26.9 s |
| `(cd app && swift test)`, second run | the same | Same result, 59.3 s |
| `swift test --filter wave3_2`, with `main`'s engine library linked | app branch + `main` engine | Known issue recorded: the snapshot returned 29.8 s after the close |
| `swift test` with the library and `silo-e2e-engine` built from the unify branch + the fix | | Same result as the two runs above, 54.0 s |

The scratch copy was `/tmp/silo-wave5b-cross-stack/`, made with `git archive` and removed at the
end.

## How the suite works

`engine/test/server_oom_test.zig` is a new module with its own step, `zig build test-server-oom`.
It also runs in `zig build test`.

- The engine runs its real loop (`Engine.run`) on a thread. Its files are on the simulated disk
  (`SimSys`), whose clock does not move. Its socket, its wake pipe and the test's clients are
  real.
- The engine allocates through a `Pressure` allocator. It counts every request for memory, both new
  blocks and blocks that grow. The test arms it while the engine waits. In a **spike**, request
  number *n* fails and later ones succeed. In a **drought**, request *n* and every later one fail
  until the step ends.
- Each step runs with request 0 failing, then request 1, and so on. It stops at the first run in
  which nothing failed: that last run is the control.
- After each run, the suite checks these properties:
  - the loop is still running. It may stop only in steps whose input writes the record, and then
    only with `OutOfMemory`. The engine is then started again on the same disk, and the call is
    sent again with its number.
  - every answer is whole and byte for byte the one the engine gives with memory, or the
    connection is closed after whole frames of it. Frames are checked by header and CRC. No
    answer and no close within 3 s counts as a wedge.
  - a connection closed without its answer is counted in `closed_out_of_memory`.
  - a connection the engine could not take closes no idle connection.
  - a follower that stays gets every event, in order, before and after the step.
  - each call was carried out exactly once. This is checked by counting computers or secrets.
  - with memory back, a new client is welcomed, reads the whole state, and a call is accepted.
  - the engine's blocks and the process's descriptors return to their level before the step. This
    is measured on a connection whose reads come after every close. A stopped engine leaves no
    block, no descriptor of the process and no descriptor of its disk.

The steps:

- `start`: the engine started on no data, and on data.
- `hello`: a connection taken and its `hello`.
- `full_house`: the same, among 64 idle connections.
- `register`.
- The requests `computers.setup`, `secrets.add` with eight long hosts, and `network.set_mode`.
- A driver's result.
- Thirteen reads: `engine.status`, `engine.snapshot`, `computers.list`, `secrets.list`, two
  `record.query`, `record.verify`, `checkpoints.list`, `receipts.list`, `receipts.get` by id and
  across a fork, and `receipts.export` as Markdown by id and as JSONL across a fork.
- A `follow` of about 400 events into a small receive buffer.
- A `secrets.add` whose events fan out to three followers.
- A peer that sends a read and closes.
- A peer that closes its side after a read.
- A peer that sends six reads and reads nothing until they pile up.

`SILO_OOM_STEPS=text` runs only the steps whose name holds the text. `SILO_OOM_TALLY=1` prints the
counts below.

## Confirmed bugs

### S1. Low: a connection the engine cannot take for lack of memory is closed, and no counter says so

- **Where:** `engine/src/loop/server.zig:418-424` on `main` `2b847a3b7`, in `acceptOne`. It is the
  same code on `chore/unify-engine-hardening`.
- **Which allocation:** request 0 of the `hello` step and of the `full_house` step, in both modes.
  This is the connection's frame buffer (`gpa.create(socket.FrameBuf)`).
- **What happens:** the connection is closed. `accepted` does not move, and neither does
  `closed_out_of_memory` or any other count. Every other place that drops a connection for memory
  counts it (`closeOutOfMemory`). The doc comment of `closed_out_of_memory` names only reads and
  bytes to send. Nothing tells the owner or a test why a client was dropped.
- **Failing output on `main`:**

  ```
  hello (spike, allocation 0, 2 time(s)): uncounted_close: 1 connection(s) closed with no answer, 0 counted as closed for memory
  full_house (spike, allocation 0, 2 time(s)): uncounted_close: 1 connection(s) closed with no answer, 0 counted as closed for memory
  ```

### S2. Low: a connection the engine cannot take still closes an idle one to make room

- **Where:** `engine/src/loop/server.zig:414-417`, then `418-424`. `acceptOne` calls `freeSlot()`
  before it allocates the frame buffer. When all 64 places are taken, `freeSlot()` closes the
  idlest connection that neither follows nor is mid-frame, and counts it in `closed_idle`. Then
  the allocation fails and the new connection is closed too.
- **Which allocation:** request 0 of `full_house`, in both modes.
- **What happens:** an idle client, such as a `silo` command between two reads, loses its
  connection. No caller gains a place in exchange. The comment of `freeSlot` says idle connections
  are closed "to make room", and here there is nothing to make room for.
- **Failing output on `main`:**

  ```
  full_house (spike, allocation 0, 2 time(s)): idle_closed_for_nothing: a connection the engine could not take closed 1 idle connection(s) to make room
  ```

Each finding line names the first failing run and how many runs failed the same way. "2 time(s)"
means the spike and the drought at request 0.

## Every step, every allocation

The counts are from the run on `main` `2b847a3b7`. "Requests" is the number of requests for memory
the step made, each failed in turn. A **stop** is a run in which the loop returned `OutOfMemory`.
**Closed** counts connections closed without the answer they waited for, all counted by the
engine except S1's.

| Step | Requests | Spike: stops, closed | Drought: stops, closed |
|---|---|---|---|
| start on no data | 20 | | every run failed with `OutOfMemory` and left nothing |
| start on data | 219 | | every run failed with `OutOfMemory` and left nothing |
| hello | 2 | 0, 2 | 0, 2 |
| full_house | 2 | 0, 2 | 0, 2 |
| register | 4 | 3, 0 | 4, 0 |
| `computers.setup` | 17–18 | 10, 0 | 18, 0 |
| `secrets.add` | 39 | 19, 1 | 37, 2 |
| `network.set_mode` | 9 | 5, 0 | 9, 0 |
| driver result | 13 | 9, 0 | 13, 0 |
| `engine.status` | 0 | | |
| `engine.snapshot` | 4 | 0, 3 | 0, 4 |
| `computers.list` | 0 | | |
| `secrets.list` | 2 | 0, 1 | 0, 2 |
| `record.query`, engine | 132 | 0, 23 | 0, 132 |
| `record.query`, `main` | 54 | 0, 14 | 0, 54 |
| `record.verify`, engine | 8 | 0, 8 | 0, 8 |
| `checkpoints.list` | 83 | 0, 13 | 0, 83 |
| `receipts.list` | 83 | 0, 13 | 0, 83 |
| `receipts.get` by id | 87 | 0, 14 | 0, 87 |
| `receipts.get` across a fork | 113 | 0, 23 | 0, 113 |
| `receipts.export` Markdown | 98 | 0, 15 | 0, 98 |
| `receipts.export` JSONL across a fork | 86 | 0, 25 | 0, 86 |
| follow of 400 events | 4 | 0, 1 | 0, 4 |
| fan-out to three followers | 45 | 19, 4 | 37, 20 |
| peer gone before its answer | 2 | 0, 0 | 0, 0 |
| peer closed its side | 83 | 0, 13 | 0, 83 |
| peer reads nothing | 6 | 0, 3 | 0, 6 |

In total there were 2,192 failed requests in 52 sweeps, and 183 stops, each followed by a restart
and a retry that was accepted. A spike closes fewer connections than a drought. When a block that
grows is refused, the code asks for a new block and copies, and in a spike that second request
succeeds.

A few counts move by one or two between runs: `secrets.add`, the follow and the fan-out. Whether a
growing block is extended in place depends on a heap that the test's own thread also uses. Every
request of each run is still failed and checked.

`engine.status` and `computers.list` make no request. Their answer fits in the queue that the
connection's `welcome` left.

## The engine stops for any input's record

This is how the engine works today on purpose, not a bug in the code. It is reported because the
sweep shows its reach.

`Runtime.applyInput` (`engine/src/loop/runtime.zig`) applies the input, then flushes its slot
(`store.append`, which allocates nothing), then writes its record lines
(`inputs.followAndRecord` → `Recording.record`). Every allocation a `register`, a mutating request
or a driver's result makes happens in that last part. When one fails, `rt.call` returns
`OutOfMemory`, and so does `rt.fromDriver`. `Engine.run` then returns it, and `silo-engine`
prints `out_of_memory` and exits 1 (`main_engine.zig:116-124`).

In a drought, every request of `register` (4 of 4), `computers.setup` (18 of 18),
`network.set_mode` (9 of 9) and a driver's result (13 of 13) stopped the engine. For `secrets.add`
it was 37 of 39 and for the fan-out 37 of 45; the other requests were the queues of the caller
and of the followers. A tick of the clock takes the same path. It was not run, because the
simulated clock does not move.

Nothing acknowledged is lost. The slot is flushed before the record is written, so the engine
started again holds the input. The caller was never answered, sends the call again with the same
number, and gets the first reply. The suite checked this at every stop. What is lost is the
engine itself: every connection and every follower drops, and nothing is carried out until
something starts the engine again.

## Cross-stack verification

| What | How | Result |
|---|---|---|
| `engine/` from `chore/unify-engine-hardening` (`d06b90227`) with `app/` from `fix/mac-app-unified-hardening` (`23764b5ad`) | `git archive` of each into one scratch copy | Built: `build-engine-lib.sh safe` and `zig build e2e-engine` |
| `4b37a5d5d` (ReceiptCut) on the app branch | `git merge-tree` against its parent, then `git apply` | Clean. Its new test `aForkAtAnOlderInheritedCheckpointIsCutAsTheEngineCutsIt` passed, and so did the `ReceiptCutTests` suite |
| All Swift tests against the unified engine | `swift test`, twice | Each run ends `Test run with 290 tests in 53 suites failed … with 3 issues (including 2 known issues)`. 289 passed. The known issues of A (`auditA_…`) and H (`wave2H_…`) were recorded as expected. `wave3_2_aCloseWakesASnapshotWhoseFollowerIsConnecting` failed with "Known issue was not recorded", in 0.23 s and 0.28 s. The targets `SiloClientTests`, `SiloAppTests` and `SiloE2ETests` all ran; the suite `SiloE2ETests` passed in 17.0 s |
| W3-2 end to end | The same W3-2 test with `main`'s `libsilo_client.a` linked instead | Known issue recorded: the snapshot returned 29.8 s after its handle was closed. The unify branch's `c.zig` (`d242a650c`: `followerOf` and the cancel of followers that connect) is what fixes it |
| This report's suite and fix on `chore/unify-engine-hardening` | My changes applied to a copy of the branch | Without the fix, S1 and S2 fail as on `main`. With it, the sweep passes, including the branch's new `draining` state for a peer that closed its side. The source check passed with its planted files |
| The same, as a merge | `git merge-tree --write-tree chore/unify-engine-hardening HEAD` | Clean, for the suite and for the fix |
| The Swift tests with the unify branch + the fix | Library and `silo-e2e-engine` rebuilt from that copy | Same result as the two runs above |

What this means for landing the two branches: with the unified engine, the W3-2 test fails until
its `withKnownIssue` is removed. That removal belongs to the merge that brings
`chore/unify-engine-hardening` and `fix/mac-app-unified-hardening` together. Against `main`'s
engine the mark is still needed.

## Fixed in the follow-up commit

Both are fixed in `acceptOne`. It now allocates the connection's frame buffer before it chooses
a place for it. When the allocation fails, it counts the connection in `closed_out_of_memory` and
closes it, and no idle connection has been closed yet. When no place is free, it gives the buffer
back. The comment of `closed_out_of_memory` now names connections refused for their frames.

| Bug | Fix | Checked by |
|---|---|---|
| S1 | Counted in `closed_out_of_memory` | `zig build test-server-oom`: `uncounted_close` no longer fails |
| S2 | The buffer is allocated before `freeSlot()` | `zig build test-server-oom`: `idle_closed_for_nothing` no longer fails |

With the fix, on this branch:

| Command | Result |
|---|---|
| `zig build check-source` | Passed |
| `zig build test-server-oom` | 1/1 passed, 38 s with the compile |
| `zig build test-oom` | 12/12 passed |
| `zig build test-auth` | 7/7 passed |
| `zig build test-engine` | 16/16 passed |
| `zig build loop-sim` | Passed |
| `git merge-tree --write-tree chore/unify-engine-hardening HEAD`, and the same with `fix/mac-app-unified-hardening` | Both clean. `engine/build.zig` merges with the unify branch's new `test_persistence` row |

## Plan challenges

### Any input can stop the engine when one allocation fails

- **Decisions:** `inputs-never-stop-the-engine` (answered, not taken) answers "Can an input make the
  engine stop?" with "No". `tigerstyle-by-place` (taken) lets the recorder allocate under a cap.
  Together, as built, they give the opposite: under memory pressure any input stops the engine.
- **Case:** the app registers a session while one allocation of a few hundred bytes fails. The
  engine writes the session's record line, gets `OutOfMemory`, and exits. Every caller and follower
  is dropped, every computer's effects wait, and the engine gives no answer until it is started
  again. One failed request in a `register` was enough in the sweep, 3 times out of 4.
- **What I would put in its place:** writing an input's record lines allocates nothing once the
  engine runs. The record's buffers and per-computer tables would be sized at start, as the core's
  are. Another way: the record catches up from the last event it acknowledged, as
  `events-until-the-recorder` (answered) describes, so a failed record write does not stop the
  loop.
- I did not check what restarts the engine after `out_of_memory` on a Mac. That decides whether
  this costs a few seconds or a session.

### The W3-2 mark and the order the branches land in

The unify engine branch turns a passing app test red until the app branch drops a mark. This is
not a decision of the plan, but the order matters. Land `chore/unify-engine-hardening`, then remove
the `withKnownIssue` of `wave3_2_aCloseWakesASnapshotWhoseFollowerIsConnecting` in the same merge
as `fix/mac-app-unified-hardening`.

## What was verified and what was not

Verified:

- Every request for memory of each step listed above, failed alone and from it on, with the
  properties in [How the suite works](#how-the-suite-works).
- That the suite catches S1 and S2 on `main` and on `chore/unify-engine-hardening`.
- The cross-stack table, on this Mac.

Not verified:

- **A real disk.** The engine's files were on `SimSys`. Disk-full or write failures combined with
  memory failures were not tried.
- **Linux.** It was not run there.
- **Ticks of the clock, and the idle and frame timeouts, under memory failure.** The simulated clock
  does not move.
- **Other failures.** `accept` failing for lack of descriptors and `poll` failing were not tried.
  Neither was the socket of computers, which refuses everything in MVP.
- **The client side.** The client and the C interface were not failed while connected, as the
  30 November audit noted. Here only the engine's memory was failed.
- **The test's cost.** The test runs about 35 s, and about 60 s with its compile, and it adds that
  to every `zig build test`. Its peak RSS of 1 GB was not investigated.
- **The Mac app on screen.** It was not run; only `swift test` was.
