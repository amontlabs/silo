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


def check(link):
    try:
        raw = link.encode("utf-8")
    except UnicodeError:
        return None
    if not 0 < len(raw) <= LINK_MAX:
        return None
    for byte in raw:
        if byte <= 0x20 or byte >= 0x7F or byte == 0x5C:
            return None
    if not raw[:8].lower() == b"https://":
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
# SILC, the port in two bytes, then the browser's request, then its end; the reply goes back as it
# comes. At most four at once, each with 15 s in all, a request of at most 64 KiB and a reply of
# at most 1 MiB. Only loopback is ever connected to.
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
        if magic != b"SILC" or port == 0:
            return
        request = read_until_eof(conn, REQUEST_MAX, deadline)
        up = connect_loopback(port, deadline)
        up.settimeout(left(deadline))
        up.sendall(request)
        up.shutdown(socket.SHUT_WR)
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
        threading.Thread(target=work, args=(conn,), daemon=True).start()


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

HOST_CID = 2
PORT = 2203
TIMEOUT = 5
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
    s = vsock_connect(HOST_CID, PORT, TIMEOUT)
    try:
        buf = bytearray()
        while len(buf) <= MAX:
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
After=local-fs.target
Before=network-online.target ssh.service sshd-vsock.socket
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/silo-ca-install
NoNewPrivileges=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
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
