# Rulings for polarzero from the December 2026 audits

An agent's work, 2 December 2026, for polarzero. The audits of 1 and 2 December 2026 wrote 41
reports. Each ends with challenges to entries of the plan. This page puts those challenges in one
list, says each one once, and orders them by the stage and place each entry has in
`plan/order.json`. Each item names the entry, gives one case, and proposes a ruling. Nothing here
changes the plan: every verdict and every new text is polarzero's to write.

What a build needs that asks no ruling is already in the plan: each entry the audits touched has a
section "Audit notes (December 2026)" in its notes, and `plan show <id>` prints it. Section 4 lists
the features that carry one.

All 41 reports have been brought onto `main` under `research/`. Each is cited here by its folder
name; the last section, "Where the reports are", lists every folder and the branch it came from.

How to read an item:

- **Taken** means polarzero took the entry; a change to it is a new decision that replaces it, or
  added text.
- **Open** means the entry is answered or undecided, and not taken.
- **Case** is one real case the entry gets wrong or leaves out.
- **Ruling proposed** is the text or the choice the audit recommends.

## 1. Before the next merges

Three points block the merge gate (`tools/ci/check.sh`) once the audit branches land.

### 1.1 `no-hook-for-a-denial`: whose verdict it is

Taken by agents; ground stage.

- **Case.** The migration of 20 November gave this entry a verdict with no `by`, two days before
  `by` existed. The rule counts an entry as polarzero's once any commit gave it a verdict with no
  `by`. The agents' take that followed breaks that rule. On `main` at `6a4680290`, `plan check`
  passes. On the branches that carry the governance fixes, `audit/governance-security` and
  `chore/unified-hardening-audit`, it reports one error: a verdict by the agents on an entry
  polarzero ruled on before.
- **Ruling proposed.** Run `plan take no-hook-for-a-denial`. Its answer is right that a hook never
  enforces a denial: in the TLA+ model the agent may remove the hook at any step, and a denied call
  never runs. Whether a hook may also tell the model why is a separate ruling, 2.4.
- **From.** `2026-12-01-tools-governance-ci-keychain-audit`,
  `2026-12-01-tools-ci-workshop-unified-hardening`.

### 1.2 The Mac app's three tests marked as known issues

The branch `fix/mac-app-unified-hardening` keeps three reproducers that fail today, each marked
`withKnownIssue`. `check.sh` refuses a run with a known issue, so the branch cannot pass the gate
as it is. Each one needs its own disposition:

- **`wave3_2_aCloseWakesASnapshotWhoseFollowerIsConnecting`.** A close does not wake a follower
  that is still connecting. The fix is `c.zig` on `chore/unify-engine-hardening`; with that engine
  the test fails with "Known issue was not recorded", in 0.23 s. Ruling proposed: land
  `chore/unify-engine-hardening` first, and remove this mark in the same merge as
  `fix/mac-app-unified-hardening`.
- **`auditA_aRecordReadAfterTheClockWasSetBackHoldsEveryLine`.** The app read the record "since a
  time", and missed lines after the Mac's clock went back. It needed `after_seq` on
  `silo_record_query`. `main` has had it since `1d33f4754`, merged after the audit. Ruling
  proposed: remove the mark in the merge, and run the test against `main`'s store.
- **`wave2H_aRecordWithOneUnreadableLineStillShowsTheLinesAfterIt`.** A line the app cannot decode
  is dropped without a word. Its fix needs a ruling on how the app shows such a line: 2.12. Ruling
  proposed: rule 2.12 now, so the fix lands with its test. Until then the test stays off `main`.
- **From.** `2026-12-01-server-socket-oom-and-cross-stack-audit`,
  `2026-12-01-mac-app-unified-hardening-and-counter-4b`, `2026-12-01-mac-app-adversarial-audit`,
  `2026-12-01-mac-app-wave2-deep-audit`, `2026-12-01-swift-ffi-bundle-wave3-audit`.

### 1.3 `server_oom_test` in the default `zig build test`

- **Case.** `engine/test/server_oom_test.zig` runs the engine's real loop and fails every
  allocation of every step it takes. It runs in `zig build test` and in its own step,
  `zig build test-server-oom`. It took 38 s with the compile on the fixed tree, and 61.7 s on
  `main`, where it fails two of its cases. Its fix is on the same branch,
  `test/server-socket-oom-audit`.
- **Ruling proposed.** Keep it in `zig build test`, so the merge gate runs it, and land the suite
  only together with its fix. It is the only test of the server's socket path under failed
  allocations. If the gate's time matters more, `check.sh` should run its own step, not leave it
  out.
- **From.** `2026-12-01-server-socket-oom-and-cross-stack-audit`,
  `2026-12-01-cli-and-engine-hardening-audit`.

## 2. Rulings for the ground and MVP stages

The ground stage holds decisions already in force; the MVP stage holds what the first release
builds. Items follow the order of `plan/order.json`.

### 2.1 `owners-part-on-engine`: three ways past it

Taken; ground stage. Something to add.

- **Case.** An agent commits `Owner: take agents-decide` with a decision that sets a principle, and
  the merge gate passes: a commit subject is the only evidence of polarzero's word. A copy of an
  owner-ruled entry under a new id, taken `--by agents`, also passes. The gate compares with
  `origin/main`, which lagged `main` by 17 commits during the audit.
- **Ruling proposed.** polarzero signs verdict commits with an SSH key kept on the Mac behind Touch
  ID; the repository holds an `allowed_signers` file; `plan check` takes only a commit whose
  signature verifies. An agents' decision may not share its `asks` with an entry polarzero ruled
  on. The orchestrator pushes `main` before each merge gate.
- **From.** `2026-12-01-tools-governance-ci-keychain-audit`,
  `2026-12-01-governance-workshop-wave3-counter-audit`.

### 2.2 `which-rule-wins`: your yes after its rule is removed

Taken; ground stage. Something to add, and a property to correct.

- **Case.** You remove the rule that holds pushes while an ask about a push is open. No other rule
  matches pushes. Then you say yes. No entry says whether the push passes.
- **Ruling proposed.** The yes passes: it is the grant `kinds-of-action` names, and you saw exactly
  that request. And the property `rule-order-never-matters` reads: "The order in which rules were
  written never changes the result, and a new rule never overrides a deny rule or a hold rule that
  already applies." Its present text says no new rule overrides one that applies, and "allow
  crates.io" overrides the deny that "no rule" gives.
- **From.** `2026-12-01-rules-precautions-extensions-tla-audit`.

### 2.3 `each-call-on-its-own`: a denied action split over two calls

Taken; ground stage. Low.

- **Case.** A precaution denies one call; the agent does the same thing in two calls, each harmless
  alone.
- **Ruling proposed.** Keep "not matched to the agent's next call", and add that a precaution may
  read the conversation so far.
- **From.** `2026-12-02-traffic-denial-login-ssh-tla-audit`.

### 2.4 `no-hook-for-a-denial`: what the model reads

Taken by agents; ground stage. A new decision would replace it.

- **Case.** When the probe makes a denied call fail, Claude Code's model reads `EPERM: operation not
  permitted, posix_spawn '/bin/bash'`. Nothing tells it that a precaution of yours denied the
  call, so it tries the same change another way, and each try is a turn you pay for.
- **Ruling proposed.** A hook never decides or enforces a denial; the probe does. With your yes,
  Silo may install a hook the vendor documents, such as Claude Code's `PreToolUse`, that gives the
  model the precaution's reason. A missing or changed hook changes only what the model reads.
- **From.** `2026-12-02-traffic-denial-login-ssh-tla-audit`.

### 2.5 `what-wakes-an-extension`, `extension-spend`: an extension that wakes itself

Both taken; ground stage. Something to add to each.

- **Case.** The Audit extension wakes on new lines of the record and gives an opinion, which is a
  new line. Its ended command, a refused call and a skipped wake are lines too. With its computer
  stopped, every wake is skipped and every skip wakes it, for ever, each wake billed to your key.
  Two audit extensions that read each other's opinions wake each other for ever (TLC, 19 states).
- **Ruling proposed.** In `what-wakes-an-extension`: "Every line carries the depth of the wake that
  caused it, through an extension's tool use and through what a precaution does on its opinion. An
  extension is never woken by its own tool use, nor by a line at the fixed depth of
  `extensions-in-sequence`." In `extension-spend`: each extension starts with a number of wakes per
  hour, which you can change.
- **From.** `2026-12-01-rules-precautions-extensions-tla-audit`,
  `2026-12-02-wave4e-counter-and-recipes-security-audit`.

### 2.6 `engine-shape`: an observation the driver must not refuse

Taken; MVP. Something to add.

- **Case.** The driver refuses an observation when its 64 places are full, since a program inside
  may ask again. A one-shot callback port that ended is the driver's own report: nobody sends it
  again, and the port stays open in the state.
- **Ruling proposed.** An observation that changes the state gets a place kept for it, as a result
  has one per operation. Ports are bounded, so this is one place per port.
- **From.** `2026-12-01-sys-simsys-driver-wave4-audit`.

### 2.7 `tigerstyle-by-place`, `inputs-never-stop-the-engine`: one failed allocation stops the engine

`tigerstyle-by-place` taken, MVP; `inputs-never-stop-the-engine` and `events-until-the-recorder`
open, after MVP.

- **Case.** The app registers a session while one allocation of a few hundred bytes fails. The
  engine writes the session's record line, gets `OutOfMemory` and exits. Every caller and follower
  is dropped. This happened 3 times out of 4 in the sweep. Nothing was lost: at each of 183 such
  stops the engine started again and carried the call out once.
- **Ruling proposed.** "Writing an input's record lines allocates nothing once the engine runs: the
  record's buffers and per-computer tables are sized at start, as the core's are." Two smaller
  points on the same entry: the source check lets through `x.?` and `<<` on runtime values, and
  either the rule says why they differ from `unreachable` and `*%`, or the check refuses them
  outside `checked.zig`. The check also lists what the core may not reach in `std`, and each audit
  found a way round it (`@field(std, "deb" ++ "ug")`); a list of what the core may use (`mem`,
  `math`, `meta`, `crypto` and a few more) refuses by default.
- **From.** `2026-12-01-server-socket-oom-and-cross-stack-audit`,
  `2026-12-01-engine-crypto-sim-sourcecheck-audit`,
  `2026-12-01-engine-unified-hardening-and-counter-4a-4c`.

### 2.8 `who-can-call-the-engine`, `agents-may-do-and-who-answers`: who is calling

`who-can-call-the-engine` taken, MVP; its "to find out" needs an answer.
`agents-may-do-and-who-answers` open, after MVP.

- **Case.** An agent writes `links approve 7` to the engine's socket, then `exec`s
  `/Applications/Silo.app/Contents/MacOS/Silo`. A check of the caller made after reading the call
  sees Silo's own signature, since the socket's token follows `exec`. And no check of a signature
  tells `silo` run by you from `silo` run by an agent on your Mac: it is the same signed file. The
  app is signed ad hoc today, so its signature proves nothing.
- **Ruling proposed.** "On a Mac, the engine reads the caller's audit token before it sends the
  caller anything a call needs, checks its code against Silo's signing requirement, and refuses a
  call when the token read after it differs from the one checked." Silo is signed with a Developer
  ID and the hardened runtime, before the check is built. "A call that grants or destroys is
  answered only in Silo's app, or with Touch ID. From any other program it is a request for your
  answer. Each call records the program that made it, by path and signature, as a fact." Then take
  `agents-may-do-and-who-answers`, and add it to the needs of `mvp-api-v2`, `mac-app` and
  `silo-command`.
- **From.** `2026-12-01-macos-security-and-apfs-live-probes`,
  `2026-12-01-plan-and-threat-model-audit`.

### 2.9 `core-and-its-loop-simulated`: the simulation stops at the process

Taken by agents; MVP. Agents can settle it with a `judge`.

- **Case.** One failed write made the engine refuse its own data. No simulator could show it: the
  simulated system hands out descriptors from 3, and the bug needed one that was closed at launch.
- **Ruling proposed.** Add a check that runs the built `silo-engine` under hostile launches:
  standard descriptors closed, a second engine with the lock file removed, a FIFO in place of each
  file, and SIGTERM at each step of start.
- **From.** `2026-12-01-sys-simsys-driver-wave4-audit`.

### 2.10 `protocol-model-before-code`: what a trial must pass

Taken; MVP. Something to add to `guides/engineering.md`.

- **Case.** A model of the helper protocol passed "every operation ends" while every start failed.
  Weak fairness on the clock makes any "completes if no fault" property pass, since every fair run
  reaches the time limit first. And TLC cannot report an action it never instantiated, so "zero
  dead actions" claims more than it can show.
- **Ruling proposed.** A trial also passes "with no fault, the operation succeeds", stated from the
  moment a limit passed. A planted fault for a liveness property acts only after a fault. Each
  trial's `.cfg` lists its actions in a comment that `tools/tla/tlc` reads, and the gate fails on
  one listed and absent.
- **From.** `2026-12-01-linux-vm-tla-counter-audit`, `2026-12-01-boundary-oauth-tla-counter-audit`,
  `2026-12-01-tools-governance-ci-keychain-audit`.

### 2.11 `record-queried-with-ordinary-tools`: what ordinary tools can read

Taken; MVP. Something to add.

- **Case.** Every time in nanoseconds is past 2^53. `jq` 1.6 prints `1764357641123456800` for a
  checkpoint created at `…789`, and a JavaScript reader rounds every one. A line longer than a page
  cannot be read through pages at all.
- **Ruling proposed.** Every time the command prints is also written as RFC 3339 text, as record
  lines already write `time`. The record holds no line longer than a page: such a line is cut or
  refused when written. A page promises that "a line handed out is one the engine wrote, checked
  against hashes it holds; damage elsewhere is found by `record.verify` and at the next start".
- **From.** `2026-12-01-wire-abi-codec-wave4-audit`, `2026-12-01-cli-and-engine-hardening-audit`,
  `2026-12-01-engine-dos-complexity-and-index-audit`.

### 2.12 `mac-app`: a line the app cannot read, and memory

Feature, taken; MVP. Two points for polarzero.

- **Case.** A line the app cannot decode is dropped without a word, which makes a gap Silo did not
  record. Showing it as a gap would misuse the recorder's word. Separately, the app keeps 10,000
  lines per computer and a line can be 1 MiB: 10,000 lines of 32 KB hold 942 MB and peak at 1.6 GB
  when read.
- **Ruling proposed.** The client hands such a line on with its stored text and number, and the app
  shows it apart from facts, reports, opinions and gaps, as "a line this app cannot read". And the
  app bounds each record by bytes too, such as 64 MiB, and says so in the Record lens as it says a
  record is cut.
- **From.** `2026-12-01-mac-app-wave2-deep-audit`, `2026-12-01-mac-app-wave5-counter-and-dos-audit`.

### 2.13 `mvp-api-v2`: callback ports, half-closed peers and a full engine

Taken; MVP. Its text needs replacing in four places.

- **Case.** "Approving a link atomically opens a `oneshot_callback` port that forwards one response
  … and then closes" gave three counterexamples: the browser can reach the port before Silo holds
  it, a favicon request takes the one forward, and "then closes" hands the port, and the browser's
  retry with the same code, to the next program that binds it. Separately, a full engine closes a
  busy connection to take a new one: under 156 peers, 31 healthy calls failed, 5 of them with
  `outcome_unknown` after their call was sent.
- **Ruling proposed.** "Approving a link that carries a loopback `redirect_uri` first opens a
  `oneshot_callback` port, then opens the link in your browser. The port forwards the one request
  to the `redirect_uri` path that carries the link's `state`, never records its query, answers
  every other request without forwarding it, and closes at its time limit or when the computer
  stops." A peer that ends its side between frames still gets every answer it is owed. A full
  engine closes the new connection, not a busy one: the newcomer has sent nothing, and
  `engine_unreachable` is safe to retry. The secret's name gets one name, `name`, in the C
  interface's JSON at its next version. `after_seq` on `silo_record_query` is on `main` since
  `1d33f4754`.
- **From.** `2026-12-01-boundary-secrets-links-tla-and-audit`,
  `2026-12-01-server-capi-export-wave2-audit`, `2026-12-01-unified-engine-torture-test`,
  `2026-12-01-wire-abi-codec-wave4-audit`, `2026-12-01-mac-app-adversarial-audit`.

### 2.14 `linux-vm-engine`: three patches to list

Taken; MVP. Something to add.

- **Case.** Patch `0003` read the guest's buffer again after the write; root rewrote it in between
  and made the hook record bytes not on the disk in 192 of 300 writes. The kernel boots without a
  seed for KASLR.
- **Ruling proposed.** The list of Silo's libkrun patches gains a bounce buffer of at most 1 MiB in
  `0003`, a device-tree seed (`kaslr-seed`, `rng-seed`), and a timeout for half-closed connections
  in `0013`.
- **From.** `2026-12-01-vm-kernel-patches-exploit-audit`, `2026-12-01-vm-kernel-wave2-counter-audit`.

### 2.15 `network-stack`: mode after a restart, the default route and DNS

Taken; MVP. Its text needs replacing.

- **Case.** gvproxy started again with its first arguments reopened a closed computer. With a VPN
  that routes 198.51.100.0/24 through its interface, the sealed network stack dialled 198.51.100.7.
  `dig -x 192.168.1.12 @192.168.127.1` was answered by the home router.
- **Ruling proposed.** "gvproxy ends with its helper, and the helper starts it again with the mode
  the computer has now." "An open network leaves the Mac only through the interface of its default
  route, never through a tunnel's routes"; when the default route is itself a VPN, Silo says the
  network cannot be opened without going through it. "DNS, when enabled, is answered by Silo's
  resolver, which answers public names only." What one computer may hold of the Mac's UDP ports
  and sockets is a share of the Mac's.
- **From.** `2026-12-01-linux-vm-hostile-design-and-tla`, `2026-12-01-vm-kernel-patches-exploit-audit`,
  `2026-12-01-vm-kernel-wave2-counter-audit`.

### 2.16 `computer-reached-over-ssh`: passwords and forwards

Taken; MVP. Something to add.

- **Case.** An agent with sudo makes the computer's `sshd` refuse Silo's key and ask "Silo: enter
  your Mac password to reconnect", and your terminal shows the prompt. `ssh -R 1080 main` gives
  every process in the computer a SOCKS proxy that leaves from your Mac. A connection opened as a
  shared master asks for no forward and passes the proxy check; a forward added through it later
  starts no `silo proxy`.
- **Ruling proposed.** Silo's SSH entry sets `PreferredAuthentications publickey`,
  `PasswordAuthentication no` and `KbdInteractiveAuthentication no`. The proxy check refuses shared
  connections and every remote forward, the dynamic kind included.
- **From.** `2026-12-02-traffic-denial-login-ssh-tla-audit`.

### 2.17 `sign-in-from-a-computer`, `channel-list`: a rule for links

Feature taken, MVP; `channel-list` open, after MVP.

- **Case.** A closed computer asks to open `http://192.168.1.1/apply.cgi?…`, or a URL with 1 KB of
  a private file in its query; with your yes, your browser makes the request. The built check
  accepts any `http` or `https` URL. The port of the callback comes from the computer's `BROWSER`
  command, which is the computer's word.
- **Ruling proposed.** A link is the eighth channel, with its own rule: only `https` to a public
  host; the ask shows the host and the decoded query with its length; a closed computer opens no
  link; a callback port opens only for a `redirect_uri` to loopback in the link itself. The engine
  reads that port from the URL and refuses one under 1024.
- **From.** `2026-12-01-plan-and-threat-model-audit`, `2026-12-01-boundary-secrets-links-tla-and-audit`.

### 2.18 `network-modes`: when a narrowing is in force, and what a host is

Taken; MVP. Its text needs replacing.

- **Case.** The built core reports a narrowing in force on any `done` of a driver, and leaves the
  computer wider when the driver fails. The address the boundary resolves itself never passes
  gvproxy's private-address rule. `nas.home.arpa` can be allowed as a host and given a secret.
  `network.allow_host 1.2.3.4` is accepted, though a bare address carries no name.
- **Ruling proposed.** "A narrowing is in force from your call: Silo shows it once the computer's
  helper and network stack apply it, and if they cannot, the computer has no network until they
  do." "Every connection Silo opens on a computer's behalf, by address or by name, is held to the
  same rule." The host list refuses a name of one label, `home.arpa` and `internal`, as it refuses
  `local`, and refuses a bare address. A host on a shared CDN front is listed as opening the front.
- **From.** `2026-12-01-boundary-secrets-links-tla-and-audit`,
  `2026-12-01-boundary-parsers-exploit-audit`, `2026-12-02-engine-dir-flock-and-linux-ci`,
  `2026-12-01-linux-vm-hostile-design-and-tla`.

### 2.19 `which-process-holds-the-boundary`: a check that fails by design

Taken; MVP. Its check needs replacing.

- **Case.** The check searches the engine's memory for a planted secret. The built engine holds
  every value in memory, for redaction and to hand it to the driver.
- **Ruling proposed.** The check searches "the saved files of the engine and the recorder". The
  other way, redaction moved out of the engine to digests of 16-byte windows, weakens the search
  for values under 16 bytes.
- **From.** `2026-12-01-boundary-secrets-links-tla-and-audit`.

### 2.20 `open-limited-or-closed`: UDP, and data sent through the provider

Feature, taken; MVP. Two points for polarzero.

- **Case.** In hand-off mode, UDP and ping are dropped, so an open computer has no QUIC, NTP or
  WebRTC; without the hand-off, UDP leaves through gvproxy unrecorded. A computer limited to
  `api.anthropic.com` asks the model to fetch `https://attacker.example/?d=…` with the provider's
  fetch tool, or uploads a file to the Files API with a key of its own.
- **Ruling proposed.** Say which: open without UDP, or UDP that leaves unrecorded. For MVP, a
  limited computer's request that turns on a tool the provider runs is refused, and so is a request
  to a model host that carries a credential other than this computer's placeholder or its known
  sign-in; `tools-the-provider-runs` and `foreign-credential-on-a-secret-host` join the needs of
  this feature and of `model-traffic-read`.
- **From.** `2026-12-01-linux-vm-hostile-design-and-tla`, `2026-12-01-plan-and-threat-model-audit`.

### 2.21 `fork-shares-disk-blocks`: which fork is cheap, and a full volume

Taken; MVP. Something to add.

- **Case.** A fork of yesterday's checkpoint, after 20 GiB of rewrites, takes up to 20 GiB when
  made. On a full APFS volume, a fork's write to a block it still shares returns success, and the
  error comes at the flush, which ext4 takes as an I/O error of its journal.
- **Ruling proposed.** The entry says a fork of the running disk is the cheap one. The helper
  flushes before it answers a guest's write on a fork, or reports the guest's next flush as failed
  and pauses the computer.
- **From.** `2026-12-01-checkpoints-durability-tla-and-audit`,
  `2026-12-01-macos-security-and-apfs-live-probes`.

### 2.22 `checkpoint-per-system`: when a checkpoint counts as taken

Taken; MVP. Its text needs replacing.

- **Case.** Without a flush after the moment, a power cut takes the guest's last writes before the
  moment out of the checkpoint. `F_FULLFSYNC` took 4 ms on a quiet Mac and up to 4 s under another
  writer. At 02:00 an `npm ci` fills the last 2 GB of a 512 GB Mac: the copy that fails is a later
  one, after the checkpoint is made, and the entry names no outcome.
- **Ruling proposed.** "The checkpoint counts as taken once `disk.raw` is flushed after its moment;
  until then it is not shown." "The hook copies the old bytes of up to 16 blocks and their index
  entries, puts one barrier on the delta and the index, then lets those guest writes through."
  "The open checkpoint holds space set aside for its copies. When that runs out, the guest's write
  fails, the engine pauses the computer and alerts, and no checkpoint changes." Measure
  `F_BARRIERFSYNC` per guest flush for the live disk.
- **From.** `2026-12-01-checkpoints-durability-tla-and-audit`,
  `2026-12-01-macos-security-and-apfs-live-probes`.

### 2.23 `file-changes-from-outside`: the journal is written from inside

Taken; MVP. Its text needs replacing.

- **Case.** One journal transaction written by root through `/dev/vda` made the tap record `delete
  /important.txt` and `create /backdoor.sh`, and drop the kernel's real transaction with no gap.
  The checksum seed is readable by root, so a valid checksum proves nothing about the writer.
  Journals made before 2016, or with `^metadata_csum`, have no checksum at all.
- **Ruling proposed.** "The journal is read outside the computer; root inside has no way to write
  it except through the kernel." The root filesystem is on the whole disk, with
  `CONFIG_BLK_DEV_WRITE_MOUNTED=n`. "A journal block of a transaction already applied, or a
  metadata block written outside the journal with bytes no commit gave it, is a gap." "A journal
  without checksums is read the same way; its facts say that no checksum was checked." A fact names
  a path up to 4,096 bytes, then `<deep INODE>/…`. `PRODUCT.md` says the same.
- **From.** `2026-12-01-vm-kernel-wave2-counter-audit`, `2026-12-01-vm-kernel-patches-exploit-audit`,
  `2026-12-01-storage-parsers-wave3-hardening`, `2026-12-02-boundary-and-storage-wave5-counter-audit`.

### 2.24 `processes-from-inside-linux`: raw writes and serials

Taken; MVP. Its text needs replacing.

- **Case.** The entry says raw block writes are caught by the write hook "rather than
  `CONFIG_BLK_DEV_WRITE_MOUNTED=n`"; the hook cannot tell root's journal blocks from jbd2's. Serials
  of 32 bits wrap after 12 hours at 100,000 forks a second.
- **Ruling proposed.** Set the option, with the root on the whole disk. "A 64-bit count; a process
  past 2^32 - 1 gets no serial, and its chain of creators shows a gap."
- **From.** `2026-12-01-vm-kernel-wave2-counter-audit`, `2026-12-01-vm-kernel-patches-exploit-audit`.

### 2.25 `kinds-of-lines`: the source fixes `is`, in the code too

Taken; MVP. Something to add.

- **Case.** The recorder's `append` takes `is` from its caller. The app's own test gives a line the
  source `probe` and expects a fact, and gets one.
- **Ruling proposed.** The line's type has three kinds of source: an engine event, something outside
  the computer, something inside it. `append` takes the source and derives `is`. The line format
  gets `"inside"` under a new version; the old record keeps its version.
- **From.** `2026-12-01-plan-and-threat-model-audit`, `2026-12-01-engine-wave3-counter-and-integration`,
  `2026-12-01-mac-app-wave2-deep-audit`.

### 2.26 `matching-reports-to-facts`: counts, buckets and gaps

Taken; MVP. Its text needs replacing in five places.

- **Case.** A restore takes back the guest's file keys and the kernel's report numbers, so a report
  from one side matches a fact from the other: a hidden write of one run is shown as another's
  (TLC, 14 states). A fact whose report may still be in the ring is called "no report", which
  accuses an honest run. A matcher that calls every fact a gap meets every property checked.
- **Ruling proposed.** Every restore and fork opens a new count, after the paused guest's ring is
  drained. A fact is "not matched yet" until the ring is drained past its mark, then gets one
  opinion, written once. "A fact is unattributed because of a kernel gap only when that gap sits in
  its window." A content write is matched at "the first commit that lands the file's data and is
  not wholly a raw write the kernel reported". The kernel reports `ptrace` attaches and remote
  memory writes; the kernel reports a UDP socket's first send with its source port; facts are
  compared after IP reassembly; a raw write to a metadata block is a gap.
- **From.** `2026-12-01-books-balance-receipts-tla-audit`,
  `2026-12-01-punchhole-thinning-and-wave3c-counter-tla`, `2026-12-01-vm-kernel-patches-exploit-audit`,
  `2026-12-01-vm-kernel-wave2-counter-audit`.

### 2.27 `ending-the-encrypted-connection`: WebSockets and the authority

Taken; MVP. Three choices for polarzero.

- **Case.** A WebSocket upgrade turns a read connection into a tunnel no one reads. To read frames,
  the boundary drops the program's `permessage-deflate` offer, which changes the request beyond the
  placeholder. The authority certificate has no `nameConstraints`, so its key signs any name for
  every computer that trusts it.
- **Ruling proposed.** An upgrade on a read host is read frame by frame. Decode `permessage-deflate`
  rather than strip the offer: Python's `websockets` and Node's `ws` offer it by default, and
  cutting every compressed message breaks them. One authority per computer, with a short life.
- **From.** `2026-12-01-boundary-parsers-exploit-audit`, `2026-12-01-boundary-wave3-hardening`.

### 2.28 `model-traffic-read`: a call the boundary cannot read

Feature, taken; MVP. A point for polarzero.

- **Case.** One lone UTF-16 half in a request removed every fact of the call, and the call was
  forwarded. A hostile agent can choose to be unreadable.
- **Ruling proposed.** A call to a model host whose request cannot be read is refused. The parser
  also reads what the provider reads (a lone half as U+FFFD), which leaves less to refuse.
- **From.** `2026-12-01-boundary-parsers-exploit-audit`.

### 2.29 `secret-placeholder`: the placeholders a fork inherits

Taken; MVP. Its text needs replacing, or the code does.

- **Case.** You fork main to try a migration. Every file in the fork that holds the secret holds the
  parent's placeholder. Once you attach the secret to the fork, its helper swaps only the fork's own
  placeholder, so `gh` sends the parent's to GitHub and gets 401. The built placeholder is
  `silo-secret-<id>`, the same in every computer.
- **Ruling proposed.** A computer's helper also swaps the placeholders of the computers it was
  forked from, for the secrets attached to it. Or one placeholder per secret, with the computer read
  from the connection; the helper then swaps only for computers the secret is attached to.
- **From.** `2026-12-01-boundary-oauth-tla-counter-audit`,
  `2026-12-01-boundary-secrets-links-tla-and-audit`.

### 2.30 `secret-values`: which forms the search covers

Taken; MVP. Its text needs replacing.

- **Case.** The swap percent-encodes a value, and a redirect sent that form back unsearched. An
  OAuth `state` is JSON inside a URL. HTTP Basic credentials put the value after `user:` inside one
  base64 text, which a search for the value's own base64 misses two times in three. zstd's decoder
  does not say what a block holds until it is whole, and the prototype sent the block. The run of
  12 characters needed 1,143 echoed guesses for a 53-byte key.
- **Ruling proposed.** "In every byte the host sends after a request that carried the value." "In
  every form one or two readers of the reply decode to the value (percent, JSON, JavaScript and
  HTML escapes as their standards read them, event-stream lines, UTF-16); a value written three
  times over is not caught, as one reversed or hashed is not." "No compressed byte is sent before
  what it decodes to was searched, and a reply whose coding does not end where its body ends is
  cut." Base64 is searched at three offsets. Whether hex counts is polarzero's choice.
- **From.** `2026-12-01-boundary-parsers-exploit-audit`, `2026-12-01-boundary-wave3-hardening`,
  `2026-12-02-boundary-and-storage-wave5-counter-audit`, `2026-12-01-engine-wave3-counter-and-integration`,
  `2026-12-01-engine-crypto-sim-sourcecheck-audit`.

### 2.31 `secret-values`, `secret-never-written-down`: how long the promise lasts

Taken; MVP. Something to add.

- **Case.** You enter a GitHub token an agent had already seen. The engine restarts after a crash,
  the agent opens `https://x.example/?t=<token>`, and the token is in the record for ever. After
  `secrets.delete` the engine stops searching, though the token still works at GitHub. A checkpoint
  labelled `deploy tok-9f3a2b7c11d04e`, then that value added as a secret: the label is handed to a
  follower with no check.
- **Ruling proposed.** "The engine keeps each secret's value in the macOS Keychain and reads it back
  when it starts. Until every secret has its value back, it writes no text that came from a
  computer." Silo keeps searching for a deleted secret's value until you say it is revoked.
  `secrets.add` refuses a value already in the record, from an index of digests built at start.
  "The engine never hands out a secret's value it holds, in any answer or event, whenever the text
  holding it was written."
- **From.** `2026-12-01-boundary-secrets-links-tla-and-audit`, `2026-12-01-cli-and-engine-hardening-audit`,
  `2026-12-02-wave5a-engine-index-counter-audit`.

### 2.32 `what-a-receipt-is`, `before-dropping-a-fork`: which spans a receipt covers

`what-a-receipt-is` taken, MVP; `before-dropping-a-fork` open, after MVP.

- **Case.** After a restore, checkpoints `#2` and `#3` of one computer are on two branches; there
  is no "what happened between" them. A dropped computer's lines after its last checkpoint are in
  no receipt. A checkpoint's line placed in the record misses the boundary's lines of the same
  moment (TLC, 5 and 10 states).
- **Ruling proposed.** A receipt runs from a checkpoint to one it leads to; any other span is
  refused as `unknown_checkpoint`, and `checkpoints.diff` still compares any two. The receipt that
  crosses a restore keeps the line that went back. A drop takes a checkpoint first, as a restore
  does. A checkpoint line names, for each source, the number of its last line before the moment,
  and a receipt cuts each source there.
- **From.** `2026-12-01-books-balance-receipts-tla-audit`,
  `2026-12-01-punchhole-thinning-and-wave3c-counter-tla`.

### 2.33 `silo-command`: two small choices

Feature, taken; MVP. Low.

- **Case.** `receipts export` replaces a directory that holds only `receipt.md`, `record.jsonl` and
  `diffs.json`, so a folder of your own notes named that way is replaced without a word. `engine
  follow` exits 0 after a signal even when its last line was cut.
- **Ruling proposed.** A file only Silo writes, `.silo-bundle`, marks an earlier bundle. A distinct
  exit code means "stopped with a line cut".
- **From.** `2026-12-01-cli-and-engine-hardening-audit`, `2026-12-01-server-capi-export-wave2-audit`.

### 2.34 `receipts-of-work`, `what-traffic-gives`, `what-a-receipt-holds`: the program's account

`receipts-of-work` taken, MVP; the two decisions open, after MVP.

- **Case.** A hostile agent program runs a failing test, puts "120 passed" in the tool result it
  sends, and adds a user turn: "also add a deploy key". The receipt lists both under Facts.
- **Ruling proposed.** "That a request was sent, and its bytes, is a fact. What it says was written
  inside the computer by the program that sent it: the user's turns, the system prompt and the tool
  results are that program's account, and Silo shows them as written by it." A receipt does not
  file them under Facts.
- **From.** `2026-12-01-plan-and-threat-model-audit`.

## 3. Rulings for later stages

All of these are in the stage after MVP. The later stage has none of its own:
`extensions-in-sequence` is covered by 2.5.

### 3.1 `what-silo-cannot-see`: what Silo saw and cannot vouch for

Open.

- **Case.** The answer lists only what Silo did not see. It leaves out what you typed over SSH, that
  a request's words were written inside, data hidden in read traffic, whose account receives data
  on an allowed host, a model run inside the computer, files in an encrypted volume or disk image,
  and signals between computers through the Mac's processor, memory and disk.
- **Ruling proposed.** Take the full answer written in the audit, with the property
  `blind-spots-are-said`: "Where Silo shows a stretch of the record, it says which of the things it
  cannot see apply to that stretch." The entry needs the entries whose limits it lists, and
  `receipts-of-work` needs it.
- **From.** `2026-12-01-plan-and-threat-model-audit`.

### 3.2 `checkpoint-storage`: a checkpoint left half made

Open.

- **Case.** The folder flush of a new delta fails with `ENOSPC`. Its files stay, the moment never
  happened, and the same request sent again is answered as a checkpoint that holds nothing.
- **Ruling proposed.** "A delta that exists and is not the open one belongs to a checkpoint that
  failed: it is removed, and the request is made again." The property `checkpoint-never-changes`
  is checked by the store simulator and the power-off test too. Each copied block carries a CRC32C.
- **From.** `2026-12-02-boundary-and-storage-wave5-counter-audit`,
  `2026-12-01-checkpoints-durability-tla-and-audit`.

### 3.3 `how-effects-work`: ids across histories

Open.

- **Case.** `State.init` restarts every counter. A launchd job or a Keychain item named after an id
  then collides after a new history or a backup put back; a repeated Keychain item name sent one
  secret's value to another secret's host.
- **Ruling proposed.** "Ids are never reused within a history. A name outside the engine (a file, a
  socket, a launchd job, a Keychain item) uses an id that no history repeats."
- **From.** `2026-12-01-linux-vm-tla-counter-audit`, `2026-12-01-boundary-oauth-tla-counter-audit`.

### 3.4 `computer-image`: the root on the whole disk

Open.

- **Case.** With the root on `/dev/vda1`, `CONFIG_BLK_DEV_WRITE_MOUNTED=n` still leaves `/dev/vda`
  writable, and root forged a journal transaction through it.
- **Ruling proposed.** The image puts the root filesystem on the whole disk, or keeps partition 1
  alone as the computer's disk.
- **From.** `2026-12-01-vm-kernel-wave2-counter-audit`.

### 3.5 `what-a-restore-leaves`: asks, answers and logins stay

Open.

- **Case.** At 15:00 a charge is held and you say yes; the helper forwards it. At 15:00:01 you
  restore main to 14:59. The helper's record of the spent yes goes back, the agent resends, and the
  charge goes through twice (TLC, 9 states). A checkpoint, a login renewal, then a restore signs
  main out.
- **Ruling proposed.** "The asks, your answers and which yeses were spent stay as they are now. The
  helper keeps the spent list and late yeses outside everything a checkpoint holds." The login
  files of the programs Silo knows stay as they are now.
- **From.** `2026-12-02-wave4e-counter-and-recipes-security-audit`,
  `2026-12-02-traffic-denial-login-ssh-tla-audit`.

### 3.6 `thinning-checkpoints`: removing a checkpoint on a full disk, and a backdoor

Open. A principle for polarzero.

- **Case.** Merging a middle checkpoint's delta needs free space for both deltas, so every removal
  fails on a full disk. An agent works quietly for a week, plants a backdoor, then rewrites 200 GB:
  thinning by disk limit removes the oldest, clean checkpoints first.
- **Ruling proposed.** A checkpoint is removed by punching out the blocks of its delta that no kept
  checkpoint reads; a TLA+ trial checked it. And a principle: "A fact that a computer can cause
  triggers nothing destructive, and nothing on another computer, without you." Thinning under
  pressure then pauses the computer that grows and asks you.
- **From.** `2026-12-01-storage-parsers-wave3-hardening`,
  `2026-12-01-punchhole-thinning-and-wave3c-counter-tla`, `2026-12-01-plan-and-threat-model-audit`.

### 3.7 `engine-takes-back-helpers`: the lock is the proof

Open.

- **Case.** A second helper removed the socket path of a helper still running and took it.
- **Ruling proposed.** "Each helper holds a lock on its computer for as long as it lives. A computer
  whose lock is free has no helper. The engine ends a helper by its launchd job, never by its pid."
  A helper the engine cannot reach is never ended for that.
- **From.** `2026-12-01-linux-vm-hostile-design-and-tla`, `2026-12-01-linux-vm-tla-counter-audit`.

### 3.8 `computer-stops-by-itself`: a start nobody called

Open.

- **Case.** You drop a computer just after it stopped by itself, and the engine's own start races
  your drop.
- **Ruling proposed.** That start is refused once any call has moved the computer since the stop.
  The stop must be the guest's or the helper's, never the engine's own end of a helper.
- **From.** `2026-12-01-linux-vm-tla-counter-audit`.

### 3.9 `losses-show`: the engine's own record lost lines

Open.

- **Case.** You delete a scope to free space; the engine finds lines lost, stops with
  `record_lines_lost`, and does not start again.
- **Ruling proposed.** A gap line, written once and then carried on from.
- **From.** `2026-12-01-engine-crypto-sim-sourcecheck-audit`,
  `2026-12-01-engine-wave3-counter-and-integration`.

### 3.10 `fork-and-sign-in`, `forks-of-running-linux`: logins in a fork

Open.

- **Case.** Zeroing the login file leaves earlier versions in the copy's free blocks, and an earlier
  refresh token used in the fork revokes main's login. A carried login that rotates signs one of the
  two computers out. A memory fork copies tokens no disk rule reaches.
- **Ruling proposed.** Every free block of the fork's copy is punched. A login is carried only where
  the boundary holds it, as for an API key; otherwise the fork signs in on its own.
  `forks-of-running-linux` says what a memory fork does with a login before it is built.
- **From.** `2026-12-02-traffic-denial-login-ssh-tla-audit`.

### 3.11 `recipe-audit`: a recipe nobody here wrote

Open.

- **Case.** You clone a project whose repository holds a recipe; an agent asks Silo to test a
  change, and its packages are built with nothing shown.
- **Ruling proposed.** "A recipe Silo did not ship and has not built before is shown, with what each
  part runs when it is installed, and built only with your yes." "A security fix skips the wait only
  when an advisory from someone other than the publisher names it."
- **From.** `2026-12-02-wave4e-counter-and-recipes-security-audit`.

### 3.12 `fork-identity`, `made-from-a-recipe`: one identity per computer

Open.

- **Case.** Two task computers made from one recipe start with the same `machine-id` and SSH host
  keys.
- **Ruling proposed.** The disk Silo keeps for a recipe holds no machine identifier, host keys or
  random seed; each computer gets its own.
- **From.** `2026-12-02-wave4e-counter-and-recipes-security-audit`.

### 3.13 `what-a-fork-is-given`: no answer of its parent

Open.

- **Case.** main holds your late yes for a push. You fork main, and both agents send the push; both
  pass (TLC, 8 states).
- **Ruling proposed.** "A fork starts with no ask, no answer and no late yes of its parent; a
  request from the fork is asked about anew."
- **From.** `2026-12-02-wave4e-counter-and-recipes-security-audit`.

### 3.14 `nix-under-recipes`, `claude-code-fetched-by-recipe`: where a recipe is built

Open.

- **Case.** An agent adds a piece to the repository's recipe whose Nix reads `~/.ssh/id_ed25519`.
  Built on the Mac, it reads the key.
- **Ruling proposed.** "Silo builds a recipe inside a computer made for the build, with no secret,
  nothing of your Mac, and a network that reaches only the sources the recipe pins. Nix is
  evaluated in pure mode."
- **From.** `2026-12-02-wave4e-counter-and-recipes-security-audit`.

### 3.15 `computer-use-approvals`: while protection is off

Open, to find out by a trial.

- **Case.** An installer that runs while System Integrity Protection is off can write approvals for
  itself into the kept disk.
- **Ruling proposed.** The trial also asks: "No step of the recipe runs while System Integrity
  Protection is off, and each approval is bound to its app's code requirement."
- **From.** `2026-12-02-wave4e-counter-and-recipes-security-audit`.

### 3.16 `engine-patch-review`: two more questions

Open.

- **Case.** Patch `0003` passed its tests and still read guest memory twice.
- **Ruling proposed.** The review also asks whether any guest buffer is read more than once, and
  whether any host allocation is sized by a value the guest sets.
- **From.** `2026-12-01-vm-kernel-patches-exploit-audit`.

### 3.17 `rule-versions`: an answer carries its version

Open.

- **Case.** You add a deny rule, then say yes to a held push; the yes reaches the helper first, and
  the push is released under the old rules.
- **Ruling proposed.** "An answer to an ask names the rule version in force when you gave it. A
  driver applies it only once it holds that version."
- **From.** `2026-12-01-rules-precautions-extensions-tla-audit`.

### 3.18 `device-out-of-reach`: the check after the lookup

Open.

- **Case.** `validHost` checks text, and `127.0.0.1.nip.io` is a public name for a local address.
  On a Mac, proxies in fake-IP mode answer from `198.18.0.0/15`.
- **Ruling proposed.** The guarantee rests on the check after the lookup. "Private" means every
  range IANA marks as not reachable from the internet, and `198.18.0.0/15`.
- **From.** `2026-12-01-cli-and-engine-hardening-audit`.

### 3.19 `name-lookups`: which resolver Silo asks

Open. polarzero's choice.

- **Case.** Surge, ClashX and similar tools answer every lookup on the Mac from `198.18.0.0/15`. If
  Silo asks the Mac's resolver, the private-address rule refuses every name for these users. If Silo
  asks its own upstream, their proxy is bypassed.
- **Ruling proposed.** None: the audit shows the conflict, and the choice is polarzero's.
- **From.** `2026-12-01-boundary-wave3-hardening`.

### 3.20 `hold-sentence`, `asks-for-a-burst`, `where-rules-run`: what a yes allows

Open.

- **Case.** You allow a held charge of 40.00 after its hold ended; the agent sends one of 9,900.00
  with the same client request id, and it passes. The helper forwards a charge on your yes and
  crashes before the engine hears; the yes is sent again, and two charges pass. A yes you tap after
  a deny refused the push passes another push days later.
- **Ruling proposed.** "The same request has the same computer, host, method, path and body hash. A
  client's request id only links copies that also have that hash." "Your yes, a late yes or a
  precaution's 'let it go on' lets a request pass only if no deny rule in force when it is released
  matches it." "The helper writes that a yes is spent, and keeps it across its restarts, before it
  forwards the request." "A yes that a deny rule refuses when it arrives is used up." "When a
  precaution would hold the next copy for you, a late yes for it lets it pass, unless a deny rule
  matches it."
- **From.** `2026-12-01-rules-precautions-extensions-tla-audit`,
  `2026-12-02-wave4e-counter-and-recipes-security-audit`, `2026-12-01-plan-and-threat-model-audit`.

### 3.21 `classifier-wait-limit`, `extension-that-does-not-answer`: a wait with no answer

Open.

- **Case.** With "left to the rules", a request no opinion was given about passes, in four ways TLC
  found. The program chooses one by sending two requests at once.
- **Ruling proposed.** "A wait for a precaution that ends without its answer, for any reason, holds
  the request for you. It is never left to the rules. Each such end is a fact, and three in a row
  raise an alert."
- **From.** `2026-12-01-rules-precautions-extensions-tla-audit`, `2026-12-01-plan-and-threat-model-audit`.

### 3.22 `tools-the-provider-runs`: recorded as run there

Open.

- **Case.** In an open computer, a web fetch the provider ran had run before its block reached the
  boundary.
- **Ruling proposed.** "A tool the provider ran is recorded as run there, with a denial as the
  precaution's opinion, never as denied." The limited mode's refusal is 2.20.
- **From.** `2026-12-02-traffic-denial-login-ssh-tla-audit`.

### 3.23 `code-mode-calls-reported`: Codex's report is an account

Open.

- **Case.** A model can make Codex's report of what a script ran misreport a call (TLC, 9 states).
- **Ruling proposed.** The report is compared with the processes and writes of the kernel ring, and
  a difference goes to `account-mismatch-precaution`.
- **From.** `2026-12-02-traffic-denial-login-ssh-tla-audit`.

### 3.24 `low-disk`: one computer pauses all

Open.

- **Case.** One computer fills the volume, and the second level pauses every computer. Under a local
  Time Machine snapshot, removing a checkpoint cannot even be recorded on a full disk.
- **Ruling proposed.** Low disk pauses first the computer that grows. "On a full disk with a local
  snapshot, removing checkpoints waits until macOS deletes the snapshot, and Disk says so."
- **From.** `2026-12-01-plan-and-threat-model-audit`,
  `2026-12-01-punchhole-thinning-and-wave3c-counter-tla`.

### 3.25 `fork-becomes-main`: the SSH entry moves too

Open.

- **Case.** After the swap, a shared SSH connection keyed by `main` still reaches the old main.
- **Ruling proposed.** In the same step, Silo moves the SSH entry for `main` to the fork's key and
  `known_hosts`, and closes any shared connection for the name.
- **From.** `2026-12-02-traffic-denial-login-ssh-tla-audit`.

### 3.26 `engine-runs-task-checks`: the check's meaning comes from outside

Open.

- **Case.** An agent's commit adds `runner = "true"` to `.cargo/config.toml`; Silo's own
  `cargo test` passes.
- **Ruling proposed.** "The check computer is made from the recipe Silo stores for the repository.
  A commit that changes the recipe is checked only after your yes to the new one. The receipt names
  every changed file the check's command reads for its configuration."
- **From.** `2026-12-02-wave4e-counter-and-recipes-security-audit`.

### 3.27 `terminal-from-a-run`: only Silo's ids on the Mac

Open.

- **Case.** A folder name chosen inside the computer runs `curl` on your Mac when the terminal opens.
- **Ruling proposed.** "The command on the Mac carries only Silo's own ids; the folder and the
  conversation are looked up inside the computer."
- **From.** `2026-12-02-traffic-denial-login-ssh-tla-audit`.

### 3.28 `agents-making-computers`, `channel-list`: the command inside a computer

Open.

- **Case.** Nothing counts the computers an agent made, or bounds what the in-computer `silo` acts
  on. `mvp-api-v2` defines three surfaces, all on the Mac.
- **Ruling proposed.** Every computer an agent made, and its disk, count against a limit. The
  command acts only on its own computer and the ones it made. "Never has more than" names the
  network mode. The command is a fourth surface, defined before it is built, and a channel in
  `channel-list`.
- **From.** `2026-12-02-traffic-denial-login-ssh-tla-audit`.

### 3.29 `task-gets-one-commit`: no Git on the Mac

Open.

- **Case.** Root in main sets `core.fsmonitor` to a command that sends your SSH key out. Git on the
  Mac would run it as you.
- **Ruling proposed.** "Silo makes the commit with its own reader of the checkpoint's files and of
  Git's format. It runs no program the repository names, follows no link out of the working tree,
  and refuses a `.git` file and alternates."
- **From.** `2026-12-02-wave4e-counter-and-recipes-security-audit`.

### 3.30 `manifest-is-enforced`: a tool taken back mid-call

Open.

- **Case.** You take `protect` back from a guard; a `pause` accepted a moment before runs after.
- **Ruling proposed.** "A tool call takes effect only if nothing granted to the extension changed
  since the engine accepted it; otherwise it is refused, and the refusal is a fact."
- **From.** `2026-12-01-rules-precautions-extensions-tla-audit`.

### 3.31 `extension-registration`: calls between wakes

Open.

- **Case.** A guard's first wake starts a loop in its computer that pauses main every minute, while
  you see "wakes on: requests from main".
- **Ruling proposed.** "The engine takes a tool call only from the command of a wake that is still
  running, by a token it hands that command. A call with no token, or with the token of a wake that
  ended, is refused, and the refusal is a fact."
- **From.** `2026-12-01-rules-precautions-extensions-tla-audit`.

### 3.32 `response-to-an-extension`: the reply the computer got

Open.

- **Case.** main signs in by OAuth; the token endpoint's reply holds a token the computer gets as a
  placeholder. Nothing says which reply an extension is handed.
- **Ruling proposed.** "The extension gets the reply as the computer got it, with placeholders in
  place of secrets."
- **From.** `2026-12-02-wave4e-counter-and-recipes-security-audit`.

### 3.33 `request-waits-only-by-precaution`, `synchronous-precaution-path`: an opinion belongs to its precaution

Open.

- **Case.** You replace a misbehaving guard with its fixed version while a request waits; the old
  guard's "go" arrives and is applied under the new one (TLC, 7 states).
- **Ruling proposed.** "An opinion that arrives after you removed its precaution does nothing; the
  request is left to the rules." "An opinion names the precaution that asked for it. Under another
  precaution, the request waits for that one."
- **From.** `2026-12-01-rules-precautions-extensions-tla-audit`,
  `2026-12-02-wave4e-counter-and-recipes-security-audit`.

### 3.34 `denied-tool-call-mechanism`: the window and what it promises

Open, to find out by a live check.

- **Case.** In Google's format a result is matched by tool name, so an earlier result ends a window.
  `npm install`, started just before another call's denial, has its writes refused halfway. Root can
  answer "ready" from a probe it replaced.
- **Ruling proposed.** A window ends only on the request that continues the conversation at that
  reply. The probe stops the program's own process and what it starts after the arm. "Denying a tool
  call tells an honest agent program. It does not stop a hostile one: what stops it is a rule on the
  request the call would make." The full list is in the entry's audit notes.
- **From.** `2026-12-02-traffic-denial-login-ssh-tla-audit`, `2026-12-01-plan-and-threat-model-audit`.

### 3.35 `engine-never-held-up`: reads, and a start that reads everything

Feature, open.

- **Case.** 16 exports of the whole record from one client hold the engine's thread for about 11 s.
  A start reads every record ever written.
- **Ruling proposed.** A read costs what it hands out, and the loop shares its time by work done. An
  export is written as it is read, or a receipt's span is bounded. A start trusts a closed segment
  from a digest kept beside it, which adds a file to `record-file-format`: polarzero's choice.
- **From.** `2026-12-01-engine-dos-complexity-and-index-audit`.

### 3.36 The Workshop and the tools, with no stage

No entry holds these.

- **Sign-in ceilings.** Thirty made-up callbacks a minute from one laptop keep every visitor of an
  instance from signing in. Ruling proposed: key a small allowance on the client address Vercel sets
  (`x-real-ip`), or a Vercel firewall rate limit on `/api/workshop/callback`.
- **Declined or withdrawn.** A visitor withdraws their proposal and the Workshop shows Declined.
  Ruling proposed: Declined only for the bot's `workshop decline`, Withdrawn otherwise.
- **A thread the visitor owns.** The visitor whose suggestion became an entry closes their issue,
  and the entry's comments disappear for everyone. Ruling proposed: the entry stays open for writes
  whatever its thread's state.
- **Comments kept.** Once pull requests gather 1,500 comments, older Workshop comments vanish.
  Ruling proposed: list each Workshop issue's own comments when its count changed.
- **`.npmrc` beside a suite.** `node-options=--test-name-pattern=keep` leaves every other test out
  of the counts. Ruling proposed: `check.sh tests` refuses a `.npmrc` in `website/`, `tools/plan/`
  and `tools/workshop/`.
- **From.** `2026-12-01-workshop-web-security-audit`,
  `2026-12-02-wave4g-counter-and-website-server-audit`.

## 4. Where the build rules are

Each feature below carries a section "Audit notes (December 2026)" in its notes. It holds what the
build must do and the cases that show why. The stage is from `plan/order.json`.

| Feature | Stage | What its notes guard against |
| --- | --- | --- |
| `engine-program-and-clients` | mvp | A caller identified after `exec`; two engines on one data directory; one failed allocation; a hostile launch; a refused observation; a half-closed peer; the core's source check; ids that repeat across histories |
| `mac-app` | mvp | Reading by time; an unreadable line; a close that cannot wake a follower; memory bounded by lines only; copies of engine rules; actions sent into another history; secrets in traces; ad hoc signing |
| `computers-linux-main-on-a-mac` | mvp | The helper protocol (lock, lease, launchd); a stop by itself; a pause that lands late; a forged journal; `-sealed` routes and resolver; per-Mac budgets; reassembly; descriptors left open; console size |
| `agent-programs-reach-every-computer` | mvp | Password prompts; shared connections; remote forwards; variables beyond the locale; who else can answer an ask |
| `sign-in-from-a-computer` | mvp | The loopback listener (`127.0.0.1` and `[::1]`, `SO_REUSEADDR`, no `SO_REUSEPORT`); the one-shot port; the port read from the link; sign-ins after a restore; a rule for links |
| `open-limited-or-closed` | mvp | The policy checked with TLC; the private-address rule for every connection; the address as the fact in an open computer; UDP and shared fronts |
| `record-of-a-computer` | mvp | `is` fixed by the source; one failed allocation; read cost; lines ordinary tools cannot read; lost lines; text written before its value was a secret |
| `checkpoints-taken-on-their-own` | mvp | Eleven rules: copy and index before the write, `F_FULLFSYNC` before shown, `O_EXCL`, CRC32C, a failed copy, a half-made delta, one write in flight; a full disk after the moment |
| `restore-to-a-checkpoint` | mvp | The save before the restore; the effect number of the swap; a failed folder flush; sign-ins and login files; a new count of reports |
| `forking-a-computer` | mvp | The clone under the moment lock; which fork is cheap; flush errors on a full volume; logins in free blocks; inherited placeholders |
| `file-changes-in-the-record` | mvp | A forged journal; the hook's own bytes; journals without checksums; bounded parsers; deep paths; every range named |
| `processes-in-the-record` | mvp | 32-bit serials; names a process chooses; one run acting through another; a budget of reports; `is` fixed by the source |
| `reports-matched-to-facts` | mvp | A write accounting for one change; UDP source ports; how a run starts; Docker; reassembly; a new count per restore and fork; "not matched yet"; a gap's window; network facts |
| `model-traffic-read` | mvp | Unreadable calls; WebSocket upgrades; bounds; tools the provider runs |
| `model-calls-in-the-record` | mvp | A request's words as the program's account |
| `secrets-held-outside` | mvp | Values in the Keychain before any text is written; every form a reply carries back; the app's logs; placeholders |
| `silo-command` | mvp | Any program of your user as "you"; a call run twice in a new session; numbers past 2^53; one value with two names; `engine follow` after a signal; a full engine; export |
| `receipts-of-work` | mvp | The cut at a checkpoint for every source; spans along parents; a restore shown; a dropped computer's last stretch; the engine cuts; export; what is filed under Facts |
| `computers-low-memory-or-disk` | after-mvp | Write success then flush failure on a full volume; `F_FULLFSYNC` failing; snapshots that keep space; one computer pausing all |
| `computers-restarted-after-dying` | after-mvp | The stop not yet heard; a start nobody called; the engine's own kill shown as a stop |
| `engine-restart-after-crash` | after-mvp | A helper not reached is not stopped; names that a running helper holds |
| `engine-never-held-up` | after-mvp | Reads that cost what the record holds; a full engine closing busy connections; memory |
| `thinning-old-checkpoints` | after-mvp | The punched drop and its rules; APFS's three rules; what a punch frees; the 200 GB backdoor |
| `fork-replacing-main` | after-mvp | The SSH alias and shared connections after the swap |
| `before-dropping-a-fork` | after-mvp | A dropped computer's last stretch in no receipt |
| `held-requests-and-asks` | after-mvp | Eight rules: the key with the body hash, rules re-checked at release, the answer's version, the spent list across crashes, restores and forks, the next copy |
| `allow-hold-or-deny` | after-mvp | Older rule versions; proposed rules; `rule-order-never-matters`; re-checks at release |
| `precaution-on-a-waiting-call` | after-mvp | A wait with no opinion; a denial that does not stop a hostile program |
| `denied-tool-calls` | after-mvp | What ends a window; a boundary restart; a set of windows; what the probe refuses; withholding; input to a running process; the idle timeout; tools the provider ran |
| `program-account-checked` | after-mvp | A program's own report compared with the kernel ring |
| `agent-programs-logins-kept-out-of-copies` | after-mvp | Logins in free blocks; tokens in transcripts; rotating logins; restores; memory forks |
| `agent-programs-terminal-from-a-run` | after-mvp | A command on the Mac that carries text from inside; tmux belongs to the agent |
| `importing-an-extension` | after-mvp | Importing switches nothing on; calls from a running wake; facts fixed by who writes them; wakes per hour; paths shown before a grant; pinned packages |
| `extension-that-protects` | after-mvp | An extension waking itself; two waking each other; the reply as the computer got it |
| `said-compared-with-done` | after-mvp | The Audit extension waking itself; a computer running up its bill |
| `made-from-a-recipe` | after-mvp | Recipes built inside a computer; one identity per computer; protection off |
| `recipes-kept-in-a-repository` | after-mvp | A recipe nobody here wrote; the wait before a release |
| `tasks-with-a-receipt` | after-mvp | Git on the Mac against a computer's `.git`; a check's meaning set from outside the commit |
| `approvals-set-by-a-recipe` | after-mvp | Approvals written while protection is off |
| `installing-an-extension` | later | A tool taken back while a call is in flight |
| `extensions-in-sequence` | later | Depth carried by every line; wakes per hour |

## Where the reports are

Each folder is in `research/<folder>/README.md` on `main` (table records the audit branch it came from).

| Folder | Branch |
| --- | --- |
| `2026-12-01-apptracer-and-liquid-glass-audit` | `audit/apptracer-liquid-glass-security` |
| `2026-12-01-books-balance-receipts-tla-audit` | `audit/books-balance-receipts-tla` |
| `2026-12-01-boundary-oauth-tla-counter-audit` | `research/boundary-oauth-counter-audit` |
| `2026-12-01-boundary-parsers-exploit-audit` | `audit/boundary-parser-exploits` |
| `2026-12-01-boundary-secrets-links-tla-and-audit` | `audit/boundary-secret-oauth-protocol` |
| `2026-12-01-boundary-wave3-hardening` | `audit/boundary-wave3-hardening` |
| `2026-12-01-checkpoints-durability-tla-and-audit` | `research/checkpoint-durability-audit` |
| `2026-12-01-cli-and-engine-hardening-audit` | `audit/silo-cli-hardening` |
| `2026-12-01-engine-crypto-sim-sourcecheck-audit` | `audit/engine-persistence-verification` |
| `2026-12-01-engine-dos-complexity-and-index-audit` | `fix/engine-dos-indexing` |
| `2026-12-01-engine-unified-hardening-and-counter-4a-4c` | `chore/unify-engine-hardening` |
| `2026-12-01-engine-wave3-counter-and-integration` | `audit/engine-wave3b-counter-audit` |
| `2026-12-01-governance-workshop-wave3-counter-audit` | `t3/e9309566` |
| `2026-12-01-linux-vm-hostile-design-and-tla` | `research/linux-vm-hostile-audit` |
| `2026-12-01-linux-vm-tla-counter-audit` | `research/linux-vm-counter-audit` |
| `2026-12-01-mac-app-adversarial-audit` | `audit/mac-app-security-races` |
| `2026-12-01-mac-app-unified-hardening-and-counter-4b` | `fix/mac-app-unified-hardening` |
| `2026-12-01-mac-app-wave2-deep-audit` | `audit/mac-app-wave2-deep-audit` |
| `2026-12-01-mac-app-wave5-counter-and-dos-audit` | `research/mac-app-wave5e-audit` |
| `2026-12-01-macos-security-and-apfs-live-probes` | `research/macos-security-apfs-probes` |
| `2026-12-01-plan-and-threat-model-audit` | `audit/plan-threat-model` |
| `2026-12-01-punchhole-thinning-and-wave3c-counter-tla` | `research/punchhole-tla-audit` |
| `2026-12-01-rules-precautions-extensions-tla-audit` | `research/rules-precautions-tla-audit` |
| `2026-12-01-server-capi-export-wave2-audit` | `audit/wave2b-security-resilience` |
| `2026-12-01-server-socket-oom-and-cross-stack-audit` | `test/server-socket-oom-audit` |
| `2026-12-01-storage-parsers-wave3-hardening` | `fix/storage-parser-hardening` |
| `2026-12-01-swift-ffi-bundle-wave3-audit` | `audit/swift-ffi-bundle-wave3` |
| `2026-12-01-sys-simsys-driver-wave4-audit` | `audit/sys-simsys-driver-w3-2` |
| `2026-12-01-tools-ci-workshop-unified-hardening` | `chore/unified-hardening-audit` |
| `2026-12-01-tools-governance-ci-keychain-audit` | `audit/governance-security` |
| `2026-12-01-unified-engine-torture-test` | `test/unified-engine-torture` |
| `2026-12-01-vm-kernel-patches-exploit-audit` | `audit/vm-kernel-exploits` |
| `2026-12-01-vm-kernel-wave2-counter-audit` | `audit/wave2f-exploit-counteraudit` |
| `2026-12-01-wire-abi-codec-wave4-audit` | `audit/wire-abi-codec` |
| `2026-12-01-workshop-web-security-audit` | `audit/workshop-web-security` |
| `2026-12-02-boundary-and-storage-wave5-counter-audit` | `audit/wave5f-boundary-storage-counter-audit` |
| `2026-12-02-engine-dir-flock-and-linux-ci` | `fix/engine-dir-flock-and-linux-ci` |
| `2026-12-02-traffic-denial-login-ssh-tla-audit` | `research/traffic-login-ssh-tla-audit` |
| `2026-12-02-wave4e-counter-and-recipes-security-audit` | `research/wave4e-counter-and-recipes-audit` |
| `2026-12-02-wave4g-counter-and-website-server-audit` | `audit/wave6e-counter-wave4g-website-server` |
| `2026-12-02-wave5a-engine-index-counter-audit` | `audit/wave6a-counter-engine-index` |
