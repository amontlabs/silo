# Linux computers on your Mac

## The choice

An agent's part, 30 November 2026. You install Silo on your Mac and create a Linux computer from an
arm64 Ubuntu image (or a recipe). Your terminal, editor and agent programs reach it over SSH, with
full access and Docker inside, while Silo stays outside to enforce the network boundary and record
what happens. Nothing from your Mac is shared into the computer; files move between your Mac and
the computer only through an explicit channel you grant.

The options:

- Build it in MVP (recommended). Ships fast, verified Linux computers on Apple Silicon first (Zig
  helper on libkrun, Silo's locked-down 6.12 kernel with no initrd, sealed network stack), avoiding
  macOS-guest unknowns (macOS restore download, Apple provisioning, Apple's two-VM cap, Keychain
  over SSH). macOS computers follow after MVP on the same engine and boundary. It costs Xcode and
  macOS-native builds during MVP.
- Wait for macOS computers first. Delays the first working Silo behind unverified macOS-guest work.

Recommended: build it in MVP.

## polarzero's words, 30 November 2026

polarzero dropped the `main` framing (`computers-are-peers`) and asked to remove obvious
restatements from the feature description ("several agents work in it at once, across several
repositories, with Docker"), while keeping the explicit Mac-to-computer file channel. The entry
keeps its id (`computers-linux-main-on-a-mac`) so downstream `needs` and site links stay intact.

Benchmarks on polarzero's M4 Max (30 November 2026) verified the full Linux computer stack:
[`2026-11-30-libkrun-mac-benchmark`](../../../research/2026-11-30-libkrun-mac-benchmark/README.md)
and [`2026-11-30-silo-kernel-benchmark`](../../../research/2026-11-30-silo-kernel-benchmark/README.md)
(2.8 s cold boot to SSH on a trimmed Ubuntu 26.04 disk with Silo's initrd-free 6.12.119 kernel,
`systemd` running with 0 failed units, Docker 29 working on bridged containers, and root lockdown
passing every hostile check).

## polarzero's words, 28 November 2026

Owner: "On os yes we can just do a linux first if that's faster."

An agent's part. So the first option above is the one followed: this feature is in the first
build in place of a macOS computer, and `computers-main-on-a-mac` comes after the first build.

## Earlier notes

An agent's part, 25 November 2026. It counts 96 open decisions with the first build's other
features, against 87 for the macOS computer with the record of model traffic (#373). The 10 that
only it needs, and the 3 whose answer changes, have second opinions in the specs' `decisions.md`.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from the audits of 1 and 2 December 2026. They checked this
feature with TLA+ trials and attacked its prototypes as root inside the computer. Each report is named by its folder under `research/`. What
follows has to be built in, or the computer breaks a property the plan already holds.

**The engine, the helper and gvproxy.** Two TLA+ trials
(`research/2026-12-01-linux-vm-hostile-design-and-tla`, `research/2026-12-01-linux-vm-tla-counter-audit`)
checked how the engine starts, stops and takes back helpers across crashes, lost messages, a guest
that reboots itself and a reused pid. TLC prints a counterexample with any of these rules switched
off.

1. Each helper holds a lock on its computer for as long as it lives. A free lock is the only proof
   that a helper is gone: never a pid, a socket path, or `launchctl bootout` returning. Case: a
   helper dies, its pid goes to another program, a deadline fires, and the engine kills that
   program.
2. A helper reads the computer's lease under that lock and exits unless the lease names it. A helper
   still waiting for the lock reads the lease meanwhile and exits once it no longer names it. Case: a
   start is given up while its helper waits for the lock, and the helper then boots a computer the
   engine records as stopped.
3. Commands and statuses carry the effect number, and an older one changes nothing. Case: a command
   sent before a mode change reaches a helper that booted with the new mode and puts the old one back.
4. A change of network mode ends only on a status that shows it, or on proof that the helper is
   gone. Case: "closed" is acknowledged while the network is still open.
5. A restore's disk swap commits with the effect that asked for it. Case: the engine crashes after
   the swap and before its flush, restarts, and swaps again over a disk the restarted computer wrote.
6. gvproxy ends with its helper. A helper that starts gvproxy again gives it the mode the computer
   has now. Case: gvproxy restarted with its first arguments reopens a closed computer.
7. A drop ends only once no gvproxy is left and `launchctl print` no longer finds the computer's
   job. The files of a dropped computer are removed only after "dropping" is flushed.
8. A client is told only what is flushed.
9. A passed deadline kills only a helper whose virtual machine is wanted gone: a stop, a drop, a
   restore before its swap, or a start being given up. Otherwise the operation fails and the
   computer is shown as not observed. A resend never moves a deadline. Case: a Mac short of memory
   answers late once, and you lose a running computer. The first trial's law
   `a_passed_deadline_ends_the_helper` has to follow this rule.
10. To give up a start, the engine writes and flushes the lease's fence (`run = false` with the
    start's effect) before it reads the lock.
11. A computer's folder, lease, lock, socket, SSH key and launchd label are named so that no history
    ever repeats them: a random 64-bit id per computer, or a start that lists launchd's Silo jobs
    and the folders and raises the id counter past every id it finds. Case: after the engine loses
    its record, the next computer gets id 1 again and writes its lease and disk under a helper that
    still runs. Today `State.init` restarts every counter.
12. A start's deadline begins once `launchctl bootstrap` returns. The lease names a new generation,
    flushed, before launchd is asked to start it.
13. Each helper is a launchd job, one label per computer, with `RunAtLoad`, no `KeepAlive`, and
    `AbandonProcessGroup` left false, so that launchd ends gvproxy with it. gvproxy stays in the
    helper's process group (no `setsid`). The first build's specs set `AbandonProcessGroup true` on
    the engine's and the recorder's jobs; helper jobs must not copy that.

The trials also add a positive liveness property (with no fault, a start succeeds), which the first
trial's own properties missed, and map each property to a new law of `engine/sim/laws.zig`.

**A computer that stops by itself.** The core has no input for it: `engine/src/core/input.zig` has
two observations, neither about a computer, and `engine/src/core/moves.zig` moves a computer only on
a call. After `sudo reboot` inside, libkrun ends in 2 s and the app keeps showing a running computer,
which `app-shows-only-real-states` forbids. The observation, and its cell in `moves.zig` for every
state, belong in this feature, whatever `computer-stops-by-itself` later decides about starting it
again.

**A pause that lands late.** A pause that times out stays queued (libkrun patch `0004`) and lands
after the engine has moved the computer back to running. One SSH client that stops reading freezes
vsock and libkrun's event loop, so pause and stop time out. Test: `ssh computer 'cat /dev/zero' |
sleep 600`, then pause, resume and stop; each answers within its deadline.

**The disk the journal tap reads** (`research/2026-12-01-vm-kernel-patches-exploit-audit`,
`research/2026-12-01-vm-kernel-wave2-counter-audit`).

- libkrun patch `0003` gives the write hook a write's bytes by reading the guest's buffer a second
  time, after the write. A guest thread that rewrote the buffer in between made the hook record bytes
  that are not on the disk in 192 of 300 writes. The same code sized a host buffer by descriptors
  that all point at the same guest pages: 64 MiB for a computer with 1 MiB of memory. The fix copies
  each piece once into a bounce buffer of at most 1 MiB (21 of 21 tests).
- The root filesystem goes on the whole disk, and Silo's kernel sets
  `CONFIG_BLK_DEV_WRITE_MOUNTED=n`. Shown on Linux 7.0: with root on `/dev/vda1`, the option refuses
  writes there and accepts the same bytes through `/dev/vda` or a loop device over it. With the
  filesystem on the whole disk, it refuses both.
- The kernel gets `kaslr-seed` and `rng-seed` in the device tree. Today it boots without KASLR.

**The network stack.**

- `-sealed` lets traffic leave only through the interface of the Mac's default route, and refuses
  to open the network when that route is a tunnel. Today its deny list reads the Mac's interface
  addresses and never its routes, so the ranges a split-tunnel VPN routes are reachable; shown on a
  real `utun0` route. Silo's boundary binds its own sockets the same way.
- `-sealed` requires Silo's own resolver. Today it asks the Mac's: `.local` names go out as
  multicast on your network, a VPN's domains to the VPN's resolver, and PTR lookups to your router.
- What one computer holds of the Mac is bounded, as shares of one budget per Mac: UDP flows (1,024
  in the patch), pings in flight (64), name lookups (128), TCP relays and hand-off buffers. Today any
  process in the computer holds one host UDP socket per flow for 90 s, with no limit, and a Mac has
  16,384 such ports.
- Connection facts are written after IP reassembly. A SYN cut after 8 bytes of TCP header left no
  fact while gvproxy reassembled it and dialled. Until the hand-off writes those facts, the relay
  drops any IPv4 fragment it cannot read whole.
- `64:ff9b::/96` (NAT64), `198.18.0.0/15` (where proxy tools on the Mac answer), `192.0.0.170` and
  6to4 addresses are refused in every mode.
- The helper spawns gvproxy with `POSIX_SPAWN_CLOEXEC_DEFAULT` and its own environment, and ignores
  SIGPIPE. Today gvproxy inherits every descriptor the helper has open.

**What the computer makes the Mac write.** The console log, the reports and libkrun's warnings each
get a budget, and the console's escape sequences are removed before they reach a log. Today root can
flood `/dev/hvc0` with no size limit.

**Before it ships.** Section 4 of `research/2026-12-01-linux-vm-hostile-design-and-tla` lists 19
hostile tests, each with what it checks and when it passes: the engine, the helper and gvproxy killed
at each step, `sudo reboot` inside, a reused pid, the Mac powered off during writes with 10
checkpoints kept, `O_DIRECT` writes racing their buffer, a console flood, a mode change racing kills,
and a disk that fills while other computers write.

## Protocol model

An agent's part, 2 December 2026, on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with
`tools/tla/tlc -workers 4` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25.0.3). Throwaway trial
`trial/cluster-a-helper`. Two specs: `SiloSplit` (the counter-audit's model, unchanged) and
`SiloHelper` (Track 4's model with A1, A2, A4 and A5 ported). Deadlock checking on, no
`-deadlock`, `-simulate`, `-dfid` or `--allow-dead-actions`. No `.tla` or `.cfg` file is in the
repository.

- **`SiloSplit`.** `tools/tla/tlc -workers 4 -config SiloSplit.cfg SiloSplit.tla`: ten invariants,
  `Converges`, `EveryOpEnds`, `StartRunsIfNoFault`. 655,181 states generated, 212,359 distinct,
  depth 62, no error, 21 s. All 38 actions besides `Init` fired; `HGiveUp` and `Rest` only into
  states already found. Planted fault: `EStartFailed` records a start failed without a free lock and
  with the job live. TLC printed an 11-state trace ending in `RecordedStoppedIsDead`.
- **`SiloHelper`, hardened.** `tools/tla/tlc -workers 4 -config SiloHelper.cfg SiloHelper.tla`:
  twelve invariants (Track 4's ten, `RecordedStoppedIsDead`, `DropLeavesNoLaunch`), the action
  property `KillsOnlyUnwanted`, and `Converges`, `EveryOpEnds`, `StartRunsIfNoFault` under weak
  fairness, including on `EStartGiveUp`, `EStartFailed` and `EDeadline`. 15,124,536 states
  generated, 3,156,169 distinct, depth 50, no error, 40 min 54 s. All 57 actions besides `Init`
  fired; `HGiveUp`, `GuestExit` and `Rest` only into states already found. Bounds: two helper
  generations, three calls, one fault, one mode change, two messages in flight each way.
- **Planted faults in `SiloHelper`.** (a) `EStopDone` ends a stop once the stop command is sent
  (`Cmd \in toH \/ Dead`): 16-state trace ending in `NoSplitBrain`. (b) With no fault, a helper
  never takes the lock and exits: 18 states, then stuttering, with `faults = 0`, breaking
  `StartRunsIfNoFault`.

What the port changed in Track 4's spec:

- A1: `WantGone` (the VM is wanted stopped); `EKill` only under `WantGone`; new `EDeadline` fails
  the operation and shows the computer as not observed.
- A2: `EStartFail` becomes `EStartGiveUp` (writes and flushes the fence, `run = false` with the
  start's effect) and `EStartFailed` (records the start failed only on a free lock).
- A4: a start gives up only on its deadline, once its helper is gone with no job left, or with no
  generation left. A deadline that passes while the helper is launched, waits, boots or serves is
  a fault.
- A5: `EDropDone` also needs no pending launch and no helper waiting for the lock.

**Counterexamples found while porting, and what changed:**

1. *`NoModeRegress`, 15 states, one fault (an early deadline).* A helper takes the lock, the
   deadline fires, the start is fenced, a mode change is acknowledged on `Dead` (the lease says not
   to run), and the helper then boots with the old mode. Fix: the fence of a start being given up
   is no proof that the helper is gone. `Dead == Free \/ (~lease.run /\ ~Giving)`.

**Rules the code must keep:**

- A start being given up is recorded durably by its fence: a lease that names the start's effect
  and says not to run. A restarted engine carries on with it.
- A live helper may exist under that fence, until the lock is free. The engine sends it "stop",
  and once the deadline has passed it kills it. Only a free lock lets the start be recorded as
  failed.
- No step that waits for proof of death (a mode change, a stop, a drop, a restore's swap, a
  control that fails) counts the fence of a start being given up as that proof.
- A deadline that passes while the VM is wanted fails the operation under way and shows the
  computer as not observed. A pause or resume goes back to where it was, a checkpoint fails and
  keeps its files, a restore after its swap goes back to running. The helper is never ended for
  it.
- A restore's restart after its swap follows the same A2 fence and A4 waiting-lock rule as a
  fresh start.

**Mapping to the Zig checks.** The engine has no helper yet; each row names where the check goes.
`helper-sim` is a new simulator target for the world of helper processes, the lock, the lease and
launchd, beside `sim` and `loop-sim`.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `TypeOK` | safety | `core/invariants.zig` `checkState`: helper generation, fence (`run`, effect), mode wanted and applied, last restore effect, the not-observed mark, each field classed |
| `OneHelper`, `LockHeld`, `OneLive` | safety | `helper-sim` law `one_helper_holds_a_computer`, through every crash point of `loop-sim` |
| `NoSplitBrain`, `LeaseNamesLive` | safety | `helper-sim` law `only_the_leased_helper_runs`: a live helper is the leased generation, under `run` or under the fence of a flushed start |
| `RecordedStoppedIsDead` | safety | `helper-sim` law `recorded_stopped_is_dead`; `core/moves.zig`: start → stopped only from a fenced start on a free lock |
| `DroppedIsDead`, `DropLeavesNothing`, `DropLeavesNoLaunch` | safety | `helper-sim` law `dropped_computer_leaves_nothing`: no process, no waiting helper, no launchd job; `core/moves.zig` keeps drop only from stopped |
| `DiskCurrent` | safety | `helper-sim` law `no_helper_runs_a_replaced_disk`; `loop-sim` crashes the engine between the swap and its flush |
| `NoModeRegress` | safety | `helper-sim` law `applied_mode_never_goes_back`, with a fenced start next to a pending mode change; `core/invariants.zig`: applied epoch ≤ wanted epoch |
| `CkptKept` | safety | `sim` law `checkpoints_keep_their_lineage`, extended to the catalog on `loop-sim`'s disk |
| `ToldKept` | safety | `loop-sim` "every input acknowledged is there"; `sim` law `app_shows_only_real_states` |
| `BootOnce` | safety | `helper-sim` law `a_generation_boots_once`: the lease is flushed before launchd is asked |
| `NoForeignSeen` | safety | `helper-sim` law `status_is_of_this_computer`; ids never reused across histories (A3) |
| `NeverBad`, `KillsOnlyUnwanted` | safety | `helper-sim` law `engine_ends_only_what_is_wanted_gone`: a kill only in a stop, a drop, a restore before its swap or a fenced start; never another computer's helper, never a reused pid |
| `Converges` | liveness | `helper-sim` liveness law `wanted_and_seen_agree`, which accepts a hung helper shown as not observed, with its number (`liveness-has-a-number`) |
| `EveryOpEnds` | liveness | `sim` law `operations_end_once_drivers_answer`, with `helper-sim` answering, hanging and timing out |
| `StartRunsIfNoFault` | liveness | `helper-sim` law `a_start_with_no_fault_runs`: in a fault-free run every start with a generation left reaches running |
| `ECrash`, `ERestart`, `EHang`, `EWake`, `ELoseState` | fault | `loop-sim`: a crash at every call, a hung engine, lost state starting a new history |
| `EStartGiveUp`, `EStartFailed` | fault path | `core/moves.zig` start → giving-up → stopped; `loop-sim` crashes between the fence, its flush and the proof |
| `TimerFires`, `EDeadline`, `Heartbeat` | fault | `helper-sim` clock, early deadlines counted as faults; `core/moves.zig` cells for a failed pause, resume, checkpoint and restore |
| `Disconnect`, `LoseH`, `LoseE`, `RepeatH`, `RepeatE`, `MissH`, reordering | fault | `helper-sim` transport, driven by `sim/actions.zig` and searched by `sim/explore.zig` |
| `HCrash`, `GuestExit`, `HHang`, `EGone` | fault | a computer that stopped by itself, with its cells in `core/moves.zig` for every state, enumerated by `sim/explore.zig` |
| `GvCrash`, `GvLifeline`, `HGvRestart` | fault | `helper-sim` gvproxy child; law `one_network_stack_per_computer` |
| `PidReuse`, launchd (`ELaunchA`, `ELaunchB`, `EUnload`) | fault | `helper-sim` launchd model as measured: one label per computer, `bootout` is not proof, a pid given to another process |
