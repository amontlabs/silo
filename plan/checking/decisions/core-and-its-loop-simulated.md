# How the core is checked

## The choice

An agent's part, 25 November 2026, from #352 (files 01 and 03). `core-simulator` was taken by agents, so this
replacement is the agents' to take with a judge (`owners-part-on-engine`), and polarzero confirms it
or not.

The case: the engine crashes between writing a checkpoint's record and telling the core it is done.
The core touches nothing, so the earlier answer's simulator never sees that crash: it happens in the
loop that feeds the core. And a liveness property, such as "what is wanted and what is seen agree
within N steps", cannot hold after every step while faults keep coming.

The options:

- Simulate the core and its loop, and check liveness once faults stop (recommended). It costs the
  loop's reach to the disk, the clock and the drivers going through interfaces given at start.
- The core alone, every property after every step, as the earlier answer says.

Recommended: the core and its loop. `liveness-has-a-number` already requires each liveness property
to have its number, and this is where that number is checked.

## Recorder storage scope and judge check (29 November 2026)

An agent's part, 29 November 2026.

A second agent, as `judge`, reviewed this entry under `owners-part-on-engine` and agreed it qualifies for `--by agents` and belongs in `mvp` right after `engine-program-and-clients`: `core-simulator` was agent-taken, this entry sets no word, principle or property and changes nothing user-visible, and a check can show it holds (planted faults in the loop and recorder must be caught, and the source check refuses direct OS calls in `src/loop/` and `src/recorder/`).

The judge noted that "the loop that feeds it" left ambiguous whether the recorder's storage sits inside the simulated disk and clock interface, even though recovery, flush, torn-rotation and deleted-scope bugs happened across both `loop/` and `recorder/`. The answer includes the recorder's storage so that the whole persistence and recovery boundary is simulated deterministically from the start of MVP.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-sys-simsys-driver-wave4-audit` (on its
audit branch, not yet on `main`). The simulated machine stops at the process. Four bugs of that
audit sit at the edge it does not model: the descriptors a process starts with, a second process, a
signal, the kind of file at a path. One made the engine refuse its own data after one failed write,
and no simulator could show it, because the simulated system hands out descriptors from 3. Proposed,
added: a check that runs the built `silo-engine` as a process under hostile launches, with standard
descriptors closed, a second engine with the lock file removed, a FIFO in place of each file, and
SIGTERM at each step of start.
