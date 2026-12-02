# Kinds of facts and reports

## The choice

An agent's part, 30 November 2026 (updated from 22 November 2026 after a design review with Fable and
polarzero's direction). An extension that follows your deployments wants to write "deployed to
production" into the record of main as a kind of line of its own. Separately, the record needs a
way to say "every source reached this point with nothing missing" without flooding `control`
(which extensions read to forward alerts and asks to your phone).

The options:

- Ten kinds, fixed (recommended). Control, process, file, connection, model call, screen, meter,
  gap, silence and mark. Whether a line is a fact or a report is fixed by its source, never by its
  kind. What an extension has to say is an opinion, kept beside the record. It costs extensions a
  place of their own in the record, and one more stream-integrity kind (`mark`) beyond `gap` and
  `silence`.
- Nine kinds without `mark`. Marks either go into `control` (spamming alert/ask forwarders) or do
  not exist (making an empty hour look the same as a stuck source, and preventing a mismatch on an
  idle disk).
- A list that extensions add to. The record also holds kinds that each extension invents. It costs
  every view, rule and receipt having to cope with kinds it does not know, and a record that no
  longer holds only what Silo saw or was told.

Recommended: ten kinds, fixed. Every line in the record is a fact or a report of a known kind, and
a read grant names kinds cleanly while automatically carrying the source's gaps, silences and marks.

## Notes

Whether a line is a fact or a report is fixed by its source (`sources`, `sources-number-their-lines`),
not by its kind.

| Kind | A line of this kind says | Sources |
|---|---|---|
| control | What Silo did, or you did through Silo, to a computer, its rules, its secrets or its record (such as removing bulky content, cutting a torn tail at start, or removing a dropped computer's record), and who did it. A computer paused or resumed, or the Mac slept or woke. An ask, its answer or its end. A question put to you and answered. An alert. A classifier opinion recorded as acted on, a precaution acting, an extension granted a tool. A call that was refused, with its named error. An answer to an ask and a grant also say what Silo did and what came of it. | engine, recorder |
| process | A process started (command, creator, user), ran (sampled processor and memory per run), or exited (code and totals). A process changed cgroup or attached to another (`ptrace`). | kernel (Linux) / probe (macOS) |
| file | Something the computer stores changed: created, deleted, renamed, linked, attributes changed (mode, owner, link target) or content written, by disk, inode and generation (`file-changes-from-outside`). Or blocks written that no file owns (raw disk writes). | disk, kernel / probe |
| connection | A connection at the boundary: addresses, ports, bytes each way, allowed/denied/held and what decided it (rule or precaution with version, your answer, hold limit, or no rule), opened traffic details, secret used by name. Or which process's socket sent it and whether it reached the boundary's network device. | network, kernel / probe |
| model call | Provider and login by name, model asked and model that answered, tokens in/out/cached, cost, conversation and turn, tool calls requested and their results (including command output), refusals or reroutes, provider limit info. Tool calls stay inside `model call` so a read grant cannot leak command output under a narrower name. | network, agent program |
| screen | A stretch of recording while an agent drives the screen, and the input events. | screen |
| meter | Disk, memory and processor use of the computer as a whole, sampled. | helper |
| gap | Lines are missing or a source could not see: which source and count, from which number, how many when known, and why (including an unclosed count/restart, a protocol violation such as a repeated number, a damaged segment at start, an unreadable disk or stalled commits). | recorder, or the source itself |
| silence | A source that could send sent nothing for longer than its fixed interval while the computer ran and the Mac was awake. Loses nothing by itself until settled by the next line or the end of the count. | recorder |
| mark | How far each source of a computer had got at one moment (at each disk commit, pause, checkpoint, and fixed interval), and a count opened (with source version) or cleanly closed. | helper, recorder |

An agent's part, 30 November 2026. Design cuts settled with polarzero:

- **Restarts, protocol violations and damaged segments are `gap`, not `control`.** A crash or
  violation has no author (`every-control-fact-has-its-author`), and every reader checking whether a
  stretch is complete checks one kind (`gap`).
- **Raw unowned disk blocks live in `file`, not a separate `disk` kind.** No extension would be
  granted `disk` without `file`.
- **Tool calls stay inside `model call`.** The current Zig query enum in `engine/src/protocol/api.zig`
  and `engine/src/recorder/recorder.zig` (`model_call, tool_call, file_change, host_reached, control,
  gap, report`) drifted from this list and mixes `is: report` into `kind`; update it when building
  `record-of-a-computer` so every stored line type maps exhaustively through a `switch` with no
  `else` to one of these ten kinds.
- **Declarations (`declaration-is-a-report`) are not in the list yet.** If taken after MVP, a
  declaration adds its own kind with a new line format version rather than entering `control`.
- **Read grants (`read-grant-names-its-part`).** Gaps, silences and marks of a source always travel
  with every domain kind that source writes, so a reader granted `file` never sums across a hole
  without seeing it (`as-sure-as-least-sure`).

A no, and an ask nobody answered, are kept as a yes is: they are part of what happened. One case: on
Monday at 15:10 you said yes to codex in main reaching api.stripe.com with the secret stripe-test,
and on Tuesday an ask from main ran out while you were away. A week later the record shows Monday's
yes, what passed and what Stripe answered, and Tuesday's ask, ended unanswered, with why. Keeping
only what you granted would cost telling "I said no" from "it never asked me".

## From Guillotine

Agent, 22 November 2026. Lessons from Guillotine and guillotine-mini (evmts) that apply to this
entry, for
whoever builds it.

- **The compiler lists what a new kind must touch.** A new variant must be handled everywhere it
  matters. Guillotine keeps written checklists; a `switch` with no `else` makes the compiler produce
  the list. Adding a kind of line, input or effect fails to compile until every place handles it. A
  written checklist covers only what the compiler cannot see, such as docs and the app.
  ([source](https://github.com/evmts/guillotine/blob/dbdf61bd7902c726cdfb4cf80d60ed0e02da5663/docs/dev/HARDFORKS.md?plain=1#L469))
- **Every entry of a table is tested.** Test every entry of a lookup table, and pin the number of
  variants of an enum that mirrors an outside list. A test walks every action and checks its kind is
  filed; the short fixed list of line kinds is pinned by count.
  ([source](https://github.com/evmts/guillotine/blob/dbdf61bd7902c726cdfb4cf80d60ed0e02da5663/src/opcodes/REVIEW_SUMMARY.md?plain=1#L105))

An agent's part, 24 November 2026, from the prototype in `research/2026-11-24-morning-review`. Facts, reports and opinions in three files per
computer, each line carrying the hash of the line before, held for a night of 3,000 lines. One
thing to keep: more than one writer. The engine and `silo putback` (a control fact, by you) wrote
the same file, and the next check named the broken line. Each writer has to take the file's lock
and count again when another wrote since.

## One writer

An agent's part, 25 November 2026, from [the record's format](../../../research/2026-11-25-record-format/format.md). #371's
prototype broke its chain with two writers, the engine and `silo putback`. In the format, the
recorder is the only writer: a put-back is an engine operation, so its control fact reaches the
recorder as an engine event, like every other. No lock and no second count are needed. The format
holds the fixed kinds and its verifier refuses any other.

## Audit notes (December 2026)

An agent's part, 2 December 2026, from `research/2026-12-01-plan-and-threat-model-audit`,
`research/2026-12-01-engine-wave3-counter-and-integration`, `research/2026-12-01-mac-app-wave2-deep-audit`
and `research/2026-12-01-rules-precautions-extensions-tla-audit` (on their audit branches, not yet
on `main`). "Fixed by its source and never by its kind" holds in the plan only. The recorder's
`append` takes `is` from its caller; the engine, the command and the app all read `is`; the property
`report-never-stored-as-fact` is checked by `types`, and the type allows it. Proposed: three kinds of
source in the type (an engine event, something outside the computer, something inside it), `append`
takes the source and derives `is`, and the line format gets `"inside"` for the third kind under a new
version, while the old record keeps its version. A TLA+ trial of extensions found the same rule
needed for opinions: whether a line is a fact or an opinion is fixed by who writes it.
