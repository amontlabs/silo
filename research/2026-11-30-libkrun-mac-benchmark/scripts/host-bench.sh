#!/bin/bash
# The jbd2 benchmark's workloads (2026-11-29-jbd2-benchmark/scripts/guest-bench.sh) on the Mac's
# own APFS, in $B/host, with the same commands where macOS has them. `host-bench.sh NAME` prints
# "elapsed SECONDS". `host-bench.sh prep` makes the material once, with the network.
# Differences: Apple clang instead of GCC 15, the Mac's Node.js and npm, and `sync` on macOS,
# which does not ask the drive to flush (F_FULLFSYNC), as a guest's sync does under sync mode full.
set -uo pipefail
B="${B:-/tmp/sb1}"; H="$B/host"; S="$(cd "$(dirname "$0")" && pwd)"
now() { python3 -c 'import time; print("%.6f" % time.time())'; }
w="$1"
case "$w" in
  prep)
    mkdir -p "$H" && cd "$H"
    [ -d git ] || git clone -q https://github.com/git/git
    (cd git && git checkout -q v2.47.0)
    [ -d gitco ] || (cd git && git worktree add -q ../gitco v2.0.0)
    mkdir -p npmproj
    # package.json and package-lock.json are copied from the computer, so both install the same tree.
    (cd npmproj && npm ci --cache "$H/npmcache" --no-audit --no-fund --loglevel=error > /dev/null && rm -rf node_modules)
    python3 -I "$S/disk.py" prep "$H"
    echo "host prep done: node $(node --version) npm $(npm --version) cc $(cc --version | head -1)"; exit 0 ;;
  build)
    cd "$H/git" && git clean -fdxq && sync
    t0=$(now)
    make -j8 CFLAGS="-O2 -std=gnu17" NO_CURL=1 NO_EXPAT=1 NO_TCLTK=1 NO_GETTEXT=1 NO_PERL=1 NO_PYTHON=1 NO_OPENSSL=1 > "$H/build.log" 2>&1 || { echo "build failed"; tail -5 "$H/build.log"; }
    sync; t1=$(now) ;;
  checkout)
    cd "$H/gitco" && sync
    t0=$(now)
    git checkout -q v2.47.0 && git checkout -q v2.0.0 && git checkout -q v2.47.0 && git checkout -q v2.0.0
    sync; t1=$(now) ;;
  npmci)
    cd "$H/npmproj" && rm -rf node_modules && sync
    t0=$(now)
    npm ci --offline --cache "$H/npmcache" --no-audit --no-fund --loglevel=error > /dev/null
    sync; t1=$(now) ;;
  smallfiles)
    rm -rf "$H/sf" && sync
    t0=$(now)
    for j in 0 1 2 3 4 5 6 7; do
      python3 -c '
import os, sys
j = int(sys.argv[1]); base = os.path.join(sys.argv[2], "sf", str(j))
for d in range(25):
    os.makedirs("%s/%d" % (base, d), exist_ok=True)
for i in range(6250):
    with open("%s/%d/f%05d" % (base, i % 25, i), "wb") as f:
        f.write(b"x" * (1024 + (i * 37) % 2048))
' "$j" "$H" &
    done
    wait; sync
    rm -rf "$H/sf"; sync; t1=$(now) ;;
  *) echo "unknown $w"; exit 2 ;;
esac
python3 -c "print('elapsed %.3f' % ($t1 - $t0))"
