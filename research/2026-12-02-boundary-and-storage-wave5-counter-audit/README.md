# The boundary's and the storage prototypes' fixes, attacked again

An agent's audit, 2 December 2026, for polarzero (Wave 5F). It attacks two series of fixes that
nobody had attacked yet, and checks one model against code:

- **Wave 3D's sixteen patches to the Zig boundary prototype**
  ([`2026-11-30-boundary-tls-parsers-secrets/`](../2026-11-30-boundary-tls-parsers-secrets/);
  branch `audit/boundary-wave3-hardening`, commit `fadf4eac5`, folder
  `research/2026-12-01-boundary-wave3-hardening/` there).
- **Wave 3G's patches to the storage prototypes**: `delta.rs` of
  [`2026-11-30-apfs-checkpoints-durability/`](../2026-11-30-apfs-checkpoints-durability/), and the
  journal tap of [`2026-11-29-jbd2-benchmark/`](../2026-11-29-jbd2-benchmark/) (branch
  `fix/storage-parser-hardening`, commit `2d5c74a2e`, folder
  `research/2026-12-01-storage-parsers-wave3-hardening/` there). The tap's `shadow.rs` and
  `proc.rs` had never been fuzzed.
- **Wave 4H's rules P1 to P6 for dropping a checkpoint by punching holes** (`SiloPunchholeThin`;
  branch `research/punchhole-tla-audit`, commit `14151a957`, folder
  `research/2026-12-01-punchhole-thinning-and-wave3c-counter-tla/` there), written as code in
  `delta.rs` and tested.

It changes no verdict and writes nothing in `plan/`, `engine/` or `app/`. It changes no file of
another report's folder: every patch here applies on top of the earlier waves' patches. Every build
and run happened on copies under `/tmp/silo-wave5f/`, deleted at the end. No value in this folder
is real: every key is made up for the run.

## Verdict

- **The boundary still lets a value through when a program reads the reply twice, and in three
  more forms.** Wave 3D's patches search what one reader decodes: one level of percent, JSON or
  HTML escapes. A host that writes the value as JSON inside a URL's query, as JSON inside a JSON
  string, or as a URL encoded three times, gets it to the program in both modes. So does an HTML
  reference the HTML standard reads and the patch does not (`&sol;`, `&#x00002F;`, `&#43` with no
  `;`), and a reply in UTF-16. In 18 writer and mode pairs, 17 leaked on each of the three paths:
  a reply that streams, a reply or head held whole, and a gzip reply the guard watches
  (finding W5F-B1). Patches 17, 18 and 20 close all 18, and a random-writer fuzz test that found
  5,636 readable outputs in 12,000 on Wave 3D's tree finds none.
- **Wave 3D's slowness is the per-byte loop it suspected.** Patch 19 hands runs with no escape to
  the search in one go. On a quiet machine, text with an escape every hundred bytes or so takes
  4.4 to 5.9 s per GiB where Wave 3D's took 7.9. Text with one every ten bytes takes 11.8 to 11.9 s
  against 8.2 to 8.4, because it now searches two views. Under heavy load the final series kept
  those proportions: 0.5 to 0.7 times Wave 3D's time on the first text, 1.2 to 1.9 times on the
  second (W5F-B2).
- **No other way to the value, to a private address, or past the HTTP framing was found** in the
  patched boundary. The cases tried are listed under [What held](#what-held).
- **Wave 3G's proposed drop breaks a kept checkpoint in code, as Wave 4H's model said.** Punching
  "the blocks of it that an older delta of the chain also holds" makes checkpoint 2 of Wave 4H's
  case unrestorable: Wave 3G's own CRC check refuses it (W5F-D1). The patch here adds `sweep`,
  which follows P1, P4, P5 and P6, and passes every test of the case, of later drops, of readers,
  of forks of forks and of a full volume.
- **Wave 4H's P3 counterexample does not apply to Wave 3G's code.** Wave 4H wrote that Wave 3G's
  patched restore "checks every entry of every delta it walks". It checks only the entry it uses
  for each block, so a kept checkpoint below a punched link restores exactly, on Wave 3G's file as
  it is (W5F-D4). P3 needs no change to `delta.rs`.
- **Two flushes of `delta.rs` that can fail on a full APFS volume leave state behind.** A checkpoint
  whose folder flush fails leaves its two files, so the request sent again finds a delta whose
  moment never happened (W5F-D5). A restore whose last folder flush fails says it failed and leaves
  `OUT` in place (W5F-D6). Every other flush result is checked, and a failed one leaves the
  checkpoints restorable.
- **The tap's `shadow.rs` and `proc.rs` have four faults a guest can reach.** A directory of many
  blocks costs time quadratic in its block count at each transaction (W5F-O1). A deep chain of
  directories, which any user makes with `mkdir` and `cd`, costs the export and a rebuild memory
  quadratic in its depth (W5F-O2). A fact names a wrong path past 4,096 levels or inside a loop
  (W5F-O3). Root in the guest makes the tap hold one entry per journal block it writes, without
  bound (W5F-O4). All four are fixed. On the patched files, a new fuzzer's 1,027,964 iterations
  and Wave 3G's fuzzer's 6,120,000 found nothing.

## Findings

"Earlier tree" is the tree this audit attacked: the prototype with Wave 3D's patches for the
boundary, and with Wave 3G's patches for storage. Every row but W5F-D4 has a test that fails on
the earlier tree and passes with this folder's patches.

| Severity | ID | Component | What happens on the earlier tree | Reproducer | Earlier tree | Status | Fix |
|---|---|---|---|---|---|---|---|
| High | W5F-B1 | boundary: `unescape.zig`, `escaped.zig`, `redact.zig`, `guard.zig` | A value written by two readers' escapes, by HTML references as the standard reads them, or in UTF-16, reaches the program whole | `poc/boundary/wave5f_test.zig`, the three `W5F-B1` tests and the random-writer fuzz test | 17 of 18 cases leak on each path; 5,636 of 12,000 fuzz outputs readable | Fixed | patches 0017, 0018, 0020 |
| Low | W5F-B2 | boundary: the reader's view | 7.9 to 8.4 s per GiB decoded and searched, one byte at a time | `poc/boundary/view_bench.zig` | see [The view's cost](#the-views-cost) | Faster on text with few escapes; slower on text with many | patch 0019 |
| High | W5F-D1 | `delta.rs`: a drop as Wave 3G proposed it (P1) | Checkpoint 2 of Wave 4H's case is refused: `d3: block 3 fails its CRC` | `poc/storage/delta/repro5f.rs`, `p1_a_drop_never_frees_what_a_kept_checkpoint_between_reads` | fails | Fixed | `delta.patch`: `sweep` |
| Medium | W5F-D2 | `delta.rs`: a drop while a fork reads the dropped checkpoint (P4) | The fork's read is refused: `d2: block 1 fails its CRC` | `p4_a_dropped_checkpoint_a_fork_still_reads_keeps_what_it_reads` | fails | Fixed | `sweep` counts a checkpoint with a reader as kept |
| Low | W5F-D3 | `delta.rs`: dropping the oldest checkpoint (P6) | Its delta is never freed: "older delta" never holds anything for the oldest | `p6_dropping_the_oldest_frees_its_whole_delta`, `a_fork_and_its_own_fork_stay_what_they_were_made_when_their_checkpoints_go` | fails | Fixed | `sweep` unlinks every delta below the oldest checkpoint read |
| None | W5F-D4 | `delta.rs`: restore across a punched link (Wave 4H's P3) | Nothing: the restore checks only the entry it uses | `p3_a_kept_checkpoint_below_a_punched_link_restores` | passes | Wave 4H's claim refuted for this code | none needed |
| Medium | W5F-D5 | `delta.rs`: `Open::create` when the folder flush fails | `d2.data` and `d2.idx` stay; the request sent again gets `AlreadyExists` and is answered as taken | `a_checkpoint_whose_folder_flush_fails_leaves_no_delta_behind` | fails | Fixed | both files removed on that failure |
| Low | W5F-D6 | `delta.rs`: `restore` when the folder flush after the rename fails | The restore returns an error and `OUT` is there | `a_restore_whose_last_flush_fails_leaves_no_out` | fails | Fixed | `OUT` removed on that failure |
| Medium | W5F-O1 | `shadow.rs`: `apply` | Two transactions on a directory of 131,072 blocks take 5,126 ms (41 ms patched): `Vec::contains` inside a loop over the same blocks | `poc/storage/observer/repro5f.rs`, `w5f_o1_…` (release) | fails | Fixed | `shadow-proc.patch`: hash sets |
| Medium | W5F-O2 | `shadow.rs`: `paths`, `export`, so `reconcile` | 2,000 nested directories of 100-byte names: `paths()` holds 202 MB and the export is 202 MB (4.1 MB each patched) | `w5f_o2_…` | fails | Fixed | paths capped at PATH_MAX |
| Medium | W5F-O3 | `shadow.rs`: `path` | At 5,000 levels a fact names a path of 4,096 levels from `/`, which is not the file's; a loop of two directories prints as a path of 18,432 bytes | `w5f_o3_…`, and the fuzzer found the loop by itself | fails | Fixed | `<orphan INO>` for a loop, `<deep INO>/…` past PATH_MAX |
| Medium | W5F-O4 | `proc.rs`: the tap's `seq_first` | 200,000 descriptor blocks written at 16 journal positions: 200,000 transaction starts held for 16 blocks | `w5f_o4_…` | fails | Fixed | a start is forgotten with its block |
| Low | W5F-O5 | `shadow.rs`: `Shadow::load` replays the journal without its revoke records | Found by reading only: the kernel's recovery skips a block a later transaction revoked; the shadow lays the old copy over it | none | not run | Open | not fixed: see below |

### W5F-B1. Two readers, the HTML standard's references, UTF-16

**High.** Breaks `secret-value-never-inside`, as Wave 3D's patch 9 reads it: "in every form a reader
of the reply decodes to the value".

Wave 3D's `unescape.zig` makes one reader's view of the text: each `%XX`, JSON escape or HTML
reference replaced by its byte. Programs often decode twice. One example: an OAuth `state` is JSON
put in a URL's query, so the program percent-decodes the URL and then parses the JSON.

The test's value is a made-up base64 key, `q7Yb/3kZ+Rf0aN2u/Vx8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=`, whose
symbols stand at most 11 characters apart: escaped, it leaves no run of 12 characters as it is.
Each case is what a common writer produces, and the test decodes the output with readers written
from the formats' specifications, sharing no code with the boundary:

| Case | Written as (excerpt) | Program reads it with |
|---|---|---|
| PHP's `json_encode` in a URL query | `?state=%7B%22k%22%3A%22q7Yb%5C%2F3kZ%2BRf…` | URL, then JSON |
| .NET's JSON inside a JSON string | `{"body":"{\"k\":\"q7Yb/3kZ\\u002BRf…` | JSON, then JSON |
| A URL in JSON with `%` escaped | `{"next":"…?k=q7Yb%2F3kZ%2BRf…` | JSON, then URL |
| A URL encoded three times | `/t?u=q7Yb%25252F3kZ%25252BRf…` | URL three times |
| HTML5 named references | `<input value="q7Yb&sol;3kZ&plus;Rf…&equals;">` | HTML |
| Numeric references padded with zeros | `q7Yb&#x000002F;3kZ&#x000002B;…` | HTML |
| A numeric reference without `;` | `3kZ&#43Rf0aN2u/Vx8&#43Lp1…` | HTML |
| UTF-16LE with a byte-order mark, UTF-16BE | `\xff\xfe{\x00"\x00t\x00…` | the charset |

On Wave 3D's tree every case leaks in `whole`, and all but the first in `runs`, through the
streaming redactor, through the search of text held whole, and through the guard of a gzip reply
(`raw/boundary-wave5f-tests-on-wave3d.txt`). A test that writes 3,000 random keys with one or two
random writers out of nine finds 5,636 of 12,000 outputs still readable.

**Fix.**

- Patch 17 searches a second view besides the first: an escape whose byte starts another escape
  (`%`, `\`, `&`) is read again with the bytes after it, as a second reader would. It is a second
  view and not a replacement: a password `ab\ncd%2F`, written once in JSON, reads back whole in the
  first view only. Patch 17 also reads references as the HTML standard does: any number of digits,
  `;` optional after a number, and the standard's names for ASCII punctuation.
- Patch 18 drops zero bytes from the view, so UTF-16 and UTF-32 text reads as its ASCII. No text a
  person writes holds a zero byte.
- Patch 20 lets one byte of the second view come from up to 48 bytes of text. Wave 5F's own fuzz
  test found that 32 was too few for a reference padded with zeros inside another reference.

The view still reads at most two levels. A value written by three readers, or reversed, is not
caught, as `secret-values` already says of "reversed or hashed".

### W5F-D1 to W5F-D6. Dropping checkpoints, and flushes that fail

`delta.rs` has no drop. The reproducers implement two:

- On Wave 3G's tree, the drop Wave 3G's report proposed: each dropped checkpoint's delta stays,
  and its entries for blocks "an older delta of the chain also holds" are punched with
  `F_PUNCHHOLE`.
- With this folder's patch, `delta::sweep`. Given the catalog (each checkpoint's delta, kept or not,
  and its readers), it frees what no checkpoint read now reads, from the catalog alone:
  - every delta older than the oldest checkpoint read is unlinked (P6);
  - an entry of a delta that is not read is punched when a delta from the nearest checkpoint read
    before it, included, lists the same block (P1);
  - a checkpoint that a restore or fork reads counts as kept until its reader ends (P4);
  - it is run after every drop and every start, and doing it again frees nothing more (P5);
  - every flush result is checked, and a sweep cut short is finished by the next (APFS).

  P2 (the catalog records the drop on the drive before any sweep) is the engine's part, and its
  doc comment says so.

Wave 4H's case (2.1) as a test: delta 1 and delta 3 list block 3, delta 2 does not; checkpoint 3 is
dropped. Checkpoint 2 still reads delta 3's copy. Wave 3G's rule punches it, because delta 1 lists
block 3. The restore of checkpoint 2 then fails with
`delta damaged: …/d3: block 3 fails its CRC`. Wave 3G's CRC check turns Wave 4H's silent zeroes
into a refusal: the checkpoint is lost, not wrong.

W5F-D4 is Wave 4H's P3. Checkpoints 1 to 3; delta 1 and delta 2 list block 4; checkpoint 2 is
dropped and delta 2's copy punched by hand. Checkpoint 1 restores exactly on Wave 3G's
`delta.rs`, because `apply` skips an entry whose block an older delta already gave before reading
its data (`if done[...] { skipped += 1; continue; }`). The punched block was the last of the data
file; a punch never shortens the file, so the index's bounds check still holds.

W5F-D5 and W5F-D6 use a flush that fails as APFS fails one on a full volume when a clone or a
local snapshot shares the blocks (Wave 4H, 2.6): the write is accepted and the flush returns
`ENOSPC`. The test shim (`poc/storage/delta/shimfs.rs`, Wave 3G's shim with a flush fault and a
punch added) makes the next flush of a named file or folder fail that way. Two more cases hold on
Wave 3G's file: a failed barrier fails the guest's write and nothing stays marked; a failed seal
says so, and the delta, never sealed, still restores exactly. `main.rs` records a failed seal as
`"seal_ok":false` and goes on, which loses nothing: each call's barrier already made its copies
durable, and the reader tolerates torn entries only in the last call of a delta with no seal.

### W5F-O1 to W5F-O5. The journal tap

`proc.rs` is the tap's thread: it takes journal blocks from the ring, keeps them by journal
position (`jcache`) and keeps where each sequence starts (`seq_first`), until a commit block lets
it parse the transaction. `shadow.rs` applies each transaction to the shadow of the filesystem and
writes file facts.

- **W5F-O1.** `apply` compares a directory's blocks before and after with `Vec::contains` inside a
  loop over the same blocks, twice. A directory of a few million names has tens of thousands of
  blocks, and each transaction that changes them costs the square. A forged transaction (root in
  the guest writes the journal; Wave 3G notes the checksums do not stand against root) costs
  seconds each. The patch uses hash sets, built only when more than a few blocks are looked up.
- **W5F-O2.** `paths()` and `export()` build every path in full. A chain of 2,000 directories of
  100-byte names is 8 MB of directory blocks in the guest and 202 MB in the helper, at each export
  and twice at each rebuild's comparison. Wave 3G noted this and left it.
- **W5F-O3.** `path()` stopped after 4,096 levels and printed what it had, from `/`. That is
  another file's path, or none. Facts could also carry paths of a megabyte.
- **The fix of O2 and O3** names a path in at most PATH_MAX (4,096) bytes. A path that would pass
  it starts again at that inode, as `<deep INO>/rest`. A loop, or a name missing on the way to the
  root, gives `<orphan INO>`, as before for a missing name. Memory is then in proportion to the
  number of names.
- **W5F-O4.** Every block written to the journal that starts with its magic adds its sequence to
  `seq_first`, and only a commit at or past that sequence removes it. Root in the guest writing
  4 KiB blocks to the journal area with a new sequence number each adds one entry per block, for
  as long as the computer runs. The patch forgets a start when its block is overwritten or taken,
  so `seq_first` never holds more than `jcache`, which the journal's size bounds.
- **W5F-O5.** The kernel's recovery skips a logged block that a revoke record of the same or a
  later transaction names. `Shadow::load` replays every logged block. The blocks that differ are
  ones freed and reused as data, which the shadow does not read as metadata unless a later
  transaction logs them again. No test shows a wrong fact from it. It is left open.

## What held

Each of these was tried on the earlier tree and held there too.

- **Compressed streams** (in-process, `poc/boundary/wave5f_test.zig`): a second gzip member with
  the value, a second zstd frame cut short, bytes after the end of a gzip, brotli or zstd stream,
  each cut with nothing of the value forwarded. Ten thousand one-byte zstd frames pass whole; the
  value spread one character per frame is cut.
- **Stacked or odd codings, by reading `http1.zig` and `boundary.zig`**: `Content-Encoding: gzip,
  gzip` and any list is `unknown`, and a reply in it to a host with a secret is cut
  (`coding-not-read`). `Transfer-Encoding` other than `chunked`, two of them, chunk extensions
  (`10;ext=…`), two `Content-Length`, `Content-Length` with `chunked`, folded lines and a bare LF
  are refused. A `HEAD` reply has no body whatever its length. Trailers, `1xx` and `101` heads are
  searched (Wave 3D's patch 6), and an `h2c` upgrade is cut.
- **Addresses** (in-process, the boundary's own `net.resolve` and `net.isPublic`): a name in hex
  (`0x7f.1`, `0x7f000001`) passes `isHostName`, resolves to `127.0.0.1` and is refused. All-digit
  names count as addresses and are never looked up as names. This Mac's resolver reads `127.1`,
  `2130706433`, `10.1`, `0` and `0251.0376.0251.0376` as the loopback, the private network, `0.0.0.0`
  and `169.254.169.254`, all refused. It reads `0177.0.0.1` as `177.0.0.1`, decimal, a public
  address. The boundary checks the address it connects to, so none of them reaches a private
  address.
- **DoS** (by reading): each computer has its own boundary, with 256 connections at once and a
  deadline for a `CONNECT` head (Wave 3D's patch 12). A program that trickles its own request
  holds its own connection. Heads are at most 64 KiB and 128 headers.
- **`ext4.rs`, `jbd2.rs`, `facts.rs`** (by reading against the kernel's `fs/jbd2/recovery.c` and
  `fs/ext4/ext4_extents.h`, and with both fuzzers): extent trees deeper than 5, loops and shared
  tree blocks are refused; physical starts are 48-bit in leaves and indexes; an uninitialized
  extent's length is taken off 32,768; tag layouts for checksums v2 and v3 and the 64-bit flag are
  the kernel's; the escape, same-UUID and last-tag flags are read as the kernel reads them; revoke
  blocks are bounded by their count and by the block; commit and descriptor checksums are the
  kernel's. Hash-tree directories are read as plain directory blocks, which cannot loop. Inline
  data and fast symlinks have no extents.

Not covered: no IPv6 reaches the boundary (it resolves IPv4 only); the boundary has no HTTP/2; a
value written by three readers; `facts.rs` beyond Wave 3G's `show` target.

## Verification

All on polarzero's Mac (M4 Max, 16 cores, 64 GB, macOS 26.5), Zig 0.17.1, Rust 1.99.0, Python
3.14, OpenSSL 3.6.5, 2 December 2026, with the load average between 7 and 66: other agents shared
the Mac.

### Boundary

"Wave 3D" is the prototype with Wave 3D's sixteen patches. "Series" adds this folder's four.
Builds are debug for tests and `--release=safe` for the end-to-end checks, fuzzing and timing.

| Suite | Wave 3D | Series |
|---|---|---|
| The prototype's unit tests | 165 of 165 | 175 of 175 (165 and 10 new runs: 5 new tests of `unescape.zig`, run by both test binaries) |
| Wave 3D's in-process tests (`track5_ported_test.zig`, `wave3d_test.zig`) | 15 of 15 | 15 of 15 |
| Wave 5F's tests (`poc/boundary/wave5f_test.zig`) | **5 of 9** | 9 of 9 |
| Wave 3D's end-to-end checks (`wave3d_e2e.py`) | 178 of 178 (Wave 3D's report) | 178 of 178 |
| The prototype's end-to-end checks (`scripts/e2e.py`) | 126 of 126 (Wave 3D's report) | 126 of 126, on the first run |
| `zig fmt --check src` | clean | clean |

The four failures on Wave 3D's tree are the three W5F-B1 tests (17 leaks each) and the
random-writer fuzz test (5,636 of 12,000). The five that pass: text with escapes and no value is
unchanged on every path; the compressed-stream and address cases above; and the view fuzz test
below.

`poc/boundary/run.sh` rebuilt both trees from this repository and the branch, ran Wave 5F's tests
on both, the unit and in-process tests, `fuzz-soak` and the benchmark on the series, and ended with
`PASS` (`raw/boundary-run.txt`). The end-to-end checks ran on their own, on the same series
(`raw/boundary-e2e-*.txt`).

Bounded fuzzing of the series:

| Driver | Target | Runs | Result |
|---|---|---|---|
| `fuzz-soak`, the prototype's driver, seed `20261202` | `removal`, `guard` | 300,000 each | no failure, no leak |
| `fuzz-soak`, seed `20261202` | `json`, `formats`, `events`, `frames`, `request`, `reply`, `decoders`, `clienthello`, `quic`, `config` | 1,000,000 each | no failure, no leak |
| `wave5f_test.zig`, seed `20261202` | the view: the same in pieces of 1 to 9 bytes and in one, through a sink of bytes and one of runs; each byte names at most `text_per_byte` bytes of text, in order | 40,000 texts (20,000, each with one view and two) | no difference |
| `wave5f_test.zig`, seed `20261203` | 3,000 random keys, one or two of nine writers, both modes, streaming and held | 12,000 outputs | none readable |
| `relay-fuzz`, Wave 3D's driver, seed `20261203` | the patched loop against real gzip, zlib, zstd and brotli compressors; a quarter of the replies escaped, stepped over or cut short | 15,000 replies, 11,508 with a value | none forwarded as it is, none readable, none left uncut, no clean reply cut; 81 s at a load average of 52 to 60, 35 s of CPU |

`fuzz-soak` ran these 10,600,000 runs twice: on the build with patch 19, and on the final one.
Neither found a failure.

### The view's cost

`view-bench` decodes 256 MiB of gzip through the guard of a reply that streams, and prints the best
of three rounds, in seconds per GiB. `dense` text has an escape or a line break about every 10
bytes; `sparse` text about every 100, as a model's reply in JSON.

| Tree | `runs`, dense | `runs`, sparse | `whole`, dense | `whole`, sparse |
|---|---|---|---|---|
| Wave 3D | 8.36 | 7.90 | 8.15 | 7.91 |
| With patches 17 and 18 | 24.9 to 26.6 | 17.5 | 24.0 | |
| With patches 17 to 19 | 11.8 | 5.9 | 11.9 | 4.4 |
| Series (patches 17 to 20), interleaved with the next row | 24.68 | 12.63 | 14.45 | 8.46 |
| Wave 3D, the same runs | 20.48 | 23.31 | 8.57 | 15.81 |
| Series, run by `poc/boundary/run.sh` | 31.88 | 11.26 | | |
| Wave 3D, the same run | 16.57 | 15.91 | | |

The first three rows ran at a load average of 7 to 15. The last four ran at 46 to 66, where one
binary's time changed by up to 2.4 times from one run to the next. Only the ratio of each pair of
rows means something there. Patch 20's own cost could not be told apart from the load.

A profile of patches 17 and 18 (`sample`) put the time in `escape1`, the per-byte `resolve` loop
and the second detector's `feed`. Patch 19 hands each run of bytes that starts no escape to the
search in one call, found sixteen bytes at a time, and decides at once that an `&` starting no
known name is no reference.

### Storage

"Wave 3G" is the repository's files with Wave 3G's patches. "Patched" adds this folder's.
`proc.rs` and `observer.rs` are the repository's in both, as Wave 3G did not patch them, with a
test-access module (`poc/storage/observer/proc_probe.rs`) appended to `proc.rs` in both.

| Suite | Build | Wave 3G | Patched |
|---|---|---|---|
| `delta.rs`, Wave 3G's 18 reproducers | debug, release | 18 of 18 | 18 of 18 |
| `delta.rs`, Wave 3G's 5 unit tests | debug | 5 of 5 | 5 of 5 |
| `delta.rs`, Wave 5F's reproducers | debug, release | **4 of 10** | 11 of 11 |
| observer, Wave 3G's 25 reproducers | debug, release | 25 of 25 | 25 of 25 |
| observer, Wave 5F's reproducers | release | **1 of 5** | 5 of 5 |
| | debug (O1 is timed and runs in release only) | **1 of 4** | 4 of 4 |

On Wave 3G's tree, `delta.rs` has 10 of Wave 5F's tests: the 11th needs `sweep`. The 4 that pass
are P3 (W5F-D4), P5 (Wave 3G's rule frees more, not less, once checkpoint 2 is dropped too), the
failed barrier and the failed seal. The one observer test that passes on Wave 3G's tree is the
tap applying the seed journal's two real transactions, which shows the O4 fix changes nothing that
worked.

Bounded fuzzing, each run stopped at 60 s (`raw/storage-fuzz5f.txt`). "Props" counts outputs that
broke a property: a path that is not `/…` or `<…>` or is longer than PATH_MAX and 32 bytes, an
export line without six columns, more transaction starts than journal blocks or a start naming a
block not held.

| Target | Build | Wave 3G: iterations, panics, props, slowest | Patched: iterations, panics, props, slowest |
|---|---|---|---|
| `shadow` | release | 442,679, 0, 24, 594 ms | 507,074, 0, 0, 116 ms |
| `shadow` | debug | 32,938, 0, 1, 11,954 ms | 44,250, 0, 0, 204 ms |
| `tap` | release | 461,775, 0, 182, 85 ms | 425,325, 0, 0, 162 ms |
| `tap` | debug | 32,954, 0, 15, 442 ms | 51,315, 0, 0, 127 ms |

In all, 1,027,964 iterations on the patched files and 970,346 on Wave 3G's, with no panic on
either. The tap target applied 291,168 transactions with valid checksums on the patched files in
release. On Wave 3G's files the `shadow` target found W5F-O3's loop by itself (`path of 48: 18432
bytes`), and the `tap` target found starts naming overwritten blocks (W5F-O4). Two runs of one
binary with one seed give slightly different counts of accepted and refused transactions:
`HashMap` iteration order is seeded per process.

Wave 3G's own fuzzer on the patched files (`raw/storage-fuzz3g-on-patched.txt`): 5,100,000
iterations in release and 1,020,000 in debug, its six targets, with 0 panics, 0 cap hits and 0
broken properties.

`poc/storage/run.sh 15` rebuilt everything from this repository and the branches, ran every suite
above, and ended with `PASS` (`raw/storage-run.txt`).

## Plan challenges

- **`secret-values`: say how many readers deep the search goes.** Wave 3D proposed "in every form a
  reader of the reply decodes to the value". One reader is not enough: an OAuth `state` is JSON in
  a URL, and a webhook body is often JSON inside a JSON string (W5F-B1). No finite list closes
  this, since each level is another reader. I would write: "in every form one or two readers of
  the reply decode to the value (percent, JSON, JavaScript and HTML escapes as their standards read
  them, event-stream lines, UTF-16), and a value written three times over is not caught, as one
  reversed or hashed is not". Its cost is measured: a second view, and about 1.4 times Wave 3D's
  time on text dense with escapes.
- **`file-changes-from-outside`: say what a fact names when a file has no short path.** A
  directory 5,000 levels deep is legal, and any user can make one. The plan's facts name paths,
  and the export lists every path in full, so its size grows with the square of the depth
  (W5F-O2). I would write: "A fact names a file's path from the root, up to 4,096 bytes; past that,
  from the deepest directory whose path fits, as `<deep INODE>/…`; a file with no path from the
  root is named by its inode." The facts keep the inode and generation in every case, so nothing
  is lost for matching.
- **`thinning-checkpoints`: P3 and P4 are simpler than Wave 4H's challenge says.** Wave 4H asks the
  build brief to limit the restore's check to the entries it uses (P3). Wave 3G's `delta.rs`
  already does (W5F-D4). Wave 4H's P4 says a drop waits for the readers of the checkpoint it drops.
  Counting a checkpoint with a reader as kept for the sweep does the same with no wait: the drop is
  recorded at once, and the next sweep after the reader ends frees what it read (W5F-D2's test).
- **`checkpoint-storage`: a checkpoint that fails to be made is left half.** The entry says "a
  checkpoint is removed whole or not at all". Wave 3G's `delta.rs` answers a request whose delta
  files exist with `AlreadyExists`, and Wave 3G's report has `main.rs` answer it as taken. When the
  folder flush of `Open::create` fails with `ENOSPC`, the files stay and the moment never happened,
  so the request sent again is answered as a checkpoint that holds nothing (W5F-D5). The fix removes
  the files on that failure. A power cut between their creation and the flush still leaves them, so
  `main.rs` needs a rule too. I would add: "A delta that exists and is not the open one belongs to a
  checkpoint that failed: it is removed, and the request is made again."

## Run it

On an Apple-silicon Mac with Zig 0.17.1, Homebrew's `zstd`, `brotli` and `openssl@3.6`, Rust 1.99
and Python 3.14, from a checkout that has the branches `audit/boundary-wave3-hardening` and
`fix/storage-parser-hardening`:

```
research/2026-12-02-boundary-and-storage-wave5-counter-audit/poc/boundary/run.sh        # add `e2e` for the 304 end-to-end checks
research/2026-12-02-boundary-and-storage-wave5-counter-audit/poc/storage/run.sh [SECONDS]
```

Each builds in a temporary folder, deletes it on exit, prints the earlier tree's failures and the
patched tree's passes, and ends with `PASS` or `FAIL`.

## The files

| Path | Holds |
|---|---|
| `poc/boundary/patches/` | Patches 17 to 20, after Wave 3D's sixteen; `git apply -p3` in a copy of the prototype's folder |
| `poc/boundary/wave5f_test.zig` | W5F-B1's reproducers, the compressed-stream and address cases, and the two fuzz tests |
| `poc/boundary/view_bench.zig` | The view's cost |
| `poc/boundary/build.zig`, `run.sh` | Build against a patched copy; the whole run |
| `poc/storage/delta/delta.patch` | `sweep`, and the two flush failures, after Wave 3G's `delta.patch` |
| `poc/storage/delta/repro5f.rs`, `shimfs.rs` | The delta reproducers; Wave 3G's shim with a failing flush and a punch |
| `poc/storage/observer/shadow-proc.patch` | W5F-O1 to O4, after Wave 3G's `facts-shadow.patch` |
| `poc/storage/observer/repro5f.rs`, `fuzz5f.rs`, `proc_probe.rs` | The tap's reproducers, the fuzzer, and the test access appended to `proc.rs` |
| `poc/storage/run.sh` | The whole run |
| `raw/` | What the runs printed |
