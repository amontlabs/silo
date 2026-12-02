#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
  echo "usage: $0 CONFIG" >&2
  exit 64
fi

here=$(cd "$(dirname "$0")" && pwd)
awk '
  FNR == NR {
    if (/^CONFIG_[^=]+=/) {
      split($0, parts, "=")
      expected[parts[1]] = $0
    } else if (/^# CONFIG_.* is not set$/) {
      disabled[$2] = 1
    }
    next
  }
  /^CONFIG_[^=]+=/ {
    split($0, parts, "=")
    if (parts[1] in disabled) {
      print FILENAME ": expected " parts[1] " disabled, got " $0 > "/dev/stderr"
      failed = 1
    }
    if (parts[1] in expected && $0 == expected[parts[1]]) delete expected[parts[1]]
  }
  END {
    for (symbol in expected) {
      print FILENAME ": missing " expected[symbol] > "/dev/stderr"
      failed = 1
    }
    exit failed
  }
' "$here/silo-arm64.config" "$1"
