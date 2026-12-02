# The engine's system calls, its simulated machine, its program and its drivers (Wave 4C)

Agent, 1–2 December 2026, on `main` at `2b847a3b7`, on polarzero's Mac (macOS 26, APFS). A line
by line read of `engine/src/io/sys.zig`, `engine/src/io/sim_sys.zig`, `engine/src/main_engine.zig`
and `engine/src/drivers/driver.zig`, with the code of `loop/` that calls them, and a patch for
Wave 3's W3-2 against Wave 2B (`f1b610751`).

## Verdict

`sys.zig` handles partial reads and writes, `O_NOFOLLOW`, file modes and `F_FULLFSYNC` correctly,
and closes every descriptor on every failure path. `sim_sys.zig` models a disk's crashes more
harshly than APFS does, so `loop-sim` is sound for what it covers. The bugs are where the
simulated machine stops: at the process. The engine's program does not make sure descriptors 0,
1 and 2 are open, so its own messages can land in its log. Its lock is a file that, once removed,
lets a second engine run on the same data. And a test driver hands an observation to a sink the
engine already took back.

| Severity | Id | What happens | Where | Now |
|---|---|---|---|---|
| Medium | W4C-1 | `silo-engine` started with standard output and error closed writes its own messages into `engine/log`. A failure message lands inside a slot the engine acknowledged, and the next start stops with `log_damaged` | `engine/src/main_engine.zig:61-126` | Fixed in the follow-up commit |
| Medium | W4C-2 | Removing `engine/lock` while an engine runs lets a second engine start on the same data directory, take its socket and rewrite its log | `engine/src/loop/datadir.zig:155-165`, `engine/src/io/socket.zig:48` | Not fixed: the fix is a design choice. Reproducer in `deferred/` |
| Low | W4C-3 | `MockDriver.observe` puts an observation into a sink after `attach(null)` returned, when the engine frees the sink | `engine/src/drivers/driver.zig:326-331` | Fixed in the follow-up commit |
| Low | W4C-4 | SIGTERM or SIGINT before `Engine.start` returns kills the engine by the signal instead of stopping it, and SIGPIPE is not ignored until then | `engine/src/main_engine.zig:100-113` | Not fixed. Read in the code, not shown by a test |
| Low | P4, already reported | A FIFO in place of `LAYOUT` or `engine/seal.key` hangs the start for ever | `engine/src/io/sys.zig:55-98` | Still on `main`: shown again below. Its fix belongs to the audit that found it |

W3-2, `close()` not waking a snapshot or a follow whose follower is still connecting, has a
patch against `f1b610751`: [`w3-2-connecting-follower-against-f1b610751.patch`](w3-2-connecting-follower-against-f1b610751.patch).
Before it, the call returned 29,998 ms after the close; after it, 0 ms.

## Confirmed bugs

### W4C-1. Medium: the engine's messages are written into its log when it starts with standard output and error closed

**Where.** `main` in `engine/src/main_engine.zig:66-126`. `say()` writes to descriptor 2.

**Root cause.** `open()` returns the lowest free descriptor. A process started with descriptors 1
and 2 closed gives the engine's first files those numbers: the lock takes 1 and the log takes 2.
Every `say()` then writes into `engine/log` at that descriptor's file offset. The slots are
written with `pwrite`, which does not move the offset, so the first message, `running, data at
…`, lands at offset 0, and a failure message lands right after it, inside slot 0. The command
line `silo` already guards against this (`engine/src/command/command.zig:279-284`: "else the
engine's socket could take its number"). `silo-engine` does not.

**When.** The Mac app does not start the engine; the user does, from a terminal, a script, a
launchd agent or a supervisor. `silo-engine >&- 2>&-`, a daemon script that closes its standard
descriptors, or a parent that spawns it with them closed all do it. launchd itself opens
`/dev/null` on them.

**Reproduced with the real program.** Started with descriptors 1 and 2 closed:

```
$ silo-engine --data $D 1>&- 2>&- </dev/null &
$ lsof -p $PID
0r CHR /dev/null
1u REG …/d2/engine/lock
2u REG …/d2/engine/log
$ xxd $D/engine/log | head -1
00000000: 7369 6c6f 2d65 6e67 696e 653a 2072 756e  silo-engine: run
```

Then one call the engine acknowledged, and a write that fails (the history's record directory
made read-only, so that setting up a second computer cannot make its record directory):

```
$ silo computers setup first open --data $D
Started operation 1: computer 1 is being made.
$ chmod 0500 $D/record/h…; silo computers setup second open --data $D
silo: The call was sent and the engine went away before it answered: …
$ xxd -s 0x50 -l 0x30 $D/engine/log
00000050: 93cb 7936 7c15 0173 696c 6f2d 656e 6769  ..y6|..silo-engi
00000060: 6e65 3a20 7772 6974 655f 6661 696c 6564  ne: write_failed
$ chmod 0700 $D/record/h…; silo-engine --data $D
silo-engine: log_damaged
```

The engine's own `write_failed` overwrote bytes 0x57–0x71 of slot 0, the slot of the call it had
acknowledged, and the engine no longer starts on that data directory. A panic message would land
the same way.

**Reproducer in the tree.** `main_engine.zig`, "a file the engine opens never takes descriptor 0,
1 or 2, though it started with them closed". A child process closes 1 and 2, runs
`hardenProcess()` as `main` does first, and opens a file. On `main`:

```
error: 'main_engine.test.a file the engine opens never takes descriptor 0, 1 or 2, though it started with them closed' failed:
       the engine's first file took descriptor 1: what it says on standard error is written into it
```

**Fix (follow-up commit).** `sys.openStandardFds()` opens `/dev/null` on each of 0, 1 and 2 that is
closed, and `hardenProcess()` calls it before anything else. The simulated machine hands out
descriptors from 3 (`sim_sys.zig:191`), so `loop-sim` could not see this.

The same run with the fixed program: descriptors 0, 1 and 2 are `/dev/null`, the lock takes 3,
the log holds no text of the engine after the failed write, and the next start runs:

```
0r CHR /dev/null
1u CHR /dev/null
2u CHR /dev/null
3u REG …/d6/engine/lock
$ silo-engine --data $D
silo-engine: running, data at …/d6
```

### W4C-2. Medium: a second engine runs on the same data once `engine/lock` is removed

**Where.** `openWithSys` in `engine/src/loop/datadir.zig:155-165`, then `listen` in
`engine/src/io/socket.zig:42-61`.

**Root cause.** "One engine at a time" rests on `flock` of the file `engine/lock`. A lock taken
with `flock` belongs to the file, not to its name. Once the name is removed, the next engine
creates a new file under it, locks that one, and starts. Its `listen` then removes the running
engine's socket file and binds its own, so every client now reaches the second engine. Its start
also writes `engine/log` again under a new entry and saves the state, while the first engine still
writes its slots into the old log file and saves into the same `engine/state.a` and `state.b`.
A file named `lock` is what people remove when a program says it is already running.

**Reproduced with the real program:**

```
$ silo-engine --data $D &
$ silo-engine --data $D
silo-engine: engine_already_running
$ rm $D/engine/lock; silo-engine --data $D &
silo-engine: running, data at …/d4
$ pgrep -f "silo-engine --data $D" | wc -l
2
```

**Reproducer.** [`deferred/lock_removed_test.zig`](deferred/lock_removed_test.zig), run at the end
of `engine/test/engine_test.zig`:

```
error: 'engine_test.test.W4C-2: a data directory whose lock file was removed while an engine holds it takes no second engine' failed:
       a second engine took the data directory: it locked a new lock file
```

It is not in the tree: the fix is a choice, and a failing test would leave `zig build test` red.

**Why it is not fixed here.** Checking after `flock` that the name still points to the locked file
does not help: the second engine's file is the one under the name. The choices, for the owner or
the agent who takes it:

- the engine checks at each save, or each turn of its clock, that `engine/lock` still names the
  file it locked, and stops by name when it does not;
- `socket.listen` connects to the socket file before it removes it, and refuses to start when an
  engine answers there. The data directory is checked before the socket, so this probe has to
  run right after the lock, before `Store.open` rewrites the log;
- the lock is taken on the `engine/` directory itself, which cannot be removed while it holds
  files. Removing the whole `engine/` directory would still split the engines.

The first two together cover every case found here.

### W4C-3. Low: a mock driver's observation reaches a sink the engine already took back

**Where.** `MockDriver.observe`, `engine/src/drivers/driver.zig:326-331`.

**Root cause.** It reads the sink under its lock, unlocks, and only then calls
`sink.observe`. `Engine.deinit` calls `attach(null)` first and then frees the engine, which holds
the sink. An observation under way at that moment writes into freed memory, and signals a wake
pipe that is closed, or whose number another file already took. `Driver.attach_fn` says "a
driver that answers later never holds a sink that is gone". The real libkrun driver will copy
this driver's pattern.

**Reproducer in the tree.** `driver.zig`, "a mock driver's observation under way holds up the
engine taking its sink back". The test holds the sink's lock, so an observation waits for it,
then calls `attach(null)` on another thread. On `main`:

```
error: 'driver.test.a mock driver's observation under way holds up the engine taking its sink back' failed:
       the sink was taken back while an observation was still to be put in it
```

**Fix (follow-up commit).** `observe` keeps the driver's lock until the observation is in the sink,
as `release` already does. The lock order stays driver, then sink, everywhere.
`Driver.attach_fn` now says that `attach(null)` returns only once no call into the sink is under
way.

### W4C-4. Low: a termination signal during start kills the engine instead of stopping it

**Where.** `engine/src/main_engine.zig:100-113`.

**Root cause.** The handlers for SIGTERM and SIGINT, and the SIG_IGN of SIGPIPE, are set after
`Engine.start` returns. Start opens the data, replays the log and saves the state. A SIGTERM in
that time takes the default action, so the engine dies with status 143 rather than stopping
cleanly. Nothing durable is lost: start is safe against a crash at any call, and `loop-sim` checks
that. A `say()` to a standard error that is a closed pipe raises SIGPIPE, which kills the process
before it can return its exit code 1 or 2. SIGHUP is never handled: closing the terminal kills the
engine. The handlers have `flags = 0`, without `SA_RESTART`. On a network volume, a signal can then
make `rename`, `unlink`, `stat` and the other calls that `sys.zig` does not retry fail with `EINTR`,
which the engine takes for a failed write. On APFS these calls do not wait in a way a signal can
cut short.

**Not shown by a test.** The window is a few milliseconds of start.

**What would fix it.** Ignore SIGPIPE and install the handlers before `Engine.start`, with
`SA_RESTART`. The handler sets an atomic "stop asked", and `main` stops at once after start when
it is set. `running` becomes an atomic. Whether SIGHUP stops the engine is the owner's choice.

### P4, already reported: a FIFO in place of a file hangs the start

Audit P4 (`audit/engine-persistence-verification`,
`research/2026-12-01-engine-crypto-sim-sourcecheck-audit`) is still on `main`. Shown again on
`2b847a3b7`, each file replaced by a FIFO of mode 0600:

```
LAYOUT as a FIFO: engine still starting after 1.5 s (hung); output: ''
engine/seal.key as a FIFO: engine still starting after 1.5 s (hung); output: ''
run as a FIFO: engine exited: silo-engine: insecure_permissions
```

Every other call of `sys.zig` was checked for the same hang. None has it: `openDir`, `flushDir`
and `filesAmong` open with `O_DIRECTORY`, so a FIFO fails with `ENOTDIR`; `listDir`'s `opendir`
does the same; `stat`, `unlink`, `rename`, `mkdir` and `realpath` open nothing. A device node
cannot be made without root, and `open` of a socket file fails at once.

## W3-2: the patch against Wave 2B

**The bug.** In `followerOf` (`engine/src/client/c.zig`, Wave 2B) the first snapshot or follow of
a handle makes its follower: it connects, says hello and reads the whole state, each with the
client's I/O time limit of 30 s. The follower is stored in the handle only after that, so a close
in that time could not reach it.

**The fix.**
- `Follower.open` is split into `Follower.create`, which allocates and does not connect, and
  `Follower.connect`. `open` is both, as before.
- `followerOf` creates the follower and lists it in the handle's entry under `g.mutex`, then
  connects it, then takes it out of the list. `interrupt` cancels every follower in the list as
  well as the stored one.
- A close before the follower is listed is seen under the same lock. A close after it connected
  is seen when it is stored, as before. Two calls making a follower at once are both listed and
  both woken.

The list lives on the stack of the call that makes the follower. Nothing is allocated for it.

**The reproducer**, `test/c_api_test.zig` in the patch, "W3-2: a close wakes a snapshot, and a
stop a follow, whose follower is still connecting". After two handles are opened, the engine
stops, and a socket that takes connections and never answers stands in its place. The first
handle's snapshot is woken by `silo_client_close`; the second handle's follow is woken by
`silo_client_deinit` from the test's thread.

| Run, on a copy of `f1b610751` | Result |
|---|---|
| `zig build test-c-api -Dtest-filter=W3-2`, before the fix | Fails: `W3-2: the snapshot returned 29998 ms after the close, the stop took 30003 ms` |
| The same, after the fix | Passes: 0 ms after the close, 2 ms for the stop |
| `zig build check-source` | Passes: 0 refused forms, 0 files whose tests nothing runs |
| `zig build test-c-api test-engine test-auth -Drerun=true` | 57 of 57 pass (33, 16 and 8) |
| `zig build test -Drerun=true` | 459 of 460 pass, 1 skipped (the skip `main` already lists) |
| `git apply --check` on a fresh `git archive f1b610751 engine` | Applies; the result is the tested tree, byte for byte |

The patch does not apply to `main`, whose `followerOf` is older. It is for Wave 2B's commit, which
rewrites that function.

## The simulated machine against the real one

`SimSys` models what a crash keeps of the writes, lengths and directory entries that were not
flushed. It is harsher than APFS in two ways: a flushed file is lost with its entry until the
directory is flushed, and a crash may keep any subset of the changes not flushed. A process that
dies with the system's cache intact is modelled too, by a failed call and a new start on the same
machine (`store.zig`, "a start after a failed call makes what it finds durable before it commits
more"). These are what it does not model:

| The real machine | `SimSys` | What `loop-sim` cannot see |
|---|---|---|
| `open` returns the lowest free descriptor, 0, 1 or 2 when the process started with them closed | Descriptors start at 3 | W4C-1 |
| A second process, and a lock file removed under the lock | One process; no history removes the lock | W4C-2 |
| FIFOs, sockets, symbolic links, devices | Files and directories only | P4's hang; every refusal of a link (`O_NOFOLLOW`, `.symlink` in `checkPrivateDirInfo`) is never exercised |
| A signal cuts a call short (`EINTR`), on a network volume | No signals | W4C-4's `rename` or `stat` failing on a signal |
| A torn write keeps any of its 4 KiB blocks: a later block without an earlier one, or old and new blocks mixed in a write over old bytes | A first part of the write, or zeros where the file grew | A slot of the log written over an older slot (`store.zig:321`) torn with its first block old and a later one new. The slot's checksum should refuse it as a torn slot; not checked here |
| APFS is case-insensitive by default | Names compare byte for byte | Nothing today: the engine names its files in lowercase hex and decimal, and exports are checked by case (`audit/silo-cli-hardening`, D1) |
| `readdir` returns names in no set order | `listDir` sorts them | Nothing today: `recorder.listSegments` sorts, and `recording.zig` does not depend on the order |
| A directory without its search bit cannot be entered; `rename` and `unlink` need write access to the directory | Only the read and write bits of the file or directory itself | A data directory with odd owner bits fails differently on a Mac |
| `umask` reduces the modes of new files | Files 0600, directories 0700, always | Nothing: `sys.zig` creates with 0600 and 0700, which a `umask` can only reduce |
| ext4 with `data=writeback` can show another file's old bytes after a crash | Zeros | Linux only: bytes of another file in a log or a segment. APFS does not do this |
| The free functions outside `Sys`: `chmod`, `setNonBlocking`, `Wake`, `disableCoreDumps`, `getenv`, every socket call | Not simulated | The socket's `unlink`, `bind` and `chmod` (`socket.zig:48-58`) never run under `loop-sim` |

What it models as the real machine behaves: a write that fails part way (`fail_partial`), a flush
that fails and drops what it covered as Linux does after an `fsync` error (`fail_dropping`),
`ENOSPC`, `EIO` and `EROFS` as a failed call on any counted call, the two halves of a rename and of
a swap, and a wall clock set back.

**`F_FULLFSYNC` on other volumes.** `flush` never falls back to `fsync`: a volume that refuses
`F_FULLFSYNC` makes every flush `WriteFailed`, and the engine stops with `write_failed`. Tried with
the real engine on 20 MB RAM disks: on HFS+ and APFS it starts, takes a call and stops cleanly. On
FAT32 and exFAT it passes every check of the data directory and stops at `listen_failed`,
because those volumes cannot hold a Unix socket. A network volume was not tried.

## `sys.zig`, call by call

| Call | `EINTR` | Partial transfer | Links | A FIFO in its place |
|---|---|---|---|---|
| `open` | Retried | — | Last name refused (`O_NOFOLLOW`) | Read or write-only: waits for ever (P4). Read-write: opens |
| `openDir`, `flushDir`, `filesAmong` | Retried at `open`; `fsync`, `F_FULLFSYNC` retried | — | Refused | Refused (`ENOTDIR`) |
| `close` | Not retried, as it must not be: the descriptor is gone | — | — | — |
| `writeAll`, `pwriteAll` | Retried | Looped; a write of 0 bytes is a failure | — | — |
| `readFull`, `preadFull`, `readSome` | Retried | Looped to the end of the file; `readSome` once, by design | — | — |
| `flush` (`F_FULLFSYNC`, `fdatasync`) | Retried | — | — | — |
| `truncate`, `lockExclusive` | Retried | — | — | — |
| `stat`, `fstat` | Not retried | — | `stat` does not follow | Seen as `.other` |
| `mkdirPrivate`, `mkdirExclusive`, `rmdir`, `unlink`, `rename`, `renameOrSwap`, `chmod`, `realpath` | Not retried | — | `chmod` follows the last link; `realpath` follows all, by design | — |
| `listDir` (`opendir`, `readdir`) | Not retried | — | `opendir` follows the last link; `filesAmong` does not | Refused (`ENOTDIR`) |
| `sleepMs` | Returns early | — | — | — |

Every failure path closes what it opened: `Wake.init`, `filesAmong` when `fdopendir` fails,
`flushDir`, `listDir`, `writeFileAtomic` and `readFileAlloc`. Modes are given at creation (0600
and 0700), never set after, so no `umask` makes a file readable by others even briefly. The one
exception is the socket: `bind` makes it `0777 & ~umask`, then `chmod` makes it 0600. It sits in
`run/`, which is 0700, so nobody else can reach it in between. The clocks fail by name rather
than read as 0. The awake clock is `CLOCK_UPTIME_RAW` on a Mac, which stops while the Mac sleeps.

## The driver interface, for the libkrun driver

What `driver.zig` and the loop expect from a driver, as read from the code. Most of it is not
written in the interface's comments:

- **`issue` runs on the loop's thread**, between two inputs. A driver that waits in it holds up
  every client. The real driver hands the effect to its own thread.
- **`row` lives only for the call.** It points into the loop's `outputs`, or at a value on the
  stack (`server.zig`'s `run` re-issues `&op.effectRow()`). An effect handled later is copied,
  as `MockDriver` copies `row.*`. `EffectRow` holds no slice, so a copy is whole.
- **Every effect under way is issued again after a restart.** A driver answers an `EffectId` it
  has seen as the same request, across its own restarts too, since a helper process may already
  have done it.
- **One result per effect.** The sink keeps exactly one place per operation (`results_capacity
  = core.limits.operations`). A driver that answers twice, as an at-least-once helper would, can
  fill it, and `complete` then returns `Full` for another operation's answer. `LocalDriver` counts
  such a refusal in `dropped`, and that operation stays under way until the next start.
- **Observations have 64 places.** When they are full, `observe` returns `Full`, and nothing
  tells the driver when there is room again. `link_requested` can be dropped, because the program
  asks again. `port_finished` cannot be dropped: no one sends it again, and the port stays open in
  the state. The driver keeps it and tries again.
- **`attach(null)` returns only once no call into the sink is under way** (W4C-3). After it, the
  engine frees the sink and closes its wake pipe.
- **Locks.** A driver's own lock is taken before the sink's. The loop never holds the sink's
  lock while it calls the driver.
- **`unavailable`** is read on the loop's thread. A driver that counts it from its own threads
  makes it an atomic.

## Hardening, not fixed here

1. W4C-2: one of the choices listed above.
2. W4C-4: handlers and SIGPIPE set before `Engine.start`, with `SA_RESTART`, and `running` made
   atomic.
3. Retry `EINTR` in `stat`, `fstat`, `mkdir`, `rmdir`, `unlink`, `rename`, `renameOrSwap`,
   `fchmodat` and `realpath`, and let `sleepMs` sleep what is left.
4. `sys.chmod` with `AT_SYMLINK_NOFOLLOW`, and `listDir` through `openDir` and `fdopendir` as
   `filesAmong` reads, so both refuse a link the same way.
5. `Wake.init` makes its pipe, then sets `FD_CLOEXEC`. A helper started by another thread in
   between inherits it. This matters once a driver starts processes; on Linux `pipe2` does both at
   once.
6. A scope's directory (`record/h…/c…`) is checked with `stat` only: not its kind, owner or mode,
   as `datadir.zig` checks `engine/`, `record/` and `run/`. Nobody else can reach it through
   `record/`, which is 0700, so this is consistency, not a hole.
7. On FAT32 and exFAT the engine stops with `listen_failed`, after it wrote its log and state
   there. A failure that names the volume, or a socket kept elsewhere, would tell the user why.
8. The driver contract above, written into `driver.zig`'s comments.

## Plan challenges

### `core-and-its-loop-simulated`: the simulated machine stops at the process

The decision is to run the loop on a simulated machine, and `loop-sim` does that well: no bug
found here is in what it models. W4C-1, W4C-2, W4C-4 and P4 are all at the edge it does not
model: the descriptors a process starts with, a second process, a signal, the kind of file at a
path. One case: W4C-1 makes the engine refuse its own data after one failed write, and no
simulator can show it, because `SimSys` hands out descriptors from 3. What I would add to the plan:
a check that runs the built `silo-engine` as a process under hostile launches. That means
standard descriptors closed, a second engine with the lock file removed, a FIFO in place of each
file, and SIGTERM at each step of start. Each would have caught one bug of this report.

### `engine-shape`: an observation that changes the state cannot be refused

The decision says a driver reports what it notices as an observation. `driver.zig` refuses one
when its 64 places are full, and says "its driver decides: what a program inside asked for, it may
ask again". That holds for `link_requested`. It does not hold for `port_finished`: it is the
driver's own report that a one-shot callback port ended, and no program sends it again. If it is
refused and the driver does not keep it, the port stays open in the state. What I would put in
its place: an observation that changes the state gets a place kept for it, as a result has one
per operation. Ports are bounded by `core.limits`, so this is one place per port.

## Fixed in the follow-up commit

| Id | Change | Shown by |
|---|---|---|
| W4C-1 | `sys.openStandardFds()` opens `/dev/null` on each of descriptors 0, 1 and 2 that is closed. `hardenProcess()` calls it first, before core dumps are turned off and before anything is opened. A failure to open them stops the program with exit 1 | Its test in `main_engine.zig` passes; the real program started with 1 and 2 closed keeps its log clean and starts again after a failed write |
| W4C-3 | `MockDriver.observe` keeps the driver's lock until the observation is in the sink. `Driver.attach_fn` says that `attach(null)` returns only once no call into the sink is under way | Its test in `driver.zig` passes |

W4C-2, W4C-4 and P4 are not fixed: see each one above.

Runs on the fixed tree, on this Mac:

| Command, in `engine/` | Result |
|---|---|
| `zig build test -Dtest-filter="descriptor 0, 1 or 2" -Dtest-filter="holds up the engine taking its sink back"`, on `main` with the reproducers alone | Both fail, with the messages quoted above |
| The same, with `-Dtest-filter="core file" -Drerun=true`, after the fixes | 11 of 11 pass |
| `zig build check-source -Drerun=true` | Passes: 0 refused forms, 0 files whose tests nothing runs, 0 skips not listed |
| `zig build test -Drerun=true` | 456 of 457 pass, 1 skipped (a skip the source check lists) |
| `zig build sim -Drerun=true` | Seeds 1 to 16, 20,000 steps each: every law held over 229,527 inputs |
| `zig build loop-sim -Drerun=true` | 10,653 runs, 10,629 faults struck, 436,993 inputs acknowledged, every property held |

## What was verified, and what was not

**Verified, on this Mac:**
- W4C-1 with the real `silo-engine`, end to end, and by its test, failing on `main`;
- W4C-2 with two real `silo-engine` processes, and by its test, failing on `main`;
- W4C-3 by its test, failing on `main`;
- P4 with the real `silo-engine`;
- the W3-2 patch by its test before and after, and by the runs in its table;
- `F_FULLFSYNC` on HFS+, APFS, FAT32 and exFAT RAM disks;
- the fixes of W4C-1 and W4C-3 by the same tests, by the real program for W4C-1, and by the runs
  in the table above.

**Not verified:**
- W4C-4, read in the code only;
- `EINTR` on a network volume. None was available;
- how the log's slot checksum handles a slot torn with an old first block and a new later one.
  That is reasoned from the model, not tested;
- Linux. Everything ran on macOS 26 only;
- the libkrun driver, which does not exist yet: its section is what the interface expects of it.
