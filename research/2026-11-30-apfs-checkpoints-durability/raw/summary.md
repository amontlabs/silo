## Part 1, host: clonefile against a delta, by fragmentation

| level | pieces before | pieces after the run | writer | checkpoint | all writes p50 ms | p99 ms | max ms | stall per checkpoint p50 / p95 / max ms | checkpoint ms | other |
|---|---|---|---|---|---|---|---|---|---|---|
| 10000 | 10,575 | 67,385 | cached | clone | 0.167 | 1.80 | 1,267.8 | 753.4 / 1,036.3 / 1,036.3 (n=20) | clonefile p50 752.7, max 1,036.9 | unlink of the clone p50 601.1, max 735.6 |
| 10000 | 10,575 | 72,951 | cached | delta | 0.020 | 0.24 | 8.3 | 4.4 / 8.3 / 8.3 (n=18) | moment (swap) max 0.12 µs | seal (F_FULLFSYNC) p50 13, max 25 ms; deltas 42 MiB; restore ckpt 1 3,935 ms (10593 blocks), differs from reference: 0 MiB |
| 10000 | 10,575 | 72,966 | dsync | clone | 0.212 | 2.76 | 1,624.5 | 864.6 / 1,624.5 / 1,624.5 (n=20) | clonefile p50 546.5, max 1,701.8 | unlink of the clone p50 0.2, max 879.3 |
| 10000 | 10,575 | 72,996 | dsync | delta | 0.162 | 1.36 | 816.3 | 9.8 / 19.3 / 19.3 (n=18) | moment (swap) max 0.04 µs | seal (F_FULLFSYNC) p50 26, max 36 ms; deltas 42 MiB; restore ckpt 1 2,413 ms (10771 blocks), differs from reference: 0 MiB |
| 100000 | 111,098 | 171,969 | cached | clone | 0.171 | 1.69 | 2,595.0 | 1,316.8 / 2,595.0 / 2,595.0 (n=20) | clonefile p50 1,317.5, max 2,595.1 | unlink of the clone p50 1,102.7, max 2,103.4 |
| 100000 | 111,098 | 176,970 | cached | delta | 0.038 | 0.35 | 7.4 | 4.2 / 7.4 / 7.4 (n=18) | moment (swap) max 0.04 µs | seal (F_FULLFSYNC) p50 13, max 30 ms; deltas 40 MiB; restore ckpt 1 4,727 ms (10293 blocks), differs from reference: 0 MiB |
| 100000 | 111,098 | 177,018 | dsync | clone | 0.075 | 1.86 | 2,672.2 | 2,463.6 / 2,672.2 / 2,672.2 (n=20) | clonefile p50 2,726.2, max 3,008.9 | unlink of the clone p50 1,306.0, max 1,417.4 |
| 100000 | 111,098 | 177,041 | dsync | delta | 0.153 | 1.23 | 1,478.7 | 13.1 / 1,478.7 / 1,478.7 (n=18) | moment (swap) max 0.04 µs | seal (F_FULLFSYNC) p50 34, max 38 ms; deltas 40 MiB; restore ckpt 1 3,195 ms (10151 blocks), differs from reference: 0 MiB |
| unshared | 8,274 | 8,442 | cached | clone | 0.176 | 1.52 | 593.4 | 187.7 / 593.4 / 593.4 (n=20) | clonefile p50 188.1, max 594.3 | unlink of the clone p50 162.0, max 209.8 |
| unshared | 8,274 | 8,442 | cached | delta | 0.024 | 0.48 | 19.3 | 4.4 / 19.3 / 19.3 (n=18) | moment (swap) max 0.08 µs | seal (F_FULLFSYNC) p50 12, max 38 ms; deltas 45 MiB; restore ckpt 1 4,057 ms (11499 blocks), differs from reference: 0 MiB |
| unshared | 8,274 | 38,335 | dsync | clone | 0.068 | 1.60 | 231.2 | 205.3 / 231.2 / 231.2 (n=20) | clonefile p50 0.2, max 232.8 | unlink of the clone p50 236.2, max 284.1 |
| unshared | 8,274 | 38,423 | dsync | delta | 0.122 | 1.24 | 200.2 | 7.5 / 9.6 / 9.6 (n=18) | moment (swap) max 0.12 µs | seal (F_FULLFSYNC) p50 28, max 32 ms; deltas 45 MiB; restore ckpt 1 2,092 ms (11508 blocks), differs from reference: 0 MiB |
| 500000 | 500,145 | 509,889 | cached | clone | 0.175 | 2.04 | 8,418.5 | 6,445.7 / 8,418.5 / 8,418.5 (n=20) | clonefile p50 6,448.2, max 11,450.0 | unlink of the clone p50 5,978.7, max 7,991.1 |
| 500000 | 500,145 | 509,930 | cached | delta | 0.032 | 0.46 | 8.2 | 4.2 / 6.4 / 6.4 (n=10) | moment (swap) max 0.08 µs | seal (F_FULLFSYNC) p50 15, max 21 ms; deltas 24 MiB; restore ckpt 1 6,633 ms (6154 blocks), differs from reference: 0 MiB |
| 500000 | 500,145 | 510,474 | dsync | clone | 0.071 | 3.25 | 9,362.3 | 5,603.2 / 9,362.3 / 9,362.3 (n=20) | clonefile p50 5,496.0, max 14,017.7 | unlink of the clone p50 5,420.2, max 7,284.6 |
| 500000 | 500,145 | 510,489 | dsync | delta | 0.150 | 1.04 | 304.0 | 12.9 / 30.3 / 30.3 (n=7) | moment (swap) max 0.17 µs | seal (F_FULLFSYNC) p50 20, max 49 ms; deltas 20 MiB; restore ckpt 1 8,057 ms (5006 blocks), differs from reference: 0 MiB |

- fragmenting to 10000: 6 rounds, 10,575 pieces in 92.5 s; clonefile with no writer at the last points: 8,608 pieces 102 ms, 9,587 pieces 91 ms, 10,575 pieces 104 ms
- fragmenting to 100000: 20 rounds, 111,098 pieces in 53.2 s; clonefile with no writer at the last points: 78,374 pieces 280 ms, 111,098 pieces 372 ms
- fragmenting to 500000: 65 rounds, 500,145 pieces in 1743.4 s; clonefile with no writer at the last points: 498,654 pieces 2181 ms, 499,400 pieces 1215 ms, 500,145 pieces 1176 ms

## Part 1 and L5, in a computer: live clonefile, paused clonefile, delta

### 100000-r2: disk.raw in 105,123 pieces, 4.21 GiB held

| mode | records | p50 ms | p95 ms | p99 ms | max ms | write in flight at each moment, ms | longest stop seen from outside, ms | clean prefix + fsck 0 | torn or missing | checkpoint |
|---|---|---|---|---|---|---|---|---|---|---|
| base | 148,892 | 0.07 | 0.09 | 0.11 | 243.6 | – | 0 | – | – |  |
| clone | 120,325 | 0.07 | 0.12 | 0.17 | 740.6 | 590/601/686/735/684/741/714/668/566/696 | 20 | 10/10 | 0 | clone ms p50 595.2 max 740.5 |
| pclone | 67,277 | 0.07 | 0.13 | 0.24 | 746.9 | 591/596/549/582/598/634/573/581/564/747 | 0 | 10/10 | 0 | pause 0.002, clone p50 0.1 max 1.0, resume 0.001, stopped p50 0.1 max 1.0 ms |
| wclone | 68,425 | 0.07 | 0.11 | 0.16 | 823.7 | 636/612/824/746/736/703/617/629/659/650 | 6 | 10/10 | 0 | pause 0.032, clone p50 0.2 max 1.7, resume 0.019, stopped p50 0.3 max 4.9 ms |
| delta | 109,562 | 0.10 | 0.15 | 0.22 | 1,554.7 | 0/0/0/1/2/0/7/0/0/1,555 | 14 | 10/10 | 0 | swap µs p50 0.08 max 23,260.75; seal (F_FULLFSYNC) ms p50 194 max 250 |

- hook calls over 50 ms: 6; slowest: slow hook 1796047686.420825 292.7 ms kind 0 offset 6352408576 len 4096 copied 1 lock_wait 0.0 ms
- delta checkpoint against a paused clonefile at the same moment: {"delta_equals_reference":true}
- delta files: 337 MiB for 10 checkpoints
- hook: 110,396 writes, 41 discards, mean 35.3 µs, max 292.7 ms, 85,266 blocks copied in 2.37 s
- e2fsck -fn before the journal replay found errors in 20 of 40 images; the replay recovered a journal in 40

### 100000: disk.raw in 105,123 pieces, 4.21 GiB held

| mode | records | p50 ms | p95 ms | p99 ms | max ms | write in flight at each moment, ms | longest stop seen from outside, ms | clean prefix + fsck 0 | torn or missing | checkpoint |
|---|---|---|---|---|---|---|---|---|---|---|
| base | 156,927 | 0.07 | 0.10 | 0.15 | 277.4 | – | 29 | – | – |  |
| clone | 115,494 | 0.07 | 0.11 | 0.15 | 2,808.1 | 640/686/717/810/786/633/1,859/564/588/581 | 27 | 10/10 | 0 | clone ms p50 636.7 max 1,863.2 |
| pclone | 71,480 | 0.07 | 0.11 | 0.18 | 5,406.9 | 675/5,407/5,407/3/909/626/724/687/656/591 | 3,539 | 10/10 | 0 | pause 0.002, clone p50 0.2 max 2,217.7, resume 0.002, stopped p50 0.2 max 2,217.7 ms |
| wclone | 73,040 | 0.07 | 0.12 | 0.19 | 8,501.0 | 1/718/736/666/743/641/693/605/551/713 | 3,865 | 10/10 | 0 | pause 0.027, clone p50 0.7 max 7.4, resume 0.019, stopped p50 0.8 max 7.5 ms |
| delta | 66,598 | 0.10 | 0.15 | 0.25 | 4,675.4 | 0/0/0/14/9/19/53/0/0/719 | 1,359 | 10/10 | 0 | swap µs p50 0.08 max 0.50; seal (F_FULLFSYNC) ms p50 83 max 258 |

- restore of a clone checkpoint (clonefile of it, computer stopped): clone-1 4.3 ms, wclone-1 5.6 ms
- hook calls over 50 ms: 12; slowest: slow hook 1796042887.494382 2682.6 ms kind 0 offset 6381772800 len 4096 copied 1 lock_wait 0.0 ms
- restore of delta checkpoints (clone of the live disk + deltas laid over it): k=1 (10 deltas) 1991 ms, k=4 (7 deltas) 2396 ms, k=7 (4 deltas) 1181 ms, k=10 (1 deltas) 1162 ms
- delta checkpoint against a paused clonefile at the same moment: {"delta_equals_reference":true}
- delta files: 246 MiB for 10 checkpoints
- hook: 67,492 writes, 43 discards, mean 92.3 µs, max 2682.6 ms, 62,073 blocks copied in 5.12 s
- e2fsck -fn before the journal replay found errors in 20 of 40 images; the replay recovered a journal in 40

### 500000: disk.raw in 279,464 pieces, 4.22 GiB held

| mode | records | p50 ms | p95 ms | p99 ms | max ms | write in flight at each moment, ms | longest stop seen from outside, ms | clean prefix + fsck 0 | torn or missing | checkpoint |
|---|---|---|---|---|---|---|---|---|---|---|
| base | 188,047 | 0.07 | 0.10 | 0.11 | 158.6 | – | 0 | – | – |  |
| clone | 79,274 | 0.07 | 0.12 | 0.18 | 4,956.7 | 2,328/2,452/2,468/4,957/4,957/1/2,365/2,408/2,388/2,581 | 13 | 10/10 | 0 | clone ms p50 1,876.1 max 3,909.9 |
| pclone | 32,802 | 0.07 | 0.13 | 0.17 | 2,367.6 | 1,043/1,043/1,042/1,044/1,045/1,045/1,045/1,044/2,368/2,368 | 1,643 | 10/10 | 0 | pause 0.002, clone p50 1,355.6 max 1,641.7, resume 0.004, stopped p50 1,355.6 max 1,641.7 ms |
| wclone | 42,991 | 0.07 | 0.10 | 0.13 | 2,413.2 | 1,046/1,046/1,045/1,045/1,042/0/1,344/1,326/2,413/2,413 | 3,723 | 10/10 | 0 | pause 0.037, clone p50 1,184.5 max 3,722.0, resume 0.036, stopped p50 1,184.5 max 3,722.1 ms |
| delta | 124,924 | 0.09 | 0.12 | 0.14 | 4,085.2 | 0/0/0/0/0/0/0/0/0/4,085 | 29 | 10/10 | 0 | swap µs p50 0.12 max 17.50; seal (F_FULLFSYNC) ms p50 12 max 680 |

- restore of a clone checkpoint (clonefile of it, computer stopped): clone-1 6.6 ms, wclone-1 4.7 ms
- hook calls over 50 ms: 1; slowest: slow hook 1796045143.280241 176.8 ms kind 0 offset 6435790848 len 4096 copied 1 lock_wait 0.0 ms
- restore of delta checkpoints (clone of the live disk + deltas laid over it): k=1 (10 deltas) 4880 ms, k=4 (7 deltas) 3171 ms, k=7 (4 deltas) 2659 ms, k=10 (1 deltas) 2197 ms
- delta checkpoint against a paused clonefile at the same moment: {"delta_equals_reference":true}
- delta files: 356 MiB for 10 checkpoints
- hook: 125,607 writes, 44 discards, mean 19.7 µs, max 176.8 ms, 90,134 blocks copied in 0.88 s
- e2fsck -fn before the journal replay found errors in 23 of 40 images; the replay recovered a journal in 40

### fresh-r2: disk.raw in 9,927 pieces, 4.20 GiB held

| mode | records | p50 ms | p95 ms | p99 ms | max ms | write in flight at each moment, ms | longest stop seen from outside, ms | clean prefix + fsck 0 | torn or missing | checkpoint |
|---|---|---|---|---|---|---|---|---|---|---|
| base | 179,778 | 0.07 | 0.09 | 0.12 | 178.8 | – | 0 | – | – |  |
| clone | 141,031 | 0.07 | 0.11 | 0.15 | 357.9 | 181/358/269/194/192/214/274/194/197/196 | 52 | 10/10 | 0 | clone ms p50 195.4 max 357.7 |
| pclone | 127,144 | 0.07 | 0.10 | 0.13 | 541.8 | 222/218/200/314/202/210/219/229/213/542 | 141 | 10/10 | 0 | pause 0.002, clone p50 0.1 max 1.1, resume 0.001, stopped p50 0.1 max 1.1 ms |
| wclone | 112,527 | 0.07 | 0.11 | 0.14 | 414.3 | 205/207/215/209/414/209/263/231/243/245 | 11 | 10/10 | 0 | pause 0.027, clone p50 0.2 max 0.3, resume 0.024, stopped p50 0.2 max 2.9 ms |
| delta | 154,055 | 0.09 | 0.12 | 0.15 | 245.0 | 0/0/1/0/0/0/0/0/0/245 | 28 | 10/10 | 0 | swap µs p50 0.08 max 0.25; seal (F_FULLFSYNC) ms p50 41 max 109 |

- restore of a clone checkpoint (clonefile of it, computer stopped): clone-1 4.8 ms, wclone-1 4.9 ms
- hook calls over 50 ms: 2; slowest: slow hook 1796043503.610229 188.9 ms kind 0 offset 6446542848 len 4096 copied 1 lock_wait 0.0 ms
- restore of delta checkpoints (clone of the live disk + deltas laid over it): k=1 (10 deltas) 822 ms, k=4 (7 deltas) 735 ms, k=7 (4 deltas) 676 ms, k=10 (1 deltas) 727 ms
- delta checkpoint against a paused clonefile at the same moment: {"delta_equals_reference":true}
- delta files: 422 MiB for 10 checkpoints
- hook: 154,975 writes, 43 discards, mean 20.0 µs, max 188.9 ms, 107,074 blocks copied in 1.03 s
- e2fsck -fn before the journal replay found errors in 19 of 40 images; the replay recovered a journal in 40

### fresh: disk.raw in 9,927 pieces, 4.20 GiB held

| mode | records | p50 ms | p95 ms | p99 ms | max ms | write in flight at each moment, ms | longest stop seen from outside, ms | clean prefix + fsck 0 | torn or missing | checkpoint |
|---|---|---|---|---|---|---|---|---|---|---|
| base | 125,111 | 0.07 | 0.11 | 1.34 | 266.2 | – | 27 | – | – |  |
| clone | 123,500 | 0.07 | 0.11 | 0.16 | 831.0 | 599/332/327/327/516/364/432/345/632/831 | 21 | 10/10 | 0 | clone ms p50 354.8 max 809.4 |
| pclone | 86,308 | 0.08 | 0.17 | 0.30 | 525.1 | 525/337/12/394/329/339/316/357/325/335 | 354 | 10/10 | 0 | pause 0.002, clone p50 0.1 max 352.9, resume 0.001, stopped p50 0.1 max 352.9 ms |
| wclone | 51,867 | 0.11 | 0.25 | 0.48 | 3,200.8 | 311/342/342/358/348/475/300/344/558/341 | 21 | 10/10 | 0 | pause 0.060, clone p50 0.2 max 2.2, resume 0.055, stopped p50 0.3 max 3.4 ms |
| delta | 46,460 | 0.10 | 0.20 | 2.82 | 5,357.1 | 32/1/674 | 3,964 | 3/10 | 50557 | swap µs p50 0.12 max 4,090.17; seal (F_FULLFSYNC) ms p50 144 max 744 |

- restore of delta checkpoints (clone of the live disk + deltas laid over it): k=1 (10 deltas) 2023 ms, k=4 (7 deltas) 742 ms, k=7 (4 deltas) 748 ms, k=10 (1 deltas) 943 ms
- delta checkpoint against a paused clonefile at the same moment: {"delta_equals_reference":true}
- delta files: 175 MiB for 10 checkpoints
- hook: 47,396 writes, 43 discards, mean 210.4 µs, max 5350.8 ms, 44,086 blocks copied in 9.17 s
- NOT CLEAN: delta-1.raw: {"image": "delta-1.raw", "fsck_before_replay_rc": 0, "replay_rc": 0, "fsck_after_replay_rc": 0, "records": {"prefix": false, "n": 51866, "torn": 0, "missing": 1409, "zero_slots": 0}, "replayed": true, "replay_tail": ["e2fsck 1.47.2 (1-Jan-2025)", "cloudimg-rootfs: recovering journal"], "fsck_after_tail": ["cloudimg-rootfs: 160211/3014656 files (0.1% non-contiguous), 1250374/6029051 blocks"], "fsck
- NOT CLEAN: delta-2.raw: {"image": "delta-2.raw", "fsck_before_replay_rc": 0, "replay_rc": 0, "fsck_after_replay_rc": 0, "records": {"prefix": false, "n": 51866, "torn": 0, "missing": 1815, "zero_slots": 0}, "replayed": true, "replay_tail": ["e2fsck 1.47.2 (1-Jan-2025)", "cloudimg-rootfs: recovering journal"], "fsck_after_tail": ["cloudimg-rootfs: 160211/3014656 files (0.1% non-contiguous), 1250374/6029051 blocks"], "fsck
- NOT CLEAN: delta-3.raw: {"image": "delta-3.raw", "fsck_before_replay_rc": 0, "replay_rc": 0, "fsck_after_replay_rc": 0, "records": {"prefix": false, "n": 49151, "torn": 0, "missing": 3911, "zero_slots": 0}, "replayed": true, "replay_tail": ["e2fsck 1.47.2 (1-Jan-2025)", "cloudimg-rootfs: recovering journal"], "fsck_after_tail": ["cloudimg-rootfs: 160211/3014656 files (0.1% non-contiguous), 1250374/6029051 blocks"], "fsck
- NOT CLEAN: delta-4.raw: {"image": "delta-4.raw", "fsck_before_replay_rc": 0, "replay_rc": 0, "fsck_after_replay_rc": 0, "records": {"prefix": false, "n": 49151, "torn": 0, "missing": 7897, "zero_slots": 0}, "replayed": true, "replay_tail": ["e2fsck 1.47.2 (1-Jan-2025)", "cloudimg-rootfs: recovering journal"], "fsck_after_tail": ["cloudimg-rootfs: 160211/3014656 files (0.1% non-contiguous), 1250374/6029051 blocks"], "fsck
- NOT CLEAN: delta-5.raw: {"image": "delta-5.raw", "fsck_before_replay_rc": 0, "replay_rc": 0, "fsck_after_replay_rc": 0, "records": {"prefix": false, "n": 49151, "torn": 0, "missing": 10502, "zero_slots": 0}, "replayed": true, "replay_tail": ["e2fsck 1.47.2 (1-Jan-2025)", "cloudimg-rootfs: recovering journal"], "fsck_after_tail": ["cloudimg-rootfs: 160211/3014656 files (0.1% non-contiguous), 1250374/6029051 blocks"], "fsc
- NOT CLEAN: delta-6.raw: {"image": "delta-6.raw", "fsck_before_replay_rc": 0, "replay_rc": 0, "fsck_after_replay_rc": 0, "records": {"prefix": false, "n": 49151, "torn": 0, "missing": 10547, "zero_slots": 0}, "replayed": true, "replay_tail": ["e2fsck 1.47.2 (1-Jan-2025)", "cloudimg-rootfs: recovering journal"], "fsck_after_tail": ["cloudimg-rootfs: 160211/3014656 files (0.1% non-contiguous), 1250374/6029051 blocks"], "fsc
- NOT CLEAN: delta-7.raw: {"image": "delta-7.raw", "fsck_before_replay_rc": 0, "replay_rc": 0, "fsck_after_replay_rc": 0, "records": {"prefix": false, "n": 49151, "torn": 0, "missing": 14476, "zero_slots": 0}, "replayed": true, "replay_tail": ["e2fsck 1.47.2 (1-Jan-2025)", "cloudimg-rootfs: recovering journal"], "fsck_after_tail": ["cloudimg-rootfs: 160223/3014656 files (0.1% non-contiguous), 1252458/6029051 blocks"], "fsc
- e2fsck -fn before the journal replay found errors in 20 of 40 images; the replay recovered a journal in 40

## Part 2: discards

- {"step": "guest", "mount": "/dev/vda1 / ext4 rw,relatime,discard,errors=remount-ro 0 0", "discard_granularity": 4096, "discard_max_bytes": 2199023255040, "write_zeroes_max_bytes": 2199023255040}
- {"step": "write-4g", "seconds": 9.976, "alloc_before": 4522672128, "alloc_after": 8817758208}
- {"step": "rm-nodiscard", "alloc": 8817758208, "freed_mib": 0}
- {"step": "fstrim", "seconds": 1.038, "guest_says": "/: 4.1 GiB (4410224640 bytes) trimmed", "alloc": 4522774528, "freed_mib": 4096}
- {"step": "write-4g-again", "seconds": 6.887, "alloc": 8817872896}
- {"step": "rm-online-discard", "seconds_incl_7s_wait": 7.065, "alloc": 4522897408, "freed_mib": 4096}
- {"step": "fstrim-with-clone", "clone": {"clone_ms": 0.216, "ok": true, "err": ""}, "seconds": 1.163, "guest_says": "/: 1.1 GiB (1227378688 bytes) trimmed", "image_freed_mib": 1024, "volume_free_change_mib": 8, "clone_alloc": 5596688384}
- {"step": "delta-fstrim-checkpoint-holds-file-no", "seconds": 0.063, "guest_says": "/: 1.1 GiB (1192030208 bytes) trimmed", "stats_before": {"open": "", "open_blocks": 0, "open_data_blocks": 0, "hook": {"writes": 1398, "write_bytes": 1090264064, "zeroes": 0, "zero_bytes": 0, "discards": 2700, "discard_bytes": 19649601536, "hook_ns": 314968, "hook_max_ns": 3042, "cow_blocks": 0, "cow_ns": 0, "errors": 0, "hist_log2ns": [863, 0, 0, 0, 0, 0, 1641, 729, 821, 41, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]}}, "stats_after": {"open": "", "open_blocks": 0, "open_data_blocks": 0, "hook": {"writes": 1408, "write_bytes": 1090407424, "zeroes": 0, "zero_bytes
- {"step": "delta-fstrim-checkpoint-holds-file-yes", "seconds": 1.161, "guest_says": "/: 1.1 GiB (1227378688 bytes) trimmed", "stats_before": {"open": "d-yes", "open_blocks": 0, "open_data_blocks": 0, "hook": {"writes": 1714, "write_bytes": 2164530176, "zeroes": 0, "zero_bytes": 0, "discards": 2980, "discard_bytes": 20841631744, "hook_ns": 335724, "hook_max_ns": 3042, "cow_blocks": 0, "cow_ns": 0, "errors": 0, "hist_log2ns": [1085, 0, 0, 0, 0, 0, 1955, 776, 831, 44, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]}}, "stats_after": {"open": "d-yes", "open_blocks": 262183, "open_data_blocks": 262180, "hook": {"writes": 1724, "write_bytes": 2164673536, "z
| workload | discard: median s | nodiscard: median s | discard vs nodiscard, median of rounds [min, max] | discards per run | MiB discarded | image growth per run, discard MiB | image growth, nodiscard MiB |
|---|---|---|---|---|---|---|---|
| build | 0.340 | 0.341 | -0.9% [-8.0%, +4.5%] | 11 | 64 | -0 | 0 |
| checkout | 0.840 | 0.828 | +0.3% [-0.6%, +8.9%] | 32 | 63 | -17 | 13 |
| npmci | 5.697 | 5.408 | +4.1% [+1.4%, +8.2%] | 6,811 | 94,646 | -25 | 37 |
| smallfiles | 0.583 | 0.587 | -0.6% [-1.5%, +1.1%] | 8,482 | 419,145 | -48 | 108 |

## Part 3: the write-ahead log

| load | flush | record | records per flush | layout | clone | records/s | p50 ms | p95 ms | p99 ms | max ms (all rounds) | share of blocks moved | rounds |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| quiet | none | 4 KiB | 1 | append | no | 295,652 | 0.003 | 0.004 | 0.008 | 0.02 | – | 3 |
| quiet | none | 4 KiB | 1 | append | yes | 181,818 | 0.003 | 0.004 | 0.009 | 1.26 | – | 3 |
| quiet | none | 4 KiB | 1 | prealloc | no | 534,601 | 0.001 | 0.003 | 0.020 | 0.59 | 0.00 | 3 |
| quiet | none | 4 KiB | 1 | prealloc | yes | 654,189 | 0.001 | 0.002 | 0.003 | 0.12 | 1.00 | 3 |
| quiet | none | 4 KiB | 8 | append | no | 319,478 | 0.024 | 0.030 | 0.048 | 0.20 | – | 3 |
| quiet | none | 4 KiB | 8 | append | yes | 223,022 | 0.025 | 0.034 | 0.803 | 1.19 | – | 3 |
| quiet | none | 4 KiB | 8 | prealloc | no | 628,313 | 0.011 | 0.024 | 0.081 | 0.54 | 0.00 | 3 |
| quiet | none | 4 KiB | 8 | prealloc | yes | 669,456 | 0.010 | 0.013 | 0.111 | 0.15 | 1.00 | 3 |
| quiet | none | 4 KiB | 64 | append | no | 302,499 | 0.201 | 0.282 | 0.630 | 0.92 | – | 3 |
| quiet | none | 4 KiB | 64 | append | yes | 265,607 | 0.203 | 0.808 | 0.901 | 1.16 | – | 3 |
| quiet | none | 4 KiB | 64 | prealloc | no | 655,004 | 0.083 | 0.130 | 0.492 | 0.52 | 0.00 | 3 |
| quiet | none | 4 KiB | 64 | prealloc | yes | 546,921 | 0.083 | 0.365 | 1.032 | 3.78 | 1.00 | 3 |
| quiet | none | 64 KiB | 1 | append | no | 98,022 | 0.007 | 0.014 | 0.026 | 0.47 | – | 3 |
| quiet | none | 64 KiB | 1 | append | yes | 81,905 | 0.007 | 0.011 | 0.397 | 0.66 | – | 3 |
| quiet | none | 64 KiB | 1 | prealloc | no | 134,794 | 0.004 | 0.009 | 0.035 | 0.62 | 0.00 | 3 |
| quiet | none | 64 KiB | 1 | prealloc | yes | 59,642 | 0.005 | 0.017 | 0.351 | 1.46 | 1.00 | 3 |
| quiet | none | 64 KiB | 8 | append | no | 98,966 | 0.053 | 0.440 | 0.482 | 5.25 | – | 3 |
| quiet | none | 64 KiB | 8 | append | yes | 68,391 | 0.052 | 0.577 | 3.727 | 7.10 | – | 3 |
| quiet | none | 64 KiB | 8 | prealloc | no | 125,524 | 0.037 | 0.376 | 0.668 | 0.92 | 0.00 | 3 |
| quiet | none | 64 KiB | 8 | prealloc | yes | 55,759 | 0.036 | 0.876 | 2.473 | 4.07 | 1.00 | 3 |
| quiet | none | 64 KiB | 64 | append | no | 95,583 | 0.811 | 1.036 | 1.051 | 3.30 | – | 3 |
| quiet | none | 64 KiB | 64 | append | yes | 80,837 | 0.897 | 2.402 | 3.740 | 7.76 | – | 3 |
| quiet | none | 64 KiB | 64 | prealloc | no | 132,492 | 0.330 | 0.765 | 0.945 | 1.01 | 0.00 | 3 |
| quiet | none | 64 KiB | 64 | prealloc | yes | 42,639 | 1.266 | 4.285 | 5.464 | 9.08 | 1.00 | 3 |
| quiet | fsync | 4 KiB | 1 | append | no | 29,361 | 0.034 | 0.041 | 0.057 | 0.21 | – | 3 |
| quiet | fsync | 4 KiB | 1 | append | yes | 23,886 | 0.037 | 0.062 | 0.095 | 79.35 | – | 3 |
| quiet | fsync | 4 KiB | 1 | prealloc | no | 37,886 | 0.022 | 0.040 | 0.059 | 0.15 | 0.00 | 3 |
| quiet | fsync | 4 KiB | 1 | prealloc | yes | 20,380 | 0.029 | 0.133 | 0.148 | 0.32 | 1.00 | 3 |
| quiet | fsync | 4 KiB | 8 | append | no | 123,064 | 0.059 | 0.093 | 0.193 | 0.20 | – | 3 |
| quiet | fsync | 4 KiB | 8 | append | yes | 97,920 | 0.065 | 0.095 | 1.373 | 1.78 | – | 3 |
| quiet | fsync | 4 KiB | 8 | prealloc | no | 108,178 | 0.037 | 0.050 | 0.611 | 4.60 | 0.00 | 3 |
| quiet | fsync | 4 KiB | 8 | prealloc | yes | 116,943 | 0.063 | 0.093 | 0.247 | 0.26 | 1.00 | 3 |
| quiet | fsync | 4 KiB | 64 | append | no | 216,408 | 0.280 | 0.559 | 0.627 | 1.50 | – | 3 |
| quiet | fsync | 4 KiB | 64 | append | yes | 197,919 | 0.286 | 0.873 | 1.065 | 9.55 | – | 3 |
| quiet | fsync | 4 KiB | 64 | prealloc | no | 450,509 | 0.135 | 0.189 | 0.253 | 1.02 | 0.00 | 3 |
| quiet | fsync | 4 KiB | 64 | prealloc | yes | 349,992 | 0.169 | 0.300 | 0.384 | 1.20 | 1.00 | 3 |
| quiet | fsync | 64 KiB | 1 | append | no | 21,498 | 0.042 | 0.058 | 0.073 | 2.34 | – | 3 |
| quiet | fsync | 64 KiB | 1 | append | yes | 19,312 | 0.044 | 0.065 | 0.132 | 2.40 | – | 3 |
| quiet | fsync | 64 KiB | 1 | prealloc | no | 27,648 | 0.032 | 0.042 | 0.114 | 0.72 | 0.00 | 3 |
| quiet | fsync | 64 KiB | 1 | prealloc | yes | 16,313 | 0.053 | 0.091 | 0.198 | 1.80 | 1.00 | 3 |
| quiet | fsync | 64 KiB | 8 | append | no | 24,604 | 0.147 | 1.621 | 2.515 | 4.43 | – | 3 |
| quiet | fsync | 64 KiB | 8 | append | yes | 41,673 | 0.152 | 0.302 | 2.240 | 2.75 | – | 3 |
| quiet | fsync | 64 KiB | 8 | prealloc | no | 70,157 | 0.109 | 0.132 | 0.194 | 0.28 | 0.00 | 3 |
| quiet | fsync | 64 KiB | 8 | prealloc | yes | 23,003 | 0.144 | 1.807 | 3.270 | 4.75 | 1.00 | 3 |
| quiet | fsync | 64 KiB | 64 | append | no | 55,624 | 1.007 | 2.571 | 2.892 | 33.11 | – | 3 |
| quiet | fsync | 64 KiB | 64 | append | yes | 33,723 | 1.047 | 5.235 | 7.310 | 15.23 | – | 3 |
| quiet | fsync | 64 KiB | 64 | prealloc | no | 75,303 | 0.821 | 0.943 | 1.178 | 13.18 | 0.00 | 3 |
| quiet | fsync | 64 KiB | 64 | prealloc | yes | 25,913 | 2.089 | 5.095 | 5.175 | 16.29 | 1.00 | 3 |
| quiet | barrier | 4 KiB | 1 | append | no | 3,224 | 0.236 | 0.564 | 0.886 | 2.32 | – | 3 |
| quiet | barrier | 4 KiB | 1 | append | yes | 3,617 | 0.255 | 0.358 | 0.829 | 83.39 | – | 3 |
| quiet | barrier | 4 KiB | 1 | fprealloc | no | 2,381 | 0.356 | 0.850 | 1.857 | 3.37 | 0.00 | 3 |
| quiet | barrier | 4 KiB | 1 | fprealloc | yes | 2,915 | 0.290 | 0.677 | 1.087 | 4.79 | 1.00 | 3 |
| quiet | barrier | 4 KiB | 1 | prealloc | no | 1,778 | 0.428 | 1.550 | 2.592 | 21.33 | 0.00 | 3 |
| quiet | barrier | 4 KiB | 1 | prealloc | yes | 3,096 | 0.264 | 0.602 | 0.899 | 15.41 | 1.00 | 3 |
| quiet | barrier | 4 KiB | 8 | append | no | 17,216 | 0.470 | 0.949 | 1.782 | 2.63 | – | 3 |
| quiet | barrier | 4 KiB | 8 | append | yes | 6,396 | 0.303 | 1.881 | 8.367 | 153.28 | – | 3 |
| quiet | barrier | 4 KiB | 8 | prealloc | no | 20,906 | 0.349 | 0.511 | 1.217 | 9.13 | 0.00 | 3 |
| quiet | barrier | 4 KiB | 8 | prealloc | yes | 15,330 | 0.441 | 0.820 | 1.642 | 19.05 | 1.00 | 3 |
| quiet | barrier | 4 KiB | 64 | append | no | 54,098 | 0.740 | 2.037 | 2.706 | 12.47 | – | 3 |
| quiet | barrier | 4 KiB | 64 | append | yes | 54,803 | 0.930 | 2.518 | 2.801 | 7.25 | – | 3 |
| quiet | barrier | 4 KiB | 64 | prealloc | no | 102,778 | 0.581 | 0.965 | 1.481 | 4.47 | 0.00 | 3 |
| quiet | barrier | 4 KiB | 64 | prealloc | yes | 68,939 | 0.806 | 1.546 | 2.760 | 3.06 | 1.00 | 3 |
| quiet | barrier | 64 KiB | 1 | append | no | 2,091 | 0.383 | 0.758 | 2.201 | 5.61 | – | 3 |
| quiet | barrier | 64 KiB | 1 | append | yes | 1,153 | 0.286 | 2.087 | 3.384 | 98.52 | – | 3 |
| quiet | barrier | 64 KiB | 1 | prealloc | no | 1,521 | 0.359 | 0.690 | 1.461 | 278.67 | 0.00 | 3 |
| quiet | barrier | 64 KiB | 1 | prealloc | yes | 1,652 | 0.358 | 1.774 | 2.342 | 4.86 | 1.00 | 3 |
| quiet | barrier | 64 KiB | 8 | append | no | 10,159 | 0.514 | 1.563 | 8.813 | 9.85 | – | 3 |
| quiet | barrier | 64 KiB | 8 | append | yes | 19,254 | 0.365 | 0.680 | 2.222 | 2.53 | – | 3 |
| quiet | barrier | 64 KiB | 8 | prealloc | no | 19,166 | 0.454 | 0.661 | 0.815 | 2.26 | 0.00 | 3 |
| quiet | barrier | 64 KiB | 8 | prealloc | yes | 13,987 | 0.571 | 0.928 | 2.527 | 3.10 | 1.00 | 3 |
| quiet | barrier | 64 KiB | 64 | append | no | 34,016 | 1.730 | 4.663 | 6.214 | 8.29 | – | 3 |
| quiet | barrier | 64 KiB | 64 | append | yes | 33,885 | 1.777 | 3.015 | 4.440 | 5.99 | – | 3 |
| quiet | barrier | 64 KiB | 64 | prealloc | no | 45,838 | 1.332 | 1.832 | 1.959 | 80.84 | 0.00 | 3 |
| quiet | barrier | 64 KiB | 64 | prealloc | yes | 19,505 | 2.837 | 5.133 | 8.495 | 55.12 | 1.00 | 3 |
| quiet | full | 4 KiB | 1 | append | no | 240 | 4.063 | 5.007 | 8.031 | 29.44 | – | 3 |
| quiet | full | 4 KiB | 1 | append | yes | 219 | 4.073 | 6.025 | 9.050 | 21.56 | – | 3 |
| quiet | full | 4 KiB | 1 | fprealloc | no | 235 | 4.029 | 5.613 | 8.948 | 18.77 | 0.00 | 3 |
| quiet | full | 4 KiB | 1 | fprealloc | yes | 237 | 4.027 | 5.083 | 8.103 | 20.47 | 1.00 | 3 |
| quiet | full | 4 KiB | 1 | prealloc | no | 243 | 4.003 | 4.568 | 8.001 | 8.69 | 0.00 | 3 |
| quiet | full | 4 KiB | 1 | prealloc | yes | 227 | 4.015 | 6.783 | 8.061 | 31.05 | 1.00 | 3 |
| quiet | full | 4 KiB | 8 | append | no | 1,914 | 4.005 | 5.144 | 8.093 | 9.98 | – | 3 |
| quiet | full | 4 KiB | 8 | append | yes | 1,860 | 4.001 | 4.501 | 8.845 | 23.97 | – | 3 |
| quiet | full | 4 KiB | 8 | prealloc | no | 1,908 | 4.052 | 5.019 | 10.147 | 22.13 | 0.00 | 3 |
| quiet | full | 4 KiB | 8 | prealloc | yes | 1,850 | 4.022 | 6.119 | 12.914 | 14.90 | 1.00 | 3 |
| quiet | full | 4 KiB | 64 | append | no | 13,238 | 4.887 | 5.977 | 9.017 | 18.58 | – | 3 |
| quiet | full | 4 KiB | 64 | append | yes | 13,553 | 4.120 | 5.973 | 6.020 | 9.00 | – | 3 |
| quiet | full | 4 KiB | 64 | prealloc | no | 15,573 | 4.011 | 5.036 | 5.482 | 6.03 | 0.00 | 3 |
| quiet | full | 4 KiB | 64 | prealloc | yes | 14,538 | 4.053 | 5.154 | 5.308 | 7.92 | 1.00 | 3 |
| quiet | full | 64 KiB | 1 | append | no | 241 | 4.015 | 4.988 | 8.023 | 11.51 | – | 3 |
| quiet | full | 64 KiB | 1 | append | yes | 226 | 4.031 | 5.846 | 8.006 | 19.57 | – | 3 |
| quiet | full | 64 KiB | 1 | prealloc | no | 249 | 4.010 | 4.150 | 4.719 | 9.84 | 0.00 | 3 |
| quiet | full | 64 KiB | 1 | prealloc | yes | 228 | 4.078 | 5.104 | 8.086 | 18.76 | 1.00 | 3 |
| quiet | full | 64 KiB | 8 | append | no | 1,835 | 4.060 | 5.086 | 7.798 | 8.44 | – | 3 |
| quiet | full | 64 KiB | 8 | append | yes | 1,711 | 4.882 | 5.940 | 9.003 | 12.18 | – | 3 |
| quiet | full | 64 KiB | 8 | prealloc | no | 1,830 | 4.018 | 6.118 | 9.974 | 10.31 | 0.00 | 3 |
| quiet | full | 64 KiB | 8 | prealloc | yes | 1,766 | 4.040 | 5.088 | 11.952 | 14.85 | 1.00 | 3 |
| quiet | full | 64 KiB | 64 | append | no | 9,056 | 6.965 | 9.520 | 10.980 | 12.40 | – | 3 |
| quiet | full | 64 KiB | 64 | append | yes | 8,819 | 6.780 | 10.615 | 11.986 | 18.43 | – | 3 |
| quiet | full | 64 KiB | 64 | prealloc | no | 10,615 | 5.940 | 8.058 | 8.172 | 13.15 | 0.00 | 3 |
| quiet | full | 64 KiB | 64 | prealloc | yes | 8,207 | 7.087 | 11.367 | 16.172 | 17.62 | 1.00 | 3 |
| busy | fsync | 4 KiB | 1 | prealloc | no | 4,301 | 0.223 | 0.490 | 0.537 | 0.55 | 0.00 | 1 |
| busy | fsync | 4 KiB | 1 | prealloc | yes | 3,998 | 0.253 | 0.494 | 0.554 | 0.56 | 1.00 | 1 |
| busy | fsync | 4 KiB | 8 | prealloc | no | 28,415 | 0.293 | 0.506 | 0.576 | 0.58 | 0.00 | 1 |
| busy | fsync | 4 KiB | 8 | prealloc | yes | 440 | 12.597 | 27.192 | 416.725 | 416.73 | 1.00 | 1 |
| busy | fsync | 4 KiB | 64 | prealloc | no | 82,569 | 0.587 | 1.744 | 8.533 | 8.53 | 0.00 | 1 |
| busy | fsync | 4 KiB | 64 | prealloc | yes | 100,966 | 0.556 | 1.965 | 3.830 | 3.83 | 1.00 | 1 |
| busy | barrier | 4 KiB | 1 | prealloc | no | 196 | 2.295 | 20.696 | 96.518 | 113.65 | 0.00 | 1 |
| busy | barrier | 4 KiB | 1 | prealloc | yes | 42 | 1.657 | 61.041 | 584.079 | 966.16 | 1.00 | 1 |
| busy | barrier | 4 KiB | 8 | prealloc | no | 1,369 | 0.784 | 7.220 | 377.784 | 377.78 | 0.00 | 1 |
| busy | barrier | 4 KiB | 8 | prealloc | yes | 283 | 4.455 | 205.396 | 573.095 | 573.10 | 1.00 | 1 |
| busy | barrier | 4 KiB | 64 | prealloc | no | 630 | 64.181 | 455.841 | 684.136 | 684.14 | 0.00 | 1 |
| busy | barrier | 4 KiB | 64 | prealloc | yes | 3,142 | 3.522 | 238.158 | 270.258 | 270.26 | 1.00 | 1 |
| busy | full | 4 KiB | 1 | prealloc | no | 9 | 101.934 | 265.402 | 476.026 | 820.09 | 0.00 | 1 |
| busy | full | 4 KiB | 1 | prealloc | yes | 6 | 125.894 | 447.513 | 1,000.384 | 1,357.52 | 1.00 | 1 |
| busy | full | 4 KiB | 8 | prealloc | no | 30 | 179.371 | 590.150 | 3,963.023 | 3,963.02 | 0.00 | 1 |
| busy | full | 4 KiB | 8 | prealloc | yes | 29 | 187.183 | 866.198 | 2,873.628 | 2,873.63 | 1.00 | 1 |
| busy | full | 4 KiB | 64 | prealloc | no | 279 | 233.184 | 538.260 | 855.591 | 855.59 | 0.00 | 1 |
| busy | full | 4 KiB | 64 | prealloc | yes | 417 | 138.472 | 274.512 | 275.177 | 275.18 | 1.00 | 1 |

- 256 MiB log overwritten in full, clone 0: moved 0.000 of sampled blocks; volume free space fell 1 MiB (other programs move it too); round 1
- 256 MiB log overwritten in full, clone 1: moved 1.000 of sampled blocks; volume free space fell 256 MiB (other programs move it too); round 1
- 256 MiB log overwritten in full, clone 0: moved 0.000 of sampled blocks; volume free space fell 0 MiB (other programs move it too); round 2
- 256 MiB log overwritten in full, clone 1: moved 1.000 of sampled blocks; volume free space fell 256 MiB (other programs move it too); round 2
- 256 MiB log overwritten in full, clone 0: moved 0.000 of sampled blocks; volume free space fell 0 MiB (other programs move it too); round 3
- 256 MiB log overwritten in full, clone 1: moved 1.000 of sampled blocks; volume free space fell 256 MiB (other programs move it too); round 3

## Part 4: helpers

| trial | engine | helper | ended by | engine gone | helper alive | longest heartbeat gap near the end, ms | guest ping | reconnects | connect ms p50 | connect to status ms p50 (min–max) | with Python start ms p50 | same helper | no key | wrong key |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| plain-spawn | plain | spawn | kill | True | True | 19.1 | 273 packets transmitted, 273 received, 0% packet loss, time 13839ms | 10/10 | 0.090 | 0.53 (0.45–3.46) | 30.7 | True | refused | refused |
| plain-launchd | plain | launchd | kill | True | True | 21.3 | 274 packets transmitted, 274 received, 0% packet loss, time 14011ms | 10/10 | 0.088 | 1.14 (0.81–6.65) | 31.4 | True | refused | refused |
| launchd-spawn | launchd | spawn | kill | True | True | 26.6 | 274 packets transmitted, 274 received, 0% packet loss, time 14290ms | 10/10 | 0.083 | 1.66 (0.64–9.50) | 31.1 | True | refused | refused |
| launchd-launchd | launchd | launchd | kill | True | True | 27.6 | 274 packets transmitted, 274 received, 0% packet loss, time 14074ms | 10/10 | 0.087 | 1.61 (0.72–8.37) | 31.6 | True | refused | refused |
| launchd-spawn-bootout | launchd | spawn | bootout | True | True | 17.8 | 274 packets transmitted, 274 received, 0% packet loss, time 14334ms | 10/10 | 0.087 | 4.93 (0.84–6.48) | 35.2 | True | refused | refused |
| launchd-launchd-bootout | launchd | launchd | bootout | True | True | 24.1 | 270 packets transmitted, 270 received, 0% packet loss, time 13648ms | 10/10 | 0.090 | 1.07 (0.61–7.52) | 30.7 | True | refused | refused |

