# The Mac app's audit fixes on the impossible-states branch, 2 December 2026

## Verdict

The branch `fix/mac-app-hardening-v2` is `feat/app-impossible-states-final` (`bcbdd258f`) with
three commits of fixes and this note. It carries every fix of the Mac app audits of 1 and
2 December that still applied to `bcbdd258f`. Each fix comes with a test that fails on
`bcbdd258f`, or with a probe that fails there when the fault is in a script or in time spent.
One finding already held on `bcbdd258f`, and its test passes there unchanged.

Three findings are not fixed in the app:

- **A**, a record read by time after the Mac's clock went back. The fix is in the engine's client
  library, and `main` has taken it since (`703702830`).
- **H**, one unreadable line stops a computer's whole record. How the app shows an unreadable line
  is the owner's decision.
- **W3-2**, `close()` does not wake a snapshot whose follower is still connecting. The fix is in
  the engine's client library on `chore/unify-engine-hardening` (`d06b90227`). Its test is
  [`w3-2-test-for-engine-v2.patch`](w3-2-test-for-engine-v2.patch), and passes there. `main` has
  taken the fix since (`d47c38118`), and the test is in `app/Tests`.

`app/Tests` holds no `withKnownIssue`, and no test is skipped. No type, invariant or test of
`bcbdd258f` was weakened: [What changed in `bcbdd258f`'s own code](#what-changed-in-bcbdd258fs-own-code)
lists every place this branch touches.

| Commit | What |
|---|---|
| `4a7e7641b` | `launch-traced.sh` and `AppTracer` with the fixes of Waves 4B, 4D and 5E (5E-1 to 5E-3), and `csilo_client.h` reading the header built with the archive (W3-3) |
| `8210a43c9` | Track 2, Wave 2A, Wave 3C, W3-1, 4D-6 and 4D-7 in the store and the views, the reproducers, and the live FFI, own-memory and end-to-end tests of Wave 3F |
| `f3d9dd5ce` | 5E-4 to 5E-6: History built off the main actor, record reads that compare only the lines they bring, and the timeline's axis on times centuries apart |
| this note | This report, the W3-2 test as a patch, and the three launcher probes in `repro/` |

The audit reports stay on their branches. They are listed with each wave below.

## Every finding against `bcbdd258f`

"Reproduces" means that the test or probe in the last column fails on `bcbdd258f`'s code, with
the result shown.

### Track 2

Report `research/2026-12-01-mac-app-adversarial-audit/`, on `audit/mac-app-security-races`.

| # | Fault | On `bcbdd258f` | On this branch | Shown by |
|---|---|---|---|---|
| A | An incremental read of a computer's record asks for the lines since the last line's time. After the Mac's clock steps back, new lines carry earlier times, and the read skips them | Reproduces: the store holds lines 2 to 5, the engine 2 to 9 | Not fixed. The read has to ask for the lines after the last seq held, and `silo_record_query` on `bcbdd258f` takes only a time. `main` has taken that change since (`703702830`) | `aRecordReadGoesOnAfterTheLastLineHeldWhateverItsTime`, on `main` |
| B | An answer the app cannot decode is taken for a lost connection | Holds: `readLostItsConnection` keeps a decoding failure as the read's own | Unchanged | `auditB_anAnswerThatCannotBeDecodedShowsAsTheReadsFailure`, which passes on `bcbdd258f` too |
| C | A report line whose kind is `gap` counts as a gap | Reproduces: classified `.gap` | `EpistemicClassifier` checks for a report before a gap. Overview's gap marks and the record's summary use it | `auditC_aReportThatNamesTheKindGapIsShownAsAReport`, `recordLinesAreClassifiedByWhatTheRecorderSays` |
| D | A link's host written as a number is shown as a name: `2130706433`, `0x7f.1` and `127.1` are all 127.0.0.1 | Reproduces: all three named | `LinkHost.plain(of:)` names a host only when a browser can read it one way | `linkHostsNamedPlainlyAreShownAndOthersAreNot`, `linkHostCounterAudit` |

### Wave 2A

Report on `audit/mac-app-wave2-deep-audit`.

| # | Fault | On `bcbdd258f` | On this branch | Shown by |
|---|---|---|---|---|
| E | When the whole state is read again, the host lists read before it stay | Reproduces: the hosts stay `["api.example.com"]` | `commitWhole` reads every held host list again. The Network lens counts a host as allowed only from the engine's row | `wave2E_aHostListReadBeforeTheStateWasReadAgainIsReadAgain` |
| F | A receipt shown in one history is exported from the next | Reproduces: the export holds `# Receipt 1` of the new history | `exportReceipt` and `exportReceiptBetween` take the history the receipt was shown in, and refuse another | `wave2F_aReceiptShownInAHistoryBeforeIsNotExported` |
| G | A report line whose kind is `gap` is tagged "Gap" | Reproduces | `RecordLineTag.of`, used by the Traffic lens and the record's rows | `wave2G_aReportThatNamesTheKindGapIsNotTaggedGap` |
| H | A line the app cannot decode makes the whole read of a computer's record fail | Reproduces: the store keeps lines 2 to 5, while lines 2 to 5 and 7 to 13 can be read | Not fixed: see [H](#h-one-unreadable-line). What does hold is tested: the read's error is kept, History says it is partial, the lines held stay, and the connection stays live | `wave2H_aRecordWithAnUnreadableLineShowsTheFailureAndHistorySaysItIsPartial` |

### Wave 3C

Commit `4b37a5d5d`.

| # | Fault | On `bcbdd258f` | On this branch | Shown by |
|---|---|---|---|---|
| 3C | A receipt across a fork made at an older checkpoint, which its source inherited, is cut at the wrong checkpoint | Reproduces: 2 issues, at `ReceiptCutTests.swift:221` and `:227` | `4b37a5d5d`'s change to `ReceiptCut` | `aForkAtAnOlderInheritedCheckpointIsCutAsTheEngineCutsIt` |

### Wave 3F

Report on `audit/swift-ffi-bundle-wave3`.

| # | Fault | On `bcbdd258f` | On this branch | Shown by |
|---|---|---|---|---|
| W3-1 | An action asked in one history is sent in the next. A rebuilt engine numbers from 1 again, so the same number names another computer, link or secret | Reproduces: without the history, the end-to-end test sends the approval of a link the owner never saw (5 issues) | `SiloStore.perform(_:history:)` refuses an action that names a number once the store shows another history (`UserAction.namesByNumber`). Every view passes the history it drew the action in | `wave3_1_anActionAskedInAHistoryBeforeIsNotSentInTheNextOne`, the five tests of `HistoryPinningTests` |
| W3-2 | `close()` does not wake a snapshot whose follower is still connecting | Reproduces: the snapshot returns 29.8 s after the close | Not fixed in the app: see [W3-2](#w3-2-the-engines-fix) | `aCloseWakesASnapshotWhoseFollowerIsConnecting`, from `w3-2-test-for-engine-v2.patch` |
| W3-3 | `csilo_client.h` included the engine's source header, not the header built with the archive the app links | Reproduces: an `#error` added to `engine/include/silo_client.h` stops the app's build (exit 1) | It includes `app/.zig-out/include/silo_client.h` | The same `#error`: the build passes (exit 0). Checked by hand; the header was restored |

Wave 3F's live FFI, own-memory and end-to-end tests are added too (`Wave3FFIAuditTests`,
`Wave3E2ETests`, `SiloTestSupport/OwnMemory.swift`). The FFI tests among them already pass on
`bcbdd258f`.

### Wave 4B

Report `research/2026-12-01-apptracer-and-liquid-glass-audit/`, on
`audit/apptracer-liquid-glass-security`.

| # | Fault | On `bcbdd258f` | On this branch | Shown by |
|---|---|---|---|---|
| L1 to L4 | `launch-traced.sh` let `--data` reach the owner's data folder before the folder existed or through a path written another way. It took a `--trace` word `AppTracer` does not read, and measured `$ATELIER_TMP` in characters, not bytes | Reproduces: `repro/launch-traced-4b.sh` passes 3 of 14 checks | The script of `fix/mac-app-unified-hardening` | `repro/launch-traced-4b.sh`: 14 of 14 |
| T1 | The trace file could be a hard link to another file | Reproduces: a symbolic link is refused, a hard link is not (2 issues) | `openFileIfNeeded()` also requires `st_nlink == 1` | `aHardLinkIsRefusedAndTheFileItNamesLeftAlone` |
| T2 | Punctuation in a field's name hid a secret's name from the redaction: `api:key`, `pass/word` | Reproduces: 8 issues | `TraceRedaction.normalized` keeps only letters and digits | `namesAreComparedWithoutAnyPunctuation` |

### Wave 4D

Report `research/2026-12-01-mac-app-unified-hardening-and-counter-4b/`, on
`fix/mac-app-unified-hardening`.

| # | Fault | On `bcbdd258f` | On this branch | Shown by |
|---|---|---|---|---|
| 4D-1 | `--data` given as a symbolic link to the owner's absent data passed the launcher's guard | Reproduces | The script refuses a `--data` that is a link to nothing | `repro/launch-traced-4d.sh` case 1 |
| 4D-2 | `--data` naming the owner's data in another case or Unicode form passed the guard (`ÉTÉ` and `été`). APFS reads both as one name | Reproduces | `within()` compares names as APFS does, in lowercase and NFD | case 6 |
| 4D-3 | `--trace-file` inside the owner's data was taken | Reproduces | Refused, with or without `--live-data` | case 7 |
| 4D-4 | With `$HOME` set to another folder, only that folder's `Silo` was guarded | Reproduces | The guard also covers the real home's `Library/Application Support/Silo` | case 9 |
| 4D-5 | A secret's name in lookalike letters passed the redaction (`ｐａｓｓｗｏｒｄ`, `pаssword` with a Cyrillic `а`), and `bearer` was not a secret name | Reproduces: 8 issues | `TraceRedaction.normalized` folds to NFKC, and redacts a name with a letter still outside ASCII. `bearer` is a secret name | `namesInLookalikeLettersAndBearerNamesAreRedacted` |
| 4D-6 | The Secrets panel's Attach form kept its picked computer across a new history. Attach then sent the secret to the computer with that number in the new history | Reproduces, by reading: `SecretRowView` holds the computer's number alone, and `bcbdd258f`'s store sends in any history | `HistoryPick` keeps a pick with the history it was made in. Read in any other history, it is no pick | `aPickIsReadOnlyInTheHistoryItWasMadeIn`, `everyViewPassesTheHistoryItWasDrawnIn` |
| 4D-7 | The Overview timeline kept a picked checkpoint, with its Fork or Restore card, across a new history. Fork or Restore then acted on another computer | Reproduces, by reading: `TimelineBody` holds the pick alone | The timeline's pick and receipt pick are `HistoryPick`s. The card is made for the history its pick was read in, and sends in that history only | `aTimelinePickOfTheHistoryBeforeIsNoPick`, `everyViewPassesTheHistoryItWasDrawnIn` |

On `bcbdd258f`'s script, `repro/launch-traced-4d.sh` prints 7 PASS lines and 22 FAIL lines. On
this branch it passes 28 of 28.

### Wave 5E

Report `research/2026-12-01-mac-app-wave5-counter-and-dos-audit/`, on
`research/mac-app-wave5e-audit`.

| # | Fault | On `bcbdd258f` | On this branch | Shown by |
|---|---|---|---|---|
| 5E-1 | The launcher took a `--data` folder whose `run` or `run/engine.sock` is a link. With `--engine none`, the app connects to the socket the link names, the owner's included | Reproduces | Refused | `repro/launch-traced-5e.sh` |
| 5E-2 | With `$ATELIER_TMP` inside the owner's data, the run's folder, data and trace were made there | Reproduces | Refused | `repro/launch-traced-5e.sh` |
| 5E-3 | Perl 5.34 folds case with Unicode 13. APFS also folds five pairs of Unicode 14 (`Ⱟ` and `ⱟ`), so `--data` in the other case passed the guard | Reproduces | A letter newer than perl's Unicode counts as the owner's | `repro/launch-traced-5e.sh` |
| 5E-4 | History was built again on the main actor after every change of the state and every record read, walking every event of every record | Reproduces: with four records of 10,000 events, asking for a build held the main actor 70.4 ms of a 70.4 ms build | History is built in a `@concurrent` function from inputs copied on the main actor, one build at a time. A build lands only in the history it was asked in. `stop()` waits for it, and a record read returns once History holds its lines | `historyIsBuiltOffTheMainActor`: 0.01 ms of 53 ms. With ten records of 5,000 events, the longest wait of the main actor on one new event fell from 75 to 77 ms to 3 to 4 ms (Debug) |
| 5E-5 | Each record read compared every line held, one byte at a time. So did the Record lens's table, on the main actor | Reproduces: with 10,000 lines of about 4 KB (Debug), a whole-log compare took 1.516 s and the table's 1.540 s | `RecordLog.merge` says whether the lines changed, comparing only the lines a read brings. A whole read and the table compare with `memcmp` | Same probe: 0.0065 s and 0.0058 s. `RecordBytesTests` hold the meaning of a change |
| 5E-6 | The timeline's axis subtracted two checkpoint times as `Int64`. Two times more than 292 years apart trap | Reproduces: the test process stops on signal 5 | The difference is taken in `Double` when it does not fit an `Int64` | `timesFurtherApartThanAnInt64HoldsArePlaced` |

On `bcbdd258f`'s script, `repro/launch-traced-5e.sh` prints 8 PASS lines and 18 FAIL lines. On
this branch it passes 25 of 25.

## The findings not fixed in the app

### A: a record read by time

The engine's protocol already has `after_seq` in `RecordQuery`. On `bcbdd258f`,
`silo_record_query` does not take it, and neither does `chore/unify-engine-hardening`. `main`
has since added it (`703702830`, from `fix/record-query-after-seq`): the store asks for the lines
after the last seq held, and `aRecordReadGoesOnAfterTheLastLineHeldWhateverItsTime` covers it.
Once this branch is on `main`, A is fixed. Nothing more is needed here.

### H: one unreadable line

`RecordLine.decodeLines` fails at the first line it cannot read, so one such line stops the whole
read of a computer's record. The test makes the read fail as a line holding the number `1e400`
does, since Swift cannot represent that number.

How to show it is the owner's decision. I would decode each line on its own, keep the lines after
the bad one, and mark the bad line in the Record lens as one the app could not read. History would
then say it is partial, as it does now.

### W3-2: the engine's fix

The test is `aCloseWakesASnapshotWhoseFollowerIsConnecting` in `FFI.Wave3`. A hostile engine
answers the client's own connection and takes the follower's without answering it. The test
closes the client 0.2 s after the follower connects, and expects the snapshot to return within
1 s.

| Tree | Result |
|---|---|
| This branch, with the patch | Fails: the snapshot returns 29.8 s after the close |
| This branch merged with `d06b90227`, with the patch | Passes: the whole test, its own 0.2 s wait included, takes 0.231 s. All 354 tests in 62 suites pass, no `withKnownIssue`, and `swift_tests_verdict` passes |
| `main` at `d47c38118`, which holds the fix, with the test in `app/Tests` | Passes: the whole test takes 0.231 s, in each of two runs. All 396 tests in 69 suites pass, no `withKnownIssue`, and `swift_tests_verdict` passes |

## What changed in `bcbdd258f`'s own code

The impossible-states types keep their cases and their checks. `SessionPhase`, `LoadState` and
`ReadNumber`, `ActionSend` and `SendToken`, the receipt copy's rounds, `FollowResult` and
`HistoryRevertAction` are unchanged. What this branch changes in the code they live in:

- `SiloStore.perform` takes the history the action was asked in, and defaults to none.
  `performRevert` keeps its own check and passes its history on.
- `ActionSend.run` reads the history shown when the form sends. The enum and its transitions are
  unchanged.
- `RecordLog.merge` returns whether the lines changed. A whole read still compares every line, as
  on `bcbdd258f`.
- History is built off the main actor (5E-4). `Harness.converge` also waits for History, so every
  test of `bcbdd258f` that reads History after converging reads it built.
- One test of `bcbdd258f` changed what it expects: `recordLinesAreClassifiedByWhatTheRecorderSays`
  expected a report line whose kind is `gap` to be a gap. That is fault C. It now expects a
  report.

Every other test of `bcbdd258f` is unchanged and passes.

## A flaky run, found and fixed

The first full run on `f3d9dd5ce`'s code, before the fix, failed. Six tests in other suites
timed out on their first sync after 5 s. The next run passed on the same tree.

The cause was `historyIsBuiltOffTheMainActor`. It decoded its 40,000 record lines on the main
actor, which every test of the app shares. `typingASecretLeavesNoKeyCountTimingOrModifier`, which
took 0.6 s in the full run before, took 3.6 to 5.5 s. The test now decodes its lines off the main
actor, and the same test takes 0.46 to 0.63 s again. Every run since has passed: five plain runs and one under AddressSanitizer.

## Verification

All on this Mac (arm64, macOS 26.5), in `app/`, on `f3d9dd5ce`'s code.

| Command | Result |
|---|---|
| `Scripts/build-engine-lib.sh safe`, `(cd ../engine && zig build e2e-engine --prefix ../app/.zig-out)` | built |
| `swift build --build-tests -Xswiftc -warnings-as-errors`, `swift build --product SiloApp -Xswiftc -warnings-as-errors` | no warning, no error |
| `swift test --skip-build`, run 1 | 353 tests in 62 suites pass, end-to-end and live engine suites included. `swift_tests_verdict` of `tools/ci/check.sh` passes |
| `swift test --skip-build`, run 2 | The same |
| `swift test --sanitize=address --skip noCopyOfASecret` | 351 tests in 62 suites pass, no AddressSanitizer report, and the verdict passes |
| `Scripts/bundle-app.sh debug`, `codesign --verify .build/Silo.app` | made, and the signature is valid |
| `repro/launch-traced-4b.sh`, `-4d.sh`, `-5e.sh` on this branch's script | 14 of 14, 28 of 28, 25 of 25 |
| The W3-2 patch, and the branch merged with `d06b90227` | See [W3-2](#w3-2-the-engines-fix) |

The run under AddressSanitizer leaves out the two tests that search the process's memory for a
secret's bytes (`noCopyOfASecretIsLeftInTheProcess`, `noCopyOfASecretIsLeftAfterTheStoreSendsIt`).
A sanitizer's shadow memory makes that search too slow, so both are disabled under one, and a
disabled test counts as skipped in the verdict. Both run in the plain runs.

The three scripts in `repro/` are copied unchanged from the reports of Waves 4B, 4D and 5E. Each
runs a copy of `launch-traced.sh` beside a stand-in app that only sleeps, so nothing real is
started or written. Give it the script to check:
`research/2026-12-02-mac-app-hardening-v2/repro/launch-traced-4d.sh app/Scripts/launch-traced.sh`.

## Putting this branch on `main`

This branch is built on `bcbdd258f`, as asked. `main` (`87c684e59` today) does not hold
`bcbdd258f` itself. It holds a rebased copy (`cbc95c60e`) with the same `app/` tree. So a plain
merge into `main` goes back to an older common commit, and conflicts in eight files.

Replaying the branch onto `main` works better:
`git rebase --onto main bcbdd258f fix/mac-app-hardening-v2`. Tried with
`git merge-tree --merge-base bcbdd258f main fix/mac-app-hardening-v2`, it conflicts in two
places:

- **`TrafficLensView.swift`, the row's tag.** Keep `main`'s `EpistemicRail(kind:alert:)` and this
  branch's `Text(RecordLineTag.of(row.line))`. `main`'s `WorkspaceRecordText.tag` still tags a
  report line of kind `gap` "Gap", which is fault G.
- **`FakeEngine.swift`, `recordQuery`.** Keep `main`'s `afterSeq` filter and its `recordAnswers`
  log, and add this branch's `unreadableRecordLineAt` check after them.

## Not verified

- **Anything on screen.** The views were read and their calls tested, not driven. 4D-6, 4D-7 and
  the views' part of W3-1 rest on `HistoryPick`'s tests, on the store's tests, and on a test that
  reads every call of `perform` and of the receipt exports in `SiloAppUI`. To see 4D-6 with LCU:
  start `app/Scripts/launch-traced.sh --engine mock`, set up two computers and add a secret, pick
  the second computer in the secret's Attach form, then rebuild the mock engine with two computers
  and a secret. Before the fix, Attach sent `attachSecret` to the new second computer
  (`store.action.sent` in the trace). After it, the pick is gone.
- **A click queued before a new history is drawn.** A form reads the history when it sends, not
  when it was drawn. The store shows a new history before SwiftUI draws again, so a click AppKit
  had already queued could run the old control's action in the new history. The window is one
  turn of the run loop, and it was not shown. Wave 5E's report notes the same window.
- **Main-actor times inside a window.** They were measured on the code the views call, run on the
  main actor in tests.
