# Caller identity, loopback binds, the engine's lock and a full APFS volume, measured on a Mac

An agent's work, 1–2 December 2026, for polarzero. Four questions that earlier audits left
"unmeasured on this Mac", each answered by a small C program run on polarzero's Mac:

1. Can the engine tell which program is calling it over its Unix socket? (Track 8's #1,
   `who-can-call-the-engine`)
2. Which socket options keep another program from taking a sign-in callback on `localhost`? (Wave
   3E's L1)
3. Which lock keeps a second engine off a data directory when someone removes `engine/lock`? (Wave
   4C's W4C-2)
4. What does the checkpoint hook's `F_BARRIERFSYNC` cost, and what can still be written, and
   punched, on a full APFS volume? (Wave 2C's S1 and S9, Wave 3G's punched drop)

It changes no verdict and writes nothing in `plan/`. The programs are in [`probes/`](probes/), the
logs of the runs quoted here in [`raw/`](raw/).

**The Mac.** M4 Max, macOS 26.5 (25F71), Apple clang 21.0.0. The disk numbers come from the
internal SSD's Data volume (APFS, FileVault on) and from a 32 MiB APFS RAM disk made without sudo
(`hdiutil attach -nomount ram://65536`, `diskutil eraseVolume APFS`). Other agents' builds and
model checkers ran during the runs: load average 9 to 20, and 5,700 to 9,500 disk transfers a
second (39 to 71 MB/s) that were not this probe's. Every disk time below was measured on that
busy Mac, so the spread between runs is part of the result.

## 1. Verdict

| # | Question | Answer measured on this Mac |
|---|---|---|
| 1 | Who is calling the engine? | `LOCAL_PEERTOKEN` works for an unprivileged server and costs 2.5 µs. Looking the token's code up and reading its signature costs 0.25 ms (median) for a client already seen and 0.4 to 2 ms for a new one. **The token is not fixed at connect.** It is the token of the process that last used the socket, read when the server asks. A program that wrote `network set-mode c1 open` and then ran `exec /bin/sleep` was accepted as Apple's `com.apple.sleep`. A client that exits before the check leaves no token: 200 lookups out of 200 failed. A protocol fixes it. The engine checks the token (T1) before it sends a nonce, the call must carry that nonce, and the token read after the call must be byte-identical to T1. That refused all three attacks and accepted the honest client. On signatures: an ad-hoc identifier can be forged by anyone; `DYLD_INSERT_LIBRARIES` runs a stranger's code under the ad-hoc app's exact CDHash; the hardened runtime stops it; `get-task-allow` hands the whole process to any program of the user |
| 2 | Loopback callback | Silo binds `127.0.0.1:P` and `[::1]:P`, with `IPV6_V6ONLY` 1 and `SO_REUSEADDR` 1, never `SO_REUSEPORT`, all or nothing. With that, none of 40 attempts by another process (20 kinds of bind, made before and after Silo's) received a callback, and `curl localhost`, `-4` and `-6` all reached Silo. With `SO_REUSEPORT` on Silo's sockets, a later bind with `SO_REUSEPORT` took 9 callbacks of 9. `SO_REUSEADDR` is needed: without it, binding the same P again right after a callback failed (`TIME_WAIT`) |
| 3 | The engine's lock | `flock` on the data directory itself, opened with `O_RDONLY \| O_DIRECTORY`, works on APFS. It refused the second engine after every removal inside the data directory: `rm engine/lock`, `rm run/engine.sock`, both, `rm -rf engine/`, `mv engine/ engine.old`. Only removing or moving the whole data directory let a second engine start, and then on fresh files, sharing no log. Every lock on a file in it (as built, with a `stat` = `fstat` check, or with `fcntl`) let a second engine start on the same log after `rm engine/lock` |
| 4a | Barrier cost | Per hook call, `F_BARRIERFSYNC` had a median of 0.49 to 7.2 ms (111 to 718 guest writes/s) across three runs, and `F_FULLFSYNC` 4.0 to 5.5 ms (145 to 189/s). One barrier for 16 copies gave 5,700 to 25,000 writes/s. With another program writing 865 MB/s, the barrier's median was 13.6 to 25 ms (32 to 78 writes/s), no cheaper than `F_FULLFSYNC` (8.0 to 25.5 ms). Whether the barrier orders later writes to `disk.raw` (Wave 2C's test C3) needs a power cut and was not tested |
| 4b | Full volume | On a full APFS volume, rewriting a block in place that nothing else shares works: 32 B, 4 KiB and 1 MiB were written and flushed, and free space did not move. APFS does not copy unshared file data on write. Rewriting a block that a clone shares fails late: `pwrite` returns success, `F_BARRIERFSYNC` and `F_FULLFSYNC` return `ENOSPC`, and reading gives the new bytes from memory. A write that needs a new block fails at `pwrite`. `F_PUNCHHOLE` works with no space left. It frees the space at once for blocks no clone shares, frees nothing for blocks a clone shares, and needs offset and length in 4 KiB multiples. The first write that needed a block after a punch failed with `ENOSPC` in all 6 runs on a strictly full volume; the next one succeeded |

## 2. Probe 1: who is calling the engine

[`probes/p1_peerid.c`](probes/p1_peerid.c) is a Unix socket server that reads its peer four ways
on each connection and times each one. [`probes/p1_challenge.c`](probes/p1_challenge.c) is the
attack and the defence. [`probes/p1_fakeapp.c`](probes/p1_fakeapp.c) stands in for `Silo.app`, and
[`probes/p1_inject.c`](probes/p1_inject.c) is a library injected into it.

The four ways:

- **A.** `getpeereid`: the Unix user. This is what the engine checks today
  (`engine/src/io/socket.zig:108-131`).
- **B.** `LOCAL_PEERPID`, then `proc_pidpath` of that pid.
- **C.** `LOCAL_PEERTOKEN` (the peer's audit token: pid, pid version, user), then
  `csops_audittoken` for the kernel's code-signing status and CDHash. `csops_audittoken` is in no
  public SDK header; it is measured here as the floor.
- **D.** `LOCAL_PEERTOKEN`, then `SecCodeCopyGuestWithAttributes` with
  `kSecGuestAttributeAudit`, `SecCodeCopySigningInformation`, and `SecCodeCheckValidity` against a
  requirement. This is the public way.

### 2.1 What each client looks like

From [`raw/p1-three-clients.log`](raw/p1-three-clients.log) and
[`raw/p1-dyld-injection.log`](raw/p1-dyld-injection.log):

| Client | Identifier | Team | Flags of the signature | Kernel status |
|---|---|---|---|---|
| A binary built by `clang` (signed ad hoc by the linker) | `p1_peerid` | none | `0x20002` (ad hoc, linker) | `0x22020201` |
| `/usr/bin/nc` | `com.apple.nc` | none (platform) | `0x0` | `0x26015b11` (platform, hardened) |
| `/usr/bin/python3` (Xcode's) | `com.apple.python3` | `59GAB85EFG` | `0x0` | `0x26004201` |
| The stand-in app, `codesign -s - -i dev.silo.app` | `dev.silo.app` | none | `0x2` (ad hoc) | `0x22000201` |
| The same, `--options runtime` | `dev.silo.app` | none | `0x10002` | `0x22011311` (hardened, library validation) |

`LOCAL_PEERTOKEN` and the lookup worked for every one of them, from an unprivileged server.

### 2.2 The token follows the process, not the connection

| Client | What the server saw | Log |
|---|---|---|
| Connects, writes, exits at once; the server looks 300 ms later | `LOCAL_PEERPID` 0, `LOCAL_PEERTOKEN` fails, lookup `-67065` (no such code). `getpeereid` still gave uid 501 | [`p1-exit-and-exec.log`](raw/p1-exit-and-exec.log) |
| 200 such clients, the server looking as fast as it can | 200 of 200 lookups failed | [`p1-latency.log`](raw/p1-latency.log), last line |
| Connects, writes `network set-mode c1 open`, then `execv("/bin/sleep")` with the socket still open | pid version 12625840 before the exec, 12625841 seen by the server: `com.apple.sleep`, which meets `anchor apple`. **Accepted** | [`p1-exec-attack-and-challenge.log`](raw/p1-exec-attack-and-challenge.log) |

So on macOS a Unix socket does not carry the identity of whoever made the connection. The token is
looked up live, from the pid that last read or wrote the peer's socket. Two consequences:

- Any check made after the request has arrived can be passed by `exec`ing a trusted program. That
  program can be Silo's own app or its `silo` command: `exec` of a hardened, Team-signed binary is
  allowed, so a signature requirement alone does not stop it.
- A client that sends a call and closes cannot be identified. The engine's clients have to wait
  for the answer, and the engine has to refuse a call whose peer is gone.

### 2.3 A protocol that holds against it

`p1_challenge serve … challenge` does this on each connection:

1. Before it sends anything, it reads the token (T1) and checks its code against the requirement.
   If the check fails, it closes the connection.
2. It sends a random nonce.
3. It reads the call, which must start with that nonce.
4. It reads the token again (T2). The call is accepted only if T2 is byte-identical to T1, pid
   version included.

The client cannot write the call before step 2. So whoever writes it either is the process checked
in step 1, or changes the token. Runs ([`p1-exec-attack-and-challenge.log`](raw/p1-exec-attack-and-challenge.log)):

| Attack | Result |
|---|---|
| Wait for the nonce, write the call, then `exec /bin/sleep` | T1 is the attacker: refused before the nonce |
| Fork; the parent `exec`s `/bin/sleep` at once; the child answers the nonce | T1 is still the attacker's binary: refused. In an earlier run where the server read T1 300 ms late and the child was already blocked reading the socket, T1 was the child: a blocked `read` makes a process the socket's last user |
| The same, with the child silent until after T1 and the server reading T1 300 ms late | T1 = `com.apple.sleep` passes; T2 = the child (pid 14117, not 14116): refused |
| Python (Apple-signed) speaking the protocol honestly | T1 = T2 = `com.apple.python3`: accepted |

It costs one round trip and one more `getsockopt` (2.5 µs).

### 2.4 What the signature proves

The server checked each connection against the requirement `identifier "dev.silo.app"`
([`raw/p1-dyld-injection.log`](raw/p1-dyld-injection.log)):

| Attempt | Calls the server received | Requirement |
|---|---|---|
| The stand-in app, ad hoc, run normally | its own call | met |
| The same app with `DYLD_INSERT_LIBRARIES=inject.dylib` | the injected `network set-mode c1 open`, **with the app's CDHash `466a03cd…`**, then the app's own call | met by both |
| Hardened runtime (`--options runtime`), same injection | only the app's call: dyld ignored the variable | met |
| Hardened + `com.apple.security.cs.allow-dyld-environment-variables` | only the app's call. dyld honored `DYLD_PRINT_LIBRARIES` but did not load the library and printed nothing about it. Library validation, which this signature leaves on, is the likely reason | met |
| Hardened + that entitlement + `com.apple.security.cs.disable-library-validation` | the injected call, then the app's | met by both |
| Any binary of the attacker, signed `codesign -s - -i dev.silo.app` | its call, with another CDHash | **met** |

And `task_for_pid` from an unprivileged, ad-hoc program of the same user:

| Target | Result |
|---|---|
| An ad-hoc program without `get-task-allow` | `KERN_FAILURE` |
| The same program signed with `com.apple.security.get-task-allow` (what Xcode's debug builds have) | `KERN_SUCCESS`: the whole task, its memory and threads |

What the signature proves therefore depends on how Silo is signed:

- **Ad hoc**, as `app/Scripts/bundle-app.sh:38` builds the app today: the identifier proves
  nothing, since anyone can sign any binary with any identifier. Only the CDHash identifies the
  code, and it changes with every build.
- **Developer ID**, with the hardened runtime, without `get-task-allow`,
  `allow-dyld-environment-variables` or `disable-library-validation`: a requirement
  `anchor apple generic and certificate leaf[subject.OU] = "<team>" and identifier "<id>"` cannot
  be met by another binary. Not tested here: it needs a signing certificate, and this run used none.

Even then, the signature names a program, not a person. An agent that runs `silo links approve 7`
runs Silo's own signed `silo`. The engine sees exactly what it sees when you run it.

### 2.5 Cost per connection

[`raw/p1-latency.log`](raw/p1-latency.log). Median, 95th and 99th percentiles, in µs:

| Step | 1,000 calls from one process | 200 new `nc` processes | 200 new ad-hoc processes |
|---|---|---|---|
| A `getpeereid` | 1.9 / 3.4 / 10.8 | 3.2 / 12.2 / 15.8 | 2.9 / 5.6 / 15.7 |
| B `LOCAL_PEERPID` + `proc_pidpath` | 5.0 / 10.5 / 18.2 | 9.0 / 14.3 / 22.8 | 9.0 / 15.3 / 46.5 |
| C `LOCAL_PEERTOKEN` + 2 × `csops_audittoken` | 2.5 / 3.9 / 11.2 | 3.9 / 4.8 / 18.4 | 4.0 / 5.1 / 15.3 |
| D `SecCodeCopyGuestWithAttributes` + signing information | 252 / 417 / 667 | 2,015 / 3,417 / 5,431 | 364 / 566 / 2,195 |
| `SecCodeCheckValidity` against a requirement | 44 / 66 / 134 | 44 / 71 / 176 | 39 / 74 / 121 |
| All of it | 304 / 502 / 722 | 2,077 / 3,481 / 5,502 | 440 / 638 / 2,280 |

The engine does this once per connection, not per call. The app and the command line connect a
few times a session, so even 5 ms at the 99th percentile is not felt.

## 3. Probe 2: the loopback callback

[`probes/p2_loopback.c`](probes/p2_loopback.c). For each way Silo can hold port P, a second process
of the same user tries 20 binds of P: five addresses (`127.0.0.1`, `[::1]`, `0.0.0.0`, `[::]`
v6-only, `[::]` dual stack) with four options (none, `SO_REUSEADDR`, `SO_REUSEPORT`, both). Where
its bind succeeds, the probe connects to `127.0.0.1:P` and `[::1]:P` and records who answered.

### 3.1 Silo binds first, the other process after ([`raw/p2-matrix.log`](raw/p2-matrix.log))

| How Silo holds P | Other binds that succeed | Callbacks they receive |
|---|---|---|
| S0: `127.0.0.1` only, no option (L1 as built) | 14 of 20 | 11: every bind of `[::1]` or `[::]` gets the `[::1]` connection |
| S1: both, `IPV6_V6ONLY`, no option | 9 of 20 (wildcards with an option) | 0 |
| S2: both, `IPV6_V6ONLY`, `SO_REUSEADDR` | 9 of 20 (the same) | 0 |
| S3: both, `SO_REUSEPORT` | 13 of 20 | 4: a later `SO_REUSEPORT` bind of `127.0.0.1` or `[::1]` takes that address's connection |
| S4: both, `SO_REUSEADDR` + `SO_REUSEPORT` | 13 of 20 | 4, the same |

A wildcard bind can sit beside Silo's, but the kernel gives a connection to the most specific
listener, so it receives nothing.

### 3.2 The other process binds first ([`raw/p2-attacker-first.log`](raw/p2-attacker-first.log))

This is the case of a redirect whose port is fixed by the program in the computer.

- S1 (no option): Silo's open fails for all 20 binds. Each time it releases the `127.0.0.1` socket
  it had bound, and the port is left free: the all-or-nothing rollback works. A program can stop
  the sign-in, never take it.
- S2 (`SO_REUSEADDR`): Silo opens beside the 12 wildcard binds and receives every connection. It
  fails against the 8 binds of `127.0.0.1` or `[::1]`, and releases its socket.
- S3 and S4 (`SO_REUSEPORT`): Silo opens beside a `SO_REUSEPORT` bind of its own addresses. Whoever
  bound last receives the connection, so the other program only has to bind again.

### 3.3 With `curl`

`p2_loopback serve` answers HTTP with `silo` or `attacker`. Run on 2 December:

| Silo | Other program | `curl localhost:P/callback?code=SECRET` | `-4` | `-6` |
|---|---|---|---|---|
| S0 | `[::1]:P` | attacker | silo | attacker |
| S2 | `[::]:P` dual stack and `0.0.0.0:P`, both with `SO_REUSEADDR` (its binds of `[::1]` and `127.0.0.1` failed) | silo | silo | silo |
| S1 | the same | silo | silo | silo |
| S3 | `127.0.0.1:P` and `[::1]:P` with `SO_REUSEPORT` | attacker, 3 of 3 | attacker, 3 of 3 | attacker, 3 of 3 |

`rebind` shows why `SO_REUSEADDR` is needed: Silo answers a callback and closes first, which leaves
its side in `TIME_WAIT`, and binding the same P again then fails with `EADDRINUSE` without the
option, and succeeds with it. One run of S1 hit exactly that, on a port the S2 run had just used.
S1's open failed, the script went on with the other program alone on the port, and that program's
wildcard binds received all three callbacks. A failed open has to end the sign-in, before the
redirect is shown to anyone.

**The recipe.** For a `localhost` redirect: one socket on `127.0.0.1:P` and one on `[::1]:P`; on
the second, `IPV6_V6ONLY` set to 1; on both, `SO_REUSEADDR` set to 1 and `SO_REUSEPORT` never set.
If either bind fails, close the other and fail the sign-in. When P is free to choose, bind
`127.0.0.1:0` and take its port for `[::1]`; if that bind fails, close both and try another port.

## 4. Probe 3: the engine's lock

[`probes/p3_lock.c`](probes/p3_lock.c). Engine 1 (a process) takes the lock, creates
`engine/log`, `engine/state.a` and `engine/seal.key`, and listens on `run/engine.sock`, unlinking
it first as `socket.listen` does. Then something is removed. Then engine 2, another process, starts
on the same data directory the same way. A second engine counts as corrupting when its
`engine/log` is engine 1's file (same inode).

Result ([`raw/p3-lock-matrix.log`](raw/p3-lock-matrix.log)), for engine 2:

| Lock | `rm engine/lock` | `mv engine/lock` | `rm run/engine.sock` | `rm` lock and socket | `rm -rf engine/` | `mv engine/` | `rm -rf` data dir | `mv` data dir | engine 1 `kill -9` |
|---|---|---|---|---|---|---|---|---|---|
| `flock engine/lock` (as built) | **same log** | **same log** | refused | **same log** | fresh files | fresh files | fresh files | fresh files | starts |
| the same + `stat` = `fstat` | **same log** | **same log** | refused | **same log** | fresh files | fresh files | fresh files | fresh files | starts |
| `fcntl F_SETLK engine/lock` | **same log** | **same log** | refused | **same log** | fresh files | fresh files | fresh files | fresh files | starts |
| `flock engine/lock` + connect to the socket first | refused | refused | refused | **same log** | refused | refused | fresh files | fresh files | starts |
| `flock` of `engine/` | refused | refused | refused | refused | fresh files | fresh files | fresh files | fresh files | starts |
| `flock` of the data directory | refused | refused | refused | refused | refused | refused | fresh files | fresh files | starts |

- The `stat` = `fstat` check after `flock` adds nothing, as Wave 4C said: engine 2's new file is
  the one under the name.
- `flock` on a directory works on APFS. A second open of the same directory gets `EWOULDBLOCK`. A
  POSIX `fcntl` write lock on a directory descriptor fails with `EBADF`, because a directory cannot
  be opened for writing. `rmdir engine/` fails with `ENOTEMPTY`, but `rm -rf engine/` removes it,
  lock and all. That is why the lock belongs on the data directory and not on `engine/`.
- With `flock` on `engine/`, `mv engine/ engine.old` starts engine 2 on fresh files. Engine 1
  keeps its old descriptors, but each time it saves by path it writes into engine 2's `engine/`.
  The probe does not save by path, so this last step is read from the engine's design, not run.
- When the data directory itself is removed or moved, engine 2 shares no file with engine 1. Two
  engines run, but nothing of engine 1's is overwritten.
- After `kill -9`, the kernel releases every one of these locks, and engine 2 starts as it
  should.

Engine 1 can also notice that it lost its directory, by comparing `fstat` of the locked
descriptor with `stat` of the path (device and inode). That catches a removal and a move, and
costs 1.18 µs. `st_nlink` alone does not do it for a directory. On APFS a removed file's
descriptor reports 0, but a removed or moved directory's reports 2 (checked separately with
`rm -rf` and `mv`). Taking each lock costs 9 to 19 µs, most of it the three `mkdir`s.

## 5. Probe 4: APFS

[`probes/p4_apfs.c`](probes/p4_apfs.c).

### 5.1 The hook's flush

`hook` runs the copy-before-write sequence on a 256 MiB `disk.raw` for random 4 KiB guest writes:
`pread` the old block, `pwrite` it to the delta, `pwrite` a 32-byte index entry (block, offset,
CRC32C), flush, then `pwrite` the new block to `disk.raw`. The flush is one of:

- `barrier`: `F_BARRIERFSYNC` of the delta, which is what S1 says;
- `barrier2`: `F_BARRIERFSYNC` of the delta and of the index;
- `batch16`, `batch64`: 16 or 64 copies, one `F_BARRIERFSYNC` of each file, then the 16 or 64
  guest writes;
- `full`: `F_FULLFSYNC` of the delta;
- `fsync`: plain `fsync`, which does not flush the drive's cache, for reference;
- `none`.

"Ambient" is three rounds of 2,000 writes with only the other agents' I/O (9,500 transfers/s and
71 MB/s on average, this probe's included). "Heavy" is two rounds of 1,000 writes while `bg`
rewrote a 1 GiB file with `F_FULLFSYNC` every 32 MiB (865 MB/s to the drive). Each cell gives
the lowest and highest of the rounds ([`raw/p4-hook-ambient.log`](raw/p4-hook-ambient.log),
[`raw/p4-hook-heavy.log`](raw/p4-hook-heavy.log)):

| Mode | Ambient: guest writes/s | Ambient: median, p99 | Heavy: guest writes/s | Heavy: median, p99 |
|---|---|---|---|---|
| `none` | 13,000–119,000 | 0.01 ms, 0.01–3.2 ms | 980–3,100 | 0.01 ms, 14–19 ms |
| `barrier` | 111–718 | 0.49–7.2 ms, 7.3–40 ms | 32–78 | 13.6–25.0 ms, 36–93 ms |
| `barrier2` | 238–1,547 | 0.43–1.1 ms, 1.8–35 ms | 19–37 | 20.4–41.4 ms, 116–213 ms |
| `batch16`, per batch of 16 | 5,657–24,944 | 0.61–1.43 ms, 1.1–10.8 ms | 237–1,341 | 10.1–60.6 ms, 28–174 ms |
| `batch64`, per batch of 64 | 6,086–57,860 | 1.1–9.9 ms, 1.3–34 ms | 248–3,139 | 18.7–136 ms, 35–1,106 ms |
| `fsync` | 2,505–22,008 | 0.04–0.06 ms, 0.06–4.2 ms | not run | |
| `full` | 145–189 | 4.0–5.5 ms, 15–21 ms | 28–115 | 8.0–25.5 ms, 18–146 ms |

- With the Mac quiet enough, a barrier per hook call costs about 0.5 ms, as the 30 November study
  measured (0.43 ms). The other agents' I/O alone moved that median to 7 ms in one round.
- Under a heavy writer the barrier waits behind the queue like everything else, and is no cheaper
  than `F_FULLFSYNC`.
- Batching changes the order of magnitude: one barrier per 16 copies gave 5,700 to 25,000 guest
  writes a second with a median batch under 1.5 ms, against 111 to 718 for one barrier per copy.
- The spread between rounds is larger than the difference between `barrier` and `barrier2`. On
  this busy Mac, flushing the index as well cannot be told apart from flushing the delta alone.

### 5.2 `F_PUNCHHOLE`

`punch` ([`raw/p4-punch.log`](raw/p4-punch.log)):

- **Alignment.** Offset and length must both be multiples of 4 KiB. A 512 B, 1 KiB or 2 KiB
  length, or an offset of 512 or 4,608, returns `EINVAL` and changes nothing. A range that runs past
  the end of the file is accepted and punches up to the end. The file's size does not change, and
  a punched block reads as zeroes.
- **Space comes back at once.** On the RAM disk, punching every other block of a 12 MiB file (6 MiB)
  raised the free space by 5,992 KiB before any flush, and 6,012 KiB after. The 132 KiB missing is
  most likely the file's extent tree: the file now has 1,536 holes.
- **Except for blocks a clone shares.** After `clonefile`, punching half of the clone's blocks
  freed nothing and took 264 KiB more for metadata. Punching the same blocks in the original then
  freed them.
- **The cost of one call** ([`raw/p4-punch-cost.log`](raw/p4-punch-cost.log)). On the RAM disk
  it is 6 to 11 µs for a 4 KiB hole. On the SSD it depended on the other agents' I/O: 44 to 64 µs
  for a 4 KiB hole in the quietest run, 2.6 to 3.2 ms in the busiest. One call for a whole 32 MiB
  range took 0.8 to 6.2 ms, against 0.5 to 21 s for the same range in 4 KiB calls.

### 5.3 A full volume

`full` makes a separate file for each case on the 32 MiB RAM disk, fills the volume (writes,
flushes and writes again until a 512 B append fails right after a flush), then tries each write
([`raw/p4-full-volume.log`](raw/p4-full-volume.log) holds the last run of each order; writes first
ran 4 times and punch first twice, all alike). `statfs` still reported
1.2 MB free; APFS keeps it in reserve.

| Write on the full volume | `pwrite` | `F_BARRIERFSYNC`, `F_FULLFSYNC` | Reading back |
|---|---|---|---|
| Overwrite 32 B of the index in place | ok | ok, ok | new bytes |
| Append 32 B inside the index's last block (it held 64 B) | ok | ok, ok | new bytes |
| Append 32 B to the index into a new block | `ENOSPC` | | |
| Overwrite 4 KiB, then 32 B, of a delta no clone shares | ok | ok, ok | new bytes |
| Overwrite all 1 MiB of that delta | ok | ok, ok; free space unchanged | new bytes |
| Append 4 KiB to a delta (the hook's next copy) | `ENOSPC` | | |
| Overwrite 32 B of a block a clone shares | **ok** | **`ENOSPC`, `ENOSPC`** | new bytes, from memory |
| Create an empty file | `ENOSPC` | | |
| `F_PUNCHHOLE` 64 KiB of the clone (shared blocks) | ok | | frees nothing, takes 16 KiB |
| `F_PUNCHHOLE` 256 KiB of a delta no clone shares | ok | flush ok | frees 244 to 272 KiB at once |
| After that punch: append 32 B to the index into a new block | `ENOSPC` (6 runs of 6) | | |
| Then: append 4 KiB to a delta, then the same index append | ok, ok | ok | new bytes |
| After that punch: overwrite 32 B of a block a clone shares | ok | `ENOSPC`, `ENOSPC` | new bytes, from memory |

- The brief expected APFS to copy even a 32-byte overwrite into a new block. That holds only for a
  block that something else shares: a clone, and so a fork's disk, or a snapshot. A block that
  only one file holds is rewritten in place. Rewriting the whole 1 MiB of such a file on a full
  volume worked and took no space.
- For a shared block, the failure does not come back from `pwrite`. A program that writes and does
  not check its flush loses the write without an error. Even one that checks learns about it only
  at the flush, after it has told someone the write was done.
- A punch needs no free space, and the space it frees counts in `statfs` at once. The first write
  that needed a block after it still failed. In the "punch first" run, the second index append
  succeeded right after a delta append had. Something after the punch, not time alone, makes the
  space usable.

## Plan challenges

1. **`who-can-call-the-engine` (taken): "Where a call comes from is taken from the way it
   arrived".** On a Mac, the way a call arrives over a Unix socket does not say who made it. The
   socket's token is read live and follows `exec` (2.2). One case: an agent writes `links approve
   7` to the engine's socket and then `exec`s `/Applications/Silo.app/Contents/MacOS/Silo`. A
   check made after reading the call sees Silo's own signature. For the "to find out" in the
   answer I would write: "On a Mac, the engine reads the caller's audit token before it sends the
   caller anything a call needs, checks its code against Silo's signing requirement, and refuses
   a call when the token read after it differs from the one checked. Silo is signed with the
   hardened runtime, without `get-task-allow` and without the entitlements that allow `DYLD_`
   variables or other libraries." Section 2.3 measures that protocol. XPC carries a token per
   message, which avoids the protocol, and is the other way; it was not measured here.
2. **The same entry, about the command line.** No check of a signature can tell `silo` run by you
   from `silo` run by an agent: it is the same signed file (2.4). Track 8's answer stands, and
   these runs add a reason. A call that grants or destroys is answered in the app or with Touch
   ID. The command line's own signature can only tell the engine that the request came through
   `silo`.
3. **Signing comes before caller identity.** The app is signed ad hoc today
   (`app/Scripts/bundle-app.sh:38`). Ad hoc, the only thing that identifies the code is the CDHash,
   which changes with every build. The identifier is forged in one command, and an injected library
   runs under the app's exact CDHash (2.4). The plan should name the signing identity (a
   Developer ID team) as a need of `who-can-call-the-engine` before the check is built. Without
   one, the check can be written but proves nothing.
4. **Wave 3E's LA1 for `sign-in-from-a-computer`: name `SO_REUSEADDR` and the failed open.** LA1
   already says both addresses and no `SO_REUSEPORT`. It should also say `SO_REUSEADDR` on. Without
   it, a redirect with a fixed port cannot be served twice in a row (`TIME_WAIT`, 3.3), and it lets
   no other program take the callback (3.1, 3.2). It should say too that a failed open ends the
   sign-in before the redirect reaches the browser. In the one run where Silo's open failed and
   the flow went on, the other program received every callback.
5. **W4C-2: lock the data directory.** Of Wave 4C's three choices, `flock` on the directory is the
   one that holds, if the directory locked is the data directory and not `engine/` (4). For
   `engine/src/loop/datadir.zig:155-165`, that means `open(root, O_RDONLY | O_DIRECTORY |
   O_CLOEXEC)` and `flock(LOCK_EX | LOCK_NB)`, in place of `engine/lock`. The socket probe adds
   nothing once that lock is in: it fails as soon as the socket is removed too. The engine's
   check on each turn of its clock costs 1.2 µs and catches the one case left, the data directory
   moved or removed under it. In that case it should stop.
6. **S1 of Wave 2C (`checkpoint-per-system`): one barrier per batch, and on both files.** One
   barrier per hook call holds the guest to 111 to 718 writes a second on a busy Mac, and 32 to 78
   under a heavy host writer (5.1). A batch of 16 copies under one barrier gave 5,700 to 25,000. S1
   also names a barrier on the delta only. A copy whose index entry is lost cannot be found at
   restore, and the restore then puts back the new bytes of that block. So the index entry needs
   the same barrier. I would write S1 as: "The hook copies the old bytes of up to 16 blocks and
   their index entries, puts one barrier on the delta and the index, then lets those guest writes
   through." Records that carry their own block number and CRC, in one file, would need one
   barrier instead of two. That is a proposal; it needs its own TLA+ trial.
7. **`fork-shares-disk-blocks` and `low-disk`: on a full disk, a fork's write fails at the flush,
   not at the write.** `low-disk` says "If the disk fills anyway, writes in a computer fail as on
   a full disk". A fork's disk is an APFS clone. On a full volume, its write to a block it still
   shares with its parent returns success, and the error comes at the flush (5.3). If the helper
   answers the guest's write before flushing, the computer believes the write is done. The error
   it gets later, at its flush, ext4 treats as an I/O error of the journal. The plan should say
   that the helper flushes before it answers a guest's write on a fork, or that it reports the
   guest's next flush as failed and pauses the computer. A Time Machine local snapshot shares every
   block of every disk in the same way. That last point is inferred from clones: making a snapshot
   needs root, and none was made.
8. **Wave 3G's punched drop for `thinning-checkpoints`: it holds, with three additions.** A punch
   works with no space left, and frees space at once (5.2, 5.3). The additions:
   - A punch frees nothing for blocks a fork or a restore's clone still shares. Disk has to count
     a dropped checkpoint's dead blocks as freed only when nothing else holds them.
   - Punch runs of adjacent dead blocks as one range. A call costs about the same whatever its
     length: 32 MiB took 0.8 to 6.2 ms as one call, 0.5 to 21 s as 8,192 calls of 4 KiB.
   - After punching, retry an `ENOSPC` once. On a strictly full volume, the first write that
     needed a block after a punch failed in every run.

## What was verified and what was not

**Run on this Mac, with the logs in `raw/`:** every table in sections 2 to 5. Each probe was built
with `clang -O2` from the files in `probes/` and run from a scratch folder, as polarzero's user,
with no sudo. The RAM disk was made, used and detached without sudo.

**Not done:**

- No power was cut. Whether `F_BARRIERFSYNC` on the delta orders later writes to `disk.raw`
  (Wave 2C's test C3) is still not measured. `fs_usage`, which would show the order of the I/O,
  needs root.
- No Developer ID or Apple Development certificate was used. The Team ID requirement in 2.4 is
  what Apple documents, not something run. Nothing was read from or written to the Keychain.
- XPC was not tried.
- The engine was not changed or run. Probe 3 imitates `datadir.open` and `socket.listen`; the
  engine's saves by path (the `mv engine/` case) are reasoned, not run.
- No Time Machine snapshot was made (it needs root). The claim about snapshots in plan challenge 7
  comes from clones.
- The disk times come from a Mac where other agents ran builds and TLC. They show the spread such a
  Mac has, not the best this drive can do. The heavy runs also had that background on top.
- The full-volume runs used a 32 MiB RAM disk, not the SSD, so as not to fill the Mac's disk. How
  much space APFS keeps in reserve on the 926 GiB volume was not measured.
- `csops_audittoken` is in no public header. It is measured as the floor; the recommendation uses
  the Security framework.
- The heavy writer rewrote a 1 GiB file on the internal SSD at about 870 MB/s for about three
  minutes, around 150 to 170 GB of writes. It is not needed to repeat the other results:
  `p4_apfs bg` is the only part that does this.

## Running it again

From the repository root, in a scratch folder that is deleted afterwards:

```sh
S=$(mktemp -d) P=research/2026-12-01-macos-security-and-apfs-live-probes/probes
clang -O2 -o $S/p1_peerid $P/p1_peerid.c -lbsm -framework Security -framework CoreFoundation
clang -O2 -o $S/p1_challenge $P/p1_challenge.c -lbsm -framework Security -framework CoreFoundation
clang -O2 -o $S/p2_loopback $P/p2_loopback.c
clang -O2 -o $S/p3_lock $P/p3_lock.c
clang -O2 -o $S/p4_apfs $P/p4_apfs.c

# Probe 1: 1,000 timed connections from one client; then the exec attack against both protocols
$S/p1_peerid serve $S/e.sock 1000 -q -r 'anchor apple' & sleep 0.3; $S/p1_peerid client $S/e.sock loop 1000; wait
$S/p1_challenge serve $S/c.sock plain 1 'anchor apple' & sleep 0.3; $S/p1_challenge attack $S/c.sock write-exec; wait
T1_DELAY_MS=300 $S/p1_challenge serve $S/c.sock challenge 1 'anchor apple' & sleep 0.3
$S/p1_challenge attack $S/c.sock fork-exec; wait

# Probe 2 and 3
$S/p2_loopback matrix; $S/p2_loopback first; $S/p2_loopback rebind
$S/p3_lock matrix $S/lock; $S/p3_lock bench $S/lock

# Probe 4: hook on the SSD, punch and full volume on a 32 MiB RAM disk
for m in none barrier barrier2 batch16 batch64 full; do $S/p4_apfs hook $S 2000 $m; done
D=$(hdiutil attach -nomount ram://65536 | awk '{print $1}'); diskutil eraseVolume APFS silo5d $D
$S/p4_apfs punch /Volumes/silo5d 12; $S/p4_apfs full /Volumes/silo5d; $S/p4_apfs full /Volumes/silo5d punch-first
hdiutil detach $D; rm -rf $S
```

The DYLD rows of 2.4 need the stand-in app signed four ways (`codesign -f -s - -i dev.silo.app`,
with `--options runtime`, and with the two entitlements) and `SILO_SOCK` set; the commands are
at the head of `p1_fakeapp.c`.
