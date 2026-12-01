#!/usr/bin/python3 -I
"""The guest's side of the raw vsock soak: one asyncio server per behaviour, on AF_VSOCK.

  5000 echo        echoes every byte until the host closes, then closes
  5001 banner      sends "BANNER <n>\\r\\n" at once (as sshd does), then echoes until EOF
  5002 guest-close sends "BYE <n>\\n" and closes at once: the guest closes first
  5003 bulk        reads a line "<bytes>\\n", sends that many bytes, then closes
  5004 slow-banner sends its banner after 30 ms, then echoes until EOF

Each connection's number <n> counts from the server's start. Run by vsock-test.service.
"""
import asyncio
import socket

COUNT = [0]


def listener(port):
    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    s.bind((socket.VMADDR_CID_ANY, port))
    s.listen(1024)
    s.setblocking(False)
    return s


async def echo(r, w, first=None):
    try:
        if first is not None:
            w.write(first)
            await w.drain()
        while True:
            b = await r.read(65536)
            if not b:
                break
            w.write(b)
            await w.drain()
    except (ConnectionError, OSError):
        pass
    finally:
        w.close()


async def on_echo(r, w):
    COUNT[0] += 1
    await echo(r, w)


async def on_banner(r, w):
    COUNT[0] += 1
    await echo(r, w, b"BANNER %d\r\n" % COUNT[0])


async def on_close(r, w):
    COUNT[0] += 1
    try:
        w.write(b"BYE %d\n" % COUNT[0])
        await w.drain()
    except (ConnectionError, OSError):
        pass
    w.close()


async def on_bulk(r, w):
    COUNT[0] += 1
    try:
        n = int((await r.readline()).strip() or b"0")
        chunk = bytes(range(256)) * 256
        while n > 0:
            w.write(chunk[: min(n, len(chunk))])
            n -= min(n, len(chunk))
            await w.drain()
    except (ConnectionError, OSError, ValueError):
        pass
    w.close()


async def on_slow(r, w):
    COUNT[0] += 1
    await asyncio.sleep(0.03)
    await echo(r, w, b"BANNER %d\r\n" % COUNT[0])


async def main():
    servers = []
    for port, fn in ((5000, on_echo), (5001, on_banner), (5002, on_close), (5003, on_bulk), (5004, on_slow)):
        servers.append(await asyncio.start_server(fn, sock=listener(port), backlog=1024))
    await asyncio.gather(*(s.serve_forever() for s in servers))


asyncio.run(main())
