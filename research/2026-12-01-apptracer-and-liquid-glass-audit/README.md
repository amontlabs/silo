# AppTracer, launch-traced.sh and the Liquid Glass app: security audit, 1 December 2026

## Executive verdict

No secret's value, length or typing rhythm reaches the trace on any path I could find, and the
store's fix for reads answered after a computer is dropped covers every read it keeps per
computer. The audit confirmed six bugs. The two of medium severity are both in
`app/Scripts/launch-traced.sh`: they let the script start the mock engine on the owner's data, or
connect the traced app to the owner's running engine, without `--live-data`. The other four are of
low severity. All six are fixed in the commit that follows this report's first one.

| Severity | Count | Bugs |
|---|---|---|
| Critical | 0 | |
| High | 0 | |
| Medium | 2 | L1 (mock engine on the owner's absent data), L2 (`--data` reaches the owner's engine) |
| Low | 4 | L3 (`dump_cmd` that ends the app), L4 (`$ATELIER_TMP` counted in characters), T1 (hard link taken as the trace file), T2 (punctuation in a secret's field name) |

- **Audited range:** `4f4592326..2b847a3b7`, 27 commits that add `AppTracer.swift`,
  `AppKitTracerBridge.swift`, `launch-traced.sh`, `SiloAppRoot.swift` and the branches
  `feat/mac-app-ui-liquid-glass`, `fix/store-dropped-read-race`, `fix/secrets-escape-topbar` and
  `fix/restore-traffic-lens`.
- **Machine:** arm64 Mac, macOS 26.5 (25F71), Swift 6.3.2, `/bin/bash` 3.2.57.
- **Method:** I read `AppTracer.swift`, `AppKitTracerBridge.swift` and `launch-traced.sh` line by
  line. I read every path a secret takes through `SecureSecretField.swift` and
  `SecretsPanel.swift`, the store's diff, and the views of the range where they act on a computer
  or show a check. The other view changes were read only as far as these questions needed.
  Each confirmed bug has a reproducer that failed before any fix.

## Fixed in the follow-up commit

Each fix is the smallest change that makes its reproducer pass. `app/README.md` and the script's
`--help` say what changed.

| Bug | Fix | Proven by |
|---|---|---|
| L1 | `within()` finds the deepest folder of the owner's data that exists by identity, and compares the names below it without case, so the guard holds before the folder exists | repro case 1, 3 of 3, and its control |
| L2 | `--data` inside the owner's data is refused with any engine; the message points to `--live-data`, which still works | repro case 1b, 4 of 4, and its control |
| L3 | `--trace` is checked word by word against the values `AppTracer` reads; a word it does not know is refused, and `dump_cmd` is printed only while the app traces | repro case 2, 2 of 2, and its control |
| L4 | `$ATELIER_TMP` is measured in bytes, with the socket check's `byte_length` | repro case 3, 2 of 2 |
| T1 | `openFileIfNeeded()` also requires `st_nlink == 1` | `aHardLinkIsRefusedAndTheFileItNamesLeftAlone` |
| T2 | `TraceRedaction.normalized` keeps only letters and digits | `namesAreComparedWithoutAnyPunctuation` |

After the fixes:

| Command | Result |
|---|---|
| `research/2026-12-01-apptracer-and-liquid-glass-audit/repro/launch-traced-repro.sh` | 15 of 15 cases pass |
| `(cd app && swift test)`, twice | 268 tests in 49 suites passed, both runs, with `SiloE2ETests` against `silo-e2e-engine` |
| `(cd app && swift build --product SiloApp)` | builds |

A stricter `--trace` also refuses a list in which only some words are categories, such as
`input,bogus`, which the app would read as `input`. A typo in a list is then caught at launch
rather than found later as a missing category.

## Confirmed bugs

### L1. The mock engine runs on the owner's data when it does not exist yet (Medium)

`app/Scripts/launch-traced.sh:132-142`, `within()`, used by the guard at `:162-169`.

The guard refuses `--engine mock` when `--data` lies in the owner's data folder. It compares the
two paths as text, then compares folders by identity (`stat -f '%d:%i'`), but only when the
owner's folder exists. When it does not exist yet, any other spelling of the same path passes:
another case (APFS compares names without case by default), or the firmlink
`/System/Volumes/Data/...`. The mock engine then makes the owner's data folder and writes its own
computers there, and the owner's Silo later reads them as its own. The folder is missing on a new
Mac, on CI, after the owner deleted it, and whenever `$SILO_DATA` names a folder not made yet.

Reproducer: `repro/launch-traced-repro.sh`, case 1, on a fake `HOME` whose `Library/Application
Support` has no `Silo`:

```text
FAIL  mock engine not refused on the owner's absent data named /private/tmp/ltr.oxB4D9/home/Library/Application Support/silo: launch-traced.sh: silo-e2e-engine is not built: ...
FAIL  mock engine not refused on the owner's absent data named /private/tmp/ltr.oxB4D9/home/library/application support/SILO: launch-traced.sh: silo-e2e-engine is not built: ...
FAIL  mock engine not refused on the owner's absent data named /System/Volumes/Data/private/tmp/ltr.oxB4D9/home/Library/Application Support/Silo: launch-traced.sh: silo-e2e-engine is not built: ...
```

The guard let each one through, and the script went on to look for the engine. The copy of the
script runs with no engine built, so nothing was started.

### L2. `--data` naming the owner's data connects the app to the owner's engine (Medium)

`app/Scripts/launch-traced.sh:144-169`.

The script says it starts the app "against a data directory of its own, so an agent driving the
app never reaches the owner's computers" (`:2-3`), and `app/README.md` says `--live-data` is the
way to the owner's data, passed only when the owner asks. Only `--engine mock` is refused on the
owner's data. With the default `--engine none`, `--data ~/Library/Application Support/Silo`
starts the traced app on the owner's data: it connects to the owner's running engine, and an
agent driving it through LCU acts on the owner's real computers, Drop included. `--engine local`
is stopped later only because the engine's `flock` on `<data>/engine/lock` refuses a second
engine.

Reproducer: case 1b, on a fake `HOME` whose `Silo` folder exists:

```text
FAIL  --engine none --data /private/tmp/ltr.oxB4D9/home2/Library/Application Support/Silo (status 0): app_pid=28967 data_dir=/private/tmp/ltr.oxB4D9/home2/Library/Application Support/Silo
FAIL  --engine none --data /private/tmp/ltr.oxB4D9/home2/Library/Application Support/silo (status 0): app_pid=29019 data_dir=...
FAIL  --engine local --data /private/tmp/ltr.oxB4D9/home2/Library/Application Support/Silo (status 2): launch-traced.sh: silo-engine is not built: ...
```

### L3. A trace mode the app reads as off still prints a `dump_cmd` that ends the app (Low)

`app/Scripts/launch-traced.sh:92-94` and `:325`.

The script checks `--trace` only against `^[A-Za-z0-9]+(,[A-Za-z0-9]+)*$`. `AppTracer` turns
tracing off for `off`, `0`, `false`, `no`, `disabled` and for any word that names no category,
such as `bogus` or a typo like `fulll`. With tracing off, the app does not handle `SIGUSR1`, so
the `dump_cmd=kill -USR1 <pid>` the script prints ends the app instead of dumping its state. An
agent that follows the script's output kills the app it was asked to trace, and the trace file
it was told about stays empty.

Reproducer: case 2.

```text
FAIL  --trace bogus started the app (status 0): app_pid=29094 dump_cmd=kill -USR1 29094
FAIL  --trace off (status 0) prints dump_cmd=kill -USR1 29119
```

### L4. `$ATELIER_TMP` is measured in characters, and an accented one stops the script (Low)

`app/Scripts/launch-traced.sh:233-236`.

The run folder goes under `$ATELIER_TMP` when `${#atelier_tmp} -lt 64`. Under a UTF-8 locale,
the one an owner's terminal has, bash counts characters there. A path of 53 characters and 83
bytes is taken; the socket check, which counts bytes (`:173-180`), then fails with a message that
asks for a shorter `--data` though none was given, and the empty run folder stays in
`$ATELIER_TMP`. The README says the script falls back to `/private/tmp` when the path is long.

Reproducer: case 3, with `LANG=en_US.UTF-8`.

```text
FAIL  a long accented $ATELIER_TMP (status 2): launch-traced.sh: the engine's socket /private/tmp/ltr.oxB4D9/éééééééééééééééééééééééééééééé/silo-traced-AKZzV7/d/run/engine.sock would be 121 bytes, longer than 103: give a shorter --data
FAIL  left in $ATELIER_TMP: silo-traced-AKZzV7
```

The socket check itself counts bytes correctly on bash 3.2: `local LC_ALL=C` there makes
`${#socket}` count `/tmp/é` as 7 under `LANG=en_US.UTF-8`, `fr_FR.UTF-8` and `LC_ALL=fr_FR.UTF-8`.

### T1. A hard link is taken as the trace file (Low)

`app/Sources/SiloAppCore/AppTracer.swift:636-646`, `openFileIfNeeded()`.

The file is opened with `O_NOFOLLOW` and kept only when `fstat` says it is a regular file of this
user that no one else may read. A hard link passes all of these, and the README says the app
"refuses a link". In a folder others can write to, such as `/private/tmp`, another user of the
Mac can make the trace path a hard link to a private file of the owner's that it can reach by
path; the app then appends JSON lines to that file. Linux stops such a link with
`protected_hardlinks`; I did not try it with a second user on this Mac. No
secret leaks this way, since the other user still cannot read the file, but the file is changed.
`launch-traced.sh` puts the trace in a `0700` folder of its own by default, so this needs a
`--trace-file` or `SILO_TRACE_FILE` in a shared folder.

Reproducer: `AppTracerFileGuardTests.aHardLinkIsRefusedAndTheFileItNamesLeftAlone`.

```text
✘ Test aHardLinkIsRefusedAndTheFileItNamesLeftAlone() recorded an issue at AppTracerTests.swift:699:9: Expectation failed: (t.truncated && t.truncationReason == .writeFailed → false) && (t.capturedCount == 0 → <not evaluated>)
✘ Test aHardLinkIsRefusedAndTheFileItNamesLeftAlone() recorded an issue at AppTracerTests.swift:700:9: Expectation failed: try String(contentsOfFile: target, encoding: .utf8) == "keep"
```

### T2. Punctuation other than `_ - .` and spaces hides a secret's field name (Low)

`app/Sources/SiloAppCore/AppTracer.swift:417-425`, `TraceRedaction.normalized`.

A field's value is redacted when its normalized name holds a part such as `apikey` or
`password`. Normalizing removes only `_`, `-`, `.` and white space, so `api:key`, `pass/word`,
`private+key`, `pass|phrase`, `api·key`, `API@KEY` and `pass<U+200B>word` keep their values. The
README says such a value is redacted "whatever its case or punctuation". Every field name in the
app today is fixed text of the code and none of them is spelled this way, so nothing leaks now;
the rule is the only guard for the next one.

Reproducer: `TraceRedactionHardeningTests.namesAreComparedWithoutAnyPunctuation`.

```text
✘ Test namesAreComparedWithoutAnyPunctuation() recorded an issue at AppTracerTests.swift:894:29: Expectation failed: (out[k] → "v-api:key") == (TraceRedaction.redactedToken → "<redacted>")
✘ Test namesAreComparedWithoutAnyPunctuation() recorded an issue at AppTracerTests.swift:894:29: Expectation failed: (out[k] → "v-pass/word") == (TraceRedaction.redactedToken → "<redacted>")
✘ Test namesAreComparedWithoutAnyPunctuation() recorded an issue at AppTracerTests.swift:895:25: Expectation failed: (out[k] → "<redacted>") == ("v-\(k)" → "v-secret:name")
✘ Test namesAreComparedWithoutAnyPunctuation() failed after 0.006 seconds with 8 issues.
```

The last line is the other side of the same fault: `secret:name` is redacted while `secret_name`
is kept.

## What held

### No secret reaches the trace

Every path from `SecureSecretField` to the trace was followed: a key typed, pasted with ⌘V or
the Edit menu, deleted, submitted with Return, cancelled with Escape or the backdrop; the field
taking and losing the keyboard; the panel opening, fading and closing; a check failing while the
field has the keyboard; and a `SIGUSR1` dump.

- **Keys.** While the field has the keyboard, only Escape, Return and Tab are named, with
  `modifiers=<redacted>` and no repeat flag. Any other key, ⌘V and Delete included, leaves one
  `input.secretInput` for the whole time, with no count. `flagsChanged` is not recorded.
- **Knowing that the field has the keyboard.** Three sources agree: the field's own
  `becomeFirstResponder` and `controlTextDidBeginEditing`, the window's `firstResponder` (the
  field, its editor by delegate, or the editor's class), and `IsSecureEventInputEnabled()`. Each
  event syncs them before it is recorded. When they disagree, the trace redacts more, not less.
- **Views.** `describe(_:)` writes a class name, an accessibility identifier, a role, a frame and
  flags, never text or a value. The editor of a secret's field and its clip view get
  `frame=<redacted>`, and a view tree dump stops at the `NSSecureTextField`.
  `secureEditorClass` is not nil on macOS 26.5: the existing test
  `secretFieldsAndTheirEditorsAreSecretResponders` checks it.
- **Other text.** No accessibility identifier is built from a name a person or a computer
  chose: the only built one is `silo.topBar.tab.<id>`, a number. Toasts are not traced. The
  store traces an action by its kind, its id and its computer, and an error by its code, never
  its message. The store's dumper writes counts and the first 8 characters of the history id.
- **Field names.** All are fixed text of the code; redaction by name (T2) is a second guard.
- **What remains, all expected.** The trace shows when the field took the keyboard, when the
  first key was typed (`focus.secretField` from `controlTextDidBeginEditing` and the one
  `input.secretInput`), and when Return or Escape was pressed.

### The trace file and its budget

- The file is created `0600` and its new folders `0700`. A symbolic link, a pipe (opened with
  `O_NONBLOCK`, so no wait), a file of another user and a file others may read are refused, and
  the app keeps running. T1 is the one hole.
- Every line written to the file, the sink or standard error counts against one budget of events
  and bytes. A file's existing size counts at open, so runs that append never pass `maxBytes`.
  Snapshots count against bytes. Failure snapshots stop after 256, and `SIGUSR1` dumps are
  limited to one a second. A guest cannot raise the number of events above what the budget lets
  through; only `SILO_TRACE_MAX_BYTES=0` or `none` lifts it, and that is the person's choice.
- `TraceText.bounded` cuts between characters before JSON encoding, so a cut never splits an
  escape. JSON lines escape C0, DEL and C1. The text written to standard error escapes the
  backslash and every control character.
- All of `AppTracer` and the bridge run on the main actor. AppKit's callbacks (the event monitor,
  KVO of `firstResponder`, window notifications, the signal source on the main queue) reach them
  through `MainActor.assumeIsolated` on the main thread. There is no lock, so there is no
  deadlock, and no tracer state is held across a call to a dumper or a sink. Checks asked from a
  key or focus callback run on the next turn of the main actor.

### `launch-traced.sh` apart from L1 to L4

- Every path the script uses is quoted, and paths with spaces ran through the reproducer. The only `rm -rf` is
  printed in `cleanup_cmd`, quoted with `%q`, and names a folder `mktemp -d` made (`0700`).
- The script kills only the pids it started. On a failure before the launch, or with `--wait`, it
  stops the engine it started; Ctrl-C and `SIGTERM` go through the same `EXIT` trap.
- A path given with `..`, `.`, a trailing slash, a double slash or a symbolic link resolves to
  the same folder before the guard compares it, and a different case is caught once the owner's
  folder exists.
- The engine is started with `env -u SILO_DATA` and its own `--data`, so a `$SILO_DATA` in the
  agent's environment does not reach it.

### The store and the views

- **Reads answered after a computer is dropped** (`4f9b24e6b`). Every read kept per computer goes
  through `keepsReads` or `keepsRecord`: checkpoints, the record, the record's head, verify,
  hosts, SSH details, receipt lists, receipts between two checkpoints and diffs. `abandon` uses
  optional chaining and brings nothing back. A record's History items are kept for a dropped
  computer on purpose, as the store's comment says. Links and ports come with the engine's state
  and need no read.
- **Record versions** (`98e1bdf5f`, `2abcaa3d4`). A version is never given twice, even after a
  drop, a re-read or a new history. Two reads that overlap give the later answer a new version
  whether or not its lines differ from those it started from. `sameBytes` compares raw UTF-8, so
  a line that changes only in its Unicode form counts as a change.
- **History filters** (`93bceea7e`). They live in the store, so they survive opening a computer.
  The computers picked are cleared with a new history; dropped computers stay listed by name.
- **Verify record** reads and checks only. A failed check is shown first and never as intact; the
  head hash is named only when the check ended at it.
- **Computer settings** follow the engine's row of the computer. The sheet closes with its
  workspace when the computer is dropped. A change of network mode or an allowed host is sent
  only by an explicit click and shows once the engine made it.
- **Closing the Secrets panel.** Escape, the backdrop, the close button and the top bar each end
  with the field emptied: `SecretsPanel.close()` empties it at once, and `onDisappear` and
  `dismantleNSView` empty it again once the fade ends. `releaseDismissedPanelFocus` takes the
  keyboard off the field when the shell closes or switches the panel, so nothing typed during the
  fade goes into it.
- **`PanelFade`** stops clicks on a layer from the moment it starts to go. It does not stop keys;
  the release of the keyboard above covers that for text fields.

## Blind spots in the new tests

- **`AppTracerTests`.** The file guards cover a symbolic link, a pipe and modes, not a hard link
  (T1). Redaction by name covers `_`, `-`, `.` and spaces only (T2). Nothing covers two processes
  appending to one file: each counts the size it found at open, so together they can reach twice
  `maxBytes`. Nothing covers a relative `SILO_TRACE_FILE`, which resolves against the app's
  working folder (`/` when launchd starts it).
- **`AppKitTracerBridgeTests`.** They drive `observe(_:)` with events made in the test and
  `makeFirstResponder` on an off-screen window. No test follows the order of AppKit's own calls
  around a secret's field: `controlTextDidBeginEditing` on the first key, `controlTextDidEndEditing`
  when `releaseDismissedPanelFocus` moves the keyboard, and `dismantleNSView` calling
  `noteSecretFieldFocus(false)` while the secure editor may still be first responder. Their
  agreement was checked by reading the code. No test measures the checks that run inside the
  event monitor on a mouse-down, which walk the whole view tree before the click is delivered.
- **`WorkspaceReviewTests`.** They test the spine's span arithmetic, verify wording, row reuse and
  the inspector's width. None drops a computer while its Verify, settings sheet or receipt strip
  is open; the store's tests cover the reads, and the views were read.
- **`launch-traced.sh`** had no test. `repro/launch-traced-repro.sh` runs a copy of it beside a
  stand-in app that only sleeps, and could become its test.

## Hardening, not bugs

- **Name the fields that may be written, rather than the ones that may not.** Redaction by name
  is a denylist. The bridge and the store write only fixed names whose values are counts, ids,
  booleans and enum names. A `TraceEvent` built from a closed set of keys would make a secret's
  value impossible to pass by mistake, where today it is only unlikely.
- **Escape U+2028, U+2029 and the bidirectional controls** (U+202A–U+202E, U+2066–U+2069) in
  `TraceText.escaped` and in JSON lines. Python's `str.splitlines()` splits on the first two, and
  the others reorder a line in a terminal. No text a person or a computer chose reaches the trace
  today, so this matters only once one does.
- **Check `stop_cmd` before it kills.** It names two pids. Run long after the app and the engine
  have exited, it may kill whatever process now has those pids. `ps -p <pid> -o comm=` before the
  `kill` would avoid it.
- **Count the notice of a cut trace** in `capturedBytes`. Today it is written only when it fits
  and is then not counted. No later line follows it in the same run, so the bound still holds.
- **Fail before `mktemp -d`** where possible, so a failure leaves no empty run folder (as in L4).

## Plan challenges

- **`secret-never-written-down` should name the app's trace.** The property says a secret's value
  is never written to "the record, a log or an event". The trace file and the app's standard
  error, which `launch-traced.sh` saves as `app.log`, are logs too, and their rule lives only in
  `app/README.md`. Case: an agent that adds a trace point with a free-text field reads the plan,
  finds no word on the app's trace, and relies on redaction by name (T2). I would add the trace
  to the property's text and its check (a hostile test that types into `SecureSecretField` with
  tracing on), and say that a trace field is a count, an id or a name from the code. The
  off-screen tests of `AppKitTracerBridgeSecretFieldTests` call the bridge as AppKit would, but
  the order of AppKit's own calls around a secret's field is what the guarantee rests on. So the
  check belongs in the real app, in the `gui` role: type a known value through LCU into
  `silo.panel.secrets.valueField` with `--trace full`, then search the trace and `app.log` for the
  value and for one event per key.

## What was verified and what was not

Verified by a test or a run on this Mac:

- L1 to L4 by `repro/launch-traced-repro.sh` on a copy of the script beside a stand-in app, with
  no engine: 11 failing cases, and 4 control cases that pass.
- T1 and T2 by the two tests named above, failing on the audited tree.
- That `${#socket}` under `local LC_ALL=C` counts bytes on `/bin/bash` 3.2.57.
- That `pwd -P` on macOS gives a folder's name in its own case, and `stat -f '%d:%i'` finds the
  same folder through another case and through `/System/Volumes/Data`.

Verified by reading only:

- Everything under "What held", apart from what the existing tests check.

Not verified:

- The real app under LCU. Nothing here needed a window server, and the repository's rule keeps UI
  bugs for the `gui` role.
- That AppKit's secure field editor turns on secure event input at the same moment on every
  macOS version. The bridge does not depend on it alone.
- The engine's handling of a second engine on one data folder beyond reading its `flock`.
- The visual rules of `never-shown-as-a-fact` and `kinds-look-different` in the new views beyond
  their code: Verify, the Network lens's `host_reached` facts and the record's rails were read,
  not looked at.
