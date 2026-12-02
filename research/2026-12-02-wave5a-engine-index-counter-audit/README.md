# Wave 5A's index of the record checked again, and three engine branches run together (2 December 2026)

Wave 5A (`fix/engine-dos-indexing`, `6e6ea6e28`) made the engine read the record from an index
kept in memory: blocks of about 64 KiB in each scope's writer, the checkpoints each computer's
record shows taken, the six forms of each secret's value made once, and a map of hosts in an
export. Its report is [`2026-12-01-engine-dos-complexity-and-index-audit`](../2026-12-01-engine-dos-complexity-and-index-audit/README.md).
This audit tried to break each of the four, then ran Wave 5A with Wave 5B
(`test/server-socket-oom-audit`, `fbe64973b`) and with Wave 4F (`chore/unify-engine-hardening`,
`d06b90227`). The branch `audit/wave6a-counter-engine-index` starts at `6e6ea6e28`.

## Verdict

- **The index itself holds.** No line handed out differs from a reading of the whole record, at
  segment ends, with lines longer than a block, after a crash at any call of the recorder, after a
  read that ran out of memory while making an index, or as the record grows between reads. Seven
  new tests say so; five pass on Wave 5A as it is.
- **W6A-1, Low: a checkpoint's label leaks a secret's value through `checkpoints.list` and
  `receipts.list`.** A label written before a secret whose value it holds was added is handed
  out by both lists, while `receipts.get` refuses the receipt that ends at the same checkpoint.
  Wave 5A listed the first half as its item 12 and left it, as on `main`; the second half, a
  receipt's title in `receipts.list`, it did not list. Two tests fail on Wave 5A; the commit
  after this page's first version makes both lists run the check pages already get.
- **W6A-2, a merge finding: Wave 5B's sweep fails on top of Wave 5A.** `zig build
  test-server-oom` reports `memory_kept` in three steps. The engine is right: the index a read
  makes is kept on purpose. The sweep measures the engine's memory before the read that makes it.
  `server-oom-warm-index-against-fbe64973b.patch`, beside this page, measures after it.
- **The three branches merge with one conflict,** two rows added at the same place of
  `research/README.md`. Their code merges clean. With the patch and this branch's two commits on
  top, every check passes: the source check with Wave 4F's 100 planted files, 498 of 499 tests
  (the one skip is listed), `sim` and `sim-tiny` at 8 seeds of 20,000 steps, and `loop-sim`.

## Findings

| Severity | ID | Component | Status |
|---|---|---|---|
| Low | W6A-1 | `loop/server.zig` `checkpointList`, `receiptsList`: a label is handed out without the check for a secret's value | Fixed: failing tests in commit 1, fix in commit 2 |
| Merge | W6A-2 | `test/server_oom_test.zig` (Wave 5B) with `loop/receipt_index.zig` (Wave 5A): `memory_kept` on the index a read keeps | Patch beside this page |
| Gap, no bug | W6A-3 | Wave 5B's sweep never fails an allocation while an index is being made: the reference read before each run makes it whole | Covered by a new test of `loop/server.zig` |

### W6A-1. A label that holds a secret's value leaves through the two lists

- **Where:** `engine/src/loop/server.zig`, `checkpointList` and `receiptsList` on `6e6ea6e28`.
  Each reads the line of the checkpoint it lists (`lineAt`) and copies its label into the row, or
  into the receipt's title "Until checkpoint N, label". Neither runs `linesLeak`, the check every
  page of `record.query`, every receipt and every export get before they leave.
- **When:** the recorder takes a value out of a line when the value is in the vault as the line
  is written. A label recorded before the secret was added keeps the value as it is. `label` is
  one of the fields `receipts.anyString` reads as text from outside, so the check would catch it.
- **The case:** a checkpoint labelled `deploy tok-9f3a2b7c11d04e`, then a secret of value
  `tok-9f3a2b7c11d04e`. `receipts.get` of the receipt that ends at that checkpoint answers
  `not_allowed`. `checkpoints.list` hands out the label, and `receipts.list` the title that holds
  it.
- **Rule:** `secret-never-written-down` (taken), and the engine's own rule above `linesLeak`:
  "Lines that leave the engine are checked once more for a secret's value". The fix applies that
  rule as it stands, to the rows of the two lists. It changes no decision.
- **Failing on `6e6ea6e28`:**

  ```
  error: 'server.test.a checkpoint's label that holds a secret's value is refused by the lists, as the receipt that ends at it is' failed:
         .{ .checkpoints = .{ .list = .{ .computer = @fromBackingInt(1), .after = null } } }: the value handed out true, refused false
  error: 'record_reads_test.test.a checkpoint's label that holds a secret's value added after it is refused by the lists of checkpoints and receipts' failed:
         checkpoints.list after null hands out checkpoint 2's label: deploy s3cr3t-T0KEN-in-a-label-42
  ```

  The second runs the engine on its socket and adds the secret through the client.
- **The fix:** each list runs `linesLeak` on the line of each checkpoint it is about to put in a
  row, and refuses the page with `not_allowed` when the line holds a value. A page whose rows do
  not hold the label is answered as before: in the tests, `after` the leaking checkpoint. This is
  how a page of `record.query` is refused. The value never reaches the answer's memory: the check
  runs before the row is copied. Both tests pass with it.
- **Other places a label goes out, read and not changed:** the event `computer_checkpoint` a
  follower gets from the ring, and a pending checkpoint's effect in `engine.snapshot`. Neither is
  checked for a secret's value. See the plan challenge below.

### W6A-2. Wave 5B's sweep counts Wave 5A's index as memory a failed read left

- **What fails:** on Wave 5A merged with Wave 5B, `SILO_OOM_TALLY=1 zig build test-server-oom
  -Drerun=true` ends with:

  ```
  read checkpoints.list (spike, allocation 0, 1 time(s)): memory_kept: with the step's connections gone, the engine holds 148 blocks, 145 before
  read receipts.get (spike, allocation 0, 1 time(s)): memory_kept: with the step's connections gone, the engine holds 150 blocks, 148 before
  half_closed (spike, allocation 0, 1 time(s)): memory_kept: with the step's connections gone, the engine holds 148 blocks, 145 before
  ```

- **Why:** `sweep` measures the engine's blocks, then `runStep` asks `reference` for the answer
  with memory, then fails the read. The reference read of `checkpoints.list` is the first read of
  `main`'s checkpoints since the engine started, so it makes `main`'s index: the entry of the map,
  the index, and its list of checkpoints, three blocks. `receipts.get` by id makes the indexes of
  the computers `checkpoints.list` did not read, two blocks. `half_closed` runs after `fan_out`
  started the engine again, so its read makes `main`'s index again. Every later run of each step
  finds the index made and passes. Nothing leaks: the blocks are the index, which
  `receipt_index.zig` keeps until the engine stops.
- **The fix, for whichever branch lands second:** answer the step's read once with memory before
  the blocks are measured (`warm` in the patch). The property stays exact: after that, a failed
  read must leave the engine's blocks where they were.

### W6A-3. No sweep fails an allocation while an index is being made

Wave 5B's reference read makes every index whole before each run fails an allocation, so a run
never strikes `receipt_index.zig` part way. The test of `loop/server.zig` "the answers to every
read and to an export, every allocation failed" starts a new engine for each failure, and stops
at the failure. Neither checks the read after a failure. The new test "an index whose making ran
out of memory part way is finished by the next read, and answers as one made whole" fails each
allocation of five reads from no index at all, then reads again with memory on the same engine,
and expects the bytes an index made whole gives. It passes on Wave 5A.

## What was tried and held

Each line below is a new test, on Wave 5A as it is.

| Attack | Test | Result |
|---|---|---|
| Lines of 10 B to 1 MiB (`line_size_max`), blocks one byte under and over 64 KiB, segments of 1 MiB + 4 KiB so blocks end where segments end; after a start too | `recorder.zig` "lines longer than a block, up to the longest a line may be, read from the blocks as from the files" | Holds: 200 drawn queries each, block for block the files' reads; every block's offset, length and segment as `noteLine` must write them |
| A byte changed in block K, for K the second, the middle and the last but one | `recorder.zig` "a byte changed in one block refuses the reads of that block alone" | Holds: K refuses from its first and last line, K−1 reads to its end, K+1 to the record's end, and a page of it |
| A failure or a crash at each of the recorder's calls (every `Effect`), a start, then four lines appended across a segment's end | `recorder.zig` "after a failure or a crash at any call, the blocks a start makes, and the lines written after it, read as the files do" | Holds at every call: the blocks of the start, and of the lines after it, read as the files do |
| Each read of checkpoints and receipts after every call of a history: checkpoints with and without a label, two restores, a fork of a fork, a fork from an inherited checkpoint, a drop, a start, a checkpoint after the start | `server.zig` "the index of each record, kept between reads as the record grows, answers as one made anew" | Holds: every `checkpoints.list`, `receipts.list`, `receipts.get` by id and between any two checkpoints, and export, answered with the indexes kept is byte for byte the answer of indexes made anew |
| Each allocation of `checkpoints.list`, `receipts.list`, `receipts.get` by id and across a fork, and an export, failed while the index is made | `server.zig` "an index whose making ran out of memory part way…" | Holds: the next read finishes the index and answers as one made whole |

Read and found sound, with no test needed:

- **A line written and not noted, or noted and not written.** `appendLine` makes room for the note
  before it writes; `noteLine` cannot fail. A write that fails returns before the note, and `size`,
  `next_seq` and `prev` do not move, so the next line is written over the same bytes. A failed
  write or flush stops the engine (`Runtime.applyInput` returns it, `Engine.run` returns it), so a
  writer is never used again after one; the next start makes the blocks from the files.
- **Arithmetic on the query.** `after_seq` at the largest `u64` returns an empty page (`std.math.add`
  is checked). `limit` is a `u32` and 0 returns no line, as `queryWithSys`. `kinds` is cut to the
  seven kinds before it becomes a byte. A span whose start is after its end reads no block.
- **The times a block notes.** `rfc3339` writes nanoseconds, so the time `appendLine` notes is the
  time every reader parses back; `mayHold` cannot skip a block that holds a line of the span.
- **A computer's index after a drop or a fork.** Scopes are never closed or replaced while the
  engine runs (`Recording.scopeFor`), ids are never reused, and the map holds a pointer to each
  index, so a lookup that grows the map moves no index another read holds.
- **The vault.** `put` fills the forms and cannot fail; `remove` and `deinit` wipe the bytes `fill`
  wrote, which are the only bytes it writes; an entry not used is never wiped from lengths it
  never set. A `secrets.add` the engine cannot record stops the engine, and a start begins with an
  empty vault. An empty value matches nothing, as before. Wave 4F's `guardSecrets` fills a `Forms`
  on its stack and wipes it with the same `wipe`, which wipes what it filled.
- **Wave 4F's escape levels.** `escapedHoldsValue` calls `vault.appearsIn` on each decoded copy,
  so with Wave 5A it reads the forms made once; nothing of either branch is lost in the merge.
- **The map of hosts.** `getOrPut` inserts before `append`, and on a failed `append` the map and the
  list are thrown away with the export's arena. The map hashes with a fixed seed; nothing writes a
  `host_reached` fact yet, and the boundary validates hosts.

## Wave 5A with Wave 5B, and the three branches together

The merges were made in `/tmp/silo-wave6a-merge/`, in detached worktrees, and removed at the end.
None of the three branches was changed.

| Tree | Conflicts |
|---|---|
| Wave 5A + Wave 5B | None |
| Wave 4F + Wave 5A | `research/README.md`: both add a row at the same place; keep both |
| (Wave 4F + Wave 5A) + Wave 5B | None. `build.zig`, `server.zig` and `oom_test.zig` merge by themselves |

Wave 4F removes `Vault.holdsValue`; no code of Wave 5A or 5B calls it after the merge.

Results on Wave 5A + Wave 5B:

| Command | Result |
|---|---|
| `SILO_OOM_TALLY=1 zig build test-server-oom -Drerun=true --summary all` | Fails: W6A-2 only. 0 of 1 passed |
| The same with the patch | 1/1 passed, every step of the sweep, 52 sweeps |
| `zig build test-record-reads test-oom -Drerun=true --summary all` | 4/4 and 12/12 passed |

Results on Wave 4F + Wave 5A + Wave 5B, first as merged, then with the patch of W6A-2 and this
branch's two commits cherry-picked on top (both apply clean):

| Command | As merged | With the patch and this branch |
|---|---|---|
| `zig build check-source -Drerun=true` | Passed: 51 files of `src`, 0 refused forms; 100 planted files, 0 missed; 26 modules, 24 run their tests | The same |
| `zig build test --summary all -Drerun=true` | 490 of 492 passed, 1 skipped (listed), 1 failed: `test-server-oom`, W6A-2 only | 498 of 499 passed, 1 skipped (listed). `test-server-oom`, `test-record-reads`, `test-oom` and `test-e2e-engine` among them |
| `zig build sim -Dseeds=4 -Dsteps=10000` | Every law held over 28,394 inputs; the gate fails: "resume of a computer forked that is paused: failed" never met | The same |
| `zig build sim -Dseeds=8 -Dsteps=20000` | | Every law held over 114,180 inputs; all 283 buckets met |
| `zig build sim-tiny -Dseeds=4 -Dsteps=10000`, and at 8 and 20,000 | Every law held on every transition | The same |
| `zig build loop-sim -Dseeds=4` | Passed: 10,698 runs, 10,674 faults struck, 17,346 crashes, 82,868 scopes verified | The same |

The gate of `sim` at 4 seeds of 10,000 steps misses the same bucket on Wave 5A alone, whose core
is `main`'s, over the same 28,394 inputs: the run is too short for the gate, whatever the branch.
Wave 5A and 5B change nothing `sim` runs; Wave 4F's change to `core.zig` gives the same inputs.

Results on this branch alone, Wave 5A and the two commits:

| Command | Result |
|---|---|
| `zig build check-source -Drerun=true` | Passed: 51 files, 0 refused forms; 66 planted files, 0 missed |
| `zig build test --summary all -Drerun=true` | 467 of 468 passed, 1 skipped (listed): Wave 5A's 461 and the 7 new |
| `zig build sim -Dseeds=4 -Dsteps=10000` | Every law held; the gate misses the bucket above |
| `zig build sim-tiny -Dseeds=4 -Dsteps=10000` | Every law held |
| `zig build loop-sim -Dseeds=4` | Passed: 10,653 runs, 10,629 faults struck, 82,424 scopes verified |

## Plan challenges

### `secret-never-written-down` and text written before its value was a secret's

- **Decision:** `secret-never-written-down` (taken): "The real value of a secret is never written
  to the record, a log or an event."
- **Case:** a checkpoint labelled `deploy tok-9f3a2b7c11d04e`, then `secrets.add` of the value
  `tok-9f3a2b7c11d04e`. The label is already in the log, in the event `computer_checkpoint` in the
  ring, and in the record. Nothing wrote a secret's value: there was none yet. But the engine now
  holds the value, and hands the label out to a follower that connects with an earlier `after`,
  with no check. With this branch, the record's reads check it, and refuse.
- **Why it matters:** the decision is kept at write time only. A value the host adds after it
  typed it somewhere else, the common way a token gets pasted by mistake, is outside it, and each
  read path decides for itself whether to check.
- **What I would put in its place:** "The engine never hands out a secret's value it holds, in any
  answer or event, whenever the text holding it was written." Then every answer and event carries
  the check `linesLeak` makes, and a test sends each one after a value is added. I did not test the
  follower and snapshot paths; I found them by reading `server.zig`.

## What was verified and what was not

Verified, on polarzero's Mac, Zig 0.17.1, safe builds:

- The two tests of W6A-1 fail on `a5659c40b` (Wave 5A and the tests), as quoted, and pass on the
  next commit with the five that held.
- W6A-2 fails on Wave 5A + Wave 5B and on the three branches merged, as quoted, and passes with the
  patch, in both trees.
- Every table above.

Not verified:

- The follower and snapshot paths of the plan challenge: read, not run.
- A real disk under the new recorder tests: they run on `SimSys`, as Wave 5A's do. The test of
  W6A-1 over the socket runs on the Mac's disk.
- Linux.
- `tools/ci/check.sh`, which the merge runs.
- The Mac app against the combined engine.
