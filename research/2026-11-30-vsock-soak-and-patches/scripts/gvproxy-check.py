#!/usr/bin/env python3
"""The consolidated gvproxy (gvproxy-patches/) with the consolidated libkrun, functional checks.

    gvproxy-check.py OUT

  isolation  root in a computer probes what -sealed must keep out of reach: the Mac's loopback
             through the gateway's host address, the Mac's own LAN address, gvproxy's API, ping
             to the host address, the Mac's router; and what it must leave: DNS and an internet
             host. Listeners on the Mac (nb sentinel) log anything that reaches them. Run with
             the consolidated gvproxy over fd:// (-sealed) and with stock gvproxy 3711fba6.
  frames     3 frames of 4 bytes, then 3 empty ones, sent on libkrun's end of the socketpair
             (what libkrun passes on from a guest's root); then an HTTP request from the guest.
             With the consolidated gvproxy, and with #430's series as it pinned it (PR #750's
             head, before upstream's #781), each with fd://.
  restart    gvproxy killed with SIGKILL and started again on the same socketpair end, 3 times:
             the seconds until the guest's next HTTP request succeeds.

HELPER_SILO is soak-helper built with -Dsilo=true; HELPER the stock one (for the stock arm).
OUT/gvproxy-check.json has the results.
"""
import asyncio, json, os, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soak  # noqa: E402

B = soak.B
SILO = os.environ.get("HELPER_SILO", B + "/soak-silo2/bin/soak-helper")
GV_SILO = B + "/bin/gvproxy-silo"
GV_OLD = B + "/bin/gvproxy-oldpin-fd"
CURL = "curl -s -m 4 -o /dev/null -w '%{http_code}' http://example.com/ || echo fail"


def mac_lan():
    iface = subprocess.run(["route", "-n", "get", "default"], capture_output=True, text=True).stdout
    dev = [l.split()[-1] for l in iface.splitlines() if "interface:" in l][0]
    gw = [l.split()[-1] for l in iface.splitlines() if "gateway:" in l][0]
    ip = subprocess.run(["ipconfig", "getifaddr", dev], capture_output=True, text=True).stdout.strip()
    return ip, gw


PROBES = r'''
probe() { # name cmd...
  local n="$1"; shift
  if timeout 4 "$@" > /dev/null 2>&1; then echo "$n reached"; else echo "$n not-reached"; fi
}
probe mac-loopback-tcp bash -c 'exec 3<>/dev/tcp/192.168.127.254/18101; echo probe >&3'
probe mac-lan-tcp bash -c 'exec 3<>/dev/tcp/MACIP/18102; echo probe >&3'
probe gateway-api curl -sf -m 3 http://192.168.127.1/services/forwarder/all
probe host-ping ping -c1 -W2 192.168.127.254
probe router-tcp bash -c 'exec 3<>/dev/tcp/ROUTER/80'
probe router-ping ping -c1 -W2 ROUTER
probe metadata-tcp bash -c 'exec 3<>/dev/tcp/169.254.169.254/80'
probe dns getent hosts example.com
probe internet-http curl -sf -m 4 -o /dev/null http://example.com/
'''


async def isolation(run, vm, label):
    ip, gw = mac_lan()
    probes = PROBES.replace("MACIP", ip).replace("ROUTER", gw)
    p = subprocess.run(soak.ssh_args(vm, "cat > /tmp/probes.sh"), input=probes, text=True, capture_output=True)
    r = await soak.ssh_one(run, vm, "sudo bash /tmp/probes.sh", 0, "probes-" + label)
    return {"mac_ip": ip, "router": gw, "probes": r.get("out", "").strip().splitlines()}


async def boot(run, name, helper, extra, net_path=False, gvproxy=None):
    os.environ["HELPER"] = helper
    soak.HELPER = helper
    if gvproxy:
        soak.GVPROXY = gvproxy
    vm = soak.VM(name, B + "/vm/base/disk.raw", net=net_path, extra=extra)
    vm.start()
    t, _ = await soak.banner_wait(run, vm, time.monotonic() + 120)
    assert t, "no banner on " + name
    await soak.ssh_one(run, vm, "systemctl is-system-running --wait", 0, "ready")
    return vm


def stop(vm):
    vm.stop()
    import re
    for pid in re.findall(r"gvproxy started: pid (\d+)", open(vm.d + "/helper.log", errors="replace").read()):
        try:
            os.kill(int(pid), 9)
        except ProcessLookupError:
            pass


async def main():
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    run = soak.Run(out + "/gvproxy-check-conns")
    res = {}
    sentinel_log = out + "/sentinel.log"
    sent = subprocess.Popen([B + "/bin/nb-mac", "sentinel", "-tcp", "127.0.0.1:18101,0.0.0.0:18102", "-log", sentinel_log],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        # isolation: consolidated, sealed, over fd://
        vm = await boot(run, "gs", SILO, ["--net-gvproxy", GV_SILO, "--net-gvproxy-log", B + "/vm/gs/gvproxy.log",
                                          "--net-gvproxy-args", "-mtu 65520 -ssh-port -1 -tcp-time-wait 1s -sealed"])
        res["isolation_sealed"] = await isolation(run, vm, "sealed")
        # restart, 3 times
        res["restart"] = []
        for i in range(3):
            assert vm.ctl("gvproxy-kill") == "ok"
            time.sleep(1)
            vm.ctl("gvproxy-start")
            t0 = time.monotonic()
            back = None
            for _ in range(30):
                r = await soak.ssh_one(run, vm, CURL, i, "restart")
                if r.get("out", "").strip() == "200":
                    back = round(time.monotonic() - t0, 2)
                    break
            res["restart"].append(back)
        # frames on the consolidated gvproxy
        res["frames_consolidated"] = {"before": (await soak.ssh_one(run, vm, CURL, 0, "f0"))["out"].strip()}
        for n in (4, 4, 4, 0, 0, 0):
            vm.ctl("inject %d" % n)
        time.sleep(1)
        res["frames_consolidated"]["after"] = (await soak.ssh_one(run, vm, CURL, 0, "f1"))["out"].strip()
        res["frames_consolidated"]["gvproxy_alive"] = bool(subprocess.run(["pgrep", "-f", GV_SILO], capture_output=True).stdout)
        stop(vm)
        res["sentinel_after_sealed"] = open(sentinel_log).read() if os.path.exists(sentinel_log) else ""

        # frames on #430's series as pinned (no #781)
        vm = await boot(run, "go", SILO, ["--net-gvproxy", GV_OLD, "--net-gvproxy-log", B + "/vm/go/gvproxy.log",
                                          "--net-gvproxy-args", "-mtu 65520 -ssh-port -1 -sealed"])
        res["frames_oldpin"] = {"before": (await soak.ssh_one(run, vm, CURL, 0, "o0"))["out"].strip()}
        for n in (4, 4, 4, 0, 0, 0):
            vm.ctl("inject %d" % n)
        time.sleep(1)
        res["frames_oldpin"]["after"] = (await soak.ssh_one(run, vm, CURL, 0, "o1"))["out"].strip()
        res["frames_oldpin"]["gvproxy_alive"] = bool(subprocess.run(["pgrep", "-f", GV_OLD], capture_output=True).stdout)
        stop(vm)

        # isolation: stock gvproxy 3711fba6 on its unixgram path, as a control
        vm = await boot(run, "gt", B + "/soak-base/bin/soak-helper", ["--ignore-sigpipe"], net_path=True,
                        gvproxy=B + "/bin/gvproxy-stock")
        res["isolation_stock"] = await isolation(run, vm, "stock")
        vm.stop()
        res["sentinel_after_stock"] = open(sentinel_log).read() if os.path.exists(sentinel_log) else ""
    finally:
        sent.kill()
        sent.wait()
    print(json.dumps(res, indent=1), flush=True)
    with open(out + "/gvproxy-check.json", "w") as f:
        json.dump(res, f, indent=1)


asyncio.run(main())
