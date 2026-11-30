# Can you pause every running computer at once

## The choice

An agent's part, 22 November 2026. At 23:00 you see agents in main and two forks pushing to the
wrong branch, and you want everything frozen now. An hour earlier a precaution had paused a third
fork because a classifier said "not safe".

The options:

- Pause all, and resume only what it paused (recommended). One click freezes main and the two forks.
  One click later brings back those three, and the third fork stays paused until you look at why. It
  costs a second step for each computer paused for another reason.
- Pause all, resume all. One click brings back every computer. It costs the precaution's pause: the
  third fork resumes without anyone looking at what the classifier saw.

Recommended: resume only what it paused. Pausing everything is for an emergency, and undoing it
should not undo anything else.

## Clock drift after resume on libkrun (30 November 2026)

An agent's part, 30 November 2026, from
[`research/2026-11-30-libkrun-mac-benchmark/`](../../../research/2026-11-30-libkrun-mac-benchmark/README.md).
On resume, `libkrun` advances the virtual timer offset by the paused duration so the guest never
sees the pause, leaving its wall clock behind by the time spent paused (4 s late after a 4 s
pause). A closed computer has no NTP, so resuming a Linux computer should explicitly sync the
guest's wall clock to the host. Also note `krun_vmm_handle_pause` only queues the pause unless
patched with synchronous `pause_wait()` (`2026-11-30-apfs-checkpoints-durability/patches/0004`).
