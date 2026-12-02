# Mac app adversarial audit, 1 December 2026

## Executive verdict

The audit confirmed 4 bugs in `app/`, each with a failing reproducer. None lets a program inside a computer run anything on the Mac, read a secret's value or have the app send a call the owner did not ask for. Two of them make the app show something other than what the engine holds. The Swift side of the C interface, the secret's path through `SiloClient` and `SiloAppCore`, and the store's handling of reconnection, resync and a rebuilt engine held under everything I tried.

| Severity | Count | Bugs |
|---|---|---|
| Critical | 0 | |
| High | 0 | |
| Medium | 3 | A (record lines lost after the clock is set back), B (an unreadable answer is dropped without a word), C (a report shown as a gap) |
| Low | 1 | D (a host a browser reads as another address is shown as the link's host) |

### Fixed in the follow-up commit

| Bug | State | What changed |
|---|---|---|
| A | Not fixed | It needs `after_seq` on `silo_record_query`, a change to the C interface (Plan challenges). Its reproducer stays and is marked `withKnownIssue`: it fails the day the bug is gone, so the mark is removed then. |
| B | Fixed | `SiloStore.connectionFailed` no longer counts `decodingFailed` and `unsupportedVersion`: the read's state holds the failure, and the views show its text. |
| C | Fixed | `EpistemicClassifier.classify(recordLine:)` looks at who said the line before the kind it names. Overview's gap marks and the Record lens's "Lines missing from the record" now ask the classifier (two more places found while fixing, below). `EpistemicTests` states the recorder's rule. |
| D | Fixed | `LinkHost.plain(of:)` shows no host when the last label starts with a digit, unless the host is four decimal parts of 0 to 255 with no leading zero. |

After the fixes, `swift test` in `app/`: 154 tests in 26 suites passed, with 1 known issue (A). Run twice, same result.

- **Audited commit:** `4f4592326` (`main`, 1 December 2026), on the branch `audit/mac-app-security-races`.
- **Scope:** `app/` and the Swift side of `engine/include/silo_client.h`. `engine/src` was audited on 30 November ([`../2026-11-30-engine-adversarial-audit/`](../2026-11-30-engine-adversarial-audit/README.md)) and was read here only to settle what the app can receive.
- **Machine:** arm64 Mac, macOS 26.5, Swift 6.3.2, Zig 0.17.1.
- **Reading coverage:** all of `Sources/SiloClient`, `Sources/CSiloClient` and `Sources/SiloAppCore`. In `Sources/SiloApp`: `SecureSecretField.swift`, `SecretsPanel.swift`, the link rows of `OverviewContainerView.swift` and `MenuBarDeck.swift`, `OverviewHistoryView.swift`, and the parts of `ComputerWorkspaceView.swift` and `FlightRecorderView.swift` that send an action, copy, export or lay out a record line. The other views (`OverviewTimelineView.swift`, `CheckpointSpineView.swift`, `DiffPaneView.swift`, `NetworkLensView.swift`, `TrafficLensView.swift`, the design system) were searched for what they send, open and copy, not read whole.

### What was run

| Command, in `app/` | Result |
|---|---|
| `Scripts/build-engine-lib.sh safe` | built `libsilo_client.a`, `silo-engine`, `silo` |
| `(cd ../engine && zig build e2e-engine --prefix ../app/.zig-out)` | built `silo-e2e-engine` |
| `swift test`, tree of `4f4592326` | 149 tests in 25 suites passed |
| `swift test`, with the reproducers of this report | 154 tests in 26 suites: the 149 pass, the control test passes, the 4 reproducers fail with 17 issues |
| `swift test --filter AuditReproducerTests` | 4 of 5 fail, as quoted under each bug |

No test failed and then passed.

## Confirmed bugs

### Harness

The reproducers are in `app/Tests/SiloAppTests/AuditReproducerTests.swift`. Three things were added for them, none of which changes what the app does:

- `FakeEngine.clockSetBackAfterSeq`: the record line of every event after this number carries a time one hour earlier, as the recorder would write after the Mac's clock was set back.
- `FakeEngine.unreadableCheckpoints`: `checkpoints_list` fails with `SiloError.decodingFailed`, as `LiveSiloClient` fails when the library's JSON does not decode.
- The check that picks the host shown beside a link was a static function of a view, `OverviewAskRow.plainHost(of:)`, in the target `SiloApp`, which no test target can import. It is moved, unchanged, to `SiloAppCore` as `LinkHost.plain(of:)`.

### A. Medium: after the Mac's clock is set back, the app stops reading new lines of a record, then holds a record with a hole in it

**Where.** `app/Sources/SiloAppCore/SiloStore.swift:618-623` (`recordsNow`) and `app/Sources/SiloAppCore/LoadState.swift:167` (`RecordLog.lastTimeNs`).

**Root cause.** The store reads a record once in full, then only "the lines since the time of the last line held":

```swift
let held = full ? nil : recordState(computer)?.value
let query = RecordQuery(computer: computer, sinceNs: held?.lastTimeNs)
```

`lastTimeNs` is the time of the line with the highest number. The engine keeps a line when its time is at or after `since` (`engine/src/recorder/recorder.zig:792`, `if (t < since) continue`). The time of a line is the Mac's wall clock when the input was logged (`engine/src/loop/store.zig:303`, `wallNs()`), and a wall clock can go back: the owner changes it, or macOS corrects a clock that ran ahead. Every line written after that has a lower time than the one the store asks from, so the engine hands out none of them.

Two things follow.

1. Until the clock passes the old time again, the Record lens, Overview's activity and the cut of a receipt (`ReceiptCut`) miss every new line of that computer. Nothing says so: the read succeeded, `RecordLog.isTruncated` is false and `historyIsPartial` is false.
2. Once the clock has passed it, new lines are read again and merged after the old ones. The lines written in between are never asked for again. The record shown has a hole that is not a gap of the record, and it stays until the owner presses "Read the whole record again" or the engine starts a new history.

The same read is used for the engine's own record (`loadEngineRecord`).

This cannot be fixed from the app with the calls it has. `silo_record_query` takes times only; the engine's query already knows "only lines after this one" (`after_seq`, which `silo record query --after` uses), but the C function does not pass it. See Plan challenges.

**Reproducer.** `auditA_aRecordReadAfterTheClockWasSetBackHoldsEveryLine`: set up a computer, read its record, set the clock back, start the computer, read the record again.

```
✘ Test auditA_aRecordReadAfterTheClockWasSetBackHoldsEveryLine() recorded an issue at AuditReproducerTests.swift:46:9: Expectation failed: (inStore → [2, 3, 4, 5]) == (inEngine → [2, 3, 4, 5, 6, 7, 8, 9])
```

The store's read returned `true`, and the store holds four of the record's eight lines.

**Not verified** against a real engine with its clock set back. The rule on the engine's side was read in its code, not run.

### B. Medium: an answer the app cannot decode is dropped as if its connection had failed, and the view waits for ever

**Where.** `app/Sources/SiloAppCore/SiloStore.swift:514-530` (`outcomeIsUnknown`, `connectionFailed`) and `:557-571` (`auxRead`).

**Root cause.** For an action, an answer that does not decode leaves the outcome unknown, so `outcomeIsUnknown` counts `decodingFailed` and `unsupportedVersion`. `connectionFailed`, which reads use, is built from it:

```swift
nonisolated static func connectionFailed(_ error: SiloError) -> Bool {
    outcomeIsUnknown(error) || error.code == .handleClosed || error.code == .historyChanged
}
```

`auxRead` keeps a failure only when `!connectionFailed(e)`. So a read whose answer came back and could not be decoded is abandoned: no error is stored, `isLoading` goes back to false, and nothing replaces the connection, since nothing is wrong with it. The view finds no value, no error and a live connection, and shows its loading line ("Reading the checkpoints of this computer", "Reading the record") for as long as the engine answers the same way. `SiloError.decodingFailed` has a text for the owner ("Silo's engine sent an answer this app cannot read. Install the same release of both.") that no read ever shows.

Two cases reach it. An engine of another release that answers with a word this build does not know, such as a new `trigger` of a checkpoint. And one record line that does not decode, which fails the whole read of that record (`RecordLine.decodeLines` stops at the first): measured here, a number past the range of a `Double` (`"n":1e400`) and a string with half of a surrogate pair (`"\ud800"`) each do. The engine writes neither today.

**Reproducer.** `auditB_anAnswerThatCannotBeDecodedShowsAsTheReadsFailure`.

```
✘ Test auditB_anAnswerThatCannotBeDecodedShowsAsTheReadsFailure() recorded an issue at AuditReproducerTests.swift:61:9: Expectation failed: kept
✘ Test auditB_anAnswerThatCannotBeDecodedShowsAsTheReadsFailure() recorded an issue at AuditReproducerTests.swift:62:9: Expectation failed: (state?.error → nil) != nil
```

### C. Medium (latent): a report that names the kind `gap` is shown as a gap in the record

**Where.** `app/Sources/SiloAppCore/Epistemic.swift:68-72`.

**Root cause.** The app sorts a record line into fact, report or gap, and looks at the kind before it looks at who said it:

```swift
if line.kind == .gap { return .gap }
if line.is == .report || line.kind == .report || line.kind == agentSummaryOfOldRecords { return .report }
```

The recorder sorts the other way round (`engine/src/recorder/recorder.zig:721`): `if (is_report) return .report;`, and only then reads the kind. A line that `is` a report is something a program inside the computer told Silo, whatever kind it names. `silo record query --kind gap` leaves it out and `--kind report` returns it.

In the app, such a line gets the amber rail, the badge `RECORD GAP` and the VoiceOver prefix "Gap in the record", in upright text. A gap is the recorder's own statement that lines are missing. So a program inside could have the app say, in Silo's voice, that Silo lost part of the record, with whatever text it likes beside it. The Record lens also files it under "Gaps", not "Reports". This breaks `never-shown-as-a-fact` in its intent: the line is not shown as an unverified report.

Two views read the kind without the classifier, found while fixing:

- `OverviewGapIndex.gaps` (`app/Sources/SiloApp/Overview/OverviewContainerView.swift:91` at the audited commit) took every line of kind `gap` for the Timeline's gap marks and for the flag "a gap in the record" on a computer. A report of that kind flagged the computer.
- `WorkspaceRecordText.summary` (`app/Sources/SiloApp/Workspace/FlightRecorderView.swift:206`) wrote "Lines missing from the record" for a line of kind `gap` with no field, a report too.

Both are in the target `SiloApp`, which no test reaches, so neither has a reproducer of its own.

`EpistemicTests.recordLinesAreClassifiedByWhatTheRecorderSays` asserts the wrong rule (`if kind == "gap" { #expect(got == .gap) }`, for facts and reports alike), which is why the suite was green.

It is latent because the engine of MVP writes no report: every line it writes is a fact of source `engine_event`. It becomes reachable the day a program inside can write a report and choose its kind.

**Reproducer.** `auditC_aReportThatNamesTheKindGapIsShownAsAReport`.

```
✘ Test auditC_aReportThatNamesTheKindGapIsShownAsAReport() recorded an issue at AuditReproducerTests.swift:79:9: Expectation failed: (shown.kind → .gap) == .report
✘ Test auditC_aReportThatNamesTheKindGapIsShownAsAReport() recorded an issue at AuditReproducerTests.swift:80:9: Expectation failed: (shown.visual.badgeText → "RECORD GAP") == "UNVERIFIED REPORT"
✘ Test auditC_aReportThatNamesTheKindGapIsShownAsAReport() recorded an issue at AuditReproducerTests.swift:81:9: Expectation failed: (shown.visual → EpistemicVisualSpec(kind: SiloAppCore.EpistemicKind.gap, railStyle: SiloAppCore.RailStyle.amberGap, usesItalicText: false, badgeText: Optional("RECORD GAP"), accessibilityPrefix: "Gap in the record", isVerifiedFact: false)).usesItalicText → false
```

### D. Low: a host a browser reads as another address is shown as the host the link leads to

**Where.** `OverviewAskRow.plainHost(of:)`, `app/Sources/SiloApp/Overview/OverviewContainerView.swift:314` at the audited commit; `LinkHost.plain(of:)` in `app/Sources/SiloAppCore/LinkHost.swift` since the harness.

**Root cause.** When a program inside a computer asks to open a link, the row shows the link, and before it, in stronger type, the host it leads to, but only when the link "names it plainly". The check accepts any host made of ASCII letters, digits, dots and dashes. A browser reads some of those as an IPv4 address written another way: `http://2130706433/`, `http://0x7f.1/`, `http://127.1/` and `http://0177.0.0.1/` all open 127.0.0.1, and `http://192.168.1/` opens 192.168.0.1. The row shows `2130706433` or `0x7f.1` as the host. The engine lets these links through: `validUrl` (`engine/src/core/input.zig:322`) checks the scheme and that the text is printable ASCII, nothing about the host.

The engine's own check of a host a computer may reach refuses exactly these forms, for the same reason (`validHost`, `input.zig`: "so no form `inet_aton` reads as an address (hex `0x7f.0x1`, octal `0177.1`, or fewer parts) passes as a name"). The app's check lacks that rule.

It is low because the whole link is still shown beside the host, and because a program inside can as well ask for `http://127.0.0.1:8080/` written plainly. What the bug adds is a host label that hides that the link leads to the Mac itself or to the local network.

**Reproducer.** `auditD_aHostABrowserReadsAsAnotherAddressIsNotNamedPlainly`, 11 links, all fail. Three of them:

```
✘ Test auditD_aHostABrowserReadsAsAnotherAddressIsNotNamedPlainly(url:) recorded an issue with 1 argument url → "http://2130706433/callback" at AuditReproducerTests.swift:97:9: Expectation failed: (LinkHost.plain(of: url) → "2130706433") == nil
✘ Test auditD_aHostABrowserReadsAsAnotherAddressIsNotNamedPlainly(url:) recorded an issue with 1 argument url → "http://0x7f.1/" at AuditReproducerTests.swift:97:9: Expectation failed: (LinkHost.plain(of: url) → "0x7f.1") == nil
✘ Test auditD_aHostABrowserReadsAsAnotherAddressIsNotNamedPlainly(url:) recorded an issue with 1 argument url → "http://192.168.1/admin" at AuditReproducerTests.swift:97:9: Expectation failed: (LinkHost.plain(of: url) → "192.168.1") == nil
```

`linkHostsNamedPlainlyAreShownAndOthersAreNot` passes on the same tree: a user part, a backslash, a fragment holding `@`, punycode, a Cyrillic lookalike, a percent-encoded dot, an IPv6 address and every scheme but `http` and `https` already show no host.

## Blind spots in `app/Tests/`

- **The fake engine's clock never goes back.** `FakeEngine.recordLines` derives each line's time from its event number, so a line's time always grows with its number. Bug A needs the opposite.
- **The fake engine never answers with something that does not decode.** Its reads fail with engine codes only (`failEngineRecord` is `log_damaged`). Bug B needs `decodingFailed`.
- **`EpistemicTests` states the classifier's rule from the app's code, not from the recorder's.** No test holds `EpistemicClassifier` against `kindIndex`, and the one test of the pair "report, kind gap" asserts the bug.
- **The target `SiloApp` has no test target.** About 13,000 lines, and not only layout: until this audit, the host check of bug D; `SecretInputHandle`, which takes the secret out of the field and empties it; `WorkspaceRecordText` and `RecordPill.of`, which turn a record line into its text and its filter; `WorkspaceScoping`. Nothing checks that the secret field is empty after `takeSecretBytesAndClear()`, or that it never falls back to `stringValue`.
- **The fake engine numbers a computer's record lines by event number**, so they have holes, and its `record_head` is the same for every computer. The real record numbers each scope's lines 1, 2, 3. A check of "no line is missing" cannot be written against the fake as it is.
- **No test reads a large record.** Measured here: `RecordLine.decodeLines` takes 3.9 s for 50,000 lines of 1.1 kB (58 MB), on one worker thread.
- **No test puts hostile text through the views' strings**: a link, a host seen, a path of a diff, a field of a record line.

## Hardening recommendations, by priority

1. **Read a record by line number, not by time** (bug A). Pass the engine's `after_seq` through `silo_record_query`. See Plan challenges.
2. **Bound the first read of a record.** `recordsNow` asks for every line with no limit, the library copies the whole answer (`consumeBuffer`), and Swift decodes every line before `RecordLog` keeps the newest 10,000. A program inside adds lines by asking to open links. `limit` keeps the oldest lines, so the app has no way to ask for the newest; the engine would need "the last N lines".
3. **Do not let one unreadable line hide a record.** Decode line by line, and show a line that does not decode as a line the app could not read, with its number, beside the others.
4. **Move what decides out of the views** into `SiloAppCore`, where tests reach it, as was done for `LinkHost`: `SecretInputHandle`'s copy into `SecretBytes`, `WorkspaceRecordText`, `RecordPill.of`.
5. **Say so when a link leads to the Mac or the local network.** A link to `127.0.0.1`, `localhost` or a private address is shown like any other. The badge `localhost:<port>` is shown only for a one-shot callback.
6. **Reset what a row of the Secrets panel has picked when the history changes.** `SecretRowView` keeps `attachTo` and `envVar` in `@State`, and SwiftUI keeps that state for "secret 1" across a rebuilt engine, whose secret 1 and computer 2 are others. The panel already resets `confirmingDelete` there. What is sent is what is shown, so no call goes to a target the owner cannot see; the picked computer and the typed variable simply carry over.
7. **What AppKit keeps of a secret.** `SecretInputHandle.wipe` replaces the field editor's text storage, which frees the old buffer without zeroing it, and the fallback `field.stringValue as NSString` makes a `String` that cannot be wiped. The file's own comment says so. A secure field that writes each key into `SecretBytes` itself would close it.
8. **`ReceiptStrip.copy` writes the pasteboard before it checks that the span is still the one shown** (`ComputerWorkspaceView.swift:803-807`): a copy that ends after the owner moved to another receipt replaces the pasteboard without the "copied" mark.
9. **An operation that failed while events were skipped ends without a notice.** `resolvePending` removes a pending action whose operation is no longer running after a resync, with no outcome to show. The state shown is right; the owner is not told the action failed.
10. **`sessionLive` accepts a state with a lower event number in the same history**; `sessionResynced` refuses one. No path of the engine as built sends one.
11. **A number too large for 64 bits becomes a `Double`** in `JSONValue`, and is shown rounded (`1.2345678901234568e+29`), not as written.

## Plan challenges

### `mvp-api-v2`: `record.query` in C has no cursor by line number

The decision lists the inputs of `record.query` as `{ computer_id?, since?, until?, kinds[]?, is?, limit? }`, and `silo_record_query` takes those. The engine's query also takes `after_seq`, and `silo record query --after` uses it, so the command can page by line number and the app cannot.

The case: bug A. The app can ask only "since this time", and the time of a line is the Mac's wall clock, which goes back when the owner changes it or macOS corrects it. After that the app misses lines and nothing tells it.

What I would put in its place: one more input, `after_seq`, on `silo_record_query` (a `SiloOptU64`), named in the decision's table. The store then asks for the lines after the last number it holds, which is exact whatever the clock does. This changes the C function's signature, so it was not done here.

### `mac-app-language`: the app holds copies of two of the engine's rules

The decision says the app "holds no logic". Two rules of the engine are written a second time in Swift:

- `EpistemicClassifier.classify(recordLine:)` is the recorder's `kindIndex`.
- `ReceiptCut` is the server's `receiptAcross` (`engine/src/loop/server.zig`), as its own comment says.

The case: bug C. The Swift copy of the first rule differed from the engine's, and nothing compared them.

I do not challenge the decision; this is where the code does not keep it. What would keep it: the engine says each line's kind index in what it hands out, or a test that runs both rules on the same lines; and a receipt comes with the line numbers that bound it in each record, so the app cuts nothing itself.

## What was verified, and what was not

**Verified, by reading and by the tests named:**

- **Buffers.** Every `SiloBuf` and every status message is copied and freed once, on success and on failure (`read`, `mutate`, `follow`, `checkStatus`, `freeBuffer`); `refusedFrees` stays 0 in the existing suite. No call into the library runs on Swift's cooperative pool or on the main thread: all go through `clientIO`.
- **Handles.** `close()`, `deinit`, `shutdown()` and a call under way: one close per handle, and `shutdown()` waits for calls and closes (`FFIRegressionTests`, read against the code).
- **JSON.** A zero byte, a first byte that is not ASCII and nesting past 64 are refused before `JSONDecoder` sees them. A repeated key (`"is":"report"` then `"is":"fact"`) keeps the first, measured here, and the fields every line carries come first in a line.
- **The secret in `SiloClient` and `SiloAppCore`.** From `SecretBytes` to `silo_secrets_add` it is one allocation, wiped on every way out of `perform` and `secretsAdd` (not live, handle closed, library stopped, call refused, call failed). It is in no `String`, no pending action, no notice and no error text: a notice shows `SiloErrorCode.userMessage`, never the library's message.
- **Links.** The app opens no URL: `NSWorkspace` is not used anywhere in `app/`. The engine opens a link once the owner approved it, and takes only `http://` and `https://` in printable ASCII (`validUrl`). In the app the link is `Text(verbatim:)`, and every other engine string reaches SwiftUI as a `String`, not as Markdown.
- **A rebuilt engine.** `perform` and every read use the handle of the connection they started on, which the library pins to its history; `performRevert` checks the history; `wipeHistory` returns to Overview and drops every scope; the link rows and the delete confirmation of a secret reset when the history changes.
- **Export.** The path comes from `NSSavePanel`; `ExportPath.resolve` refuses a relative path, `..`, a missing folder and a file that is a link, and the engine checks the path again when it writes.
- **History.** Only facts of source `engine_event` in the history shown offer a revert; lines of earlier forms offer none.

**Not verified:**

- Anything on screen. No view was run, so the secret field's behaviour in AppKit (what the field editor holds, undo, accessibility, autofill, the pasteboard after a paste) is read from the code and from AppKit's documented behaviour, not observed.
- Bug A against a real engine with its clock set back.
- The views not read whole, listed under Reading coverage.
- `app/Scripts/bundle-app.sh` and the built app bundle: signing, entitlements and the hardened runtime.
- How long a view freezes on a very long line or a very large diff. Only the decoding of record lines was measured.
