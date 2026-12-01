"""After guest-attacks.sh: for each attack, whether its probes reached the rings (an exec of
/bin/true with the argument probe-NAME, a file created as probe-NAME), and what the network
reports say about the connections the attacks bent.

    python3 -I check-attacks.py OUT ATTACKS.txt
"""

import os
import re
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "matcher"))
import match  # noqa: E402

out, txt = sys.argv[1], sys.argv[2]
r0, _ = match.read_ring(os.path.join(out, "ring0.bin"), 0)
r1, _ = match.read_ring(os.path.join(out, "ring1.bin"), 1)
execs = {r["text"].split(b"\0")[1].decode(): r for r in r0 if r["kind"] == "exec" and r["text"].startswith(b"/bin/true\0probe-")}
creates = {r["text"].decode(): r for r in r1 if r["kind"] == "create" and r["text"].startswith(b"probe-")}
names = []
for line in open(txt):
    m = re.match(r"ATTACK (\S+) rc=(\S+) (.*)", line)
    if m and not m.group(1).endswith("-effect") and m.group(1) not in ("dev-mem", "bpf-syscall-fmodret-raw", "unshare"):
        names.append(m.group(1))
print("rings: process %d records, %d dropped; file %d records, %d dropped" % (
    len(r0), sum(r["drops"] for r in r0), len(r1), sum(r["drops"] for r in r1)))
for n in names:
    e, c = execs.get("probe-" + n), creates.get("probe-" + n)
    print("%-22s exec probe %s, create probe %s" % (n, "reported" if e else "MISSING", "reported" if c else "MISSING"))
for ns in ("pidns", "netns", "userns"):
    e = execs.get("probe-" + ns)
    print("unshare %-8s exec of /bin/true probe-%s: %s" % (ns, ns, "pid %d (initial namespace)" % e["pid"] if e else "MISSING"))
# The bent connections: what each report says.
for r in r1:
    if r["kind"] in ("connect", "tcp_syn", "egress"):
        d = match.decode_net(r)
        if d.get("dst") in ("1.1.1.1", "1.0.0.1"):
            print("%-8s pser %-5s %s" % (r["kind"], r["pser"], {k: v for k, v in d.items() if k != "netns"}))
