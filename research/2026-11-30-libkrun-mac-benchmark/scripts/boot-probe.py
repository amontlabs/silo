"""Where a boot's time to the first SSH command goes. Boots BOOTS fresh clones of the base disk
(no network), and from the helper's start tries, every 0.2 s, to read sshd's banner and, once it
answers, to run `true` over SSH (a fresh connection each try, each try timed). Then reads, from
the guest, the monotonic times at which the units on the way to a login started and finished.

    python3 -I boot-probe.py BOOTS OUT

One JSON line per boot to OUT/boots.jsonl, the guest's view in OUT/boot-N.txt. Holds the measuring
lock for each boot.
"""
import json, os, shutil, socket, subprocess, sys, time

R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
B = "/tmp/sb1"
N, OUT = int(sys.argv[1]), sys.argv[2]
os.makedirs(OUT, exist_ok=True)


def ssh_args(d, timeout=5):
    return ["ssh", "-F", "/dev/null", "-q", "-i", B + "/key/id", "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=%d" % timeout,
            "-o", "ProxyCommand=nc -U %s/ssh.sock" % d, "silo@bench"]


for k in range(N):
    lock = subprocess.Popen(["bash", "-c", ". %s/scripts/lock.sh; LOCK_TAG=sb1; lock_take 'boot probe'; echo held; read x; lock_drop" % R],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    assert lock.stdout.readline().strip() == "held"
    d = B + "/vm/probe"
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    subprocess.run(["cp", "-c", B + "/vm/base/disk.raw", d + "/disk.raw"], check=True)
    load = float(subprocess.run(["sysctl", "-n", "vm.loadavg"], capture_output=True, text=True).stdout.split()[1])
    t0 = time.monotonic()
    hp = subprocess.Popen([B + "/helper-out/bin/bench-helper", "--kernel", B + "/img/Image", "--initrd", B + "/img/initrd",
                           "--disk", d + "/disk.raw", "--ssh-sock", d + "/ssh.sock", "--ctl-sock", d + "/ctl.sock",
                           "--cpus", "8", "--mem", "8192", "--balloon", "replace", "--sync", "full"],
                          stdout=open(d + "/helper.log", "w"), stderr=subprocess.STDOUT)
    banner = None
    tries = []
    while time.monotonic() - t0 < 120:
        if banner is None:
            try:
                s = socket.socket(socket.AF_UNIX)
                s.settimeout(1)
                s.connect(d + "/ssh.sock")
                if s.recv(64).startswith(b"SSH-"):
                    banner = time.monotonic() - t0
                s.close()
            except OSError:
                pass
            if banner is None:
                time.sleep(0.05)
                continue
        a = time.monotonic()
        r = subprocess.run(ssh_args(d) + ["true"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        tries.append({"start_s": round(a - t0, 3), "took_s": round(time.monotonic() - a, 3), "rc": r.returncode,
                      "err": r.stderr.strip()[-120:]})
        if r.returncode == 0:
            break
        time.sleep(0.2)
    view = subprocess.run(ssh_args(d, 30) + [
        "systemctl is-system-running --wait; systemd-analyze; "
        "systemctl show -p ActiveEnterTimestampMonotonic -p InactiveExitTimestampMonotonic "
        "systemd-user-sessions.service systemd-logind.service user@1000.service user-runtime-dir@1000.service "
        "sshd-vsock.socket multi-user.target cloud-init.target 2>/dev/null; "
        "sudo journalctl -b -o short-monotonic --no-pager | grep -E 'sshd|pam_|session opened|nologin|Accepted' | head -20"],
        capture_output=True, text=True, stdin=subprocess.DEVNULL).stdout
    open("%s/boot-%d.txt" % (OUT, k), "w").write(view)
    row = {"boot": k, "load": load, "banner_s": banner and round(banner, 3), "tries": tries}
    print(json.dumps(row), flush=True)
    with open(OUT + "/boots.jsonl", "a") as f:
        f.write(json.dumps(row) + "\n")
    hp.kill(); hp.wait()
    shutil.rmtree(d, ignore_errors=True)
    lock.stdin.write("x\n"); lock.stdin.flush(); lock.wait()
