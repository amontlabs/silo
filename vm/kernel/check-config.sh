#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
  echo "usage: $0 CONFIG" >&2
  exit 64
fi

here=$(cd "$(dirname "$0")" && pwd)
# Kconfig keeps the last line that sets a symbol, so each symbol is judged by
# its last assignment in CONFIG. A checked symbol set twice to different values
# fails as well: such a file says two things and should not be trusted.
awk '
  function symbol_of(line,   parts) {
    if (line ~ /^CONFIG_[^=]+=/) {
      split(line, parts, "=")
      return parts[1]
    }
    if (line ~ /^# CONFIG_[^ ]+ is not set$/) {
      split(line, parts, " ")
      return parts[2]
    }
    return ""
  }
  function value_of(line) {
    return line ~ /^#/ ? "is not set" : line
  }
  FNR == NR {
    symbol = symbol_of($0)
    if (symbol == "") next
    if ($0 ~ /^#/) disabled[symbol] = 1
    else expected[symbol] = $0
    next
  }
  {
    symbol = symbol_of($0)
    if (symbol == "") next
    if (!(symbol in expected) && !(symbol in disabled)) next
    if (symbol in last && last[symbol] != value_of($0)) {
      print FILENAME ": " symbol " set twice: \"" last[symbol] "\" then \"" value_of($0) "\"" > "/dev/stderr"
      failed = 1
    }
    last[symbol] = value_of($0)
  }
  END {
    for (symbol in disabled) {
      if (symbol in last && last[symbol] != "is not set") {
        print FILENAME ": expected " symbol " disabled, got " last[symbol] > "/dev/stderr"
        failed = 1
      }
    }
    for (symbol in expected) {
      if (!(symbol in last)) {
        print FILENAME ": missing " expected[symbol] > "/dev/stderr"
        failed = 1
      } else if (last[symbol] != expected[symbol]) {
        print FILENAME ": expected " expected[symbol] ", got " last[symbol] > "/dev/stderr"
        failed = 1
      }
    }
    exit failed
  }
' "$here/silo-arm64.config" "$1"
