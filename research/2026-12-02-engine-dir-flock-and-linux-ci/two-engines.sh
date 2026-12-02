#!/usr/bin/env bash
# W4C-2 with two real engine processes. Engine 1 runs on a data directory; something is removed
# or moved; engine 2 starts on the same path. Prints, for each change, whether engine 2 started
# and, when the data directory itself left its path, whether engine 1 stopped by itself.
#
#   two-engines.sh SILO_ENGINE [SCRATCH]
#
# SCRATCH is a short directory for the data (a socket path holds at most 103 bytes). Each case
# makes its own directory under it and removes it.
set -u
BIN=$1
SCRATCH=${2:-/tmp}

wait_socket() { for _ in $(seq 1 200); do [ -S "$1" ] && return 0; sleep 0.05; done; return 1; }

# alive PID: whether the process runs and is not a zombie.
alive() { kill -0 "$1" 2>/dev/null && [ "$(ps -o stat= -p "$1" 2>/dev/null | cut -c1)" != Z ]; }

one() {
  local change=$1 base d e1 e2 out
  base=$(mktemp -d "$SCRATCH/silo-wave6c-XXXX")
  d=$base/data
  "$BIN" --data "$d" >"$base/e1.log" 2>&1 &
  e1=$!
  wait_socket "$d/run/engine.sock" || { echo "$change: engine 1 did not start"; cat "$base/e1.log"; return; }
  case $change in
    rm-lock) rm -f "$d/engine/lock" ;;
    rm-socket) rm -f "$d/run/engine.sock" ;;
    rm-lock-and-socket) rm -f "$d/engine/lock" "$d/run/engine.sock" ;;
    rm-rf-engine) rm -rf "$d/engine" ;;
    mv-engine) mv "$d/engine" "$d/engine.old" ;;
    mv-data) mv "$d" "$base/data.moved" ;;
    rm-rf-data) rm -rf "$d" ;;
  esac
  "$BIN" --data "$d" >"$base/e2.log" 2>&1 &
  e2=$!
  sleep 1
  if alive "$e2"; then out="engine 2 RUNS"; else out="engine 2 refused: $(tr -d '\n' <"$base/e2.log")"; fi
  case $change in
    mv-data | rm-rf-data)
      # The clock ticks every 10 s.
      for _ in $(seq 1 240); do alive "$e1" || break; sleep 0.05; done
      if alive "$e1"; then out="$out; engine 1 still RUNS 12 s after its data directory left its path"; else
        wait "$e1"
        out="$out; engine 1 stopped by itself ($?): $(tail -n 1 "$base/e1.log")"
      fi
      if [ -S "$d/run/engine.sock" ]; then out="$out; engine 2's socket is there"; else out="$out; engine 2's socket is GONE"; fi
      ;;
  esac
  echo "$change: $out"
  kill "$e1" "$e2" 2>/dev/null
  wait "$e1" "$e2" 2>/dev/null
  rm -rf "$base"
}

for c in rm-lock rm-socket rm-lock-and-socket rm-rf-engine mv-engine mv-data rm-rf-data; do one "$c"; done
