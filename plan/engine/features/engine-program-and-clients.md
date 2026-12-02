# The engine and the programs that follow it

## The choice

An agent's part, 22 November 2026. The app is open. In a terminal you type the command that forks
main.

The options:

- Build it (recommended). The engine runs as a program of its own on your Mac, and the app and the
  command line both follow it. The fork shows in the app as it is made, the two always show the same
  state, and a call sent twice makes one fork. It costs the largest first step of the plan: sixteen
  decisions come before it, the simulator is built first, and by itself it shows almost nothing.
- Leave it out. The app would do the work itself, with no engine behind it. It costs every other
  feature of the app, since nine entries already wait on this one, and it goes against the engine
  being its own program, which is decided.

Recommended: build it. Nothing else in the app can be built before it.

## Notes

An agent's doubt, from drafting this feature on 21 November 2026.

It is large: it needs 16 decisions. Most of the engine's decisions say how the engine is made, so its features are cut at what can be watched working: the app and the command line showing the same state.

## Audit notes (December 2026)

An agent's part, 2 December 2026. The engine is built; these are what the audits of 1 and 2 December
2026 found in it, and what its next changes have to keep. The reports named below are on their
audit branches, not yet on `main`.

- **Who is calling.** The engine checks the peer's Unix user only, and records no program. On a
  Mac, a Unix socket's audit token (`LOCAL_PEERTOKEN`) belongs to whichever process last used the
  socket, read when the server asks: a program that wrote `network set-mode c1 open` and then
  `exec`ed `/bin/sleep` was accepted as Apple's `com.apple.sleep`. The probe that measured it
  proposes the protocol in `who-can-call-the-engine`'s audit notes.
  (`research/2026-12-01-macos-security-and-apfs-live-probes`)
- **One engine per data directory.** A `flock` on the file `engine/lock` belongs to the open file,
  not to its name: after `rm engine/lock`, `rm -rf engine/` or `mv engine/`, a second engine started
  on the same log. The lock is taken on the data directory itself, opened with
  `O_RDONLY | O_DIRECTORY | O_CLOEXEC`, with `LOCK_EX | LOCK_NB`. Measured on APFS, it refused the
  second engine after every removal inside the directory. An engine whose whole data directory was
  moved or removed checks it on each turn of its clock (1.2 µs) and stops.
  (`research/2026-12-02-engine-dir-flock-and-linux-ci`)
- **One failed allocation stops the engine** (`record-of-a-computer`'s audit notes).
  (`research/2026-12-01-server-socket-oom-and-cross-stack-audit`)
- **Launched as a hostile process would launch it.** The simulator hands out descriptors from 3
  and runs one process, so it cannot show a bug at that edge: one failed write made the engine
  refuse its own data. A check runs the built `silo-engine` with its standard descriptors closed,
  beside a second engine with the lock file removed, with a FIFO in place of each file, and with
  SIGTERM at each step of its start. (`research/2026-12-01-sys-simsys-driver-wave4-audit`)
- **An observation that changes the state is never refused.** The driver's 64 places refuse an
  observation when full, which is right for a link a program can ask for again, not for
  `port_finished`, which nobody sends again. It gets a place kept for it, one per port.
  (`research/2026-12-01-sys-simsys-driver-wave4-audit`)
- **A peer that ends its side** between frames still gets every answer it is owed, then the
  connection closes. Today's fix does that; the protocol should say it.
  (`research/2026-12-01-server-capi-export-wave2-audit`)
- **The core's source check.** It refuses a list of ways to reach `std`, and each audit found more:
  `@field(std, "deb" ++ "ug")` passed all 97 planted files. The audit proposes a list of the parts of
  `std` the core may use, with every other access, and any whose name the check cannot read,
  refused. `x.?` (`x orelse unreachable` written short) and `<<` on runtime values still pass; the
  rule says why they differ, or the check refuses them outside `checked.zig`. And a row the core may
  rightly find missing is said as a value (`driverResult`: applied or stale) that the check can tell
  apart from a forgotten case. (`research/2026-12-01-engine-unified-hardening-and-counter-4a-4c`,
  `research/2026-12-01-engine-crypto-sim-sourcecheck-audit`,
  `research/2026-12-01-engine-wave3-counter-and-integration`)
- **Ids outside the engine never repeat across histories.** `State.init` restarts every counter;
  a name outside the engine's own folder (a file, a socket, a launchd job, a Keychain item) uses an
  id no history repeats (`computers-linux-main-on-a-mac`'s and `secrets-held-outside`'s audit
  notes). (`research/2026-12-01-linux-vm-tla-counter-audit`,
  `research/2026-12-01-boundary-oauth-tla-counter-audit`)
