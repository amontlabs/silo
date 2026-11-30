# How speed is measured

## Sources

- [sled performance guide](https://sled.rs/perf.html): measuring distributions, worst cases.

## From Guillotine

Agent, 22 November 2026. Lessons from Guillotine and guillotine-mini (evmts) that apply to this
entry, for
whoever builds it.

- **A speed claim names its measurement.** Every speed figure comes with its workload, machine and
  sample. Profile and record a baseline before optimizing, and benchmark the production settings,
  worst cases included. `how-speed-is-measured` asks for distributions over interleaved runs, and
  `publishing-measurements` for a date and a machine. This adds a baseline before optimizing, and
  benchmarks on the production settings, worst cases included. Guillotine claims "zero branch
  misprediction" with no counter behind it.
  ([source](https://github.com/evmts/guillotine/blob/dbdf61bd7902c726cdfb4cf80d60ed0e02da5663/docs/performance/README.md?plain=1#L9))

## From Uphill

Agent, 30 November 2026. Lessons from Uphill (wevm/uphill) that apply to this entry, for whoever
builds it.

- **Alternate revision pairs and gate verdicts on pair agreement.** Check out the base revision in a
  temporary Git worktree and run base and head back to back in alternating order (A–B, B–A) so
  thermal throttling and background load hit both sides alike. Call a change real only when both the
  effect size exceeds a floor (such as 5 percent) and a strong majority of pairs agree on direction
  (such as 7 of 8); apply this to p99 and worst-case samples, not only medians.
  ([source](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/crates/engine/src/compare.rs#L95))
- **Bisect regressions in temporary worktrees.** Binary-search commits with the same interleaved
  comparison to find the first commit within noise of `HEAD`, running each commit's own benchmark
  definition when paths moved.
  ([source](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/crates/cli/src/history.rs#L589))
- **Isolate each benchmark subprocess in a process group with file-backed output.** Spawn each run
  with its own process group (`process_group(0)`), redirect stdout and stderr to temporary files
  rather than pipes so a child left running cannot hold a pipe open and hang the runner, kill the
  entire process group on exit or timeout, and read only a bounded tail (64 KiB) of stderr.
  ([source](https://github.com/wevm/uphill/blob/57c8cd9d0ad89cb33647abd8ae2ab9c3f1c7355b/crates/cli/src/script.rs#L55))
