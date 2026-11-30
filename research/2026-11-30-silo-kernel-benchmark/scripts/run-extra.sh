#!/bin/bash
# After run-timed.sh: the round that replaces round 8 (which ran beside this benchmark's own
# kernel build, at a load of 14 to 24, and is kept apart in raw/bench/*-round8-excluded.jsonl),
# merged into raw/bench as round 9; then lsm against lsm2 (the coalesce-more variant), 2 rounds.
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"; cd "$R"
log() { echo "[$(date +%T)] $*"; }
while pgrep -f "scripts/run-timed.sh$" > /dev/null; do sleep 10; done
log "replacement round"; scripts/bench.sh 1 3 raw/bench-r9 ubuntu base lsm
python3 -I - <<'PY'
import json
for name in ("runs", "boots"):
    with open(f"raw/bench/{name}.jsonl", "a") as out:
        for l in open(f"raw/bench-r9/{name}.jsonl"):
            d = json.loads(l); d["round"] = 9; out.write(json.dumps(d) + "\n")
PY
mv /tmp/sb3/rings/bench-r9/r1-lsm.bin.zst /tmp/sb3/rings/bench/r9-lsm.bin.zst && rm -rf raw/bench-r9 /tmp/sb3/rings/bench-r9
log "lsm against lsm2: 2 rounds"; scripts/bench.sh 2 3 raw/bench-lsm2 lsm lsm2
log done
