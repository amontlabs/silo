# The boundary on this Mac: ending TLS, swapping secrets, removing them from replies, reading four formats

An agent's work, 30 November and 1 December 2026, for polarzero. `ending-the-encrypted-connection`,
`secret-placeholder`, `secret-values`, `secret-and-prompt-cache` and `adapters-follow-formats` are
taken, and every number behind them came from Linux prototypes. This folder builds the same pieces
in Zig 0.17.1 as one runnable boundary, runs it on polarzero's M4 Max against real TLS clients and
hostile ones, fuzzes every reader of bytes a computer or a host controls, and measures what it
costs. It changes no verdict and writes nothing in `plan/`.

No value in this folder is real. Every key, token and certificate is made up for the run.

## The answers

- **Ending the encrypted connection works in Zig with OpenSSL behind 322 lines of C.** One file,
  `src/c/tlsglue.c`, is all the boundary uses of a TLS library. It compiled unchanged against
  OpenSSL 3.6.5 and OpenSSL 4.1.0, and the same 126 end-to-end checks held on both. Zig's own
  `std.crypto.tls` cannot do the job: it has a client and no server, no ALPN, and a cipher list
  fixed in its source.
- **Certificates are made in Zig, with no TLS library involved.** `src/mint.zig` makes Silo's
  authority and a certificate per host with the standard library's ECDSA P-256: 95 µs a
  certificate. curl (LibreSSL), Python 3.12, 3.13 and 3.14, Node 26, Bun, Deno (rustls) and Go
  each took them, and each one's refusal without Silo's authority is in the record with its own
  cause.
- **The swap leaves every other byte alone, on the wire.** A request with its own header order,
  casing and spacing, and a 200,000-byte body holding every byte value, reached the host
  identical but for the value in place of the placeholder. The swap only edits the head, so a
  request's `Content-Length` never changes. All six declared places work. A placeholder anywhere
  else is forwarded and noted: another header, another host, another computer's, a body (as it is
  or in base64, also inside a gzip body).
- **Searching a reply costs 12 to 15 µs for each 16 KiB, and holds back 12 bytes.** That is 1.1 to
  1.4 GB/s for one secret and 1.0 GB/s for 50, with runtime safety checks on. A compressed reply
  is decoded and searched at 520 to 630 MB/s (gzip, zstd) and 310 to 450 MB/s (brotli).
- **A value never reached the client in the 29 removal checks**: as it is, cut by chunks of 1 to
  1,000 bytes, cut between two deliveries at each of its 42 inner positions, one byte at a time,
  in base64 in 48 shapes, in headers, in a trailer, in an event stream. A short compressed reply is
  held whole and written again with the value replaced. A compressed stream is cut before the
  value's bytes. 75,000 bytes of zstd that unpack to 1.5 GiB are cut at the limit, and the
  boundary's memory grew by 1.1 MiB.
- **Four format parsers read the same facts from a reply read whole and from its stream.**
  Anthropic's Messages, OpenAI's Responses (also as WebSocket messages), OpenAI's Chat Completions
  and Google's generateContent. They allocate nothing, and read a reply's events at 590 MB/s and
  a request's JSON at 1.4 to 1.7 GB/s.
- **126 million fuzz runs, no crash, no leak, after five faults were found and fixed.** 13 targets
  ran under a mutating driver written for this study, 63 million runs of them on the final code,
  and one under Zig's own fuzzer. Each target compares what it reads with something else. The
  faults are listed below.
- **Four things the plan should weigh**, in "For the plan": the rule "a run of 12 or more of its
  characters" lets a reply answer questions about the value; refusing the encrypted-name
  extension refuses Chrome and Firefox; the engine's placeholder is not the one the plan
  describes; and the boundary should offer only HTTP/1.1 on the hosts it reads, for now.

## What ran

Everything ran on polarzero's Mac: an M4 Max (12 performance and 4 efficiency cores, 64 GB),
macOS 26.5 (25F71). Other agents' builds and benchmarks shared it: the 1-minute load average was
between 84 and 149 the whole time. Every timed block held the shared lock
`/tmp/silo-bench-measure.lock`, and every timing is the best or the median of several rounds, as
each table says.

- **Zig 0.17.1**, every binary built with `--release=safe`: runtime safety checks on, as the
  engine ships.
- **The boundary**, `silo-boundary-proto`: 12,300 lines of Zig and 630 of C, tests, fuzz targets
  and benchmark included. It takes connections
  the way the network stack hands them over (a PROXY protocol header first, as the gvproxy
  hand-off of `2026-11-30-network-stack-mac-benchmark` sends), or from a program told to use it
  as a proxy (`CONNECT`).
- **TLS**: OpenSSL 3.6.5 and 4.1.0 from Homebrew, linked statically. **Decoders**: zlib 1.2.12
  (macOS), zstd 1.5.7 and brotli 1.2.0 (Homebrew), linked statically behind `src/c/codec.c`.
- **A stand-in host**, `scripts/standin.py` on Python 3.14: it presents a certificate for each
  name, keeps every request it receives byte for byte, and answers with bytes the test wrote,
  well-formed or not, cut where the test says.
- **Clients**: a raw client in Python that sends exactly the bytes a test wants; a ClientHello
  written by hand; OpenSSL 4.1's `s_client`; and eight real programs, each with the TLS client
  it ships with (`raw/clients.txt`).

## Architecture, and the TLS stack for Zig

### What happens to a connection

1. The boundary looks at the first TLS record without taking it from the socket
   (`src/clienthello.zig`): the server name, the protocols offered, the versions, and whether
   the encrypted-name extension is there. A ClientHello that does not fit in one record is
   refused, so that this reader and the TLS library after it cannot be given two messages.
2. It decides. No name, or an address as the name: refused in a limited computer. A host not on
   the list: refused. A host that is not read: passed encrypted to the address the boundary
   finds for the name, whatever address the computer asked for. Every refusal is a TLS alert
   sent at once: each check allows it half a second.
3. For a host it reads, it reaches the host first: TCP, then TLS with the host's name, its
   certificate checked against one file of roots. Nothing else is loaded, so nothing the
   computer trusts can count.
4. Only then does it answer the program, with a certificate made for that name
   (`src/mint.zig`) and HTTP/1.1 selected. After the handshake it checks that the library read
   the same name it decided by.
5. Between the two it reads HTTP/1.1 strictly (`src/http1.zig`), swaps (`src/swap.zig`),
   forwards the body as it came, and searches the reply (`src/redact.zig`, `src/guard.zig`). On
   a model host the request and the reply also go to the format's parser (`src/call.zig`).

Reaching the host before answering the program costs one handshake of waiting, and gives a clean
failure: when the host's certificate fails, the program gets a TLS alert and the record gets the
cause. Nothing is half-open.

### The TLS library

| | Server side, TLS 1.3 | ALPN | Versions and suites set | One file of roots | Why a handshake failed | Here |
|---|---|---|---|---|---|---|
| Zig `std.crypto.tls` 0.17.1 | no: client only | none | no: fixed in source | yes | an alert code | read in source, `lib/std/crypto/tls/` |
| OpenSSL 3.6.5 | yes | yes | yes | yes | alerts both ways, the check's code, the messages sent | **ran**: 126 of 126 |
| OpenSSL 4.1.0 | yes | yes | yes | yes | the same | **ran**: 126 of 126, same glue |
| BoringSSL, LibreSSL | by their documentation: yes | yes | BoringSSL fixes the TLS 1.3 suites | yes | the same calls | not built here (see "What was not verified") |
| wolfSSL, mbedTLS, rustls-ffi | by their documentation: yes | yes | yes | yes | each its own interface | not built here |

Recommended for `silo-helper`: **OpenSSL 3.x, its long-term line, statically linked, behind the
glue of this folder, with certificates and the ClientHello handled in Zig.** The reasons, each
measured here:

- The glue is 18 calls. It never asks the library to make a certificate, to pick one by name,
  or to choose a protocol: Zig has read the ClientHello and made the certificate before the
  library sees a byte. So the library needs no callback for early ClientHello or for
  certificates, and changing it later means rewriting one C file.
- It moved from OpenSSL 3.6 to 4.1 with one call replaced (4.0 marks `SSL_set1_host` as
  deprecated; the glue sets the name through the verification parameters, which every library of
  the family has).
- The settings are written once, in `tlsglue.c`, and the boundary writes them in the record when
  it starts: TLS 1.2 to 1.3; the three TLS 1.3 suites; six TLS 1.2 suites, all with an ephemeral
  key exchange and an AEAD cipher; groups X25519MLKEM768, X25519, P-256, P-384; no compression,
  renegotiation, session tickets or early data; partial wildcards refused.
- What it costs: 5.8 MB of binary, C code in the process that holds the values, and OpenSSL's
  pace of security releases.

What a failed handshake gives the record, each seen at least once here:

| `why` | Side | Seen from |
|---|---|---|
| `certificate-refused` | computer | curl and Python (`unknown_ca`), Go (`bad_certificate`) |
| `closed-after-certificate` | computer | Node 26, Bun, Deno: they hang up and say nothing in TLS |
| `no-common-tls`, `no-common-protocol` | computer | a TLS 1.1 client; a client that offers only `h2` |
| `certificate-for-another-name`, `certificate-from-an-unknown-authority`, `certificate-out-of-date` | host | the stand-in with each kind of certificate |
| `no-common-tls` | host | a host that speaks TLS 1.1 only |

Node and Deno made OpenSSL answer their hang-up with an alert of its own (`decode_error`), which
at first was recorded as the cause. The hang-up is the cause, and is now read first
(`src/tls.zig`).

### HTTP/2, the encrypted name, and HTTP/3

- **HTTP/2 is not built.** The boundary offers the host and selects for the program one
  protocol, `http/1.1`. Every client tried took it, including those that offer `h2` first. A
  client that offers only `h2` fails its handshake, and the record says `no-common-protocol`.
  Checking `:authority` needs HTTP/2 ended on both sides, which this folder does not do.
- **The encrypted-name extension (ECH) needs no refusal on a host Silo reads.** The boundary is
  the TLS server there. Like any server without the key, it ignores the extension and answers
  the name in clear. OpenSSL 4.1's client with a random extension (`-ech_grease`, what Chrome and
  Firefox send on every connection) completed its exchange through the boundary.
- **HTTP/3.** `src/quic.zig` tells a QUIC first packet from other UDP and reads the server name
  out of it, for versions 1 and 2, with the ClientHello in one frame or in several out of order.
  Its keys match RFC 9001's example. It is a function with tests and a fuzz target: it is not
  wired to a socket, since the refusal itself belongs to the network stack.

## The swap and the removal: measurements and hostile results

### The swap

`src/swap.zig` returns a list of edits, each one span of the head and the bytes that replace it.
What is sent is the head with those spans replaced. A fuzz target checks exactly that on every
head the strict reader accepts (6 million runs), and the end-to-end suite checks it on the wire.

| Place | What is swapped |
|---|---|
| a named header | the placeholder wherever it stands in that header's value |
| a scheme in `Authorization` | the whole credentials, when they are the placeholder |
| the password of Basic | decoded, the password replaced, encoded again |
| a query parameter | its value, percent-encoded |
| a cookie | its value |
| a path segment | the placeholder inside a segment, percent-encoded |

A head of 799 bytes and 21 headers is read strictly and swapped in 5.6 µs. A request's body is
searched for placeholders at 1.4 to 1.7 GB/s.

### What the strict reader refuses

26 of 26 held (`raw/e2e-openssl-3.6.txt`, group `refusals`). For each, the program got a 400 with
Silo's sentence, nothing reached the host, no swap happened, and the record names the cause: a
`Host` naming another host or port, two `Host` headers, none, a whole URL as the target, a length
and chunks at once, two lengths, a length that is not digits, a coding before `chunked`,
`Transfer_Encoding` with an underscore, a bare line feed, a folded line, a space before a colon,
a bare carriage return, a null byte, HTTP/1.0, a space in the target, a head past 64 KiB, 129
headers, a chunk extension, a chunk size that is not hex. A host's reply is read as strictly: one
with a length and chunks at once, two lengths, a bare line feed or HTTP/1.0 is not forwarded, and
the program gets Silo's 502.

### The removal

A reply's bytes are of two kinds: content, and the framing HTTP adds around it. The search runs
over the content alone, since framing can cut a value in two, and the replacement is written in
place, so the length and every chunk's size line stay as the host sent them. The boundary holds
back the last 12 content bytes, and everything before goes on at once.

Two ways to search are built, chosen in the configuration:

- `runs`, the decision as it stands: any 12 bytes in a row of a form of the value.
- `whole`: only a whole form of the value.

The forms are the value as it is, and the value inside base64 at each of the three alignments, in
both alphabets (`src/forms.zig`). What replaces a value is its placeholder when the two have one
length, so the program reads back what it holds; otherwise as many `*`. In base64, the character
before and the character after the value's own are rewritten too, so what decodes is exactly the
placeholder.

The two other ways were also run through the real boundary (`modes`, 5 of 5): with `whole`, the
whole value is replaced and 16 characters of it are left; with a public prefix of 5 named for the
secret, the prefix and 11 characters are left, and the prefix and 12 have the 12 replaced.

In-process, best of 9 rounds, bodies of 1 MB (100 KB and 10 MB are within 15%; all of it in
`raw/bench.txt`):

| What | MB/s | µs for 16 KiB |
|---|---|---|
| copy only | 83,000 | 0.2 |
| search only, 1 secret / 50 secrets | 1,298 / 1,125 | 12.6 / 14.6 |
| removal, JSON, 1 / 5 / 50 secrets, runs of 12 | 1,093 / 1,309 / 1,030 | 15.0 / 12.5 / 15.9 |
| removal, JSON, 1 / 50 secrets, whole values | 1,548 / 1,543 | 10.6 |
| removal, events, delivered in pieces of 200 bytes | 1,118 | 14.7 |
| gzip: decode / decode and search | 1,165 / 556 | 14.1 / 29.5 |
| zstd: decode / decode and search | 1,499 / 626 | 10.9 / 26.2 |
| brotli: decode / decode and search | 704 / 450 | 23.3 / 36.4 |
| gzip events, flushed after each piece: decode and search | 1,121 | 14.6 |
| Zig's own decoders, gzip / zstd, decode only | 298 / 49 | 55 / 332 |

The tables for 1 secret of 108 bytes take 43 KiB and 0.03 ms to build; for 50, 2.3 MiB and
0.9 ms; for 128, the engine's limit, 5.5 MiB and 6.2 ms. In `whole` they stay at 43 KiB.

Compressed replies:

- **A stream is cut.** The reply's bytes go on as they came, behind a decoded copy that is
  searched. A piece is held while what it decodes to ends with what could start a value. When
  the value is found, the reply ends before the bytes that hold it, without a TLS goodbye, and the
  record says `value-in-a-compressed-reply`. Held in all four codings.
- **A short reply with its length is held whole** (1 MiB by default). With no value in it, it
  goes on byte for byte. With one, the value is replaced in the decoded body, which is written
  again in the same coding without compressing (`src/stored.zig`), and `Content-Length` is
  changed. That is the one change to a reply's framing this boundary makes, and the record holds
  it as `reply-rewritten` with both lengths.
- **A reply that cannot be searched is cut**: a coding the boundary does not read, bytes that are
  not what the coding says, or more than 1 GiB decoded.

### Through the boundary

Through real TLS on the loopback, against the same stand-in reached directly. Median of 15
rounds (60 for a new connection, 900 for a small request), in ms; all of it, with the slowest of
each, in `raw/bench-e2e.txt`.

| | Directly | Through the boundary, read | Read, and searched for a value |
|---|---|---|---|
| A new connection, to the first byte of the reply | 2.39 | 4.13 | 4.06 |
| A small request on an open connection | 0.28 | 0.43 | 0.42 |
| A reply of 100 KB, JSON with its length | 0.51 | 0.65 | 0.96 |
| A reply of 100 KB, events in chunks of 2 KB | 0.83 | 0.86 | 1.34 |
| A reply of 100 KB, sent as gzip | 0.47 | 0.56 | 1.14 |
| A reply of 1 MB, JSON with its length | 2.50 | 2.82 | 4.33 |
| A reply of 1 MB, events in chunks of 2 KB | 10.54 | 13.50 | 11.88 |
| A reply of 1 MB, sent as gzip | 1.46 | 1.72 | 6.49 |
| A reply of 10 MB, sent as gzip (3.7 MB) | 24.6 | 25.8 | 38.2 |

- A new connection costs 1.7 ms more: the second handshake, and the certificate.
- A request on an open connection costs 0.15 ms more.
- The 10 MB rows for JSON and events are left out of this table. They time the Python client that
  reads the reply, not the boundary: directly took longer than through it (725 ms against 281 ms).
- The compressed stream that is searched is the slow row (6.5 ms for 1 MB). Its pieces end in the
  middle of words, so each is held until the next shows no value starts there, and is copied once
  more. In-process the same work takes 1.8 ms.

## The four format parsers, and the fuzzing

### What a parser gives

A parser turns bytes into facts and nothing else (`src/facts.zig`): the model asked for and the
one that answered, the effort, thinking and speed asked for, each token count with cache reads
and writes, the stop reason, the reply's id and the one before it, each tool call with its id,
its name and its input as it streams, each tool result with its size, and the size of hidden
reasoning, whose content is never passed on. The provider's limit headers are recorded as they
are, under their own names.

| Format | Read whole | As a stream | Extra |
|---|---|---|---|
| Anthropic Messages (`src/anthropic.zig`) | yes | events | `message_start` wraps the message; a tool's input comes in `partial_json` pieces |
| OpenAI Responses (`src/responses.zig`) | yes | events, or WebSocket messages | each item is taken from the event that closes it, once; `response.create` messages are read as requests |
| OpenAI Chat Completions (`src/chat.zig`) | yes | chunks | several tool calls arrive interleaved, tied by `index` |
| Google generateContent (`src/gemini.zig`) | yes | events, or one JSON array that grows | the model is in the path; the code-assist wrapping is read the same |

Under them: a JSON tokenizer that takes pieces of any size, allocates nothing, nests 128 deep
at most and resolves escapes, so the key `"model"` is the key `model` (`src/json.zig`,
1.85 GB/s against 0.8 GB/s for Zig's own scanner); a walker that tells each value's path
(`src/walk.zig`); an event reader (`src/sse.zig`); and a WebSocket frame reader (`src/ws.zig`). A
document that is not JSON is counted as not read, and the next one is read. A key that carries a
fact and comes twice in one object gives the fact `twice`, since two readers may take different
ones.

The format follows the path (`src/call.zig`). Through the real boundary, a call in each format,
plain and gzip-compressed, gave its facts and passed byte for byte both ways: 8 of 8.

### The fuzzing

13 targets (`src/fuzz_targets.zig`). Each takes any bytes without a crash, a hang or a broken
assertion, and checks its reading against something else:

| Target | Checked against |
|---|---|
| `json` | Zig's own scanner, and itself fed other pieces |
| `formats`, `events`, `frames` | themselves fed other pieces: the same facts, the same refusals |
| `request` | a second plain reading of the head; the swap's edits applied by hand |
| `reply` | its body framing fed other pieces |
| `removal` | a plain search written a second time: which bytes are replaced, by which mask |
| `guard` | where the first match lies in the coded reply: no byte of it forwarded |
| `decoders` | the limit: zlib, zstd and brotli on any bytes |
| `clienthello`, `quic`, `mint`, `config` | bounds; a certificate made is one the standard library verifies |

| Run | Runs | Result |
|---|---|---|
| The mutating driver, `fuzz-soak`, 10 targets, after the fixes below | 60,000,000 | no failure, no leak |
| The same, `removal`, `guard`, `mint` | 3,000,000 | no failure, no leak |
| The same 13 targets again, on the final code, another seed | 63,000,000 | no failure, no leak |
| Zig's own fuzzer, `zig build fuzz --fuzz=40K` | 525,183 | no failure; 3,635 inputs kept, 24% of the test's code reached; all of it on `json`, the first test |

What the runs found, each shown failing first and then fixed:

1. **A value that repeats itself was replaced by the wrong part of its mask.** The value
   `…R3alV4lueR3alV4lue…` holds the same 12 bytes at several places, and the mask was taken from
   the first. No byte of the value was left, but the program read back a garbled placeholder.
   Found by the first end-to-end run. `src/match.zig` now follows the place of the window before.
2. **What was told of a broken JSON document depended on how its bytes were cut.** A control
   character inside a string stopped the tokenizer before it told the bytes before it, so a
   stream delivered in small pieces told more than the same stream in one. Found by the driver,
   as a hidden-reasoning count of 195 against 198.
3. **The same for a tool call's input** taken as written, when the document broke inside it.
4. **The base64 character beside a match was rewritten even when another match had already
   replaced it**, which garbled one byte of a mask. No byte of a value was involved.
5. **`config.parse` leaked** when the roots' path was copied after the arena had been handed
   over. Found by the driver's count of allocations.

Three things about Zig 0.17.1's fuzzer on macOS, for `fuzz-untrusted-parsers`:

- A test module that holds C source does not link under `--fuzz`: Zig instruments the C it
  compiles and does not provide the hooks that instrumentation calls
  (`___sanitizer_cov_trace_cmp8`). The glue has to be a library of its own, built with
  `.fuzz = false`, as `build.zig` does here.
- It ran 270,000 runs a second on a small target and found a 2-byte planted fault in 5,750 runs.
  It did not find a 6-byte one in 2 million runs from a seed three bytes away. The driver of this
  folder is not guided by coverage at all, and finds faults by volume and by the words of each
  format.
- Given a limit (`--fuzz=40K`), it fuzzed the first test of the file and no other, for 525,183
  runs. The 12 other targets ran under it on their seeds only.

## For the plan

Nothing here was written in `plan/`. Each point names its entry and the case that shows it.

**`secret-values`**

- **Challenge: "a run of 12 or more of its characters".** Removing a part of a value makes the
  reply depend on whether those 12 characters are in the value. Take a host that sends back what
  it is sent, which many APIs do somewhere, and a key whose first 11 characters every key of its
  kind shares, such as `sk-ant-api03-`. A program in the computer can then send a guess and see
  from the reply whether it was replaced. The rule meant to keep the value out becomes a way to
  ask about it. In its place: remove whole values only, in their forms (`whole` here, measured at
  the same cost), or keep runs but count only characters outside the public prefix
  (`known_prefix` here). The first is the one a hostile test can state simply.
- **What the hostile test should check.** A placeholder shaped like the value can by chance
  complete a run beside a fragment too short to count: the 12th character is the mask's and
  happens to be the value's too. The driver found it. A test that searches the reply for runs
  fails on it now and then. The test should check which bytes were replaced.
- **Brotli has to be decoded.** The decision's notes found that `api.anthropic.com` answers
  brotli. Zig's standard library has no
  brotli decoder, and its zstd decoder runs at 49 MB/s against 1,499 MB/s for the C library. The
  boundary needs zlib, zstd and brotli in C, each a few hundred KiB.
- **Two forms the decision does not name.** A value holding `/`, `+` or `=` is often sent back
  JSON-escaped (`\/`) or percent-encoded. `runs` still takes most of such a value; `whole` takes
  none of it. If `whole` is chosen, these two forms should be added to it.
- **A minimum length.** The search refuses a value shorter than 8 bytes: it would be found by
  chance. The decision gives no minimum.
- **The reply rewritten.** "Each removal keeps the length" cannot hold for a compressed reply
  held whole: the body is written again and `Content-Length` changes. The record holds it.

**`secret-placeholder`**

- **The engine's placeholder is not the one the decision describes.** `api.placeholder` gives
  `silo-secret-<id>`: one per secret, not one per secret and per computer, and not shaped like
  the value. The swap works with it. The reply then shows `*` where the value was, not the
  placeholder, and two computers hold the same placeholder for one secret, which the decision
  says must not be.
- **A helper has to know the other computers' placeholders**, not their values, or "from another
  computer" cannot be noted. The configuration here lists them with an empty value.
- **Challenge: the user name of Basic.** `git clone https://<token>@github.com/…` sends the token
  as the user name with an empty password. The list has "a Basic authentication password" only,
  so that request leaves with the placeholder and fails.
- **"A path segment"**: this folder swaps a placeholder inside a segment, since Telegram's API
  writes `/bot<token>/sendMessage`. The decision's words read as a whole segment.
- **A value has to be sendable.** One with a line break would add a header. `swap.validate`
  refuses it when the secret is attached, and refuses two placeholders of which one holds the
  other.

**`secret-and-prompt-cache`**

- It holds as written on HTTP/1.1: the swap edits the head and the body leaves as it came. Over
  HTTP/2 the head is written again by the boundary's own encoder, so "byte for byte" would have
  to mean the same header names and values in the same order.

**`ending-the-encrypted-connection`**

- **Offer only HTTP/1.1 on the hosts Silo reads, for now.** Every client tried took it. It keeps
  "byte for byte" literal, and one strict reader instead of two. It costs gRPC clients, which
  cannot fall back, as the notes already say.
- **The boundary reaches the host before it answers the program.** It makes a failed host a clean
  TLS failure for the program, with the cause recorded, and it is how HTTP/2 could later be
  offered only where the host offers it.
- **"Its own trust store" is one file.** Which roots go in it on a Mac is still open: a list
  shipped with Silo, or the Mac's own, which holds a company's authority when there is one.

**`network-modes`**

- **Challenge: "refuses … encrypted server names (ECH)".** Chrome and Firefox send the extension
  with random content on every connection, and it cannot be told from a real one. Refusing by its
  presence refuses every connection of a browser to an allowed host that is not read. Here,
  OpenSSL 4.1's client with `-ech_grease` was refused that way, with no name hidden. In its
  place: Silo answers the computer's name lookups without the keys ECH needs, as the notes
  already propose, and refuses nothing by the extension alone.

**`adapters-follow-formats`, `model-calls-in-the-record`**

- A request's body is compressed by some programs (gzip, zstd), so reading a model call means
  decoding requests too, with a limit: 256 MiB here, past which the body is forwarded unread and
  the record says so.
- A WebSocket message compressed with `permessage-deflate` is counted as not read here. Codex
  asks for that extension, so the boundary will need to decode it.
- The path decides the format, exactly. `/v1//messages` is not routed here, as
  `2026-11-25-untrusted-parsers` found on the earlier prototype.

## What was not verified

- **BoringSSL, LibreSSL, wolfSSL, mbedTLS and rustls were not built.** Fetching and building them
  was refused by this session's permissions. The glue has branches written for BoringSSL and
  LibreSSL from their public interfaces, and they were never compiled. LibreSSL 3.3.6 (curl),
  BoringSSL (Bun), rustls (Deno) and Go's own TLS were on the other side of the boundary, as
  clients.
- **No real provider was reached, and no agent program ran.** The formats' samples are written
  from their public descriptions, not captured. Whether a provider compresses its event streams,
  and with what, was not seen.
- **Nothing ran with a real computer behind it.** Connections came from the Mac's loopback with
  the hand-off's header, not from gvproxy.
- **Chrome and Firefox were not run.** That they send the encrypted-name extension on every
  connection is from their documentation; the check used OpenSSL 4.1's client.
- **The QUIC reader met no real QUIC client.** Its packets were made by its own test, with
  RFC 9001's keys as the outside check.
- **A quiet Mac.** The load average was 84 to 149 throughout. The in-process numbers are the best
  of 9 rounds, the others medians. They are lower bounds on what this machine does.
- **Constant-time comparison of values.** The search reads values through tables and compares
  with `memcmp`. Whoever can time it holds the reply already; it was not measured.
- **No WebSocket ran through the boundary.** The frame reader and the Responses parser are tested
  alone, and the boundary's code that joins them after a `101` reply was never run. Its replies
  are not searched for values.
- **Zig's own fuzzer covered one target.** The 12 others ran under it on their seeds only, and
  by the million under this folder's driver, which follows no coverage.
- **HTTP/2, and the tables' memory for values of 4,096 bytes** (about 37,000 windows each) were
  not built or measured.

## The folders

| Path | Holds |
|---|---|
| `src/` | The boundary and its parts, each with its tests: `clienthello`, `mint`, `quic`, `http1`, `swap`, `forms`, `scan`, `match`, `redact`, `guard`, `decode`, `stored`, `json`, `walk`, `sse`, `ws`, `anthropic`, `responses`, `chat`, `gemini`, `call`, `facts`, `boundary`, `main`; `fuzz_targets`, `fuzz_test`, `fuzz_soak`; `bench` |
| `src/c/` | `tlsglue.c` (TLS), `codec.c` (zlib, zstd, brotli), `bench_codec.c` (compressors for the benchmark) |
| `scripts/` | `lab.py`, `standin.py`, `e2e.py` (the end-to-end and hostile suite), `clients.py` and `clients/get.go` (real programs), `bench_e2e.py`, `bench.sh` |
| `raw/` | What each run printed |

## Run it

On an Apple-silicon Mac with Zig 0.17.1, Homebrew's `openssl@3`, `zstd`, `brotli` and Python
3.14, from this folder. Build output goes outside the repository:

```
S=/tmp/silo-r2-boundary
zig build test --cache-dir $S/zc                                   # 144 tests, every fuzz target on its seeds
zig build --release=safe --cache-dir $S/zc --prefix $S/out        # the boundary, fuzz-soak, boundary-bench
python3.14 scripts/e2e.py                                          # 126 checks in 8 groups
python3.14 scripts/clients.py                                      # eight real TLS clients
$S/out/bin/fuzz-soak 6000000 20261201 json formats events frames request reply decoders clienthello quic config
$S/out/bin/fuzz-soak 1000000 20261201 removal guard mint
zig build fuzz --cache-dir $S/zc-fuzz --fuzz=2M                    # Zig's own fuzzer
scripts/bench.sh $S/out/bin/boundary-bench 9                       # in-process, under the shared lock
python3.14 scripts/bench_e2e.py 15                                 # through real TLS
zig build --release=safe -Dtls=/opt/homebrew/opt/openssl@4 --cache-dir $S/zc --prefix $S/out-ossl4
SILO_BOUNDARY=$S/out-ossl4/bin/silo-boundary-proto python3.14 scripts/e2e.py
```

`fuzz-soak replay <target> <file>` runs one kept input again.
