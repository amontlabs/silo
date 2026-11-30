#!/usr/bin/env bash
# Builds what the app links and runs from engine/: libsilo_client.a, its header silo_client.h,
# and the silo-engine program, into engine/zig-out.
#
#   Scripts/build-engine-lib.sh [safe|debug]    (default: safe)
#
# The engine is built only with its runtime safety checks on: safe or debug, never fast or small.
# It is built for the macOS version the app's package names, so the linker finds no newer object.
set -euo pipefail

optimize="${1:-safe}"
case "$optimize" in
  safe | debug) ;;
  *)
    echo "build-engine-lib.sh: the engine is built with safe or debug, not $optimize" >&2
    exit 2
    ;;
esac

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
engine="$(cd "$here/../../engine" && pwd)"

# The same version as `platforms` in app/Package.swift.
macos_min="15.0"
case "$(uname -m)" in
  arm64) arch="aarch64" ;;
  x86_64) arch="x86_64" ;;
  *)
    echo "build-engine-lib.sh: no build for $(uname -m)" >&2
    exit 1
    ;;
esac

(cd "$engine" && zig build -Dtarget="$arch-macos.$macos_min" -Doptimize="$optimize")

for made in lib/libsilo_client.a include/silo_client.h bin/silo-engine; do
  if [[ ! -f "$engine/zig-out/$made" ]]; then
    echo "build-engine-lib.sh: zig build made no engine/zig-out/$made" >&2
    exit 1
  fi
done
echo "built $engine/zig-out/lib/libsilo_client.a ($optimize, $arch-macos.$macos_min)"
