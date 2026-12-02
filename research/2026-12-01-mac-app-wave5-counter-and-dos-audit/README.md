# A counter-audit of the Mac app's unified hardening, and its cost under large and hostile input, 1–2 December 2026

## Verdict

This report audits `fix/mac-app-unified-hardening` at `23764b5ad` (Wave 4D), which is not
changed. It found six more faults, all Low or Medium. Each has a patch in `patches/` against
`23764b5ad`, shown failing first and passing after, on its own and with the other three.

- **Wave 4D's own fixes hold.** Its seven fixes do what its report says, and so do Wave 4B's six
  (`launch-traced-4d.sh`: 28 of 28 checks pass). The launcher guard still had three ways past it,
  which 4D did not cover (5E-1 to 5E-3).
- **No view acts on the wrong object after a history rebuild.** Every sheet, popover, form,
  confirmation and pick in `app/Sources/SiloAppUI/` was read for state kept across a new history.
  None targets another object once the new history is drawn. One narrower case, a click queued
  before the redraw, is described under "What was verified and what was not". It was not shown.
- **Wave 3C's `4b37a5d5d` (`ReceiptCut`) is sound on top of Wave 4D.** It applies cleanly and
  builds with no warning. 290 tests pass, with the same 3 known issues. Its own test fails without
  its source change.
- **Main-actor freezes.** History was built again on the main actor for every event and every
  record read, over every event of every computer. With 50 computers of 10,000 events each, the
  main actor stalled 3.7 s at the first sync and about 260 ms per event in Release, and 11.5 s in
  Debug (5E-4). Separately, the Record lens compared every line it holds byte by byte on each new
  line, on the main actor: 650 ms in Release with lines of 32 KB (5E-5).
- **Overflow crash.** Two checkpoint times more than 292 years apart crash the app through an
  `Int64` overflow in the timeline's axis (5E-6).
- **Algorithms.** `CodeSyntax`, `ReceiptCut`, the timeline's layout and `History` are linear, and
  every walk over parent pointers ends on a cycle. Memory, though, is bounded by line count and
  not by bytes. That is a design choice, so it is in `## Plan challenges`.

| # | Severity | Fault | Patch |
|---|---|---|---|
| 5E-1 | Low | `launch-traced.sh --data <dir>` took a folder whose `run` or `run/engine.sock` is a symbolic link. With `--engine none` the app then connects to whatever socket the link names, the owner's included | `5e-1-launch-traced-guard.patch` |
| 5E-2 | Low | With `$ATELIER_TMP` in the owner's data, the run's folder, its default data and its trace were made there, unchecked | `5e-1-launch-traced-guard.patch` |
| 5E-3 | Low | `within()` folds names with `/usr/bin/perl` 5.34, whose Unicode is 13. APFS also folds five case pairs of Unicode 14 that perl does not know (`Ⱟ`/`ⱟ`, `Ꟁ`/`ꟁ`, `Ꟑ`/`ꟑ`, `Ꟗ`/`ꟗ`, `Ꟙ`/`ꟙ`), so `--data` in the other case passed the guard while APFS takes it as the owner's folder | `5e-1-launch-traced-guard.patch` |
| 5E-4 | Medium | `SiloStore.rebuildHistory()` walked every event of every computer's record on the main actor, after every projection change and every record read | `5e-2-history-built-off-the-main-actor.patch` |
| 5E-5 | Medium in the Debug build agents drive, Low in Release with today's line sizes | Record reads, the Record lens's model and its table compared every line held byte by byte, one byte at a time, on each new line; the table's check runs on the main actor | `5e-3-record-reads-compare-only-the-lines-read.patch` |
| 5E-6 | Low | `TimelineAxis` subtracted two checkpoint times as `Int64`: two more than 292 years apart trap with an arithmetic overflow, in Debug and Release | `5e-4-timeline-axis-wide-times.patch` |

## Wave 4D, attacked

### The launcher and the trace (`95f4a8c64`)

`repro/launch-traced-5e.sh` runs a copy of the script beside a stand-in app that only sleeps,
against a fake home, as Wave 4D's reproducer does. Its output on `23764b5ad` is in
`repro/launch-traced-5e-on-23764b5ad.txt`, and on the patched script in
`repro/launch-traced-5e-patched.txt`.

| Wave 4D fix | Attack | Outcome on `23764b5ad` |
|---|---|---|
| 4D-1, a dangling link | Chains of two and three links, a relative `../Silo`, and a link to the owner's parent folder with the absent `Silo`, `SILO`, `./Silo` and `x/../Silo` below it | Refused (cases 1, 2) |
| 4D-1, a dangling link | A link inside the folder given: `<data>/run` or `<data>/run/engine.sock` linked to the owner's | **Taken (5E-1, case 7)** |
| 4D-2, case and Unicode form | `ſilo` for `Silo`, `STRASSE` and `Straẞe` for `Straße`, `i̇x` for `İx`, the Kelvin sign for `K`, a byte that is not UTF-8 under the owner's data | Refused (case 3) |
| 4D-2, case and Unicode form | A sweep of 2,975 letters of 22 scripts: each folder was made on this Mac's APFS, and each of 5,143 case and normalization variants was checked on disk and through the script's perl. 4,628 are the same name to APFS | Perl agrees on all but 10 pairs, the five Unicode 14 pairs both ways: **5E-3, case 9**. Perl never folds two names APFS keeps apart |
| 4D-2 | A trailing newline on `--data` | Refused (case 4): the script's own `basename` strips it, so the name checked is the name used |
| 4D-3, the trace file | `--trace-file` through a link to the owner's data, and from a relative path in the home | Refused (case 5) |
| 4D-3 | `--trace-file` through a link to the owner's absent data | Not made: `mkdir -p` fails on the dangling link, so nothing is created. The guard itself lets it through, since the path resolves outside the owner's data |
| 4D-4, `$HOME` | `$HOME` unset; `$HOME` with a trailing slash | Refused (case 6). The home 4D adds comes from tilde expansion of `id -un`, which reads the same user database as `dscl` |
| none | `$ATELIER_TMP` in the owner's data | **Taken (5E-2, case 8)** |
| 4D-5, redaction | Names `pass-word`, `pass word`, `pass.word`, `pass/word`, `PASS_WORD`, with U+200B or U+00AD inside, Cyrillic `а` and `ѕ`, Cherokee `Ꮲ`, a combining accent, `headers.Authorization`, `x-api-key`, `set-cookie`, `clientSecret`, `sessionToken` | All redacted |
| 4D-5 | `pwd`, `pin`, `otp`, `accessKey`, `auth`, `sessionId`, `passw0rd`, and a secret inside a JSON value (`{"password":…}` under `detail`) | Kept. No field the app writes is named so, and no field's value is JSON: every name in `AppTracer`, `SiloStore`, `AppKitTracerBridge` and the panels was listed. Redaction is by name, as the README says |

The fixes, in `5e-1-launch-traced-guard.patch`:

- `--data` is refused when `<data>/run` or `<data>/run/engine.sock` is a symbolic link. The engine
  never makes them as links. It refuses a linked `run` folder (`fstatat` with
  `AT_SYMLINK_NOFOLLOW`, `datadir.zig`), and removes a link at the socket's path before it
  listens. So only `--engine none` reached a linked socket.
- `$ATELIER_TMP` is used for the run's folder only outside the owner's data, else `/private/tmp`,
  as for a path that is too long.
- `folded()` fails for a name holding a letter perl's Unicode does not assign (`\p{Unassigned}`).
  The guard already treats a name it cannot fold as the owner's.

After the patch, `launch-traced-5e.sh` passes 25 of 25 checks and `launch-traced-4d.sh` 28 of 28.

### History pinning in the views (4D-6, 4D-7, and every other)

A new history wipes the store (`SiloStore.wipeHistory`), which sets `activeView = .overview`
(`SiloStore.swift:458`). So `RootShellView` removes the computer's workspace, with all its state
and sheets. What stays on screen across the change is Overview, the panels, the menu bar deck and
Jump To.

| Surface | What it keeps | Why it cannot act on another object |
|---|---|---|
| Workspace: Computer settings sheet, Fork and Drop sheets, Restore, Fork and Export popovers, Verify menu row, Network lens host and port forms, checkpoint spine pickers and create popover, Diff pickers, Record selection | Everything, while the workspace is shown | The workspace is removed on a new history. Each action reads the history at the click (`WorkspaceSending.run`, `ComputerWorkspaceView.swift:1552`; `lifecycleRow`, `:473`) |
| Secrets panel, Attach | The computer picked | 4D-6: pinned to the history of the pick and dropped on a new one (`SecretsPanel.swift:436`) |
| Secrets panel, Delete confirmation, Detach | The secret confirming | The confirmation is dropped on a new history (`:110`). Detach and Delete read the history at the click (`:544`, `:555`), from rows drawn from the state shown |
| Secrets panel, Add; New computer panel | The form's text | No number is sent: a new secret and a new computer name nothing of the old history |
| Overview timeline | The checkpoint picked, its fork name or restore confirmation, the receipt pick | 4D-7: dropped on a new history, and the card pinned to the history it appeared in. In History mode the timeline's body is not mounted, so its state is gone |
| Overview History, revert confirmation; a toast's revert | The revert offered | `HistoryRevertAction` carries its history, and `perform` refuses another (`otherHistory`). An entry's id holds its history |
| Overview sign-in strip; menu bar deck links | The answer given | Dropped on a new history, and sent pinned to the history of the click |
| Menu bar deck, a computer's buttons | Nothing | Rows are drawn from the state shown, and the history is read at the click (`MenuBarDeck.swift:350`) |
| Jump To | The row picked, by id | Action rows exist only for the computer shown, which a new history clears, and they hold the history of the render. Other rows only navigate |
| History filter popover | The filter | A filter, not an action. The store wipes it on a new history |

## Wave 3C's `ReceiptCut` fix on Wave 4D

On a copy of `23764b5ad`, with `git cherry-pick --no-commit 4b37a5d5d`:

| Command | Result |
|---|---|
| `Scripts/build-engine-lib.sh safe`, `(cd ../engine && zig build e2e-engine --prefix ../app/.zig-out)` | built |
| `swift build --build-tests -Xswiftc -warnings-as-errors`, `swift build --product SiloApp -Xswiftc -warnings-as-errors` | no warning, no error |
| `swift test` | 290 tests in 53 suites pass, with the 3 known issues (A, H, W3-2), end-to-end suites included |
| Its test with its source change set aside | `aForkAtAnOlderInheritedCheckpointIsCutAsTheEngineCutsIt` fails with 2 issues, at `ReceiptCutTests.swift:221` and `:227` |
| With the four patches of this report on top | 296 tests in 55 suites pass, with the same 3 known issues. `swift test --sanitize=address` also passes, with no report |
| A 50-deep fork chain of 10,000-line records, receipt from the top | 49 segments in 19 ms (Release) and 65 ms (Debug); a cycle of origins ends as `unknown` |

## Cost under large and hostile input

All runs were on this Mac (arm64, macOS 26.5), one case per process, while other agents ran
(load average 9–32). The raw lines are in `repro/bench-debug.txt` and `repro/bench-release.txt`.
To run them, apply `repro/bench-harness.patch` to `23764b5ad`, build, and run
`WAVE5E_BENCH=1 swift test --skip-build --filter Wave5EBench/<case>` (Release:
`-c release -Xswiftc -enable-testing`). "Main" marks work done on the main actor in the app; the
rest runs off it.

The records are synthetic. Today's engine writes only engine events into the record, and the
largest field a program inside a computer chooses is a link's URL (at most 1,024 bytes), so real
lines stay under about 1.5 KB. The recorder takes lines of up to 1 MiB (`line_size_max`), and
reports and tool calls will be written there later, so 32 KB lines stand for that future.

| Path | Input | Debug | Release | Peak memory |
|---|---|---|---|---|
| First record read: decode, merge to 10,000, History items | 50,000 lines of 430 B (21 MB) | 2.8 s | 2.3–4.1 s | 180 MB; 16 MB held |
| " | 200,000 lines of 430 B (83 MB) | 11.2 s | 9.2 s | 635 MB; 30 MB held |
| " | 1,000 lines of 32 KB (31 MB) | 1.1 s | 0.8 s | 184 MB; 94 MB held |
| " | 10,000 lines of 32 KB (315 MB) | 11.1 s | 7.5–10.6 s | 1.6 GB; 942 MB held |
| " | 20,000 lines of 32 KB (629 MB) | 22.3 s | 15.3 s | 3.2 GB; 942 MB held |
| Whole-log byte compare on each read (`sameBytes`), before 5E-5 | 10,000 lines of 32 KB | 11.1 s | 620 ms | |
| " after 5E-5 (lines read only, `memcmp`) | " | 59 ms (merge) + 6 ms | 3 ms + 0.8 ms | |
| Two-second poll on 10,000 held lines, one line more | engine events / reports | 107 / 32 ms | 68 / 3 ms | 55 MB |
| Record lens model, first build | 10,000 lines of 430 B / 32 KB | 68 / 558 ms | 41 / 783 ms | 2.0 GB at 32 KB |
| " rebuilt reusing rows, before 5E-5 | " | 161 ms / 11.2 s | 16 / 832 ms | |
| " after 5E-5 | " | 20 / 22 ms | 8 / 9 ms | |
| " search that matches nothing, before 5E-5 | " | 187 ms / 14.7 s | 40 ms / 2.5 s | |
| " after 5E-5 | " | 39 ms / 1.4 s | 32 ms / 1.4 s | |
| Main: the table's `isAppend` on one new line, before 5E-5 | " | 190 ms / 11.0 s | 9 / 650 ms | |
| Main: " after 5E-5 | " | 5 / 6 ms | 0.8 / 1.0 ms | |
| Main: store's first sync, then one event at a time, before 5E-4 | 50 computers × 10,000 events | stall 11.5 s | stall 3.7 s; 257 ms per event | 1.1 GB |
| Main: " | 10 computers × 10,000 events | | stall 110 ms; 42 ms per event | 280 MB |
| Main: " after 5E-4 | 50 computers × 10,000 events | | longest stall 20 ms; 3 ms per event (16 ms at most) | 1.1 GB |
| Main: `HistoryBuilder.build` alone | 10,000 / 50,000 events | 12 / 55 ms | 4 / 22 ms | |
| `CodeSyntax.tokens` | 16 KB lines of quotes, `\"`, an open quote and backslashes, brackets, 8,191 combining marks, one identifier, digits, `//`, `-a` flags, `#` | 1.0–5.8 ms | 1.0–4.2 ms | |
| `CodeSyntax.segments` with a changed part | the same lines; a 64 KB line, which is not highlighted | 2–12 ms; 4 ms | 2–6 ms; 4 ms | |
| " | 10,000 lines of TypeScript | 172 ms | 102 ms | 27 MB |
| Record text: summary, pretty print, width | one 32 KB line of one letter and 5,461 combining accents | 0.2, 5, 0.1 ms | 0.2, 5, 0.4 ms | |
| `RecordLine.decode` | 400 nested arrays | refused before decoding: `JSON nesting too deep` | " | |
| Main: `ReceiptCut.of` | 50-deep fork chain, 10,000 lines each | 68 ms | 19 ms | |
| Main: `TimelineScene` | 500 computers in ten 50-deep chains, 2,000 checkpoints | 16 ms | 4 ms | 48 MB |
| Main: `ReceiptCut.ancestors` for each of those 500 | " | 414 ms | 6 ms | |
| Cycles: a computer forked from itself, two from each other, checkpoints each other's parent | `TimelineScene`, `ReceiptCut.ancestors`, `ReceiptCut.of` | 1.4 ms, ends; `[[2], [1], []]`; `unknown` | 1.0 ms | |
| Main: `TimelineAxis` | checkpoint times `-6e18` and `6e18` ns | **trap: arithmetic overflow** (5E-6) | **trap** | |

What the table shows:

- **No quadratic or exponential path.** `CodeSyntax` is one pass and skips lines over 16 KiB.
  `ReceiptCut`, `ForkSource`, `ancestorsOfPresent`, the timeline's line and branch walks and
  `ReceiptCut.ancestors` each keep a set of what they walked, so a cycle ends them. The app
  computes no text diff: the engine hands over one row per path.
- **The main actor did work proportional to everything held,** through 5E-4 and 5E-5. The other
  main-actor paths stay under 20 ms in Release at these sizes. `ReceiptCut.ancestors` scans
  `projection.computers` at each step, which is the 414 ms in Debug for 500 computers. A view asks
  for one computer's ancestors at a time, about 1 ms.
- **Memory follows bytes, and the cap counts lines.** Decoding a read peaks at four to six times
  its bytes, and a held line of 32 KB costs about 94 KB: its text, plus its fields decoded into
  `JSONValue`. That is a design question, in `## Plan challenges`.

## The faults

### 5E-1 to 5E-3: the launcher's guard (Low)

`app/Scripts/launch-traced.sh` on `23764b5ad`: the `--data` checks at lines 197–228, `folded()` at
160–166, and the run folder's base at 306–310. `repro/launch-traced-5e.sh` cases 7, 8 and 9 fail
on it:

```text
FAIL  --engine none --data <work>/d7a (its socket is the owner's) (status 0): app_pid=<pid> run_dir=<run_dir> data_dir=<work>/d7a …
FAIL  --engine none --data <work>/d7b (its socket is the owner's) (status 0): app_pid=<pid> …
FAIL  $ATELIER_TMP in the owner's data (status 0): run_dir=<work>/home2/Library/Application Support/Silo/silo-traced-… data_dir=…/silo-traced-…/d …
FAIL  a run folder was made in the owner's data: <work>/home2/Library/Application Support/Silo/silo-traced-…
FAIL  --data <work>/uni/ⱟ when $SILO_DATA is <work>/uni/Ⱟ (APFS: the same name) (status 2): launch-traced.sh: silo-e2e-engine is not built …
FAIL  --data <work>/uni/ꟁ when $SILO_DATA is <work>/uni/Ꟁ (APFS: the same name) (status 2): … silo-e2e-engine is not built …
FAIL  --data <work>/uni/xꟑ when $SILO_DATA is <work>/uni/xꟐ (APFS: the same name) (status 2): … silo-e2e-engine is not built …
7 case(s) failed
```

In case 9 the guard let the path through. The run stopped later only because the stand-in tree has
no mock engine, as the message says. With the patch, all 25 checks pass.

### 5E-4: History built on the main actor (Medium)

`SiloStore.rebuildHistory()` (`SiloStore.swift:1103`) runs from `projectionChanged()` (`:369`),
which runs for every event followed and every state read, and after every record read (`:837`).
It joins the items of every computer's record and the engine's, sorts them and walks them all,
on the main actor. Each record holds up to 10,000 lines, so the work grows with the number of
computers. The failing numbers are in the table: a 3.7 s stall in Release with 50 computers, and
257 ms for each event after that.

The patch builds History in a `@concurrent` task from values copied on the main actor, one build
at a time. A build asked for while one runs starts when it lands, from what is read then. A build
of a history wiped meanwhile lands nothing. A record read waits for the build that holds it, and
`stop()` waits for the last build. The test harness's `converge` waits for History too. The
longest stall falls to 20 ms. Every test passes unchanged otherwise, the end-to-end suites
included.

### 5E-5: whole records compared one byte at a time (Medium in Debug, Low in Release)

Three places compared every line held, byte by byte with `elementsEqual`, whenever a line came:

- `RecordLog.sameBytes(as:)` (`LoadState.swift:157`), called by every record read
  (`SiloStore.swift:804`), off the main actor;
- `RecorderModel.build`, to reuse a row, off the main actor;
- `RecorderModel.isAppend` (`FlightRecorderView.swift:570`), called by the table's coordinator
  (`:979`) on the main actor whenever the rows change.

With 10,000 lines of 430 B, the table's check alone is 190 ms on the main actor in the Debug build
that `bundle-app.sh debug` and `launch-traced.sh` run, at every new line. With lines of 32 KB, it
is 11.0 s in Debug and 650 ms in Release.

The patch:

- `merge` returns whether it changed the log, comparing only the lines read;
- `RecordLog.sameBytes(_:_:)` takes text that shares its storage as equal at once, and compares
  other text with `memcmp`;
- the model and the table use the same comparison.

The byte-for-byte rule of `2abcaa3d4` and `98e1bdf5f` stays: a line read again with other bytes
is a change. `RecordBytesTests` checks it, including `é` written in one and in two code points,
and text bridged from `NSString`. AddressSanitizer reports nothing.

### 5E-6: the timeline's axis overflows (Low)

`TimelineAxis.init` (`OverviewTimelineView.swift:763`) and `x(_:endX:)` (`:801`) subtract
checkpoint times as `Int64`. Two times more than 292 years apart overflow. Times come from the
engine's checkpoint rows, so it takes a corrupt or hostile engine, not a program inside a
computer. `TimelineAxisTests` fails on `23764b5ad` in Debug and Release with signal 5. The crash
report says `Swift runtime failure: arithmetic overflow` in `closure #2 in
TimelineAxis.init(times:viewportWidth:)`, `OverviewTimelineView.swift:763`. The patch takes the
difference in `Double` when the `Int64` would overflow.

### Applying the patches

Each patch applies alone to `23764b5ad`, and the four apply together. Results:

| Tree | Result |
|---|---|
| 5e-2 alone | `swift build --build-tests -Xswiftc -warnings-as-errors` clean; `swift test` 289 tests pass, 3 known issues |
| 5e-3 alone | build clean; `swift test --filter SiloAppTests` 201 tests pass, 2 known issues |
| 5e-4 alone | build clean; `TimelineAxisTests` passes in Debug and Release |
| 5e-1 alone | `launch-traced-5e.sh` 25 of 25, `launch-traced-4d.sh` 28 of 28 |
| All four | both `-warnings-as-errors` builds, `SiloApp` included, with no warning; `swift test` twice: 295 tests pass, 3 known issues |
| All four and `4b37a5d5d` | the same, 296 tests; `swift test --sanitize=address` passes |

## Plan challenges

- **A record's memory is bounded by lines, not by bytes.** `RecordLog.capacity` keeps 10,000
  lines per computer, and the recorder writes lines of up to 1 MiB. Ten thousand lines of 32 KB
  hold 942 MB, and reading them peaks at 1.6 GB. At the recorder's limit, one computer could hold
  10 GB. Once reports and tool calls are written into the record, one program inside one computer
  could make the app run out of memory. I would bound each record by bytes too, say 64 MiB,
  dropping the oldest lines as the line cap does, and say so in the Record lens as it says a
  record is cut. That is a decision about what the app shows, so it is the owner's.
- **The first record read has no limit.** `silo_record_query` gathers every page, up to 65,536
  pages of 60 KB, into one buffer before Swift sees any of it. The app then keeps only the newest
  10,000 lines. With 200,000 lines, keeping those 10,000 costs 9 s of decoding off the main actor
  and 630 MB at the peak. The protocol's `RecordQuery` already has `after_seq`, and the C call sets
  it to null. I would expose it in `silo_record_query`, and have the app read the record's head
  first and ask only for the lines after `head - capacity`. This changes the client library's
  interface, which the engine's side owns.

## What was verified and what was not

Verified, on this Mac, on copies of `23764b5ad`: every row of the tables above, the patches alone
and together, `4b37a5d5d` with and without the patches, and the launcher reproducers before and
after.

Not verified:

- **Anything on screen.** The views were read, not driven: the repository's rule forbids
  in-process AppKit harnesses, and LCU needs the owner's approval at the Mac. The main-actor times
  are those of the code the views call. That code was run on the main actor in tests, not inside
  a window.
- **A click queued before a new history is drawn.** Some actions read the history at the click,
  not when their control was drawn: `WorkspaceSending.run` (`ComputerWorkspaceView.swift:1552`,
  whose comment says "the history the form was drawn in"), `lifecycleRow` (`:473`),
  `DeckComputerRow` (`MenuBarDeck.swift:350`), and Detach and Delete in the Secrets panel. The
  store shows a new history before SwiftUI draws again. A click AppKit had already queued could
  run the old control's closure then, pinned to the new history. The window is one turn of the
  run loop, and it was not shown. Reading the history in each view's body, as Jump To does, would
  close it. That is not done here: the repository asks for a fault to be shown first. To see it,
  drive `launch-traced.sh --engine mock` with LCU, rebuild the engine while holding the mouse on
  Start, and look for `store.action.sent` in the new history.
- **Text that is long in bytes but short on screen.** The Record lens clips a summary to 200 and
  600 characters. One letter with 5,461 combining accents is a single character, so it passes
  whole: 32 KB in one table cell. How long Core Text takes to draw it was not measured.
- **5E-3 beyond the letters swept.** The sweep covered 22 blocks of letters, 2,975 letters and
  5,143 variants of each, made from Python's case mappings and the four Unicode forms. A folding
  APFS makes that none of those produces would not be found. The patch refuses any letter newer
  than perl's Unicode, whatever APFS does with it.
- **Wave 2's H with hostile lines.** A line nested deeper than the depth limit is refused before
  decoding, which stops the whole record read: the known issue H. No program inside a computer
  can write such a line today.
- **Linux.** The Mac app runs only on macOS.

The scratch copy under `/tmp/silo-wave5e-app/` was deleted, with its build caches.
