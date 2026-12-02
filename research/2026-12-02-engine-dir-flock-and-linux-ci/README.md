# The engine's lock on its data directory, and the engine on Linux

2 December 2026, on `main` at `2b847a3b7`, on polarzero's Mac (Zig 0.17.1) and on the Linux test
machine (Ubuntu 26.04, x86_64, glibc 2.43, Zig 0.17.1). Branch `fix/engine-dir-flock-and-linux-ci`.
Its first commit holds the failing tests and what was found; the second, the fixes.

## What was found

| Id | What | Where |
|---|---|---|
| W4C-2 | Removing `engine/lock`, `engine/`, or moving `engine/` while an engine runs lets a second engine start on the same data directory | `engine/src/loop/datadir.zig:155-165` |
| W4C-2b | An engine whose whole data directory is moved or removed runs on, and a clean stop then saves into whatever is at the path | `engine/src/loop/runtime.zig`, `engine/src/loop/server.zig` |
| L-1 | The engine does not compile for Linux with Zig 0.17.1, on `main` (4 errors) and on `chore/unify-engine-hardening` (5) | `engine/src/io/sys.zig` |
| L-2 | On Linux, `silo secrets add` at a terminal writes 16 bytes past the terminal settings it reads, on its stack, and aborts | `engine/src/command/secret_input.zig` |
| L-3 | On Linux, the C API tests that run on a thread with an app's stack crash: glibc takes 256 KiB of each thread's stack for Zig's signal stack | `engine/test/c_api_test.zig` |

L-2 and L-3 showed only once L-1 was fixed and the tests ran on Linux.

### W4C-2: a second engine on the same data

The engine takes `flock` on the file `engine/lock`. A `flock` lock belongs to the open file, not
to its name. Once the name is removed, the next engine makes a new file under it, locks that one,
and starts.

Two real `silo-engine` processes, built from `main`
([`two-engines.sh`](two-engines.sh), [`raw/before-two-engines.log`](raw/before-two-engines.log)):

```
rm-lock: engine 2 RUNS
rm-socket: engine 2 refused: silo-engine: engine_already_running
rm-lock-and-socket: engine 2 RUNS
rm-rf-engine: engine 2 RUNS
mv-engine: engine 2 RUNS
mv-data: engine 2 RUNS; engine 1 still RUNS 12 s after its data directory left its path; engine 2's socket is there
rm-rf-data: engine 2 RUNS; engine 1 still RUNS 12 s after its data directory left its path; engine 2's socket is there
```

### W4C-2b: an engine whose data directory left its path

When the data directory itself is moved or removed, a second engine on the path shares no file
with the first, as the Mac probe of 1 December found
(`research/macos-security-apfs-probes`, probe 3). But engine 1 runs on, where no client finds it,
and it still writes some files by path. In the simulated machine, after `mv /data /data.moved`
and a second engine started on `/data`, engine 1's clean stop wrote its saved state into the
second engine's `/data/engine/`.

### The tests that fail on `main`

`zig build test -Dtest-filter=W4C-2` ([`raw/before-w4c2-tests.log`](raw/before-w4c2-tests.log)):

```
error: 'datadir.test.W4C-2: a second engine is refused whatever is removed or moved inside the data directory' failed:
       remove_lock_file: a second engine took the data directory
       remove_engine_dir: a second engine took the data directory
       move_engine_dir: a second engine took the data directory
error: 'runtime.test.W4C-2: a runtime whose data directory was moved or removed stops at its next tick or input, and writes nothing there after' failed:
       moved: the call failed with WriteFailed
       moved: the runtime went on after its data directory left its path
       removed: the call failed with WriteFailed
       removed: the runtime went on after its data directory left its path
       replaced: the call failed with WriteFailed
       replaced: the first runtime wrote under the path it no longer owns
       replaced: the runtime went on after its data directory left its path
error: 'engine_test.test.W4C-2: a second engine is refused whatever is removed or moved inside the data directory' failed:
       remove_lock_file: a second engine started on the same data
       remove_lock_file_and_socket: a second engine started on the same data
       remove_engine_dir: a second engine started on the same data
       move_engine_dir: a second engine started on the same data
error: 'engine_test.test.W4C-2: an engine whose data directory is moved or removed stops by name, and leaves the path to whoever is there' failed:
       moved: the engine returned by itself: false, with no failure
       removed: the engine returned by itself: false, with no failure
       replaced: the engine returned by itself: false, with no failure
```

The first two run on the simulated machine (`io/sim_sys.zig`, which gains `moveDurable`, a move
made by a user). The last two run the real engine on real files.

### L-1: the engine on Linux

`zig build install -Dtarget=x86_64-linux-gnu`, and the same for `aarch64-linux-gnu`
([`raw/`](raw/)):

```
src/io/sys.zig:297:17: error: type 'void' not a function    c.fstatat, in stat
src/io/sys.zig:311:10: error: type 'void' not a function    c.fstat, in fstat
src/io/sys.zig:502:21: error: type 'void' not a function    c.fstatat, in filesAmong
src/io/sys.zig:541:18: error: type 'void' not a function    c.getentropy, in randomBytes
```

`chore/unify-engine-hardening` (`d06b90227`) adds a fifth, `c.fstat` in its new `regularFile`
(`sys.zig:108`).

These are real failures on `ubuntu-latest`, not differences of a cross build: a native build on
the Linux machine fails the same way. In Zig 0.17.1's `lib/std/c.zig`, for `.linux`:

- `fstat` and `fstatat` are `{}`, and `Stat` is `void`, for every libc and every version: Zig's
  `std.c` leaves glibc's `struct stat` out on Linux, whose layout differs by architecture, and
  gives `statx` instead;
- `getentropy` is `{}` unless the ABI is Android: Zig does not declare glibc's;
- `getrandom` is declared for glibc 2.25 and later, `arc4random_buf` for glibc 2.36 and later.

CI runs `tools/ci/check.sh` on `ubuntu-latest`, whose engine part starts with a native
`zig build`. That build meets the same `std.c` and fails the same way.

### L-2 and L-3: the tests on Linux

With L-1 fixed, `zig build test` on the Linux machine: 451 of 462 passed, 1 skipped, 10 crashed
([`raw/linux-native-before-l2-l3.log`](raw/linux-native-before-l2-l3.log)).

Six are the prompt tests of `command_test`. In Zig 0.17.1, `std.c.termios` on Linux is the
kernel's layout, 19 control characters (44 bytes with its two speeds), but `std.c.tcgetattr` is
glibc's, which writes glibc's own layout, 32 control characters (60 bytes). The stack canary
catches it:

```
error: 'command_test.test.the prompt turns the echo off before it asks, ...' terminated with signal ABRT with stderr:
       Illegal instruction at address 0x11c6a14
       std/debug/no_panic.zig:10:5: 0x11c6a14 in call (compiler_rt)
       ...
       src/command/calls.zig:467:36: 0x10c1f93 in secretsAdd (test)
           const value = secret_input.read(&buf, source, world.err, name) catch |err| switch (err) {
```

That is `silo secrets add` itself, not only the tests' helpers: on Linux the command aborts at the
prompt. A test of `io/sys.zig` that reads a terminal's settings into a struct with 64 marked bytes
after it, run with glibc's calls, finds 16 of them written:

```
instead found this:
00 00 00 00 00 00 00 00  00 96 00 00 00 96 00 00
A5 A5 A5 A5 A5 A5 A5 A5  A5 A5 A5 A5 A5 A5 A5 A5
```

The other four are the `c_api_test` tests that run on a thread with the 512 KiB stack an app's
thread has on macOS, and on half of it. Zig's standard library gives every thread it starts a
256 KiB signal stack, as a thread-local variable (`std.options.signal_stack_size`, `1 << 18`).
glibc carves a thread's static thread-local storage out of the stack the thread asked for: the
C API test binary's is `0x40020` bytes (`readelf -l`, segment `TLS`). A 512 KiB thread is left about
256 KiB, which these calls overflow; a 256 KiB thread is not started at all (`pthread_create`
gives `EINVAL`, which `std.Thread.spawn` treats as `unreachable`). macOS keeps thread-local
storage apart from the stack.

## What changed

**W4C-2.** The engine takes `flock(LOCK_EX | LOCK_NB)` on the data directory itself, opened
`O_RDONLY | O_DIRECTORY | O_CLOEXEC`, and holds that descriptor while it runs. Nothing removed or
moved inside the directory touches that lock. `engine/lock` is no longer made; one left by an
earlier build is never read. A second engine is refused with `engine_already_running`, as
before.

**W4C-2b.** At open the engine keeps the device and inode of the locked descriptor (`fstat`).
`DataDir.checkInPlace` compares them with `stat` of the path: another file, or none, is
`DataDirectoryGone`. It does not use the link count: on APFS a moved or removed directory still
shows 2. The runtime checks at each tick of its clock (10 s) and before it records an input; a
clean stop saves, and the server removes its socket, only if the directory is in place. The
engine then stops with `data_directory_gone` and status 1. The simulated machine holds the same
lock on any node, and its faults strike the new `stat` calls, which `loop-sim` sweeps.

**L-1.** `io/sys.zig` reads a file's state into a `Stat` of its own: `statx` on Linux, `fstatat`
and `fstat` on macOS. Random bytes on Linux come from the `getrandom` system call, until the
buffer is full.

**L-2.** `io/sys.zig` gains `Termios`, `tcgetattr` and `tcsetattr`. On Linux they are the kernel's
`ioctl` calls (`TCGETS`, `TCSETS`), which read and write the kernel's layout, the one
`std.c.termios` has; on macOS they are libc's. Each makes one system call, so the signal handler
that puts the terminal back may still call it. `secret_input.zig` and the tests' helpers use them.

**L-3.** The tests start such a thread with its stack plus `std.options.signal_stack_size` on
Linux, so that the calls get the stack the test names.

## Results

### After

`zig build test -Dtest-filter=W4C-2`: the four tests pass, in every test binary that holds them
([`raw/after-w4c2-tests.log`](raw/after-w4c2-tests.log)).

Two real engines ([`raw/after-two-engines.log`](raw/after-two-engines.log)). `rm-lock` removes
nothing now, since there is no lock file:

```
rm-lock: engine 2 refused: silo-engine: engine_already_running
rm-socket: engine 2 refused: silo-engine: engine_already_running
rm-lock-and-socket: engine 2 refused: silo-engine: engine_already_running
rm-rf-engine: engine 2 refused: silo-engine: engine_already_running
mv-engine: engine 2 refused: silo-engine: engine_already_running
mv-data: engine 2 RUNS; engine 1 stopped by itself (1): silo-engine: data_directory_gone; engine 2's socket is there
rm-rf-data: engine 2 RUNS; engine 1 stopped by itself (1): silo-engine: data_directory_gone; engine 2's socket is there
```

### The engine's checks

The engine part of `tools/ci/check.sh`, step by step, on the branch's last tree
([`raw/checks-after.txt`](raw/checks-after.txt)):

| Step | macOS | Linux, native |
|---|---|---|
| `zig build` | passes | passes |
| `check-source` | 0 refused forms; 66 planted files, 0 missed | the same |
| `test -Drerun=true` | 462 of 463 passed, 1 skipped | the same |
| `test -Dlimits_profile=tiny` | 462 of 463 passed, 1 skipped | the same |
| `test-c-api -Doptimize=debug` | passes | 29 of 29 passed |
| `sim`, `sim-tiny` | every law held on every transition | the same |
| `loop-sim` | 11004 runs, 10980 faults struck | the same |

The one skip is the one `main` lists. The Linux builds from the Mac,
`zig build install -Dtarget=x86_64-linux-gnu` and `aarch64-linux-gnu`, succeed.

The source check of `chore/unify-engine-hardening` with Wave 5C's 21 further forms
(`w5c-2-source-check-21-forms.patch`, 121 planted files), run over this tree, refuses 3 forms:
`core.zig:820`, `:1024` and `:1045`, `silent_orelse_return`. `main` has the same three. This
branch does not touch `core.zig`, and adds none.

## `chore/unify-engine-hardening`

[`linux-sys-unify-fix.patch`](linux-sys-unify-fix.patch) applies to `d06b90227` with `git apply`.
It holds the same fixes for L-1, L-2 and L-3, and makes its new `regularFile` read the file's
state through the same `statAt`. With it, the branch builds for both Linux targets from the Mac,
and natively on the Linux machine `zig build` and `check-source` pass (0 refused forms, 100
planted files, 0 missed), `test -Drerun=true` passes 488 of 489 with 1 skipped, and `test-c-api
-Doptimize=debug` passes 35 of 35.

## Trial merges

Each merge made in a scratch clone with `git merge`, at this branch's second commit, built and
tested on the Mac:

| With | Conflicts | Result |
|---|---|---|
| `chore/unify-engine-hardening` (`d06b90227`) | `runtime.zig`: `OpenError` gains `RecordLinesLost` on one side and the tests of both are kept; `research/README.md`: both rows. Its `regularFile` needs the patch's hunk | builds for both Linux targets; `check-source` 0 refused, also with the 121 forms (121 planted, 0 missed); `test` 492 of 493 passed, 1 skipped; `test-c-api` passes |
| `fix/engine-dos-indexing` (`6e6ea6e28`) | `research/README.md`: both rows | `test` 468 of 469 passed, 1 skipped |
| `test/server-socket-oom-audit` (`fbe64973b`) | none | `test` 463 of 464 passed, 1 skipped |
| all three | as above | builds for both Linux targets; `loop-sim` passes, 11049 runs and 11025 faults struck; `test` 498 of 500 passed, 1 skipped, 1 failed, below |

The four together fail `server_oom_test` with `memory_kept` (`checkpoints.list`, `receipts.get`,
`half_closed`). The same failure shows when `fix/engine-dos-indexing` and
`test/server-socket-oom-audit` are merged alone, without this branch or
`chore/unify-engine-hardening`. `test/server-socket-oom-audit` merged with this branch alone, or
with `chore/unify-engine-hardening` alone, passes it. It lies between those two branches
([`raw/server-oom-merges.log`](raw/server-oom-merges.log)).

## `validHost` and local names

`validHost` (`engine/src/core/input.zig:341`) checks each host of `network.allow_host`,
`network.revoke_host` and `secrets.add`. Its comment says that "loopback, private, link-local and
other local names and addresses are refused". It refuses `localhost`, `*.localhost`, `*.local`,
and IPv4 addresses that are not public. It takes `printer`, `corp`, `internal`, `home.arpa`,
`nas.home.arpa`, `printer.internal`, `router.lan` and `x.intranet`. A host of one label passes,
though Wave 5C's report says it is refused.

No taken entry names these: `network-stack` keeps a computer from any private or link-local
address no rule names, by address, at the stack; `device-out-of-reach` and `name-lookups` are
answered but not taken. So nothing was changed. See the first challenge below.

## Plan challenges

1. **Local names in `validHost`.** `.home.arpa` is the home network's own domain (RFC 8375),
   `.internal` is reserved by ICANN for private use (2024), and a name of one label may be
   completed by a search domain into a local name. `nas.home.arpa` can be allowed as a host and given a secret today,
   though the stack will refuse the private address it names. Recommended: refuse one label,
   `home.arpa` and `internal` as it refuses `local`, so that the code does what its comment says;
   or change the comment to say what it refuses. That is the owner's choice of what a host
   is.
2. **A bare address in a limited computer.** `network-modes` (taken) says a connection to a bare
   address carries no name and is refused in a limited computer. `validHost` takes a public IPv4
   address, so `network.allow_host 1.2.3.4` is accepted. Either the list should refuse an address,
   or the decision should say what a listed address allows.

## Not done, and why

- `checkInPlace` and the write that follows it are two calls. A move between them still lands
  that one write at the path. Writing every file relative to the locked directory's descriptor
  (`openat`, `renameat`) would close it; it changes every path call of `sys.Sys`.
- No lock for the move from `engine/lock`: an engine of an earlier build and one of this one do
  not exclude each other. No engine has shipped, so none runs beside a new one.
- `libsilo_client.a` starts threads, so it carries Zig's 256 KiB thread-local signal stack. A
  Linux program linking it would lose that much of every thread's stack under glibc. No such
  program exists: the library serves the Mac app, and macOS keeps thread-local storage apart.
  Setting `std_options.signal_stack_size` in the library's root should remove it; not tried.

## Files

- [`two-engines.sh`](two-engines.sh): two real engines on one data directory.
- [`linux-sys-unify-fix.patch`](linux-sys-unify-fix.patch): the Linux fixes for `d06b90227`.
- [`raw/`](raw/): the logs quoted above, and the failed Linux builds of `main` and of
  `d06b90227`.
