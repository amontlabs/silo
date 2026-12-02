# The Mac app's audit fixes on one branch, and a counter-audit of Wave 4B, 1–2 December 2026

## Verdict

The branch `fix/mac-app-unified-hardening` puts the fixes of the four Mac app audits of
1 December on `main` (`2b847a3b7`), in three commits that each build and pass on their own, and
adds this note. Wave 4B's six fixes hold for the cases its report names. The counter-audit found
seven more faults, all fixed on this branch: four ways past the launcher's guard of the owner's
data, names that hide a secret from the trace's redaction, and two views whose pick outlived a new
history.

| Commit | What |
|---|---|
| `2cedbcc08` | Track 2 (bugs B, C, D) and Wave 2A (E, F, G) ported to `SiloAppUI`, with their reproducers; A and H stay open as `withKnownIssue` |
| `adf4a0820` | Wave 3F (W3-1, W3-3), its live FFI, own-memory and end-to-end tests; W3-2 stays open as `withKnownIssue` |
| `95f4a8c64` | Wave 4B (L1–L4, T1, T2) and the seven fixes of this counter-audit |
| this note | This report and `repro/launch-traced-4d.sh` |

The four audit reports stay on their branches: `audit/mac-app-security-races`,
`audit/mac-app-wave2-deep-audit`, `audit/swift-ffi-bundle-wave3` and
`audit/apptracer-liquid-glass-security`, each under `research/2026-12-01-*`.

## How each fix landed on `main`

Track 2 and Wave 2A were written on `4f4592326`, before `main` moved the views to
`app/Sources/SiloAppUI/`. Their patch applied with the paths renamed. Four files needed a hand
merge.

| Bug | Where it is now | What changed against the audit branch |
|---|---|---|
| B | `SiloStore.connectionFailed` | Nothing |
| C | `EpistemicClassifier.classify(recordLine:)`, Overview's gap marks, the record's summary | Nothing |
| D | `LinkHost.plain(of:)`, used by `OverviewAskRow` and `DeckLinkRow` | Nothing |
| E | `SiloStore.commitWhole` reads held host lists again; `NetworkLensView` checks a send against the engine's row only | `main` already showed `computer.hosts` in the lens, with its glass header and spinner, and kept denied hosts off the allowed list. Those were kept |
| F | `exportReceipt(…, history:)`, `ReceiptStrip`'s copy and save | The export menu keeps `main`'s `WorkspacePopoverHeader` |
| G | `RecordLineTag.of`, used by the Traffic lens and by the record's row items | `main`'s recorder builds its tag in the row item, not in the cell, so the call moved there |
| W3-1, W3-3 | As on `audit/swift-ffi-bundle-wave3` | Nothing: `main` changed only `Navigation.swift` and `TrafficLensView.swift` since that branch's base |
| L1–L4, T1, T2 | As on `audit/apptracer-liquid-glass-security` | Nothing |

Every call of `perform`, `performRevert`, `exportReceipt` and `exportReceiptBetween` in
`SiloAppUI` was read: the workspace and its Computer settings, Verify, Network, Traffic and
checkpoint views, Overview and its timeline and History, the menu bar, Jump To, the Secrets and
New Computer panels, the toasts and `SiloAppRoot`. Each action that carries a number now passes a
history; setting up a computer and adding a secret carry none. No view classifies a record line
by `line.kind == .gap`, and no view reads the allowed hosts from a host list read earlier.

## What the counter-audit found

| # | Severity | Fault | Shown by |
|---|---|---|---|
| 4D-1 | Low | `--data` that is a symbolic link to the owner's absent data passed the guard. The app waits on `<link>/run/engine.sock`, which is the owner's socket once the owner's Silo makes the folder | `repro/launch-traced-4d.sh` case 1 |
| 4D-2 | Low | With `$SILO_DATA` naming an absent folder in letters outside ASCII, `--data` in another case or Unicode form passed (`ÉTÉ` and `été`, `Café` in one code point and in two). APFS reads them as one name, so `--engine mock` would make the owner's folder | case 6 |
| 4D-3 | Low | `--trace-file` in the owner's data was taken: the script's `mkdir -p` made the owner's data folder before the engine did, and the trace was written among the engine's files, with or without `--live-data` | case 7 |
| 4D-4 | Low | With `$HOME` set to another folder, only that folder's `Silo` was guarded. `--data ~/Library/Application Support/Silo` of the user's real home started the app on the owner's data | case 9 |
| 4D-5 | Low | Redaction by name let through `ｐａｓｓｗｏｒｄ`, `𝐩𝐚𝐬𝐬𝐰𝐨𝐫𝐝`, `paſſword`, `pаssword` (Cyrillic `а`), `tοken` (Greek `ο`), `ＡＰＩ＿ＫＥＹ`, `bearer` and `proxyBearer`. No field is named so today | `namesInLookalikeLettersAndBearerNamesAreRedacted`, 8 issues before the fix |
| 4D-6 | Medium | The Secrets panel's attach form kept its picked computer across a new history whose secret has the same number. A click on Attach then attached the secret to another computer, since W3-1 pins the history read at the click | Reading `SecretRowView` |
| 4D-7 | Medium | The Overview timeline kept a picked checkpoint, with its fork name or restore confirmation, across a new history with the same computer and checkpoint numbers. Fork or Restore then acted on another computer | Reading `TimelineBody` and `TimelineCheckpointCard` |

The fixes, in `95f4a8c64`:

- `launch-traced.sh` refuses a `--data` that is a link to nothing, and refuses a `--trace-file` in
  the owner's data, even with `--live-data`.
- `within()` compares the names below the deepest existing folder as APFS does: in lowercase and
  in NFD, through `/usr/bin/perl` when a name is not ASCII. A name it cannot fold counts as the
  owner's.
- The guard also covers `Library/Application Support/Silo` under the home the user database
  gives (tilde expansion of `id -un`).
- `TraceRedaction.normalized` folds a name to NFKC first. A name with a letter still outside
  ASCII is redacted, and `bearer` joins the secret names.
- `SecretRowView` keeps the history its computer was picked in, sends the attach pinned to it, and
  drops the pick on a new history. `TimelineBody` drops its pick and its receipt pick on a new
  history, and `TimelineCheckpointCard` sends a fork or restore pinned to the history it appeared in.

What held in Wave 4B:

- **L1 to L4.** Wave 4B's reproducer passes on the ported script. A trailing slash, `/.`, `//`,
  `inner/..`, a link into the owner's data, a relative path and folders nested under the owner's
  absent data are all refused (cases 2 to 4). With `$SILO_DATA` set and no `--data`, the app gets
  the run's own folder (case 5). `--trace FULL` traces and prints `dump_cmd` (case 8).
- **T1.** The file is opened with `O_APPEND | O_CREAT | O_NOFOLLOW` and no `O_TRUNC`, and checked
  with `fstat` on the descriptor opened, so there is no window between the check and the use. A
  refused hard link is closed without being unlinked or written; Wave 4B's test checks that the
  file it names still reads `keep`.
- **T2.** Compound names (`secretValue`, `authToken`, `cookie`, `credential`, `privateKey`) were
  already redacted. No field name of the app changes outcome under the new rule.

## Verification

All on this Mac (arm64, macOS 26.5), in `app/`, on `95f4a8c64`.

| Command | Result |
|---|---|
| `Scripts/build-engine-lib.sh safe`, `(cd ../engine && zig build e2e-engine --prefix ../app/.zig-out)` | built |
| `swift build --build-tests -Xswiftc -warnings-as-errors`, `swift build --product SiloApp -Xswiftc -warnings-as-errors` | no warning, no error |
| `swift test`, run 1 | 289 tests in 53 suites pass, with 3 known issues, end-to-end suites included |
| `swift test`, run 2 | The same: 289 pass, the same 3 known issues, no failure |
| `swift test --sanitize=address` | 289 pass, the same 3 known issues, no AddressSanitizer report |
| Wave 4B's `repro/launch-traced-repro.sh` on the fixed script | 14 of 14 checks pass |
| `repro/launch-traced-4d.sh` on Wave 4B's script | 16 checks fail |
| `repro/launch-traced-4d.sh` on the fixed script | 28 of 28 checks pass |

The known issues are the three left open on purpose: A (a record read by time after the clock went
back), H (one unreadable line stops a computer's record) and W3-2 (a close does not wake a follower
that is still connecting).

## Not verified

- **4D-6 and 4D-7 on screen.** They were found and fixed by reading. The repository's rule wants
  UI faults shown through the `gui` role with LCU, and LCU's approval needs the owner at the Mac,
  which this run did not have. To see 4D-6: start `app/Scripts/launch-traced.sh --engine mock`,
  set up two computers and add a secret, pick the second computer in the secret's Attach form,
  then stop the mock engine, remove `<data_dir>`, start
  `silo-e2e-engine --data <data_dir>` again and set up two computers and a secret there. Before
  the fix, Attach sent `attachSecret` to the new second computer (`store.action.sent` in the
  trace); after it, the pick is gone.
- **T1 through a folder.** The file's own name cannot be a link, but a folder above it can. Another
  user who plants a link in place of a folder of `SILO_TRACE_FILE` in a shared folder still sends
  the trace to a file of that name in a folder of the owner's. Showing it needs a second user;
  refusing links owned by another user along the path would close it.
- **Perl.** `within()` relies on `/usr/bin/perl` 5.34 for names outside ASCII, as macOS 26.5
  ships it. Without it, such a name is refused rather than compared.
