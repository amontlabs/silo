#!/bin/bash
# Builds sbnet (launcher/) against libkrun 715c1c98 and signs it for Hypervisor.framework.
# usage: build-launcher.sh       SB defaults to /tmp/sb2; libkrun is cloned into $SB/libkrun.
set -euo pipefail
SB="${SB:-/tmp/sb2}"; R="$(cd "$(dirname "$0")/.." && pwd)"
[ -d "$SB/libkrun" ] || git clone -q https://github.com/containers/libkrun.git "$SB/libkrun"
git -C "$SB/libkrun" -c advice.detachedHead=false checkout -q 715c1c98
ln -sfn "$SB/libkrun" "$R/launcher/libkrun-src"
(cd "$R/launcher" && cargo build --release 2>&1 | tail -3)
mkdir -p "$SB/bin"; cp "$R/launcher/target/release/sbnet" "$SB/bin/sbnet"
codesign -s - -f --entitlements "$R/../2026-11-29-jbd2-benchmark/scripts/hypervisor.entitlements" "$SB/bin/sbnet"
ls -la "$SB/bin/sbnet"
