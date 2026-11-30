"""Cold fork from a running, dirty disk (linux-vm-engine #2, K06), timed to the millisecond.

    python3 -I fork.py ITERATIONS OUT [FIRST]

A source computer boots from a clone of the base disk and keeps writing (files rewritten without
fsync, an fsync every tenth, small files made and removed). Each iteration, in alternating
order, forks it one of two ways:
  live    clonefile() of its disk while it runs
  paused  krun_vmm_handle_pause, wait until the helper's CPU time stops, clonefile(), resume
then gives the fork a fresh identity and boots it:
  machine-id  systemd.machine_id= on the kernel command line
  hostname    systemd.hostname=
  MAC         a new locally administered address on its own gvproxy
  SSH host key  silo-fork-identity.service (in the base disk) makes a new ed25519 key when the
              command line carries a silo.fork= token it has not seen, before sshd starts
Times, from the fork request: the clone done, the fork's helper started, SSH's banner on its
vsock socket, the output of the first command over SSH (`echo ready`) received, and that ssh
process ended (later: its ProxyCommand, `nc -U`, holds on until libkrun closes the socket). Then (untimed) the fork's identity is read
and compared with the source's, a marker the source wrote and synced before the request is
looked for, and the fork is cut off (kill -9). One JSON line per fork to OUT/forks.jsonl.
Holds the measuring lock from the source's boot to the end.
"""
import ctypes, json, os, random, shutil, socket, subprocess, sys, time, uuid

R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
B = "/tmp/sb1"
HELPER = B + "/helper-out/bin/bench-helper"
CMDLINE = "root=LABEL=cloudimg-rootfs ro console=hvc0"
N, OUT = int(sys.argv[1]), sys.argv[2]
FIRST = int(sys.argv[3]) if len(sys.argv) > 3 else 0  # to continue a run that stopped
os.makedirs(OUT, exist_ok=True)
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
proc = ctypes.CDLL("/usr/lib/libproc.dylib")


class RUsageV4(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [("f%d" % i, ctypes.c_uint64) for i in range(35)]


def cpu_ticks(pid):
    r = RUsageV4()
    proc.proc_pid_rusage(pid, 4, ctypes.byref(r))
    return r.f0 + r.f1  # user + system, in mach absolute time units (41.67 ns on Apple silicon)


def sh(cmd, **kw):
    return subprocess.run(cmd, shell=True, capture_output=True, text=True, **kw)


def ssh_args(d):
    return ["ssh", "-F", "/dev/null", "-q", "-i", B + "/key/id", "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=5",
            "-o", "ProxyCommand=nc -U %s/ssh.sock" % d, "silo@bench"]


class Hung:
    """What ssh() returns for a connection that did not answer in time."""
    returncode, stdout, stderr = -1, "", "no answer"


def ssh(d, cmd, timeout=60):
    try:
        return subprocess.run(ssh_args(d) + [cmd], capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=timeout)
    except subprocess.TimeoutExpired:
        print("ssh to %s: no answer within %d s: %s" % (d, timeout, cmd[:60]), flush=True)
        return Hung()


def ctl(d, cmd):
    s = socket.socket(socket.AF_UNIX)
    s.connect(d + "/ctl.sock")
    s.sendall((cmd + "\n").encode())
    a = s.recv(256).decode().strip()
    s.close()
    return a


def gvproxy(d):
    p = subprocess.Popen([B + "/bin/gvproxy", "-listen-vfkit", "unixgram://%s/net.sock" % d, "-mtu", "1500",
                          "-ssh-port", "-1", "-log-file", d + "/gvproxy.log"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    while not os.path.exists(d + "/net.sock"):
        time.sleep(0.005)
    return p


def boot(d, extra):
    for f in ("ssh.sock", "ctl.sock"):
        if os.path.exists(os.path.join(d, f)):
            os.unlink(os.path.join(d, f))
    return subprocess.Popen([HELPER, "--kernel", B + "/img/Image", "--initrd", B + "/img/initrd", "--disk", d + "/disk.raw",
                             "--ssh-sock", d + "/ssh.sock", "--ctl-sock", d + "/ctl.sock", "--console", d + "/console.log",
                             "--cpus", "8", "--mem", "8192", "--balloon", "replace", "--sync", "full"] + extra,
                            stdout=open(d + "/helper.log", "w"), stderr=subprocess.STDOUT)


def banner(d, deadline):
    """Waits until the guest's sshd sends its banner through the vsock socket."""
    while time.monotonic() < deadline:
        try:
            s = socket.socket(socket.AF_UNIX)
            s.settimeout(1)
            s.connect(d + "/ssh.sock")
            b = s.recv(64)
            s.close()
            if b.startswith(b"SSH-"):
                return True
        except OSError:
            pass
        time.sleep(0.02)
    return False


def first_output(d, t0, deadline):
    """Runs `echo ready` over a fresh SSH connection. Returns the times, from t0, at which "ready"
    arrived and at which the ssh process ended, or None for one that did not happen."""
    p = subprocess.Popen(ssh_args(d) + ["echo ready"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                         stdin=subprocess.DEVNULL, text=True)
    got = None
    while time.monotonic() < deadline:
        line = p.stdout.readline()
        if not line:
            break
        if line.strip() == "ready":
            got = time.monotonic() - t0
            break
    try:
        p.wait(timeout=max(1, deadline - time.monotonic()))
        ended = time.monotonic() - t0
    except subprocess.TimeoutExpired:
        p.kill(); p.wait(); ended = None
    return got, ended, p.returncode


def identity(d):
    r = ssh(d, "cat /etc/machine-id; hostname; cat /sys/class/net/eth0/address; "
               "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | cut -d' ' -f2; cat ~/marker 2>/dev/null || echo none")
    got = r.stdout.split("\n")[:5]
    return got if len(got) == 5 else []


def loadavg():
    return float(sh("sysctl -n vm.loadavg").stdout.split()[1])


# The lock is taken before the source boots: its writing loads the Mac.
lock = subprocess.Popen(["bash", "-c", ". %s/scripts/lock.sh; LOCK_TAG=sb1; lock_take 'fork loop'; echo held; read x; lock_drop" % R],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
assert lock.stdout.readline().strip() == "held"
src = B + "/vm/fsrc"
shutil.rmtree(src, ignore_errors=True)
os.makedirs(src)
sh("cp -c %s/vm/base/disk.raw %s/disk.raw" % (B, src))
gsrc = gvproxy(src)
psrc = boot(src, ["--net-sock", src + "/net.sock", "--mac", "5a:94:ef:00:00:01"])
assert banner(src, time.monotonic() + 120), "source did not boot"
time.sleep(1)
ssh(src, "true")
parent = identity(src)
# The source's work: rewrite 64 files of 1 MiB without fsync, fsync every tenth, and churn small files.
ssh(src, "nohup python3 -c '\n"
         "import os, random\n"
         "os.makedirs(\"w/s\", exist_ok=True); i = 0\n"
         "while True:\n"
         "    with open(\"w/f%d\" % (i % 64), \"wb\") as f:\n"
         "        f.write(os.urandom(1 << 20))\n"
         "        if i % 10 == 0: f.flush(); os.fsync(f.fileno())\n"
         "    p = \"w/s/%d\" % (i % 500)\n"
         "    open(p, \"w\").write(\"x\" * 100) if i % 2 else (os.path.exists(p) and os.unlink(p))\n"
         "    i += 1\n"
         "' > /dev/null 2>&1 &")
time.sleep(10)
# Field 7 of /sys/block/vda/stat counts 512-byte sectors written; the writer is checked to run.
rate = ssh(src, "pgrep -c -x python3; a=$(awk '{print $7}' /sys/block/vda/stat); sleep 5; b=$(awk '{print $7}' /sys/block/vda/stat); "
                "echo $(( (b - a) * 512 / 5 / 1048576 ))").stdout.split()
print("source: %s writer process(es), %s MiB/s written to its disk over 5 s; parent identity %s" % (rate[0], rate[-1], parent), flush=True)

try:
    for i in range(FIRST, N):
        for mode in (("live", "paused") if i % 2 == 0 else ("paused", "live")):
            d = "%s/vm/f%d%s" % (B, i, mode[0])
            shutil.rmtree(d, ignore_errors=True)
            os.makedirs(d)
            tag = "%d-%s-%s" % (i, mode, uuid.uuid4().hex[:6])
            ssh(src, "echo %s > ~/marker && sync ~/marker" % tag)
            mid, tok = uuid.uuid4().hex, uuid.uuid4().hex[:16]
            mac = "5a:94:ef:%02x:%02x:%02x" % (random.randrange(256), random.randrange(256), random.randrange(256))
            load = loadavg()
            t0 = time.monotonic()
            pause_ms = settle_ms = None
            if mode == "paused":
                assert ctl(src, "pause") == "ok"
                t_req = time.monotonic()
                last, still = cpu_ticks(psrc.pid), 0
                while time.monotonic() - t_req < 0.5:
                    time.sleep(0.002)
                    c = cpu_ticks(psrc.pid)
                    still = still + 1 if c - last < 12000 else 0  # under 0.5 ms of CPU in 2 ms
                    last = c
                    if still >= 5:
                        break
                settle_ms = (time.monotonic() - t_req) * 1e3
            rc = libc.clonefile((src + "/disk.raw").encode(), (d + "/disk.raw").encode(), 0)
            assert rc == 0, os.strerror(ctypes.get_errno())
            t_clone = time.monotonic()
            if mode == "paused":
                assert ctl(src, "resume") == "ok"
                pause_ms = (time.monotonic() - t0) * 1e3
            gv = gvproxy(d)
            t_net = time.monotonic()
            hp = boot(d, ["--net-sock", d + "/net.sock", "--mac", mac, "--cmdline",
                          "%s systemd.machine_id=%s systemd.hostname=fork%d silo.fork=%s" % (CMDLINE, mid, i, tok)])
            t_spawn = time.monotonic()
            ok = banner(d, t0 + 120)
            t_banner = time.monotonic()
            cmd_s, exit_s, rc = first_output(d, t0, t0 + 120) if ok else (None, None, None)
            got = identity(d) if ok else []
            rec = ssh(d, "sudo dmesg | grep -ciE 'EXT4-fs.*(recover|orphan)'; systemctl is-system-running --wait").stdout.split() if ok else []
            dm = ssh(d, "sudo dmesg | grep -iE 'EXT4-fs \\(vda1\\)' | head -4").stdout.strip() if ok else ""
            sa = ssh(d, "systemd-analyze 2>/dev/null | head -1; systemd-analyze blame --no-pager 2>/dev/null | grep -E 'silo-fork-identity|sshd-vsock'").stdout.strip() if ok else ""
            row = {"i": i, "mode": mode, "load": load, "ok": bool(ok and cmd_s is not None and len(got) == 5),
                   "clone_ms": round((t_clone - t0) * 1e3, 2), "settle_ms": settle_ms and round(settle_ms, 2),
                   "source_paused_ms": pause_ms and round(pause_ms, 2),
                   "net_ms": round((t_net - t_clone) * 1e3, 2), "spawn_ms": round((t_spawn - t0) * 1e3, 2),
                   "banner_ms": round((t_banner - t0) * 1e3, 1), "ssh_cmd_ms": cmd_s and round(cmd_s * 1e3, 1),
                   "ssh_exit_ms": exit_s and round(exit_s * 1e3, 1), "ssh_rc": rc,
                   "identity": got, "want": [mid, "fork%d" % i, mac, "new key", tag],
                   "machine_id_new": bool(got) and got[0] == mid and got[0] != parent[0],
                   "hostname_new": bool(got) and got[1] == "fork%d" % i,
                   "mac_new": bool(got) and got[2] == mac,
                   "hostkey_new": bool(got) and got[3] != parent[3],
                   "marker_found": bool(got) and got[4] == tag,
                   "ext4_recovery_lines": rec[0] if rec else None, "systemd": rec[1] if len(rec) > 1 else None, "ext4_log": dm, "boot_analyze": sa}
            print(json.dumps(row), flush=True)
            with open(OUT + "/forks.jsonl", "a") as f:
                f.write(json.dumps(row) + "\n")
            hp.kill(); hp.wait(); gv.kill(); gv.wait()
            shutil.rmtree(d, ignore_errors=True)
finally:
    lock.stdin.write("x\n"); lock.stdin.flush(); lock.wait()
    psrc.kill(); gsrc.kill()
    shutil.rmtree(src, ignore_errors=True)
