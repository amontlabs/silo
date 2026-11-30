#!/bin/bash
# The cases the equivalence check must get exactly, inside the computer. `guest-ops.sh files`
# makes them; `guest-ops.sh raw` writes past the filesystem with dd, as root can.
set -euo pipefail
D=~/eq
case "$1" in
files)
  rm -rf $D; mkdir -p $D/a $D/b $D/c; cd $D
  for i in $(seq 1 50); do echo "file $i" > a/f$i; done
  mkdir -p a/sub/deep && echo deep > a/sub/deep/x && echo y > a/sub/y
  echo victim > b/victim
  sync
  mv a/f1 a/f1-renamed                                # rename in place
  mv a/f2 b/f2-moved                                  # across directories
  mv a/f3 b/victim                                    # over an existing file, which goes
  mv a/sub c/sub-moved                                # a directory with what is under it
  mv a/f4 a/tmp && mv a/f5 a/f4 && mv a/tmp a/f5      # a swap, within one commit
  ln a/f6 b/f6-hardlink                               # a second name
  ln -s ../a/f7 b/f7-symlink
  chmod 600 a/f8
  python3 -c '
import os
p = os.path.expanduser("~/eq/a/f9")
st = os.stat(p)
with open(p, "r+b") as f:
    f.write(b"FILE 9\n")                              # same size, same blocks
os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))      # and the time put back
'
  truncate -s 0 a/f10
  rm a/f11
  mkdir c/brief && rmdir c/brief                      # made and gone between two commits
  rm a/f12 && echo "new 12" > a/f12                   # gone, and a new file of that name
  dd if=/dev/urandom of=c/big bs=1M count=64 status=none
  sync
  echo "f9 $(stat -c '%i %Y' a/f9) big $(stat -c %i c/big)" ;;
raw)
  cd $D
  free=$(sudo debugfs -R "ffb 1 3000000" /dev/vda1 2>/dev/null | awk '/Free blocks found/{print $NF}')
  sudo dd if=/dev/urandom of=/dev/vda1 bs=4096 seek="$free" count=1 oflag=direct conv=notrunc status=none
  big=$(sudo filefrag -v c/big | awk '$1=="0:"{print $4}' | tr -d '.')
  sudo dd if=/dev/urandom of=/dev/vda1 bs=4096 seek="$big" count=1 oflag=direct conv=notrunc status=none
  # Commits after the raw writes, so their owners get named.
  for i in 1 2 3; do touch "tick$i"; sync; sleep 0.3; done
  echo "free-block $free big-block $big" ;;
esac
