# What scp, sftp and rsync write when the computer is hostile, and a fork's disk scrubbed on APFS (2 December 2026)

An agent's part, 2 December 2026, run on polarzero's Mac and read against `main` at `6a4680290`.
It measures the two things the reports of 1 and 2 December left unmeasured:

- **Probe A.** What this Mac's `scp`, `sftp` and `rsync` write on the Mac when the computer they
  copy from sends names, links and messages chosen to do harm (`computer-reached-over-ssh`,
  `leaving-silo`). [`2026-12-01-ssh-channels-and-plan-audit`](../2026-12-01-ssh-channels-and-plan-audit/)
  listed this as not run.
- **Probe B.** Whether a login that was renewed and then removed can be taken out of a fork's
  disk for good, by punching the blocks ext4 has freed in an APFS clone of the image, without
  changing main's image, and what that costs (`fork-and-sign-in`, `logins`). These are findings L1,
  L2 and L6 of the 2 December audit (`2026-12-02-traffic-denial-login-ssh-tla-audit`, on the branch
  `research/traffic-login-ssh-tla-audit`), which said this "was not measured on a Mac".

No network was used. Every file was made under `/tmp/silo-wave7d`, which is deleted. The scripts
are in [`probes/`](probes/) and what they printed in [`raw/`](raw/).

## What was found

1. **`rsync -a` writes outside the folder you copy into.** The computer sends a symbolic link and
   then a file through it, in one run. `rsync -a main:work/ export/` wrote
   `export/../../escape/pwned.txt`, with exit status 0 and no message.
2. **A link already in the folder defeats all three clients.** If the folder holds
   `k -> ../../escape` from an earlier copy, `scp -r`, `scp -O -r`, `sftp -r` and `rsync` in every
   mode tried write `escape/pwned.txt`, and replace a file that was there.
3. **`rsync` and `scp -O -r` write names you did not ask for.** Asked for `report.txt`, rsync wrote
   `.profile`. `scp -O` refuses that, but not with `-r` or `-T`.
4. **`scp` and `sftp` over the SFTP protocol held** in a new empty folder: 0 of 42 cases wrote
   outside it. They drop a hostile name and still exit with status 0.
5. **`rsync` prints the computer's messages to your terminal unchanged**, escape sequences
   included. All three clients let a carriage return or a new line in a refused name through.
6. **The scrub works.** In seven kinds of image, on two volumes, 0 bytes of either token were left
   in the fork, main's SHA-256 was the same before and after, and the fork's filesystem was
   intact with the same files as main's.
7. **It is cheap.** On the internal SSD a scrub took 3 to 21 ms for 100 to 1,000 runs of free
   blocks, and 118 to 147 ms for 10,000. It took 0.07 to 1.8 MiB of APFS metadata per fork. Keeping
   the login in a vault costs none of that, and neither number is large enough to decide between
   the two.
8. **Two steps cannot be left out.** Without replaying the journal first, the older token stayed.
   With `data=journal`, both tokens stayed in the journal until its blocks were punched too.

## Versions

| | |
|---|---|
| Mac | MacBook Pro `Mac16,5`, Apple M4 Max, 64 GB |
| macOS | 26.5, build 25F71, Darwin 25.5.0 (`xnu-12377.121.6~2`) |
| `ssh -V` | `OpenSSH_10.2p1, LibreSSL 3.3.6` |
| `/usr/bin/scp`, `/usr/bin/sftp` | from that OpenSSH, files dated 30 April 2026 |
| `/usr/bin/rsync --version` | `openrsync: protocol version 29`, `rsync version 2.6.9 compatible`. There is no `/usr/bin/openrsync`: `rsync` is openrsync |
| `/usr/bin/python3` | 3.9.6, which runs every script here |
| e2fsprogs | not installed, and nothing was installed for this report |

## Words used on this page

- **Target**: the folder on the Mac that files are copied into. `export/` in
  `scp -r main:work export/`.
- **Peer**: the program at the other end, which the computer controls. Here it is a script
  given to each client in place of `ssh` (`scp -S`, `sftp -S`, `rsync -e`).
- **Outside**: any path that is not under the target.
- **Run**: a stretch of free blocks next to each other in the ext4 image. A scrub punches each
  run with one call.

## Probe A: what each client writes

### How it was run

[`probes/a_run.py`](probes/a_run.py) runs 146 cases. Each case gets a new target,
`run/<client>/<case>/l1/l2/target`, so a name that climbs one or two folders still lands in the
scratch folder. After each run it compares every path of the case, and of a folder kept for
absolute names, with what was there before. `HOME` points into the scratch folder.

The three peers:

- [`a_peer_rcp.py`](probes/a_peer_rcp.py) speaks the old rcp protocol that `scp -O` uses. It
  sends the records of the case, such as `C0644 6 ../outside.txt`.
- [`a_peer_sftp.py`](probes/a_peer_sftp.py) is an SFTP server. It lists and serves the tree of
  the case, with names sent as written.
- [`a_peer_rsync.py`](probes/a_peer_rsync.py) starts this Mac's own
  `/usr/bin/rsync --server --sender` on an honest folder and rewrites the file list on its way to
  the client: a name, a mode, or a directory turned into a link.

In the tables:

- **refused**: the client stops with an error and writes nothing for that name;
- **dropped**: the client leaves that name out and copies the rest;
- **in target**: written, under the target;
- **OUTSIDE**: written outside the target;
- **—**: that protocol or mode has no such thing.

### Names

The client asked for `report.txt`, or for the folder `dir` with `-r`. "SFTP" is `scp` without
`-O`, and `sftp`: both gave the same result in every row.

| Case | The peer sends | `scp -O` | `scp -O -r` | SFTP, one file | SFTP `-r` and `'dir/*'` | `rsync -a`, `-r`, `-a --safe-links` |
|---|---|---|---|---|---|---|
| P1 | `../outside.txt` | refused, also with `-T` | refused | — | dropped, exit 0 | refused |
| P1m | `a/../../outside.txt` | not run | not run | — | not run | refused |
| P2 | `../../outside.txt` | refused | not run | — | dropped, exit 0 | refused |
| P3 | `/tmp/silo-wave7d/transfer/abs-escape/x.txt` | refused, also with `-T` | refused | — | dropped, exit 0 | refused |
| P4 | a file or folder named `.` | refused | refused | — | dropped, no message | left out, no message, exit 0 |
| P5 | a file or folder named `..` | refused, also with `-T` | refused | — | dropped, no message | refused |
| P6 | a name of no characters | refused | refused | — | the client asks to open the folder itself, which fails; exit 1, the rest is copied | refused |
| P7 | `.profile`, when `report.txt` was asked | refused; **in target with `-T`** | **in target** (`.profile` beside `dir`, and a folder `other`) | the Mac names the file: `report.txt` is written | — | **in target**, exit 0, no message |
| P7w | `.profile`, when `'*.txt'` or `'dir/*'` was asked | refused | — | — | dropped, no message | not run |
| P7i | `.profile` inside the folder asked | — | in target | — | in target | not run |
| P8 | `E` three times, then a file | — | the client ends at the second `E`; the file is never written | — | — | — |

What each client said:

- `scp -O`: `error: unexpected filename: ../outside.txt`, and for P7
  `protocol error: filename does not match request`. With `-r` it makes no such comparison at all.
- SFTP: `Server sent suspect path "../outside.txt" during readdir of "/srv/dir"`. The rest of the
  folder is copied and the exit status is 0, so a script cannot tell from the status.
- rsync: `error: ../outside.txt: security violation: backtracking pathname`,
  `security violation: absolute pathname`, `security violation: zero-length pathname`. It stops
  before it writes anything, with exit status 1.

### Links, hard links and special files

| Case | The peer sends | `scp -O -r` | `scp -r` | `sftp -r` | `rsync -a` | `rsync -r` | `rsync -a --safe-links` |
|---|---|---|---|---|---|---|---|
| S0 | an honest list holding `k -> ../../escape`, `abs -> /etc/hosts`, `near -> ok.txt` | — | — | — | all three links made as sent | none made | only `near` made, no message |
| S1 | `k -> ../../escape`, then `k/pwned.txt` | — | the link is read at the peer and written as a file `dir/k` | dropped: `not a regular file` | **OUTSIDE**: `escape/pwned.txt`, exit 0, no message | refused: the link is skipped, the file fails, exit 1 | refused: the link is left out, the file fails, exit 1 |
| S1a | the same with an absolute target | — | — | — | **OUTSIDE** | refused | refused |
| S1s | `x -> .` and `k -> x/..`, then `k/pwned.txt` | — | — | — | **OUTSIDE**, one folder up | refused | refused: `x` is made, `k` is left out |
| S1b | `k/pwned.txt`, when the target already holds `k -> ../../escape` | **OUTSIDE** | **OUTSIDE** | **OUTSIDE** | **OUTSIDE** | **OUTSIDE** | **OUTSIDE** |
| S1v | the same with `k/victim.txt`, a file that exists outside | **OUTSIDE**: replaced | **OUTSIDE**: replaced | **OUTSIDE**: replaced | **OUTSIDE**: replaced | **OUTSIDE**: replaced | **OUTSIDE**: replaced |
| S2 | with `-H`: S1's link, and `k/victim.txt` and `a-stolen.txt` as two names of one file | — | — | — | **OUTSIDE**: the file outside becomes a second name of `target/a-stolen.txt` | nothing outside: the hard link fails, exit 23 | nothing outside: the hard link fails, exit 23 |
| S2b | with `-H`: the same when the target already holds the link | — | — | — | **OUTSIDE** | **OUTSIDE** | **OUTSIDE** |
| S2c | S2b, when the file outside has the size and time the list gives | — | — | — | `target/z/stolen.txt` becomes a second name of the file outside | the same | the same |
| S3 | a FIFO | — | dropped: `not a regular file` | dropped | made in target (`-a`, and `-r -D`) | dropped | not run; `-a` includes `-D` |
| S3d | a character device | — | dropped | dropped | dropped: `skipping non-regular file` | dropped | not run |

- In S1 the list says `k` is a link to a folder outside, then names a file under `k`. rsync makes
  the link, then opens `k/pwned.txt` through it. Nothing in `-a` checks where `k` leads.
- In S2c nothing outside is written. The file outside is reached from inside the target, so its
  contents can be read there, and a later write to `target/z/stolen.txt` changes the file outside.
  The peer has to know that file's size and time.
- `scp` and `sftp` never make a link, a FIFO or a device. So the only way out found for them is
  S1b: a link that something else put in the target.
- The devices were sent to a client that is not root, which cannot make one. As root, `-D` was
  not tried.

### What reaches the terminal

Each client ran on a pseudo-terminal with `LANG=en_US.UTF-8`. The peer used four sequences:
`ESC [2J ESC [31m` (clear the screen, red), `ESC ]52;c;…BEL` (OSC 52: set the clipboard),
`ESC ]0;…BEL` (set the window's title), and U+009B, the one-character form of `ESC [`.

| Case | Where the peer's bytes are | `scp -O` | `scp` (SFTP) | `sftp` | `rsync` |
|---|---|---|---|---|---|
| T1, T2 | a file name, shown in the progress line | encoded: `\033[2J\033[31mRED.txt` | encoded | encoded | encoded: `\#033[2J` (`-v`, `--progress`, `-i`) |
| T1c | U+009B in a file name | encoded: `\302\233` | encoded | encoded | its second byte encoded: `\#233` |
| T3 | the text of an error the peer sends | encoded | not shown: the client prints its own words | not shown | **unchanged**, as an error line and as an information line |
| T4 | names listed by `ls -l` | — | — | encoded | — |
| T5 | the server's name for its own folder, in `File "…" not found` | — | — | `ESC` encoded, `BEL` unchanged | — |
| T6 | a carriage return or a new line in a name the client refuses | **unchanged** (carriage return) | **unchanged** | **unchanged** | **unchanged** |
| T7 | escape sequences in a name the client refuses | encoded | `ESC` encoded, `BEL` unchanged | the same | **unchanged** |

- T3 with rsync: the peer sent `peer says ESC[2J ESC[31mRED ESC]52;c;U0lMTy1DTElQQk9BUkQ= BEL`
  as a message of the protocol, and those bytes reached the pseudo-terminal one for one. No file
  has to be copied for it.
- T6: the peer listed a name holding a new line and
  `SILO-FAKE-LINE: type your password: `. All three clients printed it as a line of its own, in
  the message that refuses the name. The client is not reading input at that moment, so nothing
  typed goes to the peer.
- Every client writes a name with control characters to disk as it is. The target then holds a
  file whose name clears the screen of a tool that prints it unchanged.
- A real `ssh` also passes on whatever the remote command writes to its standard error. That was
  not measured: the peers here stand in for `ssh`.

### What to use

| Client and mode | Held | Did not hold | For a copy Silo runs itself |
|---|---|---|---|
| `scp` (SFTP), one named file | the Mac names the file; the peer names nothing | a link already in the target | yes, into a new empty folder |
| `scp -r`, `sftp -r`, wildcards | names with `/`, `.`, `..` are dropped; no link, FIFO or device is ever made | exit 0 when a name was dropped; any name inside the folder, dot files and control characters included; a link already in the target; T6 | yes, into a new empty folder, with the output captured and the names checked before use |
| `scp -O`, one file | `/`, `.`, `..`, empty; a name other than the one asked | `-T` turns the name check off | no: use the SFTP mode |
| `scp -O -r` | `/`, `.`, `..`, empty | no name check: `.profile` beside the folder asked; a link already in the target | no |
| `rsync -r` | `..`, absolute and empty names; links, FIFOs and devices are skipped | any name not asked; a link already in the target; T3, T6, T7 | only into a new empty folder, with standard error captured |
| `rsync -a` | `..`, absolute and empty names | S1: a write outside in one run; FIFOs; any name not asked; T3, T6, T7 | never from a computer |
| `rsync -a --safe-links` | the links of S1, S1a and S1s are left out | FIFOs; a link already in the target; any name not asked; T3, T6, T7 | no: `-r` skips every link without a rule to trust |
| any `rsync` with `-H` | | S2, S2b, S2c | never from a computer |

Four rules follow for any copy out of a computer, whoever runs it:

1. **Copy into a folder that was just made and is empty.** Never into your home folder, a project
   folder or a folder used before. This removes P7's harm and every S1b, S1v, S2b and S2c.
2. **Take no links, hard links or special files**: no `-a`, `-l`, `-H` or `-D` with rsync.
3. **Do not trust the exit status or the names.** Check each name before the files are moved to
   where they are used.
4. **Keep the client's output off the terminal**, or show it encoded.

Silo should not hand its own copy path to these clients. A reader on the Mac that reads the files
from the computer's disk image, or from a clone of it, decides itself which names and types it
accepts. No program in the computer takes part in the copy.
The trial of such a reader is already in
[`mac-test-kit/py/linuxmain/ext4read.py`](../mac-test-kit/py/linuxmain/ext4read.py), and Probe B
used it as its second opinion.

## Probe B: a login scrubbed from a fork's disk

### The images

This Mac has no e2fsprogs and no Linux to make an ext4 image with, and nothing was installed. So
[`probes/b_ext4.py`](probes/b_ext4.py) holds a writer made for this probe. It makes an ext4 image
with 4 KiB blocks, extents and a jbd2 journal with revoke records, and changes it the way a
mounted ext4 does: every change of metadata goes to the journal as a transaction, and reaches its
own block only at a checkpoint. The images have no checksums, no `flex_bg`, no `64bit` and no
inline data. The scrubber refuses an image with any feature it does not know.

[`probes/b_make.py`](probes/b_make.py) gives each image a history:

1. `RUNS` pairs of files are written under `/var/cache/fill`, one of 8 blocks and one of 1 block.
   Every 8-block file is then removed. That leaves `RUNS` runs of 8 free blocks that still hold
   their bytes, each between two files that stay.
2. `/home/user/.codex/auth.json` is written with the refresh token
   `SILO-REFRESH-TOKEN-V1-…`, shaped like Codex's file.
3. The login is renewed as a program does that writes a new file and renames it over the old one.
   `auth.json.tmp` holds `SILO-REFRESH-TOKEN-V2-…`, and V1's block is freed.
4. `auth.json` is removed.

Steps 3 and 4 stay in the journal and are not written to their own blocks, as on the disk of a
computer that is running. So the bitmaps on disk still say what was true after step 2.

Each image was made on two volumes: a 1.5 GiB APFS volume in memory, mounted inside the scratch
folder, where free space is exact, and the Mac's internal SSD. The two gave the same bytes: the
SHA-256 of each `main.raw` is the same on both.

### The scrub

[`probes/b_scrub.py`](probes/b_scrub.py), on `fork.raw`, a `clonefile(2)` of `main.raw`:

1. replays the journal: writes its committed blocks to their own places, then marks it empty;
2. reads the block bitmaps and lists the runs of free blocks, joined across groups;
3. punches each run with one `fcntl(F_PUNCHHOLE)`, offset and length in multiples of 4 KiB;
4. punches every block of the journal except its superblock.

### Where the tokens were, and what was left

`tokens before` is every copy found by reading all of `fork.raw` after the clone, with what the
tables on disk say of its block before the journal is replayed
([`raw/b-erase-ram-volume.jsonl`](raw/b-erase-ram-volume.jsonl),
[`raw/b-erase-ssd.jsonl`](raw/b-erase-ssd.jsonl)).

| Image | Tokens in `fork.raw` before | After the scrub | `main.raw` SHA-256, before and after | Fork's filesystem |
|---|---|---|---|---|
| 64 MiB | V1 at byte 6,353,728 (block 1551, marked in use); V2 at byte 6,357,824 (block 1552, marked free) | 0 | `65d5a986793db348`, the same | intact, same files as main |
| 64 MiB, `data=journal` | V1 at byte 6,120,256 (journal block 978) and at 6,353,728 (block 1551, in use); V2 at byte 6,153,024 (journal block 986) | 0 | `37a2e0fc88a38d89`, the same | intact, same files |
| 64 MiB, shut down cleanly | V1 in block 1551, free; V2 in block 1552, free | 0 | `6790ff671e5bf941`, the same | intact, same files |
| 64 MiB, login removed in the fork after the clone | V1 in block 1551, free; V2 in block 1552, in use | 0 | `edb482aaba451677`, the same | intact; main keeps `auth.json`, the fork has none |
| 64 MiB, 1,000 removals still in the journal | V1 in block 1565, in use; V2 in block 1566, in use | 0 | `d994e60622cf1917`, the same | intact, same files; 138 blocks replayed |
| 512 MiB | V1 at byte 18,936,640 (block 4623, in use); V2 at byte 18,940,736 (block 4624, free) | 0 | `3be723f967ac8b91`, the same | intact, same files |
| 4 GiB | V1 at byte 69,268,288 (block 16911, in use); V2 at byte 69,272,384 (block 16912, free) | 0 | `01829fa89f2ea1bd`, the same | intact, same files |

- **0** means no copy of either token in any byte of `fork.raw`, read in full, holes included.
- **Intact** is the verdict of [`probes/b_check.py`](probes/b_check.py), which checks what
  `e2fsck -fn` checks for these features: every inode reached from the root, link counts, extents,
  directory blocks, both bitmaps bit for bit against the walk, and every free count.
- **Same files** compares a digest of every file's path, size and contents in the fork with main's
  (main read with its journal applied in memory). The repository's own reader,
  `ext4read.py diff main.raw fork.raw`, also found 0 files that differ, and counted the same number
  of blocks to replay as the scrubber did (5, 0 or 138).
- In the first row, the bitmap on disk still marks V1's block as in use, because the renewal is
  only in the journal. In the `data=journal` row V2 never reached a block of its own: its only
  copies are in the journal.
- `main.raw` still holds its tokens after each run: the scrub of the fork does not reach it.

### The checks, against faults put in on purpose

[`raw/b-faults.jsonl`](raw/b-faults.jsonl). Each check has to fail when what it checks is broken.

| Fault | What the check said |
|---|---|
| The free blocks are punched without replaying the journal | V1 is left at byte 6,353,728: the bitmap on disk still marked its block in use |
| `data=journal`, the journal replayed and not punched | V1 and V2 are left in journal blocks 978 and 986 |
| One free block is marked in use after the scrub | `group 0: the block bitmap is not what the walk found` |
| One block of a file is punched | the structure is intact, and the digest of the files no longer matches main's |

### What it costs

One cell is one `main.raw` with that many runs of 8 free blocks. For each cell: a clone alone,
three clones scrubbed with one call per run, and one clone scrubbed with one call per 4 KiB block
([`probes/b_run.py`](probes/b_run.py) `bench`). An image of 64 MiB cannot hold 10,000 such runs.

**Times, on the internal SSD** ([`raw/b-bench-ssd.jsonl`](raw/b-bench-ssd.jsonl)). The Mac was
busy with other agents' work, with a load average of 17 to 19. "Whole scrub" is steps 1 to 4 and
includes the script's own Python.

| Image | Runs found | One call per run: punch | Whole scrub | One call per block: calls, punch | `clonefile` |
|---|---|---|---|---|---|
| 64 MiB, 100 | 101 | 0.7–0.9 ms | 2.9–3.1 ms | 801, 5.8 ms | 0.13–0.22 ms |
| 64 MiB, 1,000 | 1,001 | 6.4–12.8 ms | 11.1–17.6 ms | 8,001, 56 ms | 0.13–0.22 ms |
| 512 MiB, 100 | 104 | 0.7–0.8 ms | 3.7–3.9 ms | 804, 5.9 ms | 0.13–0.22 ms |
| 512 MiB, 1,000 | 1,004 | 6.5–7.7 ms | 14.1–15.6 ms | 8,004, 59 ms | 0.15–0.28 ms |
| 512 MiB, 10,000 | 9,998 | 72–102 ms | 118–147 ms | 80,002, 744 ms | 0.12–0.22 ms |
| 4 GiB, 100 | 132 | 1.0–1.3 ms | 7.2–7.5 ms | 832, 7.5 ms | 0.13–0.22 ms |
| 4 GiB, 1,000 | 1,032 | 8.2–8.3 ms | 19.2–20.5 ms | 8,032, 70 ms | 0.14–0.23 ms |
| 4 GiB, 10,000 | 10,023 | 76–85 ms | 126–134 ms | 80,029, 1,059 ms | 0.12–0.36 ms |

- A punch of a run cost 6 to 13 µs, whatever its length. So the rule of the 1 December Mac probes
  (`2026-12-01-macos-security-and-apfs-live-probes`, on the branch
  `research/macos-security-apfs-probes`) holds on a clone: one call per run. One call per block
  made 6 to 8 times the calls and took 6 to 13 times as long.
- A run longer than 1,024 blocks, which is space never written, is one call in both columns.
- Of the whole scrub at 10,000 runs, 42 to 46 ms is this script reading the bitmaps in Python.
  Opening the image took 0.4 to 1.0 ms, the replay 1.1 to 2.8 ms and the journal's punch 0.2 to
  0.6 ms.
- Flushing the fork to the drive (`F_FULLFSYNC`) took 3.6 to 5.1 ms after a clone alone and 4 to
  15.5 ms after a scrub.
- A scrub is slower when the fork's blocks are in the Mac's page cache. After the whole fork had
  been read, the 132 punches of the 4 GiB image took 64 ms instead of 1 to 13
  ([`raw/b-page-cache.txt`](raw/b-page-cache.txt)). A fork that was just cloned has none.

**Space, on the APFS volume in memory** ([`raw/b-bench-ram-volume.jsonl`](raw/b-bench-ram-volume.jsonl)).
`st_blocks` is what `stat` reports for the file. "Taken from the volume" is the drop in the
volume's free space, read with `statfs` after an `F_FULLFSYNC`.

| Image | `main.raw` `st_blocks`, before and after | `fork.raw` after the clone | `fork.raw` after the scrub | Taken from the volume: clone | Scrub, one call per run | Scrub, one call per block |
|---|---|---|---|---|---|---|
| 64 MiB, 100 | 4,096 KiB | 4,096 KiB | 528 KiB | 0 KiB | 80 KiB | 112 KiB |
| 64 MiB, 1,000 | 38,224 KiB | 38,224 KiB | 4,632 KiB | 0 KiB | 240 KiB | 576 KiB |
| 512 MiB, 100 | 4,144 KiB | 4,144 KiB | 576 KiB | 0 KiB | 80 KiB | 112 KiB |
| 512 MiB, 1,000 | 38,272 KiB | 38,272 KiB | 4,680 KiB | 0 KiB | 244–248 KiB | 580 KiB |
| 512 MiB, 10,000 | 379,600 KiB | 379,600 KiB | 45,768 KiB | 0 KiB | 1,848 KiB | 5,280 KiB |
| 4 GiB, 100 | 4,592 KiB | 4,592 KiB | 1,024 KiB | 0 KiB | 76 KiB | 108 KiB |
| 4 GiB, 1,000 | 38,720 KiB | 38,720 KiB | 5,128 KiB | 0 KiB | 244 KiB | 588 KiB |
| 4 GiB, 10,000 | 380,048 KiB | 380,048 KiB | 46,216 KiB | 0 KiB | 1,812 KiB | 5,228 KiB |

- The clone's cost read between −16 and +4 KiB in every cell, which is what `statfs` shows when
  nothing was taken.
- A scrub frees nothing on the volume, since main still holds every block. At 10,000 runs it
  takes 0.18 KiB of metadata per run. One call per block took 2.9 times as much there.
- `main.raw`'s `st_blocks` did not change in any cell, and its SHA-256 was the same after the five
  clones and four scrubs of each cell.
- After the scrub the fork holds only what its filesystem uses: 45 MiB of 371 MiB in the last
  row. When main later rewrites or discards one of its dead blocks, the fork no longer keeps that
  block alive on the Mac's disk.

### Against keeping the login in a vault (L6)

| | Scrub of the fork's disk (L1, L2) | Login held by the boundary (L6) |
|---|---|---|
| Added to making a fork | 3 to 21 ms for up to 1,000 runs, 118 to 147 ms for 10,000, measured busy and in Python | nothing: the 0.1 to 0.4 ms of `clonefile` is paid either way |
| APFS metadata per fork | 76 KiB to 1.8 MiB | 0 |
| Old versions in freed blocks and in the journal | removed: 0 bytes left | never on any disk |
| A copy in a file that is still there, such as a transcript (L3) | not reached | never on any disk |
| A fork made from memory (L7) | not reached | the program's memory holds a placeholder, which is all the fork copies |
| What Silo must read | the computer's ext4, from outside, by a reader that refuses what it does not know | nothing on the disk |
| A filesystem the reader does not know, or a macOS computer | no scrub | the same as for Linux |
| A main whose agent hides a copy of the token on purpose | not reached: the copy is in a file | main holds no token to copy |

The cost does not decide between the two. The scrub is cheap enough to run on every fork. What
the vault has and the scrub has not is reach: the rows the scrub leaves as "not reached".

## Plan challenges

Each names an entry, one case and what I would put in its place.

1. **`computer-reached-over-ssh`: "What each tool lets a computer reach on your Mac is to find
   out."** For `scp`, `sftp` and `rsync` it is now measured. The case: you run
   `rsync -a main:work/ ~/export/` and an agent in main sends `k`, a link to your home folder
   by its full path, and then `k/.zshenv`. rsync writes `~/.zshenv` and exits with 0 (S1a). I
   would add to the answer: "Files copied out of a computer are named by the computer.
   `rsync -a` from a computer can write outside the folder you copy into, and any of these tools
   can when that folder already holds a link. The copy Silo offers itself reads the computer's
   disk from your Mac and runs nothing in the computer." The entry's line "forwards nothing from
   your Mac" stays true and is about another direction.
2. **`computer-reached-over-ssh`, the terminal.** The 2 December audit's S2 is a password
   prompt the computer writes. T3, T6 and T7 are a second way for a computer to put text of its
   choosing on your terminal: rsync's messages unchanged, and a new line in a refused name with all three clients.
   I would add to the Mac-side checklist of that audit: "Silo runs no transfer client on a
   terminal, and shows what one printed with control characters encoded."
3. **`leaving-silo`: "A user who leaves takes each computer as a standard disk image."** The
   entry does not say where the image comes from. It should say that Silo makes it on the Mac from
   the computer's disk file, and that nothing a leaving user takes is pulled out through a program
   in the computer. The case is the same `rsync -a` as above, run by someone who exports their
   work folder by folder on the day they leave.
4. **`leaving-silo`, what the image holds.** An image made this way holds what the filesystem has
   freed: here both refresh tokens, after the login was removed. For the user's own copy that is
   theirs to keep. For an image handed to someone else, which `login-handling` calls a shared
   computer, the scrub of Probe B is the same operation and costs the same. It also makes the
   file smaller: 45 MiB instead of 371 MiB in the 4 GiB case. I would add: "An image made to
   leave Silo is your computer as it is. An image made to give away is scrubbed like a fork."
5. **`fork-and-sign-in`: "A fork is made without the sign-ins that agent programs keep on the
   disk."** As measured, removing the file leaves both tokens in the fork's image, at the byte
   offsets in the table. The mechanism that keeps the sentence true is now measured and should be
   named in the answer: "Silo replays the journal of the fork's copy, punches every block its
   filesystem marks free, one call per run, and punches the journal." Three conditions belong
   with it, each from a run above:
   - the replay comes first: without it V1 stayed (first fault);
   - the journal is punched, not only replayed: with `data=journal` both tokens stayed in it
     (second fault). The 2 December audit asked for `data=journal` to stay off in Silo's images.
     An agent with root can turn it on, so the scrub should not depend on it;
   - where Silo cannot read the filesystem, the fork may carry the sign-in and Silo says so before
     the fork is made, as the entry already does for a program Silo does not know.
6. **`fork-and-sign-in`, what the scrub is for.** It removes what a filesystem leaves behind by
   accident. It does not remove a copy that an agent in main put in a file, and no scan from
   outside can promise to. The entry should say which of the two it promises, in the words of
   `login-handling`: "by accident".
7. **`logins`: Silo "does two things for logins: a fork or a shared computer does not get the
   login that a program keeps on the disk".** The cost table says this can be kept for Linux
   computers at 3 to 147 ms and under 2 MiB per fork, so cost is no reason to revisit the entry's
   ruling against a vault for subscriptions. It also says where the sentence is not yet kept: a
   macOS computer's disk, a filesystem other than ext4, and a fork made from memory. I would add
   those three as "to find out" in the entry, and keep the vault for what its terms allow, as the
   audit's L6 already says.
8. **`fork-shares-disk-blocks` and `low-disk`, a side effect worth a line.** A fork that is not
   scrubbed keeps every dead block of main alive on the Mac for as long as the fork exists: 326 MiB
   of 371 MiB in the 4 GiB case. A scrubbed fork does not. That is a reason to scrub a fork even
   when no login is involved.

## What was verified and what was not

**Run on this Mac, with what was printed in `raw/`:** every table above. Probe A's 146 cases are
in [`raw/a-results.jsonl`](raw/a-results.jsonl), one line each.

**Not done:**

- **No image here was written by Linux, and `e2fsck` never ran.** The writer is this probe's own.
  Its images are read the same way by the repository's separate reader, which its own notes say
  was checked against e2fsprogs and the kernel, and by this probe's structural check. The scrubbed
  fork was not booted. One run on a Linux machine settles it: make the image with `mke2fs`, change
  it through a mount, and run `e2fsck -fn` on the scrubbed fork.
- **The features `mke2fs` turns on by default were not handled**: `metadata_csum`, `64bit`,
  `flex_bg` and journal checksums. The scrubber refuses them. The steps are the same with them. A
  group whose bitmap was never written (`BLOCK_UNINIT`) needs its own rule. `inline_data` was not
  tried: its bytes sit in the inode table, which no punch of free blocks reaches.
- **A real `ssh` was never in the path.** Banners, the remote command's standard error and
  `ssh`'s own messages were not measured.
- Only the shipped clients were run. GNU rsync 3 from Homebrew was not. Copies from the Mac to a
  computer were not. Names that differ only in case, Unicode forms, extended attributes and
  resource forks were not tried. rsync was not run as root.
- No power was cut. The scrub flushes the replayed blocks with `fsync` before it resets the
  journal, and the order on the drive was not checked.
- The times come from a busy Mac and a Python script. They are an upper bound for a reader
  written in Zig, not its speed.
- A macOS computer's disk, which holds APFS and not ext4, was not looked at.
- A Linux host was not measured. There a fork's disk is a reflink or a qcow2 layer
  (`fork-shares-disk-blocks`), and the punch is another call.

## Running it again

From the repository's root.

```sh
P=research/2026-12-02-ssh-transfer-and-apfs-punch-probes/probes
S=/tmp/silo-wave7d && mkdir -p $S/transfer $S/apfs/vol $S/apfs/ssd

/usr/bin/python3 -B $P/a_run.py $S/transfer        # 146 cases; one JSON line each in $S/transfer/results.jsonl

D=$(hdiutil attach -nomount ram://3145728 | awk '{print $1}')     # 1.5 GiB of memory, no sudo
C=$(diskutil apfs createContainer $D | awk '/Disk from APFS operation/ {print $NF}')
V=$(diskutil apfs addVolume $C APFS silo7d -nomount | awk '/Disk from APFS operation/ {print $NF}')
diskutil mount -mountPoint $S/apfs/vol $V

/usr/bin/python3 -B $P/b_run.py erase $S/apfs/vol
/usr/bin/python3 -B $P/b_run.py faults $S/apfs/vol
for size in 64 512 4096; do for runs in 100 1000 10000; do
  /usr/bin/python3 -B $P/b_run.py bench $S/apfs/vol $size $runs    # exact space
  /usr/bin/python3 -B $P/b_run.py bench $S/apfs/ssd $size $runs    # the SSD's times
done; done

diskutil unmount $S/apfs/vol && hdiutil detach $D && rm -rf $S
```

One step at a time, on any image the writer made:

```sh
/usr/bin/python3 -B $P/b_make.py build main.raw 64 100     # add --data-journal, --clean, --busy or --keep-login
cp -c main.raw fork.raw                                    # clonefile(2)
/usr/bin/python3 -B $P/b_scan.py fork.raw                  # where the tokens are
/usr/bin/python3 -B $P/b_scrub.py fork.raw                 # add --per-block, --no-replay or --keep-journal
/usr/bin/python3 -B $P/b_scan.py fork.raw && /usr/bin/python3 -B $P/b_check.py fork.raw
```

The SSD runs write about 1 GiB in all. The largest file is a sparse 4 GiB image that holds 371 MiB.
