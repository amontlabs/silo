Runs: 45 lines, 5 cells, rounds per cell: A-1500 3, A-65520 3, F-65520 3, V-1500 3, V-65520 3

### Bulk TCP, one stream (Gbit/s)

| Cell | up: median [min–max] | up: 0.5 s intervals p5 / p50 / p95 | down: median [min–max] | down: 0.5 s intervals p5 / p50 / p95 | CPU s per GB, gvproxy / VMM (up; down) | load (median) |
|---|---|---|---|---|---|---|
| A-1500 | 26.23 [25.37–27.99] | 24.34 / 26.39 / 28.52 | 2.05 [1.99–2.08] | 1.89 / 2.05 / 2.21 | 0.72 / 0.47; 7.34 / 8.27 | 10.1 |
| A-65520 | 27.47 [26.68–27.84] | 25.84 / 27.55 / 28.64 | 11.98 [11.87–12.45] | 10.53 / 11.83 / 12.92 | 0.71 / 0.44; 1.65 / 1.22 | 10.1 |
| F-65520 | 33.60 [33.15–33.61] | 31.89 / 33.79 / 34.23 | 15.28 [13.51–16.83] | 8.91 / 15.93 / 17.69 | 0.64 / 0.41; 1.32 / 0.97 | 10.6 |
| V-1500 | 33.03 [31.92–34.48] | 30.92 / 33.35 / 34.91 | 3.69 [3.64–3.95] | 3.48 / 3.68 / 4.28 | 0.64 / 0.42; 3.97 / 4.80 | 9.9 |
| V-65520 | 33.87 [32.41–35.00] | 32.01 / 34.02 / 35.38 | 16.45 [16.37–16.75] | 14.97 / 16.82 / 17.86 | 0.63 / 0.41; 1.28 / 0.90 | 10.9 |

### Round trips (ms): 1-byte TCP ping-pong and HTTP keep-alive request

| Cell | TCP p50 | TCP p95 | TCP p99 | TCP max | HTTP p50 | HTTP p95 | HTTP p99 | HTTP max |
|---|---|---|---|---|---|---|---|---|
| A-1500 | 0.086 | 0.119 | 0.142 | 25.41 | – | – | – | – |
| A-65520 | 0.091 | 0.127 | 0.145 | 20.08 | – | – | – | – |
| F-65520 | 0.087 | 0.118 | 0.137 | 21.96 | – | – | – | – |
| V-1500 | 0.084 | 0.111 | 0.133 | 27.04 | – | – | – | – |
| V-65520 | 0.086 | 0.118 | 0.133 | 21.72 | – | – | – | – |

### New connections

| Cell | one after the other: per s (median) | connect p50 / p99 ms | failed (5 s timeout), all rounds | burst of 2,000 by 200: per s (median) | burst: failed, all rounds | burst: over 1 s / over 5 s | burst wall s (median) |
|---|---|---|---|---|---|---|---|
| A-1500 | – | – / – | 0 of 0 | – | 0 of 0 | 0 / 0 | – |
| A-65520 | – | – / – | 0 of 0 | – | 0 of 0 | 0 / 0 | – |
| F-65520 | – | – / – | 0 of 0 | – | 0 of 0 | 0 / 0 | – |
| V-1500 | – | – / – | 0 of 0 | – | 0 of 0 | 0 / 0 | – |
| V-65520 | – | – / – | 0 of 0 | – | 0 of 0 | 0 / 0 | – |

### Workload: a 100 MB download, then 500 fetches of 16 KB (16 at a time)

| Cell | 100 MB: s (median [max]) | 500 fetches, 16 kept-alive connections: s (median [max]) | 500 fetches, a new connection each: s (median [max]) | fetch p99 ms (kept-alive / new) | failed fetches, all rounds |
|---|---|---|---|---|---|
| A-1500 | – [–] | – [–] | – [–] | – / – | 0 |
| A-65520 | – [–] | – [–] | – [–] | – / – | 0 |
| F-65520 | – [–] | – [–] | – [–] | – / – | 0 |
| V-1500 | – [–] | – [–] | – [–] | – / – | 0 |
| V-65520 | – [–] | – [–] | – [–] | – / – | 0 |
