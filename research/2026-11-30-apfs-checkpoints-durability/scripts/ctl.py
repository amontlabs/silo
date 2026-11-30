"""ctl.py SOCKET COMMAND...: sends one line to silo-ckpt's control socket and prints the reply."""
import socket
import sys

s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
s.sendall((" ".join(sys.argv[2:]) + "\n").encode())
out = b""
while not out.endswith(b"\n"):
    c = s.recv(1 << 20)
    if not c:
        break
    out += c
sys.stdout.write(out.decode())
