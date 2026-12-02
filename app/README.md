# The Mac app

This folder holds `Silo.app`, the Mac app, and the scripts that build it, run it with tracing on
and let an agent drive it.

## What is here

| Where | Holds |
|---|---|
| `Sources/CSiloClient` | The C interface to the engine's client library, `libsilo_client.a` |
| `Sources/SiloClient` | The Swift client that talks to the engine through that library |
| `Sources/SiloAppCore` | The store, the view models and `AppTracer` |
| `Sources/SiloAppUI` | The SwiftUI and AppKit views, `AppKitTracerBridge` and the accessibility identifiers |
| `Sources/SiloApp` | The `@main` entry point, which only starts the app |
| `Scripts/build-engine-lib.sh` | Builds the engine's library and `silo-engine` into `app/.zig-out` |
| `Scripts/bundle-app.sh` | Builds `app/.build/Silo.app` |
| `Scripts/launch-traced.sh` | Starts `Silo.app` with tracing on and data of its own |
| `Tests/SiloClientTests` | Tests of the Swift client |
| `Tests/SiloAppTests` | Tests of the store and the view models |
| `Tests/SiloE2ETests` | Tests that run the app's client against a real engine program |
| `Tests/SiloTestSupport` | Helpers the test targets share |

## Build and test

```sh
app/Scripts/bundle-app.sh debug
```

This builds `app/.build/Silo.app`. It is signed ad hoc, and its bundle identifier is
`com.silo.app`.

On a fresh checkout, `swift test` needs the engine's library first:

```sh
app/Scripts/build-engine-lib.sh
```

`SiloE2ETests` also needs the mock engine, `silo-e2e-engine`:

```sh
(cd engine && zig build e2e-engine --prefix ../app/.zig-out)
```

Then:

```sh
(cd app && swift test)
(cd app && swift test --filter SiloAppTests)
```

The second command runs one test target.

## Tracing

`AppTracer` records what the app does with its input, focus, panels and store. It is off, and
does no work, until `SILO_TRACE` turns it on. `SILO_TRACE` takes one of these values:

| Value | What it does |
|---|---|
| `debug`, `1`, `true`, `on` or `yes` | Keeps a ring buffer of recent events, runs the invariant checks and prints to standard error |
| `full` or `all` | Does the same and also writes every event to the trace file as one JSON line |
| `off`, `0`, `false`, `no` or `disabled` | Turns tracing off |
| A comma-separated list of categories | Traces only those: `input`, `hitTest`, `focus`, `panel`, `store`, `invariants`. For example, `SILO_TRACE=focus,panel` |

Any other value turns tracing off.

These variables set where and how much it writes:

| Variable | What it sets | Default |
|---|---|---|
| `SILO_TRACE_FILE` | The file for the JSON lines and the state dumps. Setting it alone does not turn tracing on | none |
| `SILO_TRACE_MAX_EVENTS` | The most events written, to the file and to standard error together. `0` or `none` removes the limit | `100000` |
| `SILO_TRACE_MAX_BYTES` | The most bytes written, to the file and to standard error together. `0` or `none` removes the limit | `67108864` (64 MiB) |
| `SILO_TRACE_RING` | How many recent events the ring buffer keeps, from `1` to `4096` | `64` |

The app opens `SILO_TRACE_FILE` to append, with mode `0600`, and makes its missing folders with
mode `0700`. It refuses a link, symbolic or hard, a named pipe, a file another user owns and a
file that the group or other users can read. A refused file is reported as `writeFailed` in the
trace, and the app keeps running.

`kill -USR1 <pid>` writes the app's current state, and the app keeps running. This works only
while `SILO_TRACE` turns tracing on. With tracing off, the app does not handle `SIGUSR1`, and the
signal ends the app as it does any macOS program. The state goes to `SILO_TRACE_FILE`, or to
standard error when `SILO_TRACE_FILE` is not set, as with `SILO_TRACE=debug`. The app writes at
most one dump a second: a signal that comes sooner is dropped. The dump holds the main window and
its first responder, a summary of its view tree, the shell's panels and the frames of the top
bar's controls, the store, and the ring buffer.

An invariant check that fails does not stop the app. It writes the failure to the trace, adds one
to `failedChecks` and dumps the ring buffer. Each failure has one of these kinds:

| Kind | What failed |
|---|---|
| `assertion` | A condition the code states did not hold |
| `staleOverlayHit` | A panel's backdrop is still in the window once the panel has closed and settled, or a click landed on one after it settled while no panel is open |
| `orphanedFirstResponder` | Keyboard focus is on a view that is hidden (itself or by a view it is part of), detached from the window, in an unrelated window, or in a child window that is hidden or no longer attached |
| `topBarClickIntercepted` | A click inside one of the five top bar controls (Overview, New computer, Secrets, Jump to, Connection) went to the window's drag area, to the title bar outside the content, or to a backdrop that has settled |
| `panelLifecycleMismatch` | A short time after a change, the panels or the computer switcher on screen differ from the ones `ShellState` shows |
| `keyWindowLost` | Right after Escape closed a panel, the visible window is no longer the key window while the app is active |
| `secretRedactionViolation` | A secret's value was about to reach the trace |

The trace never holds a secret. While a `SecureSecretField` or an `NSSecureTextField` has the
keyboard focus, `AppTracer` knows it through `setSecretFieldActive`. What is typed then is written
as `<redacted>` in events, in failures and in state dumps. A value under a key that names a
secret, such as `password` or `Secret-Value`, is always written as `<redacted>`, whatever its case
or punctuation.

While a secret's field has the keyboard, the trace does not say how the secret is typed. It
records Escape, Return and Tab, without their modifiers and without whether the key repeats. Any
other key leaves at most one `input.secretInput` event for the whole time the field has the
keyboard, with no count of keys. No change of a modifier key is recorded. A dump of the view tree
lists an `NSSecureTextField` but nothing inside it, and never the width of its editor, which grows
with what is typed.

## Launching the app traced

```sh
app/Scripts/launch-traced.sh --build --engine mock --trace full
```

This builds the app and `silo-e2e-engine`, starts the engine with a mock driver, then starts the
app with `SILO_TRACE=full`. Both use a new data folder, so the owner's computers are never
touched. The script makes that folder under `$ATELIER_TMP` when its path is short enough and
outside the owner's data, else under `/private/tmp`. It prints one `key=value` a line:

```text
app_pid=28320
engine_pid=28315
bundle_id=com.silo.app
app_bundle=/path/to/repo/app/.build/Silo.app
run_dir=/private/tmp/silo-traced-UDZWeN
data_dir=/private/tmp/silo-traced-UDZWeN/d
trace_mode=full
trace_file=/private/tmp/silo-traced-UDZWeN/trace.jsonl
app_log=/private/tmp/silo-traced-UDZWeN/app.log
engine_log=/private/tmp/silo-traced-UDZWeN/engine.log
dump_cmd=kill -USR1 28320
stop_cmd=kill 28320 28315
cleanup_cmd=rm -rf /private/tmp/silo-traced-UDZWeN
```

The app and the engine keep running after the script exits. Run `stop_cmd` to stop them. Then
run `cleanup_cmd`, which removes `run_dir` and nothing else. With `--wait`, the script stays
until the app exits, stops the engine and exits with the app's status. It keeps `run_dir`, so
the trace can still be read.

The script starts `Silo.app/Contents/MacOS/Silo` itself, not through `open`, so the app keeps
the environment and the pid the script gives it. Run it from a shell that may start desktop
apps, such as an agent's shell in the `gui` role or the owner's terminal. A restricted shell
cannot start it.

`--engine local` starts the real `silo-engine` instead. With `--engine none`, the default, the
app connects to an engine already running on its data folder, or waits for one. `--data <dir>`
names the data folder. Its path must be short, whatever `--engine` is: `<dir>/run/engine.sock`
fits in 103 bytes. An accented letter counts as two bytes. `--data` may not name the owner's
data or a folder in it, with any engine, nor a symbolic link to a folder that does not exist,
nor a folder whose `run` or `run/engine.sock` is a symbolic link. `--trace-file` may not name a
file in the owner's data, even with `--live-data`.

`--live-data` uses the owner's own data: `$SILO_DATA` when it is set, else
`~/Library/Application Support/Silo`. It is the only way to the owner's data. Pass it only when
the owner asks. The script refuses `--engine mock` with `--live-data`.

The script finds the owner's data as the disk does, even before the folder exists: through a
link, a name in another case or another Unicode form, or `/System/Volumes/Data`. It guards the
folder under the home the system knows for the user as well as the one under `$HOME`, which may
name another folder.

`--trace` takes the values of `SILO_TRACE` above, and the script refuses any other word. With
`--trace off`, the script prints no `dump_cmd`: `SIGUSR1` ends an app that does not trace.

`app/Scripts/launch-traced.sh --help` lists every option.

## Driving the app with LCU

Agents drive `Silo.app` through LCU (`~/.local/share/lcu/current/bin/lcu`). They do it in the
`gui` role, from `atelier agents`.

LCU controls an app only once the owner allows it. Once `app/.build/Silo.app` is built, the owner
allows it once by passing the bundle path:

```sh
~/.local/share/lcu/current/bin/lcu apps allow app/.build/Silo.app
```

Pass the `.app` path rather than `com.silo.app`: LCU treats any argument ending in `.app` as a
bundle path, so `com.silo.app` fails unless a folder with that name exists. The command reads
`com.silo.app` from `Contents/Info.plist` and asks for Touch ID or the login password.
`~/.local/share/lcu/current/bin/lcu apps revoke com.silo.app` takes the permission back.

An agent always starts the app with `launch-traced.sh`, on its own data folder, or works on
throwaway `e2e-*` computers. It never drives the owner's own computers unless the owner asks.

To connect from LCU, pass the `app_bundle` path that `launch-traced.sh` printed
(`cua.getApp(app_bundle)`). Several worktrees can hold a built `Silo.app` with `com.silo.app`,
making the bundle identifier ambiguous. Before calling `cua.getApp(app_bundle)`, check that
`app_pid` (and `engine_pid`, if printed) is still running. Otherwise LCU starts an untraced copy
against the default data folder.

LCU finds the app's controls by their accessibility identifiers:

| Identifier | Control |
|---|---|
| `silo.topBar` | The top bar |
| `silo.topBar.overview` | The top bar's overview button |
| `silo.topBar.newComputer` | The top bar's new computer button |
| `silo.topBar.secrets` | The top bar's secrets button |
| `silo.topBar.jumpTo` | The top bar's jump to button |
| `silo.topBar.connection` | The top bar's connection status |
| `silo.topBar.others` | The top bar's button for the other computers |
| `silo.topBar.switcher` | The top bar's computer switcher button |
| `silo.topBar.tab.<id>` | The top bar's tab of the computer `<id>` |
| `silo.panel.secrets` | The secrets panel |
| `silo.panel.secrets.add` | The secrets panel's add button |
| `silo.panel.secrets.close` | The secrets panel's close button |
| `silo.panel.secrets.nameField` | The new secret's name field |
| `silo.panel.secrets.valueField` | The new secret's value field |
| `silo.panel.secrets.hostsField` | The new secret's hosts field |
| `silo.panel.secrets.cancelAdd` | The button that cancels adding a secret |
| `silo.panel.secrets.submitAdd` | The button that adds the secret |
| `silo.panel.newComputer` | The new computer panel |
| `silo.panel.newComputer.close` | The new computer panel's close button |
| `silo.panel.newComputer.nameField` | The new computer's name field |
| `silo.panel.newComputer.cancel` | The new computer panel's cancel button |
| `silo.panel.newComputer.create` | The new computer panel's create button |
| `silo.panel.jumpTo` | The jump to panel |
| `silo.panel.jumpTo.field` | The jump to panel's search field |
| `silo.switcher.list` | The list of the computer switcher |
| `silo.toast.overlay` | The layer that shows toasts |
| `silo.menuBar.deck` | The deck in the menu bar |

The backdrop behind an open panel has no identifier: it is hidden from accessibility.

## Debugging the app's interface

Focus, window activation, hit testing, menu shortcuts and the hidden title bar depend on the
window server. A script that runs the app's code in its own process, from an agent's shell, does
not get the same events from it. So a bug of this kind is reproduced only in the real app:

1. Build it with `app/Scripts/bundle-app.sh debug`.
2. Start it with `app/Scripts/launch-traced.sh --engine mock --trace full`.
3. Drive the steps of the bug through LCU, in the `gui` role.
4. Run `dump_cmd`, then read the trace file and the dump.

Do not link `app/.build/debug/*.o` into a throwaway `swiftc` script to reproduce such a bug. Do
not send it events with `NSApp.sendEvent` either.

Stop and ask the owner when LCU is missing or not allowed for `Silo.app`. Do the same when the
bug does not show after two or three tries in the real app. Give the owner the command to run on
their screen:

```sh
app/Scripts/launch-traced.sh --build --engine mock --trace full
```

Ask them to send back the trace file it prints. Name the parts of the code you suspect, with the
file and the line.
