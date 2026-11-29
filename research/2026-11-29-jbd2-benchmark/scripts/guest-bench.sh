#!/bin/bash
# The five workloads, inside the computer. `guest-bench.sh NAME` runs one and prints
# "elapsed SECONDS"; what it undoes after the measure is not timed.
set -uo pipefail
now() { date +%s.%N; }
w="$1"
case "$w" in
  build)
    cd ~/git && git clean -fdxq && sync
    t0=$(now)
    make -j8 CFLAGS="-O2 -std=gnu17" NO_CURL=1 NO_EXPAT=1 NO_TCLTK=1 NO_GETTEXT=1 NO_PERL=1 NO_PYTHON=1 NO_OPENSSL=1 > /tmp/build.log 2>&1 || { echo "build failed"; tail -5 /tmp/build.log; }
    sync; t1=$(now) ;;
  checkout)
    cd ~/gitco && sync
    t0=$(now)
    git checkout -q v2.47.0 && git checkout -q v2.0.0 && git checkout -q v2.47.0 && git checkout -q v2.0.0
    sync; t1=$(now) ;;
  npmci)
    cd ~/npmproj && rm -rf node_modules && sync
    t0=$(now)
    npm ci --offline --no-audit --no-fund --loglevel=error > /dev/null
    sync; t1=$(now) ;;
  docker)
    sync
    t0=$(now)
    sudo docker build --no-cache -q -t bench ~/dockerctx > /dev/null
    sync; t1=$(now)
    sudo docker rmi -f bench > /dev/null; sudo docker builder prune -af > /dev/null; sync ;;
  smallfiles)
    rm -rf ~/sf && sync
    t0=$(now)
    for j in 0 1 2 3 4 5 6 7; do
      python3 -c '
import os, sys
j = int(sys.argv[1]); base = os.path.expanduser("~/sf/%d" % j)
for d in range(25):
    os.makedirs("%s/%d" % (base, d), exist_ok=True)
for i in range(6250):
    with open("%s/%d/f%05d" % (base, i % 25, i), "wb") as f:
        f.write(b"x" * (1024 + (i * 37) % 2048))
' "$j" &
    done
    wait; sync
    rm -rf ~/sf; sync; t1=$(now) ;;
  *) echo "unknown $w"; exit 2 ;;
esac
python3 -c "print('elapsed %.3f' % ($t1 - $t0))"
