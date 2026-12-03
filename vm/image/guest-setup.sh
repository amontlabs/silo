#!/bin/bash
# Runs once, as root, inside the base computer after cloud-init's first boot. It leaves a disk
# every computer can start from: a network setup that does not depend on the MAC address (a fork
# gets a new one), new SSH host keys for a fork (a silo.fork= token on the kernel's command line
# that the disk has not seen yet), only the ed25519 host key, background timers off, and
# cloud-init off for every later boot. It also installs what a sign-in and a computer's own
# certificate authority need: the BROWSER command that hands a link to the Mac, the forwarder that
# passes the Mac's callback to the program waiting on the computer's loopback, and the boot step
# that trusts the CA the Mac offers. Run it again on a prepared disk and it changes nothing.
set -euo pipefail
rm -f /etc/netplan/*.yaml
printf 'network:\n  version: 2\n  ethernets:\n    all:\n      match: {name: "en*"}\n      dhcp4: true\n' > /etc/netplan/60-silo.yaml
chmod 600 /etc/netplan/60-silo.yaml

cat > /usr/local/sbin/silo-fork-identity <<'S'
#!/bin/sh
f=$(sed -n 's/.*silo\.fork=\([0-9a-f]*\).*/\1/p' /proc/cmdline)
[ -n "$f" ] || exit 0
[ "$(cat /var/lib/silo-fork 2>/dev/null)" = "$f" ] && exit 0
rm -f /etc/ssh/ssh_host_*
ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
echo "$f" > /var/lib/silo-fork
S
chmod 755 /usr/local/sbin/silo-fork-identity
cat > /etc/systemd/system/silo-fork-identity.service <<'U'
[Unit]
Description=New SSH host keys for a fork
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target ssh.service sshd-vsock.socket
ConditionKernelCommandLine=silo.fork
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/silo-fork-identity
[Install]
WantedBy=sysinit.target
U
systemctl enable silo-fork-identity.service > /dev/null 2>&1
printf 'HostKey /etc/ssh/ssh_host_ed25519_key\n' > /etc/ssh/sshd_config.d/10-silo.conf

# Nothing in the image mounts or looks for the partitions the cloud image had.
systemctl mask udisks2.service > /dev/null 2>&1 || true
for t in apt-daily.timer apt-daily-upgrade.timer man-db.timer motd-news.timer fstrim.timer \
         e2scrub_all.timer update-notifier-download.timer update-notifier-motd.timer; do
  systemctl disable --now "$t" > /dev/null 2>&1 || true
done
touch /etc/cloud/cloud-init.disabled

# --- Sign-in and the computer's certificate authority. Python 3 is on the image and its socket
# module has AF_VSOCK, so nothing else is installed. The Mac is vsock CID 2.

# `BROWSER` for a program that signs in. One link in, one SILK frame to the Mac's port 2201; the
# checks are those of engine/src/helper/signin/url.zig (checkOuter), which the Mac applies again.
cat > /usr/local/bin/silo-browser <<'S'
#!/usr/bin/python3 -I
import socket
import struct
import sys

HOST_CID = 2
PORT = 2201
LINK_MAX = 8192
TIMEOUT = 5


HEX = b"0123456789abcdefABCDEF"
PRIVATE_TAILS = ("localhost", "local", "localdomain", "internal", "lan", "home", "corp", "intranet", "arpa")


def ascii_alnum(c):
    return 0x30 <= c <= 0x39 or 0x41 <= c <= 0x5A or 0x61 <= c <= 0x7A


def decoded_ok(text):
    i = 0
    while i < len(text):
        if text[i] == 0x25:
            digits = text[i + 1 : i + 3]
            if len(digits) != 2 or any(c not in HEX for c in digits):
                return False
            byte = int(digits, 16)
            if byte < 0x20 or byte == 0x7F:
                return False
            i += 3
        else:
            i += 1
    return True


def ipv4(text):
    parts = text.split(b".")
    if len(parts) != 4:
        return None
    out = []
    for part in parts:
        if not 0 < len(part) <= 3 or not part.isdigit() or (len(part) > 1 and part[:1] == b"0"):
            return None
        if int(part) > 255:
            return None
        out.append(int(part))
    return out


def ipv4_public(a):
    if a[0] in (0, 10, 127) or a[0] >= 224:
        return False
    if a[0] == 100 and 64 <= a[1] <= 127:
        return False
    if a[0] == 169 and a[1] == 254:
        return False
    if a[0] == 172 and 16 <= a[1] <= 31:
        return False
    if a[0] == 192 and (a[1:3] == [0, 0] or a[1:3] == [0, 2] or a[1] == 168):
        return False
    if a[0] == 198 and (a[1] in (18, 19) or a[1:3] == [51, 100]):
        return False
    if a[0] == 203 and a[1:3] == [0, 113]:
        return False
    return True


def groups(text):
    if not text:
        return []
    out = []
    for part in text.split(b":"):
        if not 0 < len(part) <= 4 or any(c not in HEX for c in part):
            return None
        out.append(int(part, 16))
    return out


def ipv6(text):
    if not 2 <= len(text) <= 39:
        return None
    gap = text.find(b"::")
    if gap >= 0:
        if b"::" in text[gap + 1 :]:
            return None
        head, tail = groups(text[:gap]), groups(text[gap + 2 :])
        if head is None or tail is None or len(head) + len(tail) > 7:
            return None
        return head + [0] * (8 - len(head) - len(tail)) + tail
    g = groups(text)
    return g if g is not None and len(g) == 8 else None


def ipv6_public(g):
    if g[0] & 0xE000 != 0x2000:
        return False
    if g[0] == 0x2001 and g[1] in (0, 0x0DB8):
        return False
    if g[0] == 0x2002:
        return False
    if g[0] == 0x3FFF and g[1] & 0xF000 == 0:
        return False
    return True


def host_ok(host):
    if not host:
        return False
    if host[:1] == b"[":
        if len(host) < 3 or host[-1:] != b"]":
            return False
        g = ipv6(host[1:-1])
        return g is not None and ipv6_public(g)
    last = host.rsplit(b".", 1)[-1]
    if not last:
        return False
    if 0x30 <= last[0] <= 0x39:
        a = ipv4(host)
        return a is not None and ipv4_public(a)
    if b"." not in host:
        return False
    for label in host.split(b"."):
        if not 0 < len(label) <= 63 or label[:1] == b"-" or label[-1:] == b"-":
            return False
        if any(not ascii_alnum(c) and c != 0x2D for c in label):
            return False
    return last.lower().decode() not in PRIVATE_TAILS


def port_ok(digits):
    if not 0 < len(digits) <= 5 or not digits.isdigit() or (len(digits) > 1 and digits[:1] == b"0"):
        return False
    return 0 < int(digits) <= 65535


def check(link):
    # The rules of checkOuter in engine/src/helper/signin/url.zig.
    try:
        raw = link.encode("utf-8")
    except UnicodeError:
        return None
    if not 0 < len(raw) <= LINK_MAX:
        return None
    for byte in raw:
        if byte <= 0x20 or byte >= 0x7F or byte == 0x5C:
            return None
    if raw[:8].lower() != b"https://":
        return None
    rest = raw[8:]
    end = len(rest)
    for i, c in enumerate(rest):
        if c in b"/?#":
            end = i
            break
    authority, after = rest[:end], rest[end:]
    if b"@" in authority or not authority:
        return None
    if authority[:1] == b"[":
        close = authority.find(b"]")
        if close < 0:
            return None
        host, tail = authority[: close + 1], authority[close + 1 :]
        if tail and tail[:1] != b":":
            return None
        digits = tail[1:] if tail else None
    elif b":" in authority:
        host, digits = authority.split(b":", 1)
    else:
        host, digits = authority, None
    if not host_ok(host) or len(host) > 253:
        return None
    if digits is not None and not port_ok(digits):
        return None
    if b"#" in after:
        return None
    q = after.find(b"?")
    if q >= 0 and not decoded_ok(after[q + 1 :]):
        return None
    if not decoded_ok(after if q < 0 else after[:q]):
        return None
    return raw


def frame(raw):
    return b"SILK" + struct.pack(">H", len(raw)) + raw


def vsock_connect(cid, port, timeout):
    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    try:
        s.settimeout(timeout)
        s.connect((cid, port))
    except BaseException:
        s.close()
        raise
    return s


def main(argv):
    if len(argv) != 2:
        return 2
    raw = check(argv[1])
    if raw is None:
        return 3
    try:
        s = vsock_connect(HOST_CID, PORT, TIMEOUT)
        try:
            s.sendall(frame(raw))
        finally:
            s.close()
    except (OSError, AttributeError):
        return 4
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
S
chmod 755 /usr/local/bin/silo-browser

# Passes a sign-in callback to the program waiting on the computer's loopback. The Mac's frame is
# SILC, the port in two bytes (1024 or more), then the browser's request, then its end; the reply
# goes back as it comes. At most four at once, each with 15 s in all, a request of at most 64 KiB
# and a reply of at most 1 MiB. Only loopback is ever connected to.
cat > /usr/local/sbin/silo-callback <<'S'
#!/usr/bin/python3 -I
import socket
import struct
import sys
import threading
import time

PORT = 2202
WORKERS = 4
TIMEOUT = 15
REQUEST_MAX = 64 * 1024
REPLY_MAX = 1024 * 1024


def left(deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError("deadline")
    return remaining


def read_exact(conn, n, deadline):
    buf = b""
    while len(buf) < n:
        conn.settimeout(left(deadline))
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError("short read")
        buf += chunk
    return buf


def read_until_eof(conn, cap, deadline):
    buf = bytearray()
    while True:
        conn.settimeout(left(deadline))
        chunk = conn.recv(min(16384, cap + 1 - len(buf)))
        if not chunk:
            return bytes(buf)
        buf += chunk
        if len(buf) > cap:
            raise ValueError("too long")


def close_after_reply(request):
    # The program's server is not told the request has ended by a half-close, which some read as
    # the client gone. It is told by `Connection: close` in the head, which it answers and ends.
    # Everything else of the request stays as it was.
    end = request.find(b"\r\n\r\n")
    if end < 0:
        return request
    kept = []
    dropping = False
    for i, line in enumerate(request[:end].split(b"\r\n")):
        if i > 0 and line[:1] in (b" ", b"\t"):
            if not dropping:
                kept.append(line)
            continue
        dropping = i > 0 and line.split(b":", 1)[0].strip().lower() == b"connection"
        if not dropping:
            kept.append(line)
    return b"\r\n".join(kept) + b"\r\nConnection: close" + request[end:]


def connect_loopback(port, deadline):
    last = None
    for family, host in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
        s = socket.socket(family, socket.SOCK_STREAM)
        try:
            s.settimeout(left(deadline))
            s.connect((host, port))
            return s
        except OSError as e:
            s.close()
            last = e
    raise last


def handle(conn):
    up = None
    try:
        deadline = time.monotonic() + TIMEOUT
        head = read_exact(conn, 6, deadline)
        magic, port = struct.unpack(">4sH", head)
        if magic != b"SILC" or port < 1024:
            return
        request = close_after_reply(read_until_eof(conn, REQUEST_MAX, deadline))
        up = connect_loopback(port, deadline)
        up.settimeout(left(deadline))
        up.sendall(request)
        sent = 0
        while sent < REPLY_MAX:
            up.settimeout(left(deadline))
            chunk = up.recv(min(16384, REPLY_MAX - sent))
            if not chunk:
                break
            conn.settimeout(left(deadline))
            conn.sendall(chunk)
            sent += len(chunk)
    except (OSError, EOFError, ValueError):
        pass
    finally:
        if up is not None:
            up.close()
        conn.close()


def serve(listener):
    slots = threading.BoundedSemaphore(WORKERS)

    def work(conn):
        try:
            handle(conn)
        finally:
            slots.release()

    while True:
        try:
            conn, _ = listener.accept()
        except OSError:
            time.sleep(0.1)
            continue
        if not slots.acquire(blocking=False):
            conn.close()
            continue
        try:
            threading.Thread(target=work, args=(conn,), daemon=True).start()
        except (RuntimeError, OSError):
            slots.release()
            conn.close()


def main():
    listener = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    listener.bind((socket.VMADDR_CID_ANY, PORT))
    listener.listen(8)
    serve(listener)


if __name__ == "__main__":
    sys.exit(main())
S
chmod 755 /usr/local/sbin/silo-callback
cat > /etc/systemd/system/silo-callback.service <<'U'
[Unit]
Description=Sign-in callbacks from the Mac to this computer's loopback
After=network.target
[Service]
ExecStart=/usr/local/sbin/silo-callback
Restart=always
RestartSec=1
User=nobody
Group=nogroup
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
U

# Trusts the certificate authority of this computer, which the Mac offers on its vsock port 2203
# at every boot (a fork has its own). A Mac that offers none, or no Mac at all, leaves the boot as
# it was. Only one PEM certificate is taken; nothing that names a private key is.
cat > /usr/local/sbin/silo-ca-install <<'S'
#!/usr/bin/python3 -I
import os
import re
import socket
import subprocess
import sys
import time

HOST_CID = 2
PORT = 2203
TIMEOUT = 5
TOTAL = 10
MAX = 8192
CERT = "/usr/local/share/ca-certificates/silo-ca.crt"
LINK = "/etc/ssl/certs/silo-ca.pem"
PEM = re.compile(
    rb"-----BEGIN CERTIFICATE-----\n(?:[A-Za-z0-9+/]+={0,2}\n)+-----END CERTIFICATE-----\n?"
)


def vsock_connect(cid, port, timeout):
    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    try:
        s.settimeout(timeout)
        s.connect((cid, port))
    except BaseException:
        s.close()
        raise
    return s


def fetch():
    deadline = time.monotonic() + TOTAL
    s = vsock_connect(HOST_CID, PORT, TIMEOUT)
    try:
        buf = bytearray()
        while len(buf) <= MAX:
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError("no end of the offer in %d s" % TOTAL)
            s.settimeout(left)
            chunk = s.recv(MAX + 1 - len(buf))
            if not chunk:
                break
            buf += chunk
        return bytes(buf)
    finally:
        s.close()


def valid(pem):
    if len(pem) > MAX or b"PRIVATE KEY" in pem or PEM.fullmatch(pem) is None:
        return False
    try:
        r = subprocess.run(["openssl", "x509", "-noout"], input=pem, capture_output=True, timeout=10)
    except FileNotFoundError:
        return True
    except subprocess.SubprocessError:
        return False
    return r.returncode == 0


def write_atomic(path, data):
    tmp = os.path.join(os.path.dirname(path), ".silo-ca.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def main():
    try:
        pem = fetch()
    except (OSError, AttributeError) as e:
        print("silo-ca-install: no CA offered (%s)" % e, file=sys.stderr)
        return 0
    if not pem:
        return 0
    if not valid(pem):
        print("silo-ca-install: not a single PEM certificate, nothing installed", file=sys.stderr)
        return 1
    if not pem.endswith(b"\n"):
        pem += b"\n"
    try:
        with open(CERT, "rb") as f:
            same = f.read() == pem
    except OSError:
        same = False
    if same and os.path.exists(LINK):
        return 0
    write_atomic(CERT, pem)
    return subprocess.call(["update-ca-certificates", "--fresh"], stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    sys.exit(main())
S
chmod 755 /usr/local/sbin/silo-ca-install
cat > /etc/systemd/system/silo-ca-install.service <<'U'
[Unit]
Description=Trust this computer's certificate authority
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target ssh.service sshd-vsock.socket shutdown.target
Conflicts=shutdown.target
[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=15
ExecStart=/usr/local/sbin/silo-ca-install
NoNewPrivileges=yes
[Install]
WantedBy=sysinit.target
U

# The environment of every login and every program started over SSH: the BROWSER command, and the
# system's certificate bundle (which holds the computer's CA once installed) for Node.js, Python
# and curl. /etc/environment is edited line by line; /etc/profile.d/silo.sh is written whole.
set_env() {
  { grep -v "^$1=" /etc/environment 2> /dev/null || true; echo "$1=$2"; } > /etc/environment.silo
  chmod 644 /etc/environment.silo
  mv /etc/environment.silo /etc/environment
}
bundle=/etc/ssl/certs/ca-certificates.crt
set_env BROWSER /usr/local/bin/silo-browser
set_env NODE_EXTRA_CA_CERTS "$bundle"
set_env SSL_CERT_FILE "$bundle"
set_env REQUESTS_CA_BUNDLE "$bundle"
cat > /etc/profile.d/silo.sh <<P
export BROWSER=/usr/local/bin/silo-browser
export NODE_EXTRA_CA_CERTS=$bundle
export SSL_CERT_FILE=$bundle
export REQUESTS_CA_BUNDLE=$bundle
P
chmod 644 /etc/profile.d/silo.sh

systemctl daemon-reload
systemctl enable silo-callback.service silo-ca-install.service > /dev/null 2>&1
systemctl is-enabled sshd-vsock.socket silo-fork-identity.service silo-callback.service silo-ca-install.service
echo setup-done
