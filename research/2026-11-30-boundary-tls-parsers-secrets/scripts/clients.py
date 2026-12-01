#!/usr/bin/env python3
"""Real programs through the prototype's boundary: each one's own TLS client, told to use the
boundary as its proxy, once trusting Silo's authority and once not.

Trusting it, the program's request reaches the host with the secret's value, and the program
reads its placeholder back. Not trusting it, the program's connection fails, and the record says
which way it refused.

usage: clients.py
"""
import os
import shutil
import subprocess
import sys

import lab
from lab import Lab, Results, secret

ECHO = secret("echo")
PH = ECHO["placeholder"]
VAL = ECHO["value"]
URL = "https://echo.example/echo"


def clients(L):
    proxy = "http://127.0.0.1:%d" % L.connect_port
    ca, other = L.ca, L.path("unknown", "authority.pem")
    env = dict(os.environ, HTTPS_PROXY=proxy, https_proxy=proxy, NO_PROXY="", no_proxy="")
    py = ("import urllib.request,ssl,sys\n"
          "ctx=ssl.create_default_context(cafile=sys.argv[1])\n"
          "o=urllib.request.build_opener(urllib.request.ProxyHandler({'https':sys.argv[4]}),urllib.request.HTTPSHandler(context=ctx))\n"
          "r=o.open(urllib.request.Request(sys.argv[2],headers={'X-Token':sys.argv[3]}))\n"
          "print(r.status, r.read().decode('latin-1'))\n")
    js = ("const r = await fetch(process.argv[2], {headers: {'X-Token': process.argv[3]}});\n"
          "console.log(r.status, await r.text());\n")
    deno = ("const r = await fetch(Deno.args[0], {headers: {'X-Token': Deno.args[1]}});\n"
            "console.log(r.status, await r.text());\n")
    with open(L.path("get.mjs"), "w") as f:
        f.write(js)
    with open(L.path("get.ts"), "w") as f:
        f.write(deno)
    out = []
    if shutil.which("curl"):
        out.append(("curl " + subprocess.run(["curl", "--version"], capture_output=True, text=True).stdout.split("\n")[0].split(" ", 2)[2][:60],
                    lambda trust: (["curl", "-sS", "-i", "--max-time", "20", "--proxy", proxy, "--cacert", trust, "-H", "X-Token: " + PH, URL], env)))
    for exe in ("/opt/homebrew/bin/python3.14", "/opt/homebrew/bin/python3.13", "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3"):
        if os.path.exists(exe):
            v = subprocess.run([exe, "-c", "import ssl,sys;print(sys.version.split()[0], ssl.OPENSSL_VERSION)"], capture_output=True, text=True).stdout.strip()
            out.append(("Python " + v, lambda trust, exe=exe: ([exe, "-c", py, trust, URL, PH, proxy], env)))
    if shutil.which("node"):
        v = subprocess.run(["node", "-p", "process.version + ' OpenSSL ' + process.versions.openssl"], capture_output=True, text=True).stdout.strip()
        out.append(("Node " + v, lambda trust: (["node", L.path("get.mjs"), URL, PH], dict(env, NODE_USE_ENV_PROXY="1", NODE_EXTRA_CA_CERTS=trust))))
    if shutil.which("bun"):
        v = subprocess.run(["bun", "--version"], capture_output=True, text=True).stdout.strip()
        out.append(("Bun " + v, lambda trust: (["bun", L.path("get.mjs"), URL, PH], dict(env, NODE_EXTRA_CA_CERTS=trust))))
    if shutil.which("deno"):
        v = subprocess.run(["deno", "--version"], capture_output=True, text=True).stdout.split("\n")[0]
        out.append((v + " (rustls)", lambda trust: (["deno", "run", "--allow-net", "--allow-env", "--cert", trust, L.path("get.ts"), URL, PH], dict(env, DENO_NO_UPDATE_CHECK="1"))))
    if shutil.which("go"):
        binary = L.path("goget")
        build = subprocess.run(["go", "build", "-o", binary, os.path.join(lab.HERE, "clients", "get.go")], capture_output=True, text=True,
                               env=dict(os.environ, GOFLAGS="-mod=mod", GOCACHE=L.path("gocache")))
        if build.returncode == 0:
            v = subprocess.run(["go", "version"], capture_output=True, text=True).stdout.split()[2]
            out.append((v + " (crypto/tls)", lambda trust: ([binary, trust, URL, PH], env)))
    return out


def main():
    L = Lab("clients")
    R = Results("clients")
    try:
        L.record()
        for name, make in clients(L):
            cmd, env = make(L.ca)
            p = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=60)
            got = L.requests()[-1] if L.request_count() else b""
            facts = L.record(0.3)
            ended = [f for f in facts if f["kind"] == "connection" and f.get("way") == "ended"]
            R.check("%s, trusting Silo's authority: the host gets the value, the program reads its placeholder back (%s)" % (name, ended[-1]["inside"] if ended else "no connection"),
                    "200" in p.stdout and PH in p.stdout and VAL not in p.stdout and VAL.encode() in got, (p.stdout[-200:], p.stderr[-300:]))
            before = L.request_count()
            cmd, env = make(L.path("unknown", "authority.pem"))
            p = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=60)
            failed = [f for f in L.record(0.5) if f["kind"] == "handshake-failed"]
            why = failed[-1]["why"] + (" (" + failed[-1]["alert_received"] + ")" if failed and failed[-1]["alert_received"] else "") if failed else "nothing recorded"
            R.check("%s, not trusting it: no request reaches the host, and the record says %s" % (name, why),
                    L.request_count() == before and failed and failed[-1]["side"] == "computer" and PH not in p.stdout, (p.stdout[-100:], p.stderr[-200:], failed))
    finally:
        L.stop()
    sys.exit(0 if R.done() else 1)


if __name__ == "__main__":
    main()
