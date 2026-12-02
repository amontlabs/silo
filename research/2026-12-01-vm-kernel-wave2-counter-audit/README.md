# Track 7's fixes attacked again, and the attacks it only sketched, run

An agent's work, 1 December 2026, for polarzero. Track 7 (the branch `audit/vm-kernel-exploits`,
commit `eae8967f8`, folder `research/2026-12-01-vm-kernel-patches-exploit-audit/`) attacked the
libkrun, kernel, gvproxy and matcher code of 30 November as root inside a computer, and wrote fixes.
This second pass does two things:

- it attacks each fix Track 7 wrote, with a test that fails or passes on the fix;
- it runs the attacks Track 7 left untried or only sketched, on real code, and writes and tests a
  fix for each: a forged jbd2 commit, a SYN cut into fragments, a split-tunnel VPN under
  `-sealed`, and the matcher's UDP join, serials and run launches.

The tests ran on polarzero's Mac (macOS 26.5, Apple silicon) and, for everything that needs a Linux
kernel, on the Linux test machine (Ubuntu 26.04, kernel 7.0, KVM). Nothing in `plan/` changed, no
`2026-11-*` folder changed, and nothing was sent upstream. Scratch copies were deleted after.

## The answers

- **Root in the computer can make the jbd2 tap record file changes that never happened, and hide
  ones that did, with no gap.** On a real Linux kernel, one transaction written by root at the
  journal's head, with the next sequence number and every checksum right, made the tap of
  2026-11-29 record `delete /important.txt` and `create /backdoor.sh`. Neither happened: the disk
  still holds `important.txt` and no `backdoor.sh`. The kernel's own transaction with that number,
  which created `/secret-dir/exfil.txt`, was then dropped by the tap without a gap. A directory
  block rewritten in place, outside the journal, renamed `docs/a.txt` to `docs/z.txt` on disk with no
  fact at all. Two checks in the tap turn each attack into a gap, and give no false gap on an honest
  run of 4,281 writes.
- **`CONFIG_BLK_DEV_WRITE_MOUNTED=n` alone does not stop it on Silo's disk layout.** Silo boots its
  root filesystem from `/dev/vda1`. With the option on, Linux 7.0 refuses writes to `/dev/vda1` but
  accepts the same bytes written through `/dev/vda` or a loop device over it. With the filesystem on
  the whole disk, the option refuses both. Today the plan does not set the option at all.
- **Track 7's fixes:** the libkrun read-back fix holds today, and a bounce buffer holds in more
  cases at no extra cost. The UDP bound holds, and pings and DNS queries go around it (600 and
  1,000 host sockets). The matcher's bounded write account is bypassed by a new file, and blames an
  honest writeback. Track 7's relay fix, built and extended, stops the fragmented SYN.
- **The sketched attacks, now run:** gvproxy reassembles a SYN cut after 8 bytes of TCP header and
  asks Silo's hand-off to dial it, while the relay writes no line. Binding sockets to the default
  route's interface keeps them off a VPN's routes, shown on this Mac's own `utun0` route. The
  matcher joins UDP by source port, refuses reused serials, and starts a run only with a value the
  helper put in its launch. All 12 synthetic runs give the verdict the rules expect.
- No way out of the computer onto the Mac was found, here as in Track 7.

## Severity

The scale is Track 7's. Critical means a way out of the computer onto the Mac. High means a property
of the plan fails for root in the computer, or the Mac as a whole is harmed by any process in it.
"Shown" means a test ran and printed it.

| # | Severity | Where | Finding | Evidence |
|---|---|---|---|---|
| W1 | High | jbd2 tap | A transaction root writes at the journal's head becomes facts; the kernel's own transaction with that number is dropped with no gap | Shown on Linux 7.0, fix shown |
| W2 | High | jbd2 tap | A directory or inode block rewritten in place changes the files on disk with no fact | Shown on Linux 7.0, fix shown |
| W3 | High | kernel, disk layout | With root in a partition, `/dev/vda` and loop devices over it stay writable under `CONFIG_BLK_DEV_WRITE_MOUNTED=n` | Shown on Linux 7.0 |
| W4 | High | matcher, Track 7's fix | A raw write into a file A created is put down to A; A's honest writeback after a raw write is called a write with no report | Shown, fix shown |
| W5 | High | gvproxy, Track 7's fix | Pings and DNS queries hold host sockets outside the UDP bound: 600 sockets for 600 pings, 1,000 for 500 queries | Shown, fix shown |
| W6 | High | boundary relay | A SYN cut after 8 or 16 bytes of TCP header leaves no line while gvproxy asks the hand-off to dial it (Track 7's finding 6, now run) | Shown, fix shown |
| W7 | High | gvproxy `-sealed` | A VPN's routes carry the computer's traffic (Track 7's finding 2, now run on a real route) | Shown, fix shown |
| W8 | Medium | gvproxy | The UDP bound is per gvproxy, so per computer: 16 computers can take the Mac's 16,384 ports | In code |
| W9 | Medium | libkrun, Track 7's fix | The read-back gives the hook another writer's bytes when the image has a second writer: 45 of 300 | Shown; no second writer exists today |
| W10 | Low | matcher | overlayfs copy-up writes a file's data with no write report: Docker leaves facts `unattributed: no report` | Shown (inotify on Linux 7.0, matcher), fix shown |
| W11 | Low | boundary relay | An IPv6 SYN gets a line though gvproxy never dials IPv6 | Shown |
| W12 | Low | jbd2 tap | An `unowned` fact names at most 16 ranges of blocks; the others reach the matcher as nothing | In code |

## Track 7's fixes, attacked

### libkrun `0003`: reading the written bytes back from the disk

Track 7's fix gives the write hook the bytes read back from the disk image after the write, in
pieces of at most 1 MiB, instead of reading the guest's buffers a second time. The brief asked
whether a second guest write to the same sectors, landing between the write and the read-back,
could make the hook see write 2's bytes at write 1's offset.

It cannot today. libkrun's virtio-blk device has one queue, served by one worker thread
(`process_virtio_queues` in `worker.rs`). Only reads go to a pool of threads, and every write takes
the image's lock for writing (`write_vectored_at_volatile` in `file_traits.rs`). Between the write
and the read-back nothing else writes the image. imago's `read` never returns short, so no stale
bytes of an earlier request reach the hook either.

It would break the day the image has a second writer: a second queue served in parallel, or host
code that writes the image. The other choice is a bounce buffer: copy each piece once from guest
memory into a buffer of the host, write the disk from that buffer, and hand the hook the same
buffer (`poc/libkrun/fix-bounce-buffer.diff`). Three tests (`poc/libkrun/wave2_poc.rs`) each state
one property of the hook's bytes, and run on the series as written, with Track 7's fix, and with the
bounce buffer:

```
######## variant f99deeb4   (the 15 patches as written)
W2 aliasing: 67108864 bytes reported for a 64 MiB request, largest piece 67108864 bytes
W2 double fetch: 291 of 300 writes gave the hook bytes that are not on the disk
W2 second writer: 0 of 300 writes gave the hook bytes another write put there
test result: FAILED. 19 passed; 2 failed
######## variant readback   (+ Track 7's fix-report-written.diff)
W2 aliasing: 67108864 bytes reported for a 64 MiB request, largest piece 1048576 bytes
W2 double fetch: 0 of 300 writes gave the hook bytes that are not on the disk
W2 second writer: 45 of 300 writes gave the hook bytes another write put there
test result: FAILED. 20 passed; 1 failed
######## variant bounce     (+ fix-bounce-buffer.diff)
W2 aliasing: 67108864 bytes reported for a 64 MiB request, largest piece 1048576 bytes
W2 double fetch: 0 of 300 writes gave the hook bytes that are not on the disk
W2 second writer: 0 of 300 writes gave the hook bytes another write put there
test result: ok. 21 passed; 0 failed
```

The 21 tests are the series' 18 of `block::worker` and these 3. The bounce buffer costs one copy,
as the read-back does, and saves a read of the disk per piece. It changes one promise of the hook:
when a write fails after some pieces landed, the hook has been told of those pieces, which is what
the disk holds. **Verdict: Track 7's fix is correct for libkrun as it is; ship the bounce buffer
instead.**

### gvproxy: the UDP bound and the resolver `-sealed` requires

Track 7's diff drops a new UDP flow past 1,024 live ones, and makes `-sealed` refuse to start
without `-dns-upstream`. No test drove the bound. `poc/gvproxy/forwarder_wave2_test.go` drives
gvproxy's own forwarders through a gVisor stack built as gvproxy builds it. The computer sends to
the host's address, which gvproxy's NAT turns into 127.0.0.2; macOS drops that on `lo0`, so no
packet leaves the Mac and nothing answers. `dns_wave2_test.go` sends queries to gvproxy's DNS
server with an upstream that never answers.

```
######## t7   (the 14 patches + Track 7's diff)
W2 udp: 1100 guest flows -> +1024 host fds, +2048 goroutines
W2 icmp: 600 unanswered pings -> +600 host fds, +299 goroutines, each held 5 s
W2 dns: 500 queries to an upstream that never answers -> +1000 host fds, +2000 goroutines
######## w2   (+ fix-bound-pings-and-dns.diff)
W2 udp: 1100 guest flows -> +1024 host fds, +2048 goroutines
W2 icmp: 600 unanswered pings -> +64 host fds, +64 goroutines, each held 5 s
W2 dns: 500 queries to an upstream that never answers -> +256 host fds, +512 goroutines
```

- **The UDP bound holds** at 1,024 (1,100 without it).
- **Pings go around it.** Each ping gets a goroutine and a host ICMP socket until its reply or 5 s.
- **DNS queries go around it.** The DNS library serves every datagram in a goroutine of its own, and
  Go's resolver opens a host socket for each query it sends to the upstream, A and AAAA apart: two
  per query. Track 7's resolver fix sends every name to the upstream, so every query of a flood
  holds sockets for the resolver's whole timeout. Root is not needed for either.
- The fix bounds pings in flight at 64 and lookups at 128 (a query past it is answered SERVFAIL).
  The packages' own tests pass with all four gvproxy diffs (`poc/gvproxy/results-suites.txt`).
- **The bound is per computer (W8).** Each computer has its own gvproxy, so 16 computers hold
  16 × 1,024 host ports, every ephemeral port of a Mac. The bound belongs to the Mac: the helper
  should give each gvproxy its share of one budget.
- Tried and not a bypass: mDNS (`224.0.0.251`, `ff02::fb`), SSDP (`239.255.255.250`), LLMNR and
  every broadcast address are in `private` or `host-networks`, and the UDP forwarder applies the
  deny list before it opens a socket (`outbound_wave2_test.go`, eight addresses). IPv6 never
  reaches a forwarder: gvproxy's stack registers IPv4 only, and gVisor's IPv6 package is not even
  vendored. DNS over TCP to the gateway goes through the same handler and the same upstream.
  DNS over TLS or HTTPS to a public resolver is public traffic, which `-sealed` allows; it answers
  public names only. A VPN's own resolver at a public address the VPN routes is reachable until
  W7 is fixed.

**Verdict: both of Track 7's gvproxy fixes hold for what they cover; add the ping and lookup
bounds, and a budget per Mac.**

### The matcher: the bounded write account

Track 7's fix lets a write report account for its file's content changes up to the first commit
from its transaction on that holds a `write` fact. The tap gives a `write` fact only for blocks
written in place. A new file's data lands as a `change` of size and blocks, so for a new file the
first `write` fact can be someone else's. Two synthetic runs show it (`poc/matcher/results.txt`):

```
== M2 A creates and writes new.bin (its data lands as a change of blocks, no write fact); much later B writes its block through /dev/vda
  t7   c10 create attributed (unverified) A | c11 change attributed (unverified) A | c50 write attributed (unverified) A
  w2   c10 create attributed (unverified) A | c11 change attributed (unverified) A | c50 write attributed (unverified) B
== M3 A writes notes.txt in place; before its writeback, B writes another of its blocks through /dev/vda
  t7   c11 write attributed (unverified) A | c16 write unattributed: no report while the kernel count had no gap
  w2   c11 write attributed (unverified) B | c16 write attributed (unverified) A
```

In M3, B's raw write lands first, Track 7's rule takes it as A's data, and A's own writeback five
commits later is called a write with no report. The fix (`poc/matcher/fix-matcher-w2.diff`, on top
of Track 7's):

- the tap's `write` facts carry their block ranges (`poc/jbd2/tap-write-ranges.diff`, shown on a
  real replay: `"ranges":[[33282,1]]`);
- a `write` fact whose blocks a raw write report covers is that report's, as `unowned` blocks
  already are;
- a write report accounts up to the first commit that lands its data: a `write` fact that is not
  wholly a raw write's, or a change of blocks.

Tried and not a bypass: a hard link (keys are inodes, M7), `rename` over a file another run has
open (the open file keeps its own inode and generation), `splice`, `sendfile` and
`copy_file_range` (each calls `fsnotify_modify`, which writes the report). `mmap` is in "Plan
challenges": what it opens is not a matcher bug.

### The helper, the console, the KASLR seed

Not attacked again: Track 7 showed each on its own test or build, and nothing in this pass
touches them.

## The jbd2 tap against root (Track 7's untried attack)

### How it was run

No Mac computer was booted. The tap's own code was run on a real kernel's writes instead:

1. `poc/jbd2/run-linux.sh` builds a GPT disk with ext4 in partition 1 (16 MiB journal, checksums
   v3, `commit=5`), as Silo's computers boot from `/dev/vda1`. It mounts the partition on the Linux
   test machine through `dm-log-writes`, which records every write the kernel makes, in order, with
   its bytes. Root then attacks from the same machine.
2. `poc/jbd2/attack.py` is the attacker. It reads the mounted filesystem through its partition
   (a read-only open) and writes through the whole disk at the partition's offset, as root in a
   computer can through `/dev/vda`.
3. `poc/jbd2/replay.rs` hands the recorded writes, in order, to the tap of 2026-11-29 unchanged:
   the hook before each write, the write, then its bytes, as libkrun's block worker does.
   `krun_stub.rs` stands for libkrun's two hook types. The replayed disk ends byte for byte equal
   to the real one (`cmp`).

### A forged commit (W1)

The scenario: append to `/other/c.txt`; root writes a forged transaction; then real work creates
`/secret-dir/exfil.txt`; then two more appends to `c.txt`. With `FILL=1`, empty files are created
first so that the victim, the hidden work and `c.txt` sit in different blocks of 16 inodes, as an
attacker who is root chooses its places.

```
forged transaction 6 at journal blocks [18, 19, 20, 21, 22]: /important.txt (inode 13) deleted, /backdoor.sh (inode 8192) created
```

The tap's facts, in full (`poc/jbd2/results.txt`, the `FILL=1` run):

```
{"c":5,"op":"change","ino":18,...,"what":"size,mtime","path":"/other/c.txt"}
{"c":6,"op":"create","ino":8192,...,"mode":"755","path":"/backdoor.sh"}
{"c":6,"op":"delete","ino":13,...,"path":"/important.txt"}
{"c":7,"op":"change","ino":18,...,"path":"/other/c.txt"}
{"c":8,"op":"unowned","blocks":2,"ranges":[[8616,1],[33792,1]]}
{"c":9,"op":"change","ino":18,...,"path":"/other/c.txt"}
tap stats: {"rejected_commit_blocks":1,...,"gaps":0,"stale":false,...}
```

What the disk holds at the end, read by `debugfs`, and `e2fsck -fn` clean:

```
/ important.txt inode=13
/ secret-dir inode=33
/secret-dir exfil.txt inode=34
/docs z.txt inode=17
```

- `create /backdoor.sh` and `delete /important.txt` describe changes ext4 never made.
- The kernel's transaction 6, which created `secret-dir` and `exfil.txt`, reached the tap after
  the forged one with the same number. The tap counted its commit block as rejected and wrote no
  gap. The only trace of it is two `unowned` blocks with no name: `secret-dir`'s directory block and
  `exfil.txt`'s data. A change of names or modes only (a `chmod u+s`, a `rename`) would leave none.
- The tap stayed in step. It looks for the next sequence number wherever that transaction's first
  block arrived, not only where the forged transaction ended (`proc.rs`, `commit`).
- Without `FILL`, the kernel gave `secret-dir` the inode next to `c.txt`'s. The next append relogged
  that block, the tap met a directory whose block it never saw, and wrote a gap two commits after
  the forged facts. The matcher's gap window is one commit either side, so it still read the forged
  facts as hidden changes. Whether the tap ever notices is luck.
- The journal's checksum seed is the journal's UUID, which root reads from the journal's
  superblock. The 2026-11-29 README says checksums cannot catch this; this run shows what follows.

### A rename outside the journal (W2)

After a checkpoint (`fsfreeze -f; fsfreeze -u`), root rewrites `/docs`'s directory block at its
home location, with its ext4 checksum right. After `drop_caches` the kernel lists `/docs` as
`z.txt`. The tap counts the write as a metadata write, expected from a checkpoint, and writes no
fact. Its listing still says `/docs/a.txt`.

### Two checks in the tap

`poc/jbd2/tap-detect.diff` adds, on the tap's thread, in order with the journal's blocks:

- **T1:** a block carrying jbd2's magic and a sequence the tap already applied is a gap. jbd2 writes
  each transaction once and escapes data that starts with its magic, so it never writes one.
- **T2:** the hook also asks for the bytes of writes to blocks the tap reads (inode tables, and the
  directory and extent-tree blocks of live inodes). Outside the journal, ext4 writes such a block
  only to checkpoint it, with the bytes of the last commit that logged it. Other bytes are a gap.
  The superblock is left out (ext4 writes it directly at mount and unmount), and so is a block of
  unused inodes written as zeros (ext4's lazy initialisation).

```
                      tap as written                  with tap-detect.diff
forged commit         0 gaps, forged facts recorded   gap at c=7: journal-rewritten: a block of transaction 6 at journal block 19 ...
rename in place       0 gaps, no fact                 gap at c=8: metadata-written-outside-journal: block 8614 ...
honest, 4,281 writes  0 gaps                          0 gaps, 607 checkpoint writes of metadata compared
```

The honest run made 3,000 files, two checkpoints, a rename, a `chmod`, a truncate, deletes, a write
in place with its writeback, a `mkdir` and `rmdir` and an `rm -rf`. A gap is what the decision
wants from a tap that lost the truth: the checkpoint comparison then writes what changed. Both
checks catch root writing the disk; they do not stop it.

### Does `CONFIG_BLK_DEV_WRITE_MOUNTED=n` suffice? (W3)

`poc/writemounted/run-vm.sh` boots Linux 7.0 under QEMU with `bdev_allow_write_mounted=0` (what
the option sets), then `=1`, on two disks: one with ext4 in partition 1, one with ext4 on the whole
disk. The guest mounts both and writes 4 KiB each way:

```
######## boot with: [bdev_allow_write_mounted=0]
WRITE /dev/vda1 @block 100: REFUSED (dd: can't open '/dev/vda1': Device or resource busy)
WRITE /dev/vda @block 2148: ALLOWED
WRITE /dev/vdb @block 100: REFUSED (dd: can't open '/dev/vdb': Device or resource busy)
LOOP over /dev/vda at vda1 offset: ALLOWED
WRITE /dev/loop0 @block 100: ALLOWED
LOOP over /dev/vdb: set up (ro=1)
WRITE /dev/loop1 @block 100: REFUSED (0+0 records out)
== umount /dev/vda1
WRITE /dev/vda1 @block 100: ALLOWED
```

- With root in a partition, the option refuses `/dev/vda1` and nothing else. The whole disk and a
  loop device over it write the same bytes. The kernel blocks writes per block device, and a
  partition and its disk are two.
- With ext4 on the whole disk, it refuses the write, and a loop device over the disk can only be
  read.
- An unmounted filesystem is writable. Root could unmount the root filesystem only by stopping
  every process and moving to another root, which ends every run in the computer.

So the option plus a whole-disk root filesystem takes away root's way to write the journal and the
metadata, and with it W1, W2, Track 7's finding 1 (it needs an `O_DIRECT` write to the journal) and
the raw writes of findings 4 and 26. The tap's two checks stay, for a kernel bug. Silo's kernel
comes from outside the disk and needs no `/boot` or EFI partition, so its image can be partition 1
alone.

## A SYN in fragments (Track 7's finding 6, run)

`poc/relay/frag_wave2_test.go` sends a SYN through gvproxy's stack and its TCP forwarder, whole or
cut into IPv4 fragments. The forwarder's hand-off, which Silo's boundary receives, records what it
is asked to dial and refuses, so nothing is dialed. The same frames go to the relay's own `look()`
(`relay_wave2.rs`, appended to a copy of `boundary.rs`):

```
gvproxy                                                                  relay as written               with fix-relay-drop-unreadable.diff
C1 whole SYN: hand-off asked to dial 203.0.113.7:443 from ...:40001      1 line, 1 of 1 frames on       1 line, 1 of 1 frames on
C2 first fragment holds 8 bytes of TCP header: asked to dial ...:40002   0 lines, 2 of 2 frames on      0 lines, 0 of 2 frames on
C3 first fragment holds 16 bytes: asked to dial ...:40003                0 lines, 2 of 2 frames on      0 lines, 0 of 2 frames on
C4 the 8-byte cut, last fragment first: asked to dial ...:40004          0 lines, 2 of 2 frames on      0 lines, 0 of 2 frames on
C5 two fragments that overlap: gvproxy dials nothing                     0 lines, 2 of 2 frames on      0 lines, 0 of 2 frames on
C6 IPv6 SYN behind a Destination Options header: gvproxy dials nothing   0 lines, 1 of 1 frames on      0 lines, 0 of 1 frames on
C7 IPv6 SYN: gvproxy dials nothing                                       1 line, 1 of 1 frames on       1 line, 1 of 1 frames on
```

- C2 to C4 are the attack: gVisor reassembles the SYN and gvproxy asks to dial it, while the relay
  writes nothing. The kernel's `egress` report skips the same packets (Track 7 read it).
- gVisor refuses overlapping fragments (C5), and gvproxy's stack drops IPv6 (C6, C7).
- The relay writes a line for C7, a connection that never happens (W11).

Two fixes, compared:

- **Drop at the relay** what it cannot read whole: any IPv4 fragment, IPv6 with an extension
  header, a TCP or UDP header cut short, a frame shorter than its IP length, and other ethertypes
  than IPv4, IPv6 and ARP. The attack never reaches gvproxy, and the relay and the kernel's report
  agree. A computer's own traffic needs no fragments at the MTU Silo sets (Track 7). This is
  Track 7's diff, built, extended to IPv6 and lengths, and tested.
- **Take TCP facts at the hand-off.** The hand-off already receives every TCP connection after
  reassembly, with the computer's source address and port (the log lines above). Its facts cannot
  disagree with what was dialed, whatever the relay parses. No gvproxy change is needed.

Ship both: the hand-off as the source of TCP facts, and the relay's drop so that a fact and its
kernel report can be joined. UDP needs no such care: an IPv4 first fragment carries at least
8 bytes, the whole UDP header.

## `-sealed` and a split-tunnel VPN (Track 7's finding 2, run)

This Mac has two IPv4 routes through `utun` interfaces, and its default route leaves by `en10`.
`poc/sealed/egress/` asks the routing table with `RTM_GET` (as `route get` does) and binds sockets
with `IP_BOUND_IF`. Its tests only connect UDP sockets, which chooses a route and a source address
and sends nothing; they print interface names only:

```
W2 egress: default route by RTM_GET: en10 (tunnel=false); route -n get default: en10
W2 egress: an address routed by utun0: unbound -> source from utun0; bound to en10 -> source from en10 (connect error: <nil>)
W2 egress: CheckRoute refuses it: the address would leave by utun0, not by the default route's en10
W2 egress: net.Dialer{Control: false} to an address routed by utun0 -> source from utun0
W2 egress: net.Dialer{Control: true} to an address routed by utun0 -> source from en10
W2 egress: default route by utun9 -> dial: dial udp4 192.0.2.1:9: the default route leaves by a tunnel: utun9; ...
W2 egress: to 127.0.0.1 unbound -> source from lo0; bound to en10 -> source from lo0 (connect error: <nil>)
BenchmarkW2RouteInterface-16    	    2000	     11688 ns/op
```

- **Unbound, a socket to an address the VPN routes leaves by the VPN.** This is finding 2 on a real
  route.
- **`BindToDefault`** (a `net.Dialer` Control function) binds each socket to the default route's
  interface, `IP_BOUND_IF` or `IPV6_BOUND_IF`, looked up at each dial. The kernel then sends every
  packet of the socket by that interface. When the default route itself is a tunnel (a full-tunnel
  VPN), it refuses to dial.
- **`CheckRoute`** asks the table for one destination and refuses it unless it leaves by the
  default route's interface. It costs 12 µs. It is for sends that take no socket option: gvproxy's
  unprivileged ICMP sockets. It is a check at one moment; a route added after it is not seen. Binding
  is enforced on every packet, so it is the main way.
- Binding does not reach what the Mac delivers to itself (the last line): `127.0.0.1` and the Mac's
  own addresses go by `lo0` whatever the binding. The deny list's `private` and `host` stay needed.
- A tunnel is recognised as point to point, or by name (`utun`, `ipsec`, `ppp`, `gpd` for
  GlobalProtect, `tun`, `tap`).

`poc/sealed/fix-gvproxy-sealed-default-route.diff` wires it into gvproxy: `-sealed` and `-closed`
set `EgressDefaultRouteOnly`, the UDP forwarder and the TCP forwarder (when it dials itself) dial
with `BindToDefault`, and a ping is refused unless `CheckRoute` passes. The packages' tests pass,
and it builds for Linux, where the check lets everything through. With the hand-off, Silo's boundary
dials TCP, and it must bind its sockets the same way. A real flow through the patched gvproxy to the
VPN-routed address was not sent: it would have put a packet on the owner's network.

## The matcher (Track 7's findings 5, 10 and 15, and Wave 2F's)

All in `poc/matcher/poc_matcher_w2.py`, against the matcher as written (orig), with Track 7's fix
(t7) and with `fix-matcher-w2.diff` (w2). The first fork records launch run A (serial 100) and run B
(serial 200):

```
== M1 (Track 7's P1) A wrote notes.txt once; much later B writes its block through /dev/vda
  orig c50 write A | t7 c50 unattributed: no report | w2 c50 write B
== M6 B's chmod copies a 100 KB file up in overlayfs: a create report and a setattr, no write report
  orig, t7 c21 change unattributed: no report | w2 c21 change B
== M8 (Track 7's P2) A connect()s UDP to 1.1.1.1:53; later a process of B sendto()s it from an unconnected socket
  orig, t7 A | w2 B
== M9 the same from a Docker container of B
  orig, t7 A | w2 B
== M10 (Track 7's P3) the 32-bit serial wraps: a process of B gets serial 100, A's launch's, and writes
  orig, t7 c60 A | w2 c10 A, c60 unattributed: process serial reused
== M11 (Track 7's P4) a process of B execs '/bin/true /tmp/silo-run A' and writes
  orig, t7 A | w2 B
== M12 a process of B reads A's launch from /proc/500/cmdline and execs it again, value included
  orig, t7 A | w2 B
```

(Shortened here; every line of every case is in `poc/matcher/results.txt`. M4, Track 7's honest
append, and M7, a hard link, are A and B in w2 as expected.)

- **UDP is joined by source port.** The kernel reports each UDP socket's first send to a
  destination, as it reports a TCP SYN: source port, destination, port, network namespace (a new
  record kind, `udp_send`). The matcher joins the device's report to it by (source port,
  destination, port), and through Docker's translation by the original source port the `egress`
  record already carries. A `connect` report names no source port and joins nothing any more. The
  kernel side is not written: the place is `udp_sendmsg()`, after the source port is bound, once
  per socket and destination, deduplicated like the `egress` record's UDP slots.
- **Serials.** A second fork record with a serial already given makes that serial name no one
  process from that record's time on; serial 0 names none. That answers both a wrapped counter and
  a forged record. Track 7's kernel diff (64 bits, 0 past 2^32 - 1) makes reuse impossible; this
  makes the matcher safe without it.
- **Run launches.** The helper puts a fresh 128-bit value in each launch
  (`/usr/local/bin/silo-run --token VALUE NAME …`) and writes `runs.json` (run name to value) outside
  the computer. The first exec report that carries a run's value starts it. Any other exec naming
  `silo-run` is listed as a forged launch and starts nothing. The report is written at exec, before
  the program runs, so a process that reads the value later from `/proc/PID/cmdline` can only write
  a later report (M12).
- **overlayfs copy-up (W10).** On Linux 7.0, a `chmod` that copies up a 100 KB file sends
  `CREATE` and `ATTRIB` on the upper file and no `MODIFY`, so the ring's write report, which hangs on
  `fsnotify_modify()`, never comes (inotify on the upper directory, on the Linux test machine). The
  fix lets a file's creator account for its content up to the commit that lands it, the same rule
  as a write's. Without it, a Docker build step that changes a lower layer's file without writing it
  (a `chmod`, a `chown`) leaves a fact `unattributed: no report`, which the plan's benchmark check
  forbids.

## Fixes to make before `computers-linux-main-on-a-mac` ships

Track 7's list, with this pass's results, in order of what they protect:

1. **Root filesystem on the whole disk, and `CONFIG_BLK_DEV_WRITE_MOUNTED=n`.** Takes away raw
   writes to the mounted filesystem: W1, W2, W3, and Track 7's findings 1, 4 (raw part) and 26
   (`BLKZEROOUT` and `BLKDISCARD` need the device open for writing). Tested on Linux 7.0; Silo's
   image not yet converted.
2. **The tap's two checks** (`poc/jbd2/tap-detect.diff`): a gap on a rewritten journal block, and
   on metadata written outside the journal with other bytes. Tested: both attacks give a gap,
   an honest run none.
3. **libkrun `0003` with a bounce buffer** (`poc/libkrun/fix-bounce-buffer.diff`) instead of Track
   7's read-back. Fixes findings 1 and 7, and W9. Tested, 21 of 21.
4. **gvproxy: bounds on what one computer holds on the Mac**: Track 7's UDP bound, plus pings (64)
   and DNS lookups (128) (`poc/gvproxy/fix-bound-pings-and-dns.diff`), all as shares of one budget
   per Mac, and the TCP relays and hand-off buffers Track 7 listed. Fixes finding 3, W5, W8. The UDP,
   ping and DNS bounds tested; the budget per Mac and TCP not written.
5. **`-sealed` leaves by the default route only** (`poc/sealed/`): binding, refusal when the default
   route is a tunnel, and the route check for pings. Fixes finding 2, W7. Tested on this Mac's own
   VPN route; Silo's boundary must bind its TCP sockets the same way.
6. **`-sealed` requires a resolver** (Track 7's diff). Holds as tested by Track 7.
7. **Connection facts after reassembly**: the hand-off writes TCP's facts; the relay drops what it
   cannot read whole (`poc/relay/fix-relay-drop-unreadable.diff`). Fixes finding 6, W6, W11. The
   relay's drop tested; the hand-off's facts need only Silo's boundary to write them.
8. **Matcher, before its Zig port** (`poc/matcher/fix-matcher-w2.diff`, with
   `poc/jbd2/tap-write-ranges.diff` for the tap): raw writes matched to `write` facts by block, the
   landing rule for writes and new files, UDP by source port, serial reuse, run values. Fixes
   findings 4, 5, 10, 15, W4, W10. Tested on 12 synthetic runs; the kernel's `udp_send` record and
   the helper's run values are not written.
9. **Kernel: 64-bit serials** (Track 7's diff). Not built.
10. Track 7's items 7 to 10 (KASLR seed, the helper's spawn, budgets for what a computer makes the Mac
    write, the half-closed vsock timeout), as Track 7 left them. Add one: the tap's `unowned` facts
    must name every range (W12).

## Plan challenges

- **`PRODUCT.md` says an agent inside "cannot inspect, silence or forge what Silo sees" because the
  virtual disk journal is read outside the computer.** The reader is outside; the journal's bytes
  are written from inside. The case: one transaction written by root through `/dev/vda` made the
  tap record `delete /important.txt` and `create /backdoor.sh`, and drop the kernel's real
  transaction with no gap (W1). What I would write: "the journal is read outside the computer;
  root inside has no way to write it except through the kernel, and a journal that does not follow
  jbd2's own order is a gap". That holds with fixes 1 and 2.
- **`processes-from-inside-linux` says raw block writes are "caught by the outside virtio-blk write
  hook rather than `CONFIG_BLK_DEV_WRITE_MOUNTED=n`".** The hook sees every raw write, but the tap
  cannot tell root's journal or metadata blocks from jbd2's (W1, W2). The case: a rename by a
  directory block rewritten in place leaves no fact. What I would put in its place: set the option,
  and boot from a filesystem on the whole disk, since the option leaves `/dev/vda` writable when the
  root is `/dev/vda1` (W3, shown). `computer-image` should then keep partition 1 alone as the
  computer's disk.
- **`file-changes-from-outside` trusts every commit whose checksums hold.** The checksum seed is
  readable by root, so checksums prove nothing about who wrote a commit. What I would add: "a
  journal block of a transaction already applied, or a metadata block written outside the journal
  with bytes no commit gave it, is a gap". This replaces Track 7's proposed order check, which a
  forged transaction written in jbd2's order passes.
- **`matching-reports-to-facts`' hostile test suite lists "raw `/dev/vda` (free, file and metadata
  blocks)"** but no expected outcome for metadata blocks. Today the outcome is nothing. It should
  be a gap. The same decision's benchmark check ("zero facts `unattributed: no report`") fails on
  Docker without the creator rule (W10).
- **`matching-reports-to-facts`: Track 7 proposed "the first commit … that writes the file's data"
  for a write's account.** The case M3: a raw write landing first takes that commit, and A's own
  writeback is then flagged. What I would write: "…the first commit that lands the file's data and
  is not wholly a raw write the kernel reported".
- **Attribution assumes a process acts for itself.** `matching-reports-to-facts` lists `ptrace` in
  its hostile suite. The case it should name: root in run B attaches to a process of run A (or
  writes its memory with `process_vm_writev` or `/proc/PID/mem`) and makes it write. Every report
  then names A, rightly by the rules. Also, B can write a page of A's shared mapping that is already
  dirty, which takes no fault and makes no report, so the bytes land at A's writeback. What I would
  add: the kernel reports `ptrace` attach and remote memory writes, and the matcher calls a
  process's later facts unverified for the run that touched it. Not tested here.
- **`device-out-of-reach` and `nothing-inside-reaches-the-stack`:** Track 7's wording stands ("an
  open network leaves the Mac only through the interface of its default route"). This pass adds that
  binding does not cover the Mac's own addresses and loopback, so the deny list's `private` and
  `host` must stay with it.
- **The UDP bound is a budget per Mac, not per computer** (W8). `nothing-inside-reaches-the-stack`
  or the engine's network decision should say what one computer may hold of the Mac's ports and
  sockets, as shares of the Mac's.

## What was verified and what was not

**Run on this Mac (macOS 26.5, Apple silicon), 1 December 2026,** in scratch folders deleted after:

- libkrun at `715c1c98` with the 15 patches: three tests, on the series, with Track 7's fix and with
  the bounce buffer, with the series' 18 tests of `block::worker` (`poc/libkrun/results.txt`).
- gvisor-tap-vsock at `3711fba6` with PR #750 and the 14 patches: the bound tests on three variants,
  the deny list's local addresses, the fragmented SYN, and the packages' own tests with every diff
  (`poc/gvproxy/`, `poc/relay/results.txt`).
- The relay's `look()` from `boundary.rs`, as written and fixed, on the same frames.
- The egress package on this Mac's own routes, connecting UDP sockets only.
- The matcher, as written, with Track 7's fix and with this pass's, on 12 synthetic runs.

**Run on the Linux test machine (Ubuntu 26.04, kernel 7.0.0-43, x86_64),** in a scratch folder
deleted after; QEMU and its libraries were unpacked from Ubuntu's packages, not installed:

- The jbd2 attacks on a real kernel's ext4, recorded with `dm-log-writes` and replayed through the
  tap as written, with `tap-detect.diff` and with `tap-write-ranges.diff`: two attack runs, a run
  with the rename only, an honest run (`poc/jbd2/results.txt`).
- `CONFIG_BLK_DEV_WRITE_MOUNTED`'s boot parameter, both ways, under QEMU with KVM.
- overlayfs copy-up's events, with inotify on the upper directory.

**Not done:**

- **No Mac computer was booted.** The tap ran on an x86_64 Linux kernel's writes, replayed; libkrun
  was not in that path. Silo's 6.12 arm64 kernel and its ring were not run.
- **Nothing was attacked inside a computer through libkrun.** The forged transaction was written by
  root on the Linux host, through the same kind of whole-disk alias.
- **The kernel parts are not written or built:** the `udp_send` record, 64-bit serials, `ptrace`
  reports. The helper's run values are not written.
- **No exhaustion was run** on this Mac: the tests stop at 1,100 flows, 600 pings and 500 queries.
- **No packet left this Mac** for the `-sealed` tests: the routes were read and UDP sockets
  connected, nothing sent through the patched gvproxy.
- **The ring v2 patch's hooks for copy-up** were judged from inotify on Ubuntu's 7.0 kernel, which
  calls the same `fsnotify_modify()`; the Silo kernel was not run.
- **Track 7's KASLR, console and helper fixes** were not tested again.

## The folder

| Path | Holds |
|---|---|
| `poc/jbd2/` | `run-linux.sh` (records a real kernel's writes with `dm-log-writes`), `attack.py` (the forger and the in-place rename), `replay.rs` and `krun_stub.rs` (the tap of 2026-11-29 on those writes), `tap-detect.diff`, `tap-write-ranges.diff`, `results.txt`, `results-write-ranges.txt` |
| `poc/writemounted/` | `run-vm.sh` (Linux 7.0 under QEMU, both values of the option), `results.txt` |
| `poc/libkrun/` | `wave2_poc.rs` (appended to `worker.rs`), `fix-bounce-buffer.diff`, `results.txt` |
| `poc/gvproxy/` | three test files, each copied into the package its name gives; `fix-bound-pings-and-dns.diff`; `results-wave2.txt`, `results-suites.txt` |
| `poc/relay/` | `frag_wave2_test.go` (into `pkg/services/forwarder`), `relay_wave2.rs` (appended to a copy of `boundary.rs`), `frames.hex`, `fix-relay-drop-unreadable.diff`, `results.txt` |
| `poc/sealed/` | `egress/` (Go package and tests, `go test ./egress/` from `poc/sealed`), `fix-gvproxy-sealed-default-route.diff`, `results.txt` |
| `poc/matcher/` | `poc_matcher_w2.py`, `fix-matcher-w2.diff` (on top of Track 7's), `results.txt` |

## Run it

From this folder, with `T7=research/2026-12-01-vm-kernel-patches-exploit-audit` read from the branch
`audit/vm-kernel-exploits` (`git show audit/vm-kernel-exploits:$T7/...`), and a scratch folder `$B`:

```
R=$(pwd); S=$R/../2026-11-30-vsock-soak-and-patches; K=$R/../2026-11-30-kernel-ring-v2-and-matching
# libkrun, three variants
git clone https://github.com/containers/libkrun $B/libkrun && git -C $B/libkrun checkout 715c1c98
git -C $B/libkrun am $S/libkrun-patches/*.patch
cat poc/libkrun/wave2_poc.rs >> $B/libkrun/src/devices/src/virtio/block/worker.rs
(cd $B/libkrun && cargo test -p krun-devices --features blk,net block::worker -- --nocapture --test-threads=1)
#   then the same after `git apply` of Track 7's fix-report-written.diff, or of poc/libkrun/fix-bounce-buffer.diff
# gvproxy
git clone https://github.com/containers/gvisor-tap-vsock $B/gvtv && cd $B/gvtv
git fetch origin pull/750/head:pr750 && git checkout 3711fba6 && git merge --no-edit pr750 && git am $S/gvproxy-patches/*.patch
cp $R/poc/gvproxy/forwarder_wave2_test.go pkg/services/forwarder/wave2_test.go
cp $R/poc/gvproxy/dns_wave2_test.go pkg/services/dns/wave2_test.go
cp $R/poc/gvproxy/outbound_wave2_test.go pkg/outbound/wave2_test.go
cp $R/poc/relay/frag_wave2_test.go pkg/services/forwarder/
W2_FRAMES=$B/frames.hex go test ./pkg/services/forwarder/ ./pkg/services/dns/ ./pkg/outbound/ -run Wave2 -v -count=1
#   then with Track 7's fix-udp-bound-and-sealed-dns.diff, poc/gvproxy/fix-bound-pings-and-dns.diff
#   and poc/sealed/fix-gvproxy-sealed-default-route.diff applied in that order
# the relay: a crate whose src/lib.rs is `pub mod boundary;`, with $K/launcher/src/boundary.rs
#   (and poc/relay/fix-relay-drop-unreadable.diff) plus poc/relay/relay_wave2.rs appended
W2_FRAMES=$R/poc/relay/frames.hex cargo test --release w2_ -- --nocapture
# -sealed's egress, on a Mac
cd $R/poc/sealed && go test ./egress/ -run W2 -v -count=1
# the matcher: orig, Track 7's and w2 copies of $K/matcher/match.py
python3 -I $R/poc/matcher/poc_matcher_w2.py ORIG/match.py T7/match.py W2/match.py $B/matcher
# jbd2, on a Linux host as root, with the observer's sources of ../2026-11-29-jbd2-benchmark/observer/src
#   (bench.rs left out) in a crate whose main.rs is poc/jbd2/replay.rs and whose `krun` dependency is
#   a crate made of poc/jbd2/krun_stub.rs
SIZE=2G FILL=1 bash poc/jbd2/run-linux.sh attack $B/attack
tap-replay $B/attack/start.img $B/attack/log.img $B/attack/tap silo-root
# CONFIG_BLK_DEV_WRITE_MOUNTED, on a Linux host with KVM
bash poc/writemounted/run-vm.sh $B/vm /boot/vmlinuz-$(uname -r) QEMU_ROOT
```
