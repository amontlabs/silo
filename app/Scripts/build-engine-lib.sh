#!/usr/bin/env bash
# Builds what the app links and runs from engine/: libsilo_client.a, its header silo_client.h,
# and the silo-engine program, into app/.zig-out.
#
#   Scripts/build-engine-lib.sh [safe|debug]    (default: safe)
#
# Zig is $ZIG when set, else zig on PATH. The engine is built only with its runtime safety checks
# on: safe or debug, never fast or small. It is built for the macOS version the app's package
# names, so the linker finds no newer object, and installed apart from engine/zig-out, which the
# engine's own check builds for this Mac's version.
#
# silo-helper runs a computer through Hypervisor.framework, which runs only a program signed with
# the hypervisor entitlement: it is signed ad hoc with engine/entitlements/silo-helper.plist.
#
# SwiftPM does not count the archive among a link's inputs, so a newer archive would not be
# linked again: when this build changes it, the app's linked programs are removed, and the next
# swift build links them again.
set -euo pipefail

optimize="${1:-safe}"
case "$optimize" in
  safe | debug) ;;
  *)
    echo "build-engine-lib.sh: the engine is built with safe or debug, not $optimize" >&2
    exit 2
    ;;
esac

zig="${ZIG:-zig}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$(cd "$here/.." && pwd)"
engine="$(cd "$app/../engine" && pwd)"
out="$app/.zig-out"
archive="$out/lib/libsilo_client.a"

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

before=""
if [[ -f "$archive" ]]; then before="$(shasum -a 256 "$archive")"; fi

(cd "$engine" && "$zig" build -Dtarget="$arch-macos.$macos_min" -Doptimize="$optimize" --prefix "$out")

for made in lib/libsilo_client.a include/silo_client.h bin/silo-engine bin/silo-helper; do
  if [[ ! -f "$out/$made" ]]; then
    echo "build-engine-lib.sh: zig build made no app/.zig-out/$made" >&2
    exit 1
  fi
done

codesign --force --sign - --entitlements "$engine/entitlements/silo-helper.plist" "$out/bin/silo-helper"

if [[ "$(shasum -a 256 "$archive")" != "$before" ]]; then
  for config in debug release; do
    rm -f "$app/.build/$config/SiloApp"
    rm -rf "$app/.build/$config/SiloPackageTests.xctest"
  done
fi
echo "built $archive ($optimize, $arch-macos.$macos_min)"
