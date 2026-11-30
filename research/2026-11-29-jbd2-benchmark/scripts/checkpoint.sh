# shellcheck shell=bash
# vm_checkpoint NAME DIR LABEL: a consistent moment to compare the observer with the disk. The guest
# saves (sync, so its last changes commit), the computer pauses, the observer processes all it
# has seen, its shadow is written, and the disk is cloned; then the computer resumes. Writes
# DIR/shadow.txt and DIR/disk.raw (an APFS clone).
vm_checkpoint() {
  local v="$B/vm/$1" d="$2" label="$3"
  mkdir -p "$d"
  vm_ssh "$1" sync < /dev/null
  sleep 0.3
  vm_ctl "$1" pause > /dev/null
  sleep 0.5
  vm_ctl "$1" drain-last > /dev/null
  vm_ctl "$1" label "$label" > /dev/null
  vm_ctl "$1" snapshot "$d/shadow.txt" > /dev/null
  cp -c "$v/disk.raw" "$d/disk.raw"
  vm_ctl "$1" resume > /dev/null
}

# vm_compare DIR: the reference walk of DIR/disk.raw (ckptread.py, which replays the journal
# itself) against DIR/shadow.txt. Prints the number of differing lines and keeps the diff.
vm_compare() {
  local d="$1"
  (cd "$R/../2026-11-25-write-log/reader" && python3 -I ckptread.py walk "$d/disk.raw" > "$d/reference.txt")
  diff "$d/reference.txt" "$d/shadow.txt" > "$d/diff.txt"
  echo "reference $(wc -l < "$d/reference.txt") paths, shadow $(wc -l < "$d/shadow.txt"), differing lines $(grep -c '^[<>]' "$d/diff.txt")"
}
