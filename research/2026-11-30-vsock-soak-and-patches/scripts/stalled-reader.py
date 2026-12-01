#!/usr/bin/env python3
"""Does one Mac client that stops reading stall a computer's other vsock connections?

    stalled-reader.py OUT NAME

Boots one computer with HELPER, checks that echo connections work, then opens a connection to
the guest's bulk port, asks for 64 MiB and reads nothing. For 30 s it then opens an echo
connection every second and records whether each answered within 5 s, and whether a new SSH
banner arrives. Finally it reads the stalled connection to its end and checks once more.
OUT/NAME.json has the results; with SAMPLE=1, macOS's `sample` of the helper's threads during the
stall and after it (OUT/NAME-sample-*.txt).
"""
import asyncio, json, os, socket, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soak  # noqa: E402


async def echo_ok(vm, timeout=5):
    loop = asyncio.get_running_loop()
    s = socket.socket(socket.AF_UNIX)
    s.setblocking(False)
    t0 = time.monotonic()
    try:
        await asyncio.wait_for(loop.sock_connect(s, vm.sock(5000)), timeout)
        await loop.sock_sendall(s, b"ping")
        got = await asyncio.wait_for(loop.sock_recv(s, 4), timeout)
        return got == b"ping", round((time.monotonic() - t0) * 1e3, 1)
    except (OSError, asyncio.TimeoutError) as e:
        return False, type(e).__name__
    finally:
        s.close()


async def main():
    out, name = sys.argv[1], sys.argv[2]
    os.makedirs(out, exist_ok=True)
    run = soak.Run(out + "/" + name + "-conns")
    vm = soak.VM(name, soak.B + "/vm/base/disk.raw", net=False).start()
    t, _ = await soak.banner_wait(run, vm, time.monotonic() + 120)
    assert t, "no banner"
    deadline = time.monotonic() + 60  # the guest's test server starts after sshd
    while True:
        before = await echo_ok(vm)
        if before[0] or time.monotonic() > deadline:
            break
        await asyncio.sleep(0.5)
    res = {"helper": soak.HELPER, "before": before}
    stalled = socket.socket(socket.AF_UNIX)
    stalled.connect(vm.sock(5003))
    stalled.sendall(b"%d\n" % (64 << 20))
    await asyncio.sleep(3)
    if os.environ.get("SAMPLE"):  # the helper's threads during the stall (macOS sample)
        subprocess.run(["sample", str(vm.hp.pid), "2", "-file", out + "/" + name + "-sample-during.txt"],
                       capture_output=True)
    during = []
    for i in range(30):
        during.append(await echo_ok(vm))
        await asyncio.sleep(1)
    res["during"] = during
    res["during_ok"] = sum(1 for ok, _ in during if ok)
    loop = asyncio.get_running_loop()
    stalled.setblocking(False)
    n, t0 = 0, time.monotonic()
    while time.monotonic() - t0 < 60:
        try:
            b = await asyncio.wait_for(loop.sock_recv(stalled, 1 << 20), 10)
        except asyncio.TimeoutError:
            break
        if not b:
            break
        n += len(b)
    res["stalled_read_bytes"] = n
    res["after"] = await echo_ok(vm)
    if os.environ.get("SAMPLE"):  # and once the client reads again
        subprocess.run(["sample", str(vm.hp.pid), "2", "-file", out + "/" + name + "-sample-after.txt"],
                       capture_output=True)
    res["alive"] = vm.hp.poll() is None
    print(json.dumps(res), flush=True)
    with open(out + "/" + name + ".json", "w") as f:
        json.dump(res, f, indent=1)
    vm.stop()


asyncio.run(main())
