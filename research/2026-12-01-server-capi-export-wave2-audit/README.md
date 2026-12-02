# The engine's socket, its C interface and its exports attacked, and the first wave's fixes checked, 1 December 2026

## Executive verdict

The engine's socket loop held against every hostile local peer tried. So did the export writer,
the escaping of terminal text and the parser. The audit confirmed 5 bugs, each with a reproducer
that fails before its fix. All five are low: none loses data, crashes the engine or exposes a
secret's value. One of them, W2B-1, is a regression that the first wave's fix of CLI-AUDIT-1
brought in.

| Severity | Count | Bugs |
|---|---|---|
| Critical | 0 | |
| High | 0 | |
| Medium | 0 | |
| Low | 5 | W2B-1 (`engine follow` stopped by a signal cuts its last JSON line and exits 0), W2B-2 (a call an engine took whole reported as `version_unsupported`), W2B-3 (a snapshot waits behind a follow that connects again), W2B-4 (a peer that ends its side loses the answers it is owed), W2B-5 (a call woken by `silo_client_deinit` returns a freed message) |

### Fixed in the follow-up commit

| Bug | Fixed | Where |
|---|---|---|
| W2B-1 | Yes, in `after-ae3df11df.patch`, applied once `audit/silo-cli-hardening` is merged: after a stop only the rest of a line already begun is written, and `alarm(1)` ends a command held by a reader that does not read | `command/command.zig` of that branch |
| W2B-2 | Yes: `VersionUnsupported`, `Unauthenticated` and `ProtocolViolation` from a reconnect are `OutcomeUnknown` once a try wrote the call whole | `client/client.zig`, `Client.send`; the header |
| W2B-3 | Yes: the follower is made, waited on and polled without `follow_mutex`, and a snapshot hands out the state the last follow left (`shown`) | `client/c.zig` |
| W2B-4 | Yes: a peer that ends its side between frames, with answers waiting, is sent them, then closed | `loop/server.zig`, `io/socket.zig` |
| W2B-5 | Yes: a stopping library makes no buffer, so a call it woke returns its failure with no message | `client/c.zig`; the header |

After the fixes, in `engine/`:

| Command | Result |
|---|---|
| `zig build test-auth test-c-api -Dtest-filter=W2B --summary all` | 4/4 tests passed |
| `zig build test --summary all` | 50/50 steps succeeded, 458/459 tests passed, 1 skipped as before |
| `zig build check-source --summary all` | passed |
| On a copy of `audit/silo-cli-hardening` with the patch: `zig build test-command -Dtest-filter=W2B-1 -Dtest-filter=CLI-AUDIT-1 -Dtest-filter=signal -Dtest-filter=follow` | 5/5 passed, and W2B-1 with CLI-AUDIT-1 4 times in a row |
| The same copy: `zig build test-command --summary all` and `zig build check-source` | 27/27 tests passed, the first wave's three command reproducers and W2B-1 among them; the source check passed |
| `git merge-tree --write-tree audit/silo-cli-hardening` and this branch, then the patch with `git apply`: `zig build test-auth test-c-api test-command test-oom -Dtest-filter=W2B -Dtest-filter=CLI-AUDIT`, and `zig build check-source` | The merge has no conflict, and the patch applies to it. 8/8 tests passed, every reproducer of both waves but CLI-AUDIT-4, which is in the core's tests; the source check passed |

- **Audited:** the first wave's branch `audit/silo-cli-hardening` (`d8f03aa3e`, `ae3df11df`),
  and `main` at `22e7a1e67` for everything else. This branch starts from `main`: merging the
  first wave's branch into it was refused here. So W2B-1, which exists only once `ae3df11df` is
  merged, comes as a patch beside this report, `after-ae3df11df.patch`: its reproducer, and,
  from the commit that fixes the bugs, its fix. W2B-2, W2B-3 and W2B-5 fail the same way on both
  trees.
- **Machine:** arm64 Mac, Darwin 25.5.0, Zig 0.17.1.
- **Method:** `loop/server.zig`, `client/c.zig`, `client/client.zig`, `receipts/export.zig`,
  `io/printable.zig`, `io/socket.zig`, the parts of `io/sys.zig` that exports use, and the
  first wave's diff were read. Then the real engine loop was attacked from raw sockets, the C
  interface was called from threads as the app calls it, and the first wave's fixes were tried
  in a copy of its tree.

## The first wave's fixes, tried for a way around them

| Fix | Tried | Holds? |
|---|---|---|
| CLI-AUDIT-1, `engine follow` and a reader that does not read | the fix's own test; a reader that reads slowly and a SIGTERM in the middle of a burst of events | The hang is gone. The fix ends the process in the middle of a write, or drops what a write after the stop would print, so the last line is cut and the exit is 0: **W2B-1** |
| CLI-AUDIT-2, `OutcomeUnknown` or `EngineUnreachable` | the byte boundary, retries across reconnects, every error a reconnect can return | Holds at the byte boundary. A reconnect that fails for another reason than "no engine" still hides a call that was taken whole: **W2B-2** |
| CLI-AUDIT-3, a terminal that hangs up | a read of 0 bytes, `EIO`, Ctrl-D, `\r`, `\r\n` typed and pasted, NUL, paste marks with and without their pair, a value past `max`, a pipe with no last newline | Holds |
| CLI-AUDIT-4, `validHost` | IPv6 and IPv4-mapped literals, trailing dots, spaces, upper case, punycode, `0.0.0.0`, `255.255.255.255`, `100.64.0.0/10`, `224.0.0.0/4`, `240.0.0.0/4`, `0177.0.0.1`, `0x7f.0.0.1`, `foo.localhost`, `foo.local`, every block of IANA's special-purpose registry | Holds |

Why CLI-AUDIT-2 holds at the byte boundary:

- `last_sends` counts a frame only once `sendAll` returned for its last byte.
- A `send` that copied some bytes before a signal or its time limit returns that count. It never
  reports a failure for bytes it took.
- The engine acts on a frame only once all of it is read (`onReadable`). A frame cut by a failed
  write is never read as a request.
- A frame written whole and then dropped by the engine before it read it is called
  `OutcomeUnknown`. That is the right answer, because the client cannot tell the two apart.

Why CLI-AUDIT-3 holds:

- A hangup gives a read of 0 bytes, which now ends in `ReadFailed`, or `EIO`, which already did.
- Ctrl-D and Enter end a line, as the user meant. `\r\n` typed outside a paste is refused as two
  lines, which fails safe.
- A pipe has no Enter. It is read to its end, as `--value-fd` documents.
- `SIGTSTP` sent from another process still stops the prompt with the echo off. This is the first
  wave's hardening item 5, and it is still open.

Why CLI-AUDIT-4 holds:

- Every form above is refused by the label rule, the leading-zero rule or `publicIpv4`.
- The only near miss refuses too much: `192.0.0.9` and `192.0.0.10`, two anycast addresses the
  registry marks reachable, sit inside the refused `192.0.0.0/24`. No one needs them as hosts.

## Confirmed bugs

Each reproducer is a test named `W2B-n`. On `main` (`22e7a1e67`), with the tests of this branch:

```
$ cd engine && zig build test-auth test-c-api -Dtest-filter=W2B --summary all
error: 'auth_hostile.test.W2B-4: a peer that shuts its side for writing still gets every answer the engine owes it' failed:
       1723 of 2000 reads answered, and the call carried out never answered
error: 'c_api_test.test.W2B-2: a call an engine took whole before a newer one replaced it has an unknown outcome, whatever the newer one says' failed:
       a call the engine took whole ended with 2 (version_unsupported), not SILO_OUTCOME_UNKNOWN
error: 'c_api_test.test.W2B-3: a snapshot never waits behind a follow that connects again to an engine that does not answer' failed:
       a snapshot still waited after 1000 ms, behind a follow that connects again
error: 'c_api_test.test.W2B-5: a call woken by silo_client_deinit returns a status whose message is still there to read' failed:
       the message of a call woken by the stop reads 55555555555555555555555555: memory the stop freed
```

W2B-1 exists only on the first wave's tree. On a copy of `audit/silo-cli-hardening` with the test
of `after-ae3df11df.patch`:

```
$ cd engine && zig build test-command -Dtest-filter=W2B-1 --summary all
error: 'command_test.test.W2B-1: a signal that stops engine follow while it prints leaves no line cut in two' failed:
       exit 0, and the last line is cut: {"v":2,"kind":"event","data":{"seq":1100,"e
```

The same test passes on `main`, where the signal's `EINTR` makes the write go on and the line is
finished.

### W2B-1. Low, a regression of `ae3df11df`: `engine follow` stopped by a signal cuts its last JSON line and exits 0

- **Where:** `engine/src/command/command.zig` on `audit/silo-cli-hardening`: `FdWriter.put` and
  `onSignal`.
- **Cause:** the fix of CLI-AUDIT-1 does two things. A signal that comes while the command writes
  ends the process with `_exit(0)`. A write that starts after the stop writes nothing. The
  command prints through a buffer of 16 KiB, which it writes whenever the buffer is full,
  wherever a line is. So the process can end with the first part of a line written: mid-write by
  `_exit`, or between two writes once later writes are dropped.
- **When:** Ctrl-C or SIGTERM to `silo engine follow --json`, the usual way to stop it, while it
  prints a burst of events. The test stops it behind a reader that reads 256 bytes every
  millisecond.
- **What it costs:** a program that reads the lines gets half a JSON object as its last line, and
  exit 0 says all went well. `jq` fails on it. Before the fix every line was whole.
- **Reproducer:** `after-ae3df11df.patch`, test "W2B-1".
- **Fix, added to the same patch by the commit that fixes the bugs:**
  - After a stop, `put` writes only the rest of a line already begun, then nothing.
  - The signal no longer calls `_exit`. It arms `alarm(1)`, and `SIGALRM` ends the process with
    0, so a reader that does not read still cannot hold the command more than a second.
  - The CLI-AUDIT-1 test still passes, and so do the other signal and follow tests (5 of 5, and
    4 runs in a row of W2B-1 and CLI-AUDIT-1).
  - The patch applies with `git apply` once `audit/silo-cli-hardening` is merged.

### W2B-2. Low: a call an engine took whole is reported as `version_unsupported`, `unauthenticated` or `protocol_violation`

- **Where:** `engine/src/client/client.zig`, `Client.send`, the `reconnect` errors, on both
  `main` and the first wave's tree.
- **Cause:** after a drop, `send` connects again. Track 3 made `EngineUnreachable` there honest:
  `OutcomeUnknown` once a try wrote the call whole, `EngineUnreachable` before. The other ways a
  connection can fail to open are still returned as they are: another version
  (`VersionUnsupported`), another user's process (`Unauthenticated`), or a broken welcome
  (`ProtocolViolation`). Each says something about the engine now at the socket. None says
  anything about the engine that read the call and went away, which may have carried it out.
- **When:** the engine is replaced while a call is under way, for example when the app updates
  `silo-engine` while `silo secrets add` waits for its reply.
- **What it costs:** the caller is told the call failed for a reason that does not involve its
  outcome. A script, or the app, that sends it again once versions match carries it out twice:
  a second checkpoint, a second computer. The header promised `SILO_OUTCOME_UNKNOWN` for any call
  that may have been carried out.
- **Reproducer:** `engine/test/c_api_test.zig`, "W2B-2". A scripted engine takes the call whole
  and closes, and the next hello is refused with `version_unsupported`.
- **Fix:** those three errors become `OutcomeUnknown` when `last_sends > 0`. The header says so.

### W2B-3. Low: a snapshot waits behind a follow that connects again to an engine that does not answer

- **Where:** `engine/src/client/c.zig`, `silo_engine_follow` and `followerOf`. This is item 9 of
  the 30 November audit, which the first wave left open.
- **Cause:** `silo_engine_follow` waits for events without `follow_mutex`, but it then calls
  `Follower.poll` under that lock. When the follower's connection has dropped, `poll` connects
  again and waits for the welcome and the whole state. A snapshot takes the same lock. The header
  promises that a follow "never holds up `silo_engine_snapshot` while it waits", and the comment on
  `follow_mutex` promises it is "never held while waiting for the engine". Neither holds there.
- **When:** the follower's connection drops while the engine takes connections and does not
  answer them. That is the case when the engine is stopped in a debugger, held in a long flush,
  or busy with a long read: its loop is one thread, and a read of the whole record can take
  seconds (hardening item 1 of 30 November).
- **What it costs:** the snapshot waits for the client's I/O time limit, 30 s, and for another
  30 s if the welcome comes but the state does not. If the app asks for a snapshot on its main
  thread, the app hangs for that long. A follow whose follower is being made by a snapshot waits
  the same way.
- **Reproducer:** `engine/test/c_api_test.zig`, "W2B-3".
  - A `FakeEngine` serves the first snapshot, then stops.
  - A socket that never accepts takes its place.
  - A follow sees the drop, and the next follow connects again.
  - A snapshot on another thread must return within 1 s.
- **Fix, the lock split:**
  - Everything that waits for the engine runs under `wait_mutex` alone: the wait, the
    connection made again, and the reads.
  - `follow_mutex` now guards only `follower` being set, `shown` and `owes_resync`.
  - `shown` is the state a snapshot hands out. It is a `core.projection.Follower`, set with
    `resetTo` from the follower's view at the end of every follow, whether the poll applied
    events, started again, or failed.
  - A follower is made without the lock. If another call made one meanwhile, that one is kept.
  - Why the order stays right: a snapshot taken while a follow polls hands out the state before
    the poll, and the follow then hands out the events after it.
  - Cost: `shown` is 1.75 MiB for each handle that follows. A `Projection` is 877 KiB. A plain
    copy would cost half as much, but the source check refuses `copyFrom` outside the core
    (`projection_mutation`), and the core's follower is the one place allowed to change what a
    client shows.

### W2B-4. Low: a peer that ends its side for writing loses the answers it is owed, even of a call carried out

- **Where:** `engine/src/loop/server.zig`, `onReadable`.
- **Cause:** a read of 0 bytes between frames closes the connection at once
  (`// between frames that is a goodbye`). Answers still waiting in the connection's queue, more
  than the socket's buffer took, are thrown away. A peer that called `shutdown(SHUT_WR)` still
  reads, and is owed them.
- **When:** a script that writes its frames and ends its input, as
  `printf … | nc -U -N engine.sock` or `socat` do, with answers larger than the socket's buffer:
  a snapshot, a page of the record, an export's text, or many pipelined reads. `silo` and the
  library never do this.
- **What it costs:** the answers are cut short. A call carried out and made durable is never
  answered. Live: 1,723 of 2,000 status reads were answered, and the call after them, which set a
  computer up, was never answered.
- **Reproducer:** `engine/test/auth_hostile.zig`, "W2B-4".
- **Fix:**
  - Such a connection becomes `draining`: nothing more is read, and only `POLLOUT` is waited for.
  - Once its queue is sent, it is closed. A `POLLHUP` or `POLLERR` closes it.
  - It follows no more.
  - It is dropped once it has taken nothing for `io_timeout_ms`.
  - A peer that ends its side with nothing owed is closed at once, as before.

### W2B-5. Low (latent), a use-after-free: a call woken by `silo_client_deinit` returns a message the stop already freed

- **Where:** `engine/src/client/c.zig`, `silo_client_deinit` and `newBufLocked`.
- **Cause:** `silo_client_deinit` wakes every call under way. It waits until each has released
  its handle, then frees every buffer the library holds. A woken call makes its failure's
  message (`handle_closed`) before it releases its handle. So that message is in the table the
  stop frees, and it reaches the caller freed.
- **When:** the header allows it: "`silo_client_close` and `silo_client_deinit` may be called
  while another thread is in a call: that call is woken and returns a failure". The app's own
  wrapper (`SiloLibrary.shutdown()`) waits for every call before it stops the library, so the app
  does not reach it today. Any other caller that follows the header does.
- **What it costs:** the caller reads freed memory where its message should be. If the library
  is started again before the caller frees the buffer, `silo_buf_free` can free a buffer of
  someone else's at the same address.
- **Reproducer:** `engine/test/c_api_test.zig`, "W2B-5". A follow waits on another thread, the
  library is stopped, and the follow's message reads `0x55`, the test allocator's mark of freed
  memory.
- **Fix:** while the library stops, `newBufLocked` makes no buffer. A woken call returns its
  failure with no message, `{NULL, 0}`, which `silo_buf_free` takes. The header says so.

## The socket attacked live

Each probe ran against the real loop (`support.Running`, the mock driver), from raw sockets, in a
copy of the tree. They are not part of this branch, except W2B-4.

| Probe | Result |
|---|---|
| 200 reads written back to back in one `write` | Every one answered, in order |
| A hello sent one byte every 2 ms | Welcomed |
| 10 bytes of a frame, then nothing (`io_timeout_ms` 400) | Closed after 402 ms, as a bad frame |
| A peer that sends 120,000 reads and never reads, beside a caller | The caller's worst answer took 0 ms. The flooder was closed as too slow after 6.7 MB, once its queue held 8 MiB |
| 600 connections opened and closed: bare, with 7 bytes, with a whole hello | No slot leaked: 60 new connections then took slots without closing an idle one (`closed_idle` 0). 38 of the 600 `connect`s were refused, because the listen backlog of 64 filled |
| 2,000 reads, then `SHUT_WR` | 1,723 answers: W2B-4 |

Read and found sound:

- Frames are read only up to their announced size, so pipelined frames never spill into one
  another.
- Header checks come before any body is kept. CRC, version and magic are checked before the
  hello.
- Every socket of the loop is non-blocking, and both platforms keep SIGPIPE away.
- The out queue is bounded per connection. Followers past 56 are evicted, and 8 slots stay for
  callers.
- No path of `onFrame` uses a connection's frame after a reply closed the connection.
- A failed allocation on accept, on a queue, on a read's answer and on an export closes that
  connection and frees what it held.

## The C interface and the exports

Checked and sound:

- Null pointers and `{NULL, n}` strings are refused by name, and `{NULL, 0}` is the empty text.
- Lengths are bounded before any copy (`SecretValue`, hosts, `Path`), and no `u32` or `usize`
  is truncated.
- A buffer freed with another length stays whole.
- A handle is never issued twice.
- A call queued behind a close never reaches the engine.
- No path puts a reply or a request on a 512 KiB stack.
- Exports:
  - A temporary file is made with `O_EXCL | O_NOFOLLOW` and renamed over.
  - The swap of a bundle is checked again after it is made, and undone when what it took was
    not a bundle.
  - FIFOs, devices, links and the data directory reached through another case are refused.
- Markdown and JSON lines:
  - C0 and C1 controls (`0xC2 0x9B` among them), DEL, bytes that are not UTF-8, overlong forms
    (`0xC0 0x9B`), U+202E, U+2066–U+2069, tags and variation selectors are escaped in every
    field.
  - Backticks widen a code span's fence, and `|` and `<` are escaped.
  - A record line nested past 32 levels is refused before it is rendered, so the recursive
    JSON writer never meets one.

## Hardening recommendations, by priority

1. **Write exports through directory descriptors** (D2 of the first wave, still open). It is the
   one race left in the export path.
2. **Bound the engine's memory for answers waiting to be sent, in all.** Each connection may hold
   8 MiB (`out_queue_max`), and there are 64 slots, so 512 MiB in all. A same-user peer can fill
   them with text exports of up to 4 MiB that it never reads.
3. **Say in the plan what the end of a peer's side means** (see Plan challenges). W2B-4's fix is
   one reading of it.
4. **A burst of connections fills the listen backlog of 64.** On a Mac, `connect` is then refused
   at once, and the client retries for up to 5 s (50 tries, 100 ms apart). A larger backlog, or
   accepting more than 16 connections a turn, would make room.
5. **Run the server's socket path under failed allocations** (`oom_test.zig` still says it does
   not). Everything above was read, not run, under failed allocations.

## Plan challenges

- **`mvp-api` does not say what the end of a peer's side means.**
  - The engine took a read of 0 bytes as a goodbye and threw away what it still owed.
  - Unix sockets let a peer end its side and keep reading, and scripts do that.
  - The engine's own promise is to answer a call once it is durable.
  - Recommended: the protocol says that a peer that ends its side between frames still gets
    every answer it is owed, then the connection closes. That is what W2B-4's fix does.
- **The header promises that `silo_client_deinit` may run while calls are under way.** The fix of
  W2B-5 keeps the promise by giving those calls no message. The app's wrapper does not rely on
  it. If no caller ever needs it, the simpler rule is the one the app already follows: stop the
  library only once every call has returned.
- **`engine follow`'s exit after a signal.**
  - It is 0 even when the command could not finish its last line for a reader that does not
    read: the alarm of W2B-1's fix ends it after a second.
  - Exit 0 is what the first wave chose for a stop.
  - A program that must know whether its last line is whole cannot tell from the exit code. A
    distinct code for "stopped with a line cut" would let it.

## What was verified, and what was not

Verified:

- The four fixes of the first wave, in a copy of its tree, by the cases in the table above, the
  first wave's own tests, and W2B-1.
- Each of W2B-2 to W2B-5 by a test that fails on `main` and passes with its fix. W2B-1 by a test
  that fails on the first wave's tree and passes with its patch.
- The socket probes above, live against the real loop.
- The source check, and the suites the fixes touch (see the commit that fixes them).

Not verified:

- Linux. Everything ran on one Mac.
- Whether Linux reports `POLLHUP` for a peer that ended only its side. The draining connection
  waits only for `POLLOUT` on both platforms. On a Mac it gets every answer, as W2B-4 shows.
- The server's socket path under failed allocations.
- The real `silo-engine` with a real driver; fuzzing (`--fuzz`), the simulators' long sweeps
  and `loop-sim`.
- D2 (exports written through a path a link could replace), which was not tried again. No
  computer shares files with the Mac yet.
- `recorder.zig`, `store.zig`, `secret_vault.zig`, `datadir.zig`, `source_check.zig` and
  `engine/sim/`: another track audits them.
