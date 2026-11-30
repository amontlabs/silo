#!/bin/bash
# Builds every gvproxy this study runs, for macOS arm64, into $SB/bin:
#   gvproxy-stock      upstream 197eea05, the commit #430's series is pinned to (control)
#   gvproxy-stocknow   upstream main 3711fba6 (27 November 2026), which has #781 (short frames)
#   gvproxy-onmain     197eea05 + #430's patches/on-main (five patches)
#   gvproxy-series     PR #750 head 4f8f102b + #430's patches/on-750 (ten patches), exactly as cited
#   gvproxy-seriesnow  upstream main 3711fba6 merged with PR #750, + patches/on-750 (if they apply)
#   each -fd variant   the same + patches/gvproxy-fd.patch (vfkit fd://N, for the restart test)
#   gvproxy-tune       the series + patches/gvproxy-stack-options-env.patch (gVisor TCP options and
#                      the stream buffer from SB_* variables; experiments only)
#   standin-boundary   #430's stand-in boundary (PROXY v2 reader)
# usage: build-gvproxy.sh        SB defaults to /tmp/sb2. Needs Go and git; fetches Go 1.26 itself.
set -euo pipefail
SB="${SB:-/tmp/sb2}"; R="$(cd "$(dirname "$0")/.." && pwd)"; UP="$R/../2026-11-25-gvproxy-upstream"
UPSTREAM=197eea05; PR750=4f8f102b; NOW=3711fba6
export GOTOOLCHAIN=auto GOMODCACHE="$SB/gomod" GOPATH="$SB/gopath" GOFLAGS=-mod=mod CGO_ENABLED=1
B="$SB/bin"; mkdir -p "$B"
[ -d "$SB/gv" ] || git clone -q https://github.com/containers/gvisor-tap-vsock.git "$SB/gv"
cd "$SB/gv"; git fetch -q origin pull/750/head:pr750 2>/dev/null || true
am() { git -c user.name=build -c user.email=build@localhost am -q "$@"; }
co() { git am --abort 2>/dev/null || true; git merge --abort 2>/dev/null || true; git -c advice.detachedHead=false checkout -q -f "$1"; git clean -qfd; }
build() { go build -o "$B/$1" ./cmd/gvproxy; echo "built $1 at $(git rev-parse --short HEAD)"; }
fd() { git apply --3way "$R/patches/gvproxy-fd.patch" && build "$1-fd" && git checkout -q -f . ; }

co $UPSTREAM; build gvproxy-stock; fd gvproxy-stock
co $NOW; build gvproxy-stocknow
co $UPSTREAM; am "$UP"/patches/on-main/*.patch; build gvproxy-onmain
co $PR750; am "$UP"/patches/on-750/*.patch; build gvproxy-series; fd gvproxy-series
git apply "$R/patches/gvproxy-stack-options-env.patch" && build gvproxy-tune && git checkout -q -f .  # experiments only
co $NOW
if git -c user.name=build -c user.email=build@localhost merge -q --no-edit pr750 && am "$UP"/patches/on-750/*.patch; then
  build gvproxy-seriesnow; fd gvproxy-seriesnow
else
  echo "on-750 does not apply to main $NOW merged with #750"; git am --abort 2>/dev/null || true; git merge --abort 2>/dev/null || true
fi
(cd "$R/boundary" && go build -o "$B/standin-boundary" .)  # #430's stand-in with -remap
co $UPSTREAM
codesign -s - -f "$B"/gvproxy-* "$B/standin-boundary" 2>/dev/null || true
ls -la "$B"
