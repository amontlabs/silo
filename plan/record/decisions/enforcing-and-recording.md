# Enforcing and recording

The record names no check for this sentence: `simulator` is put forward here. The answer keeps
`no-silent-change-to-traffic`, in the part `traffic`: Silo makes a change to traffic only when it
can record it.

## The choice

An agent's part, 22 November 2026. The part of Silo that writes the record is down during a heavy
build, and a rule refuses a tool call. Three promises in force say that each such decision, refusal
and change to traffic is recorded.

The options:

- Nothing unrecorded (recommended). Silo keeps room for its own decisions. When that room is full, a
  request that needs a new decision is blocked until the record catches up, and so is a model's
  reply that Silo has to change. It costs agents blocked while the record is down.
- Carry on, record a gap. Rules keep applying and work goes on. The record shows only that there was
  a gap. It costs the three promises, since some refusals appear nowhere.

A model's reply that Silo has to change waits the same way. Say Claude Code in main gets a reply
that asks for `git push --force origin main`, which a rule denies: the reply stays at the boundary
until the record has room, then the denial is made and the reply goes on. It could instead fail at
once, with an error to Claude Code. That costs a second reply paid each time, even when the record
would have caught up a second later. If Claude Code gives up while it waits, it gets the same error,
and the reply it never received still counts in spend and in your budgets, since the provider
charged for it.

Recommended: nothing unrecorded. The record is the core of the product, and a refusal nobody can
find afterwards is worse than a short block.

How a request is blocked without a refusal going unrecorded is for the agents who build it.

## From Guillotine

Agent, 22 November 2026. Lessons from Guillotine and guillotine-mini (evmts) that apply to this
entry, for
whoever builds it.

- **Reporting never replaces the outcome.** A failure while reporting does not change the
  operation's own result, and a failed diagnostic does not skip the update it observes.
  `enforcing-and-recording` keeps enforcement independent of the record. This extends it: a failed
  diagnostic never changes or skips the operation it describes.
  ([source](https://github.com/evmts/guillotine/blob/dbdf61bd7902c726cdfb4cf80d60ed0e02da5663/test_runner.zig#L111))

## Found by an audit, 22 November 2026

An agent's part. This would set "Enforcing does not depend on recording", with a gap recorded when
the buffer is full. In force, Silo changes nothing in traffic without recording it
(`denied-tool-call`) and each decision is recorded (`how-a-rule-is-enforced`). The recorder is down,
the buffer is full, and a rule denies a tool call: the denial goes ahead and only a gap is recorded.
The audit proposes that this entry says "except where Silo changes traffic: there the change is
recorded or it is not made." The answer says so.

## Notes

An agent's part, 25 November 2026 (`research/2026-11-25-boundary-end-to-end`). The boundary was
run as a source of #386's record, with room for 40 decisions, and the recorder was stopped. The
next 20 requests passed at full speed. A download allowed before the stop finished all 200 MB. Each
request after that waited for room. When the recorder came back, every line was written once and
the chain held. Lookups made while the recorder was down filled their buffer, and the record shows
one gap of 40 lines.

The answer lets a request wait until the program gives up. Here a request waited 3 s and was then
refused with "this request needs a decision Silo cannot record now". Without a limit, the program
sees nothing until its own timeout, and Claude Code retried for about three minutes in #378's test.
For polarzero: a limit after which Silo refuses with its sentence, so the program can say why it
stopped.

An agent's part, 26 November 2026 (`research/2026-11-25-boundary-end-to-end/heavy-night.md`). The
same boundary on a heavy night, 128 agents and subagents on two computers, with the default room of
4,096 decisions. A stopped recorder went unnoticed for 127 s while the room filled. After that,
with a wait of 3 s, 491 requests were refused with Silo's sentence and the agents kept working
(706 operations tried). With no limit, nothing was refused and the agents sat waiting: 73 s past
full, half the waits were over a minute and only 209 operations were tried. With 30 s, the same
as no limit until 30 s, then refusals. Every waiting line was written once when the recorder came
back. The room sets how long a stall goes unnoticed; only the wait changes what programs see.

An agent's part, 30 November 2026 (from Fable's protocol review of `sources-number-their-lines`).
Challenge to note before building: because boundary decisions live in the helper process (`processes`),
a helper crash while holding unacknowledged decision lines in RAM loses them in an unclosed-count
gap, violating `nothing-decided-unrecorded`. Either keep buffered decision lines in memory shared
with the engine (surviving helper crash) or flush before forwarding traffic.
