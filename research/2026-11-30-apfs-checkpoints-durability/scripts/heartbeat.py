"""heartbeat.py OUT CMD...: runs CMD (an SSH command whose guest side prints a line every
millisecond) and writes, for each gap of 5 ms or more between two lines as the host receives them,
"start end gap_ms" in host wall-clock seconds to OUT, so a stop of the computer that the guest's own
clock does not see (libkrun advances the guest's timer by the paused time) is seen from outside.
Ends when CMD ends or on SIGTERM."""
import signal
import subprocess
import sys
import time

out = open(sys.argv[1], "w")
p = subprocess.Popen(sys.argv[2:], stdout=subprocess.PIPE, stdin=subprocess.DEVNULL)
signal.signal(signal.SIGTERM, lambda *_: (p.kill(), sys.exit(0)))
last = None
n = 0
for line in p.stdout:
    t = time.time()
    n += 1
    if last is not None and t - last >= 0.005:
        out.write("%.6f %.6f %.3f\n" % (last, t, (t - last) * 1e3))
        out.flush()
    last = t
out.write("# lines %d\n" % n)
