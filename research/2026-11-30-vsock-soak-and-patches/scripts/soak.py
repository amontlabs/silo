#!/usr/bin/env python3
"""Soak test of libkrun's vsock way in: guest vsock ports mapped to Unix sockets on the Mac, as
`linux-vm-engine`'s spec reaches SSH (guest port 22). Run with `python3 -I`.

    soak.py boots OUT N [--source] [--raw-per-boot K]
        N fresh boots (or, with --source, N cold forks of a running source computer's disk, live
        and paused in turn, as 2026-11-30-libkrun-mac-benchmark's fork.py made them). In each:
        the banner probe loop (connect to port 22, read 64 bytes, every 20 ms, until sshd
        answers), `ssh echo ready`, then the five SSH commands of fork.py, then K raw
        connections of every kind, 8 at a time; then an orderly stop.
    soak.py raw OUT N --conc 1,8,32 [--kinds ...]
        One computer; N raw connections in each concurrency, the kinds mixed.
    soak.py ssh OUT N --conc 1,4,8
        One computer; N SSH connections (`ssh ... echo ok`, ProxyCommand nc -U) per concurrency.

Every connection is one JSON line in OUT/conns.jsonl; a connection that has not finished within
its deadline (raw 10 s, SSH 30 s) is a hang, and the harness saves what the helper and the guest
hold at that moment under OUT/hang-*. OUT/summary.json has the percentiles, the hangs, and the
helper's open descriptors and phys_footprint over the run. The environment picks the build:
HELPER (soak-helper), HELPER_ARGS (more of its arguments, e.g. --ignore-sigpipe), GVPROXY,
RUST_LOG (passed to libkrun), CMDLINE_EXTRA (appended to the guest kernel's command line),
GV_MTU and GV_ARGS (gvproxy's MTU, 1500 by default, and more of its arguments), SOAK_VM (the
computer's name for raw and ssh, s0 by default), LOCK=0 to run without the shared measuring lock.

The raw kinds, against scripts/guest-vsock-server.py in the guest:
    echo     5000  send 1 B..16 KiB, read it back, close (the Mac closes first)
    banner   5001  read the guest's banner first (as with sshd), then echo, close
    gclose   5002  read "BYE n", then EOF (the guest closes first)
    bulk     5003  ask for 64 KiB..2 MiB, read it to EOF, check every byte
    abort    5001  connect and close at once, before the guest answers
    abortrx  5000  send 4 KiB and close without reading the echo
    slow     5004  banner after 30 ms, then echo
    sshbanner 22   read sshd's banner and close (fork.py's probe)
"""
import argparse, asyncio, ctypes, json, os, random, shutil, signal, socket, subprocess, sys, time, uuid

B = os.environ.get("B", "/tmp/silo-r1-vsock")
HELPER = os.environ.get("HELPER", B + "/soak-base/bin/soak-helper")
GVPROXY = os.environ.get("GVPROXY", B + "/bin/gvproxy-stock")
KEY = B + "/key/id"
CMDLINE = "root=LABEL=cloudimg-rootfs ro console=hvc0"
PORTS = {"echo": 5000, "banner": 5001, "gclose": 5002, "bulk": 5003, "abort": 5001, "abortrx": 5000,
         "slow": 5004, "sshbanner": 22}
RAW_DEADLINE, SSH_DEADLINE = 10.0, 30.0
LOCK = "/tmp/silo-bench-measure.lock"

libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
libc = ctypes.CDLL(None, use_errno=True)


class RUsageV4(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [("f%d" % i, ctypes.c_uint64) for i in range(35)]


def helper_stats(pid):
    """The helper's open descriptors and phys_footprint (MiB), or None when it is gone."""
    n = libproc.proc_pidinfo(pid, 1, 0, None, 0)  # PROC_PIDLISTFDS: the buffer size it needs
    if n <= 0:
        return None
    buf = ctypes.create_string_buffer(n)
    got = libproc.proc_pidinfo(pid, 1, 0, buf, n)
    r = RUsageV4()
    libproc.proc_pid_rusage(pid, 4, ctypes.byref(r))
    return {"fds": got // 8, "footprint_mib": round(r.f7 / (1 << 20), 1)}


def loadavg():
    return float(subprocess.run(["sysctl", "-n", "vm.loadavg"], capture_output=True, text=True).stdout.split()[1])


class Lock:
    """The measuring lock the benchmark agents share (research/2026-11-30-libkrun-mac-benchmark/
    scripts/lock.sh): a directory, its owner file naming a live process."""

    def __init__(self, what):
        self.what, self.held = what, False

    def __enter__(self):
        if os.environ.get("LOCK", "1") == "0":
            return self
        t0, last = time.monotonic(), 0
        while True:
            try:
                os.mkdir(LOCK)
                break
            except FileExistsError:
                pass
            try:
                pid = open(LOCK + "/owner").read().split()[0]
                os.kill(int(pid), 0)
            except (OSError, ValueError, IndexError) as e:
                if isinstance(e, ProcessLookupError):
                    shutil.rmtree(LOCK, ignore_errors=True)
                    continue
            if time.monotonic() - last > 60:
                last = time.monotonic()
                print("lock: waiting", flush=True)
            time.sleep(0.002)
        with open(LOCK + "/owner", "w") as f:
            f.write("%d silo-r1-vsock %s\n" % (os.getpid(), self.what))
        self.held = True
        print("lock: taken after %.0f s, load %.2f" % (time.monotonic() - t0, loadavg()), flush=True)
        return self

    def __exit__(self, *a):
        if self.held and open(LOCK + "/owner").read().startswith("%d " % os.getpid()):
            shutil.rmtree(LOCK, ignore_errors=True)
        self.held = False


class VM:
    """One computer: a clone of a disk, its gvproxy, soak-helper; every socket in its folder."""

    def __init__(self, name, disk, cmdline=CMDLINE, net=True, cpus=4, mem=4096, extra=()):
        self.name, self.d = name, B + "/vm/" + name
        shutil.rmtree(self.d, ignore_errors=True)
        os.makedirs(self.d)
        t = time.monotonic()
        if subprocess.run(["cp", "-c", disk, self.d + "/disk.raw"]).returncode:
            raise RuntimeError("clone failed")
        self.clone_ms = (time.monotonic() - t) * 1e3
        self.cmdline, self.net, self.cpus, self.mem, self.extra = cmdline, net, cpus, mem, list(extra)
        self.gv = self.hp = None

    def sock(self, port):
        return self.d + ("/ssh.sock" if port == 22 else "/v%d.sock" % port)

    def start(self):
        cmdline = (self.cmdline + " " + os.environ.get("CMDLINE_EXTRA", "")).strip()
        args = [HELPER, "--kernel", B + "/img/Image", "--initrd", B + "/img/initrd", "--disk", self.d + "/disk.raw",
                "--ssh-sock", self.sock(22), "--ctl-sock", self.d + "/ctl.sock", "--cmdline", cmdline,
                "--cpus", str(self.cpus), "--mem", str(self.mem), "--balloon", "replace", "--sync", "full"]
        for p in (5000, 5001, 5002, 5003, 5004):
            args += ["--vsock-port", "%d:%s" % (p, self.sock(p))]
        if self.net:
            self.gv = subprocess.Popen([GVPROXY, "-listen-vfkit", "unixgram://%s/net.sock" % self.d,
                                        "-mtu", os.environ.get("GV_MTU", "1500"), "-ssh-port", "-1",
                                        "-log-file", self.d + "/gvproxy.log"] + os.environ.get("GV_ARGS", "").split(),
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            while not os.path.exists(self.d + "/net.sock"):
                time.sleep(0.005)
            args += ["--net-sock", self.d + "/net.sock", "--mac",
                     "5a:94:ef:%02x:%02x:%02x" % (random.randrange(256), random.randrange(256), random.randrange(256))]
        self.t_start = time.monotonic()
        self.hp = subprocess.Popen(args + os.environ.get("HELPER_ARGS", "").split() + self.extra, stdout=open(self.d + "/helper.log", "w"), stderr=subprocess.STDOUT)
        return self

    def ctl(self, cmd):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(30)
        s.connect(self.d + "/ctl.sock")
        s.sendall((cmd + "\n").encode())
        a = s.recv(512).decode().strip()
        s.close()
        return a

    def stop(self):
        """libkrun's orderly stop; kill -9 after 30 s. Returns the seconds it took, or None if killed."""
        t = time.monotonic()
        try:
            self.ctl("shutdown")
            self.hp.wait(timeout=30)
            took = time.monotonic() - t
        except Exception:
            self.hp.kill()
            self.hp.wait()
            took = None
        if self.gv:
            self.gv.kill()
            self.gv.wait()
        return took


def ssh_child():
    """Runs in each ssh child before exec: SIGHUP at its default, so the ProxyCommand (nc -U) dies
    with ssh as it does in a terminal, even when this harness runs under nohup (which leaves nc
    waiting for libkrun to close its socket). SSH_SIGHUP=inherit keeps the harness's disposition."""
    if os.environ.get("SSH_SIGHUP", "default") == "default":
        signal.signal(signal.SIGHUP, signal.SIG_DFL)


def ssh_args(vm, cmd):
    return ["ssh", "-F", "/dev/null", "-q", "-i", KEY, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=5",
            "-o", "ProxyCommand=nc -U %s" % vm.sock(22), "silo@soak", cmd]


async def guest_state(vm, tag, out):
    """What the guest holds: its vsock sockets and sshd's journal, through a new SSH connection."""
    try:
        p = await asyncio.create_subprocess_exec(
            *ssh_args(vm, "sudo ss -a --vsock -e -p 2>&1 | head -60; echo ===; sudo journalctl -b --no-pager -n 80 "
                          "-u 'sshd-vsock@*' -u sshd-vsock.socket -u vsock-test 2>&1 | tail -80"),
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT, stdin=asyncio.subprocess.DEVNULL,
            start_new_session=True, preexec_fn=ssh_child)
        o, _ = await asyncio.wait_for(p.communicate(), 20)
        text = o.decode(errors="replace")
    except Exception as e:  # the guest's state is a bonus: a hang may make SSH itself hang
        text = "no guest state: %r" % e
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except Exception:
            pass
    with open(out + "/hang-%s-guest.txt" % tag, "w") as f:
        f.write(text)


def host_state(vm, tag, out, rec):
    lsof = subprocess.run(["lsof", "-nP", "-p", str(vm.hp.pid)], capture_output=True, text=True).stdout
    with open(out + "/hang-%s-host.txt" % tag, "w") as f:
        f.write(json.dumps(rec) + "\n\nhelper's descriptors (lsof):\n" + lsof)


class Run:
    def __init__(self, out):
        self.out = out
        os.makedirs(out, exist_ok=True)
        self.f = open(out + "/conns.jsonl", "a")
        self.hangs = []
        self.samples = []

    def record(self, rec):
        self.f.write(json.dumps(rec) + "\n")
        self.f.flush()

    async def hang(self, vm, rec):
        tag = "%d-%s" % (len(self.hangs), rec["k"])
        rec["hang_tag"] = tag
        self.hangs.append(rec)
        print("HANG %s: %s" % (tag, json.dumps(rec)), flush=True)
        host_state(vm, tag, self.out, rec)
        await guest_state(vm, tag, self.out)

    def sample(self, vm, what):
        s = helper_stats(vm.hp.pid)
        if s:
            s.update(what=what, vm=vm.name, t=round(time.time(), 3))
            self.samples.append(s)
            with open(self.out + "/helper-samples.jsonl", "a") as f:
                f.write(json.dumps(s) + "\n")


async def read_exactly(r, n):
    return await r.readexactly(n)


async def raw_one(run, vm, kind, i, extra=None):
    """One raw connection of `kind`. Returns its record; a hang is recorded and reported."""
    port = PORTS[kind]
    rec = {"k": kind, "vm": vm.name, "i": i, "wall": round(time.time(), 6)}
    rec.update(extra or {})
    t0 = time.monotonic()
    stage = "connect"
    w = None
    try:
        async def body():
            nonlocal stage, w
            r, w = await asyncio.open_unix_connection(vm.sock(port), limit=1 << 22)
            rec["connect_ms"] = round((time.monotonic() - t0) * 1e3, 3)
            if kind == "abort":
                w.transport.abort()
                return True
            if kind in ("banner", "slow", "sshbanner"):
                stage = "banner"
                line = await r.readline()
                rec["first_ms"] = round((time.monotonic() - t0) * 1e3, 3)
                if not (line.startswith(b"BANNER ") or line.startswith(b"SSH-")):
                    rec["got"] = line[:40].decode(errors="replace")
                    return False
                if kind == "sshbanner":
                    w.close()
                    return True
            if kind in ("echo", "banner", "slow", "abortrx"):
                stage = "echo"
                n = 4096 if kind == "abortrx" else random.choice((1, 64, 1024, 4096, 16384))
                data = os.urandom(n)
                w.write(data)
                await w.drain()
                if kind == "abortrx":
                    w.transport.abort()
                    return True
                back = await r.readexactly(n)
                rec.setdefault("first_ms", round((time.monotonic() - t0) * 1e3, 3))
                if back != data:
                    rec["got"] = "echo differs"
                    return False
                w.close()
                return True
            if kind == "gclose":
                stage = "eof"
                data = await r.read()
                rec["first_ms"] = round((time.monotonic() - t0) * 1e3, 3)
                w.close()
                return data.startswith(b"BYE ")
            if kind == "bulk":
                n = random.choice((65536, 262144, 1 << 20, 2 << 20))
                w.write(b"%d\n" % n)
                await w.drain()
                stage = "bulk"
                data = await r.read()
                rec["first_ms"] = round((time.monotonic() - t0) * 1e3, 3)
                rec["bytes"] = len(data)
                w.close()
                pat = bytes(range(256)) * 256
                return len(data) == n and all(data[o:o + 65536] == pat[:min(65536, n - o)] for o in range(0, n, 65536))
            raise ValueError(kind)

        ok = await asyncio.wait_for(body(), RAW_DEADLINE)
        rec["ok"] = bool(ok)
    except asyncio.TimeoutError:
        rec["ok"], rec["hang"], rec["stage"] = False, True, stage
    except (OSError, asyncio.IncompleteReadError) as e:
        rec["ok"], rec["err"], rec["stage"] = False, repr(e)[:120], stage
    rec["ms"] = round((time.monotonic() - t0) * 1e3, 3)
    if rec.get("hang"):
        await run.hang(vm, rec)
    if w is not None and not w.is_closing():
        w.transport.abort()
    run.record(rec)
    return rec


async def ssh_one(run, vm, cmd, i, label="ssh", expect=None, extra=None):
    rec = {"k": label, "vm": vm.name, "i": i, "wall": round(time.time(), 6)}
    rec.update(extra or {})
    t0 = time.monotonic()
    p = await asyncio.create_subprocess_exec(*ssh_args(vm, cmd), stdout=asyncio.subprocess.PIPE,
                                             stderr=asyncio.subprocess.PIPE, stdin=asyncio.subprocess.DEVNULL,
                                             start_new_session=True, preexec_fn=ssh_child)
    try:
        o, e = await asyncio.wait_for(p.communicate(), SSH_DEADLINE)
        rec["rc"] = p.returncode
        rec["ok"] = p.returncode == 0 and (expect is None or o.decode().strip() == expect)
        rec["out"] = o.decode(errors="replace")[:200]
        if e:
            rec["err"] = e.decode(errors="replace")[:200]
    except asyncio.TimeoutError:
        rec["ok"], rec["hang"] = False, True
    rec["ms"] = round((time.monotonic() - t0) * 1e3, 3)
    if rec.get("hang"):
        await run.hang(vm, rec)
        # ssh or its ProxyCommand (nc -U) still holds the pipes, so the group still exists.
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    await p.wait()
    run.record(rec)
    return rec


async def banner_wait(run, vm, deadline):
    """fork.py's probe: connect, read up to 64 bytes within 1 s, close; every 20 ms until SSH- arrives."""
    loop = asyncio.get_running_loop()
    tries = 0
    while time.monotonic() < deadline:
        tries += 1
        if vm.hp.poll() is not None:
            return None, tries
        try:
            s = socket.socket(socket.AF_UNIX)
            s.setblocking(False)
            await loop.sock_connect(s, vm.sock(22))
            b = await asyncio.wait_for(loop.sock_recv(s, 64), 1)
            s.close()
            if b.startswith(b"SSH-"):
                return time.monotonic(), tries
        except (OSError, asyncio.TimeoutError):
            s.close()
        await asyncio.sleep(0.02)
    return None, tries


async def first_output(vm, t0, deadline):
    """fork.py's first command: `echo ready` over a fresh SSH; the time it printed, and its end."""
    p = await asyncio.create_subprocess_exec(*ssh_args(vm, "echo ready"), stdout=asyncio.subprocess.PIPE,
                                             stderr=asyncio.subprocess.DEVNULL, stdin=asyncio.subprocess.DEVNULL,
                                             start_new_session=True, preexec_fn=ssh_child)
    got = ended = None
    try:
        line = await asyncio.wait_for(p.stdout.readline(), max(1, deadline - time.monotonic()))
        if line.strip() == b"ready":
            got = time.monotonic() - t0
        await asyncio.wait_for(p.wait(), max(1, deadline - time.monotonic()))
        ended = time.monotonic() - t0
    except asyncio.TimeoutError:
        try:
            os.killpg(p.pid, signal.SIGKILL)  # ssh has not exited, so its group exists
        except ProcessLookupError:
            pass
    await p.wait()
    return got, ended


async def raw_mixed(run, vm, n, conc, kinds, tag):
    """n raw connections, `conc` at a time, kinds drawn in turn from `kinds`."""
    nxt = [0]
    out = []

    async def worker():
        while nxt[0] < n:
            i = nxt[0]
            nxt[0] += 1
            out.append(await raw_one(run, vm, kinds[i % len(kinds)], i, {"phase": tag, "conc": conc}))

    await asyncio.gather(*(worker() for _ in range(conc)))
    return out


async def ssh_many(run, vm, n, conc, tag):
    nxt = [0]
    out = []

    async def worker():
        while nxt[0] < n:
            i = nxt[0]
            nxt[0] += 1
            out.append(await ssh_one(run, vm, "echo ok", i, "ssh", "ok", {"phase": tag, "conc": conc}))

    await asyncio.gather(*(worker() for _ in range(conc)))
    return out


ALL_KINDS = ["echo", "banner", "gclose", "bulk", "abort", "abortrx", "slow", "sshbanner"]
FORK_CMDS = [
    ("identity", "cat /etc/machine-id; hostname; cat /sys/class/net/eth0/address 2>/dev/null || echo -; "
                 "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | cut -d' ' -f2; echo end"),
    ("running", "sudo dmesg | grep -ciE 'EXT4-fs.*(recover|orphan)'; systemctl is-system-running --wait"),
    ("ext4log", "sudo dmesg | grep -iE 'EXT4-fs \\(vda1\\)' | head -4"),
    ("analyze", "systemd-analyze 2>/dev/null | head -1"),
]


async def boot_once(run, i, disk, cmdline, raw_per_boot, mode):
    vm = VM("b%d" % (i % 2), disk, cmdline=cmdline)
    hangs_before = len(run.hangs)
    t0 = time.monotonic()
    vm.start()
    row = {"boot": i, "mode": mode, "clone_ms": round(vm.clone_ms, 2), "load": loadavg()}
    t_banner, tries = await banner_wait(run, vm, t0 + 120)
    row["banner_ms"] = t_banner and round((t_banner - t0) * 1e3, 1)
    row["probes"] = tries
    if t_banner:
        got, ended = await first_output(vm, t0, t0 + 120)
        row["ready_ms"] = got and round(got * 1e3, 1)
        row["ready_exit_ms"] = ended and round(ended * 1e3, 1)
        run.record({"k": "ready", "vm": vm.name, "boot": i, "ok": got is not None, "ms": got and round(got * 1e3, 1),
                    "hang": got is None})
        for label, cmd in FORK_CMDS:
            r = await ssh_one(run, vm, cmd, i, "ssh-" + label, None, {"boot": i})
            row[label] = r["ms"] if r["ok"] else ("HANG" if r.get("hang") else "fail rc=%s" % r.get("rc"))
        run.sample(vm, "boot %d after ssh" % i)
        if raw_per_boot:
            rr = await raw_mixed(run, vm, raw_per_boot, 8, ALL_KINDS, "boot%d" % i)
            row["raw_ok"] = sum(1 for r in rr if r["ok"])
            row["raw_hang"] = sum(1 for r in rr if r.get("hang"))
        run.sample(vm, "boot %d end" % i)
    row["stop_s"] = vm.stop()
    row["hangs_so_far"] = len(run.hangs)
    print(json.dumps(row), flush=True)
    with open(run.out + "/boots.jsonl", "a") as f:
        f.write(json.dumps(row) + "\n")
    if len(run.hangs) > hangs_before or os.environ.get("KEEP_LOGS"):
        shutil.move(vm.d + "/helper.log", run.out + "/boot-%d-helper.log" % i)
    shutil.rmtree(vm.d, ignore_errors=True)
    return row


async def boots(args):
    run = Run(args.out)
    base = B + "/vm/base/disk.raw"
    src = None
    if args.source:
        src = VM("src", base)
        src.start()
        t, _ = await banner_wait(run, src, time.monotonic() + 120)
        assert t, "source did not boot"
        r = await ssh_one(run, src, "nohup python3 -c '\n"
                                    "import os, random\n"
                                    "os.makedirs(\"/home/silo/w\", exist_ok=True)\n"
                                    "b = os.urandom(1 << 20)\n"
                                    "n = 0\n"
                                    "while True:\n"
                                    "    with open(\"/home/silo/w/f%d\" % (n % 64), \"wb\") as f:\n"
                                    "        f.write(b)\n"
                                    "        if n % 10 == 0: os.fsync(f.fileno())\n"
                                    "    n += 1\n"
                                    "' > /dev/null 2>&1 &", 0, "ssh-writer")
        assert r["ok"], r
    with Lock("vsock soak: boots") if args.lock else _Null():
        for i in range(args.n):
            if src:
                mode = "paused" if i % 2 else "live"
                if mode == "paused":
                    assert src.ctl("pause") == "ok"
                    time.sleep(0.02)
                fork_disk = B + "/vm/src/disk-%d.raw" % i
                assert subprocess.run(["cp", "-c", src.d + "/disk.raw", fork_disk]).returncode == 0
                if mode == "paused":
                    assert src.ctl("resume") == "ok"
                cmdline = "%s systemd.machine_id=%s systemd.hostname=fork%d silo.fork=%s" % (
                    CMDLINE, uuid.uuid4().hex, i, uuid.uuid4().hex[:16])
                await boot_once(run, i, fork_disk, cmdline, args.raw_per_boot, mode)
                os.unlink(fork_disk)
            else:
                await boot_once(run, i, base, CMDLINE, args.raw_per_boot, "fresh")
    if src:
        src.stop()
        shutil.rmtree(src.d, ignore_errors=True)
    finish(run, args)


class _Null:
    def __enter__(self):
        return self

    def __exit__(self, *a):
        pass


async def one_vm(args, body):
    run = Run(args.out)
    vm = VM(os.environ.get("SOAK_VM", "s0"), B + "/vm/base/disk.raw").start()
    t, _ = await banner_wait(run, vm, time.monotonic() + 120)
    assert t, "no banner"
    r = await ssh_one(run, vm, "systemctl is-system-running --wait; systemctl is-active vsock-test", 0, "ssh-ready")
    print("ready:", r.get("out", "").split(), flush=True)
    run.sample(vm, "start")
    try:
        with Lock("vsock soak: " + args.cmd) if args.lock else _Null():
            for conc in [int(c) for c in args.conc.split(",")]:
                t = time.monotonic()
                res = await body(run, vm, conc)
                took = time.monotonic() - t
                print("conc %d: %d done in %.1f s, %d ok, %d hang, %d err" % (
                    conc, len(res), took, sum(r["ok"] for r in res), sum(1 for r in res if r.get("hang")),
                    sum(1 for r in res if not r["ok"] and not r.get("hang"))), flush=True)
                run.sample(vm, "after conc %d" % conc)
    finally:
        r = await ssh_one(run, vm, "ss -a --vsock | wc -l; ss -a --vsock | awk '{print $2}' | sort | uniq -c", 0,
                          "ssh-guest-sockets")
        print("guest vsock sockets at the end:", r.get("out", "").split("\n"), flush=True)
        run.sample(vm, "end")
        # Each closed connection keeps its host socket until the reaper removes it 5 s later:
        # sample again once those have gone, to tell that hold from a leak.
        await asyncio.sleep(7)
        run.sample(vm, "settled")
        vm.stop()
    finish(run, args)


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, max(0, int(round(p / 100 * len(xs) + 0.5)) - 1))] if xs else None


def finish(run, args):
    run.f.close()
    recs = [json.loads(l) for l in open(run.out + "/conns.jsonl")]
    by = {}
    for r in recs:
        by.setdefault(r["k"], []).append(r)
    summ = {"cmd": " ".join(sys.argv[1:]), "helper": HELPER, "rust_log": os.environ.get("RUST_LOG"), "kinds": {}}
    for k, rs in sorted(by.items()):
        ms = [r["ms"] for r in rs if r.get("ok") and r.get("ms") is not None]
        summ["kinds"][k] = {"n": len(rs), "ok": sum(1 for r in rs if r.get("ok")), "hang": sum(1 for r in rs if r.get("hang")),
                            "err": sum(1 for r in rs if not r.get("ok") and not r.get("hang")),
                            "p50": pct(ms, 50), "p95": pct(ms, 95), "p99": pct(ms, 99), "max": max(ms) if ms else None}
    summ["hangs"] = run.hangs
    summ["helper_samples"] = run.samples
    with open(run.out + "/summary.json", "w") as f:
        json.dump(summ, f, indent=1)
    for k, v in summ["kinds"].items():
        print("%-16s n=%-6d ok=%-6d hang=%-4d err=%-4d p50=%s p95=%s p99=%s max=%s" % (
            k, v["n"], v["ok"], v["hang"], v["err"], v["p50"], v["p95"], v["p99"], v["max"]), flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["boots", "raw", "ssh"])
    ap.add_argument("out")
    ap.add_argument("n", type=int)
    ap.add_argument("--conc", default="1,8,32")
    ap.add_argument("--kinds", default=",".join(ALL_KINDS))
    ap.add_argument("--source", action="store_true")
    ap.add_argument("--raw-per-boot", type=int, default=0)
    ap.add_argument("--lock", action="store_true", help="hold the shared measuring lock while measuring")
    args = ap.parse_args()
    if args.cmd == "boots":
        asyncio.run(boots(args))
    elif args.cmd == "raw":
        kinds = args.kinds.split(",")
        asyncio.run(one_vm(args, lambda run, vm, conc: raw_mixed(run, vm, args.n, conc, kinds, "raw-c%d" % conc)))
    else:
        asyncio.run(one_vm(args, lambda run, vm, conc: ssh_many(run, vm, args.n, conc, "ssh-c%d" % conc)))


if __name__ == "__main__":
    main()
