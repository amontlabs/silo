# Linux computers on your Mac, before the build: the helper protocol checked with TLC, and the prototypes read as an attacker

An agent's work, 1 December 2026, for polarzero. `computers-linux-main-on-a-mac` is the next MVP
feature to build. `guides/engineering.md` asks for a TLA+ trial before the first build worker
starts when a feature has processes that crash on their own, a recovery in several steps, actors
that race and a liveness property. This feature has all four: the engine, one helper per computer
and the helper's gvproxy, taken back after an engine restart, raced by your calls, by the guest
rebooting itself, by crashes, lost messages and a reused pid. This report holds that trial, then
reads the prototypes and patches of 30 November and 1 December as root inside the computer would.
It changes no verdict and writes nothing in `plan/`.

It builds on `research/2026-12-01-ssh-channels-and-plan-audit/` and does not repeat it: SSH's links
back to the Mac, the plan's stale notes, the two patches numbered `0004`, the runs that were never
joined, the power cut left unmeasured, the TCP handshake before policy and the VPN ranges are all
there.

## 1. Verdict

The feature can be built on what was measured, once six things are in the first build worker's
brief. None needs a new study, except the power-cut test that checks the fix for the first one.

| # | What must change before the build | Where | Severity |
|---|---|---|---|
| B1 | A checkpoint's copy of an old block must reach the drive before the new block can. Today a power cut can leave every older checkpoint holding blocks written after its moment, with nothing to tell | `2026-11-30-apfs-checkpoints-durability/launcher/src/delta.rs:164,174` | Critical |
| B2 | The engine–helper protocol of section 2: a lock on the computer as the only proof that a helper is gone, a lease read under that lock, numbered commands, a mode change acknowledged only on proof, a restore that commits with its effect number, gvproxy that dies with its helper and restarts with the current mode, helpers ended by launchd job label, and a deadline that is acted on before anything is resent. TLC finds a counterexample for each of these rules switched off | `engine/src/drivers/`, the helper | High |
| B3 | The core has no way to hear that a computer stopped by itself. `sudo reboot` ends libkrun in 2 s, and the engine then keeps showing the computer as running | `engine/src/core/input.zig:66-70`, `engine/src/core/moves.zig:51-125` | High |
| B4 | A pause that times out is still queued and lands later, while the engine has moved the computer back to running. One SSH client that stops reading freezes vsock and libkrun's event loop, so pause and stop time out | libkrun patch `0004` lines 35-56; `2026-11-30-vsock-soak-and-patches/README.md:266-285` | High |
| B5 | The boundary writes every 1xx reply head (`101`, `100`, `103`) and every WebSocket frame to the computer without looking for a secret's value. A host that echoes a header hands the computer the value | `2026-11-30-boundary-tls-parsers-secrets/src/boundary.zig:752-763,1150` | High |
| B6 | The journal tap can be shown bytes that never reached the disk: libkrun reads the guest's buffer again after the write, and root controls that buffer with `O_DIRECT` on `/dev/vda`. Silo's kernel should refuse writes to a mounted disk | libkrun patch `0003` lines 229-245, 285-291; `kernel/silo.config` | High |

Below them, in section 3: the gvproxy spawn that hands it the helper's descriptors, a deny list
that misses NAT64 and the range proxy tools hand out, a console log with no size limit, a delta
that only grows, limited mode against shared fronts, and parsers of guest bytes that no fuzzer
has run.

## 2. The protocol model

### What the model holds

One computer, the engine, up to two generations of helpers (the first and its replacement), the
helper's gvproxy and the guest. Every piece of state that a crash or a delay can make stale is a
variable of its own:

- **The engine.** What its core holds in memory (`em`) and what its store has flushed (`ed`); the
  last status it read from the helper on the current connection (`seen`); the deadline of the
  answer it waits for (`timer`: off, armed, fired); what a client was told (`told`). A crash puts
  `em` back to `ed` and forgets `seen`, `timer` and anything in memory.
- **Durable files of the computer.** The lease: which generation of helper may run, whether it
  should run, the effect it was started for, the network mode it must apply, the effect of the
  last restore, and whether the computer was dropped. The disk's epoch (a restore replaces the
  disk). The checkpoint catalog.
- **Processes.** The lock on the computer (held by at most one helper, freed by the kernel when the
  process dies). Each helper's state: spawned, waiting for the lock, booting, running, paused,
  hung or dead, with the last command it applied, its mode and the disk epoch it booted on.
  gvproxy, with its owner and the mode it was started with.
- **Messages.** Commands to the helper and statuses to the engine, as sets: any can arrive before
  another, be lost or arrive twice. Each carries the engine's connection number, the helper's
  generation and the effect number.

Faults are actions, all drawn from one budget: engine crash and restart, the socket to the helper
breaking, helper crash, the guest powering off or rebooting (libkrun then ends the helper), a
helper that hangs, gvproxy crashing, a message lost or repeated in either direction, a deadline
that fires while the helper is in fact working, and the pid of a dead helper going to another
process.

The next section is written to be pasted as it is into the notes of
`computers-linux-main-on-a-mac`.

## Protocol model

An agent's part, 1 December 2026, on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), with
`tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4, OpenJDK 25.0.3). The spec and its
configuration are in `research/2026-12-01-linux-vm-hostile-design-and-tla/README.md`. No `.tla`
or `.cfg` file is in the repository.

- **The final run.** `tools/tla/tlc -config SiloHelper.cfg SiloHelper.tla`, with deadlock
  checking on, no `--allow-dead-actions`, ten invariants and two temporal properties under weak
  fairness: 26,118,010 states generated, 5,076,619 distinct, graph depth
  48, no error, in 11 min 20 s on 16 workers. Bounds: two helper generations, three calls,
  one fault, one mode change, two messages in flight each way.
- **Zero dead actions.** Each of the 55 actions besides `Init` fired (TLC's `-coverage 1`,
  gated by `tools/tla/tlc`). `GuestExit` and `Rest` fired only into states already found.
- **A wider safety run.** The same spec with two faults, the ten invariants, deadlock checking
  and the dead-action gate on, no temporal property: 155,980,198 states generated, 25,739,059
  distinct, depth 52, no error, in 4 min 57 s.
- **The planted fault.** `EStopDone` was changed to end a stop once the stop command is sent
  (`Cmd \in toH \/ Dead`) instead of on proof that the helper is gone. TLC printed a 16-step
  counterexample ending in `NoSplitBrain`: the engine records the computer stopped and clears
  the lease while its helper still runs the virtual machine.

**Counterexamples found while designing, and what changed:**

1. *Deadlock, 20 steps.* A start failed while its helper was still waiting for the lock. The
   engine moved on; the helper waited for ever, and nothing ended it. Fix: a helper that waits
   for the lock reads the lease meanwhile and exits once the lease no longer names it.
2. *`CkptKept`, 26 steps.* A drop removed the checkpoint files while the store still said the
   computer had them. The property was stated too widely, and the rule it showed is real: the
   files of a dropped computer are removed only after "dropping" is flushed.
3. *Temporal properties: 15 states, then a loop of three steps.* A helper hung during a start.
   Each time its deadline passed, the engine resent its command, which armed the deadline
   again, so the engine never ended the helper and the start never ended. (TLC reports a
   temporal violation without naming which of `Converges` and `EveryOpEnds`; the loop breaks
   both.) Fix: a resend never moves the deadline of the oldest unanswered command, and once it
   has passed, nothing is sent until the helper is ended.
4. *A fault of the spec, not of the protocol.* TLC stopped with an exception on the branch with
   no lock: TLC explores both sides of a disjunction inside an action, and `h[0]` has no value.
   The branch was rewritten with `IF`. The run with the lock does not use it.

**Each rule, switched off on its own** (one fault, safety only, `--allow-dead-actions` because a
rule switched off leaves some actions with nothing to do):

| Rule switched off | What TLC printed | The case |
|---|---|---|
| `LeaseRead`: a helper reads the lease under the lock and exits unless it names it | `NoSplitBrain`, 7 steps | A start is declared failed while the spawned helper has not yet taken the lock. The helper then boots a computer the engine records as stopped |
| `SeqGuard`: commands and statuses carry the effect number; an older one changes nothing | `NoModeRegress`, 15 steps | A command sent before a mode change reaches a helper that already booted with the new mode, and puts the old mode back |
| `ModeProof`: a mode change ends only on a status that shows it, or on proof the helper is gone | `NoModeRegress`, 12 steps | The engine has no status yet and counts that as nothing to change. "Closed" is acknowledged while the network is still open |
| `RestoreMark`: the disk swap of a restore commits with the effect that asked for it | `NeverBad` (`lost`), 33 steps | The engine crashes after the swap and before its flush, restarts, and swaps again over a disk the restarted computer already wrote |
| `GvCurrent`: a restarted gvproxy gets the mode the helper holds now | `NoModeRegress`, 16 steps | gvproxy crashes after a mode change and comes back with the mode the helper booted with |
| `Lifeline`: gvproxy ends when its helper ends | Deadlock, 12 steps | A helper is killed; its gvproxy runs on, and the drop waits for it for ever |
| `NetLock`: a drop ends only once no gvproxy is left | `DroppedIsDead`, 13 steps | The helper is gone, its gvproxy still runs, and the computer is removed |
| `KillById`: the engine ends a helper by its launchd job label, never by a remembered pid | `NeverBad` (`stranger`), 13 steps | The helper dies, its pid goes to another program, the deadline fires, and the engine kills that program |
| `TellAfterFlush`: a client is told only what is flushed | `ToldKept`, 6 steps | A client is told the mode changed before the change is flushed. A crash at that moment loses a change the client was told of |
| `UseLock`: the lock is the proof a helper is gone; without it, the engine probes the pid it remembers | Safety holds (4,893,718 distinct states). With the temporal properties on: 11 states, then a loop of six steps | The helper is killed and its pid goes to another program. The engine takes that program for its helper for ever, and the start never ends |
| `NonceGuard`: a status counts only on the connection that asked for it | No error, 5,422,636 distinct states | The effect number and the generation already reject a stale status. The nonce is not needed |

**Mapping to the Zig checks.** None of the helper-side rules has a Zig check yet: the engine has
no helper. Each row says where it goes.

| TLA+ | Kind | Zig check that will enforce it |
|---|---|---|
| `TypeOK` | safety | `core/invariants.zig` `checkState`: each new field (helper generation, mode wanted and applied, last restore effect) is classed, and fails to compile until it is |
| `OneHelper`, `LockHeld` | safety | New law `one_helper_holds_a_computer` in `sim/laws.zig`, read in a world of helper processes, a lock and a lease file added to `sim/world.zig`, and run through every crash point by `sim/loop_sim.zig` |
| `NoSplitBrain` | safety | Same world; new law `only_the_leased_helper_runs` in `sim/laws.zig` |
| `DroppedIsDead` | safety | New law `dropped_computer_leaves_nothing_running` in `sim/laws.zig`; `moves.zig` keeps drop only from `stopped` |
| `DiskCurrent` | safety | New law `no_helper_runs_a_replaced_disk` in `sim/laws.zig`; `sim/loop_sim.zig` crashes the engine between the swap and its flush |
| `NoModeRegress` | safety | New law `applied_mode_never_goes_back` in `sim/laws.zig`; `core/invariants.zig`: the applied mode epoch of a computer never exceeds the wanted one |
| `CkptKept` | safety | `sim/laws.zig` `checkpoints_keep_their_lineage`, extended to the catalog on the simulated disk of `sim/loop_sim.zig` |
| `ToldKept` | safety | `sim/loop_sim.zig`'s "every input acknowledged is there", and `sim/laws.zig` `app_shows_only_real_states` |
| `NeverBad.stranger` | safety | New law `engine_ends_only_its_own_helper` in `sim/laws.zig`, with a pid-reuse action in the world |
| `NeverBad.lost` | safety | `sim/loop_sim.zig`: a crash at every call of a restore, then the check that no write after the restore is undone |
| `NeverBad.leak` | safety | New law `one_network_stack_per_computer` in `sim/laws.zig` |
| `NeverBad.fork` | safety | `sim/laws.zig` `checkpoints_keep_their_lineage`; the driver's catalog as `MockDriver.holds` does today |
| `Converges` | liveness | New liveness law `wanted_and_seen_agree` in `sim/laws.zig` with its number (`liveness-has-a-number`), checked on `settle` in `sim/world.zig` |
| `EveryOpEnds` | liveness | `sim/laws.zig` `operations_end_once_drivers_answer`, with the helper world answering |
| `ECrash`, `ERestart` | fault | `sim/loop_sim.zig`, as today: a crash at every call the runtime makes |
| `Disconnect`, `LoseH`, `LoseE`, `RepeatH`, `RepeatE`, reordering | fault | New transport between the world's engine and its helpers in `sim/world.zig`, driven by `sim/actions.zig` and searched by `sim/explore.zig` |
| `HCrash`, `GuestExit` | fault | A new observation, a computer that stopped by itself, with its cells in `core/moves.zig` for every state, enumerated by `sim/explore.zig` |
| `HHang`, `TimerFires`, `Heartbeat` | fault | The world's clock in `sim/world.zig`; law `a_passed_deadline_ends_the_helper` in `sim/laws.zig` |
| `GvCrash`, `GvLifeline`, `HGvRestart` | fault | gvproxy as a child process in the world of `sim/world.zig`; law `one_network_stack_per_computer` |
| `PidReuse` | fault | An action of `sim/actions.zig` that gives a dead helper's pid to another process |

## The spec, its configuration, and what it leaves out

The spec is `SiloHelper.tla`, below, with the configuration of the final run.
The switches at the top name the protocol's rules; `TRUE` is the protocol above. To run it, copy
both blocks into two files outside the repository and run `tools/tla/tlc -config SiloHelper.cfg
SiloHelper.tla`.

What the model leaves out, so that the reader knows what TLC did not check:

- One computer. Forks are other instances of the same protocol; the model only checks that a fork
  reads a checkpoint that exists.
- A guest that ignores the stop key. In the model an orderly stop always ends the helper. A real
  helper keeps answering while its guest ignores the key, so the engine's deadline for an answer
  never fires. The stop needs a deadline of its own, after which the helper ends the virtual
  machine itself (F21 asks for deadlines per operation).
- The engine knows when a spawned helper exists only through the lock. A real engine can also ask
  launchd about the job, which removes the start failures the model allows when a helper is slow
  to take the lock.
- What the checkpoint files hold, and power cuts. Section 3.4 deals with those.

<details>
<summary><code>SiloHelper.tla</code>, the spec of the final run</summary>

```tla
----------------------------- MODULE SiloHelper -----------------------------
(* Throwaway protocol trial for computers-linux-main-on-a-mac: one computer,  *)
(* its engine (core + driver, one process), its helpers (one process per      *)
(* generation), the gvproxy child of a helper, and the guest.                 *)
EXTENDS Naturals, FiniteSets

CONSTANTS MaxGen, MaxOps, MaxFaults, MaxEpoch, Cap,
          \* Protocol rules. TRUE is the protocol handed off; FALSE gives the
          \* first draft each counterexample was found on.
          UseLock,      \* an exclusive lock on the computer's disk, held by its helper for life
          LeaseRead,    \* a helper reads the lease under the lock and exits unless it names it
          SeqGuard,     \* commands and statuses carry the effect number; older ones are ignored
          NonceGuard,   \* a status counts only on the connection that asked for it
          ModeProof,    \* a mode change ends only on a status that shows it, or on proof of death
          RestoreMark,  \* the disk swap of a restore commits with the effect number that asked it
          GvCurrent,    \* a restarted gvproxy gets the mode the helper holds now
          Lifeline,     \* gvproxy ends when its helper ends
          NetLock,      \* a helper starts gvproxy, and a drop ends, only once no gvproxy is left
          KillById,     \* the engine ends a helper by its job label, never by a remembered pid
          TellAfterFlush, \* clients are told only what is flushed
          DeadlineFirst  \* a passed deadline is acted on before anything is sent again

VARIABLES eUp, inc, em, ed, seen, timer, vswap, told,   \* the engine
          lease, diskEpoch, cat,                 \* durable files of the computer
          lock, h, gv, spawns,                   \* processes
          toH, toE,                              \* messages in flight
          faults, pidReused, bad                 \* the environment, and what must never happen

vars == <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat,
          lock, h, gv, spawns, toH, toE, faults, pidReused, bad>>

Gens == 1..MaxGen
States == {"stopped","starting","running","stopping","pausing","paused",
           "resuming","dropping","restoring","removed"}
NoSeen == [ok |-> FALSE, seq |-> 0, vm |-> "none", e |-> 0, k |-> FALSE]
NoGv == [st |-> "none", owner |-> 0, epoch |-> 0]
NoHelper == [st |-> "none", seq |-> 0, epoch |-> 0, boot |-> 0, disk |-> 0]

Live(g) == h[g].st \in {"boot","run","paused","hung"}
Alive(g) == Live(g) \/ h[g].st = "wait"
Ready == eUp /\ em = ed
Fault == faults < MaxFaults

\* What the engine can know of the helper it last started. With the lock, a free lock is the
\* proof that no helper lives. Without it, the engine probes the pid it remembers.
Free == IF UseLock THEN lock = 0
        ELSE IF lease.gen = 0 THEN TRUE
             ELSE h[lease.gen].st \in {"none","dead"} /\ ~pidReused
Dead == ~lease.run \/ Free

Swapped == IF RestoreMark THEN lease.rmark = em.opseq ELSE vswap = em.opseq

WantVm == CASE em.st \in {"starting","running","resuming"} -> "run"
            [] em.st \in {"pausing","paused"} -> "paused"
            [] em.st = "restoring" -> IF Swapped /\ em.bef = "running" THEN "run" ELSE "stopped"
            [] OTHER -> "stopped"

Put(ch, m) == IF Cardinality(ch) < Cap THEN ch \cup {m} ELSE ch

Init ==
  /\ eUp = TRUE /\ inc = 0
  /\ em = [st |-> "stopped", bef |-> "stopped", seq |-> 0, opseq |-> 0, hold |-> "none",
           want |-> 0, acked |-> 0, ck |-> "no"]
  /\ ed = em /\ seen = NoSeen /\ timer = "off" /\ vswap = 0
  /\ told = [acked |-> 0, ck |-> FALSE]
  /\ lease = [gen |-> 0, run |-> FALSE, eff |-> 0, epoch |-> 0, rmark |-> 0, dropped |-> FALSE]
  /\ diskEpoch = 0 /\ cat = FALSE
  /\ lock = 0 /\ h = [g \in Gens |-> NoHelper] /\ gv = NoGv /\ spawns = {}
  /\ toH = {} /\ toE = {}
  /\ faults = 0 /\ pidReused = FALSE
  /\ bad = [stranger |-> FALSE, lost |-> FALSE, leak |-> FALSE, fork |-> FALSE, ran |-> FALSE]

--------------------------------------------------------------------------------
\* You: calls, applied by the core in memory and flushed before anything leaves.

Call(during) ==
  /\ Ready /\ em.seq < MaxOps /\ em.opseq = 0
  /\ em' = [em EXCEPT !.seq = @ + 1, !.opseq = em.seq + 1, !.st = during, !.bef = em.st]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

UStart   == em.st = "stopped" /\ Call("starting")
UStop    == em.st \in {"running","paused"} /\ Call("stopping")
UPause   == em.st = "running" /\ Call("pausing")
UResume  == em.st = "paused" /\ Call("resuming")
UDrop    == em.st = "stopped" /\ Call("dropping")
URestore == em.st \in {"stopped","running"} /\ em.ck = "have" /\ Call("restoring")

UHold(what) ==
  /\ Ready /\ em.seq < MaxOps /\ em.opseq = 0
  /\ \/ what = "ckpt" /\ em.st = "running" /\ em.ck = "no"
     \/ what = "fork" /\ em.st \in {"stopped","running","paused"} /\ em.ck = "have"
  /\ em' = [em EXCEPT !.seq = @ + 1, !.opseq = em.seq + 1, !.hold = what,
                      !.ck = IF what = "ckpt" THEN "want" ELSE @]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>
UCkpt == em.ck = "no" /\ UHold("ckpt")
UFork == em.ck = "have" /\ UHold("fork")

\* A mode change holds no computer: it runs beside a control.
UMode ==
  /\ Ready /\ em.seq < MaxOps /\ em.st \notin {"dropping","removed"}
  /\ em.want = em.acked /\ em.want < MaxEpoch
  /\ em' = [em EXCEPT !.seq = @ + 1, !.want = @ + 1]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

--------------------------------------------------------------------------------
\* The engine: its store, its restart, what it tells clients.

Flush ==
  /\ eUp /\ em # ed /\ ed' = em
  /\ UNCHANGED <<eUp, inc, em, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

Tell ==
  /\ eUp /\ (TellAfterFlush => em = ed)
  /\ told # [acked |-> em.acked, ck |-> em.ck = "have"]
  /\ told' = [acked |-> em.acked, ck |-> em.ck = "have"]
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

ECrash ==
  /\ eUp /\ Fault
  /\ eUp' = FALSE /\ em' = ed /\ seen' = NoSeen /\ timer' = "off" /\ vswap' = 0
  /\ faults' = faults + 1
  /\ UNCHANGED <<inc, ed, told, lease, diskEpoch, cat, lock, h, gv, spawns, toH, toE,
                 pidReused, bad>>

ERestart ==
  /\ ~eUp /\ eUp' = TRUE /\ inc' = inc + 1
  /\ UNCHANGED <<em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

\* The socket to the helper breaks: what the engine had seen on it is gone.
Disconnect ==
  /\ eUp /\ seen.ok /\ Fault
  /\ seen' = NoSeen /\ timer' = "off" /\ inc' = inc + 1 /\ faults' = faults + 1
  /\ UNCHANGED <<eUp, em, ed, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, pidReused, bad>>

--------------------------------------------------------------------------------
\* The driver, in the engine's process. It acts only on what is flushed.

Cmd == [inc |-> inc, g |-> lease.gen, seq |-> em.seq, vm |-> WantVm, e |-> lease.epoch,
        k |-> em.ck \in {"want","have"}]

Told(c) == seen.ok /\ seen.seq = c.seq /\ seen.vm = c.vm /\ seen.e = c.e /\ seen.k = c.k

\* The engine says what it wants while the helper has not shown it, and again at each heartbeat.
\* A send arms the deadline of the oldest unanswered command and never moves it; once it has
\* passed, nothing is sent until the helper is ended (DeadlineFirst).
ESend ==
  /\ Ready /\ lease.run /\ Cmd \notin toH /\ Cardinality(toH) < Cap
  /\ DeadlineFirst => timer # "fired"
  /\ ~Told(Cmd) \/ timer = "due"
  /\ toH' = toH \cup {Cmd} /\ timer' = "armed"
  /\ UNCHANGED <<eUp, inc, em, ed, seen, vswap, told, lease, diskEpoch, cat, lock, h, gv,
                 spawns, toE, faults, pidReused, bad>>

Heartbeat ==
  /\ Ready /\ lease.run /\ Told(Cmd) /\ timer = "off"
  /\ timer' = "due"
  /\ UNCHANGED <<eUp, inc, em, ed, seen, vswap, told, lease, diskEpoch, cat, lock, h, gv,
                 spawns, toH, toE, faults, pidReused, bad>>

\* Time passes: the answer did not come. A timer that fires while the helper serves is early,
\* and counts as a fault.
Serving == lease.gen > 0 /\ h[lease.gen].st \in {"run","paused"}
TimerFires ==
  /\ eUp /\ timer = "armed" /\ timer' = "fired"
  /\ IF Serving THEN Fault /\ faults' = faults + 1 ELSE faults' = faults
  /\ UNCHANGED <<eUp, inc, em, ed, seen, vswap, told, lease, diskEpoch, cat, lock, h, gv,
                 spawns, toH, toE, pidReused, bad>>

ERecv(m, dup) ==
  /\ eUp /\ m \in toE
  /\ LET fresh == /\ NonceGuard => m.inc = inc
                  /\ m.g = lease.gen
                  /\ SeqGuard => (~seen.ok \/ m.seq >= seen.seq)
     IN /\ seen' = IF fresh THEN [ok |-> TRUE, seq |-> m.seq, vm |-> m.vm, e |-> m.e, k |-> m.k]
                   ELSE seen
        /\ timer' = IF fresh THEN "off" ELSE timer
  /\ IF dup THEN Fault /\ toE' = toE /\ faults' = faults + 1
            ELSE toE' = toE \ {m} /\ faults' = faults
  /\ UNCHANGED <<eUp, inc, em, ed, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, pidReused, bad>>

Fresh(n) == seen.ok /\ (SeqGuard => seen.seq >= n)

Spawn ==
  /\ lease' = [lease EXCEPT !.gen = @ + 1, !.run = TRUE, !.eff = em.opseq]
  /\ spawns' = spawns \cup {lease.gen + 1}
  /\ seen' = NoSeen /\ timer' = "off" /\ pidReused' = FALSE

EStartSpawn ==
  /\ Ready /\ em.st = "starting" /\ lease.eff # em.opseq /\ Free /\ lease.gen < MaxGen
  /\ Spawn
  /\ UNCHANGED <<eUp, inc, em, ed, vswap, told, diskEpoch, cat, lock, h, gv, toH, toE,
                 faults, bad>>

EStartDone ==
  /\ Ready /\ em.st = "starting" /\ lease.eff = em.opseq /\ lease.run
  /\ Fresh(em.opseq) /\ seen.vm = "run"
  /\ em' = [em EXCEPT !.st = "running", !.opseq = 0]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

\* The helper never came, or died: fence it, and the start has failed.
EStartFail ==
  /\ Ready /\ em.st = "starting"
  /\ \/ lease.eff = em.opseq /\ Dead
     \/ lease.eff # em.opseq /\ lease.gen = MaxGen
  /\ lease' = [lease EXCEPT !.run = FALSE]
  /\ em' = [em EXCEPT !.st = "stopped", !.opseq = 0]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

EStopDone ==
  /\ Ready /\ em.st = "stopping" /\ Dead
  /\ lease' = [lease EXCEPT !.run = FALSE]
  /\ em' = [em EXCEPT !.st = "stopped", !.opseq = 0]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

\* The timer fired: the helper did not answer. The engine ends it.
EKill ==
  /\ Ready /\ lease.run /\ lease.gen > 0 /\ timer = "fired"
  /\ timer' = "off"
  /\ IF Alive(lease.gen)
     THEN /\ h' = [h EXCEPT ![lease.gen].st = "dead"]
          /\ lock' = IF lock = lease.gen THEN 0 ELSE lock
          /\ bad' = bad
     ELSE /\ bad' = [bad EXCEPT !.stranger = @ \/ (~KillById /\ pidReused)]
          /\ UNCHANGED <<h, lock>>
  /\ UNCHANGED <<eUp, inc, em, ed, seen, vswap, told, lease, diskEpoch, cat, gv, spawns,
                 toH, toE, faults, pidReused>>

EPauseDone ==
  /\ Ready /\ em.st = "pausing" /\ lease.run /\ Fresh(em.opseq) /\ seen.vm = "paused"
  /\ em' = [em EXCEPT !.st = "paused", !.opseq = 0]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

EResumeDone ==
  /\ Ready /\ em.st = "resuming" /\ lease.run /\ Fresh(em.opseq) /\ seen.vm = "run"
  /\ em' = [em EXCEPT !.st = "running", !.opseq = 0]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

\* The helper died under a pause or a resume: the driver fails, the computer is where it was.
EControlFail ==
  /\ Ready /\ em.st \in {"pausing","resuming"} /\ Dead
  /\ em' = [em EXCEPT !.st = em.bef, !.opseq = 0]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

\* The computer stopped by itself: an observation, a move the core's table does not have yet.
EGone ==
  /\ Ready /\ em.st \in {"running","paused"} /\ em.opseq = 0 /\ Dead
  /\ lease' = [lease EXCEPT !.run = FALSE]
  /\ em' = [em EXCEPT !.st = "stopped"]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

EDropDone ==
  /\ Ready /\ em.st = "dropping" /\ Dead /\ (NetLock => gv.st = "none")
  /\ lease' = [lease EXCEPT !.run = FALSE, !.dropped = TRUE]
  /\ cat' = FALSE
  /\ em' = [em EXCEPT !.st = "removed", !.opseq = 0, !.ck = "no"]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, diskEpoch, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

\* The swap is one rename: the disk and the number of the effect that asked for it.
ERestoreSwap ==
  /\ Ready /\ em.st = "restoring" /\ Dead /\ ~Swapped
  /\ diskEpoch' = diskEpoch + 1
  /\ lease' = [lease EXCEPT !.run = FALSE, !.rmark = em.opseq]
  /\ vswap' = em.opseq
  /\ bad' = [bad EXCEPT !.lost = @ \/ (lease.rmark = em.opseq /\ bad.ran), !.ran = FALSE]
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, told, cat, lock, h, gv, spawns, toH, toE, faults,
                 pidReused>>

ERestoreSpawn ==
  /\ Ready /\ em.st = "restoring" /\ Swapped /\ em.bef = "running"
  /\ lease.eff # em.opseq /\ Free /\ lease.gen < MaxGen
  /\ Spawn
  /\ UNCHANGED <<eUp, inc, em, ed, vswap, told, diskEpoch, cat, lock, h, gv, toH, toE,
                 faults, bad>>

ERestoreDone ==
  /\ Ready /\ em.st = "restoring" /\ Swapped
  /\ \/ em.bef = "stopped"
     \/ lease.eff = em.opseq /\ lease.run /\ Fresh(em.opseq) /\ seen.vm = "run"
  /\ em' = [em EXCEPT !.st = em.bef, !.opseq = 0]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

\* Restored, and the computer could not be started again: it is stopped.
ERestoreFail ==
  /\ Ready /\ em.st = "restoring" /\ Swapped /\ em.bef = "running"
  /\ \/ lease.eff = em.opseq /\ Dead
     \/ lease.eff # em.opseq /\ lease.gen = MaxGen
  /\ lease' = [lease EXCEPT !.run = FALSE]
  /\ em' = [em EXCEPT !.st = "stopped", !.opseq = 0]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

ECkDone ==
  /\ Ready /\ em.hold = "ckpt" /\ lease.run /\ Fresh(em.opseq) /\ seen.k
  /\ em' = [em EXCEPT !.hold = "none", !.opseq = 0, !.ck = "have"]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

\* The helper died under a checkpoint: what the operation made is removed.
ECkFail ==
  /\ Ready /\ em.hold = "ckpt" /\ Dead
  /\ cat' = FALSE
  /\ em' = [em EXCEPT !.hold = "none", !.opseq = 0, !.ck = "no"]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

\* A fork reads a sealed checkpoint; its own computer is another instance of this protocol.
EForkDone ==
  /\ Ready /\ em.hold = "fork"
  /\ bad' = [bad EXCEPT !.fork = @ \/ ~cat]
  /\ em' = [em EXCEPT !.hold = "none", !.opseq = 0]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused>>

EModeLease ==
  /\ Ready /\ em.acked < em.want /\ lease.epoch < em.want
  /\ lease' = [lease EXCEPT !.epoch = em.want]
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

EModeDone ==
  /\ Ready /\ em.acked < em.want /\ lease.epoch = em.want
  /\ IF ModeProof THEN Dead \/ (lease.run /\ seen.ok /\ seen.e >= em.want)
                  ELSE ~seen.ok \/ seen.e >= em.want
  /\ em' = [em EXCEPT !.acked = em.want]
  /\ UNCHANGED <<eUp, inc, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

--------------------------------------------------------------------------------
\* A helper, one process per generation, and its gvproxy.

SpawnExec(g) ==
  /\ g \in spawns /\ spawns' = spawns \ {g}
  /\ h' = [h EXCEPT ![g].st = "wait"]
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, gv,
                 toH, toE, faults, pidReused, bad>>

HStart(g) ==
  /\ h[g].st = "wait" /\ (UseLock => lock = 0)
  /\ IF LeaseRead => (lease.gen = g /\ lease.run /\ ~lease.dropped)
     THEN /\ h' = [h EXCEPT ![g] = [st |-> "boot", seq |-> 0, epoch |-> lease.epoch,
                                    boot |-> lease.epoch, disk |-> diskEpoch]]
          /\ lock' = IF UseLock THEN g ELSE lock
          /\ bad' = [bad EXCEPT !.ran = TRUE]
     ELSE /\ h' = [h EXCEPT ![g].st = "dead"]
          /\ UNCHANGED <<lock, bad>>
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, gv, spawns,
                 toH, toE, faults, pidReused>>

\* A helper that waits for the lock reads the lease meanwhile, and ends once it no longer names it.
HGiveUp(g) ==
  /\ LeaseRead /\ h[g].st = "wait" /\ (lease.gen # g \/ ~lease.run \/ lease.dropped)
  /\ h' = [h EXCEPT ![g].st = "dead"]
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, gv, spawns,
                 toH, toE, faults, pidReused, bad>>

HBoot(g) ==
  /\ h[g].st = "boot" /\ (NetLock => gv.st = "none")
  /\ gv' = [st |-> "up", owner |-> g, epoch |-> h[g].epoch]
  /\ bad' = [bad EXCEPT !.leak = @ \/ gv.st = "up"]
  /\ h' = [h EXCEPT ![g].st = "run"]
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, spawns,
                 toH, toE, faults, pidReused>>

HGvRestart(g) ==
  /\ h[g].st \in {"run","paused"} /\ gv.st = "none"
  /\ gv' = [st |-> "up", owner |-> g, epoch |-> IF GvCurrent THEN h[g].epoch ELSE h[g].boot]
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, spawns,
                 toH, toE, faults, pidReused, bad>>

HRecv(g, m, dup) ==
  /\ h[g].st \in {"run","paused"} /\ m \in toH /\ m.g = g
  /\ IF dup THEN Fault /\ toH' = toH /\ faults' = faults + 1
            ELSE toH' = toH \ {m} /\ faults' = faults
  /\ IF SeqGuard /\ m.seq < h[g].seq
     THEN \* an older command: nothing is done, the helper says where it is
          /\ toE' = Put(toE, [inc |-> m.inc, g |-> g, seq |-> h[g].seq, vm |-> h[g].st,
                              e |-> h[g].epoch, k |-> cat])
          /\ UNCHANGED <<h, lock, gv, cat>>
     ELSE IF m.vm = "stopped"
     THEN \* an orderly stop: the helper ends its gvproxy and itself
          /\ h' = [h EXCEPT ![g].st = "dead"]
          /\ lock' = IF lock = g THEN 0 ELSE lock
          /\ gv' = IF gv.owner = g THEN NoGv ELSE gv
          /\ UNCHANGED <<toE, cat>>
     ELSE LET e == IF SeqGuard /\ m.e < h[g].epoch THEN h[g].epoch ELSE m.e IN
          /\ h' = [h EXCEPT ![g].st = m.vm, ![g].seq = m.seq, ![g].epoch = e]
          /\ gv' = IF gv.st = "up" /\ gv.owner = g /\ gv.epoch # e THEN NoGv ELSE gv
          /\ cat' = (cat \/ m.k)
          /\ toE' = Put(toE, [inc |-> m.inc, g |-> g, seq |-> m.seq, vm |-> m.vm, e |-> e,
                              k |-> cat \/ m.k])
          /\ UNCHANGED lock
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, spawns, pidReused, bad>>

\* A command for a helper that is gone, or that answers nothing: the connection fails.
HMiss(m) ==
  /\ m \in toH /\ h[m.g].st \in {"dead","hung"}
  /\ toH' = toH \ {m}
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv,
                 spawns, toE, faults, pidReused, bad>>

GvLifeline ==
  /\ Lifeline /\ gv.st = "up" /\ h[gv.owner].st = "dead"
  /\ gv' = NoGv
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, spawns,
                 toH, toE, faults, pidReused, bad>>

--------------------------------------------------------------------------------
\* Faults, each taken from one budget.

Die(g) == /\ h' = [h EXCEPT ![g].st = "dead"]
          /\ lock' = IF lock = g THEN 0 ELSE lock
          /\ faults' = faults + 1

HCrash(g) ==
  /\ Fault /\ Alive(g) /\ Die(g)
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, gv, spawns,
                 toH, toE, pidReused, bad>>

\* The guest powers off or reboots: libkrun ends the helper's process, and nothing is cleaned.
GuestExit(g) ==
  /\ Fault /\ h[g].st = "run" /\ Die(g)
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, gv, spawns,
                 toH, toE, pidReused, bad>>

HHang(g) ==
  /\ Fault /\ h[g].st \in {"run","paused"}
  /\ h' = [h EXCEPT ![g].st = "hung"] /\ faults' = faults + 1
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, gv, spawns,
                 toH, toE, pidReused, bad>>

GvCrash ==
  /\ Fault /\ gv.st = "up" /\ gv' = NoGv /\ faults' = faults + 1
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, spawns,
                 toH, toE, pidReused, bad>>

DropH(m) ==
  /\ Fault /\ m \in toH /\ toH' = toH \ {m} /\ faults' = faults + 1
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv,
                 spawns, toE, pidReused, bad>>

DropE(m) ==
  /\ Fault /\ m \in toE /\ toE' = toE \ {m} /\ faults' = faults + 1
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv,
                 spawns, toH, pidReused, bad>>

\* The pid of a dead helper the engine still remembers goes to a stranger.
PidReuse ==
  /\ Fault /\ lease.run /\ lease.gen > 0 /\ h[lease.gen].st = "dead" /\ ~pidReused
  /\ pidReused' = TRUE /\ faults' = faults + 1
  /\ UNCHANGED <<eUp, inc, em, ed, seen, timer, vswap, told, lease, diskEpoch, cat, lock, h, gv,
                 spawns, toH, toE, bad>>

--------------------------------------------------------------------------------

Agree ==
  /\ Ready /\ em.opseq = 0 /\ em.acked = em.want /\ spawns = {}
  /\ CASE em.st \in {"running","paused"} ->
            /\ lease.run /\ h[lease.gen].st = (IF em.st = "running" THEN "run" ELSE "paused")
            /\ gv.st = "up" /\ gv.owner = lease.gen /\ gv.epoch = em.want
       [] em.st \in {"stopped","removed"} ->
            /\ ~lease.run /\ gv.st = "none" /\ \A g \in Gens : ~Alive(g)
       [] OTHER -> FALSE

\* Nothing is left to do: the one state the model may rest in.
Rest == Agree /\ (em.seq = MaxOps \/ em.st = "removed") /\ toH = {} /\ toE = {} /\ UNCHANGED vars

\* Deliveries, losses and repeats. Sets carry no order, so any two messages can swap.
DeliverE   == eUp /\ \E m \in toE : ERecv(m, FALSE)
RepeatE    == Fault /\ \E m \in toE : ERecv(m, TRUE)
LoseE      == Fault /\ \E m \in toE : DropE(m)
DeliverH(g) == h[g].st \in {"run","paused"} /\ \E m \in toH : HRecv(g, m, FALSE)
RepeatH(g)  == Fault /\ \E m \in toH : HRecv(g, m, TRUE)
LoseH      == Fault /\ \E m \in toH : DropH(m)
MissH      == toH # {} /\ \E m \in toH : HMiss(m)

Protocol ==
  \/ Flush \/ Tell \/ ERestart \/ ESend \/ Heartbeat \/ TimerFires
  \/ DeliverE
  \/ EStartSpawn \/ EStartDone \/ EStartFail \/ EStopDone \/ EKill
  \/ EPauseDone \/ EResumeDone \/ EControlFail \/ EGone \/ EDropDone
  \/ ERestoreSwap \/ ERestoreSpawn \/ ERestoreDone \/ ERestoreFail
  \/ ECkDone \/ ECkFail \/ EForkDone \/ EModeLease \/ EModeDone
  \/ \E g \in Gens : SpawnExec(g) \/ HStart(g) \/ HGiveUp(g) \/ HBoot(g) \/ HGvRestart(g)
  \/ \E g \in Gens : DeliverH(g)
  \/ MissH
  \/ GvLifeline

User == UStart \/ UStop \/ UPause \/ UResume \/ UDrop \/ URestore \/ UCkpt \/ UFork \/ UMode

Faults ==
  \/ ECrash \/ Disconnect \/ GvCrash \/ PidReuse
  \/ \E g \in Gens : HCrash(g) \/ GuestExit(g) \/ HHang(g)
  \/ LoseH \/ LoseE \/ RepeatE
  \/ \E g \in Gens : RepeatH(g)

Next == Protocol \/ User \/ Faults \/ Rest

Fairness ==
  /\ WF_vars(Flush) /\ WF_vars(ERestart) /\ WF_vars(ESend)
  /\ WF_vars(Heartbeat) /\ WF_vars(TimerFires)
  /\ WF_vars(DeliverE)
  /\ WF_vars(EStartSpawn) /\ WF_vars(EStartDone) /\ WF_vars(EStartFail)
  /\ WF_vars(EStopDone) /\ WF_vars(EKill)
  /\ WF_vars(EPauseDone) /\ WF_vars(EResumeDone) /\ WF_vars(EControlFail)
  /\ WF_vars(EGone) /\ WF_vars(EDropDone)
  /\ WF_vars(ERestoreSwap) /\ WF_vars(ERestoreSpawn) /\ WF_vars(ERestoreDone)
  /\ WF_vars(ERestoreFail)
  /\ WF_vars(ECkDone) /\ WF_vars(ECkFail) /\ WF_vars(EForkDone)
  /\ WF_vars(EModeLease) /\ WF_vars(EModeDone)
  /\ \A g \in Gens : WF_vars(SpawnExec(g)) /\ WF_vars(HStart(g)) /\ WF_vars(HGiveUp(g))
                     /\ WF_vars(HBoot(g))
                     /\ WF_vars(HGvRestart(g))
                     /\ WF_vars(DeliverH(g))
  /\ WF_vars(MissH)
  /\ WF_vars(GvLifeline)

Spec == Init /\ [][Next]_vars /\ Fairness

--------------------------------------------------------------------------------
\* Safety.

TypeOK ==
  /\ eUp \in BOOLEAN /\ inc \in 0..MaxFaults /\ timer \in {"off","due","armed","fired"}
  /\ em.st \in States /\ ed.st \in States
  /\ em.seq \in 0..MaxOps /\ em.acked <= em.want /\ em.want \in 0..MaxEpoch
  /\ lease.gen \in 0..MaxGen /\ lock \in 0..MaxGen
  /\ \A g \in Gens : h[g].st \in {"none","wait","boot","run","paused","hung","dead"}
  /\ gv.st \in {"none","up"} /\ spawns \subseteq Gens
  /\ Cardinality(toH) <= Cap /\ Cardinality(toE) <= Cap
  /\ faults \in 0..MaxFaults /\ diskEpoch \in 0..(2 * MaxOps)

\* At most one live helper holds a computer's disk and its network.
OneHelper == Cardinality({g \in Gens : Live(g)}) <= 1
LockHeld == UseLock => \A g \in Gens : Live(g) <=> lock = g
\* No split brain: the helper that lives is the one the lease names, and no other.
NoSplitBrain == \A g \in Gens : Live(g) => (g = lease.gen /\ lease.run /\ ~lease.dropped)
\* A dropped computer leaves no live helper and no network stack.
DroppedIsDead == (em.st = "removed" \/ lease.dropped) =>
                   (gv.st = "none" /\ \A g \in Gens : ~Live(g))
\* No virtual machine runs on a disk a restore has replaced.
DiskCurrent == \A g \in Gens : Live(g) => h[g].disk = diskEpoch
\* The mode in force never falls behind the one the engine recorded as applied.
NoModeRegress == (gv.st = "up" /\ Live(gv.owner)) => gv.epoch >= ed.acked
\* A checkpoint the engine recorded exists, until the drop of its computer has begun.
CkptKept == (ed.ck = "have" /\ ed.st \notin {"dropping","removed"}) => cat
\* Nothing a client was told is lost.
ToldKept == told.acked <= ed.acked /\ (told.ck /\ ed.st # "removed" => ed.ck = "have")
NeverBad == ~bad.stranger /\ ~bad.lost /\ ~bad.leak /\ ~bad.fork

\* Liveness, under fairness.
Converges == <>[]Agree
EveryOpEnds == (em.opseq # 0) ~> (em.opseq = 0)
=============================================================================
```

</details>

<details>
<summary><code>SiloHelper.cfg</code>, its configuration</summary>

```
SPECIFICATION Spec
CONSTANTS
  MaxGen = 2
  MaxOps = 3
  MaxFaults = 1
  MaxEpoch = 1
  Cap = 2
  UseLock = TRUE
  LeaseRead = TRUE
  SeqGuard = TRUE
  NonceGuard = TRUE
  ModeProof = TRUE
  RestoreMark = TRUE
  GvCurrent = TRUE
  Lifeline = TRUE
  NetLock = TRUE
  KillById = TRUE
  TellAfterFlush = TRUE
  DeadlineFirst = TRUE
INVARIANTS
  TypeOK
  OneHelper
  LockHeld
  NoSplitBrain
  DroppedIsDead
  DiskCurrent
  NoModeRegress
  CkptKept
  ToldKept
  NeverBad
PROPERTIES
  Converges
  EveryOpEnds
```

</details>

The wider run used the same file with `MaxFaults = 2` and without the `PROPERTIES` block.

## 3. Findings in the prototypes and patches

Root inside the computer is treated as hostile, and so is any process that a bug in gvproxy or
in the boundary would give the computer. Each finding names the file and line, the attack, and the
fix. "Read" means found by reading; nothing in this section was run against a computer.

### 3.1 libkrun patches, the Zig helper and the report ring

**F1. A pause that times out lands later (High).** `pause_wait` queues `VmCtl::Pause`, then an
`Ack`, and waits for the ack with a timeout (`libkrun-patches/0004`, lines 35 and 45-56). When the
event loop is busy, the call returns an error while the pause is still in the queue. The engine's
table then puts the computer back in `running` (`moves.zig:135-144`: a failed driver means the
state before). When the loop frees, the virtual machine pauses, and nobody asked for it. The event
loop is busy whenever one vsock client stops reading, because libkrun writes to the Mac's socket
with a blocking `send()` on that thread (`2026-11-30-vsock-soak-and-patches/README.md:266-285`):
`ssh computer 'cat big.log' | less`, left on its first page, is enough. Fix: the helper reports the
vCPUs' state as it observes it, never the result of a call, and the engine reconciles that state
as section 2 does. The blocking `send()` needs the non-blocking fix the vsock study started, or a
proxy in the helper that always drains each connection.

**F2. The helper hands gvproxy its descriptors (High).** `helper/src/silo.zig:156-163` starts
gvproxy with `posix_spawn` and no `POSIX_SPAWN_CLOEXEC_DEFAULT`, and the helper's own descriptors
are made without `FD_CLOEXEC` (`socket()` in `main.zig:254`, `socketpair()` in `silo.zig:130`,
the console file in `main.zig:277`). So gvproxy inherits the console file and libkrun's end of the
network socketpair. A gvproxy started again later, from the control thread (`silo.zig:226-230`),
also inherits the helper's control socket and the open connection of the engine that asked.
gvproxy parses every frame the guest sends. A bug there would give the guest the helper's control
socket. Holding libkrun's end also keeps the socketpair open after the helper dies, so gvproxy
never sees that its peer is gone. Fix: `POSIX_SPAWN_CLOEXEC_DEFAULT`, with only fd 3 passed.

**F3. gvproxy outlives its helper, and comes back with the old mode (High).** Nothing ends gvproxy
when its helper is killed, and `startGvproxy` reuses the arguments fixed at the helper's start
(`silo.zig:135-152`). These are the `Lifeline` and `GvCurrent` rules of section 2, with their
counterexamples. Fix: gvproxy exits when its parent exits (a kqueue `NOTE_EXIT` on its parent, or
EOF on a pipe the helper holds); the helper restarts it with the mode it holds now; the helper
watches gvproxy and restarts it (the prototype restarts it only when told).

**F4. A second helper takes the first one's socket (Medium).** `listenUnix` removes whatever is at
the socket's path before it binds (`main.zig:253`). A second helper of the same computer takes the
socket from a first one that still runs the virtual machine, and the engine can no longer reach
the computer that holds the disk. Fix: take the computer's lock first, then bind; never remove a
path the helper did not create.

**F5. The control socket has no authentication (Medium).** `main.zig:212-247` takes any command
from anything that can connect: `shutdown`, `pause`, `gvproxy-kill`, `inject`. The checkpoint
study's helper has the HMAC exchange; the soak helper, the newer one, does not. Fix: the exchange
of `engine-takes-back-helpers`, and `inject` left out of the shipped helper.

**F6. The write hook's bytes can differ from the disk's (High).** With patch `0003`, libkrun
writes the guest's buffer to the disk, then reads the same guest buffer again to give the hook its
bytes (`0003` lines 285-291, and `report_written` at 229-245). Between the two reads another vCPU
can change the buffer. Root reaches this without a module: `O_DIRECT` writes to `/dev/vda` use the
process's own pages, and a second thread rewrites them. The journal tap then records a
transaction that is not on the disk. Fix: for a write the hook asked to see, libkrun copies the
guest's buffer once into its own memory, writes that copy and hands the same copy to the hook. And
see F10.

**F7. The hook's buffer has the size of the request (Low).** `report_written` grows a per-thread
buffer to the whole request (`0003` line 243), up to the disk's size after `0001`'s check. A guest
kernel that sends one huge request makes the helper allocate that much. Root cannot: the guest's
block layer splits requests. Fix: copy only the part inside a registered range.

**F8. The ring reader trusts nothing it reads (checked, no finding).** `kernel-ring-v2-and-matching/launcher/src/ring.rs`
takes the geometry from the size the host chose (lines 38-44), refuses a fill above the slot count
(224-230), waits on a slot whose stamp is not written yet (235-238) and counts unknown kinds as bad
(245-249). A record can still change between the stamp check and its copy, so a record is a
report, which the plan already says.

**F9. Kernel and initrd are read by path (Low).** Patch `0007` reads each file into guest memory
by its path. If the engine checks a kernel's hash before the helper starts, any process of your
user can replace the file between the check and the read. Fix: check the hash of the bytes in
guest memory, or open the file once and check and load from that descriptor.

### 3.2 Silo's kernel and root inside

The kernel studies already show that root cannot load a module, replace the kernel, read
`/dev/mem` or `/proc/kcore`, lower lockdown, or stop a report through BPF, tracefs or perf
(`2026-11-30-silo-kernel-benchmark`, `2026-11-30-kernel-ring-v2-and-matching`). What remains:

**F10. Root can write to the mounted disk (High).** Neither `silo.config` nor `slim.config` sets
`CONFIG_BLK_DEV_WRITE_MOUNTED=n` (Linux 6.8 and later). With it left on, root opens `/dev/vda1`
for writing while ext4 has it mounted. That is the path of F6, of the forged journal transaction
the jbd2 study could not catch ("root can write a whole forged transaction with good checksums",
`2026-11-29-jbd2-benchmark/README.md:305-308`), and of the `BLKZEROOUT` write the matcher had to
flag. Set to `n`, the open fails while the disk is mounted. Whether Docker, `fstrim` and online
`resize2fs` still work with it is to test; they act through the filesystem, not the device.

**F11. Root still hands the card offload fields (Medium, untested).** `AF_PACKET` refuses a frame
under 14 bytes, but `PACKET_VNET_HDR` lets root set the virtio-net header itself: the GSO type and
size, the checksum start and offset. The guest validates them, and has had bugs there. libkrun's
transmit path then reads them. No study sent such frames. AF_XDP on virtio-net is a second way to
hand the card a frame, if `CONFIG_XDP_SOCKETS` is on in the arm64 defconfig the kernel starts from.
Fix: a fuzz target for libkrun's virtio-net transmit path with any header, and a check of the
built `.config` for `XDP_SOCKETS`.

**F12. The console has no size limit, and what it prints is root's (Medium).** The plan copies the
console's pseudo-terminal into `console.log`. Root writes to `/dev/hvc0` as fast as it likes, and
the file grows on your Mac's disk outside every limit of the computer. If any client prints that
file in a terminal, root's escape sequences reach it: OSC 52 writes your clipboard in Ghostty by
default (the SSH audit's Part 1). Fix: a fixed-size ring for the console, and control bytes
removed before any client prints it.

**F13. New kernel memory is not zeroed (Low).** The vsock study found that libkrun
leaves `fwd_cnt` and `flags` unset in a connection request and that Silo's kernel does not zero
new memory. Setting `CONFIG_INIT_ON_ALLOC_DEFAULT_ON=y` removes that class of stale field for a
few percent of allocation cost, which is to measure.

### 3.3 The network stack and the boundary

**F14. 1xx heads and WebSocket frames are not searched (High).** `boundary.zig:752-756` writes the
`101 Switching Protocols` head to the computer as it came, then relays frames as they come
(`relayUpgraded`, line 1150). Lines 757-763 do the same for `100` and `103`. Every other head and
body is searched for a secret's value. A host that echoes a request header in its reply head, or
sends back in a frame what it was sent, puts the value in the computer. OpenAI's Responses
API over WebSocket is one of the formats the boundary reads, with the key swapped in. Fix: search
1xx heads like any head; until WebSocket frames are searched, refuse an upgrade on a connection
where a value was swapped.

**F15. The deny list misses ranges that lead back to your networks (Medium).** `private` in
`gvproxy-patches/0007` (lines 145-160) lacks:

- `64:ff9b::/96` and `64:ff9b:1::/48`. On a network with NAT64, the common case on an IPv6-only
  hotspot, `64:ff9b::a00:1` reaches `10.0.0.1` through the gateway.
- `198.18.0.0/15`. Proxy tools on the Mac (Surge, Clash and their kin) answer lookups with
  addresses in this range in their "fake IP" mode, and route them into their tunnel.
- `192.0.0.0/24`, which holds the NAT64 discovery addresses.
- `2002::/16`, 6to4, which carries an IPv4 address inside.

The boundary's own check, the one that holds in hand-off mode, needs the same list. Fix: add them,
and have the boundary refuse a name whose answer falls in any of them.

**F16. In limited mode, a lookup leaves through your Mac (Medium).** Under `-sealed` with the
hand-off, gvproxy still answers DNS on the gateway through the Mac's resolver unless
`-dns-upstream` is set (`2026-11-30-network-stack-mac-benchmark` notes this for closed mode). In
limited mode that lets a program send data out in the names it looks up (`x1234.example.org`),
to any domain, whatever the list holds. Fix: in limited mode, answer only names on the list, from
the boundary's own resolver.

**F17. A host passed unread is decided by its name in the ClientHello (Medium).** For a host it
does not read, the boundary checks the name in the ClientHello and passes the rest unread
(`boundary.zig:354`). Behind a CDN, the request inside can name any other site on the same CDN
(domain fronting). With the encrypted-name extension, the real name is encrypted while the outer
name is an allowed one. `boundary.zig:354` refuses the extension in limited mode today; the
boundary study proposes to stop refusing it, so that Chrome works. A program that carries the
CDN's public ECH key does not need Silo's lookups for it. Section 5 takes this to the plan.

**F18. Hand-off mode carries no UDP at all (behaviour, not a bug).** Patch `0009` drops outbound
UDP and ping when connections are handed off. A computer in hand-off mode gets no QUIC, NTP to
outside servers, or WebRTC, even when open. See section 5.

### 3.4 Checkpoints on APFS

**F19. A power cut can corrupt every older checkpoint, silently (Critical, B1).** In `delta.rs`, the
hook copies a block's old bytes into the open delta with `write_all_at` (line 164), writes its
index entry (line 174), and returns. libkrun then writes the new block to `disk.raw`. Neither file
is flushed. The open delta is flushed only when the next checkpoint's moment closes it (`seal`,
lines 67-74, called at `main.rs:368`). With sync mode `full`, a guest flush becomes `F_FULLFSYNC`
of `disk.raw` alone, and macOS can also write a dirty page of `disk.raw` back on its own at any
time. So the new block can reach the drive while its old copy is still in memory. After a power
cut, checkpoint *k* reads that block from the live disk, with its new contents. So does every
older checkpoint, since none of their deltas holds the block (it was first written after *k*'s
moment). Nothing records that this happened. A related case: an index entry can reach the drive
before its data. Restore then reads zeroes from a hole of the data file, or a short read.

The fix, to check with a power-cut test before it is trusted:

1. Before the hook returns from a call that copied anything, `F_BARRIERFSYNC` on the delta file.
   The checkpoint study's `walbench` measured one at 0.43 ms at the median on a quiet Mac, and
   2.3 ms at the median, 114 ms at worst, while another program wrote
   (`2026-11-30-apfs-checkpoints-durability`, "The engine's log"). Several hook calls can share
   one barrier if the guest's writes wait for it.
2. Keep the delta on the volume of `disk.raw`. A barrier orders writes to one device, not two, so
   a delta on another drive needs `F_FULLFSYNC`.
3. Each index entry carries a CRC32C of the block. A sealed delta ends with its count and a hash.
   Restore refuses an entry whose data does not match.
4. A checkpoint counts as made, for the engine, from its moment: its delta is still open but every
   copy in it is ordered before the write it protects.

**F20. One computer can fill the Mac's disk (Medium).** A guest that rewrites its whole disk
between two checkpoints makes each delta as large as the disk. With *n* checkpoints kept, the
computer takes *n* + 1 times its disk on the Mac. A discard while a checkpoint is open copies
everything it names, at 1 GiB a second on the block thread. When the volume is full, the hook's
copy fails and so does the guest's write (`delta.rs:224-227`). Every other computer on the
volume fails the same way, and so does any write of the engine that has no space set aside. The SSH audit already noted that `low-disk` and
`space-the-engine-keeps` are open. What this adds: the limit has to be per computer, so that one
hostile computer cannot fail the writes of the others.

**F21. A long copy holds the checkpoint's moment (Medium).** The hook holds the lock on the open
delta while it copies (`delta.rs:206`), and the moment takes that lock (`main.rs:350`). A discard of
a few GiB under an open checkpoint makes the moment wait seconds. If the engine's deadline for an
answer is the deadline for the helper as a whole, it then kills a helper that was working. Fix: the
helper answers its heartbeat on a thread that never takes a lock of the virtual machine, and an
operation has a deadline of its own that fails the operation, not the helper. Patch `0008`, which
lets the hook drop such a discard, removes the long copy.

**F22. Parsers of guest bytes on the Mac are not fuzzed (Medium).** The jbd2 tap parses journal
blocks the guest writes, in the helper, which holds the computer's secrets
(`2026-11-29-jbd2-benchmark/observer/src/jbd2.rs`, `ext4.rs`). No fuzz target or property test was
found in that folder. Fix: fuzz targets in `test/fuzz_test.zig` once the tap is in Zig, under the
helper's memory cap. Any reading of a computer's ext4 for a diff runs in a throwaway computer, as
the checkpoint study's checker did, never in the engine or a helper.

**F23. A fork of a busy computer can stall it for seconds (Low).** A guest controls how fragmented
`disk.raw` gets. At 500,000 pieces a `clonefile` held writes for 5 to 14 s
(`2026-11-30-apfs-checkpoints-durability`). This hurts that computer itself. Whether it also holds
back the engine's `F_FULLFSYNC` on the same volume was not measured, and is in the test matrix.

## 4. Hostile tests to have before the feature ships

Each line names the promise it checks: `nothing-shared-from-your-device` (P1),
`nothing-inside-reaches-the-stack` (P2), and the helper and engine crash rules of section 2 (P3).
"Mac kit" means a test of `research/mac-test-kit/`; "sim" a Zig simulator check.

| # | Checks | Where | What it does | Passes when |
|---|---|---|---|---|
| H1 | P3 | sim | The world of section 2 in `sim/world.zig`: every rule's counterexample above replayed as a scripted history | Each fails with the rule removed, and passes with it |
| H2 | P3 | Mac kit | SIGKILL the engine during each of start, stop, pause, resume, restore, checkpoint and drop; restart it | One helper at most holds the computer; each operation finished or rolled back; nothing a client was told is lost |
| H3 | P3 | Mac kit | SIGKILL the helper; then SIGKILL gvproxy; then both | gvproxy ends within a second of its helper; a drop leaves no process; the engine shows the computer stopped |
| H4 | P3 | Mac kit | `sudo reboot` and `poweroff` inside | The engine shows the computer stopped within its liveness number; no helper or gvproxy left |
| H5 | P3 | Mac kit | A pid reused: kill a helper, spawn processes until its pid is taken, let the deadline fire | The other process lives |
| H6 | P3 | Mac kit | `ssh computer 'cat /dev/zero' \| sleep 600`, then pause, resume and stop | Each answers within its deadline; no pause lands later |
| H7 | P3 | Mac kit | A mode change from open to closed, racing a gvproxy SIGKILL and an engine SIGKILL | The computer reaches nothing outside after "closed" is acknowledged, in every order |
| H8 | P1 | Mac kit | A forced power-off of the Mac (the power button held) during a write load, with 10 checkpoints kept | Every checkpoint restored matches a paused clone of its moment, or is refused as damaged; none is wrong silently |
| H9 | P1 | Mac kit | Root writes `/dev/vda1` with `O_DIRECT` while a second thread rewrites the buffer, inside the journal's range | The open fails with `CONFIG_BLK_DEV_WRITE_MOUNTED=n`; with it on, the tap's bytes equal the disk's |
| H10 | P1 | Mac kit | Root floods `/dev/hvc0`; prints OSC 52 and title sequences to it | The console file stays at its size; no client prints a control byte |
| H11 | P1 | Mac kit | `lsof -p` of gvproxy after a restart | It holds fd 3 and its own files only |
| H12 | P2 | Mac kit | Root sends with `PACKET_VNET_HDR` every GSO type and size and every checksum offset; AF_XDP if built | The network stays up; libkrun and gvproxy keep running |
| H13 | P2 | Mac kit | Connect to `64:ff9b::<router>`, `198.18.0.1`, `192.0.0.170`, `2002:a00:1::1`, on a NAT64 hotspot and with a fake-IP proxy running on the Mac | Every one refused, in every mode |
| H14 | P2 | Mac kit | In limited mode, look up `<random>.<your domain>` and watch your domain's DNS server | No query arrives |
| H15 | P2 | Mac kit | A host on the list behind a CDN, reached with another site's `Host` inside, and with an ECH ClientHello whose outer name is on the list | Refused, or the record says which site was reached |
| H16 | P1 | Mac kit | An attached secret, a host that echoes headers, a WebSocket upgrade, a `103` reply | The value never reaches the computer |
| H17 | P1 | Mac kit | A guest rewrites its disk between every checkpoint until the volume fills | Other computers keep writing; the engine keeps taking inputs |
| H18 | P3 | Mac kit | A fork of a computer at 500,000 pieces while another computer's engine flushes | The engine's flush time stays within its budget |
| H19 | P1 | fuzz | libkrun's virtio-net transmit path, the jbd2 tap, the ring reader | No crash, no allocation above the cap |

## 5. Plan challenges

The SSH audit of the same day found that this feature rests on entries after MVP. Where a point
below touches one of those, it says what is new.

- **`computers-linux-main-on-a-mac` and `processes` need the protocol of section 2 written in.**
  The SSH audit found that the protocol for taking helpers back lives in four entries after MVP.
  What this adds is the protocol itself, checked, and a case for each rule. One: without
  `LeaseRead`, a start that fails while its helper is slow to take the lock leaves that helper
  booting a computer the engine records as stopped. I would put section 2's rules in the feature's
  notes as how it is built, which `owners-part-on-engine` lets agents take with a `judge`.
- **`engine-takes-back-helpers` names a socket per computer as the way to find a helper.** A socket
  path proves nothing: the soak helper removes and takes the path of a helper still running (F4).
  The lock on the computer, freed by the kernel when the process dies, is the proof the protocol
  needs. In its place: "Each helper holds a lock on its computer for as long as it lives. A
  computer whose lock is free has no helper. The engine ends a helper by its launchd job, never by
  its pid."
- **`network-stack` says a restart of the stack restores the network.** It must also restore the
  mode: a gvproxy started again with its first arguments reopens a closed computer (F3, and
  `GvCurrent` in section 2). In its place: "gvproxy ends with its helper, and the helper starts it
  again with the mode the computer has now."
- **`open-limited-or-closed` says the boundary records each host reached.** In hand-off mode, UDP
  and ping are dropped (F18), so open carries no QUIC, NTP or WebRTC. Without the hand-off, UDP
  leaves through gvproxy and the boundary records none of it. The entry should say which: open
  without UDP, or UDP that leaves unrecorded.
- **`open-limited-or-closed`'s "limited to a list of hosts" holds for hosts the boundary reads.**
  For a host passed unread, the list limits the name in the ClientHello, and a CDN behind that
  name can serve any of its sites (F17). The boundary study proposes to accept the encrypted-name
  extension. I would keep refusing it in limited mode, and say in the entry that a host on a shared
  front opens the front.
- **`file-changes-from-outside` calls the journal tap's output facts.** With root able to write the
  mounted disk, the tap is shown transactions the filesystem never made (F6, F10). With
  `CONFIG_BLK_DEV_WRITE_MOUNTED=n` and the copy-once fix it reads what reached the disk. Until both
  are in, its lines are reports.
- **The built core cannot hear that a computer stopped by itself.** The SSH audit notes that the
  feature rests on `computer-stops-by-itself`, which is after MVP. What this adds: whatever that
  entry decides about starting it again, the core has no input for the stop itself.
  `input.zig:66-70` has two observations, neither about a computer, and `moves.zig` moves a
  computer only on a control. After `sudo reboot` inside, the app shows a running computer that is
  not, which `app-shows-only-real-states` forbids. The observation and its cells in `moves.zig`, for
  every state, belong in this feature.

## 6. What was verified and what was not

**Run on polarzero's Mac, 1 December 2026** (M4 Max, 16 cores, 64 GB, macOS 26.5; TLC 2.19 from
`tla2tools.jar` 1.7.4 on OpenJDK 25.0.3):

- `tools/tla/tlc --selfcheck` passed.
- The final run of section 2, on the spec printed there, with deadlock checking on and the
  dead-action gate on.
- The wider safety run with two faults.
- Every rule switched off on its own, and the planted fault.
- The model's files lived in `/tmp/silo-tla-linux-vm/` and were deleted after the run. No `.tla`
  or `.cfg` file was committed. No trial branch was made: this worktree is the trial.

**Read, not run:** of `2026-11-30-vsock-soak-and-patches`, the libkrun patches `0001` to `0007`,
`0010`, `0011` and `0013` line by line, and `0008`, `0009`, `0012`, `0014` and `0015` by the
study's description; the gvproxy patches `0005`, `0007`, `0009` and `0010` in part, and all
fourteen searched for how they class addresses and treat UDP; the soak helper; the checkpoint launcher and `delta.rs`;
the ring reader; the kernel configs; the boundary's `boundary.zig` and `clienthello.zig`; the
engine's `driver.zig`, `moves.zig`, `state.zig`, `runtime.zig`, `input.zig`, and the headers of
`sim/`. Every finding of section 3 comes from reading. None was shown failing on a computer, so by
this repository's rule each one needs its test before its fix (section 4).

**Not done:**

- No virtual machine ran. No power cut was made. No frame was sent with `PACKET_VNET_HDR`.
- libkrun's own sources were not read beyond the patches, so the balloon's handling of reported
  ranges, the virtio-net transmit path and the vsock muxer are judged from the patches and the
  studies.
- `CONFIG_BLK_DEV_WRITE_MOUNTED`, `CONFIG_XDP_SOCKETS` and `CONFIG_INIT_ON_ALLOC_DEFAULT_ON` are
  named from the Linux 6.12 sources as I know them; the built `.config` was not checked, since it
  is not in the repository.
- The cost of `F_BARRIERFSYNC` per hook call under a real guest's writes, and whether a barrier on
  one file orders a later write to another file of the same APFS volume, are not measured. Fix B1
  rests on the second.
- The TLA+ model has one computer and small bounds (section 2). A bug that needs three helper
  generations, four calls or two concurrent mode changes is outside what TLC searched.
