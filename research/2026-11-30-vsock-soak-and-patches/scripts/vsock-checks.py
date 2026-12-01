#!/usr/bin/env python3
"""Functional checks of libkrun's vsock way in, each shown failing on stock libkrun first.

    vsock-checks.py OUT NAME

Boots one computer (scripts/soak.py's VM, with the network) with HELPER, which must NOT be given
--ignore-sigpipe, and runs, in order:

  halfclose   20 times: connect to the guest's echo port, send 16 bytes, shut down the write
              side at once (SHUT_WR, what `nc -U` does when its input ends), read to EOF. The
              guest's answer must arrive, and the end soon after.
  sshlinger   10 SSH commands with ProxyCommand `nc -U` while SIGHUP is ignored (as under
              nohup, which leaves nc running after ssh exits): the time until ssh's pipes close,
              which is when nc sees its socket end.
  sigpipe     500 connections that close while the guest still writes to them (`abort`,
              `abortrx`, a bulk read closed after 1 byte): the helper must still be alive.
  backlog     64 connections opened at once to the echo port: how many the Mac refused.

OUT/NAME.json has the results.
"""
import asyncio, json, os, signal, socket, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soak  # noqa: E402


async def halfclose(vm):
    loop = asyncio.get_running_loop()
    out = []
    for i in range(20):
        s = socket.socket(socket.AF_UNIX)
        s.setblocking(False)
        await loop.sock_connect(s, vm.sock(5000))
        data = os.urandom(16)
        t0 = time.monotonic()
        await loop.sock_sendall(s, data)
        s.shutdown(socket.SHUT_WR)
        got, t_data = b"", None
        while True:
            try:
                b = await asyncio.wait_for(loop.sock_recv(s, 4096), 15)
            except asyncio.TimeoutError:
                b = None
            except OSError:
                b = b""
            if b is None:
                break
            if not b:
                break
            got += b
            if t_data is None and len(got) >= 16:
                t_data = time.monotonic() - t0
        t_end = time.monotonic() - t0
        s.close()
        out.append({"answer": got == data, "answer_ms": t_data and round(t_data * 1e3, 1),
                    "end_ms": round(t_end * 1e3, 1)})
        await asyncio.sleep(0.2)
    return {"answered": sum(r["answer"] for r in out), "n": len(out),
            "end_ms_max": max(r["end_ms"] for r in out), "end_ms_median": sorted(r["end_ms"] for r in out)[10],
            "each": out}


def sshlinger(vm):
    old = signal.signal(signal.SIGHUP, signal.SIG_IGN)  # children inherit it, as under nohup
    out = []
    try:
        for i in range(10):
            t0 = time.monotonic()
            p = subprocess.Popen(soak.ssh_args(vm, "echo hi"), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 stdin=subprocess.DEVNULL, start_new_session=True)
            try:
                o, e = p.communicate(timeout=60)
                out.append({"ok": o == b"hi\n", "ms": round((time.monotonic() - t0) * 1e3, 1)})
            except subprocess.TimeoutExpired:
                os.killpg(p.pid, signal.SIGKILL)
                p.communicate()
                out.append({"ok": False, "ms": None, "hang": True})
    finally:
        signal.signal(signal.SIGHUP, old)
    ms = sorted(r["ms"] for r in out if r["ms"] is not None)
    return {"n": len(out), "ok": sum(r["ok"] for r in out), "ms_median": ms[len(ms) // 2] if ms else None,
            "ms_max": ms[-1] if ms else None, "each": out}


async def sigpipe(vm, run):
    loop = asyncio.get_running_loop()
    n = 0
    for i in range(500):
        k = ("abort", "abortrx", "bulk1")[i % 3]
        if k == "bulk1":
            s = socket.socket(socket.AF_UNIX)
            s.setblocking(False)
            try:
                await loop.sock_connect(s, vm.sock(5003))
                await loop.sock_sendall(s, b"4194304\n")
                await asyncio.wait_for(loop.sock_recv(s, 1), 10)
            except (OSError, asyncio.TimeoutError):
                pass
            s.close()
        else:
            await soak.raw_one(run, vm, k, i)
        n += 1
        if vm.hp.poll() is not None:
            return {"alive": False, "after": n, "returncode": vm.hp.returncode}
    await asyncio.sleep(1)
    return {"alive": vm.hp.poll() is None, "after": n, "returncode": vm.hp.returncode}


async def backlog(vm):
    loop = asyncio.get_running_loop()

    async def one():
        s = socket.socket(socket.AF_UNIX)
        s.setblocking(False)
        try:
            await loop.sock_connect(s, vm.sock(5000))
            await loop.sock_sendall(s, b"x")
            b = await asyncio.wait_for(loop.sock_recv(s, 1), 10)
            return "ok" if b == b"x" else "noanswer"
        except ConnectionRefusedError:
            return "refused"
        except (OSError, asyncio.TimeoutError) as e:
            return type(e).__name__
        finally:
            s.close()

    res = await asyncio.gather(*(one() for _ in range(64)))
    return {k: res.count(k) for k in set(res)}


async def main():
    out, name = sys.argv[1], sys.argv[2]
    os.makedirs(out, exist_ok=True)
    run = soak.Run(out + "/" + name + "-conns")
    vm = soak.VM(name, soak.B + "/vm/base/disk.raw").start()
    t, _ = await soak.banner_wait(run, vm, time.monotonic() + 120)
    assert t, "no banner"
    r = await soak.ssh_one(run, vm, "systemctl is-system-running --wait", 0, "ssh-ready")
    res = {"helper": soak.HELPER, "helper_args": os.environ.get("HELPER_ARGS", "")}
    res["halfclose"] = await halfclose(vm)
    print("halfclose:", {k: v for k, v in res["halfclose"].items() if k != "each"}, flush=True)
    res["sshlinger"] = sshlinger(vm)  # in the main thread: it changes SIGHUP's disposition
    print("sshlinger:", {k: v for k, v in res["sshlinger"].items() if k != "each"}, flush=True)
    res["backlog"] = await backlog(vm)
    print("backlog:", res["backlog"], flush=True)
    res["sigpipe"] = await sigpipe(vm, run)
    print("sigpipe:", res["sigpipe"], flush=True)
    if vm.hp.poll() is None:
        res["stop_s"] = vm.stop()
    elif vm.gv:
        vm.gv.kill()
    with open(out + "/" + name + ".json", "w") as f:
        json.dump(res, f, indent=1)


asyncio.run(main())
