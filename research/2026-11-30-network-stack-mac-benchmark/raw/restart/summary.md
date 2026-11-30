| Way | Restart | new connections down for (s) | back after the new gvproxy started (s) | long-lived connection | bulk after (up / down Gbit/s) |
|---|---|---|---|---|---|
| direct-gram | 1 | not back by the end of the probe (39.2 s and counting) | never | silent from +2.5 s (16 round trips with no answer in 2 s) | failed / failed |
| direct-gram | 2 | still down from an earlier restart | |  |  |
| direct-gram | 3 | still down from an earlier restart | |  |  |
| direct-stream | 1 | not back by the end of the probe (39.1 s and counting) | never | silent from +2.4 s (16 round trips with no answer in 2 s) | failed / failed |
| direct-stream | 2 | still down from an earlier restart | |  |  |
| direct-stream | 3 | still down from an earlier restart | |  |  |
| repoint | 1 | not back by the end of the probe (39.1 s and counting) | never | silent from +2.2 s (16 round trips with no answer in 2 s) | failed / failed |
| repoint | 2 | still down from an earlier restart | |  |  |
| pair | 1 | 0.91 | 0.07 | error Connection reset by peer at +1.2 s | 32.808 / 3.538 |
| pair | 2 | 0.91 | -0.04 |  |  |
| pair | 3 | 0.91 | -0.05 |  |  |
| pair-nobufs | 1 | 0.91 | -0.47 | error Connection reset by peer at +0.6 s | failed / failed |
| pair-nobufs | 2 | 0.91 | -0.07 |  |  |
| pair-nobufs | 3 | 0.91 | -0.05 |  |  |
