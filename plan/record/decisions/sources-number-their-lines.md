# Numbered lines

How it works, as explained to polarzero: each source of lines numbers its own from 1 as it produces
them, before sending. If lines 4, 5 and 6 are lost on the way and 7 arrives, the recorder (the part
of Silo, outside the computer, that keeps the record) knows three are missing and writes a `gap`
line. A source that had nothing to say leaves no gap. The numbers count what was produced, not what
arrived.

## Sources and counts (30 November 2026)

An agent's part (with Fable, after polarzero's direction on 30 November 2026). Every source has a
fixed `fact` or `report` status and one behavior under pressure.

| Source | Runs in | Writes | Count id | Under pressure | After a restart |
|---|---|---|---|---|---|
| Engine events | engine | facts | history (already in `recording.zig`) | calls refused (`record_behind`) | replays saved inputs; each chain skips what it holds |
| Boundary decisions | helper | facts | given by recorder | requests wait | sends from last number recorder holds |
| Network other, screen, meter | helper | facts | given by recorder | merge before numbering, then drop (gap shows) | sends buffered lines |
| Disk tap | helper | facts | given by recorder | folds rebuildable trees; lost stream writes gap then reconciles at checkpoint | new count, rebuilt from disk |
| Kernel ring — process lifecycle | guest kernel | reports | one per boot (separate count) | dropped record still consumes a number (gap shows) | reboot is new count |
| Kernel ring — files & sockets | guest kernel | reports | one per boot | dropped record still consumes a number (gap shows) | reboot is new count |
| Checkpoint comparer | engine job | facts | job id (base, target, version) | none | resumes same count |
| Recorder's own lines | recorder | facts | none | none | none |
| Told through `silo` inside | arrives as call | reports | engine's | as engine events | as engine events |

Notes on protocol edges:

- **Restart vs. duplicate resolved.** With a `count` id from the recorder (as in Kafka KIP-98 and
  journald `seqnum_id`), a new id is always a restart and a repeated number `n <= last_held` under
  an open id is a protocol violation (which ends the count with an unknown-size `gap` naming the
  number, without needing an unbounded lookup cache). A source that violates the protocol is not
  read again until the next mark, bounding hostile spam.
- **Home chain.** Each count is checked for holes in the one chain holding all of it (for engine
  events, the engine chain; a computer's chain holds only the subset about that computer).
- **Silence timer.** Counts only while the computer is running and the Mac is awake; pause and sleep
  are `control` facts. If a helper dies without closing its count, the recorder closes it with an
  unknown-size `gap` instead of leaving a lingering `silence`.
- **Recorder crash recovery.** Whole valid frames past `head` are recovered and committed; torn
  frames are cut (`recorder.zig`), and reconnecting sources resume from the recovered `last_held + 1`.

## Formal properties and verification plan (30 November 2026)

An agent's part. Mandatory throwaway TLA+ trial (`tools/tla/tlc`, `guides/engineering.md` triggers
1, 2 and 4) before the first build worker.

Safety invariants:

1. For every count in its home chain, every number `1..last` is either one line or in exactly one
   gap; an unclosed count ends in a gap of unknown size.
2. No `(count, n)` appears twice in a chain.
3. Numbers of a count strictly increase along the chain.
4. No acknowledged number is ever ahead of the durable `head` on disk across any crash.
5. Engine events and boundary decisions never have holes.
6. A count id is never reused.
7. Recorder state per source is fixed size.

Temporal liveness (under fair delivery or process-death notification, with recorder restart):

- **L1:** Every produced number eventually lands as a line or inside a gap (including tail losses).
- **L2:** Every silence is eventually followed by a line of that count or the count's end.
- **L3:** Every count whose source process has died is eventually closed.

Verification mapping:

- **TLA+ model (`tools/tla/tlc`):** Explicit state for in-flight lines, source unacked buffer,
  recorder memory, disk chain + `head`, both timers, and crash/drop/repeat/reorder/death actions.
  Planted faults: acknowledge before flush (breaks #4), treat silence as final (breaks L1), open
  without returning `last_held` (breaks #2).
- **Zig bounded exhaustive test (new in `recorder`):** Covers Safety 1–3, 6 and L1–L3 across send,
  drop, repeat, reorder, restart, idle heartbeat, final close, and source death at every recorder
  crash point.
- **`loop_sim.zig` & existing recorder crash tests:** Cover Safety 4 and Safety 5 (once the helper
  channel enters the simulated runtime).
- **`fuzz_test.zig` + hostile frame test + Linux live ring-overflow test:** Cover malformed frames,
  forged sequence jumps, and real kernel ring overflow.

## The alternatives, and the check (27 November 2026)

An agent's part. A second agent, as judge, read the earlier version of this entry on its own and
found it is about how Silo is built (`owners-part-on-engine`).

- The recorder counts arrivals. It costs every loss before arrival.
- Time stamps only. It costs telling a quiet source from a lost line.
- A hash chain per source. It detects the same and costs more per line.
- Found by the judge on 27 November: the earlier answer wrote a restart as a fact with no kind in
  `kinds-of-lines`; resolved on 30 November by recording unclosed counts and protocol violations as
  `gap` and clean count open/close as `mark`.
