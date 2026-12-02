#!/bin/sh
# Wave 5F's boundary checks, on a Mac with Zig 0.17.1 and Homebrew's zstd, brotli and openssl@3.6:
# the prototype of 2026-11-30-boundary-tls-parsers-secrets with Wave 3D's sixteen patches (branch
# audit/boundary-wave3-hardening), and with this folder's four after them.
#
#   research/2026-12-02-boundary-and-storage-wave5-counter-audit/poc/boundary/run.sh [e2e]
#
# Everything is built in a temporary folder, deleted on exit. Wave 5F's reproducers must fail on
# Wave 3D's tree and pass on the series; the prototype's unit tests, Wave 3D's in-process tests
# and a bounded fuzz-soak must pass on the series. With `e2e`, Wave 3D's 178 end-to-end checks
# and the prototype's 126 run too (Python 3.14; about an hour under load).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
work=$(mktemp -d "${TMPDIR:-/tmp}/silo-wave5f-boundary.XXXXXX")
trap 'rm -rf "$work"' EXIT
export ZIG_GLOBAL_CACHE_DIR="$work/zgc"
W3D=research/2026-12-01-boundary-wave3-hardening
git -C "$repo" archive audit/boundary-wave3-hardening "$W3D" | tar -x -C "$work"
for t in w3d series; do
  cp -R "$repo/research/2026-11-30-boundary-tls-parsers-secrets" "$work/$t"
  (cd "$work/$t" && git apply -p3 "$work/$W3D"/patches/*.patch)
done
(cd "$work/series" && git apply -p3 "$here"/patches/*.patch)
status=0
summary() { grep -E 'Build Summary' "$1" | tail -1; }

# Wave 5F's reproducers: red on Wave 3D's tree, green on the series.
(cd "$here" && zig build test -Dproto="$work/w3d" --cache-dir "$work/zc-5f-w3d" --summary all > "$work/5f-w3d.log" 2>&1) && status=1
echo "wave5f tests, Wave 3D's tree: $(summary "$work/5f-w3d.log")"
grep -E '^ +(stream|held|guard) ' "$work/5f-w3d.log" | sed 's/^ */    /' | sort | uniq | head -60
(cd "$here" && zig build test -Dproto="$work/series" --cache-dir "$work/zc-5f" --summary all > "$work/5f.log" 2>&1) || status=1
echo "wave5f tests, series: $(summary "$work/5f.log")"

# What held before must hold: the prototype's unit tests, Wave 3D's in-process tests.
(cd "$work/series" && zig build test --cache-dir "$work/zc" --summary all > "$work/unit.log" 2>&1) || status=1
echo "prototype unit tests, series: $(summary "$work/unit.log")"
(cd "$work/$W3D/poc" && zig build test -Dproto="$work/series" --cache-dir "$work/zc-3d" --summary all > "$work/3d.log" 2>&1) || status=1
echo "Wave 3D in-process tests, series: $(summary "$work/3d.log")"
zig fmt --check "$work/series/src" || status=1

# Bounded fuzzing and the view's cost, release-safe.
(cd "$work/series" && zig build --release=safe --cache-dir "$work/zc-rel" --prefix "$work/out") || status=1
(cd "$work" && "$work/out/bin/fuzz-soak" 300000 20261202 removal guard | tail -1) || status=1
(cd "$work" && "$work/out/bin/fuzz-soak" 1000000 20261202 formats events frames request reply decoders clienthello quic config json | tail -1) || status=1
for t in w3d series; do
  (cd "$here" && zig build --release=safe -Dproto="$work/$t" --cache-dir "$work/zc-bench-$t" --prefix "$work/bench-$t")
  for text in dense sparse; do
    printf '%s: ' "$t"
    "$work/bench-$t/bin/view-bench" 256 3 runs "$text"
  done
done

if [ "${1:-}" = e2e ]; then
  mkdir -p "$work/s1" "$work/s2"
  (cd "$work/$W3D" && SILO_PROTO="$work/series" SILO_SCRATCH="$work/s1" SILO_BOUNDARY="$work/out/bin/silo-boundary-proto" python3.14 poc/wave3d_e2e.py > "$work/e2e-3d.log" 2>&1) || status=1
  tail -1 "$work/e2e-3d.log"
  (cd "$work/series" && SILO_SCRATCH="$work/s2" SILO_BOUNDARY="$work/out/bin/silo-boundary-proto" python3.14 scripts/e2e.py > "$work/e2e.log" 2>&1) || status=1
  tail -1 "$work/e2e.log"
fi
[ $status = 0 ] && echo "PASS" || echo "FAIL"
exit $status
