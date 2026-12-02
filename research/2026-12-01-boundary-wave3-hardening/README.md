# The boundary prototype's fixes, built and attacked again

An agent's audit, 1–2 December 2026, for polarzero. It takes Track 5's exploit audit of the
Zig boundary prototype (branch `audit/boundary-parser-exploits`, commit `80b5bd8be`, folder
`research/2026-12-01-boundary-parsers-exploit-audit/` there) and does three things with it:

- turns Track 5's eleven fixes, ten of which were never compiled, into one series of patches
  against [`2026-11-30-boundary-tls-parsers-secrets/`](../2026-11-30-boundary-tls-parsers-secrets/),
  built and tested end to end;
- attacks Track 5's fixes, and the parts of the prototype it did not reach (zstd framing, bytes a
  decoder skips, escaped forms, WebSocket, event streams, HTTP/2, bombs in every coding);
- runs the fuzzers Track 5 did not run.

It changes no verdict, writes nothing in `plan/`, and changes no file of the prototype's folder.
Every build and run happened on copies under `/tmp/silo-boundary-wave3d/`, removed at the end.
No value in this folder is real: every key, token and certificate is made up for the run.

## Executive verdict

Track 5's eleven findings are all real: its 6 failing in-process reproducers and 9 failing
end-to-end checks fail the same way here on the unchanged prototype. Its fixes point the right
way, but four of them, applied as written, still let a value through or break the prototype:

- **Fix 1 (zstd) is bypassed by a frame cut short.** A zstd reply whose last block never ends
  gives the program that block's literals, value included, the moment the body ends. The guard
  never decoded them. Track 5's walker holds them until the end, then lets them all go. The
  record says nothing.
- **Fix 3 (percent and `\/` forms) covers 3 of the 9 encodings tried.** A value written `%252F`,
  `\u002B`, `\x2F`, `&#x2F;`, or half-percent-encoded (Python's `quote()`) still reaches the
  program whole in `whole` mode, and so does a value cut across two `data:` lines of an event
  stream. A list of forms cannot keep up with writers. The patch here searches what a reader
  decodes instead.
- **Fix 5 (the placeholder's public prefix) stops the boundary from starting** in `whole` mode
  when the rest of a value repeats its own first 12 bytes (`BadSecrets`), and shortens what the
  record says was removed. Refined here: `runs` only, and the record still names the whole value.
- **Fix 11's chunk-size limit, done the obvious way, crashes the helper.** Dropping the 16-digit
  cap in favour of a size check lets 256 leading zeros overflow the digit counter (`u8`), which
  panics in a safe build. The patch keeps both checks.

Three ways to the value are new here, each through the prototype as it is and, for the first
two, through Track 5's fix too. Each gave the program all 43 bytes of the value, with nothing in
the record:

| # | Severity | What a host sends back | Prototype | Track 5's fix 1 | This series |
|---|---|---|---|---|---|
| [N1](#n1-a-zstd-frame-cut-short) | High | a zstd reply cut inside its last block | leaks | **leaks** | cut, nothing of the block sent |
| [N2](#n2-bytes-a-decoder-skips) | High | the value in a zstd skippable frame, a gzip name, comment or extra field, a brotli metadata block | leaks | **leaks** | cut, or written again without them |
| [N3](#n3-escaped-forms-track-5s-fix-did-not-cover) | High in `whole`, medium in `runs` | the value escaped six more ways than Track 5's forms, or cut across event-stream lines | leaks | not built | removed |

With the sixteen patches of [`patches/`](patches/) applied, every check of this folder holds:
the prototype's 165 unit tests (its 144 and 21 new), its 126 end-to-end checks, Track 5's 15
end-to-end checks and 11 ported in-process tests, and the 4 in-process and 178 end-to-end checks
of this folder, against 93 of 178 on the prototype. A 32 KB bomb that cost the prototype 2.1 GiB
costs 25 MiB. The bounded fuzz runs found no failure of the boundary
(see [Bounded fuzzing](#bounded-fuzzing)). No way was found to get a value without a host that sends it
back, and none to send a value to a host it is not for.

## Track 5's fixes, one by one

| Fix | Track 5's diff, as written | What the series does |
|---|---|---|
| 1 zstd blocks held | Compiles, closes its reproducer. Bypassed by N1; forwards N2's skippable frames. | Patch 1 is the diff as written. Patch 2 moves the loop into `guard.Relay` (so tests run the boundary's own loop) and cuts a stream whose coding does not end where the body ends, checked by the decoder and by the zstd walker. Patch 3 searches the coded bytes as they came too (N2). |
| 2 heads, 101, WebSocket, trailers | Right list. Misses a ping between two fragments of a message (a client joins the fragments, the search would not), masked frames from the host, and RSV2/RSV3. Cutting every RSV1 frame breaks most clients, which offer `permessage-deflate` by default. | Patch 6: every `1xx` and `101` head searched; a `101` the request did not ask for (`h2c`) is cut; compressed trailers held and searched; a host's frames searched with a new `ws.Splitter` (fragments joined, control payloads searched whole); masked, compressed or reserved frames cut; `Sec-WebSocket-Extensions` dropped from an upgrade to a host with a secret, so compression is never agreed. |
| 3 percent forms, 9 `\/` | Three encodings of the nine tried (N3). | Patches 9 and 11: `unescape.zig` and `escaped.zig`. Every reply byte is also searched as a reader decodes it. A match found only there is written `*` in place in a reply that streams, in a held reply and in a head; a compressed reply is cut. |
| 4 private addresses | Right. Also needed in a limited computer (the plan's own example of a listed name pointing at a private address), on the `CONNECT` way, and for IPv6. | Patch 7: `net.isPublic`, the asked port kept, `CONNECT`'s port read, one lookup checked and connected to. `net.isPublic6` (NAT64 `64:ff9b::/96`, mapped, 6to4, ULA, link-local) is written and tested, not wired: the prototype resolves IPv4 only. |
| 5 public prefix | Breaks `whole` (`BadSecrets`) and the record's removal length. | Patches 10 and 13: `runs` only, and a removal right after the prefix, with the prefix in the text, is recorded as the whole value. |
| 6 held reply capped | Right. | Patch 4: 16 MiB, then the held bytes stream through the guard. |
| 7 lone UTF-16 half | Right. Reading it as U+FFFD contradicts one assertion of the prototype's own JSON test, which listed `"\ud800"` as refused. | Patch 8, and patch 15: a call that held a half alone is read in full, and its record line says how many halves (`lone_utf16_halves`). That assertion moves to a new test that reads the half as U+FFFD. |
| 8 two `Content-Encoding` | Right. | Patch 5. |
| 10 the record's last search | Right for what `esc` writes. The model parser still gets a reply before removal. | The reader's view (patch 9) runs on every line of the record, which covers `esc`'s escapes and the encodings of N3. |
| 11 smaller faults | The chunk-size limit, done by dropping the digit cap, panics (above). | Patch 12: buffers wiped, chunks over 2^40 refused, upstream security level 2 and no common-name fallback, 256 connections at once and one deadline for a `CONNECT` head, request trailers searched for placeholders, the path's length recorded, leaf certificates renewed a week before they end. |

Patches 14 and 16 teach the prototype's own `removal`, `guard` and `json` fuzz targets the new
behaviour, so their references do not call a correct result a failure. The patches are numbered in the order
they were written: a refinement comes after the patch it refines.

## Net-new findings

### N1. A zstd frame cut short

**High.** Breaks `secret-value-never-inside`, and Track 5's fix 1.

- **Where:** `src/guard.zig:85` (`finish`) returns `forward` without asking the decoder whether
  the stream ended (`decode.Decoder.atEnd` exists and is used only by the held path,
  `src/boundary.zig:1122`). The streaming loop then writes everything held
  (`src/boundary.zig:1074`, and Track 5's loop the same).
- **Why:** zstd decodes a compressed block only once all of it came. A block cut short is never
  decoded, so never searched. Its literals hold the value as it is when what follows is random or
  already compressed (Track 5's finding 1). Track 5's walker holds the block's bytes because the
  block never settles, and when the body ends, the loop sends everything.
- **Exploit:** a host answers with `Connection: close` and no length, or a whole chunked body,
  holding a zstd frame that stops inside its last block. A compressor killed mid-reply does this.
- **Reproducer:** `poc/wave3d_e2e.py ztrunc`, and in-process `poc/wave3d_test.zig`:

  ```
  zstd frame of 24667 bytes, cut to 22667: the value stored as it is at byte 25
  [prototype]     a zstd frame cut short by the host's close: the program got 22761 bytes, 43 of the value's 43 bytes in runs of 12, whole value present; record []
  [Track 5 fix 1] a zstd frame cut short by the host's close: the program got 22761 bytes, 43 of the value's 43 bytes in runs of 12, whole value present; record []
  [this series]   a zstd frame cut short by the host's close: the program got 103 bytes, 0 of the value's 43 bytes in runs of 12; record [('reply-cut', 'not-what-its-coding-says')]
  ```
- **Fix:** patch 2. `Guard.finish` cuts a stream the decoder says is not at its end, and
  `Relay.decide` also asks the zstd walker. A reply held whole already did this.

### N2. Bytes a decoder skips

**High.** Breaks `secret-value-never-inside`. Every coding the boundary reads has a place whose
bytes its decoder steps over: a zstd skippable frame (`0x184D2A50` to `0x184D2A5F`), a gzip
member's name, comment and extra field (RFC 1952, 2.3.1), a brotli metadata block (RFC 7932,
9.2). The program receives those bytes as they are.

- **Where:** the guard searches only what the decoder outputs (`src/guard.zig:57-68`). A reply
  held whole goes on as it came when the decoded body holds no value (`src/boundary.zig:1128`).
  Track 5's walker steps over skippable frames whole and then lets them go.
- **Exploit:** the host has to write the value there. A download whose gzip name comes from the
  request (`GzipFile(filename=…)`, `gzip -N`) is the plainest case.
- **Reproducer:** `poc/wave3d_e2e.py zskip skipped`, 14 checks; each prints, on the prototype and
  on Track 5's fix 1:

  ```
  a skippable frame 0x184D2A50 carrying the value (length): the program got 167 bytes, 43 of the value's 43 bytes in runs of 12, whole value present; record []
  the value in a gzip file name (FNAME) (chunked): the program got 193 bytes, 43 of the value's 43 bytes in runs of 12, whole value present; record []
  the value in a brotli metadata block (length): the program got 677 bytes, 43 of the value's 43 bytes in runs of 12, whole value present; record []
  ```

  With the series: a held reply is written again from its decoded body, which leaves the skipped
  bytes out (`reply-rewritten`); a reply that streams is cut (`value-in-a-compressed-reply`).
  `poc/w3codecs.py` writes these streams by hand; `brotli -d` and Python's gzip and zstd read
  them back.
- **Fix:** patch 3. The guard searches the coded bytes as they came too, with its own detector
  that holds and cuts as the decoded one does. Track 5's controls still pass, and the prototype's
  "a reply that says gzip and is not" still records `not-what-its-coding-says`: the decoder runs
  first.

### N3. Escaped forms Track 5's fix did not cover

**High in `whole`, medium in `runs`.** Breaks `secret-value-never-inside`. Track 5 added the
swap's own percent-encoding, its lower-case hex, and JSON's `\/` as forms. Writers choose
differently, and the program decodes them all. In `runs` a value is caught when 12 of its
characters stand in a row as they are; a base64 key, with a symbol at most every 11 characters,
leaves no such run once its symbols are escaped (Track 5's finding 3).

- **Reproducer:** `poc/wave3d_e2e.py escapes escapes-whole`, 83 checks. Each encoding is sent back
  in a `Location` header, a plain body, a gzip body held whole and a gzip body that streams, in
  `runs` and in `whole`. The value is the lab's (`echo_9fK2…sGcE+a/U=A`), whose symbols all stand
  at its end, so in `runs` its first 37 characters are caught however the rest is written; the
  unit tests of `escaped.zig` (patch 9) use a base64 key in both modes. On the prototype, 42 of
  the 83 checks fail. In `whole`, every encoding fails in every place, and so do the event-stream
  lines, the trailer and the password; only the record's last search holds. In `runs`, the one
  failure is the JSON-escaped WebSocket message, which no search reaches (Track 5's finding 2).
  Each check counts what a URL, JSON, JavaScript, HTML or event-stream reader decodes from the
  bytes the program got, its chunks joined and its gzip undone. The table gives the bytes readable
  in a `Location` header; in a plain body it is 36 to 40, since the test's body never ends and the
  redactor holds its last bytes:

  | Written as | Example | `whole` on the prototype |
  |---|---|---|
  | percent, upper hex (the swap's own) | `q7Yb%2F3kZ%2B…` | 43 of 43 bytes readable |
  | percent, lower hex (.NET's `UrlEncode`) | `q7Yb%2f3kZ%2b…` | 43 |
  | percent, twice (a URL inside a URL) | `q7Yb%252F…` | 43 |
  | percent, `/` left (Python's `quote()`) | `q7Yb/3kZ%2B…` | 43 |
  | JSON `\/` (PHP) | `q7Yb\/3kZ+…` | 43 |
  | JSON `\u002B` (.NET's `System.Text.Json`) | `3kZ\u002BRf0…` | 43 |
  | JSON `\u00XX` for every symbol | `q7Yb\u002f3kZ…` | 43 |
  | JavaScript `\x2F` | `q7Yb\x2F3kZ…` | 43 |
  | HTML `&#x2F;` and `&#43;` | `q7Yb&#x2F;3kZ&#43;…` | 43 |
  | two `data:` lines of an event stream | `data: …mQ7xT4vB8nL1pW6⏎data: zR3yH5…` | 43, identity and gzip |
  | a form field, a password with spaces | `correct+horse%2Bbattery…` | 29 of 30 bytes readable |

- **Fix:** patches 9 and 11. `unescape.zig` makes a reader's view of the text: `%XX` and `%25XX`
  in either case, JSON's escapes and `\uXXXX`, `\xXX`, HTML's named and numeric entities, and, in a
  body, line breaks and the `data:` that starts an event stream's next line dropped. `+` stays
  `+`, since base64 values hold it; a value with a space gets one more form, its spaces written
  `+`. The streaming `Redactor` runs a second matcher over the view and holds back what a match
  there could still cover. A match with a byte from an escape is written `*` over every byte it
  was written with, escapes included, so JSON stays JSON. A match with no escaped byte is the
  value as it is, which the plain search already replaces with the placeholder. Heads, trailers,
  WebSocket control payloads, held replies and every line of the record go through
  `escaped.redactAll`. The guard of a compressed reply cuts on a match in the view.
- **Cost:** a reader's view holds up to 26 bytes of text per byte of value while a match could
  be under way, and at most 16 dropped bytes in a row, so a stream of blank lines cannot make it
  hold without end. The `Redactor`'s buffer grows by that factor: for a 64-byte value in `whole`,
  about 70 KiB per connection.

### What held, newly tried

These hold on the prototype as it is, and still hold with the series:

- **zstd:** two frames with the value split across them (levels 1 and 19, held and streaming),
  raw blocks, a reserved block type, a wrong checksum, a content size that lies, every block
  header split one byte per TLS record (`zcat`, `zedge`, 20 checks).
- **Event streams:** the value in a comment line, an `id:`, an `event:`, a `retry:`, and between
  two halves of a UTF-8 character cut across chunks, identity and gzip (`sse`, 10 checks).
- **HTTP/2:** the prototype has no HTTP/2, so HPACK tables, `CONTINUATION` floods, rapid reset,
  `:authority` against `Host` and `DATA` padding have nothing to act on. What reaches it: a program
  that offers only `h2` is refused in the handshake (`no_application_protocol`); the `PRI`
  preface is refused (Track 5's control). An `h2c` upgrade was the one way in: the prototype
  forwarded the host's `101` head, value included, as an interim reply, then refused the HTTP/2
  frames after it. With the series the `101` is cut (`upgrade-not-read`) and the program gets
  nothing (`h2`, 3 checks).
- **A model named twice** in one call is recorded twice (`twice=model`).

Two more cases of Track 5's findings, measured here for the first time:

- **Finding 4 in a limited computer.** A name on the list that resolves to the loopback was
  connected to, on the handoff way and on the `CONNECT` way (`private`, 4 checks). This is the
  case the plan's note on `name-lookups` cites from Claude Code's sandbox.
- **Finding 6 in every coding, and finding 11's threads.** On the prototype, 16 bomb requests
  took the helper to 9.5 GiB, and it kept that memory. A 796-byte brotli reply alone cost
  1.1 GiB, and so did a 917 KB gzip or deflate reply. 400 connections that send no ClientHello
  held 412 threads. `NaN` before the model's name (Python's reader takes it) left a call with no
  fact and no `not_read` line, as Track 5's lone UTF-16 half did.

## Verification

All runs on polarzero's M4 Max, macOS 26.5, Zig 0.17.1, OpenSSL 3.6.5, Python 3.14, with the
load average between 24 and 83: other agents shared the Mac. "Prototype" is the folder as it is in
the repository. "Track 5 fix 1" is patch 1 alone. "Series" is all sixteen patches, applied with
`git apply -p3` to a fresh copy of the folder and built `--release=safe`.

| Suite | Prototype | Track 5 fix 1 | Series |
|---|---|---|---|
| The prototype's unit tests, fresh cache | 144 of 144 | not run alone | 165 of 165 (144 and 21 new) |
| The prototype's `scripts/e2e.py` | 126 of 126 (third run; the first two stopped at the flaky check below) | not run | 126 of 126, twice |
| Track 5's `exploits_test.zig` | 7 of 13: its 6 reproducers fail | | ported: 11 of 11 (`poc/track5_ported_test.zig`) |
| Track 5's `exploits_e2e.py` | 6 of 15: its 9 checks fail | | 15 of 15 |
| `poc/wave3d_test.zig` | needs the series | | 4 of 4 |
| `poc/wave3d_e2e.py` | **93 of 178** | **94 of 178** | **178 of 178** |
| `zig fmt --check src` | clean | | clean |

`poc/wave3d_e2e.py` by section (failing checks; each reply check counts the swap and the leak):

| Section | Checks | Prototype | Track 5 fix 1 | Series |
|---|---|---|---|---|
| `ztrunc` zstd frame cut short (N1) | 4 | 2 | 2 | 0 |
| `zskip` skippable frames (N2) | 8 | 4 | 4 | 0 |
| `zcat` frames in a row | 8 | 0 | 0 | 0 |
| `zedge` raw, reserved, checksum, content size, split headers | 8 | 0 | 0 | 0 |
| `skipped` gzip header fields, brotli metadata (N2) | 16 | 8 | 8 | 0 |
| `bombs` every coding, held and streaming | 16 | 8 | 7 | 0 |
| `heads` 1xx heads, compressed trailers (finding 2) | 5 | 4 | 4 | 0 |
| `ws` WebSocket frames (finding 2) | 7 | 7 | 7 | 0 |
| `h2` h2c and an h2-only program | 3 | 1 | 1 | 0 |
| `calls` lone halves, `NaN`, a model named twice (finding 7) | 4 | 3 | 3 | 0 |
| `escapes` in `runs` (N3) | 41 | 1 | 1 | 0 |
| `escapes-whole` in `whole` (N3) | 42 | 41 | 41 | 0 |
| `limits` threads, chunk size (finding 11) | 2 | 2 | 2 | 0 |
| `sse` every field of an event stream | 10 | 0 | 0 | 0 |
| `private` names that point at the loopback (finding 4) | 4 | 4 | 4 | 0 |

### Decompression bombs, peak RSS of the helper

`poc/wave3d_e2e.py bombs`: one, then two connections at once, held whole (`Content-Length`) and
streaming (chunked). The prototype keeps what it took, so its base climbs from one line to the
next.

| Coding | Bytes sent | Decodes to | Framing | Prototype, peak, 1 then 2 connections | Series, peak, 1 then 2 connections |
|---|---|---|---|---|---|
| zstd | 32,018 | 1,000 MiB | held | +2,159 MiB, then 4,650 MiB in all | +25 MiB, then 79 MiB in all |
| gzip | 917,278 | 900 MiB | held | +1,139, then 7,030 | +0, then 83 |
| deflate | 917,266 | 900 MiB | held | +1,137, then 8,135 | +23, then 78 |
| brotli | 796 | 1,000 MiB | held | +1,137, then 9,767 | +39, then 104 |
| all four | | | streaming | +0 | +0 |

A reply that streams already decoded into 64 KiB at a time. Each reply reached the program
whole in both builds. The series takes 6 to 11 s per 1,000 MiB where the prototype took 1 to 2 s.
A build of the series before patch 9 took 1 to 2 s too, so the time is the reader's view (N3),
which takes the decoded bytes one at a time; a fast path over runs with no `%`, `\`, `&` or line
break would win most of it back. Track 5 measured zstd only.

## Bounded fuzzing

Every run is bounded by its count of inputs, on the series' `--release=safe` build. Outputs are
in `raw/fuzz-*.txt`.

| Driver | Target | Inputs | Time | Result |
|---|---|---|---|---|
| `relay-fuzz` (new, `poc/relay_fuzz.zig`), seed `20261203` | `guard.Relay`, the patched loop, against real gzip, zlib, zstd and brotli compressors; a quarter of the replies escaped, stepped over or cut short | 200,000 replies, 4.8 GB coded | 424 s | no value forwarded as it is, none readable by a decoder and an unescaper, every reply with a value cut, no clean reply cut |
| Zig's fuzzer, `--fuzz=200K` | `guard` (Track 5 did not run it) | 201,761, 1,396 unique | 572 s | no failure; coverage of the test binary 5.52% |
| Zig's fuzzer, `--fuzz=20K`, same cache | `removal` (the `Redactor`, which now holds the reader's view) | 20,789 more, 535 new unique | 245 s | no failure; coverage 8.50% |
| `fuzz-soak`, the prototype's driver, seed `20261203` | `formats`, `events`, `frames`, `request`, `reply`, `decoders`, `clienthello`, `quic`, `config` | 5,000,000 each | 3 to 21 s each | no failure, no leak |
| `fuzz-soak` | `json` | 361, then 5,000,000 | 5 s | failed at run 361 on a JSON string with UTF-16 halves alone, which patch 8 reads as U+FFFD and Zig's `std.json` refuses: the target's reference was wrong, not the tokenizer. Patch 16 adds it to the target's kept differences; the same seed then ran 5,000,000 with no failure |
| `fuzz-soak` | `guard` | 1,000,000 | 36 s | no failure, no leak |
| `fuzz-soak` | `removal`, `mint` | 300,000 each | 70 s, 28 s | no failure, no leak |

In all: 51.6 million runs under the prototype's driver, 222,550 under Zig's fuzzer, and 200,000
under `relay-fuzz`. Track 5's `guard-fuzz` is the same reply generator on the old loop, where
zstd forwarded the value in 14,338 of 56,416 replies.

## Plan challenges

Net-new here; Track 5's are not repeated.

- **`secret-values`: "as it is, as base64, or as a run of 12 or more of its characters".**
  Track 5 proposed adding "every encoding the swap applies". Nine writers' encodings were tried
  here, and Track 5's list of forms covered three (N3). In its place: "in every form a reader of the reply
  decodes to the value: percent, JSON, JavaScript and HTML escapes, and lines an event stream
  joins". It can be built and run (patches 9 and 11); its cost is a second matcher per stream.
- **`secret-values`: "A compressed reply whose bytes already sent would hold the value is cut".**
  Two cases fall outside it. A reply whose coding stops before its body ends holds bytes no decoder
  ever read (N1). Every coding carries bytes its decoder skips (N2). In its place: "a compressed
  reply is searched as it came and as it decodes, and one whose coding does not end where its body
  ends is cut".
- **`ending-the-encrypted-connection`, and the swap that "changes no byte but the placeholder".**
  To read a host's WebSocket frames when a value went to it, the series drops the program's
  `Sec-WebSocket-Extensions` offer, so `permessage-deflate` is never agreed. That changes the
  request beyond the placeholder. The alternatives are to decode `permessage-deflate` (raw deflate
  with context kept across messages, a decoder the boundary already links), or to cut every
  compressed message, which breaks most clients: Python's `websockets` and Node's `ws` offer
  compression by default. The plan should say which.
- **`name-lookups` and `device-out-of-reach` on a Mac with a fake-IP proxy.** Surge, ClashX and
  similar tools answer every lookup on the Mac with an address in `198.18.0.0/15`. The prototype
  resolves with the Mac's resolver, so with the private-address rule every name the computer
  reaches through the boundary is refused on such a Mac. `name-lookups` recommends that Silo answer
  lookups itself; it does not say which upstream Silo asks. If Silo asks the Mac's resolver, these
  users lose the network; if it asks its own upstream, the user's proxy is bypassed. The owner's
  call; this audit only shows the conflict.

## What was verified and what was not

Verified, with the outputs in `raw/`:

- Every Track 5 finding fails on the prototype as Track 5 reported, and holds with the series:
  its 15 end-to-end checks hold, and its 6 failing in-process reproducers pass, ported to call the
  patched modules where Track 5's tests ran a copy of the old loop (`poc/track5_ported_test.zig`;
  the assertions are Track 5's). One inventory test changed meaning: Track 5 recorded that a
  chunk of 2^64 − 1 bytes was taken, and the ported test checks it is refused.
- N1 to N3 through the prototype's own binary, real TLS on the loopback, and its stand-in host:
  failing on the prototype (and N1, N2 on Track 5's fix 1), holding with the series.
- The series applies cleanly to the folder in the repository, and is `zig fmt`-clean.

Not verified:

- **No real host was reached.** Every reply was written by the tests. That real servers write
  gzip names from requests, or echo values in the encodings tried, comes from how common
  libraries behave, not from a capture.
- **IPv6.** `net.isPublic6` is unit-tested only. The prototype resolves IPv4 only.
- **Upstream TLS at security level 2, and no common-name fallback,** were compiled, and the
  prototype's 25 TLS checks still pass; no host with a 1024-bit RSA key or a certificate without a
  DNS name was tried.
- **Leaf renewal** was not run: it needs the helper's clock 23 days on.
- **`permessage-deflate`** is refused, not decoded. What a program sends to a read host that is not
  a model host after an upgrade is still not read (Track 5's challenge stands).
- **The model parser still gets a reply's content before removal** (the second half of Track 5's
  fix 10). The record's last search, now over the reader's view, is what keeps values out of it.
- **One check of the prototype is flaky under load:** "8 MiB each way" in the `exchange` group
  timed out writing in 2 of 3 full runs on the unchanged prototype and in 1 of 3 runs of the group
  alone with an earlier build of the series, and passed in the others, among them all four full
  runs of the final builds. Its stand-in builds the 8 MiB body with
  `body += chunk`, which copies quadratically; at load averages of 44 to 83 that takes longer than
  the client's 20 s timeout. It is not a fault of the boundary, and this audit did not change the
  stand-in.
- Domain fronting, timing, BoringSSL and LibreSSL, as in Track 5's report.

## Run it

On an Apple-silicon Mac with Zig 0.17.1, Homebrew's `openssl@3.6`, `zstd`, `brotli`, and Python
3.14. Build output goes outside the repository:

```
H=$PWD                                                                   # this folder
S=/tmp/silo-boundary-wave3d
mkdir -p $S && cp -R ../2026-11-30-boundary-tls-parsers-secrets $S/proto
(cd $S/proto && git apply -p3 $H/patches/*.patch)
(cd $S/proto && zig build test --cache-dir $S/zc && zig build --release=safe --cache-dir $S/zc --prefix $S/out)
(cd poc && zig build test -Dproto=$S/proto --cache-dir $S/zc-poc)                      # 15 tests
(cd poc && zig build --release=safe -Dproto=$S/proto --cache-dir $S/zc-poc --prefix $S/out-poc)
SILO_PROTO=$S/proto SILO_SCRATCH=$S/scratch SILO_BOUNDARY=$S/out/bin/silo-boundary-proto python3.14 poc/wave3d_e2e.py
$S/out-poc/bin/relay-fuzz 200000 20261203 -
```

`wave3d_e2e.py` runs against any build: the prototype's own shows N1 to N3 failing. Its `bombs`
section makes the prototype take about 9.5 GiB, which it keeps until it stops.

## The files

| Path | Holds |
|---|---|
| `patches/` | The sixteen patches, in order, against `research/2026-11-30-boundary-tls-parsers-secrets/`; `git apply` from the repository's root, or `git apply -p3` in a copy of the folder |
| `poc/wave3d_e2e.py` | 178 end-to-end checks, on the prototype's binary and stand-in |
| `poc/w3codecs.py` | Hand-made streams: skippable frames, gzip header fields, brotli metadata, raw zstd frames, bombs |
| `poc/wave3d_test.zig` | 4 in-process reproducers on the patched modules |
| `poc/track5_ported_test.zig` | Track 5's 11 in-process tests, run on the patched modules |
| `poc/relay_fuzz.zig` | The patched loop against real compressors, truncation, skipped bytes and escaped values |
| `poc/build.zig` | Builds the above against a patched copy |
| `raw/` | What each run printed |
