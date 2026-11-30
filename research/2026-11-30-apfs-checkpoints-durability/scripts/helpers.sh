#!/bin/bash
# Part 4: does a helper (a running computer) outlive its engine, and does a restarted engine take
# it back? Six trials: the engine a plain process or a launchd user agent of its own, the helper
# detached by a double fork with setsid or as a launchd user agent of its own, the engine ended by
# SIGKILL, and for an engine under launchd also by `launchctl bootout` of its job. In each trial:
# the computer boots, an SSH session from the harness prints a line every millisecond and the
# guest pings gvproxy's gateway every 50 ms, the engine is ended, and a restarted engine connects
# again ten times (getpeereid, HMAC both ways, status). Every plist is removed and every job booted
# out on exit. Out: raw/helpers/trials.jsonl and one folder per trial.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
OUT="$R/raw/helpers"; mkdir -p "$OUT"; J="$OUT/trials.jsonl"; : > "$J"
PY="$(command -v python3)"
V=hs; D="$B/vm/$V"; S0="$B/hs"
labels=()
cleanup() {
  for l in "${labels[@]}" $(cat "$S0"/*/label 2>/dev/null); do launchctl bootout "gui/$(id -u)/$l" 2>/dev/null; done
  rm -f "$S0"/*/*.plist
  vm_stop "$V" > /dev/null 2>&1
  pkill -f "engine.py run" 2>/dev/null
  launchctl list | grep -q dev.silo.sb4 && echo "WARNING: a dev.silo.sb4 job is still loaded" >&2
  return 0
}
trap cleanup EXIT
trap 'exit 130' INT TERM
mkdir -p "$D" "$S0"

trial() { # NAME ENGINE(plain|launchd) HELPER(spawn|launchd) END(kill|bootout)
  local name="$1" eng="$2" how="$3" end="$4" S="$S0/$1" T="$OUT/$1" epid hpid elabel="" hb t_end
  rm -rf "$S"; mkdir -p "$S" "$T"
  head -c 32 /dev/urandom > "$S/key"; echo "$D/ctl.sock" > "$S/ctl"
  rm -f "$D/disk.raw" "$D/ssh.sock" "$D/ctl.sock"; cp -c "$B/vm/base/disk.raw" "$D/disk.raw"; mkdir -p "$D/out"
  local cmd=("$R/scripts/helper.sh" "$D" "$CK" --arm off --kernel "$B/img/Image" --initrd "$B/img/initrd" --disk "$D/disk.raw"
             --ssh-sock "$D/ssh.sock" --ctl-sock "$D/ctl.sock" --out "$D/out" --cpus 2 --mem 2048 --key-file "$S/key")
  if [ "$eng" = plain ]; then
    "$PY" -I "$R/scripts/engine.py" run "$how" "$S" "${cmd[@]}" > "$S/engine.out" 2>&1 &
  else
    elabel="dev.silo.sb4.engine.$name"; labels+=("$elabel")
    "$PY" -I -c 'import plistlib,sys; plistlib.dump({"Label":sys.argv[2],"ProgramArguments":sys.argv[4:],"RunAtLoad":True,"KeepAlive":False,
"ProcessType":"Interactive","StandardOutPath":sys.argv[3],"StandardErrorPath":sys.argv[3]}, open(sys.argv[1],"wb"))' \
      "$S/engine.plist" "$elabel" "$S/engine.out" "$PY" -I "$R/scripts/engine.py" run "$how" "$S" "${cmd[@]}"
    launchctl bootstrap "gui/$(id -u)" "$S/engine.plist" || { echo "{\"trial\":\"$name\",\"error\":\"bootstrap\"}" >> "$J"; return; }
  fi
  for _ in $(seq 600); do grep -q '^ready' "$S/engine.out" 2>/dev/null && break; sleep 0.1; done
  grep -q '^ready' "$S/engine.out" || { echo "{\"trial\":\"$name\",\"error\":\"engine not ready\"}" >> "$J"; cat "$S/engine.out"; return; }
  epid="$("$PY" -c 'import json,sys; print(json.load(open(sys.argv[1]))["engine_pid"])' "$S/engine.json")"
  hpid="$("$PY" -c 'import json,sys; print(json.load(open(sys.argv[1]))["peer_pid"])' "$S/engine.json")"
  echo "$hpid" > "$D/krun.pid"
  vm_wait "$V" 120 > /dev/null || { echo "{\"trial\":\"$name\",\"error\":\"no ssh\"}" >> "$J"; return; }
  ps -o pid,ppid,pgid,sess,command -p "$epid,$hpid" > "$T/ps-before.txt" 2>&1
  vm_ssh "$V" 'sudo nohup ping -n -i 0.05 -w 14 192.168.127.1 > ping.txt 2>&1 < /dev/null &'
  "$PY" -I "$R/scripts/heartbeat.py" "$T/heartbeat.txt" ssh -F /dev/null -q -i "$B/key/id" -o IdentitiesOnly=yes -o BatchMode=yes \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ProxyCommand="nc -U $D/ssh.sock" silo@sb4 \
    'exec python3 -u -c "import time,sys
while True:
    sys.stdout.write(\"x\\n\"); time.sleep(0.001)"' &
  hb=$!
  sleep 4
  t_end="$("$PY" -c 'import time; print("%.6f" % time.time())')"
  if [ "$end" = kill ]; then kill -9 "$epid"; else launchctl bootout "gui/$(id -u)/$elabel"; fi
  for _ in $(seq 50); do kill -0 "$epid" 2>/dev/null || break; sleep 0.1; done
  local edead=1; kill -0 "$epid" 2>/dev/null && edead=0
  sleep 3
  local halive=0; kill -0 "$hpid" 2>/dev/null && halive=1
  ps -o pid,ppid,pgid,sess,command -p "$hpid" > "$T/ps-after.txt" 2>&1
  [ -f "$S/label" ] && launchctl print "gui/$(id -u)/$(cat "$S/label")" > "$T/helper-job.txt" 2>&1
  "$PY" -I - "$R/scripts/engine.py" "$S" > "$T/reconnect.jsonl" <<'PY'
import json, subprocess, sys, time
for i in range(10):
    t = time.monotonic()
    p = subprocess.run([sys.executable, "-I", sys.argv[1], "reconnect", sys.argv[2]], capture_output=True, text=True)
    wall = (time.monotonic() - t) * 1e3
    try: d = json.loads(p.stdout)
    except Exception: d = {"error": (p.stdout + p.stderr)[-300:]}
    d["wall_ms_with_python_start"] = round(wall, 3); d["rc"] = p.returncode
    print(json.dumps(d)); time.sleep(0.2)
PY
  # a peer without the key: the helper answers nothing but ping, hello and auth
  local noauth; noauth="$(vm_ctl "$V" status)"
  local wrong; wrong="$(head -c 32 /dev/urandom > "$S/wrongkey"; cp "$S/key" "$S/key.good"; cp "$S/wrongkey" "$S/key"; "$PY" -I "$R/scripts/engine.py" reconnect "$S" 2>&1 | tail -1; cp "$S/key.good" "$S/key")"
  sleep 4
  kill "$hb" 2>/dev/null; wait "$hb" 2>/dev/null
  local ping; ping="$(vm_ssh "$V" 'sleep 3; tail -3 ping.txt')"
  vm_ssh "$V" 'uptime -s; cat /proc/uptime' > "$T/guest-uptime.txt" 2>&1
  local still=0; kill -0 "$hpid" 2>/dev/null && still=1
  cp "$D/out/ctl.log" "$T/helper-ctl.log" 2>/dev/null; cp "$S/engine.out" "$T/" 2>/dev/null; cp "$S/engine.json" "$T/" 2>/dev/null
  vm_stop "$V" > /dev/null
  [ -f "$S/label" ] && { launchctl bootout "gui/$(id -u)/$(cat "$S/label")" 2>/dev/null; rm -f "$S"/*.plist; }
  [ -n "$elabel" ] && launchctl bootout "gui/$(id -u)/$elabel" 2>/dev/null
  rm -f "$S"/*.plist
  [ -f "$D/gvproxy.pid" ] && kill "$(cat "$D/gvproxy.pid")" 2>/dev/null
  "$PY" -I - "$name" "$eng" "$how" "$end" "$edead" "$halive" "$still" "$t_end" "$T/heartbeat.txt" "$T/reconnect.jsonl" "$noauth" "$wrong" "$ping" >> "$J" <<'PY'
import json, statistics, sys
name, eng, how, end, edead, halive, still, t_end, hbf, rcf, noauth, wrong, ping = sys.argv[1:14]
t_end = float(t_end)
gaps = [tuple(map(float, l.split())) for l in open(hbf) if not l.startswith("#")]
near = [g[2] for g in gaps if g[1] >= t_end - 2 and g[0] <= t_end + 5]
lines = [l for l in open(hbf) if l.startswith("# lines")]
rc = [json.loads(l) for l in open(rcf)]
ok = [r for r in rc if r.get("rc") == 0 and r.get("status", {}).get("vm") == "running"]
def q(v):
    v = sorted(v)
    return {"min": v[0], "p50": v[len(v) // 2], "max": v[-1]} if v else None
print(json.dumps({"trial": name, "engine": eng, "helper": how, "end": end, "engine_dead": edead == "1",
  "helper_alive_3s_after": halive == "1", "helper_alive_at_end": still == "1",
  "heartbeat_gaps_ms_near_end": near, "heartbeat_max_gap_ms_near_end": max(near) if near else 0,
  "heartbeat_lines": lines[0].split()[-1] if lines else None,
  "reconnects_ok": len(ok), "reconnects": len(rc),
  "reconnect_status_ms": q([r["status_ms"] for r in ok]), "reconnect_connect_ms": q([r["connected_ms"] for r in ok]),
  "reconnect_wall_ms_with_python_start": q([r["wall_ms_with_python_start"] for r in ok]),
  "same_helper_pid": len({r["peer_pid"] for r in ok}) == 1, "boot_ids": sorted({r["status"]["boot"] for r in ok}),
  "unauthenticated_status": noauth.strip(), "wrong_key": wrong.strip(), "guest_ping": ping.strip().splitlines()}))
PY
  tail -1 "$J"
}

trial plain-spawn plain spawn kill
trial plain-launchd plain launchd kill
trial launchd-spawn launchd spawn kill
trial launchd-launchd launchd launchd kill
trial launchd-spawn-bootout launchd spawn bootout
trial launchd-launchd-bootout launchd launchd bootout
