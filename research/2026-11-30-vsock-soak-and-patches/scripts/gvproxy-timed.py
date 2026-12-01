#!/usr/bin/env python3
"""The consolidated gvproxy's speed and its TIME_WAIT, against stock, with libkrun on a Mac.

    gvproxy-timed.py OUT ROUNDS

Arms, each a fresh computer (4 vCPUs, 4 GiB) at MTU 65,520 with the network study's nb:
  stock-path   stock gvproxy 3711fba6 on a unixgram path (libkrun connects and says VFKT;
               gvproxy answers with sendto and the path) and stock libkrun
  silo-path    the consolidated gvproxy on the same path (its socket connected once) and libkrun
  silo-fd      the consolidated pair on a socketpair the helper holds (fd://3)
  silo-fd-tw60 the same without -tcp-time-wait 1s (gVisor's 60 s)
Every arm but stock-path runs gvproxy with -tcp-time-wait 1s; none runs -sealed, which would
keep the Mac's servers (on its loopback, through 192.168.127.254) out of reach.

In each round, under the shared measuring lock: one TCP stream up then down for 5 s
(nb bulk), new connections one after the other for 3 s (nb conn), 2,000 connections 200 at a
time (nb burst), and nb conn again. OUT/timed.jsonl, one line per measure.
"""
import asyncio, json, os, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soak  # noqa: E402

B = soak.B


def arms():
    tw = "-mtu 65520 -ssh-port -1 -tcp-time-wait 1s"
    return [
        ("stock-path", B + "/soak-base/bin/soak-helper", ["--ignore-sigpipe"], B + "/bin/gvproxy-stock", ""),
        ("silo-path", B + "/soak-silo2/bin/soak-helper", [], B + "/bin/gvproxy-silo", "-tcp-time-wait 1s"),
        ("silo-fd", B + "/soak-silo2/bin/soak-helper",
         ["--net-gvproxy", B + "/bin/gvproxy-silo", "--net-gvproxy-args", tw], None, None),
        ("silo-fd-tw60", B + "/soak-silo2/bin/soak-helper",
         ["--net-gvproxy", B + "/bin/gvproxy-silo", "--net-gvproxy-args", "-mtu 65520 -ssh-port -1"], None, None),
    ]


async def guest(run, vm, cmd, label, timeout=180):
    """One nb command in the guest; its JSON lines, whole (ssh_one keeps only 200 characters)."""
    p = await asyncio.create_subprocess_exec(*soak.ssh_args(vm, cmd), stdout=asyncio.subprocess.PIPE,
                                             stderr=asyncio.subprocess.DEVNULL, stdin=asyncio.subprocess.DEVNULL,
                                             start_new_session=True, preexec_fn=soak.ssh_child)
    try:
        o, _ = await asyncio.wait_for(p.communicate(), timeout)
    except asyncio.TimeoutError:
        os.killpg(p.pid, 9)
        await p.wait()
        return [{"error": "no answer within %d s" % timeout}]
    out = []
    for l in o.decode(errors="replace").splitlines():
        if l.startswith("{"):
            try:
                out.append(json.loads(l))
            except ValueError:
                out.append({"unparsed": l[:300]})
    return out


async def main():
    out, rounds = sys.argv[1], int(sys.argv[2])
    os.makedirs(out, exist_ok=True)
    run = soak.Run(out + "/timed-conns")
    server = subprocess.Popen([B + "/bin/nb-mac", "serve", "-bulk", "127.0.0.1:7001", "-conn", "127.0.0.1:7003"],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    soak.SSH_DEADLINE = 120
    try:
        for name, helper, extra, gv, gvargs in arms():
            soak.HELPER = helper
            if gv:
                soak.GVPROXY = gv
                os.environ["GV_MTU"], os.environ["GV_ARGS"] = "65520", gvargs
            vm = soak.VM("t" + name[:3] + name[-2:], B + "/vm/base/disk.raw", net=gv is not None,
                         extra=extra + (["--net-gvproxy-log", B + "/vm/t%s/gvproxy.log" % (name[:3] + name[-2:])]
                                        if gv is None else []))
            vm.start()
            t, _ = await soak.banner_wait(run, vm, time.monotonic() + 120)
            assert t, "no banner on " + name
            await soak.ssh_one(run, vm, "systemctl is-system-running --wait", 0, "ready")
            subprocess.run(soak.ssh_args(vm, "cat > /tmp/nb && chmod +x /tmp/nb"), stdin=open(B + "/bin/nb-linux", "rb"),
                           capture_output=True)
            mtu = (await soak.ssh_one(run, vm, "cat /sys/class/net/eth0/mtu", 0, "mtu")).get("out", "").strip()
            try:
                await rounds_of(run, vm, name, mtu, rounds, out)
            finally:
                vm.stop()
                import re
                for pid in re.findall(r"gvproxy started: pid (\d+)", open(vm.d + "/helper.log", errors="replace").read()):
                    try:
                        os.kill(int(pid), 9)
                    except ProcessLookupError:
                        pass
    finally:
        server.kill()
        server.wait()


async def rounds_of(run, vm, name, mtu, rounds, out):
    for rnd in range(rounds):
        with soak.Lock("gvproxy timed: %s round %d" % (name, rnd)):
            load = soak.loadavg()
            for label, cmd in (("bulk-up", "/tmp/nb bulk -addr 192.168.127.254:7001 -dir up -t 5"),
                               ("bulk-down", "/tmp/nb bulk -addr 192.168.127.254:7001 -dir down -t 5"),
                               ("conn", "/tmp/nb conn -addr 192.168.127.254:7003 -t 3"),
                               ("burst", "/tmp/nb burst -addr 192.168.127.254:7003 -n 2000 -c 200"),
                               ("conn-after", "/tmp/nb conn -addr 192.168.127.254:7003 -t 3")):
                for j in await guest(run, vm, cmd, label):
                    row = {"arm": name, "round": rnd, "measure": label, "mtu": mtu, "load": load}
                    row.update(j)
                    print(json.dumps(row), flush=True)
                    with open(out + "/timed.jsonl", "a") as f:
                        f.write(json.dumps(row) + "\n")


asyncio.run(main())
