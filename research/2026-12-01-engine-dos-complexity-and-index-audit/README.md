# What a read costs the engine, and an index of the record (1–2 December 2026)

The engine answers every read on its one thread. This report measures what reads cost on
`main` at `2b847a3b7`, lists every place in `engine/src/` where a client or a program inside a
computer can make the engine work or hold memory out of proportion to what it asks, and sets out
an index of the record kept in memory only, which changes no byte of the record's files. The
first hardening item of the audit of 30 November
([`2026-11-30-engine-adversarial-audit`](../2026-11-30-engine-adversarial-audit/README.md), item 1)
is confirmed on current `main`. The branch `fix/engine-dos-indexing` builds the index, and fixes
the vault's and the export's costs below; "After the fix" has the same measures again.

## Verdict

- **Confirmed: a read costs the whole record.** On a record of 80,000 lines (24 MiB), one page of
  100 lines takes 163 ms of the engine's thread, and reading the whole record through the client
  takes 72.6 s. One `checkpoints.list`, `receipts.list` or `receipts.get` takes about 290 ms and
  makes the engine hold 330 to 365 MiB at once. Four times the lines cost 9 to 17 times the
  time for the whole record (two runs), and about 4 times for each read; the memory grows with
  the record.
- **A client can stack reads.** The loop reads up to 16 frames from each connection in one turn,
  and up to 64 connections. While one client paged through the record of 80,000 lines, a second
  client's `engine.status` waited up to 382 ms.
- **Two more costs grow faster than what is asked.** Checking a page for secrets' values costs
  every string of the page times every secret, and each check encodes the value again and wipes
  46 KiB: with 64 secrets held, one full page costs 139 ms instead of 44 ms. A receipt's export
  adds up bytes per host by a linear search: 80,000 lines of distinct hosts take 7.9 s to
  render, against 24 ms for one host.
- **What the fix is.** The scope's writer already reads every line at the start and writes every
  line after. It notes where its lines are, in blocks of about 64 KiB, with the hash each block
  starts after. A read then reads only the blocks that hold its page, checked against those
  hashes. The server keeps, per computer, the checkpoints its record shows taken and where their
  lines are, so a list or a receipt reads only the lines it hands out. Nothing is written: the
  files stay the same, byte for byte, and the next start makes the index again from them.
- **After the fix, at 80,000 lines.** A page takes 0.9 to 1.0 ms and holds 0.55 MiB. The whole
  record takes 0.64 s, and the second client's `engine.status` waits 1.6 ms at most. The first
  `checkpoints.list` after a start reads the record once, 268 ms; later ones take 2.8 ms and hold
  1.2 MiB, and a receipt 1.4 ms. With 64 secrets held a full page takes 5.8 ms, and 80,000 hosts
  render in 42 ms. What remains is in the last column of "Every cost, by place".

## How it was measured

`engine/test/read_bench.zig`, run with `zig build bench -Dbench=<mode> -Dbench_n=<n>` from
`engine/`. It writes a record with the recorder itself, starts the engine on it as `silo-engine`
does, with runtime safety checks on, and reads it through the client over the engine's socket, on
polarzero's Mac's own disk. "Engine time" is how long the client waited for the answer: the
engine does nothing else meanwhile. "Engine peak" is the most memory the engine's allocator held
at once during the read, above what it held before it. Lines are about 315 bytes, as in the audit
of 30 November; every 200th line is a checkpoint's.

The outputs are kept beside this page: `before-*.txt` on `main`, `after-*.txt` on the branch, and
`ab-before-reads-20k.txt` and `ab-after-reads-20k.txt`, run one after the other while the machine
was busier (a load average of 24), to compare the two under the same load.

## Before the fix

### Reads of one computer's record

| Read | 20,000 lines, 6.1 MiB | 80,000 lines, 24.2 MiB |
|---|---|---|
| Engine start | 93 ms, 17 MiB | 226 ms, 35 MiB |
| `record.query`, first 100 lines | 48.8 ms, 6.1 MiB | 163.2 ms, 24.3 MiB |
| `record.query`, 100 lines from the middle | 44.5 ms, 6.1 MiB | 162.7 ms, 24.3 MiB |
| `record.query`, last 100 lines | 42.1 ms, 6.1 MiB | 163.1 ms, 24.3 MiB |
| The whole record through the client | 104 pages, 7.97 s | 417 pages, 72.6 s |
| A second client's `engine.status` meanwhile, longest wait | 122 ms | 382 ms |
| `checkpoints.list` | 71.2 ms, 91 MiB | 294.6 ms, 365 MiB |
| `checkpoints.list`, again | 70.3 ms, 84 MiB | 288.1 ms, 330 MiB |
| `receipts.list` | 71.9 ms, 84 MiB | 283.7 ms, 330 MiB |
| `receipts.get`, a receipt of 200 lines | 70.1 ms, 84 MiB | 282.8 ms, 330 MiB |
| `receipts.export` Markdown of 200 lines, as text | 73.2 ms, 84 MiB | 283.9 ms, 330 MiB |
| `receipts.export` Markdown of the whole record, to a file | 164.1 ms, 130 MiB | 660.5 ms, 524 MiB |
| `receipts.export` JSON lines of the whole record, to a file | 159.4 ms, 151 MiB | 651.0 ms, 562 MiB |
| `record.verify` | 41.0 ms, 6.1 MiB | 164.3 ms, 24.3 MiB |

An earlier run of 20,000 lines read the whole record in 4.4 s, and of 80,000 in 76.3 s: the
time for the whole record moves with the load of the machine, the shape does not. The audit of 30
November measured 49 ms, 5 s and 81 ms / 97 MiB at 20,000 lines on a simulated disk.

The test `engine/test/record_reads_test.zig`, "a page of a long record, its checkpoints and a
receipt cost the engine a few blocks, never the whole record", run on `main` before the fix,
fails so (20,000 lines in one segment; the bound is 1 MiB for a page, 4 MiB for the others):

```
the first page: the engine held 6372131 bytes at once, more than 1048576
a page in the middle: the engine held 6373623 bytes at once, more than 1048576
the last page: the engine held 6373612 bytes at once, more than 1048576
the checkpoints: the engine held 90787412 bytes at once, more than 4194304
the checkpoints, again: the engine held 90787412 bytes at once, more than 4194304
the receipts: the engine held 90787412 bytes at once, more than 4194304
a receipt: the engine held 90787556 bytes at once, more than 4194304
```

### Secrets held

20,000 lines, 64 secrets of 64 bytes held by the engine (`-Dbench=secrets -Dbench_n=64`), and the
vault alone on 300 strings of 200 bytes (`-Dbench=vault`):

| Read | Time |
|---|---|
| `record.query`, first 100 lines | 88.4 ms (48.8 ms with no secret) |
| `record.query`, a full page of 192 lines | 139.3 ms (about 44 ms with no secret) |
| `receipts.get`, a receipt of 200 lines | 182.8 ms (70.1 ms with no secret) |
| `vault.appearsIn` on 300 strings, 64 secrets | 47.9 ms |
| `vault.appearsIn` on 300 strings, 128 secrets | 94.2 ms |
| `vault.redact` of 64 KiB of one letter, one value of 4 KiB of that letter | 26.8 ms |

### A receipt of many hosts

`receipts.render` of a receipt of host facts (`-Dbench=export`):

| Facts | One host | Each fact another host |
|---|---|---|
| 20,000, Markdown | 5.1 ms | 295.4 ms |
| 80,000, Markdown | 24.2 ms | 7,932.5 ms |
| 80,000, JSON lines | 22.3 ms | 7,614.5 ms |

### A start of the engine

50 computers' records of 2,000 lines each, each in 10 segments of 64 KiB, 31 MiB in all
(`-Dbench=startup -Dbench_n=50`): each start takes 453 to 459 ms and holds 16 MiB. A start after a
clean stop does not write the last segment again: its file is the same file after three starts.

## After the fix

### Reads of one computer's record

| Read | 20,000 lines, before → after | 80,000 lines, before → after |
|---|---|---|
| Engine start | 93 ms, 17 MiB → 138 ms, 23 MiB | 226 ms, 35 MiB → 298 ms, 41 MiB |
| `record.query`, first 100 lines | 48.8 ms, 6.1 MiB → 0.9 ms, 0.55 MiB | 163.2 ms, 24.3 MiB → 0.9 ms, 0.55 MiB |
| `record.query`, 100 lines from the middle | 44.5 ms → 0.9 ms | 162.7 ms → 0.9 ms |
| `record.query`, last 100 lines | 42.1 ms → 0.6 ms | 163.1 ms → 1.0 ms |
| The whole record through the client | 7.97 s, 6.2 MiB → 0.15 s, 0.94 MiB | 72.6 s, 24.4 MiB → 0.64 s, 0.94 MiB |
| A second client's `engine.status` meanwhile, longest wait | 122 ms → 1.4 ms | 382 ms → 1.6 ms |
| `checkpoints.list`, the first after a start | 71.2 ms, 91 MiB → 66.5 ms, 0.38 MiB | 294.6 ms, 365 MiB → 268.5 ms, 1.2 MiB |
| `checkpoints.list`, again | 70.3 ms, 84 MiB → 1.1 ms, 0.44 MiB | 288.1 ms, 330 MiB → 2.8 ms, 1.2 MiB |
| `receipts.list` | 71.9 ms, 84 MiB → 1.2 ms, 0.44 MiB | 283.7 ms, 330 MiB → 1.5 ms, 0.45 MiB |
| `receipts.get`, a receipt of 200 lines | 70.1 ms, 84 MiB → 1.3 ms, 0.89 MiB | 282.8 ms, 330 MiB → 1.4 ms, 0.89 MiB |
| `receipts.export` Markdown of 200 lines, as text | 73.2 ms, 84 MiB → 2.5 ms, 1.5 MiB | 283.9 ms, 330 MiB → 2.6 ms, 1.5 MiB |
| `receipts.export` Markdown of the whole record, to a file | 164.1 ms, 130 MiB → 189.8 ms, 143 MiB | 660.5 ms, 524 MiB → 691.0 ms, 571 MiB |
| `receipts.export` JSON lines of the whole record, to a file | 159.4 ms, 151 MiB → 182.9 ms, 151 MiB | 651.0 ms, 562 MiB → 671.4 ms, 354 MiB |
| `record.verify` | 41.0 ms → 40.0 ms, 6.1 MiB | 164.3 ms → 162.3 ms, 24.3 MiB |

The first `checkpoints.list`, or any first read of a computer's checkpoints or receipts after a
start, reads that computer's record once to make its index: about 3.4 µs a line. Every later one
reads only the new lines. An export of the whole record still costs the whole record: it hands
all of it out (item 7 below).

The run one after the other, at a load average of 24, gives the same picture: a page 47 ms → 1.8
ms, the whole record 10.4 s → 0.30 s, `receipts.get` 178 ms → 2.8 ms.

A start is not measurably slower. Fifty records of 10 segments each, runs taken in turn on `main`
and on the branch: 576 to 850 ms on `main`, 518 to 692 ms on the branch, and 533 to 1,215 ms in a
later run of the branch alone, as the machine's load moved. Its peak grows from 16.0 to 18.3 MiB,
and the engine start of the read bench from 17 to 23 MiB: the vault's room for the forms of each
value (below), which only the values held write to. Writing lines costs the same: 20,000 appends
on the simulated disk take 1.339 s with and without the blocks.

### Secrets held

| Read | Before | After |
|---|---|---|
| `record.query`, first 100 lines, 64 secrets | 88.4 ms | 3.1 ms |
| `record.query`, a full page of 192 lines, 64 secrets | 139.3 ms | 5.8 ms |
| `receipts.get`, a receipt of 200 lines, 64 secrets | 182.8 ms | 72.0 ms the first, 5.7 ms the next |
| `vault.appearsIn` on 300 strings, 64 secrets | 47.9 ms | 16.9 ms |
| `vault.appearsIn` on 300 strings, 128 secrets | 94.2 ms | 33.4 ms |

`Vault.put` now encodes the six forms of a value once and keeps them in its entry, and
`Forms.wipe` wipes the bytes `fill` wrote, not the whole 46 KiB. What is left of a check is the
search itself, and `std.mem.indexOf` building a table of 256 entries for each form and each
string.

### A receipt of many hosts

| Facts | Before | After |
|---|---|---|
| 20,000 hosts, Markdown | 295.4 ms | 9.3 ms |
| 80,000 hosts, Markdown | 7,932.5 ms | 41.8 ms |
| 80,000 hosts, JSON lines | 7,614.5 ms | 39.9 ms |

`hostTotals` finds each host in a map, and keeps the order in which hosts were first reached.

## Every cost, by place

Severity: **high** when a client of the engine's socket can hold its thread for long, or make it
hold memory many times what it hands out; **medium** when it takes data that is not yet written,
or a large record; **low** when the input is bounded or chosen by the host alone.

| # | Place | What grows | Severity | On the branch |
|---|---|---|---|---|
| 1 | `recorder.queryWithSys`, used by `record.query` (`server.zig` `recordQuery`) | Each page reads every segment from the first, checks every line, and reads on to the record's end. Whole-record paging is quadratic. | High | Fixed: `Scope.query` reads the blocks of the page |
| 2 | `server.zig` `parsedRecord`, used by `checkpoints.list`, `receipts.list`, `receipts.get`, `receipts.export` | Each call reads the whole record and parses every line into a JSON tree: about 15 times the record's size in memory. | High | Fixed: the index, and the lines handed out |
| 3 | `server.zig` `findReceipt` and `legacyParent` | Item 2 for every computer's record of the history, dropped ones too, until the receipt is found. | High | Fixed: each computer's index is looked up |
| 4 | `server.zig` `onReadable` (`per_tick_max = 16`) with `conns_max = 64` | Up to 1,024 reads in one turn of the loop; each of items 1–3 runs in full. | High through items 1–3 | Each read now costs what it hands out. The count of reads per turn is unchanged: see item 7 |
| 5 | `secret_vault.zig` `appearsIn`, through `server.zig` `linesLeak`/`textLeaks` | For every string of every page, receipt and export, every value's six forms are encoded again and 46 KiB wiped: strings × secrets × 46 KiB. | Medium | Fixed: forms made once per value |
| 6 | `export.zig` `hostTotals` | A linear search per host fact: facts × distinct hosts. Hosts come from what a program inside reaches once the boundary writes `host_reached` facts; no part of the engine writes them yet. | Medium, not yet reachable | Fixed: a map |
| 7 | `export.zig` `render`, `bundle` | A receipt is parsed whole and every fact's text kept until the end: an export of the whole record held 524–562 MiB for 24 MiB of record. A client can send 16 such exports at once on each connection. | Medium | Remains: it is what such an export hands out |
| 8 | `recorder.zig` `Scope.recover`, at every start | Reads and checks every segment of every scope ever written, dropped computers' too (item 7 of the audit of 30 November). It writes the last segment again only when lines past the head were found: not after a clean stop. | Medium | Remains; the index costs the start nothing measurable |
| 9 | `server.zig` `queue` (`out_queue_max = 8 MiB`) | Answers a client does not read: 64 connections × 8 MiB = 512 MiB at most, then each is closed as slow. | Medium | Remains |
| 10 | `secret_vault.zig` `redact` (`runAt`, `longestAt`) | Matches that overlap are scanned again from each byte: length × forms × value length, for a value made of one repeated letter. The texts it reads are bounded: a URL of 1,024 bytes, a label of 63. | Low | Remains |
| 11 | `std.mem.indexOf` in the vault | Boyer-Moore-Horspool, quadratic on a value made of one repeated pattern; bounded as item 10. | Low | Remains |
| 12 | `server.zig` `checkpointList` | Labels go out without the check for a secret's value that pages and receipts get: a label holding the value of a secret added after it was recorded is handed out. Not a cost; found while reading. | Low | Remains, as on `main` |
| 13 | `receipt_index.zig`, the first read of a computer's checkpoints or receipts after a start | Reads that computer's record once: 268 ms at 80,000 lines. `findReceipt` does so for every computer, once. | Low | New, once per computer and start |

The audit of 30 November's item 2, a read with no memory stopping the engine, is fixed on `main`:
`read` closes the connection (`closeOutOfMemory`), and a test of `loop/server.zig` fails each
allocation of every read in turn.

## The index, and what it changes

### In the recorder: blocks

`recorder.Scope` keeps `blocks`, a list held in memory only. A block is lines that follow one
another in one segment: its first line's number, how many lines, the segment, the offset of its
first frame, its length in bytes, the hash of the line before its first, the earliest and latest
time its lines hold, and a bit for each kind of line it holds. A block is begun at each segment's
first line and once the block before holds 64 KiB. A segment is 64 MiB, so an index of segments
alone would not help: a record of 80,000 lines is one segment.

- `Scope.recover`, at the start, already reads and checks every line: it notes each one.
- `Scope.append` notes each line it writes. Room for the note is made before the line is written,
  so a line written is always noted.
- 88 bytes for each 64 KiB of record: about 0.13% of its size.

`Scope.walk` reads the blocks that may hold lines from a number on, of some kinds, in a span of
time, and skips the others. It reads each block whole and checks it before it hands out any line
of it: each frame's checksum, each line's number, link, scope and time, from the hash the block
starts after to the hash the next block, or the scope's last line, names. `Scope.query` makes the
page of `record.query` from it, line for line as `recorder.query` does. `Scope.readLine` reads one
line again where a walk found it, and checks it against its hash.

### In the server: checkpoints and receipts

`loop/receipt_index.zig` keeps, per computer, the checkpoints its record shows taken (their
number, time, and where their line is), where its first `computer_added` line is, and the time of
its first line. Numbers and places only: no text, so nothing a secret's value could be in. It is
made at the first read that needs it, and brought up to the record's last line before each read:
each line is read once and parsed as a receipt parses it. A line that does not parse makes every
read of that record's checkpoints and receipts refuse it with `log_damaged`, as reading the record
whole did.

- `checkpoints.list` reads the line of each checkpoint it lists.
- `receipts.list` reads the line of each receipt it lists, for its label.
- `receipts.get` and `receipts.export` read the lines of the receipt, and the lines of the
  checkpoints at its two ends.
- `findReceipt` and `legacyParent` look the checkpoint up in each computer's index.

### What stays as it was

- The record's files, their format and every byte of them. `old-records-stay-readable` holds:
  the fixture of `test/record_version_test.zig` reads as before.
- `record.verify` reads and checks the whole record from the disk, through the scope's writer,
  as before. The index is not read by it.
- Every page, receipt and export is checked for a secret's value before it leaves, as before.
- `recorder.query`, `recorder.verify` and the start's checks, which read the files whole.

Each computer's index holds 80 bytes for each checkpoint taken, and the blocks 88 bytes for each
64 KiB of record. The vault's entries hold room for the six forms of a value: 46 KiB each, 5.7
MiB for the 128 secrets of the production limits, written only for the values held.

### What changes for a damaged record

Before, a page was refused when any byte of the record was damaged, before or after the page.
After, a page is refused when a block it reads is damaged, and a page of other blocks is handed
out. Each line handed out is checked against hashes the engine holds in memory, so a record
written again whole, with a chain and a head of its own, is now refused; before, a reader of the
files alone found it intact. `record.verify` and the next start still find damage anywhere.

## Plan challenges

- **`engine-never-held-up`** (not built). Its notes speak of writes. Reads are the nearer problem,
  and the loop bounds frames per turn, not work: 16 reads from each of 64 connections can run in
  one turn. It should say that a read costs what it hands out, not what the record holds, and
  that the loop shares its time between connections by work done. A real case: a client that
  sends 16 `checkpoints.list` reads at once, on a record of 80,000 lines, holds the thread for 16
  × 295 ms, about 4.7 s, before this fix. After it, the same client asking for 16 exports of the
  whole record to files still holds it for 16 × 0.69 s, about 11 s.
- **Damage and pages of the record.** The suite of old records states that "a query reads to the
  end too, past the page it hands out", and the recorder's free `query` still does. With the
  index the engine's pages do not. A decision should say what a page promises: I propose "a line
  handed out is one the engine wrote, checked against hashes it holds; damage elsewhere is found
  by `record.verify` and at the next start".
- **A start reads every record ever written** (item 8). Making it cheaper needs a start to trust a
  closed segment without reading it, for example from a digest of each closed segment kept beside
  it. That adds a file to the record's format (`record-file-format`), though it rewrites none:
  the owner's call.
- **An export of a large span** holds about 22 times the span's size (item 7). `mvp-api` should
  bound a receipt's span, or the export should be written as it is read.

## What was verified and what was not

Verified, on polarzero's Mac, before on `main` at `2b847a3b7` and after on the branch:

- Every number above, from `zig build bench`, with the outputs beside this page.
- The test of what a read may hold, in `engine/test/record_reads_test.zig`, fails on `main` as
  shown, and passes on the branch.
- `engine/test/record_reads_test.zig` passes on `main` and on the branch: every page of
  `record.query` the engine hands out, for 150 queries drawn per record (spans of time, kinds,
  facts or reports, limits, starting lines) on three computers' records in many segments and the
  engine's own, before and after a restart, after lines added while the engine was stopped, and
  after lines the engine wrote, is the page `recorder.query` reads from the files; every page of
  `checkpoints.list` and `receipts.list`, every receipt and its Markdown export are those the
  receipts module finds in the whole record; a page or receipt that holds a secret's value is
  refused and the others are handed out.
- Tests of `recorder.zig`: a scope's reads from its blocks are its files' reads, line for line, for
  200 queries drawn each time, as it writes over many segments and blocks and after a start; a
  changed byte, a segment cut short, and a record written again whole with a chain and a head of
  its own are each refused to the pages that read them, while `recorder.verify` finds the record
  written again intact.
- `test/oom_test.zig` fails each allocation of `Scope.query`, `Scope.walk` and `Scope.readLine`,
  and the test of `loop/server.zig` fails each allocation of every read, the index's included.
- On the branch: `zig build check-source -Drerun=true` (0 refused forms, every test reached);
  `zig build test --summary all -Drerun=true`, 460 of 461 tests passed, one skipped as listed (the
  writing of the old record's fixture); `zig build sim -Dseeds=8 -Dsteps=20000` and
  `zig build sim-tiny -Dseeds=8 -Dsteps=20000`, every law held; `zig build loop-sim -Dseeds=8`,
  10,653 runs with 10,629 faults struck, 17,279 crashes and 82,424 scopes verified, passed.

Not verified:

- A record of millions of lines, or of many segments of 64 MiB.
- The times under another load of the machine than these runs had: the machine was shared, at
  load averages from 10 to 24 during the runs after the fix.
- Items 9 to 12 were found by reading the code; the others were measured.
- `tools/ci/check.sh`, which the merge runs.
