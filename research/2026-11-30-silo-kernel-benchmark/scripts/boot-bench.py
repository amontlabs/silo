#!/usr/bin/env python3
"""Cold boot, measured from the host in milliseconds, interleaved by round.

    boot-bench.py ROUNDS OUT [ARM...]      (arms: ubuntu base lsm; default all three)

An arm KERNEL@DISK boots a clone of $B/vm/DISK/disk.raw instead of the base disk (prep-trim.sh).

Each round boots one fresh APFS clone of the base disk per arm, in an order that rotates every
round, with the network (gvproxy) and every device Silo's helper adds. For each boot, from the
moment silo-boot is started:
  built     libkrun has built the machine (kernel and initrd loaded), from silo-boot's times.json
  banner    the guest's sshd sent its banner over vsock (the socket unit answered)
  ssh       the first `ssh true` returned 0: a login that ran a command
  running   `systemctl is-system-running --wait` returned, and what it said
  off       after the control socket's `shutdown` (libkrun's GPIO key), the process exited
and from inside: `systemd-analyze` (kernel and userspace) and any failed units. Holds the shared
measurement lock for the whole loop. One JSON line per boot in OUT/boots.jsonl.
"""
import json, os, socket, subprocess, sys, time

R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
B = "/tmp/sb3"
LOCK = "/tmp/silo-bench-measure.lock"
ROUNDS, OUT = int(sys.argv[1]), sys.argv[2]
ARMS = sys.argv[3:] or ["ubuntu", "base", "lsm"]


def sh(cmd, **kw):
    return subprocess.run(["bash", "-c", f"export B={B} R={R}; . {R}/scripts/vm.sh; {cmd}"], capture_output=True, text=True, **kw)


def loadavg():
    return float(subprocess.run(["sysctl", "-n", "vm.loadavg"], capture_output=True, text=True).stdout.split()[1])


def lock_take():
    while True:
        try:
            os.mkdir(LOCK)
            with open(f"{LOCK}/owner", "w") as f:
                f.write(f"{os.getpid()} sb3\n")
            return
        except FileExistsError:
            try:
                pid = int(open(f"{LOCK}/owner").read().split()[0])
                os.kill(pid, 0)
            except ProcessLookupError:
                subprocess.run(["rm", "-rf", LOCK])
                continue
            except (FileNotFoundError, ValueError, IndexError):
                pass
            time.sleep(0.2)


def lock_drop():
    try:
        if open(f"{LOCK}/owner").read().split()[:2] == [str(os.getpid()), "sb3"]:
            subprocess.run(["rm", "-rf", LOCK])
    except FileNotFoundError:
        pass


def banner(path):
    s = socket.socket(socket.AF_UNIX)
    s.settimeout(0.3)
    try:
        s.connect(path)
        return s.recv(64).startswith(b"SSH-")
    except OSError:
        return False
    finally:
        s.close()


def ssh_probe(v):
    return subprocess.run(
        ["ssh", "-F", "/dev/null", "-q", "-i", f"{B}/key/id", "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
         "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=5",
         "-o", "ControlMaster=no", "-o", f"ProxyCommand=nc -U {v}/ssh.sock", "silo@bench", "true"],
        stdin=subprocess.DEVNULL, capture_output=True).returncode == 0


def boot(r, arm):
    # An arm is KERNEL or KERNEL@DISK, DISK naming $B/vm/DISK/disk.raw (default: base).
    kernel, _, disk = arm.partition("@")
    name = f"bb-{kernel}"
    v = f"{B}/vm/{name}"
    sh(f"vm_clone {name} {disk or 'base'}; vm_net {name}")
    args = sh(f"vm_args {kernel}").stdout.split()
    cmdline = sh(f"vm_cmdline {kernel}").stdout.strip()
    for f in ("ssh.sock", "ctl.sock"):
        try:
            os.unlink(f"{v}/{f}")
        except FileNotFoundError:
            pass
    os.makedirs(f"{v}/out", exist_ok=True)
    load0 = loadavg()
    log = open(f"{v}/out/boot.log", "w")
    t0 = time.time()
    p = subprocess.Popen([f"{R}/launcher/target/release/silo-boot", *args, "--cmdline", cmdline, "--disk", f"{v}/disk.raw",
                          "--net-sock", f"{v}/net.sock", "--ssh-sock", f"{v}/ssh.sock", "--ctl-sock", f"{v}/ctl.sock",
                          "--out", f"{v}/out", "--cpus", "8", "--mem", "8192"], stdout=log, stderr=log)
    d = {"round": r, "arm": arm, "load0": load0}
    while not os.path.exists(f"{v}/ssh.sock") and time.time() - t0 < 10:
        time.sleep(0.002)
    while time.time() - t0 < 120 and p.poll() is None:
        if banner(f"{v}/ssh.sock"):
            d["banner"] = time.time() - t0
            break
        time.sleep(0.005)
    while "banner" in d and time.time() - t0 < 120 and p.poll() is None:
        if ssh_probe(v):
            d["ssh"] = time.time() - t0
            break
        time.sleep(0.01)
    if "ssh" not in d:
        d["error"] = "no ssh"
        p.kill()
        p.wait()
        sh(f"vm_stop {name}")
        return d
    st = sh(f"vm_ssh {name} 'systemctl is-system-running --wait' < /dev/null")
    d["running"] = time.time() - t0
    d["state"] = st.stdout.strip()
    try:
        t = json.load(open(f"{v}/out/times.json"))
        d["built"] = t["built_ns"] / 1e9 - t0
    except (OSError, ValueError, KeyError):
        pass
    info = sh(f"vm_ssh {name} 'uname -r; systemd-analyze | head -1; systemctl --failed --no-legend --plain | cut -d\" \" -f1' < /dev/null").stdout.splitlines()
    d["kernel"] = info[0] if info else ""
    d["analyze"] = info[1] if len(info) > 1 else ""
    d["failed"] = [x for x in info[2:] if x]
    sh(f"ssh -O exit -o ControlPath={v}/cm.sock x")
    ts = time.time()
    sh(f"vm_ctl {name} shutdown")
    try:
        d["exit_code"] = p.wait(timeout=60)
        d["off"] = time.time() - ts
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()
        d["off"] = None
        d["exit_code"] = "killed after 60 s"
    sh(f"[ -f {v}/gvproxy.pid ] && kill $(cat {v}/gvproxy.pid)")
    d["load1"] = loadavg()
    os.makedirs(f"{OUT}/console", exist_ok=True)
    subprocess.run(["cp", f"{v}/out/console.log", f"{OUT}/console/r{r}-{arm}.log"])
    subprocess.run(["rm", "-rf", v])
    return d


os.makedirs(OUT, exist_ok=True)
lock_take()
try:
    for r in range(1, ROUNDS + 1):
        for k in range(len(ARMS)):
            arm = ARMS[(k + r) % len(ARMS)]
            d = boot(r, arm)
            with open(f"{OUT}/boots.jsonl", "a") as f:
                f.write(json.dumps(d) + "\n")
            print(f"r{r} {arm:6} banner {d.get('banner', 0):6.3f} ssh {d.get('ssh', 0):6.3f} running {d.get('running', 0):6.3f} "
                  f"{d.get('state', '')} off {d.get('off') or 0:5.2f} load {d['load0']:.1f} {d.get('analyze', '')} {d.get('failed', '')}",
                  flush=True)
finally:
    lock_drop()
