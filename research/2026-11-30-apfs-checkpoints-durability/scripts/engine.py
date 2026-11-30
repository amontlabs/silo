"""engine.py: a stand-in for Silo's engine, for the helper-survival trial (Part 4).

  engine.py run HOW STATE HELPER_CMD...
      Starts the helper (a computer: helper.sh, then silo-ckpt) detached from itself, connects to
      its control socket, checks the peer (getpeereid: same uid; LOCAL_PEERPID), proves it holds the
      computer's key and checks the helper's proof (HMAC-SHA256 over two nonces), writes
      STATE/engine.json, prints "ready", and holds the connection until it is killed.
      HOW is how the helper is detached:
        spawn    double fork: a child calls setsid(), posix_spawn()s the helper (also with
                 POSIX_SPAWN_SETSID) and exits, so the helper's parent becomes launchd (pid 1)
        launchd  a launchd user agent of its own: a plist written to STATE and loaded with
                 `launchctl bootstrap gui/UID`, ProcessType Interactive, KeepAlive false
  engine.py reconnect STATE
      A restarted engine: connects to the helper again, checks the peer, both proofs, asks status,
      and prints one JSON line with the time of each step in ms from this process's first line.
STATE holds key (32 random bytes), ctl.sock's path in ctl, and the helper's label for launchd.
"""
import hashlib
import hmac
import json
import os
import plistlib
import socket
import struct
import subprocess
import sys
import time

T0 = time.monotonic()


def ms():
    return round((time.monotonic() - T0) * 1e3, 3)


def peer(s):
    # The peer's uid as getpeereid(3) reads it, via LOCAL_PEERCRED (SOL_LOCAL 0, LOCAL_PEERCRED 1): struct xucred {u_int version;
    # uid_t uid; short ngroups; gid_t groups[16]}; and LOCAL_PEERPID (2).
    cred = s.getsockopt(0, 1, 76)
    uid = struct.unpack_from("I", cred, 4)[0]
    pid = struct.unpack("i", s.getsockopt(0, 2, 4))[0]
    return uid, pid


def mac(key, msg):
    return hmac.new(key, msg.encode(), hashlib.sha256).hexdigest()


def connect(state):
    key = open(os.path.join(state, "key"), "rb").read()
    path = open(os.path.join(state, "ctl")).read().strip()
    steps = {}
    s = socket.socket(socket.AF_UNIX)
    s.connect(path)
    steps["connected_ms"] = ms()
    uid, pid = peer(s)
    if uid != os.getuid():
        raise SystemExit("peer uid %d is not mine" % uid)
    steps["peer_checked_ms"] = ms()
    f = s.makefile("rwb", buffering=0)

    def ask(line):
        f.write((line + "\n").encode())
        return json.loads(f.readline())

    en = os.urandom(16).hex()
    h = ask("hello " + en)
    if not hmac.compare_digest(h["mac"], mac(key, "helper|%s|%s" % (en, h["nonce"]))):
        raise SystemExit("the helper does not hold the key")
    steps["helper_proved_ms"] = ms()
    a = ask("auth " + mac(key, "engine|%s|%s" % (h["nonce"], en)))
    if a.get("auth") != "ok":
        raise SystemExit("the helper refused our proof: %s" % a)
    steps["engine_proved_ms"] = ms()
    st = ask("status")
    steps["status_ms"] = ms()
    return s, f, {"peer_uid": uid, "peer_pid": pid, "helper_pid": h["pid"], "status": st, **steps}


def spawn_detached(cmd, log):
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(r)
        os.setsid()
        fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        null = os.open("/dev/null", os.O_RDONLY)
        fa = [(os.POSIX_SPAWN_DUP2, null, 0), (os.POSIX_SPAWN_DUP2, fd, 1), (os.POSIX_SPAWN_DUP2, fd, 2)]
        hp = os.posix_spawn(cmd[0], cmd, os.environ, file_actions=fa, setsid=True)
        os.write(w, str(hp).encode())
        os._exit(0)
    os.close(w)
    hp = int(os.read(r, 64).decode())
    os.waitpid(pid, 0)  # the middle child is gone: the helper's parent is now launchd
    return hp


def launchd_job(state, label, cmd, log):
    plist = os.path.join(state, label + ".plist")
    with open(plist, "wb") as f:
        plistlib.dump({"Label": label, "ProgramArguments": cmd, "RunAtLoad": True, "KeepAlive": False,
                       "ProcessType": "Interactive", "StandardOutPath": log, "StandardErrorPath": log}, f)
    subprocess.run(["launchctl", "bootstrap", "gui/%d" % os.getuid(), plist], check=True)
    open(os.path.join(state, "label"), "w").write(label)
    for _ in range(100):
        out = subprocess.run(["launchctl", "print", "gui/%d/%s" % (os.getuid(), label)], capture_output=True, text=True).stdout
        for line in out.splitlines():
            if line.strip().startswith("pid = "):
                return int(line.split("=")[1])
        time.sleep(0.05)
    raise SystemExit("the launchd job did not start")


def main():
    if sys.argv[1] == "run":
        how, state, cmd = sys.argv[2], sys.argv[3], sys.argv[4:]
        log = os.path.join(state, "helper.log")
        if how == "spawn":
            hp = spawn_detached(cmd, log)
        else:
            hp = launchd_job(state, "dev.silo.sb4.helper.%d" % os.getpid(), cmd, log)
        path = open(os.path.join(state, "ctl")).read().strip()
        for _ in range(600):
            if os.path.exists(path):
                try:
                    s, f, info = connect(state)
                    break
                except (ConnectionRefusedError, FileNotFoundError):
                    pass
            time.sleep(0.05)
        else:
            raise SystemExit("no helper socket")
        info.update(engine_pid=os.getpid(), spawned_helper_pid=hp, how=how, engine_ppid=os.getppid())
        json.dump(info, open(os.path.join(state, "engine.json"), "w"))
        print("ready", json.dumps(info), flush=True)
        while True:
            time.sleep(3600)
    elif sys.argv[1] == "reconnect":
        s, f, info = connect(sys.argv[2])
        info["engine_pid"] = os.getpid()
        print(json.dumps(info))


if __name__ == "__main__":
    main()
