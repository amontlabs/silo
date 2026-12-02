# Mac app deep audit, wave 2, 1 December 2026

## Executive verdict

This is the second pass over `app/`, after [`../2026-12-01-mac-app-adversarial-audit/`](../2026-12-01-mac-app-adversarial-audit/README.md)
(Track 2) and `research/2026-12-01-plan-and-threat-model-audit/` (Track 8, on the branch
`audit/plan-threat-model`). It does not repeat their findings.

Track 2's fixes hold for what they fix. No form of a link tried here makes `LinkHost.plain(of:)`
name a host the browser does not open. Two of the fixes leave a case open:

- **B** shows a failed read, but on a record already held, one line the app cannot decode stops
  that record for good (H).
- **C** fixed the classifier and two views. The record's tag column still says "Gap" for a report
  (G).

The audit confirmed 4 new bugs, each with a reproducer. None lets a program inside a computer
run anything on the Mac or read a secret's value. Two of them make the app show or act on
something other than what the engine holds now.

| Severity | Count | Bugs |
|---|---|---|
| Critical | 0 | |
| High | 0 | |
| Medium | 2 | F (a receipt saved after the engine was rebuilt is another receipt), H (latent: one unreadable line stops a computer's record for good) |
| Low | 2 | E (the Network lens shows an old read as the hosts allowed now), G (latent: a report is tagged "Gap") |

### Fixed in the follow-up commit

| Bug | State | What changed |
|---|---|---|
| E | Fixed | `commitWhole` reads the hosts again for each computer whose hosts were read, as the store already did after an event that changes them. The Network lens takes the allowed hosts, and the filter of "Seen and denied", from the state shown; the hosts read gives only the hosts seen and denied. The form that allows a host checks the state shown for it. |
| F | Fixed | `exportReceipt` and `exportReceiptBetween` refuse with `otherHistory` when the `history` given is not the one shown. The strip's Copy and Export buttons pass the history the strip was drawn in, so a Save panel that closes after the engine was rebuilt, or a click that lands before the strip is drawn again, is refused with a notice. A caller that passes none exports from the history shown, as before. |
| G | Fixed | `RecordLineTag.of` gives "Gap" to a line of kind `gap` only when the classifier says it is the recorder's gap. A report is tagged "Report". |
| H | Not fixed | It needs a decision on how the app shows a line it cannot read (Plan challenges), and is bounded by Track 2's `after_seq`. Its reproducer stays, marked `withKnownIssue`: it fails the day the bug is gone, so the mark is removed then. |

After the fixes, `swift test` in `app/`: 159 tests in 27 suites passed, with 2 known issues (A and
H). Run twice, same result. `swift build --product SiloApp` builds the views changed.

Track 8's point on `never-shown-as-a-fact` is right about the app: it trusts a line's `is` and
never reads its source. The engine trusts `is` in the same places, so the app agrees with
`silo record query`. The fix belongs where lines are written (Plan challenges).

- **Audited commit:** `011377f7a`, the tip of `audit/mac-app-security-races` (Track 2's fixes on
  `4f4592326`), on the branch `audit/mac-app-wave2-deep-audit`.
- **Scope:** `app/`. `engine/src` was read only to settle what the app can receive.
- **Machine:** arm64 Mac, macOS 26.5, Swift 6.3.2, Zig 0.17.1.
- **Reading coverage:** every file of `Sources/SiloAppCore`, and in `Sources/SiloApp`:
  `OverviewTimelineView`, `ComputerWorkspaceView`, `FlightRecorderView`,
  `OverviewContainerView`, `SecureSecretField`, `SecretsPanel`, `DiffPaneView`, `NetworkLensView`,
  `TrafficLensView`, `MenuBarDeck`'s link and computer rows, `ToastOverlay` and `CodeSyntax`, in
  full. `CheckpointSpineView`, `RootShellView`, `Controls`, `JumpToPalette`, `PeerTabs`,
  `EpistemicRail` and `NewComputerPanel` were searched for what they send, open, copy and show
  from the engine, and their action code read. The timeline's drawing code was not read line by
  line.

### What was run

| Command, in `app/` | Result |
|---|---|
| `Scripts/build-engine-lib.sh safe` | built `libsilo_client.a`, `silo-engine`, `silo` |
| `(cd ../engine && zig build e2e-engine --prefix ../app/.zig-out)` | built `silo-e2e-engine` |
| `swift test --filter Wave2AuditReproducerTests` | E, F and G fail with 5 issues; H passes with its known issue; the control test passes |
| `swift test` | 159 tests in 27 suites: the 154 of `011377f7a` pass, E, F and G fail, A (Track 2) and H are known issues |
| `swift test`, after the fixes, twice | 159 tests in 27 suites passed, with 2 known issues (A and H), both runs |

No test failed and then passed.

## Counter-audit of Track 2's fixes

### B: an unreadable answer shows as the read's failure

It holds for the first read of anything, and for every read but a record's. A record is read
again by time, from the last line held (Track 2's bug A), so a line that does not decode is in
every later read. See H.

### C: a report is never shown as a gap

`EpistemicClassifier.classify(recordLine:)` now reads who said a line before its kind, as the
recorder does. Every view that sorts lines was checked:

| Place | Reads | Holds |
|---|---|---|
| `PresentedRecordLine`, the rails, badges and VoiceOver prefixes | the classifier | yes |
| `RecordPill.of` (the record's pills) | the classifier first | yes |
| `OverviewGapIndex`, `WorkspaceScoping.span`'s gap count, `WorkspaceRecordText.summary` | the classifier | yes |
| `RecorderRowView.isGap` (the amber wash) | the classifier | yes |
| `HostTally.of` (hosts reached) | `is == .fact` | yes: a report is left out of the tally, never counted as a fact |
| `WorkspaceRecordText.tag`, the tag column of the Record and Traffic lenses and their VoiceOver labels | the kind only | **no**: G |
| `isAlert` (the crimson rail) | `is` for engine events, then `denied` and `status` fields | yes: the rail of a report stays dotted, and only its color turns |

### D: a host a browser reads as another address is not named plainly

Every form below was put through `LinkHost.plain(of:)` (`linkHostCounterAudit`, which passes).
None names a host the browser does not open.

| Form | Example | Shown |
|---|---|---|
| IPv6, IPv4 in IPv6, a zone | `http://[::ffff:127.0.0.1]/`, `http://[0:0:0:0:0:ffff:7f00:1]/`, `http://[fe80::1%25en0]/` | nothing |
| A user part, with a port or `%40` | `https://github.com@127.0.0.1/`, `https://github.com:443@evil.example/`, `https://github.com%40127.0.0.1/` | nothing |
| A root dot after an address | `http://127.0.0.1./` | nothing |
| A last label a browser reads as a number | `http://1e1/`, `http://127.0.0.0x1/`, `http://example.123/`, `http://1.2.3.04/` | nothing |
| No host for `URLComponents`, one for a browser | `http:github.com`, `http:/github.com/`, `http:///github.com/` | nothing |
| A name under another, a path, a root dot after a name | `http://github.com.evil.example/`, `http://evil.example/github.com`, `http://localhost./` | `github.com.evil.example`, `evil.example`, `localhost.`: the host opened |

One more case was found and is not reachable. `URLComponents` maps fullwidth and compatibility
letters to ASCII: `http://ｇithub.com/` shows `github.com`. A browser maps them the same way, so
the host shown is the host opened. The engine refuses every URL that is not printable ASCII
(`engine/src/core/input.zig:322-334`).

## Confirmed bugs

### Harness

The reproducers are in `app/Tests/SiloAppTests/Wave2AuditReproducerTests.swift`. Three things
were added for them, none of which changes what the app does:

- `FakeEngine.unreadableRecordLineAt`: a read of a computer's record that holds the line of this
  event fails whole with `decodingFailed`, as `RecordLine.decodeLines` fails at the first line it
  cannot read.
- `SiloStore.exportReceipt` and `exportReceiptBetween` take `history:`, the history the receipt
  was shown in. At this commit nothing reads it.
- The tag of a record line was `WorkspaceRecordText.tag`, in the target `SiloApp`, which no test
  target can import. It is moved, unchanged, to `SiloAppCore` as `RecordLineTag.of`.

### E. Low: the Network lens shows as "now" a list of allowed hosts the engine no longer has

**Where.** `app/Sources/SiloApp/Workspace/NetworkLensView.swift:183-184` and `:276-277`, and
`app/Sources/SiloAppCore/SiloStore.swift:226-243` (`commitWhole`), at `011377f7a`.

**Root cause.** The lens's second part is headed "Current computer boundary", with the badge
"Now" and the help "As the engine has it now, whatever span is shown". Its allowed hosts come from
the store's read of `network.list_hosts` when there is one, and from the state shown only when
there is none:

```swift
let allowed = lists?.value?.allowed ?? computer.hosts
```

The engine answers that read with the computer's `hosts` (`engine/src/loop/server.zig:936`),
the same list the state shown holds. So the read is a copy of the state at the time it was made.
The store makes it again after an event that changes the hosts (`SiloStore.swift:884-885`). When
the state is read whole again, after a reconnection or a resync, the events in between are never
delivered, and the store does not make the read again: `commitWhole` reads the checkpoints and
records again, not the hosts. So a host revoked while the app was reconnecting, or while its
follower was behind (by the `silo` command, for instance), stays in the store's read.

The lens reads the hosts itself when it appears and on each new connection. Until that read
returns, it lists as allowed now a host the engine revoked, with a Revoke button, or leaves out one
it allowed, and "Seen and denied" filters its rows by the same old list. A read that fails keeps
the old list, with no word in "Allowed hosts". It is low because the lens's own read usually ends
it at once. It breaks `app-shows-only-real-states` in the one place that names itself the engine's
state now, while the state shown holds the right list.

**Reproducer.** `wave2E_aHostListReadBeforeTheStateWasReadAgainIsReadAgain`: allow a host, read
the hosts, revoke it in the engine past the follower's ring, wait for the store to show the
state read again.

```
✘ Test wave2E_aHostListReadBeforeTheStateWasReadAgainIsReadAgain() recorded an issue at Wave2AuditReproducerTests.swift:66:9: Expectation failed: (h.store.hostsByComputer[c]?.value?.allowed → ["api.example.com"]) == []
```

The state shown holds no host; the store's read, which the lens shows first, holds the revoked
one.

### F. Medium: a receipt saved after the engine was rebuilt is another receipt, saved as the one shown

**Where.** `ReceiptStrip.save` and `copy`,
`app/Sources/SiloApp/Workspace/ComputerWorkspaceView.swift:796-845`, and `SiloStore.exportNow`,
`app/Sources/SiloAppCore/SiloStore.swift:787-836`, at `011377f7a`.

**Root cause.** "Markdown file…", "JSONL file…" and "Receipt bundle folder…" open an
`NSSavePanel` as a sheet. When the owner presses Save, its completion exports the span the strip
showed when the panel opened, by its numbers only (`exportReceipt(span.to …)`), on the connection
of whatever history the store shows then. A sheet stays open for as long as the owner likes, and
it stays open when SwiftUI takes the strip away.

A rebuilt engine starts a new history, and the ids of its computers, checkpoints and receipts
"may be the same" as those of the history before (`engine/src/loop/recording.zig:7-9`). If the
engine is rebuilt while the panel is open, the store shows the new history. Its connection is
pinned to it, so nothing refuses the call. The engine writes receipt 5 of the new history to
`receipt-5.md`, and the app says "Export written". The owner holds a file named for the receipt
they looked at, with another receipt in it.

`StoreStateMachineTests` covers a new history the follower has not seen yet: the old connection's
call fails with `historyChanged`. Once the store shows the new history, the new connection takes
the old numbers. The copy buttons can do the same between a frame drawn before the rebuild and a
click after it.

**Reproducer.** `wave2F_aReceiptShownInAHistoryBeforeIsNotExported`.

```
✘ … at Wave2AuditReproducerTests.swift:87:9: Expectation failed: (written → success(SiloClient.ExportOutput.written(path: "…/wave2f-receipt-1.md"))) == (.failure(.otherHistory) → …)
✘ … at Wave2AuditReproducerTests.swift:89:9: Expectation failed: (copied → success(SiloClient.ExportOutput.inlineText("# Receipt 1\n"))) == (.failure(.otherHistory) → …)
✘ … at Wave2AuditReproducerTests.swift:91:9: Expectation failed: (between → success(SiloClient.ExportOutput.inlineText("# Receipt #1 to #2 of computer 1\n"))) == (.failure(.otherHistory) → …)
```

### G. Low (latent): the record's tag column says "Gap" for a report

**Where.** `WorkspaceRecordText.tag`,
`app/Sources/SiloApp/Workspace/FlightRecorderView.swift:170-182` at `011377f7a`, shown in each
row of the Record lens (`:1131`), in its VoiceOver label (`:1163`), and in the Traffic lens
(`TrafficLensView.swift:201`, `:233`). `RecordLineTag.of` in `SiloAppCore` since the harness.

**Root cause.** The tag reads the kind a line names and nothing else. A report that names the
kind `gap` gets the tag "Gap", and VoiceOver reads "Unverified report: Gap, …". Track 2 made the
summary say "Lines missing from the record" for the recorder's gap only, since a gap is Silo's own
word that lines are missing and a program inside never speaks in it. The tag still gives that
word to the program.

It is latent for the reason C is: the engine of MVP writes no report.

**Reproducer.** `wave2G_aReportThatNamesTheKindGapIsNotTaggedGap`.

```
✘ … at Wave2AuditReproducerTests.swift:106:9: Expectation failed: (RecordLineTag.of(report) → "Gap") == "Report"
```

A kind this build does not know is tagged by its own name. A line could name the kind `Engine` and
be tagged like an event of the engine. That is not reachable: `kinds-of-lines` fixes the list of
kinds, so an unknown kind can only come from an engine of a newer release.

### H. Medium (latent): one line the app cannot decode stops a computer's record for good

**Where.** `SiloStore.recordsNow`, `app/Sources/SiloAppCore/SiloStore.swift:622-663`, and
`RecordLine.decodeLines`, `app/Sources/SiloClient/RecordLine.swift:266-275`.

**Root cause.** `decodeLines` fails at the first line it cannot decode, so the whole read fails.
Since B's fix, that failure is kept and shown. But the store asks for "the lines since the time of
the last line held", and the engine hands out every line at or after that time. The line that
does not decode is after the last line held, so it is in every later read, and every later read
fails the same way.

The store keeps the lines it held, as `LoadState` keeps a value when a read fails. The Record
lens shows them with a small warning mark in its bar, and no line written after the bad one:
not a model call, not a file change, not the recorder's own gaps. "Read the whole record again"
fails the same way. It lasts until the engine starts a new history. The Network, Traffic and Diff
lenses and Overview's gap marks read the same lines.

Track 2 named the cause (its hardening item 3, "Do not let one unreadable line hide a record") and
measured two lines that do it, a number past a `Double`'s range and half of a surrogate pair. The
engine writes neither today. An engine of a newer release that writes a source, a field or a time
this build cannot read would.

**Reproducer.** `wave2H_aRecordWithOneUnreadableLineStillShowsTheLinesAfterIt`, marked
`withKnownIssue`: read the record, make the next line unreadable, start and stop the computer.

```
━ … recorded a known issue at Wave2AuditReproducerTests.swift:140:13: Expectation failed: (inStore → [2, 3, 4, 5]) == (readable → [2, 3, 4, 5, 7, 8, 9, 10, 11, 12, 13])
```

Line 6 does not decode. The store holds lines 2 to 5 of a record whose readable lines run to 13.

## Track 8's points, read in the app

### `never-shown-as-a-fact`: the app trusts `is`

Confirmed. `EpistemicClassifier.classify(recordLine:)` (`Epistemic.swift:72-76`) shows as a fact
every line that says `"is":"fact"` and names neither `gap` nor `report`, whatever its source.
`EpistemicTests.line(_:kind:is:outside:)` (`EpistemicTests.swift:13-16`) gives every line the
source `{"outside":"probe"}`, and the test expects a fact for each one that says `fact`.

The engine does the same. The recorder's `kindIndex` (`engine/src/recorder/recorder.zig:721`)
reads `is` and the kind, never the source. A receipt's facts are the lines that say `fact`
(`engine/src/loop/server.zig:1788-1797`), which is why every item of a receipt that is not a gap
is a fact in the app. So the app, `silo record query --is fact` and a receipt agree.

`mac-app-language` puts no logic in the app. A list of the sources that write facts, held in
Swift, would be a third copy of an engine rule after the two Track 2 found. The rule belongs where
lines are written: Plan challenges.

### `app-shows-only-real-states`: the store's own state

The Swift store is not in the simulator that checks this property (Track 8). Read against it:

| State the store keeps | Holds |
|---|---|
| Pending actions | yes: each resolves from a later state, an outcome or a new connection. Track 2's items 9 and 10 stand |
| Reads of a history (checkpoints, records, receipts, diffs) | yes: wiped on a new history; a read is kept only for the epoch, history and connection it was asked in |
| The hosts read | **no**: E |
| Numbers of one history kept past it | **no** for a receipt's export: F. A link's answer, a restore and a fork are sent from views SwiftUI draws again from the state shown |
| History's entries and reverts | yes, in the history shown. Read, not run: with Track 2's bug A, `rebuildHistory` counts as read whole every computer whose record was read at all (`SiloStore.swift:905`), so `HistoryBuilder` keeps a computer's network mode across A's hole (`History.swift:184`). After a restart with the hole in both records, a revert can offer "Set back to" the mode before the hole. The call is real; its target is not the mode before the change. A's `after_seq` removes the hole |

### Resilience

| Item | Found |
|---|---|
| First read of a record | Unbounded, as Track 2 measured (3.9 s to decode 50,000 lines). Unchanged |
| A live record read again every 2 s | Measured at 10,000 lines held, debug build: merging one more line 31 ms and History's items 79 ms off the main actor, History's rebuild 14 ms on it, each time, for the running computer open live. Costly, not a freeze |
| One line that does not decode | H |
| `CodeSyntax` | Linear, and lines over 16 KiB are not highlighted. Measured on 16 KiB lines of quotes, backslashes in a string, strings followed by spaces, digits, words, emoji sequences and combining marks, in the JSON, command and TypeScript highlighters: at most 8 ms per line, release build. No crash |
| A record line over 256 KiB | The engine allows 1 MiB (`engine/src/recorder/segment.zig:33`). The Record and Traffic inspectors and the Diff lens then show the stored line in one `Text`; not measured, since that needs the app on screen |
| Pasteboard | Written by "Copy line" in the Record and Traffic lenses, the SSH command, a receipt's Markdown or JSONL, a secret's placeholder and a notice's detail. None holds a secret's value |
| Files and links | The app opens no URL and writes no file. The only path it takes is the Save panel's, for the engine to write: F |

### `mac-app-language`: rules the app holds beside Track 2's two

Not a challenge of the decision; places where the code does not keep it.

- `HistoryBuilder.Walk` (`History.swift:192-315`) works out the state before each event to offer
  a revert: the network mode before, the checkpoint a restore left. The A case above is what that
  costs.
- `WorkspaceScoping.window` (`ComputerWorkspaceView.swift:1145-1159`) bounds a receipt by its
  checkpoints' times when the lines that bound it are not held: a second way to cut a receipt,
  beside `ReceiptCut`.
- `WorkspaceRecordText.isAlert` decides from a line's `denied` and `status` fields which lines are
  failures. The engine names no alert.
- `WorkspaceSending.notice` and `OverviewNoticeMark` take the newest warning since an action was
  sent as that action's refusal. A form can show the refusal of another action that failed
  meanwhile.

## The secret field and the Secrets panel (read, not run)

The project's rule is that the app's UI is checked on screen with `SILO_TRACE` and LCU, never with
an AppKit harness of our own. This audit ran none, so nothing here is observed.

Holding, by reading: the value leaves the field only through `takeSecretBytesAndClear()`, into one
`SecretBytes` that `perform` wipes on every way out. Every check that can fail runs before the
value is taken (`SecretsPanel.addSecret`). The field is emptied on Add, Cancel, Escape, closing
the panel, and when SwiftUI takes the field away. It turns off substitutions and undo on the field
editor again each time it takes the focus. By AppKit's documentation, `NSSecureTextField` itself
refuses copy and cut and turns on secure event input while it has the focus.

New beside Track 2's item 7:

- `fieldDidChange` reads `field.stringValue` when the field has no field editor
  (`SecureSecretField.swift:107-108`): another `String` of the value that cannot be wiped, on each
  keystroke that reaches it.
- A pasted value stays on the general pasteboard after the field takes it, and with Universal
  Clipboard on the owner's other devices too. The app cannot wipe another app's item. It could
  offer to empty the pasteboard when its change count moved while the field had the focus.
- The field sets no `contentType`. Whether macOS offers to save the value as a password was not
  checked.
- A value typed and not sent stays in the field while the window is in the background or the
  screen is locked.

To check on screen, through the `gui` role with `SILO_TRACE`: what `accessibilityValue` VoiceOver
reads for the field; that undo after Add brings nothing back; what the field editor holds after
the panel closes; whether a password prompt appears on Add.

## Hardening recommendations, by priority

1. **Read a record by line number** (Track 2's A). It also bounds H: the store would read after
   the bad line's number, not again from its time.
2. **Say which lines could not be read, and keep the others** (H). Decode line by line. Needs a
   decision on how a line the app cannot read is shown (Plan challenges).
3. **Read a record only when it changed.** The live poll merges and decodes every line held every
   2 s. Asking `silo_record_head` first, or `after_seq`, makes a poll that finds nothing cost
   nothing.
4. **Show the whole stored line in the inspector only up to a size**, and offer "Copy line" for
   the rest.
5. **Carry the history with every number a view keeps past a frame**, as `HistoryRevertAction`
   does: F's fix does it for exports.

## Plan challenges

### `kinds-of-lines`: the source fixes `is` in the plan only

`kinds-of-lines` says whether a line is a fact or a report is "fixed by its source and never by
its kind". In the code nothing fixes it: the recorder's `append` takes `is` from its caller, and
the engine, the command and the app all read `is` (above).

Track 8 proposed that `append` take the source and derive `is` from it. I agree, and add the app's
side: with that rule in the recorder, the app keeps reading `is`, holds no list of sources, and
keeps `mac-app-language`. The fixture of `EpistemicTests` that gives every line the source
`probe` should then name a source that writes facts.

### `mac-app` and `mvp-api-v2`: no word for a line the app cannot read

H cannot be fixed well without a decision. A line the app cannot decode must not be dropped
silently, since that makes a gap Silo did not record, and it must not be shown as a gap, which is
the recorder's word. What I would put in the plan: the client hands such a line on as its stored
text and number, and the app shows it apart from facts, reports, opinions and gaps, as "a line
this app cannot read", with the stored text. With `after_seq` (Track 2's challenge) the store then
reads past it.

### `app-shows-only-real-states`: checked by the simulator only

The property's `at` is `engine/sim/sim.zig`, which runs the Zig follower and not the Swift store.
E and F are both states of the Swift store the simulator cannot reach. `StoreStateMachineTests`
already checks that every projection shown is one the engine had; it does not check the reads
shown beside it. What I would add: the property's `at` names `StoreStateMachineTests` too, and
its `Harness` checks after each convergence that every read the store holds for a computer agrees
with the state shown, where the two describe the same thing.

## What was verified, and what was not

**Verified, by the tests named and by reading:** the four bugs and the counter-audit, as quoted.
The engine sides cited: `list_hosts` answers with the state's hosts; ids may repeat across
histories; `kindIndex` and a receipt's facts read `is`; `validUrl` takes printable ASCII only;
a stored line may be 1 MiB.

**Not verified:**

- Anything on screen: the secret field, the inspector with a large line, the Save panel staying
  open across a rebuilt engine. F's store side is tested; that a sheet outlives the strip is
  AppKit's documented behaviour, not observed.
- H against a real engine: no engine writes a line this build cannot decode.
- The History revert under A, read and not run.
- `app/Scripts/bundle-app.sh` and the built app bundle.
