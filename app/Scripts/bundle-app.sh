#!/usr/bin/env bash
# Builds the engine's client library and the app, and puts them together as app/.build/Silo.app,
# signed ad hoc so macOS opens it.
#
#   Scripts/bundle-app.sh [debug|release]    (default: debug)
set -euo pipefail

config="${1:-debug}"
case "$config" in
  debug | release) ;;
  *)
    echo "bundle-app.sh: debug or release, not $config" >&2
    exit 2
    ;;
esac

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$(cd "$here/.." && pwd)"

"$here/build-engine-lib.sh" safe

cd "$app"
swift build -c "$config" --product SiloApp
bin_dir="$(swift build -c "$config" --show-bin-path)"

bundle="$app/.build/Silo.app"
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$bin_dir/SiloApp" "$bundle/Contents/MacOS/Silo"
cp "$app/Resources/Info.plist" "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
echo "made $bundle"
