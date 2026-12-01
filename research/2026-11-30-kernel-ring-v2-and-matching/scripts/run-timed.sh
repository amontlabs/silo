#!/bin/bash
# The timed runs, one after the other, each under the measurement lock: the flood, the cold boot
# of the four kernels, the five workloads on base-slim against v2-slim, and one round of the
# workloads with each coalescing mode (for the report counts).
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"
"$R/scripts/flood.sh" "$R/raw/flood" v2-slim
python3 -I "$R/scripts/boot-bench.py" 8 "$R/raw/boot" base-full v2-full base-slim v2-slim
"$R/scripts/bench.sh" 8 3 "$R/raw/bench" base-slim v2-slim
"$R/scripts/bench.sh" 1 1 "$R/raw/bench-coalesce" v2-slim v2-slim=silo_coalesce=2 v2-slim=silo_coalesce=0
