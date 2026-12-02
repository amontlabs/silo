# The Mac app's client library, its bundle, and Wave 2A's fixes, audited (wave 3), 1 December 2026

## Executive verdict

This pass attacked three things in `app/`:

- the Swift wrapper of `libsilo_client.a` (`Sources/SiloClient`, `Sources/CSiloClient`), live,
  against the real library, a real engine and an engine of this test's own that sends broken
  frames;
- the app bundle: `Resources/Info.plist`, `Scripts/bundle-app.sh`, `Scripts/build-engine-lib.sh`,
  `Package.swift` and `SiloAppMain.swift`;
- the fixes of [Wave 2A](../2026-12-01-mac-app-wave2-deep-audit/README.md) (on the branch
  `audit/mac-app-wave2-deep-audit`, commits `3133cef77` and `3804d488c`), for the cases they leave.

The Swift wrapper holds. A hostile engine, many threads, stops under way and a secret at every
edge found no crash, no hang, no buffer left and no copy of a secret left in the process. Three
new bugs were confirmed, each with a reproducer that fails on `main`:

| Severity | Bug | Where |
|---|---|---|
| Medium | W3-1: an action asked in one history of the engine is carried out in the next one, on whatever has the same number there. The approval of a sign-in link the owner never saw is one case | `SiloStore.perform`, and every view that sends an action |
| Low | W3-2: `close()` does not wake a snapshot or a follow whose follower is still connecting: the call returns up to 30 s later | `engine/src/client/c.zig`, `followerOf` |
| Low | W3-3: the app compiles against the engine's header in `engine/include` and links the archive in `app/.zig-out`, and nothing checks they are of one build | `Sources/CSiloClient/include/csilo_client.h` |

Wave 2A's three fixes hold for what they fix (counter-audit below). Its bug F is one case of W3-1:
the fix pinned exports to the history they were shown in, and every other action stays unpinned.

### Fixed in the follow-up commit

| Bug | State | What changed |
|---|---|---|
| W3-1 | Fixed (the bug is on `main`) | `SiloStore.perform(_:history:)` refuses with the notice `otherHistory` when the history given is not the one shown, before anything is sent. Every view that sends an action carrying a number passes the history it read at the click, before its `Task`: the workspace's forms (`WorkspaceSending.run`) and menu, the link rows of Overview and of the menu bar, the menu bar's computer buttons, the timeline's fork and restore, `JumpToPalette` (the history it listed the action in), and the Secrets panel's attach, detach and delete. `performRevert` is now `perform` with the revert's history. Setting up a computer and adding a secret carry no number and stay as they were |
| W3-2 | Not fixed | The fix belongs in `c.zig`'s `followerOf`, which Wave 2B's unmerged commit rewrites; a second rewrite here would collide with it. Its reproducer stays, marked `withKnownIssue`: it fails the day a close wakes the call, and the mark is removed then |
| W3-3 | Fixed (the bug is on `main`) | `csilo_client.h` includes `app/.zig-out/include/silo_client.h`, the header `build-engine-lib.sh` installs with the archive, instead of the engine's source. With the same field added to the source's `SiloFollow`, `swift build --product SiloApp` now compiles nothing against it: the module reads only the header of the archive it links |

No follow-up patch is needed on top of Wave 2A: W3-1 is on `main` and fixed there, and it touches
none of the lines of Wave 2A's fix. Wave 2A's views are in `Sources/SiloApp/Workspace`, which
`main` has since moved to `Sources/SiloAppUI/Workspace`, so its fix needs carrying over to the new
paths whatever this branch does.

### What was run

| Command, in `app/` | Result |
|---|---|
| `Scripts/build-engine-lib.sh safe` and `(cd ../engine && zig build e2e-engine --prefix ../app/.zig-out)` | built `libsilo_client.a`, `silo-engine`, `silo`, `silo-e2e-engine` |
| `swift test`, at `b12568396` | 266 tests in 49 suites passed |
| `swift test --filter Wave3`, at commit 1 | the attacks pass; W3-1 fails with 5 issues, W3-2 with 1 |
| `swift build --product SiloApp` with a field added to the source header, at commit 1 | built and linked the old archive (W3-3) |
| `Scripts/bundle-app.sh debug`, then `codesign`, `otool -L`, `otool -l` | the bundle facts below |
| `swift build --build-tests -Xswiftc -warnings-as-errors`, after the fixes | built, no warning |
| `swift test`, after the fixes, twice | 276 tests in 51 suites passed, with 1 known issue (W3-2), both runs |
| `swift build --product SiloApp -Xswiftc -warnings-as-errors`, after the fixes | built |
| `swift test --sanitize=address`, then `--sanitize=thread`, after the fixes | no ASan error; 2 TSan warnings in 6 runs, of the test double, read as TSan false positives (Sanitizers) |

One test failed and then passed on the same tree: `killedAndRebuiltWhileTheStoreWorks`, new in
this audit. Its worker took a checkpoint of the same computer between the test's own checkpoint
and its check of it. That was the test's race, not the app's. The worker now waits while the test
acts itself, and the test then passed 6 times in a row and in both full runs.

- **Audited commit:** `b12568396`, the tip of `main`, on the branch `audit/swift-ffi-bundle-wave3`.
  `main` holds neither Track 2's fixes nor Wave 2A's, nor Wave 2B's changes to `c.zig`.
- **Machine:** arm64 Mac, macOS 26.5, Swift 6.3.2, Zig 0.17.1.
- **Read in full:** every file of `Sources/SiloClient` and `Sources/CSiloClient`,
  `SiloAppCore/EngineSessionController.swift`, `Concurrency.swift`, `UserAction.swift`, the action,
  connection and export paths of `SiloStore.swift`, `SiloAppMain.swift`, `SiloAppRoot.swift`, the
  three scripts, `Package.swift`, `Info.plist`, and in `engine/src/client`: `c.zig` and the
  handshake, read and follower paths of `client.zig`. Every view that sends an action was read for
  what it sends and when. Wave 2A's diff was read whole.

## Counter-audit of Wave 2A

### F (a receipt exported in another history): fixed for exports; the same bug stays in every action

Wave 2A's fix passes the history the receipt strip was drawn in to `exportReceipt` and
`exportReceiptBetween`, which refuse with `otherHistory` once the store shows another. That holds
for the Save panel and for Copy: both read the history in the strip's body, and the store checks
it before the call. Nothing else exports a receipt. No follow-up patch is needed on top of Wave 2A.

Its report then says a link's answer, a restore and a fork are safe because SwiftUI draws their
views again from the state shown. That is true of the frame, not of the click. Every action goes
through `SiloStore.perform(_:)`, which takes numbers and no history, and sends them on the
connection open when it runs (W3-1). Each action was checked:

| Action | Sent from | Carries the history it was asked in |
|---|---|---|
| Revert from History | `OverviewHistoryView`, `ToastOverlay` through `performRevert` | yes |
| Copy and Export of a receipt | `ReceiptStrip` | yes on Wave 2A's branch, no on `main` (F) |
| Approve or deny a link | `OverviewContainerView.answer`, `MenuBarDeck` rows | no: both read the history before sending, and check it only after the call returned |
| Restore, fork | Overview timeline card, workspace checkpoint spine, receipt strip, fork sheet | no |
| Drop | `DropSheet` | no |
| Start, stop, pause, resume, take checkpoint | workspace menu, `JumpToPalette`, `MenuBarDeck` | no |
| Allow or revoke a host, set the network mode, open or close a port | `NetworkLensView`, workspace header | no |
| Attach, detach or delete a secret | `SecretsPanel` | no; the panel drops its confirmation when the history changes, but a click already on its way is sent |
| Set up a computer, add a secret | `NewComputerPanel`, `SecretsPanel` | no numbers to pin |

### E (the Network lens's stale allowed hosts): fixed; no other list stays stale the same way

E happened because the lens showed a read of `network.list_hosts` as the engine's state now, and
`commitWhole` did not read it again. Every other list that could do the same was checked on
`main`:

| List | Comes from | Stale after a reconnection or a resync |
|---|---|---|
| Secrets, attachments | the state shown | no |
| Ports | the state shown | no |
| Links waiting | the state shown | no |
| Checkpoints | a read, read again by `commitWhole` | no |
| Records | a read, read again by `commitWhole` | no |
| SSH details, a receipt, a diff | a read made by its view, made again when the store's epoch moves (`WorkspaceReload`) | no |
| Receipts listed | `loadReceipts`, which no view calls on `main` | not shown |
| A record verified | `recordVerifyByComputer`, read on demand and shown as read then | no |

### G (a report tagged "Gap"): fixed; no view misclassifies a report

Every place on Wave 2A's branch that sorts or labels a line by its kind was searched: the record's
rows, filters, rails and amber wash; the Traffic, Network and Diff lenses; the receipt's facts;
Overview's gap marks; the timeline; History. Each reads the classifier, or labels a kind that only
the engine writes. A line from outside the engine that names an engine event's kind is decoded as
`other` (`RecordLineKind.init(rawValue:fromEngine:)`), so it is never tagged "Engine". A report
that names `model_call` is tagged "Model" with the report's badge and rail, as it names a model
call that a program reported; that is the design G keeps. The app never makes the kind `opinion`
from a record line.

## Confirmed bugs

### W3-1. Medium: an action asked in one history is carried out in the next

**Where.** `SiloStore.perform(_:)`, `app/Sources/SiloAppCore/SiloStore.swift:488-520` at
`b12568396`, and the views above that call it.

**Root cause.** A rebuilt engine starts a new history, and the numbers of its computers, links,
checkpoints and ports start again from 1. The store's connection is pinned to the history it
opened on, so a call cannot cross into another history on the same connection. But `perform` does
not use the connection of the history the action was asked in: it takes the one open when it
runs, and the numbers the view gave it.

Every view sends its action from a `Task { await store.perform(…) }`, so the action leaves the
click on a later turn of the main actor. If the engine was rebuilt and the store's session
delivered the new history's first state before that turn, `perform` sends the old numbers on the
new history's connection. `callReturned` then sees the history it read at its own start, the new
one, and keeps the action as pending in the new history. Nothing tells the owner.

`OverviewContainerView.answer` and the menu bar's link rows already read the history at the click,
and check it once the call returned. By then the engine has carried it out.

**What it costs.** Approving link 1 of the history before approves link 1 of the new one: the
engine opens a URL the owner never saw, which is what the approval exists to prevent. A drop or a
restore acts on the computer that has the old one's number.

**Reproducer.** `SiloE2ETests.Wave3.wave3_1_anActionAskedInAHistoryBeforeIsNotSentInTheNextOne`,
on `silo-e2e-engine`. A link waits in one history. The engine is rebuilt as a new history whose
first computer and first link have the same numbers, at another URL. Once the store shows the new
history, the approval and a drop are asked with the history the view drew them in
(`perform(_:history:)`, which commit 1 adds and does not read yet):

```
✘ … Wave3E2ETests.swift:81:17: Expectation failed: (approved → 3) == nil
✘ … Wave3E2ETests.swift:82:17: Expectation failed: (dropped → 4) == nil
✘ … Wave3E2ETests.swift:83:17: Expectation failed: store.toasts.items.contains { $0.message == UserText.otherHistory }
✘ … Wave3E2ETests.swift:89:17: Expectation failed: (engineNow.links.map(\.url) → []) == ["https://never-shown.example/oauth"]
```

The link of the new history was approved. The drop was sent, and refused by the engine only
because that computer was running.

### W3-2. Low: `close()` does not wake a call whose follower is still connecting

**Where.** `followerOf`, `engine/src/client/c.zig:621-637` at `b12568396`.

**Root cause.** The header says `silo_client_close` may be called while another thread is in a
call, and that the call is woken. `close` wakes the handle's client and its follower once the
follower is stored in the handle. The first snapshot or follow of a handle makes the follower: it
connects, says hello and reads the whole state, with the client's I/O time limit of 30 s, before
it is stored. A close in that time cannot reach it. The code says so: "A close while the follower
connected could not wake it: it is closed here instead". The call returns once the engine answers
or the time limit passes.

**When.** The engine takes the connection and does not answer: its loop is busy with a long read,
or it is stopped in a debugger or by `SIGSTOP`. The session's first `snapshot()` then holds the
loop, and `restartConnection` and `stop()` wait for it. The app's quit waits at most 2 s
(`SiloAppDelegate.stopLimit`), so the app does not hang on quit. The client's own `open` has the
same 30 s wait, with no handle to close yet.

**Reproducer.** `FFI.Wave3.wave3_2_aCloseWakesASnapshotWhoseFollowerIsConnecting`. The test's
engine answers the client's handshake and takes the follower's connection without answering:

```
✘ … Wave3FFIAuditTests.swift:414:13: Expectation failed: (waited → 29.781833052635193) < (2 → 2.0)
```

### W3-3. Low: the app's header and its archive can be of two builds

**Where.** `app/Sources/CSiloClient/include/csilo_client.h:5` and `app/Package.swift:10-11`.

**Root cause.** The Swift module `CSiloClient` includes `engine/include/silo_client.h`, the
engine's source. The program links `app/.zig-out/lib/libsilo_client.a`, which
`Scripts/build-engine-lib.sh` built from the source of its own day, and which it installs beside
its own copy of the header, `app/.zig-out/include/silo_client.h`. After a change to the header, a
`swift build` or `swift test` run without `build-engine-lib.sh` compiles the Swift side with the
new layout of `SiloAccepted`, `SiloFollow` or a function, and links the archive with the old one.
Nothing fails: the structures the library writes into are then of another size than the ones Swift
reads. `tools/ci/check.sh` and `bundle-app.sh` always build the archive first, so this reaches only
a developer's own runs.

**Reproducer.** A build, not a test. `engine/include/silo_client.h` was given one more field at the
start of `SiloFollow`, and `build-engine-lib.sh` was not run:

```
swift build exit=0
Build of product 'SiloApp' complete! (12.11s)
archive unchanged
the module's header and the archive's header differ
```

The program reads `kind` 8 bytes past where the library writes it. A field removed instead would
make the library write past the end of the structure Swift gave it.

## The client library under attack (live)

All in `app/Tests/SiloClientTests/Wave3FFIAuditTests.swift` and
`app/Tests/SiloE2ETests/Wave3E2ETests.swift`. The hostile engine is a Unix socket of the test
process at the data directory's `run/engine.sock`, which speaks protocol 2's framing, CRC-32C
included, and answers each frame as a script says.

| Attack | Result |
|---|---|
| 13 broken handshakes: an instant EOF, a bad magic, a body of 4 GiB announced, a body cut short, a CRC that does not match, a welcome of garbage, of NUL bytes, of another version, of another kind, an error with an unknown code, a welcome then EOF, a `registered` of garbage, 1 MiB of noise | each open fails with `engineUnreachable`, `protocolViolation` or `versionUnsupported` within 0.3 s; nothing left open |
| 10 broken answers after a good handshake: EOF, a reply of garbage, an empty reply, a reply over 64 KiB, state chunks with a count of 0, an index ahead, a text past its bound, garbage where the state's bytes go, a first chunk then EOF, an unasked `registered` | status, snapshot, follow, a list, a record query and an export each fail as the header says; none answers with a state the engine never had; nothing left open |
| 6 handles, 4 threads each (follows, snapshots, reads, actions, secrets), handles closed and dropped from other threads, for 3 s on `silo-engine` | no failure but `handleClosed` and the engine's refusals; every secret wiped; the library stops clean |
| The library stopped 4 times while 6 calls wait (follows with no time limit, snapshots) | every call woken and ended, each stop under 5 s, nothing left open |
| A secret of 4,096 bytes, 4,097, 70,000, none, bytes that are not UTF-8, NUL bytes, and one on a closed handle | each wiped to zeros whatever the answer; the long ones refused; no other failure |
| A secret's value searched in the whole writable memory of the process after the call, through `LiveSiloClient` (taken, refused) and through `SiloStore.perform` on `silo-e2e-engine` (taken, refused as a duplicate) | 0 copies each time; the search found the 1 copy where the value was before each call |
| `silo-e2e-engine` killed with `SIGKILL` and started on new data 3 times, while the store follows, reads records, hosts and receipts, exports and acts | no crash; every action resolved; the store ends on the engine's state; no read of an older history kept |

The memory search walks every writable region with `mach_vm_region_recurse` and reads it with
`mach_vm_read_overwrite`. It is skipped under a sanitizer, whose shadow memory makes it too slow.

### W2B-3 and W2B-5 against the app

Wave 2B (`research/2026-12-01-server-capi-export-wave2-audit/` on the branch
`audit/wave2b-security-resilience`) found two bugs of `c.zig` that the app's wrapper could meet. Neither reaches the app on `main`:

- **W2B-3** (a snapshot waits behind a follow that connects again): the app calls `snapshot()` only
  from the session loop, after its own `follow()` returned, on the same thread. No snapshot of the
  app runs beside a follow of the same handle.
- **W2B-5** (a call woken by `silo_client_deinit` returns a freed message):
  `SiloLibrary.shutdown()` waits until no call is active before it calls `silo_client_deinit`,
  and the app never stops the library: it quits with it started.

## The bundle and the build scripts

| Item | Found |
|---|---|
| Signature | ad hoc (`flags=0x2(adhoc)`), no hardened runtime, no entitlements, so no `get-task-allow`. `codesign --verify --strict` passes |
| Libraries | every one by an absolute path in `/usr/lib` or `/System`. The program has three `LC_RPATH`s (`/usr/lib/swift`, `@loader_path`, and Xcode's `swift-6.2/macosx`), and loads nothing through `@rpath`, so no library can be planted beside it |
| `DYLD_*` | honored, as for any program without the hardened runtime. Only a process of the same user can set them, and that process can already read the engine's data |
| `Info.plist` | no URL scheme, no document type, no App Transport Security exception, no Apple Events, no usage description. `LSMinimumSystemVersion` 15.0 matches `Package.swift` and `build-engine-lib.sh` |
| Bundle identifier | `com.silo.app`, a domain the project does not hold. The app's queue is `dev.silo.client-io`. Another vendor's app with the same identifier would share its preferences and its permissions |
| Environment | `SILO_DATA` chooses the engine's socket; the engine is checked to run as the same user (`getpeereid`) before one byte is sent. `SILO_TRACE_FILE` is opened with `O_NOFOLLOW`, and refused unless it is a regular file of the user that only the user can read. Neither reaches past what the same user can already do |
| `bundle-app.sh` | every path quoted, `set -euo pipefail`, warnings are errors, the bundle rebuilt from nothing each time. A program older than the archive is removed so it is linked again |
| `build-engine-lib.sh` | the engine built only `safe` or `debug`; a changed archive removes the programs linked with the old one. The header is not tied to the archive (W3-3) |

The hardened runtime and a real identifier are needed before the app is given to anyone else; the
plan's signing decisions (`signing-keys-re-signed`) cover how it would be signed then.

## Sanitizers

Both sanitizers link and run against the Zig archive. Neither sees inside it: the library is built
by Zig without their instrumentation, so they check the Swift side and the boundary, and see the
library's memory only through `malloc` and `free`, which they intercept. The two memory searches
skip themselves under a sanitizer, whose shadow memory makes the search take minutes.

| Run, after the fixes | Result |
|---|---|
| `swift test --sanitize=address` (ASan; leak checks off, which macOS's ASan does not offer) | 276 tests in 51 suites passed, 1 known issue (W3-2). No ASan error |
| `swift test --sanitize=thread` (TSan) | 276 tests in 51 suites passed, 1 known issue. 1 warning |
| `swift test --sanitize=thread --filter "StoreStateMachineTests\|SiloE2ETests\|FFI"`, 4 times | 80 tests in 11 suites passed each time. 1 warning in the third run, none in the others |

The two TSan warnings are of one kind, both in the test double `FakeClient`
(`app/Tests/SiloAppTests/FakeEngine.swift`):

```
WARNING: ThreadSanitizer: data race
  Read of size 8 … FakeClient.close() FakeEngine.swift:1088  ← EngineSessionController.run, EngineSessionController.swift:259
  Previous write of size 8 … FakeClient.init(engine:session:history:) FakeEngine.swift:938
                           ← FakeEngine.connect() ← the session's client factory, run by offMain on dev.silo.client-io
```

The field is `let engine`, written once by `init` on a thread of `dev.silo.client-io` and read
after the session's task got the client back from `offMain`, which resumes a
`CheckedContinuation` from that thread. In Swift's model the resume orders the write before the
read. TSan sees `DispatchQueue` and `pthread` locks, and here sees no ordering: the edge goes
through the Swift concurrency runtime, which is not instrumented, and the warning came 2 times in
6 runs of the same code. So I read it as a false positive of TSan, not a race of the store. The
app's `LiveSiloClient` takes the same path with its `let handle`, and TSan reported nothing on it.
A TSan run of the whole suite before the fixes, stopped in the memory search, had reported nothing
on the 43 suites it finished.

## Plan challenges

### `app-shows-only-real-states`: the history belongs to the action, not to the connection

`NoCrossHistoryMutation` is kept by the connection: a handle never acts in a history it did not
open on. W3-1 shows that is not enough, since the store picks the connection at the time of
sending, not at the time of asking. Wave 2A's F and W3-1 are the same rule broken in two places. A
parameter fixes both, and each new caller can forget it. What I would put in the plan: a
`UserAction` is made with the history it is asked in, as `HistoryRevertAction` is, so the store
cannot send one without it.

### `mvp-api-v2`: the header promises more than `c.zig` keeps

The header says a close wakes a call under way; `c.zig` says a close cannot wake a follower that
connects (W3-2). Either the header says the exception, or the follower is made cancellable before
it connects: stored in the handle unconnected, so `interrupt` reaches it, then connected.

## What was verified, and what was not

**Verified, by the tests named:** W3-1, W3-2 and the attacks above, on this Mac. W3-3 by a build.
The fixes of W3-1 and W3-3 by the same reproducers, and by the whole suite twice, under ASan and
under TSan.

**Not verified:**

- Anything on screen. The views' sending paths were read, not driven. Whether a sheet or a popover
  of the workspace outlives the store's switch to `.overview` on a new history was not observed.
- The window of W3-1 in the running app: it needs a rebuild of the engine to land between a click
  and its `Task`, which only a trace of the app (`SILO_TRACE`) would show.
- A hostile engine that sends a well-framed state with names the app cannot decode: building one
  needs the engine's codec for the whole projection.
- Whether the two TSan warnings are false: read from their stacks and their rarity, not proved.
- The library's own code under a sanitizer: it is built by Zig, uninstrumented. Its own tests run
  with Zig's runtime safety checks and its testing allocator.
