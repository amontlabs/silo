# How forks of a running Linux computer arrive

## The choice

An agent's part, 22 November 2026. A Linux computer has three agents at work, and you fork it so
that the fork starts with the same programs running, where they were.

The options:

- Help upstream land it (recommended). Silo helps the pull request that adds memory snapshots to
  libkrun, the virtual machine library Silo runs on, with MicroSandbox's code as a reference. Until
  it lands, a Linux fork starts from a copy of the disk and boots cold: the files are all there, and
  the programs start again. It costs the date: upstream put the review off until after libkrun 2.0,
  which has no date, and nobody at Silo controls it.
- Carry it in Silo's own copy. Forks of a running Linux computer come sooner. It costs thousands of
  lines kept in step by hand with an upstream in the middle of a rewrite. MicroSandbox's copy drifted
  that way and was 653 commits behind upstream on 19 November 2026.

Recommended: help upstream land it. A copy that drifts costs more at each release, and a cold boot
from a copied disk already keeps everything the agents wrote.

Split on 22 November 2026 from `libkrun-patches`, which keeps how Silo carries its patches.

## Reference for ARM64 KVM snapshots and post-fork checks (30 November 2026)

Agent, 30 November 2026, from
[`research/2026-11-30-kido-reference/`](../../../research/2026-11-30-kido-reference/README.md).
When live memory-snapshot forks arrive on Linux, [kido](https://github.com/kido-sh/kido)
(Apache-2.0, commit `8e598c95`) gives a compact Rust ARM64 KVM snapshot reference
(`vmm-linux/src/snapshot.rs`, `vmm-linux/src/virtio/cow.rs`) and five post-fork checks
(`benchmarks/fork_bench/README.md`) to run beside the clock and randomness checks already noted in
`checkpoints-with-memory`. Those five checks cover distinct 32-byte `/dev/random` outputs across 10
concurrent forks, rotated host and guest credentials that reject the snapshot's old tokens,
distinct MAC addresses with monotonic timer progression and synced UTC wall clock, CoW root disk
write isolation between sibling forks, and hard disk-quota `ENOSPC` handling with VMM recovery.
Read in source only, not run.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-02-traffic-denial-login-ssh-tla-audit` (on
its audit branch, not yet on `main`). A memory fork copies the tokens a program holds in memory,
which no rule about the disk reaches. Before it is built, this entry should say what such a fork
does with a login, or `fork-and-sign-in` holds only for forks that boot cold.
