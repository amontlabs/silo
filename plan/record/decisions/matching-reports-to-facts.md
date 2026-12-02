# Matching reports to facts

## The choice

An agent's part, 30 November 2026 (updating 22 November 2026 after Fable's Linux v6.12 hook review
and polarzero's direction). Three real cases set the product behavior you see:

1. **Two runs write the same file in one commit.** Claude Code and Codex both report writing
   `/work/site/package-lock.json` before the same disk commit. Leaving it **unattributed, naming
   both runs** (recommended) never blames one run for both; putting it down to the last writer would
   let putting back Codex's files silently undo Claude Code's changes too. (When each writes a temp
   file and renames over the path, separate `(inode, generation)` identities attribute each cleanly.)
2. **Run membership: immutable `fork` creator only, not systemd cgroups.** With root inside a Linux
   computer, one agent can move another run's PIDs across cgroups to erase attribution. Tracking
   only the original `fork` creator recorded by the kernel prevents that; systemd scopes stay for
   CPU/memory totals only. Tradeoff: work triggered through daemons outside the run (`docker run`
   via `containerd-shim`, `systemd-run`, `cron`, `sshd`, shared `tmux`) is `unattributed` (naming
   the daemon) in MVP; linking CLI commands to daemon work is a post-MVP opinion.
3. **File `mismatch` vs. `unattributed (no report)`.** Buffered and `mmap` writes reach disk 5–35 s
   later in Linux's flusher thread (`research/2026-11-29-jbd2-benchmark`), and `tmpfs` never reaches
   disk. Reserving `mismatch` strictly for contradicted committed/synced claims gives zero false
   alarms; hidden writes show as `unattributed (no report while kernel count had no gap)`.

## Matching tables (30 November 2026)

An agent's part. Three separate subjects keep the outcomes exact (every report stays `unverified`
regardless of opinion):

- **Report outcome:** `matched`, `mismatch`, or no opinion.
- **Fact outcome:** attributed to one run (shown as unverified), to you, or `unattributed` with one
  reason: several runs (named), process in no run (named), kernel gap, no report (with whole kernel
  count), or no kernel source.
- **Process outcome:** one run, or no run.

### File reports

| Report claim | Check point | Outcome |
|---|---|---|
| Name/attribute op (`create`, `delete`, `rename`, `link`, `mode`, `owner`, `truncate`) with ext4 `tid` | Disk tap passes `tid` (all ops for that `(inode, gen)` in `tid` folded) | `matched` if disk agrees, `mismatch` if disk differs, no opinion if ops cancel out |
| Content write (`write`/`mmap`), no sync | None | `matched` when disk content write lands; no opinion if deleted/truncated/stopped first; never `mismatch` |
| Content write + returned `fsync`/`fdatasync` with committed `tid` | Disk tap passes `tid` (or next mark for in-place write) | `matched`, or `mismatch` if no content change by that point |
| Raw disk-device write (`/dev/vda`) with byte range | Next mark | `matched` to `unowned` or `write` blocks, else `mismatch` |
| `tmpfs`, `procfs`, loop fs, non-ext4 overlay inodes, disk gap, or uncommitted at stop | None | No opinion |

### Linux v6.12 implementation notes (verified in kernel source by Fable, 30 November 2026)

- **Why `current->journal_info` is NOT used:** VFS LSM hooks (`vfs_create`, `vfs_unlink`,
  `vfs_rename`, `vfs_link`) run before `ext4_journal_start()`, and `fsnotify` runs after
  `stop_this_handle()`, so `current->journal_info` is `NULL` in both (and other filesystems reuse
  it). Capture the operation in the LSM hook, read the ext4 transaction id from the
  `jbd2_handle_start` tracepoint in the same task, and emit on success. On `delalloc` paths
  (`ext4_da_write_begin`, `ext4_page_mkwrite`), no handle starts during the write; `ext4_fsync_journal`
  commits `i_datasync_tid`/`i_sync_tid`.
- **Docker `overlay2`:** Key on the real underlying ext4 upper-layer inode while taking the process
  from the calling task (not the mounter's credentials).
- **Connections:** `tcp_v4_connect` sets `TCP_SYN_SENT` before local port and initial sequence number
  exist. Emit the socket report at first transmit (while `sk` is still attached) and the egress
  report at `net_dev_xmit` on the boundary NIC.
- **To confirm on a real Linux VM before relying on it:** (1) Linux `MASQUERADE` preserves TCP ISN in
  our Docker setup, (2) recording calling task (`current`) vs `real_parent` on `CLONE_PARENT`,
  (3) `EXT4_IOC_SETVERSION` generation changes and writing a gap if `fast_commit` is enabled,
  (4) task-carried run tag (optional) so run membership survives a ring gap.

## Formal properties and verification plan (30 November 2026)

An agent's part. Mandatory throwaway TLA+ trial (`tools/tla/tlc`, `guides/engineering.md` triggers
1, 3 and 4) before the first build worker.

Safety invariants:

1. Every `mismatch` names a report, the commit or mark point where the fact had to appear, and a
   gap-free fact stream past that point (zero false mismatches under delayed writeback, `tmpfs`,
   NAT, renames, or stop before commit).
2. Every disk and connection fact gets exactly one of: one run, you, or `unattributed` with reason
   — never two runs (`books-balance`, at block level too).
3. A fact is attributed to a run only through a matched report.
4. Past its closing point, a report's outcome never changes; a fact changes only from `no report` to
   a run when a late report arrives.
5. Outcomes depend only on the set of lines, never on arrival order across sources.
6. No match key contains a path, a clock timestamp or a hostname.
7. A gap over a stretch gives no opinion and reason `gap`, never guessing "the only active run".
8. `matched` and `mismatch` exist only as versioned opinions stored apart from the record
   (`opinion-stored-apart`, `never-shown-as-a-fact`).

Temporal liveness:

- Every report reaches its final outcome once its check point passes, a gap covers it, or the
  computer stops.
- Every fact reaches final attribution once the kernel source passes the mark closing its commit.

Verification mapping:

- **TLA+ model (`tools/tla/tlc`):** Models writers, flusher, jbd2 commits, lossy ring, gapping tap,
  helper mark sampling order (crucial so marks never race and cause false mismatches), crash before
  commit, late reports, forged reports and hidden writes. Planted faults: strict `tid` equality on
  content writes, wrong mark sampling order, "last writer wins".
- **Pure Zig matcher + bounded exhaustive test:** Covers Safety 1–7 across all arrival orders of
  reports, facts, gaps and marks for two runs against a naive reference oracle.
- **Types:** Enforces Safety 8 (matcher output cannot construct a fact).
- **Linux hostile test suite:** `kill -9`, `mmap`+`close`+write, `O_TMPFILE`+`linkat`, `io_uring`
  with polling thread, raw `/dev/vda` (free, file and metadata blocks), Docker bridge and rootless,
  cgroup move, double-fork/`CLONE_PARENT`, `systemd-run`, `ptrace`, rapid source-port reuse,
  internal tunnel, `remount,commit=3600`, killed helper before commit.
- **Benchmark completeness check:** All 5 benchmark workloads (`build`, `checkout`, `npm ci`,
  `docker`, `50k small files`) must leave zero facts `unattributed: no report`, catching any missed
  kernel hook immediately.

## Earlier notes

An agent's part, 24 November 2026, from the prototype in `research/2026-11-24-morning-review`. Reports matched to file facts
between the two checkpoints that found the change, as recommended, worked on a night of four
runs. What the probe must report for it to work: Codex is a static binary that calls `open`, not
`openat`; Claude Code writes through `/proc/self/fd/N/...`; git makes files with `link`. A probe
that watched `openat` alone missed all of those, and their file facts showed as unattributed.
The files a fork's runs wrote after the fork matched as they did in main.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-vm-kernel-patches-exploit-audit`,
`research/2026-12-01-vm-kernel-wave2-counter-audit`, `research/2026-12-01-books-balance-receipts-tla-audit`
and `research/2026-12-01-punchhole-thinning-and-wave3c-counter-tla` (on their audit branches, not yet
on `main`). The build requirements are in the audit notes of `reports-matched-to-facts`. Wording changes
proposed for polarzero:

- "a content write is matched when the disk shows that file's content change" does not say which
  change; a raw write months later was put down to the run that last wrote the file. Proposed:
  "…at the first commit that lands the file's data and is not wholly a raw write the kernel
  reported".
- The UDP rule cannot tell two flows to one server apart. Proposed: the kernel reports a UDP socket's
  first send with its source port, and UDP is joined by it.
- "kernel count epoch" does not say when it changes. Proposed: every restore and fork opens a new
  count, after the paused guest's ring is drained.
- Two buckets are one short. Proposed: "not matched yet" until the ring is drained past the fact's
  mark, then one opinion written once.
- "a kernel gap" does not say which facts it reaches, nor forbid calling a fact a gap otherwise.
  Proposed: "A gap reaches the facts whose window, from the last checkpoint or restore line to the
  fact's mark, holds it. A fact is unattributed because of a kernel gap only when that gap sits in
  its window."
- The hostile suite lists raw `/dev/vda` writes to metadata blocks with no expected outcome; today
  the outcome is nothing, and it should be a gap. Its benchmark check ("zero facts `unattributed: no
  report`") fails on Docker without a rule for overlayfs copy-up.
- Attribution assumes a process acts for itself. Root in run B can attach to a process of run A with
  `ptrace` or write its memory, and every report then names A. Proposed: the kernel reports `ptrace`
  attaches and remote memory writes, and the matcher calls a touched process's later facts
  unverified. Not tested.
