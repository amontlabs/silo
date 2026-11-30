#!/bin/bash
# Every timed phase of this benchmark, one after the other; each takes the Mac's shared
# measurement lock itself and lets it go between phases (bench.sh between rounds).
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"; cd "$R"
log() { echo "[$(date +%T)] $*"; }
# PHASES picks some of: boot trim flood bench nc (default all, in this order).
on() { case " ${PHASES:-boot trim flood bench nc} " in *" $1 "*) return 0 ;; esac; return 1; }
on boot && { log "boot: 8 rounds of ubuntu, base, lsm"; python3 -I scripts/boot-bench.py 8 raw/boot; }
on trim && { log "boot on the trimmed disk: 5 rounds"; python3 -I scripts/boot-bench.py 5 raw/boot-trim base@trim lsm@trim ubuntu@trim; }
on flood && { log "flood"; scripts/flood.sh raw/flood; }
on bench && { log "workloads: 8 rounds, 3 repetitions, ubuntu base lsm"; scripts/bench.sh 8 3 raw/bench ubuntu base lsm; }
on nc && { log "coalescing off: 4 rounds, 3 repetitions, lsm lsmnc"; scripts/bench.sh 4 3 raw/bench-nc lsm lsmnc; }
log done
