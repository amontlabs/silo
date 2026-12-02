# The `silo` command and the engine attacked, 1 December 2026

## Executive verdict

The command's escaping, its parser, its exports and the read client that opens no session held
against everything thrown at them. The audit confirmed 4 bugs, each with a failing reproducer:
two in what the command and the client say when something goes away (the terminal, the engine,
the reader of the output), one in how the prompt ends a value, and one gap in the host check
fixed on 30 November. Six hardening items of the 30 November audit are still open, and two new
ones need the owner.

| Severity | Count | Bugs |
|---|---|---|
| Critical | 0 | |
| High | 0 | |
| Medium | 2 | CLI-AUDIT-3 (a cut value stored as a secret), CLI-AUDIT-2 (a call never sent reported as an unknown outcome) |
| Low | 2 | CLI-AUDIT-1 (`engine follow` deaf to signals while its output is not read), CLI-AUDIT-4 (one-label names and non-public addresses taken as hosts) |

### Fixed in the follow-up commit

| Bug | Fixed | Where |
|---|---|---|
| CLI-AUDIT-3 | Yes: a line the terminal ended before Enter is `read_failed`, never a value | `command/secret_input.zig` |
| CLI-AUDIT-2 | Yes: `EngineUnreachable` until a whole frame of the call was written, `OutcomeUnknown` after | `client/client.zig`, `Client.send` |
| CLI-AUDIT-1 | Yes: a signal that comes while `engine follow` writes ends it at once with 0; a write after a stop prints nothing | `command/command.zig` |
| CLI-AUDIT-4 | Yes: a host has two labels or more, and `publicIpv4` refuses the five ranges; the fuzz oracle is written from IANA's registry | `core/input.zig`, `test/fuzz_test.zig` |
| Items 1, 5, 6, 9, 11, 12, D1, D2 | No: each needs a decision or a design (below) | |

After the fixes, in `engine/`:

| Command | Result |
|---|---|
| `zig build test -Dtest-filter=CLI-AUDIT --summary all` | 12/12 tests passed, the four reproducers among them |
| `zig build test --summary all` | 48/50 steps succeeded, 457/459 tests passed (1 skipped, as before, and 1 failed). The one failure was the schema test's sample host `x`, one label: it now uses `x.org` |
| `zig build test-command --summary all`, after that change | 26/26 passed |
| `zig build check-source` | passed |
| `zig build sim -Dseeds=4 -Dsteps=20000`, and `sim-tiny` the same | every law held |
| Live, the rebuilt `silo` | `secrets add` with the engine killed during the wait exits 3, `engine_unreachable`; `engine follow` behind a stalled reader ends on SIGTERM with 0 |

- **Audited commit:** `4f4592326` (`main` after the merge of `feat/silo-command-v2`), on the
  branch `audit/silo-cli-hardening`.
- **Machine:** arm64 Mac, Darwin 25.5.0, Zig 0.17.1.
- **Method:** the code of `engine/src/command/`, `client/client.zig`, `loop/server.zig`,
  `io/printable.zig`, `io/default_data.zig`, `core/input.zig` and the parts of `io/sys.zig` the
  command uses was read in full. Everything was then tried live: `silo` against
  `silo-e2e-engine` (the real loop with the mock driver), which lets a test write links and
  record lines as a program inside a computer would, through a FIFO. The reproducers run in
  `zig build test`.

## Confirmed bugs

Each reproducer is a test named `CLI-AUDIT-n`. On the audited tree:

```
$ cd engine && zig build test -Dtest-filter=CLI-AUDIT --summary all
error: 'core_test.test.CLI-AUDIT-4: a name of one label and an address no one reaches from the internet are refused as a host' failed:
       taken as a host: ip6-localhost
error: 'command_test.test.CLI-AUDIT-1: a signal stops engine follow while nothing reads what it prints' failed:
       engine follow is still running 3 s after SIGTERM
error: 'command_test.test.CLI-AUDIT-2: a call the engine was gone for before it could be written was never sent, and says so' failed:
       expected error.EngineUnreachable, found error.OutcomeUnknown
error: 'command_test.test.CLI-AUDIT-3: a terminal that hangs up while a value is typed gives no value' failed:
       expected error.ReadFailed, found { 103, 104, 112, 95, 104, 97, 108, 102 }
Build Summary: 47/50 steps succeeded (2 failed); 8/12 tests passed (4 failed)
```

The bytes CLI-AUDIT-3 found are `ghp_half`: the half of a value typed before the terminal went
away.

### CLI-AUDIT-3. Medium: a terminal that hangs up while a value is typed stores what was typed so far as the secret

- **Where:** `engine/src/command/secret_input.zig:328-349`.
- **Cause:** the prompt reads a key at a time. A `read` that returns 0 bytes, which a terminal
  that hung up gives, sets `hung_up` and leaves the loop with the line still `.typing`. The
  switch after it treats `.typing` as a line that ended (`.typing, .ended => {}`), so the bytes
  typed so far are returned as the value. `secrets add` sends them to the engine.
- **When:** the terminal window closes, an SSH connection drops, or a program that drives the
  prompt through a pty closes it, before Enter. The shell's SIGHUP usually ends `silo` too, but it
  comes from the shell, after the kernel already woke the read: the call can be sent first. Under
  `nohup`, or any parent that ignores SIGHUP, it is always sent.
- **What it costs:** a secret holds a value nobody confirmed, and Silo sends it to the secret's
  hosts as the user's credential. Nothing says it was cut.
- **Reproducer:** `engine/test/command_test.zig`, "CLI-AUDIT-3": the prompt reads a pty, the test
  types `ghp_half` without Enter and closes the master.
- **Fix:** a line the terminal ended before Enter is no value: `error.ReadFailed`, which the
  command says as `read_failed` ("The secret's value could not be read."), exit 2.

### CLI-AUDIT-2. Medium: a call never written to the engine is reported as having an unknown outcome

- **Where:** `engine/src/client/client.zig:552-553`, and `:600`.
- **Cause:** `Client.send` sends a call again after every drop. When it cannot connect again it
  returns `OutcomeUnknown`, whether or not a whole frame of the call was ever written
  (`last_sends`). The same holds when every try fails to write the frame. `OutcomeUnknown` says,
  by its own documentation and the C header's, that the call was sent and may have been carried
  out.
- **When:** the engine stops between `Client.open` and the call. `silo secrets add` opens its
  session first and then waits for the value to be typed: an engine that restarts during that wait
  turns every such call into an unknown outcome. Live, with the engine killed during the wait:

  ```
  {"v":2,"error":"outcome_unknown","exit":2,"message":"The call was sent and the engine went away before it answered: it may or may not have been carried out. Look before you send it again."}
  ```

- **What it costs:** the user, the app (`SILO_OUTCOME_UNKNOWN`) and scripts are told to look
  before sending again a call the engine never received. A script that tells exit 3 (no engine,
  safe to retry) from exit 2 gets the wrong one. It is the other half of the 30 November bug M:
  M reported a call carried out as refused, this reports a call never sent as maybe carried out.
- **Reproducer:** `engine/test/command_test.zig`, "CLI-AUDIT-2": a client opens its session on a
  `FakeEngine`, the engine stops, and the next call must fail with `EngineUnreachable`.
- **Fix:** an outcome is unknown only once a whole frame of the call was written
  (`last_sends > 0`); before that, `EngineUnreachable`. `noteUnresolved` already keeps the number
  for the next call in that case.

### CLI-AUDIT-1. Low: `engine follow` ignores SIGINT, SIGTERM and SIGHUP while what it prints is not read

- **Where:** `engine/src/command/command.zig:207-216` (`onSignal`), `:191-195` (`FdWriter.put`),
  `engine/src/io/sys.zig:115-126` (`writeAll`).
- **Cause:** while `engine follow` runs, a signal only sets `stop` and shuts the engine's
  connection, so the loop ends at its next look. When standard output is a pipe or a terminal
  nobody reads, the command waits in `write`. The signal interrupts it, `sys.writeAll` takes
  `EINTR` as a reason to write again, and the write waits again. The loop never gets its look.
- **When:** `silo engine follow --json > fifo` whose reader stalled, `| grep` behind a stopped
  pager, or a terminal stopped with Ctrl-S. `timeout`, a supervisor or a test harness that sends
  SIGTERM cannot stop it: only SIGKILL does. Live, sampled after three signals:

  ```
  main → command.run → calls.act → calls.follow (calls.zig:740) → Io.Writer.defaultFlush → command.FdWriter.drain (command.zig:176) → write
  ```

- **Reproducer:** `engine/test/command_test.zig`, "CLI-AUDIT-1": a `FakeEngine` sends 6,000
  events, nothing reads the command's standard output, and SIGTERM must end it within 3 s.
- **Fix:** the handler ends the process at once when the signal comes while the command writes
  to its output (`_exit(0)`, as `engine follow` ends after a signal); a write that starts once a
  stop was asked writes nothing.

### CLI-AUDIT-4. Low (latent): a name of one label, and addresses no one reaches from the internet, pass `validHost`

- **Where:** `engine/src/core/input.zig:341-388` (`validHost`, `publicIpv4`).
- **Cause:** `validHost` says it refuses "loopback, private, link-local and other local names
  and addresses", and the command's help says "never this Mac, a local name or a private
  address". It takes any name of one label, and `publicIpv4` misses five ranges IANA's
  special-purpose registry marks as not reachable from the internet. Live, every one of these was
  added with `silo network allow_host`:

  | Taken | Why it is local |
  |---|---|
  | `ip6-localhost`, `ip6-loopback` | loopback in a Linux hosts file |
  | `broadcasthost` | 255.255.255.255 in the Mac's hosts file |
  | `router`, the Mac's own name | one label: found by the search domains or the hosts file, never by a public resolver |
  | `198.18.0.1` (198.18.0.0/15) | benchmarking range; proxies on a Mac that make up addresses for names (fake-IP mode) use it, so it reaches a program on the Mac |
  | `192.0.0.8` (192.0.0.0/24), `192.0.2.1`, `198.51.100.7`, `203.0.113.9` | IETF protocol assignments, and the three documentation ranges |

- **What it costs:** nothing today: no computer reaches any host until the network boundary is
  built, and `device-out-of-reach` already decides that a lookup answered with a private address
  does not open it. It is defence in depth, as A was.
- **Not a bug of this check:** a public name that resolves to a local address
  (`127.0.0.1.nip.io`), and names under suffixes kept for private use (`.internal`,
  `.home.arpa`, `localhost.localdomain`). No check of the text can see the first, and the second
  is a list with no end. Both belong to the check at lookup time (see Plan challenges).
- **Reproducer:** `engine/src/core_test.zig`, "CLI-AUDIT-4".
- **Fix:** a host has at least two labels, and `publicIpv4` refuses the five ranges. The fuzz
  oracle `checkHost` in `test/fuzz_test.zig` held the same incomplete list as the code, so it
  could not catch this: it is now written from the registry's blocks by prefix and length. The
  app's own fake engine already refuses a host with no dot
  (`app/Tests/SiloAppTests/FakeEngine.swift:616`): the engine now agrees with it.

## The fixes of 30 November, tried for a way around them

| Fix | Tried | Holds? |
|---|---|---|
| A, `validHost` | hex, octal, fewer parts, digit-first last label, `0x7f000001`, trailing dot, port, wildcard, upper case, bracketed and zone-id forms (refused by the label rule) | Holds for spellings of an address. One-label names and five non-public ranges pass: CLI-AUDIT-4 |
| Bundle overwrite protection | non-empty directory, a directory with `diffs.json` as a link to `/etc/hosts`, the data directory by another case (`D1`), through a link, a link as the file, a FIFO, `/dev/null`, `/`, `..`, `run/` | Holds. A directory that holds only files named as a bundle's is replaced, as its rule says: see Plan challenges |
| G, receipt Markdown | backticks of every length, `|`, `<script>`, `</details>`, a newline and `## Facts` in a report, a host that closes its table cell | Holds: code spans widen their fence, `|`, `<` and newlines are escaped inside them |
| L, URL redaction | a secret's value in a URL; a URL of 1024 bytes holding it | Holds: the value is replaced by `silo-secret-1`; the URL too long once redacted is dropped; the value is in no file |
| M and N, client retries | read of the code and the C tests `AUDIT-M`; a call whose engine was gone before it was written | M and N hold. Their neighbour, a call never written, is CLI-AUDIT-2 |
| K, followers | read of `roomForFollower` and `followers_max`; 3,000 events to a follower | Holds. Peers that keep a frame half sent are never evicted (see hardening 7) |
| Item 2, a read with no memory stops the engine | read of `closeOutOfMemory` and its test | Fixed: the connection is closed and the engine goes on |
| `oom_test` blind spot | read | Narrowed: the client and the command now run against a live engine with every allocation failed. The server's socket path is still not run |

## The 30 November hardening items still open

| Item | State on `4f4592326` | Needs |
|---|---|---|
| 1. Reads cost the whole record | Unchanged: `recorder.queryWithSys` (`recorder.zig:745-826`) reads every segment from the first for each page. `silo record query` reads every page through the read client, so reading a record whole costs its square | An index or a resumable position (owner's order) |
| 5. Callback port any but 0 | Unchanged. Live: `link 1 https://example.com/login?redirect_uri=http://127.0.0.1:22/cb 22` is pending, and approving it opens port 22 on the Mac | A decision: a `redirect_uri` with no port means port 80, so refusing ports below 1024 refuses real sign-ins |
| 6. Observations flush one by one | Unchanged | A rate limit in the driver |
| 9. `follow_mutex` and reconnects | Partly fixed: the wait is outside the lock. `followerOf` and `poll` still connect and read the whole state under it (`c.zig:620-636`, `:698-704`): a snapshot waits up to the 30 s I/O timeout behind an engine that is slow, not behind one that is gone | Low; a reconnect off the lock |
| 11. A secret whose value is in an old line | Unchanged, and wider than said: live, a secret whose value sits in one old report makes `record query`, `receipts get` and `receipts export` of that computer all refuse with `not_allowed` while the secret lives. The message names exports and calls from inside a computer, not this | A decision (Plan challenges) |
| 12. Sessions carry no origin | Unchanged; no socket inside a computer in MVP | Before callers inside computers |

Two new items need a decision too:

- **D1, latent: a record line longer than a page stops `record query` there.** A page holds
  60,000 bytes (`api.RecordText`) and a line up to 1 MiB (`segment.line_size_max`). The engine
  refuses a page with no line and a next line with `source_full` (`server.zig:1117`): every line
  after a long one is out of reach of `silo record query` and `silo_record_query`, unless
  `--after` already names the long line or a later one. Live, with a 61,000-byte report written through `silo-e2e-engine`, the
  query printed the 4,313 rows before it and exited 1 with `source_full`; the fact written after
  it was never printed. Today only the test harness writes such a line; reports from inside a
  computer will.
- **D2: an export's path is checked, then written by name.** `unsafeDest` (`server.zig:1569`)
  checks each directory of the path without following links, then `writeExportFile` and
  `writeBundle` write through the path again. A directory swapped for a link in between sends the
  file, or the bundle's swap, where the link points. Only a process of the same user can do that
  today. Once a computer's files are shared with the Mac, a program inside could. Writing through
  directory descriptors (`openat` with `O_NOFOLLOW` at each step) closes it.

## Blind spots in `engine/test/`

- **The command's output is always read.** Every `engine follow` test reads what it prints, so
  none sees it wait in a write (CLI-AUDIT-1).
- **"The engine went away" means after the call was sent.** The `AUDIT-M` tests and the rebuild
  tests all use an engine that took the frame. None stops the engine between a session and its
  first call (CLI-AUDIT-2).
- **The prompt never sees the terminal end.** Its tests cover pastes, marks, Ctrl keys, signals
  and SIGPIPE, never a read of 0 bytes (CLI-AUDIT-3).
- **The host check's oracle shares the code's list.** `checkHost` in `fuzz_test.zig` names the
  same local ranges as `publicIpv4`, so fuzzing could only confirm them (CLI-AUDIT-4). An oracle
  is worth something only when it comes from elsewhere: here, IANA's registry.
- **No record line longer than a page, and no vault against lines out of the ring** (D1, item 11).
- **The server's socket path under failed allocations** is still not run (`oom_test.zig`'s
  header says so).

## Hardening recommendations, by priority

1. **Keep every record readable** (item 11, D1). Reading the record is what the command is for;
   today one old line can close a whole computer's record and its receipts.
2. **Reads that cost the whole record** (item 1), before any feature writes many lines.
3. **Write exports through directory descriptors** (D2), before a computer's files are shared
   with the Mac.
4. **Decide the callback ports** (item 5).
5. **Put the terminal back on SIGTSTP, and set it again on SIGCONT.** Ctrl-Z is a byte at the
   prompt, but a `kill -TSTP` from elsewhere stops `silo` with the echo off and the terminal raw.
6. **Reconnect a follower off `follow_mutex`** (item 9).
7. **Peers that keep a frame half sent hold their slot.** `freeSlot` (`server.zig:431`) never
   closes a connection mid-frame; 64 peers that send one byte every few seconds keep every caller
   out. Only a process of the same user can, so it is low.
8. **Say `not_allowed` for what it is.** A read refused because its answer would hold a secret's
   value is told "an export inside the engine's data, through a link, or over a directory…"
   (`failure.zig`, `aboutCode`).
9. **A relative `$SILO_DATA` or `$HOME` is taken from the current directory**
   (`io/default_data.zig:34-42`). The engine's peer check keeps it safe, but `$XDG_DATA_HOME`'s
   rule (relative is not taken) should hold for all three.

## Plan challenges

- **`device-out-of-reach` and the host check.** `validHost` checks text. It cannot see a public
  name that points at a local address (`127.0.0.1.nip.io`), nor every suffix kept for private use.
  The guarantee rests on the check at lookup time, and the decision should say so, and say that
  "private" means every range IANA marks as not reachable from the internet, after a lookup too.
  On a Mac, 198.18.0.0/15 is where proxies in fake-IP mode answer: an address from that range
  reaches a program on the Mac.
- **`secret-values` and old lines (item 11).** A value already in the record makes that record
  unreadable for as long as the secret lives. The options: refuse the `secrets.add` when the value
  is in the record (a read of the whole record per add), or let a read hand out such a line with
  the placeholder in place of the value. The second changes what `record-queried-with-ordinary-tools`
  hands out, a line "as stored", and the line's hash no longer matches what was handed out.
  Recommended: the first, with the read already done at start (`recorder.zig:175-323` reads every
  segment) kept as an index of the values' digests.
- **`record-queried-with-ordinary-tools` and long lines (D1).** It promises every line can be read
  with ordinary tools. A line longer than a page cannot be. Either the record holds no line longer
  than a page, cut or refused when written, or a page may carry one long line in parts.
- **What makes a directory "an earlier bundle".** The rule `receipts export --help` states takes
  a directory that holds only files named `receipt.md`, `record.jsonl` and `diffs.json` for a
  bundle, and replaces it. A directory of a user's own notes named `receipt.md` is replaced
  without a word. A file only Silo writes, such as `.silo-bundle`, would tell them apart.

## What was verified, and what was not

Verified, live against `silo-e2e-engine` unless said otherwise:

- **Escaping.** Record lines holding OSC 52, CSI, `\r\n` followed by a forged `fact` row, U+202E,
  NUL and tab print escaped as text, and as JSON with `--json`; a word of the command line holding
  ESC, a byte that is no UTF-8, U+202E and a newline is escaped in the error, as text and inside
  the JSON line; a path holding ESC is escaped in "The engine wrote the receipt at".
- **`never-shown-as-a-fact`.** A report of the kind `gap` prints as `report, unverified`, never
  under Gaps; a line that does not read prints as a report; `receipts get` lists facts and gaps
  apart, and the Markdown export puts reports under "Reports (unverified)".
- **The parser.** Ids of 0 and past `u64`, `--limit` past `u32`, times past what an `i64` of
  nanoseconds holds, `--kind` eight times, a flag twice, `--json=1`, `--data ""`,
  an unknown group holding escapes. A secret's value is never repeated: `--value`, `--value=`,
  `--value-fd <value>`, a value as an extra argument, after `--`, as a host.
- **Exports.** Everything in the bundle row above; a file written is mode 0600 and replaces the
  file there in one rename.
- **The read client.** Code read: it never registers (`comptime` checks and the tests that count
  sessions), stays pinned to its history, refuses a page that does not move on, stops at
  `pages_max`, and never sends again an export written to a file. The server answers reads only
  after `hello` and only in its own history.
- **The prompt.** Code read: paste marks, the drain, `TCSAFLUSH` throwing away what is left, the
  buffers wiped on every way out, SIGPIPE putting the terminal back. Live: a value given through
  a descriptor while the engine was killed reached no file of the engine.
- **The four bugs**, each by a test that fails on `4f4592326`.

Not verified:

- Linux. Everything ran on one Mac.
- The real `silo-engine` with a real driver: the live runs used the mock driver. No computer, no
  network boundary, no shared folder.
- `zig build test-fuzz --fuzz`, the simulators' long sweeps, and `loop-sim` were not run.
- The C interface under a slow engine (item 9) was read, not run.
- A terminal stopped with Ctrl-S under `engine follow` (CLI-AUDIT-1 was shown with a pipe).
