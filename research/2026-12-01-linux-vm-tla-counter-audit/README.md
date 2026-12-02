# Linux computers on your Mac: Track 4's helper protocol, attacked with a second TLA+ model

An agent's work, 1 December 2026, for polarzero. Track 4 checked the protocol between the engine,
each computer's helper and the helper's gvproxy with TLC, for `computers-linux-main-on-a-mac`. Its
report is `research/2026-12-01-linux-vm-hostile-design-and-tla/README.md` on the branch
`research/linux-vm-hostile-audit` (commit `b4f0e3b4d`), not yet on `main`. Its model has one
computer, one engine and two helper generations, and takes several steps as one.

This report tries to break that protocol where the model is simpler than a Mac:

- steps a crash or another process can come between;
- a computer that takes the names of an earlier one;
- two engines at once;
- launchd as it behaves, measured on this Mac;
- a guest that stops itself during your calls;
- deadlines that pass while the helper is healthy.

It changes no verdict and writes nothing in `plan/` or `engine/`. No `.tla` or `.cfg` file is in
the repository: both are printed in section 3.4.

## 1. Verdict

Track 4's rules hold. The second model keeps the ones its attacks touch:

- the lock as the only proof that a helper is gone, and the lease read under that lock;
- numbered commands;
- a helper ended by its launchd job;
- clients told only what is flushed.

Track 4's other rules (a mode change acknowledged only on proof, the restore mark, gvproxy that
dies with its helper and restarts with the current mode) are about state this report's attacks do
not change. They stay checked by Track 4's model, which this report ran again (section 3.3).

One of Track 4's rules rescued my own model. Track 4 counts a lease that says "do not run" as proof as good
as a free lock. When my first draft dropped that, TLC found a deadlock (section 2.8).

Three things break, and three are weaker than Track 4's report says. Each needs a line in the
first build worker's brief.

| # | What breaks | Shown by | Severity | Fix |
|---|---|---|---|---|
| C1 | One late answer, and the engine kills a running computer. Track 4's model does this; no invariant forbade it | Track 4's spec unchanged, one property added: 16 states, 1 fault | High | A1 |
| C2 | Giving up a start reads the lock, then writes the fence. A helper that takes the lock between the two boots a computer the engine records as stopped | Second model: 11 states, 1 fault | High | A2 |
| C3 | When the engine loses its record, the next computer gets id 1 again, and with it the folder, lease, socket and launchd job of a computer still running | Second model: 8 states, 1 fault | High | A3 |
| C4 | Track 4's liveness properties hold for a protocol in which every start fails | Track 4's spec unchanged, one property added: 11 states then stuttering, no fault | Medium | A4 |
| C5 | A drop ends while a helper it launched has not read its lease yet, and the computer's launchd job stays loaded | Track 4's spec, one invariant added: 9 states, no fault. Second model: 14 states | Medium | A5 |
| C6 | Without launchd, a lease written after the helper is started lets two processes share one generation. The second boots after the first stops: a reboot nobody sees | Second model: 19 states, 1 fault | Low: launchd prevents it (measured) | A6 |

What held:

- **Two engines at once.** Without a lock, a hung engine that wakes up writes its old record over
  the one a client was told of (section 2.7). The engine already holds `<data>/engine/lock` with
  `flock` before it reads anything (`engine/src/loop/datadir.zig:5,155-165`). The model with the
  lock passes.
- **`launchctl bootout` is not proof of death.** Measured on this Mac, it returns in 0 s while
  the process lives on until it exits or launchd kills it at `ExitTimeOut`. Track 4 never takes
  bootout as proof: the lock is the proof. The second model splits the two steps and passes.
- **A guest that stops itself** (`sudo reboot`, a kernel panic) racing a stop, pause, resume,
  drop or engine crash: no violation in the final run (one fault) or in the wider safety run
  (two faults).
- **Mac sleep.** The engine's clock is `CLOCK_UPTIME_RAW` on a Mac, which stops while the Mac
  sleeps (`engine/src/io/sys.zig:525-528`). The runtime carries it across engine restarts and Mac
  reboots (`engine/src/loop/runtime.zig:69,109-110`). So a sleep fires no deadline. An answer that
  is late under load or just after a wake still can, and that is C1.
- **A computer dropped and set up again with the same name.** Within one history it gets a new
  id, so new names. The final run includes it.
- **Several computers.** Two computers with different ids share nothing in this protocol except
  the engine's crash. Each is one instance of the model. They meet only when one takes the names of
  another, which is C3.

## 2. The counterexamples

Each trace is TLC's shortest (one worker, breadth first). The traces use these notations:

- a process is `computer.generation:state`, so `1.1:wait` is computer 1's helper of generation 1,
  started by launchd and not yet holding the lock;
- a lease is `g1Re1` for "generation 1, run, effect 1", and `g1-e1` once fenced (run = false);
- `em` is the engine's state in memory and `ed` what it has flushed.

### 2.1 C1: one late answer kills a running computer

This property was added to Track 4's spec. No action was changed.

```tla
KillsOnlyUnwanted ==
  [][ (\E g \in Gens : timer = "fired" /\ timer' = "off" /\ h[g].st \in {"run","paused"}
                       /\ h'[g].st = "dead")
      => em.st \notin {"running","paused","pausing","resuming"} ]_vars
```

TLC, 16 states, one fault:

| State | Action | What happens |
|---|---|---|
| 2-10 | `UStart` … `DeliverE` | The computer starts. Its helper boots and answers |
| 11-12 | `Heartbeat`, `ESend` | The engine asks again, and arms the deadline |
| 13 | `TimerFires` | The deadline passes while the helper serves. Track 4 counts this as the fault |
| 14-15 | `EStartDone`, `Flush` | The computer is recorded running |
| 16 | `EKill` | The engine kills the helper of a running computer |

The second model finds the same in 15 states (`NeverBad`, `killServing`).

**Why.** Track 4's `DeadlineFirst` says that once a deadline has passed, nothing is sent until
the helper is ended. A deadline is a guess about time. A Mac short of memory makes it wrong, and so
do an `F_FULLFSYNC` of 114 ms (the checkpoint study's worst case) and the first second after a
wake. The price is your running computer and everything in it. `engine-takes-back-helpers`
(answered) says: "A helper the engine cannot reach counts as not observed, never as stopped." And
under `computer-stops-by-itself` (answered), the engine would then start it again and alert you
that it stopped by itself, blaming the guest for the engine's own kill.

**Fix: A1.**

### 2.2 C2: a start given up between check and fence

TLC, 11 states, one fault (`RecordedStoppedIsDead`):

| State | Action | What happens |
|---|---|---|
| 2-3 | `UStart`, `Flush` | Start is flushed |
| 4 | `ELaunchA` | The lease names generation 1: `g1Re1` |
| 5 | `ELaunchB` | `launchctl bootstrap`: process `1.1:wait` |
| 6-7 | `ESend`, `TimerFires` | The first command's deadline passes before the helper has taken the lock. The helper lives, so the deadline was early: the fault |
| 8 | `EStartGiveUp` | The engine reads the lock: free. It decides the start failed |
| 9 | `HStart` | `1.1` takes the lock and reads the lease: it names generation 1 and run. It boots |
| 10 | `EStartFailed` | The engine writes the fence `g1-e1` and records the computer stopped |
| 11 | `Flush` | The record says stopped. Helper `1.1:run` runs a virtual machine |

**Why.** Track 4's `EStartFail` reads the lock and writes the lease in one step. On a Mac these
are two system calls in two processes, and launchd starts a helper whenever it gets to it. A helper
that is slow to start (a Mac short of memory) fits between them. The same order is safe in a stop or a drop only because
no other process of that generation can be waiting then (C6 shows when one can).

**Fix: A2.** My first version of A2 kept the decision to give up in memory. TLC then found a crash
after the fence and before the flush: after a restart, a helper booted before the fence ran on,
and nothing stopped it. In A2 the fence itself is the record of the decision.

### 2.3 C3: a new history takes a running computer's names

TLC, 8 states, one fault (`LeaseNamesLive`; `DiskCurrent` breaks in the same state):

| State | Action | What happens |
|---|---|---|
| 2-6 | `UStart` … `HStart` | Computer 1 starts; helper `1.1:run` holds its lock |
| 7 | `ELoseState` | The engine's saved state is gone. It starts a new history, and its id counter starts at 1 again |
| 8 | `USetup` | The next computer gets id 1. Setup writes a new lease and a new disk into computer 1's folder, under helper `1.1`, which still runs |

**Why.** The first build's specs name everything outside the engine by computer id:
`computers/c<id>/`, `computers/c<id>/helper.key`, `run/helpers/c<id>.sock` and the launchd job
`com.amontlabs.silo.helper.c<id>` (`research/2026-11-24-first-build-specs/formats.md`,
`2-main-runs.md:63`). Ids come from counters that restart with each history: `State.init` in
`engine/src/core/state.zig` sets them back, and `engine/src/loop/store.zig:288-296` starts a new
history when it finds no saved state. The engine's record already keeps each history in a folder
of its own because ids of two histories "may be the same" (`engine/src/loop/recording.zig:7-9`).
The simulator already has the fault: "The engine's files are lost: a new history begins"
(`engine/sim/actions.zig:290-291`).

An engine that lost its record while helpers run is a case `engine-takes-back-helpers` names: "A
helper it finds and has no row for keeps running under its rules." With names by id, the engine
cannot tell that helper from its new computer. The same happens when `engine/` is put back from a
backup older than some computers: the restored counter hands out ids that existing folders use.

Beyond the model, on disk: setup swaps `live.new/` into `live/`, which moves the running
computer's disk aside, and `live.new/` is removed at the next start. The old computer's disk is lost
when it stops. The new computer's `launchctl bootstrap` fails, since the label is loaded (measured),
unless the engine boots the old computer out, which the decision forbids.

**Fix: A3.**

### 2.4 C4: Track 4's liveness holds when every start fails

This property was added to Track 4's spec, with `MaxOps = 1` (one call, a start):

```tla
StartRunsIfNoFault == [](faults = 0) => ((em.st = "starting") ~> (em.st = "running"))
```

TLC: 11 states, then stuttering, no fault. The start spawns its helper, the helper waits for the
lock, `EStartFail` fires because the lock is still free, the record says stopped, and the helper
gives up.

**Why.** `EStartFail` is enabled by `Dead`, and `Dead` holds from the moment the lease is written
until the helper takes the lock. `EveryOpEnds` counts a failed start as ended. `Converges`
accepts a stopped computer. So both pass, and nothing in Track 4's run checks that the protocol
ever starts a computer.

My own model failed this property once, for a second reason: it sent the first command, which arms
the deadline, after the lease was written and before `bootstrap`. A start with no fault then timed
out before its helper existed.

**Fix: A4.** The final run checks `StartRunsIfNoFault` and passes.

### 2.5 C5: a drop leaves a launched helper behind

This invariant was added to Track 4's spec:

```tla
DropLeavesNoLaunch == em.st = "removed" => (spawns = {} /\ \A g \in Gens : h[g].st # "wait")
```

TLC, 9 states, no fault: start, spawn, `EStartFail` (the lock is free), the record says stopped,
drop, `EDropDone`. Helper 1 is launched and has not run yet.

In Track 4's model it later reads `lease.dropped` and exits. On disk, a drop removes the computer's
folder, lease included, so the helper must exit when it finds no lease. Its launchd job also stays
loaded. Measured on this Mac, a job stays loaded after its process ends (`state = not running`)
until it is booted out. Within one history, that leaves an entry in launchd until you log out.
With C3 unfixed, the loaded label of a dropped `c1` makes every `bootstrap` of the next `c1` fail.
The second model finds the leftover job in 14 states.

**Fix: A5.**

### 2.6 C6: a lease written after the helper is started, without launchd

TLC, 19 states, one fault (`BootOnce`):

| State | Action | What happens |
|---|---|---|
| 4 | `ELaunchA` | Process `1.1:wait` is started for generation 1. The lease does not name it yet |
| 5-6 | `ECrash`, `ERestart` | The engine crashes and starts again. It does not know about `1.1` |
| 7-8 | `ELaunchA`, `ELaunchB` | A second process of generation 1 is started. The lease names generation 1 |
| 10-14 | `HStart` … `Flush` | The first one boots. The computer is recorded running |
| 15-18 | `UStop` … `DeliverH` | You stop it. The first process exits and frees the lock |
| 19 | `HStart` | The second process takes the lock. The lease still names generation 1 with run, since the stop has not finished. It boots |

With launchd as the first build plans it, this cannot happen. launchd refuses a second
`bootstrap` of a loaded label (measured: `Bootstrap failed: 5`), and the job stays loaded until the
engine boots it out after its process ended. The second model with the lease written after
`bootstrap` and launchd on passes (section 3.3). The rule matters if helpers are ever started
another way. The take-back study also measured double fork with `setsid`, which has no such
guard.

**Fix: A6.**

### 2.7 Two engines at once (held by the existing lock)

TLC, 9 states, one fault (`ToldKept`): a drop is flushed; the engine hangs (a stop signal, a stuck
flush) with "dropping" in memory; a second engine starts, finishes the drop and tells the client;
the first wakes and writes "dropping" over the record.

The engine takes `flock` on `<data>/engine/lock` before it reads a byte, and stops with
`EngineAlreadyRunning` when another holds it. It opens the file close-on-exec
(`engine/src/io/sys.zig:56`), so a `launchctl` child of a crashed engine cannot hold it. The final
run has the lock and passes. The helper driver must keep it that way: every process the engine
starts gets no descriptor of `<data>/engine/`.

### 2.8 A crash between the fence and its flush (held by Track 4's rule)

My first `EGone` required the lease to say "run". The two-fault run then deadlocked in 25 states:

1. The guest exits; launchd's job is booted out.
2. `EGone` writes the fence and moves the computer to stopped, in memory only.
3. The engine crashes before the flush.
4. After the restart, the record says running, the lease says not to run, no helper lives, and no
   action can move the computer again.

Track 4's `Dead == ~lease.run \/ Free` covers this: a fence already on disk is proof enough to
finish recording stopped. The final spec keeps Track 4's rule.

## 3. The hardened protocol

### 3.1 Amendments to Track 4's protocol

- **A1. A passed deadline kills only a helper whose virtual machine is wanted gone.** That means
  a stop, a drop, a restore before its swap, or a start being given up (A2). In every other case,
  the operation under way fails, the computer is shown as not observed, and nothing more is sent
  until an answer comes or you act. Track 4's other half stays: a resend never moves the deadline.
  A pause that timed out and lands later is then a seen state that differs from the wanted one,
  and the engine sends "run" again.
- **A2. Fence first, then prove.** To give up a start, the engine writes `run = false` with the
  start's effect into the lease and flushes it. Only then does it read the lock. A helper that
  takes the lock after the fence reads it and exits. A helper that took it before is seen holding
  it, and the engine stops it (A1 allows that). The fence is also the record of the decision: a
  lease that names the start's effect and says not to run means "this start is being given up",
  and a restarted engine carries on with it.
- **A3. A computer's names outside the engine never repeat.** Before it hands out any id, a
  starting engine lists launchd's Silo jobs and the computers' folders. Any it has no row for is a
  foreign helper: it keeps running, you are told, and its names are never used again. There are two
  ways to make sure of the last part:
  - each computer gets a random 64-bit id at setup, used for its folder, socket, key and launchd
    label. In 16 hex characters, `run/helpers/<id>.sock` stays under macOS's 104-byte limit for a
    socket path; the 128-bit history id would not fit beside it;
  - or the scan raises the engine's id counter past every id it found, before any id is handed out.
    That also covers an `engine/` put back from an older backup, whose counter is behind the
    folders.
- **A4. A start gives up only on its deadline, or once launchd shows no live job for it.** Its
  deadline starts once `launchctl bootstrap` has returned, never before.
- **A5. A drop ends only once launchd holds no job of the computer.** The engine boots the job
  out, and waits until `launchctl print` no longer finds it. A helper that finds no lease exits.
- **A6. The lease names a new generation, and is flushed, before launchd is asked to start it.** A
  generation is never started twice.
- **A7. launchd, as measured, is part of the protocol.**
  - Each helper job has one label per computer, `RunAtLoad`, and no `KeepAlive`.
  - The engine bootstraps a job only when `launchctl print` finds no job of that label.
  - The engine proves a helper gone by its lock, never by `bootout` returning.
  - A helper job keeps `AbandonProcessGroup` at its default, false. Measured: when the job's main
    process was killed, launchd killed the child in its process group. That is Track 4's
    `Lifeline` for free, as long as gvproxy stays in the helper's process group (no `setsid`). The
    first build's specs set `AbandonProcessGroup true` on the engine's and the recorder's jobs
    (`research/2026-11-24-first-build-specs/1-engine.md:38`). Helper jobs must not copy it.

### 3.2 Text for the feature's notes

Track 4's report ends with a `## Protocol model` section for the notes of
`computers-linux-main-on-a-mac`. The block below goes after it, as written:

````markdown
### Counter-audit, 1 December 2026

An agent's part, from `research/2026-12-01-linux-vm-tla-counter-audit/README.md`, on polarzero's
M4 Max (16 cores, 64 GB, macOS 26.5), with `tools/tla/tlc` (TLC 2.19, `tla2tools.jar` 1.7.4). A
second model, `SiloSplit.tla`, splits the steps a crash can come between: the lease and
`launchctl bootstrap`, `bootout` and the helper's exit, giving up a start, a hung engine and a new
one. It also lets a computer take an earlier computer's names. No `.tla` or `.cfg` file is in the
repository.

Track 4's rules stay. These change or are added:

1. A passed deadline kills only a helper whose virtual machine is wanted gone (a stop, a drop, a
   restore before its swap, a start being given up). Otherwise the operation fails and the
   computer is shown as not observed.
2. To give up a start, the engine writes and flushes the lease's fence (`run = false` with the
   start's effect) before it reads the lock. That fence is the durable record of the decision.
3. A computer's folder, lease, lock, socket, key and launchd label are named so that no other
   computer ever uses them, even after a new history. At start the engine lists launchd's Silo
   jobs and the folders, and reports any it has no row for, without stopping them.
4. A start gives up only on its deadline, or once launchd shows no live job for it. The deadline
   starts after `launchctl bootstrap` returns.
5. A drop ends only once launchd holds no job of the computer.
6. The lease names a generation, flushed, before launchd is asked to start it.
7. Each helper is a launchd job, one label per computer, with `AbandonProcessGroup` left false so
   launchd ends gvproxy with it. A helper is proved gone by its lock, never by `bootout`.

- **The final run.** `tools/tla/tlc -config SiloSplit.cfg SiloSplit.tla`, deadlock checking on,
  no `--allow-dead-actions`, ten invariants, three temporal properties under weak fairness
  (`Converges`, `EveryOpEnds`, `StartRunsIfNoFault`): 655,181 states generated, 212,359 distinct,
  depth 62, no error, in 1 min 47 s. Bounds: two computers in turn (the second after a drop, or
  after the engine lost its record), two generations each, three launches, three calls per
  computer, one fault.
- **Zero dead actions.** All 38 actions besides `Init` fired. `HGiveUp` and `Rest` fired only into
  states already found.
- **A wider safety run.** Two faults, the ten invariants, deadlock checking and the dead-action
  gate on: 8,905,897 states generated, 2,751,235 distinct, depth 66, no error, in 1 min 1 s.
- **The planted fault.** `EStartFailed` was changed to record a start as failed on its fence
  alone, without the lock free. TLC printed an 11-state counterexample ending in
  `RecordedStoppedIsDead`.

Each rule switched off on its own (safety, `--allow-dead-actions`):

| Rule switched off | TLC | The case |
|---|---|---|
| A1, deadline kills only what is wanted gone | `NeverBad`, 15 states | One late answer kills a running computer |
| A2, fence first | `RecordedStoppedIsDead`, 11 states, 1 fault | A helper boots between the engine's check of the lock and its fence |
| A3, names never repeat | `LeaseNamesLive`, 8 states | A new history's first computer writes its lease and disk under a running helper |
| A5, drop waits for launchd | `DropLeavesNothing`, 14 states, 1 fault (the guest stops during the start) | A drop ends with the computer's launchd job still loaded |
| A6 and launchd, both off | `BootOnce`, 19 states | Two processes of one generation; the second boots after you stop the first |
| A6 off, launchd on | No error, with the dead-action gate on | launchd refuses the second job |
| Data-directory lock (already built) | `ToldKept`, 9 states | A hung engine wakes and writes its old record over what a client was told |

A4 has no switch. Its evidence is `StartRunsIfNoFault`: it failed on this model's first draft,
which armed the deadline before `bootstrap`, and it fails on Track 4's spec.

Added to Track 4's spec, with no action changed: `KillsOnlyUnwanted` fails in 16 states,
`DropLeavesNoLaunch` in 9 states, and `StartRunsIfNoFault` in 11 states with no fault.
````

### 3.3 Runs

All runs on polarzero's M4 Max (16 cores, 64 GB, macOS 26.5), `tools/tla/tlc` with TLC 2.19 and
`tla2tools.jar` 1.7.4 on OpenJDK 25.0.3, 1 December 2026.

| Run | Config | Result |
|---|---|---|
| Track 4's final run, reproduced | Track 4's `SiloHelper.tla` and `.cfg` as printed | No error, the same numbers as Track 4's: 26,118,010 generated, 5,076,619 distinct, depth 48, zero dead actions. 16 min 43 s, with other agents' TLC runs on the same cores |
| C1 on Track 4's spec | `KillsOnlyUnwanted`, safety | Action property violated, 16 states |
| C5 on Track 4's spec | `DropLeavesNoLaunch`, safety | Invariant violated, 9 states |
| C4 on Track 4's spec | `StartRunsIfNoFault`, `MaxOps = 1` | Temporal property violated, 11 states then stuttering; 1,994 distinct states |
| Final | `SiloSplit.cfg` below | No error. 655,181 generated, 212,359 distinct, depth 62, 1 min 47 s, zero dead actions |
| Wider safety | Final with `MaxFaults = 2`, no properties | No error. 8,905,897 generated, 2,751,235 distinct, depth 66, 1 min 1 s, zero dead actions |
| Planted fault | `EStartFailed` without proof | `RecordedStoppedIsDead`, 11 states |
| A6 off, launchd on | `LeaseFirst = FALSE`, safety, dead-action gate on | No error. 2,437,657 generated, 773,899 distinct, depth 62, 29 s, zero dead actions |
| Launchd off, A6 on | `Launchd = FALSE`, safety, without `DropLeavesNothing` (which needs launchd to hold) | No error. 472,534 generated, 156,489 distinct, depth 59, 9 s. `EUnload` cannot fire without launchd, so this run used `--allow-dead-actions` |
| Each rule off | Section 3.2's table | As listed there |

Action coverage of the final run, as TLC printed it (distinct states found / transitions):

```
UStart            7350 /    7467
UStop             7023 /    7773
UPause            5639 /    6033
UResume           1531 /    1740
UDrop             7376 /    7467
USetup             228 /     832
Flush            56534 /   86424
Tell              7674 /  100665
ECrash            1925 /    7264
ERestart          1548 /    2180
EHang             6279 /    7264
EWake                8 /    7417
ELoseState         255 /    7264
ESend            10995 /   25705
Heartbeat         2265 /    5782
TimerFires        8643 /   50178
ELaunchA          1390 /    4005
ELaunchB          1392 /    1407
EUnload           7280 /   34022
EStartDone        2055 /    3417
EStartGiveUp      1967 /    3044
EStartFailed      3575 /    3989
EDeadline         9375 /   26558
EStopDone        13560 /   14980
EPauseDone        1322 /    2042
EResumeDone        974 /    1701
EControlFail      2670 /    3120
EGone             4502 /    8672
EDropDone         4051 /    4113
HStart            2692 /    6354
HGiveUp              0 /     148
HTermExit         1234 /    3142
GuestExit         1544 /    1884
HHang             2420 /    2963
Rest                 0 /    5675
DeliverE          5471 /  109983
DeliverH         10145 /   31540
MissH             9466 /   96601
```

### 3.4 The spec and its configuration

The switches at the top name the amendments; `TRUE` is the hardened protocol. To run it, copy both
blocks into two files outside the repository and run `tools/tla/tlc -config SiloSplit.cfg
SiloSplit.tla`.

What the model leaves out, so that the reader knows what TLC did not check:

- Network modes, checkpoints, restores and forks. Track 4's model checks those, and none of
  this report's attacks changes their rules. A restore keeps the A2 order: fence, then proof, then
  swap.
- Message loss and repeats as faults. Track 4 checks them. Here a channel of one message drops
  what does not fit, so loss still happens.
- gvproxy. A7 and the measurement cover its lifeline. Track 4's model checks its mode.
- Two computers with different names at once. They share nothing but the engine's crash, so each
  is one instance of this model.
- What launchd does inside. The model takes three facts measured on this Mac: a loaded label
  refuses `bootstrap`, a job stays loaded after its process ends, and `bootout` returns before the
  process ends.

<details>
<summary><code>SiloSplit.tla</code>, the spec of the final run</summary>

```tla
------------------------------ MODULE SiloSplit ------------------------------
(* Counter-model of Track 4's engine-helper protocol. Steps Track 4 took as one *)
(* are split where a crash or another actor can come between them; computers   *)
(* follow each other on the same names after the engine loses its record;     *)
(* launchd is the registry of jobs, one per label, as measured on the Mac.      *)
EXTENDS Naturals, FiniteSets

CONSTANTS MaxLaunch, MaxGen, MaxInc, MaxOps, MaxFaults, Cap,
          \* TRUE is the hardened protocol; FALSE is what Track 4's model leaves open.
          FenceFirst,     \* a start given up writes the lease's fence before it reads the lock as proof
          NoDeadlineKill, \* a passed deadline ends a helper only when its VM is wanted gone
          UniqueSlot,     \* a computer's durable names are never used by another computer
          LeaseFirst,     \* the lease names a generation before launchd is asked to start it
          Launchd,        \* helpers are launchd jobs, one label per computer (else detached processes)
          EngineLock,     \* one engine at a time holds the data directory (flock)
          DropWaitsJob    \* a drop ends only once launchd holds no job of the computer

VARIABLES eUp, hung, zem, em, ed, told, seen, timer, unseen, pend, failing,
          ninc, slotOf, lease, disk, job, p, nl, lock, toH, toE, boots, faults, bad

vars == <<eUp, hung, zem, em, ed, told, seen, timer, unseen, pend, failing,
          ninc, slotOf, lease, disk, job, p, nl, lock, toH, toE, boots, faults, bad>>

Launches == 1..MaxLaunch
Incs == 1..MaxInc
Slots == 1..MaxInc
Gens == 1..MaxGen
NoSeen == [ok |-> FALSE, seq |-> 0, vm |-> "none", inc |-> 0]
NoProc == [inc |-> 0, gen |-> 0, st |-> "none", seq |-> 0, term |-> FALSE, disk |-> 0]
NoLease == [gen |-> 0, run |-> FALSE, eff |-> 0]
NoEm == [inc |-> 0, st |-> "none", bef |-> "none", seq |-> 0, ops |-> 0, opseq |-> 0,
         done |-> 0, next |-> 0, cause |-> "none"]

Fault == faults < MaxFaults
S == slotOf[em.inc]
L == lease[S]
PS(k) == slotOf[p[k].inc]
Live(k) == p[k].st \in {"run","paused","hung"}
Alive(k) == Live(k) \/ p[k].st = "wait"
Free(s) == lock[s] = 0
Ready == eUp /\ em = ed /\ em.st # "none"
\* A deadline that passes while the helper it waits for lives and is not hung is early.
Early == \E k \in Launches : p[k].inc = em.inc /\ p[k].gen = L.gen /\ p[k].st \in {"wait","run","paused"}
\* launchd holds a job of this computer whose process lives.
JobLive(s) == Launchd /\ job[s] # 0 /\ Alive(job[s])

\* A start being given up. With the fence first, the fence itself records it: a lease that names
\* the start's effect and says not to run. In Track 4's order it is a decision in memory.
Giving == IF FenceFirst THEN em.st = "starting" /\ L.eff = em.opseq /\ ~L.run ELSE failing

WantVm == IF Giving THEN "stopped"
          ELSE CASE em.st \in {"starting","running","resuming"} -> "run"
                 [] em.st \in {"pausing","paused"} -> "paused"
                 [] OTHER -> "stopped"
\* A passed deadline may end the helper only when its VM is wanted gone.
KillAllowed == ~NoDeadlineKill \/ WantVm = "stopped"

Init ==
  /\ eUp = TRUE /\ hung = FALSE
  /\ em = [inc |-> 1, st |-> "stopped", bef |-> "stopped", seq |-> 0, ops |-> 0, opseq |-> 0,
           done |-> 0, next |-> 2, cause |-> "none"]
  /\ ed = em /\ zem = NoEm /\ told = 0
  /\ seen = NoSeen /\ timer = "off" /\ unseen = FALSE /\ pend = 0 /\ failing = FALSE
  /\ ninc = 1 /\ slotOf = [i \in Incs |-> IF i = 1 THEN 1 ELSE 0]
  /\ lease = [s \in Slots |-> NoLease] /\ disk = [s \in Slots |-> IF s = 1 THEN 1 ELSE 0]
  /\ job = [s \in Slots |-> 0] /\ p = [k \in Launches |-> NoProc] /\ nl = 0
  /\ lock = [s \in Slots |-> 0] /\ toH = {} /\ toE = {}
  /\ boots = [i \in Incs |-> [g \in Gens |-> 0]]
  /\ faults = 0 /\ bad = [killServing |-> FALSE, killForeign |-> FALSE]

Volatile == <<seen, timer, unseen, pend, failing>>
Durable == <<lease, disk, job, p, nl, lock, slotOf, ninc, boots>>
ResetVolatile ==
  seen' = NoSeen /\ timer' = "off" /\ unseen' = FALSE /\ pend' = 0 /\ failing' = FALSE

--------------------------------------------------------------------------------
\* You.

Call(during) ==
  /\ Ready /\ em.ops < MaxOps /\ em.opseq = 0
  /\ em' = [em EXCEPT !.seq = @ + 1, !.ops = @ + 1, !.opseq = em.seq + 1, !.st = during,
                      !.bef = em.st]
  /\ UNCHANGED <<eUp, hung, zem, ed, told, toH, toE, faults, bad>>
  /\ UNCHANGED Volatile /\ UNCHANGED Durable

UStart  == em.st = "stopped" /\ Call("starting")
UStop   == em.st \in {"running","paused"} /\ Call("stopping")
UPause  == em.st = "running" /\ Call("pausing")
UResume == em.st = "paused" /\ Call("resuming")
UDrop   == em.st = "stopped" /\ Call("dropping")

\* A new computer, after the last one was dropped or after the engine lost its record. It takes
\* the next id of the engine's counter; its folder gets a fresh lease and a fresh disk.
USetup ==
  /\ eUp /\ em = ed /\ em.st \in {"none","removed"} /\ ninc < MaxInc /\ em.next <= MaxInc
  /\ ninc' = ninc + 1
  /\ slotOf' = [slotOf EXCEPT ![ninc + 1] = em.next]
  /\ lease' = [lease EXCEPT ![em.next] = NoLease]
  /\ disk' = [disk EXCEPT ![em.next] = @ + 1]
  /\ em' = [em EXCEPT !.inc = ninc + 1, !.st = "stopped", !.bef = "stopped", !.ops = 0,
                      !.opseq = 0, !.next = @ + 1, !.cause = "none"]
  /\ ed' = em'
  /\ UNCHANGED <<eUp, hung, zem, told, job, p, nl, lock, toH, toE, boots, faults, bad>>
  /\ ResetVolatile

--------------------------------------------------------------------------------
\* The engine's store, its instances and what it tells clients.

Flush ==
  /\ eUp /\ em # ed /\ ed' = em
  /\ UNCHANGED <<eUp, hung, zem, em, told, toH, toE, faults, bad>>
  /\ UNCHANGED Volatile /\ UNCHANGED Durable

Tell ==
  /\ eUp /\ em = ed /\ told < em.done /\ told' = em.done
  /\ UNCHANGED <<eUp, hung, zem, em, ed, toH, toE, faults, bad>>
  /\ UNCHANGED Volatile /\ UNCHANGED Durable


ECrash ==
  /\ eUp /\ Fault /\ eUp' = FALSE /\ em' = ed /\ ResetVolatile /\ faults' = faults + 1
  /\ UNCHANGED <<hung, zem, ed, told, toH, toE, bad>> /\ UNCHANGED Durable

\* A new instance takes the data directory. With the lock, only once the old one is gone.
ERestart ==
  /\ ~eUp /\ (EngineLock => ~hung)
  /\ eUp' = TRUE /\ em' = ed /\ ResetVolatile
  /\ UNCHANGED <<hung, zem, ed, told, toH, toE, faults, bad>> /\ UNCHANGED Durable

\* The engine stops answering (a stop signal, a stuck flush, the Mac's memory pressure) but its
\* process lives on with what it holds in memory.
EHang ==
  /\ eUp /\ ~hung /\ Fault
  /\ hung' = TRUE /\ zem' = em /\ eUp' = FALSE /\ em' = ed /\ faults' = faults + 1
  /\ UNCHANGED <<ed, told, toH, toE, bad>> /\ UNCHANGED Volatile /\ UNCHANGED Durable

\* The hung instance runs again. Alone, it carries on. If a second instance took the data
\* directory meanwhile (possible only without the lock), it writes its memory over the record.
EWake ==
  /\ hung /\ hung' = FALSE
  /\ IF eUp
     THEN /\ ed' = zem /\ UNCHANGED <<eUp, em>>
     ELSE /\ eUp' = TRUE /\ em' = zem /\ UNCHANGED ed
  /\ zem' = NoEm
  /\ UNCHANGED <<told, toH, toE, faults, bad>> /\ UNCHANGED Volatile /\ UNCHANGED Durable

\* The engine loses its record: its saved state is gone, so it starts a new history, or it is
\* put back from an older backup. It knows no computer; its id counter starts again unless the
\* ids are never reused (UniqueSlot: random ids, or a scan of the computers' folders and of
\* launchd's jobs before any id is handed out).
ELoseState ==
  /\ eUp /\ Fault /\ em.st # "none"
  /\ em' = [NoEm EXCEPT !.next = IF UniqueSlot THEN ninc + 1 ELSE 1]
  /\ ed' = em' /\ told' = 0 /\ ResetVolatile /\ faults' = faults + 1
  /\ UNCHANGED <<eUp, hung, zem, toH, toE, bad>> /\ UNCHANGED Durable

--------------------------------------------------------------------------------
\* The driver, in the engine's process.

Cmd == [s |-> S, g |-> L.gen, seq |-> em.seq, vm |-> WantVm]
Told(c) == seen.ok /\ seen.seq = c.seq /\ seen.vm = c.vm
Fresh == seen.ok /\ seen.seq >= em.opseq

\* Nothing is sent, so no deadline runs, while the engine's own launch is not complete.
ESend ==
  /\ Ready /\ pend = 0 /\ L.gen > 0 /\ (L.run \/ (Giving /\ ~Free(S)))
  /\ Cmd \notin toH /\ Cardinality(toH) < Cap /\ timer # "fired"
  /\ ~Told(Cmd) \/ timer = "due"
  /\ toH' = toH \cup {Cmd} /\ timer' = "armed"
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, seen, unseen, pend, failing, toE, faults, bad>>
  /\ UNCHANGED Durable

Heartbeat ==
  /\ Ready /\ L.run /\ Told(Cmd) /\ timer = "off" /\ timer' = "due"
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, seen, unseen, pend, failing, toH, toE, faults, bad>>
  /\ UNCHANGED Durable

\* The answer did not come in time. When the helper is in fact serving (the Mac was loaded,
\* or had just woken), the deadline was early: that is counted as a fault.
TimerFires ==
  /\ eUp /\ timer = "armed" /\ timer' = "fired"
  /\ IF Early THEN Fault /\ faults' = faults + 1 ELSE faults' = faults
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, seen, unseen, pend, failing, toH, toE, bad>>
  /\ UNCHANGED Durable

ERecv(m) ==
  /\ eUp /\ m \in toE /\ toE' = toE \ {m}
  /\ IF em.inc > 0 /\ em.st # "none" /\ m.s = S /\ m.g = L.gen /\ (~seen.ok \/ m.seq >= seen.seq)
     THEN /\ seen' = [ok |-> TRUE, seq |-> m.seq, vm |-> m.vm, inc |-> m.inc]
          /\ timer' = "off" /\ unseen' = FALSE
     ELSE UNCHANGED <<seen, timer, unseen>>
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, pend, failing, toH, faults, bad>>
  /\ UNCHANGED Durable

NewProc(g) == [inc |-> em.inc, gen |-> g, st |-> "wait", seq |-> 0, term |-> FALSE, disk |-> 0]

\* launchd is asked to start a helper of generation g. One label per computer: launchd refuses
\* while a job of that label is loaded (measured: `Bootstrap failed: 5`).
Bootstrap(g) ==
  IF (Launchd => job[S] = 0) /\ nl < MaxLaunch
  THEN /\ p' = [p EXCEPT ![nl + 1] = NewProc(g)] /\ nl' = nl + 1
       /\ job' = IF Launchd THEN [job EXCEPT ![S] = nl + 1] ELSE job
  ELSE UNCHANGED <<p, nl, job>>

WriteLease(g) == lease' = [lease EXCEPT ![S] = [gen |-> g, run |-> TRUE, eff |-> em.opseq]]

CanLaunch ==
  /\ Ready /\ em.st = "starting" /\ L.eff # em.opseq /\ pend = 0 /\ ~Giving
  /\ Free(S) /\ (Launchd => job[S] = 0) /\ L.gen < MaxGen /\ nl < MaxLaunch

\* A launch is two steps a crash can split: the lease file and launchd's job.
ELaunchA ==
  /\ CanLaunch /\ pend' = L.gen + 1 /\ seen' = NoSeen /\ timer' = "off"
  /\ IF LeaseFirst THEN WriteLease(L.gen + 1) /\ UNCHANGED <<p, nl, job>>
                   ELSE Bootstrap(L.gen + 1) /\ UNCHANGED lease
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, unseen, failing, ninc, slotOf, disk, lock, toH,
                 toE, boots, faults, bad>>

ELaunchB ==
  /\ Ready /\ pend # 0 /\ em.st = "starting" /\ pend' = 0
  /\ IF LeaseFirst THEN Bootstrap(pend) /\ UNCHANGED lease
                   ELSE WriteLease(pend) /\ UNCHANGED <<p, nl, job>>
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, seen, timer, unseen, failing, ninc, slotOf, disk,
                 lock, toH, toE, boots, faults, bad>>

\* The engine boots out a job whose process is gone (a loaded label stays loaded until then).
EUnload ==
  /\ Ready /\ job[S] # 0 /\ p[job[S]].st = "dead"
  /\ job' = [job EXCEPT ![S] = 0]
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, toH, toE, faults, bad, lease, disk, p, nl, lock,
                 slotOf, ninc, boots>> /\ UNCHANGED Volatile

EStartDone ==
  /\ Ready /\ em.st = "starting" /\ ~Giving /\ pend = 0 /\ L.eff = em.opseq /\ L.run
  /\ Fresh /\ seen.vm = "run"
  /\ em' = [em EXCEPT !.st = "running", !.opseq = 0, !.done = @ + 1]
  /\ UNCHANGED <<eUp, hung, zem, ed, told, toH, toE, faults, bad>>
  /\ UNCHANGED Volatile /\ UNCHANGED Durable

\* The start cannot go on: its helper never answered, launchd refused it, or no generation is left.
StartStuck ==
  \/ L.eff = em.opseq /\ (timer = "fired" \/ (Free(S) /\ ~JobLive(S) /\ Launchd))
  \/ L.eff # em.opseq /\ (L.gen = MaxGen \/ nl = MaxLaunch \/ ~Free(S) \/ JobLive(S))

\* Giving up a start is two steps. Track 4's order reads the lock as proof, then writes the
\* fence. The hardened order writes the fence, then reads the lock.
EStartGiveUp ==
  /\ Ready /\ em.st = "starting" /\ ~Giving /\ pend = 0 /\ StartStuck
  /\ IF FenceFirst
     THEN /\ lease' = [lease EXCEPT ![S].run = FALSE, ![S].eff = em.opseq]
          /\ UNCHANGED failing
     ELSE /\ Free(S) /\ failing' = TRUE /\ UNCHANGED lease
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, seen, timer, unseen, pend, disk, job, p, nl, lock,
                 slotOf, ninc, boots, toH, toE, faults, bad>>

EStartFailed ==
  /\ Ready /\ em.st = "starting" /\ Giving
  /\ IF FenceFirst
     THEN Free(S) /\ ~JobLive(S) /\ UNCHANGED lease
     ELSE lease' = [lease EXCEPT ![S].run = FALSE]
  /\ failing' = FALSE
  /\ em' = [em EXCEPT !.st = "stopped", !.opseq = 0, !.done = @ + 1]
  /\ UNCHANGED <<eUp, hung, zem, ed, told, seen, timer, unseen, pend, disk, job, p, nl, lock,
                 slotOf, ninc, boots, toH, toE, faults, bad>>

\* launchd's bootout of the computer's label: SIGTERM at once, the process ends later
\* (measured: `bootout` returns in 0 s while the process lives until it exits or ExitTimeOut).
\* Without launchd, the engine signals the process it remembers.
Term(k) ==
  /\ p' = [p EXCEPT ![k].term = TRUE]
  /\ bad' = [bad EXCEPT !.killServing = @ \/ (p[k].st \in {"run","paused"} /\ p[k].inc = em.inc
                                             /\ em.st \in {"running","paused","pausing","resuming"}),
                        !.killForeign = @ \/ (p[k].inc # em.inc)]

\* In a start, a passed deadline first gives the start up (EStartGiveUp); Track 4 ends the helper.
EDeadline ==
  /\ Ready /\ timer = "fired" /\ L.gen > 0 /\ timer' = "off"
  /\ ~(em.st = "starting" /\ ~Giving /\ FenceFirst)
  /\ IF KillAllowed
     THEN /\ IF Launchd
             THEN IF job[S] # 0 /\ Alive(job[S]) THEN Term(job[S]) ELSE UNCHANGED <<p, bad>>
             ELSE IF \E k \in Launches : p[k].inc = em.inc /\ p[k].gen = L.gen /\ Alive(k)
                  THEN \E k \in Launches : p[k].inc = em.inc /\ p[k].gen = L.gen /\ Alive(k) /\ Term(k)
                  ELSE UNCHANGED <<p, bad>>
          /\ UNCHANGED <<em, unseen>>
     ELSE \* not observed, never stopped: the operation fails, the helper is left alone
          /\ unseen' = TRUE
          /\ em' = IF em.st \in {"pausing","resuming"}
                   THEN [em EXCEPT !.st = em.bef, !.opseq = 0, !.done = @ + 1] ELSE em
          /\ UNCHANGED <<p, bad>>
  /\ UNCHANGED <<eUp, hung, zem, ed, told, seen, pend, failing, lease, disk, job, nl, lock,
                 slotOf, ninc, boots, toH, toE, faults>>

EStopDone ==
  /\ Ready /\ em.st = "stopping" /\ (~L.run \/ Free(S)) /\ ~JobLive(S)
  /\ lease' = [lease EXCEPT ![S].run = FALSE]
  /\ em' = [em EXCEPT !.st = "stopped", !.opseq = 0, !.done = @ + 1, !.cause = "asked"]
  /\ UNCHANGED <<eUp, hung, zem, ed, told, toH, toE, faults, bad, disk, job, p, nl, lock,
                 slotOf, ninc, boots>> /\ UNCHANGED Volatile

EPauseDone ==
  /\ Ready /\ em.st = "pausing" /\ L.run /\ Fresh /\ seen.vm = "paused"
  /\ em' = [em EXCEPT !.st = "paused", !.opseq = 0, !.done = @ + 1]
  /\ UNCHANGED <<eUp, hung, zem, ed, told, toH, toE, faults, bad>>
  /\ UNCHANGED Volatile /\ UNCHANGED Durable

EResumeDone ==
  /\ Ready /\ em.st = "resuming" /\ L.run /\ Fresh /\ seen.vm = "run"
  /\ em' = [em EXCEPT !.st = "running", !.opseq = 0, !.done = @ + 1]
  /\ UNCHANGED <<eUp, hung, zem, ed, told, toH, toE, faults, bad>>
  /\ UNCHANGED Volatile /\ UNCHANGED Durable

EControlFail ==
  /\ Ready /\ em.st \in {"pausing","resuming"} /\ (~L.run \/ Free(S))
  /\ em' = [em EXCEPT !.st = em.bef, !.opseq = 0, !.done = @ + 1]
  /\ UNCHANGED <<eUp, hung, zem, ed, told, toH, toE, faults, bad>>
  /\ UNCHANGED Volatile /\ UNCHANGED Durable

\* The computer stopped by itself: its lock is free, or the lease already says not to run (a
\* crash came between the fence and the flush of "stopped").
EGone ==
  /\ Ready /\ em.st \in {"running","paused"} /\ em.opseq = 0 /\ (~L.run \/ Free(S))
  /\ lease' = [lease EXCEPT ![S].run = FALSE]
  /\ em' = [em EXCEPT !.st = "stopped", !.cause = "self"]
  /\ unseen' = FALSE
  /\ UNCHANGED <<eUp, hung, zem, ed, told, seen, timer, pend, failing, toH, toE, faults, bad,
                 disk, job, p, nl, lock, slotOf, ninc, boots>>

EDropDone ==
  /\ Ready /\ em.st = "dropping" /\ Free(S)
  /\ DropWaitsJob => ~JobLive(S) /\ (Launchd => job[S] = 0)
  /\ lease' = [lease EXCEPT ![S].run = FALSE]
  /\ em' = [em EXCEPT !.st = "removed", !.opseq = 0, !.done = @ + 1]
  /\ UNCHANGED <<eUp, hung, zem, ed, told, toH, toE, faults, bad, disk, job, p, nl, lock,
                 slotOf, ninc, boots>> /\ UNCHANGED Volatile

--------------------------------------------------------------------------------
\* Helpers: processes started by launchd, each with the computer and generation it was
\* started for. They find their computer's files by its id.

Release(k) == lock' = IF lock[PS(k)] = k THEN [lock EXCEPT ![PS(k)] = 0] ELSE lock

\* Takes the lock, then reads the lease: it boots only if the lease names its generation.
HStart(k) ==
  /\ p[k].st = "wait" /\ Free(PS(k))
  /\ IF lease[PS(k)].gen = p[k].gen /\ lease[PS(k)].run
     THEN /\ p' = [p EXCEPT ![k].st = "run", ![k].disk = disk[PS(k)]]
          /\ lock' = [lock EXCEPT ![PS(k)] = k]
          /\ boots' = [boots EXCEPT ![p[k].inc][p[k].gen] = @ + 1]
     ELSE /\ p' = [p EXCEPT ![k].st = "dead"] /\ UNCHANGED <<lock, boots>>
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, toH, toE, faults, bad, lease, disk, job, nl,
                 slotOf, ninc>> /\ UNCHANGED Volatile

HGiveUp(k) ==
  /\ p[k].st = "wait" /\ (lease[PS(k)].gen # p[k].gen \/ ~lease[PS(k)].run)
  /\ p' = [p EXCEPT ![k].st = "dead"]
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, toH, toE, faults, bad, lease, disk, job, nl, lock,
                 slotOf, ninc, boots>> /\ UNCHANGED Volatile

Put(ch, m) == IF Cardinality(ch) < Cap THEN ch \cup {m} ELSE ch

\* The helper answers on its computer's socket, to the generation it holds.
HRecv(k, m) ==
  /\ p[k].st \in {"run","paused"} /\ m \in toH /\ m.s = PS(k) /\ m.g = p[k].gen
  /\ toH' = toH \ {m}
  /\ IF m.seq < p[k].seq
     THEN /\ toE' = Put(toE, [s |-> m.s, g |-> m.g, seq |-> p[k].seq, vm |-> p[k].st, inc |-> p[k].inc])
          /\ UNCHANGED <<p, lock>>
     ELSE IF m.vm = "stopped"
     THEN /\ p' = [p EXCEPT ![k].st = "dead"] /\ Release(k) /\ UNCHANGED toE
     ELSE /\ p' = [p EXCEPT ![k].st = m.vm, ![k].seq = m.seq]
          /\ toE' = Put(toE, [s |-> m.s, g |-> m.g, seq |-> m.seq, vm |-> m.vm, inc |-> p[k].inc])
          /\ UNCHANGED lock
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, faults, bad, lease, disk, job, nl, slotOf, ninc,
                 boots>> /\ UNCHANGED Volatile

\* A command for a generation no helper serves: the connection fails.
HMiss(m) ==
  /\ m \in toH /\ ~\E k \in Launches : p[k].st \in {"run","paused"} /\ PS(k) = m.s /\ p[k].gen = m.g
  /\ toH' = toH \ {m}
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, toE, faults, bad>>
  /\ UNCHANGED Volatile /\ UNCHANGED Durable

\* A signalled helper ends; launchd then unloads its job.
HTermExit(k) ==
  /\ p[k].term /\ Alive(k)
  /\ p' = [p EXCEPT ![k].st = "dead"] /\ Release(k)
  /\ job' = IF Launchd /\ job[PS(k)] = k THEN [job EXCEPT ![PS(k)] = 0] ELSE job
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, toH, toE, faults, bad, lease, disk, nl, slotOf,
                 ninc, boots>> /\ UNCHANGED Volatile

\* The guest reboots or powers off (`sudo reboot`): libkrun ends the helper. Its job stays loaded.
GuestExit(k) ==
  /\ Fault /\ p[k].st = "run"
  /\ p' = [p EXCEPT ![k].st = "dead"] /\ Release(k) /\ faults' = faults + 1
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, toH, toE, bad, lease, disk, job, nl, slotOf, ninc,
                 boots>> /\ UNCHANGED Volatile

HHang(k) ==
  /\ Fault /\ p[k].st \in {"run","paused"}
  /\ p' = [p EXCEPT ![k].st = "hung"] /\ faults' = faults + 1
  /\ UNCHANGED <<eUp, hung, zem, em, ed, told, toH, toE, bad, lease, disk, job, nl, lock, slotOf,
                 ninc, boots>> /\ UNCHANGED Volatile

--------------------------------------------------------------------------------

Agree ==
  /\ eUp /\ em = ed /\ ~hung /\ em.opseq = 0 /\ pend = 0
  /\ CASE em.st \in {"running","paused"} ->
            /\ L.run
            /\ \E k \in Launches :
                 /\ p[k].inc = em.inc /\ p[k].gen = L.gen
                 /\ \/ p[k].st = (IF em.st = "running" THEN "run" ELSE "paused") /\ ~unseen
                    \/ p[k].st = "hung" /\ unseen
       [] em.st \in {"stopped","removed"} ->
            /\ \A k \in Launches : p[k].inc = em.inc => ~Alive(k)
            /\ Launchd => job[S] = 0
       [] em.st = "none" -> TRUE
       [] OTHER -> FALSE

Rest == Agree /\ (em.ops = MaxOps \/ em.st \in {"removed","none"})
        /\ toH = {} /\ toE = {} /\ UNCHANGED vars

DeliverE == \E m \in toE : ERecv(m)
DeliverH(k) == \E m \in toH : HRecv(k, m)
MissH == \E m \in toH : HMiss(m)

Protocol ==
  \/ Flush \/ Tell \/ ERestart \/ EWake \/ ESend \/ Heartbeat \/ TimerFires \/ DeliverE
  \/ ELaunchA \/ ELaunchB \/ EUnload \/ EStartDone \/ EStartGiveUp \/ EStartFailed
  \/ EDeadline \/ EStopDone \/ EPauseDone \/ EResumeDone \/ EControlFail \/ EGone \/ EDropDone
  \/ \E k \in Launches : HStart(k) \/ HGiveUp(k) \/ DeliverH(k) \/ HTermExit(k)
  \/ MissH

User == UStart \/ UStop \/ UPause \/ UResume \/ UDrop \/ USetup

Faults == ECrash \/ EHang \/ ELoseState \/ \E k \in Launches : GuestExit(k) \/ HHang(k)

Next == Protocol \/ User \/ Faults \/ Rest

Fairness ==
  /\ WF_vars(Flush) /\ WF_vars(ERestart) /\ WF_vars(EWake) /\ WF_vars(ESend)
  /\ WF_vars(Heartbeat) /\ WF_vars(TimerFires) /\ WF_vars(DeliverE)
  /\ WF_vars(ELaunchA) /\ WF_vars(ELaunchB) /\ WF_vars(EUnload) /\ WF_vars(EStartDone)
  /\ WF_vars(EStartGiveUp) /\ WF_vars(EStartFailed) /\ WF_vars(EDeadline) /\ WF_vars(EStopDone)
  /\ WF_vars(EPauseDone) /\ WF_vars(EResumeDone) /\ WF_vars(EControlFail) /\ WF_vars(EGone)
  /\ WF_vars(EDropDone) /\ WF_vars(MissH)
  /\ \A k \in Launches : WF_vars(HStart(k)) /\ WF_vars(HGiveUp(k)) /\ WF_vars(DeliverH(k))
                         /\ WF_vars(HTermExit(k))

Spec == Init /\ [][Next]_vars /\ Fairness

--------------------------------------------------------------------------------
\* Safety.

TypeOK ==
  /\ eUp \in BOOLEAN /\ hung \in BOOLEAN /\ timer \in {"off","due","armed","fired"}
  /\ em.inc \in 0..MaxInc /\ nl \in 0..MaxLaunch /\ faults \in 0..MaxFaults
  /\ \A s \in Slots : lock[s] \in 0..MaxLaunch /\ job[s] \in 0..MaxLaunch
  /\ \A k \in Launches : p[k].st \in {"none","wait","run","paused","hung","dead"}
  /\ Cardinality(toH) <= Cap /\ Cardinality(toE) <= Cap

\* One helper at most runs a computer's disk.
OneLive == \A k1, k2 \in Launches : Live(k1) /\ Live(k2) /\ PS(k1) = PS(k2) => k1 = k2
\* A helper that runs is the generation its computer's lease names.
LeaseNamesLive == \A k \in Launches : Live(k) => lease[PS(k)].gen = p[k].gen
\* The engine never records a computer stopped or removed while a helper of it runs.
RecordedStoppedIsDead ==
  (ed.inc > 0 /\ ed.st \in {"stopped","removed"} /\ ed.opseq = 0) =>
    \A k \in Launches : p[k].inc = ed.inc => ~Live(k)
\* A dropped computer leaves no process and no launchd job.
DropLeavesNothing ==
  (ed.inc > 0 /\ ed.st = "removed") =>
    /\ \A k \in Launches : p[k].inc = ed.inc => ~Alive(k)
    /\ Launchd => job[slotOf[ed.inc]] = 0
\* No helper runs a disk that was replaced under it.
DiskCurrent == \A k \in Launches : Live(k) => p[k].disk = disk[PS(k)]
\* The engine never takes the status of another computer's helper for its own.
NoForeignSeen == seen.ok => seen.inc = em.inc
\* A generation boots once: a second boot under the same generation is a reboot nobody sees.
BootOnce == \A i \in Incs : \A g \in Gens : boots[i][g] <= 1
\* Nothing a client was told is lost.
ToldKept == told <= ed.done
\* The engine never ends a serving helper whose VM it wants, nor another computer's helper.
NeverBad == ~bad.killServing /\ ~bad.killForeign

\* Liveness.
Converges == <>[]Agree
EveryOpEnds == (em.opseq # 0) ~> (em.opseq = 0)
\* With no fault at all, a start that still has a launch left ends with the computer running.
StartRunsIfNoFault ==
  [](faults = 0) => ((em.st = "starting" /\ nl < MaxLaunch) ~> (em.st = "running"))
=============================================================================
```

</details>

<details>
<summary><code>SiloSplit.cfg</code>, its configuration</summary>

```
SPECIFICATION Spec
CONSTANTS
  MaxLaunch = 3
  MaxGen = 2
  MaxInc = 2
  MaxOps = 3
  MaxFaults = 1
  Cap = 1
  FenceFirst = TRUE
  NoDeadlineKill = TRUE
  UniqueSlot = TRUE
  LeaseFirst = TRUE
  Launchd = TRUE
  EngineLock = TRUE
  DropWaitsJob = TRUE
INVARIANTS
  TypeOK
  OneLive
  LeaseNamesLive
  RecordedStoppedIsDead
  DropLeavesNothing
  DiskCurrent
  NoForeignSeen
  BootOnce
  ToldKept
  NeverBad
PROPERTIES
  Converges
  EveryOpEnds
  StartRunsIfNoFault
```

</details>

The wider run used the same file with `MaxFaults = 2` and without the `PROPERTIES` block. Each
rule-off run set one switch to `FALSE` and dropped the `PROPERTIES` block.

## 4. What the engine needs, file by file

Track 4's table maps its TLA+ rules to Zig checks. Read against `engine/src/` as it is today,
these rows need changing or adding:

| Where | Today | What the amendments need |
|---|---|---|
| `core/input.zig:66-70` | Two observations: `link_requested`, `port_finished`. Neither is about a computer | `computer_stopped` with the computer and the generation it is about. A late one, for a generation the core no longer holds, changes nothing. Also `foreign_helper`, for a helper the engine has no row for (A3) |
| `protocol/api.zig:402-415`, `ComputerRow` | One `state`, nothing observed | The core needs the generation of the computer's helper, so it can tell a stale observation apart. It also needs whether the computer is observed: A1's "not observed" is something the app must show (`app-shows-only-real-states`). `engine-reconciles` (answered) already asks that each row keep what was asked and what was last observed |
| `core/moves.zig` | One table, from `Control` (start, stop, pause, resume, drop) and state to the next state | Track 4 puts "a computer that stopped by itself" into this table. It does not fit: a `Control` is a call a client makes (`input.zig` `Call`), and a computer does not call. It needs a second table of its own, from an observation and a state to the next state, with a `switch` over every `ComputerState` and no `else` (`engine-states-and-failures`). In it, `running` and `paused` go to `stopped`; any state with an operation under way stays, since that operation's driver result ends it |
| `core/moves.zig` `end()` | A failed pause or resume sends the computer back to where it was | That stays. Under A1, a pause that timed out may still land later. The helper then reports `paused` while the core holds `running`, and the driver sends "run" again. That needs the observed state above, not a new cell |
| `drivers/driver.zig` header, `Driver.issue` | Effects are issued again after a restart; "a driver treats an effect it has seen before as the same request" | The helper driver recognises a start it already made by the effect id in the lease. Effect ids restart with each history too (`state.zig` `Counters`). A3 keeps a new computer from reading an old computer's lease; without it, an old lease's effect id could match a new start's, and the driver would take the new start for one it already made |
| `drivers/driver.zig:70-72`, `Sink` | An observation that finds no room is refused, and its driver decides whether to ask again | A refused `computer_stopped` must not be lost, or the app shows a stopped computer as running for ever. The helper driver reports it again until the core's state agrees, from the lock and launchd, not from an event it saw once |
| `drivers/driver.zig`, `attach_fn` | Hands the driver the engine's sink | The helper driver's attach lists launchd's Silo jobs and the computers' folders before the first effect, and reports any without a row (A3) |
| `io/sys.zig`, the `Sys` interface | Files, clocks, `flock`, randomness; no way to start or end a process | `launchd`: bootstrap, bootout and print, so that `sim/loop_sim.zig` can stop the machine between a lease flush and a bootstrap, and between a fence and its proof (A2, A6). Its simulated version keeps the three measured facts of section 3.4 |
| `core/invariants.zig` `checkState` | Classes every field | The new fields (generation, observed state) are classed. A computer that is `running` or `paused` has a generation |
| `sim/world.zig`, `sim/actions.zig` | Already has `rebuild`: the engine's files are lost and a new history begins | Track 4's world of helpers must keep its helpers running across `rebuild`. That is how C3 shows up in Zig. The world also needs a deadline that passes while the helper serves, as an action (C1) |
| `sim/laws.zig` | Track 4 proposes `a_passed_deadline_ends_the_helper` | That law would make C1 the rule. In its place: `a_passed_deadline_ends_only_an_unwanted_helper`. Also `a_start_with_no_fault_runs` (C4), and `only_the_leased_helper_runs` stated on the record ("stopped" never with a helper alive), since under A2 the lease may say "do not run" while the engine waits for proof |

## 5. Plan challenges

Only what Track 4's section 5 does not already raise.

- **Track 4's rule that a passed deadline ends the helper (its B2) contradicts
  `engine-takes-back-helpers`.** That decision is answered, not taken, so it is not in force. But
  its answer, "A helper the engine cannot reach counts as not observed, never as stopped", is right
  on the case of C1: a Mac short of memory answers late once, and you lose a running computer. I
  would build A1 in its place: kill only when the virtual machine is wanted gone.
- **`how-effects-work` says "Ids are never reused", and the code reuses them across histories.**
  `State.init` restarts every counter, and the record already keeps histories apart for that
  reason. Everything named after an id outside the engine's own history folder then collides after
  a new history or an older backup put back (C3). I would write in the notes of
  `how-effects-work`: "Ids are never reused within a history. A name outside the engine (a file, a
  socket, a launchd job) uses an id that no history repeats." The first build's `formats.md`
  layout (`computers/c<id>/`, `helper.c<id>`) would follow from it.
- **`computer-stops-by-itself` (answered) starts a computer again when it stops by itself.** The
  engine then makes a start nobody called. Two things follow. That start must be refused once any
  call has moved the computer since the stop, or a drop you made meanwhile races it. And the stop
  must really be the guest's: with Track 4's deadline rule, the engine's own kill (C1) would be
  reported to you as a computer that stopped by itself. With A1, every such stop is the guest's or
  the helper's.
- **Track 4's liveness numbers do not show that a computer starts.** Its final run's `Converges`
  and `EveryOpEnds` pass for a protocol that fails every start (C4). Any feature whose liveness is
  "every operation ends" needs a second property: with no fault, the operation succeeds. I would
  add that to `guides/engineering.md`'s "What the trial must pass", next to "at least one temporal
  liveness property".

## 6. What was verified and what was not

**Run on polarzero's Mac, 1 December 2026** (M4 Max, 16 cores, 64 GB, macOS 26.5; TLC 2.19 from
`tla2tools.jar` 1.7.4 on OpenJDK 25.0.3):

- Track 4's spec and configuration, extracted from its report at `b4f0e3b4d`, reproduced with
  Track 4's own numbers.
- Track 4's spec with three properties added and no action changed: C1, C4, C5.
- The second model's final run, its wider safety run, each rule switched off, the planted fault,
  and the two launchd variants.
- launchd on this Mac, with a throwaway user agent (`dev.wave2h.probe`, running `/bin/sleep`),
  booted out afterwards:
  - a second `launchctl bootstrap` of a loaded label failed with `Bootstrap failed: 5`, both while
    its process ran and after it had ended;
  - `launchctl bootout` returned 0 in under a second while the process ignored `SIGTERM`;
    `launchctl print` still found the job right after; a few seconds later the process and the job
    were gone, as launchd's `ExitTimeOut` (set to 4 s) implies;
  - after the job's main process was killed with `SIGKILL`, launchd killed the child in its
    process group (`AbandonProcessGroup` at its default);
  - after a process ended, the job stayed loaded (`state = not running`, `runs = 1`).
- The model files lived in `/tmp/silo-tla-wave2h/` and were deleted after the runs. No `.tla` or
  `.cfg` file was committed.

**Read, not run:** `engine/src/core/` (`moves.zig`, `state.zig`, `input.zig`, `effects.zig`,
`ids.zig`, the clock in `core.zig`), `engine/src/drivers/driver.zig`, `engine/src/loop/`
(`datadir.zig`, `store.zig`, `runtime.zig`, `recording.zig`), the clock and lock of
`engine/src/io/sys.zig`, the headers of `engine/sim/`, the first build's specs, and the plan entries
cited.

**Not done:**

- No helper, gvproxy or virtual machine ran. launchd was measured with `/bin/sleep`, not with a
  helper that holds a hypervisor.
- A process that never ends after `SIGKILL` (stuck in the kernel) was not modelled. The engine
  would then wait for its lock for ever, and should say what it waits for.
- Whether a restored or rebuilt engine happens in practice, and how often, was not measured. C3
  needs the engine's saved state gone or put back while helpers run.
- The bounds are small: two computers on one set of names, two generations, three launches, three
  calls each, one fault (two for safety). A bug that needs more is outside what TLC searched.
- Sleep and wake were read in the code, not run: no Mac was put to sleep with a computer running.
