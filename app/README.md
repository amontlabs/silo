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

## Build and test

```sh
app/Scripts/bundle-app.sh debug
```

This builds `app/.build/Silo.app`. It is signed ad hoc, and its bundle identifier is
`com.silo.app`.

```sh
(cd app && swift test)
(cd app && swift test --filter SiloAppTests)
```

The second command runs one test target.

## Tracing

`AppTracer` records what the app does with its input, focus, panels and store. It is off by
default. When `SILO_TRACE` is not set, it does no work at all.

`SILO_TRACE` turns it on and takes one of these values:

- `debug` keeps a ring buffer of recent events, runs the invariant checks and prints to standard
  error.
- `full` keeps the ring buffer, runs the invariant checks and writes every event to the trace
  file as one JSON line.
- A comma-separated list of categories traces only those: `input`, `hitTest`, `focus`, `panel`,
  `store`, `invariants`. For example, `SILO_TRACE=focus,panel`.

These variables set where and how much it writes:

| Variable | What it sets | Default |
|---|---|---|
| `SILO_TRACE_FILE` | The file for the JSON lines and the state dumps. Setting it alone does not turn tracing on | none |
| `SILO_TRACE_MAX_EVENTS` | The most events written to the file. `0` or `none` removes the limit | `100000` |
| `SILO_TRACE_MAX_BYTES` | The largest the file grows. `0` or `none` removes the limit | `67108864` (64 MiB) |
| `SILO_TRACE_RING` | How many recent events the ring buffer keeps, from `1` to `4096` | `64` |

`kill -USR1 <pid>` appends the app's current state to the trace file. The app keeps running. The
dump holds the windows, the responder chain, a summary of the view tree, what each registered
dumper reports and the ring buffer.

An invariant check that fails does not stop the app. It writes the failure to the trace, adds one
to `failedChecks` and dumps the ring buffer. Each failure has one of these kinds:

| Kind | What failed |
|---|---|
| `assertion` | A condition the code states did not hold |
| `staleOverlayHit` | A click landed on an overlay that should be gone |
| `orphanedFirstResponder` | Keyboard focus is on a view that is no longer in the window |
| `topBarClickIntercepted` | A view other than the top bar took a click on the top bar |
| `panelLifecycleMismatch` | A panel was opened or closed out of order |
| `keyWindowLost` | The app's window stopped being the key window when it should not have |
| `secretRedactionViolation` | A secret's value was about to reach the trace |

The trace never holds a secret. What is typed in `SecureSecretField`, or in any
`NSSecureTextField`, is written as `<redacted>`.

## Launching the app traced

```sh
app/Scripts/launch-traced.sh --build --engine mock --trace full
```

This builds the app and `silo-e2e-engine`, starts the engine with a mock driver, then starts the
app with `SILO_TRACE=full`. Both use a new data folder under `/private/tmp`, so the owner's
computers are never touched. The script prints one `key=value` a line:

```text
app_pid=28320
engine_pid=28315
bundle_id=com.silo.app
run_dir=/private/tmp/silo-traced-UDZWeN
data_dir=/private/tmp/silo-traced-UDZWeN/d
trace_mode=full
trace_file=/private/tmp/silo-traced-UDZWeN/trace.jsonl
app_log=/private/tmp/silo-traced-UDZWeN/app.log
engine_log=/private/tmp/silo-traced-UDZWeN/engine.log
dump_cmd=kill -USR1 28320
stop_cmd=kill 28320 28315
```

The app and the engine keep running after the script exits. Run `stop_cmd` to stop them, then
remove `run_dir`. With `--wait`, the script stays until the app exits and then stops the engine.

`--engine local` starts the real `silo-engine` instead. With `--engine none`, the default, the
app connects to an engine already running on its data folder, or waits for one. `--data <dir>`
names the data folder. Its path must be short: `<dir>/run/engine.sock` fits in 103 bytes.
`--live-data` uses the owner's own `~/Library/Application Support/Silo`. Pass it only when the
owner asks. `app/Scripts/launch-traced.sh --help` lists every option.

## Driving the app with LCU

Agents drive `Silo.app` through LCU (`~/.local/share/lcu/current/bin/lcu`). They do it in the
`gui` role, from `atelier agents`.

LCU controls an app only once the owner allows it. The owner allows `Silo.app` once with:

```sh
~/.local/share/lcu/current/bin/lcu apps allow com.silo.app
```

It asks for Touch ID or the login password. `lcu apps revoke com.silo.app` takes the permission
back.

An agent always starts the app with `launch-traced.sh`, on its own data folder, or works on
throwaway `e2e-*` computers. It never drives the owner's own computers.

LCU finds the app's controls by their accessibility identifiers:

| Identifier | Control |
|---|---|
| `silo.topBar.overview` | The top bar's overview button |
| `silo.topBar.newComputer` | The top bar's new computer button |
| `silo.topBar.secrets` | The top bar's secrets button |
| `silo.topBar.jumpTo` | The top bar's jump to button |
| `silo.topBar.connection` | The top bar's connection status |
| `silo.panel.secrets` | The secrets panel |
| `silo.panel.secrets.add` | The secrets panel's add button |
| `silo.panel.secrets.close` | The secrets panel's close button |
| `silo.panel.newComputer` | The new computer panel |
| `silo.panel.jumpTo` | The jump to panel |
| `silo.panel.backdrop` | The backdrop behind an open panel |
| `silo.switcher.layer` | The layer of the computer switcher |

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
