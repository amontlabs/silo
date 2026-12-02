#!/bin/bash
# Applies Silo's gvproxy series to its base in a temporary clone and, with --test, builds
# gvproxy for macOS and Linux and runs the tests of every package the series touches, then the
# standalone egress package. The clone is removed on exit.
#
#   verify-patches.sh [--test] [--keep DIR]
#
# --keep DIR clones into DIR (which must not exist) and leaves it there, for a build.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="${GVPROXY_REPO:-https://github.com/containers/gvisor-tap-vsock}"
BASE=3711fba6d1383bfb3be5d600ae17ea9cd3ffd31b   # gvisor-tap-vsock main, 2026-11
PR750=4f8f102b33d7d18cdb713deee3e415e462b65dd7  # head of PR 750: DNS answers observer
test=0 keep=""
while [ $# -gt 0 ]; do
  case "$1" in
    --test) test=1 ;;
    --keep) keep="$2"; shift ;;
    *) echo "usage: $0 [--test] [--keep DIR]" >&2; exit 64 ;;
  esac
  shift
done

if [ -n "$keep" ]; then
  [ ! -e "$keep" ] || { echo "$keep exists" >&2; exit 1; }
  W="$keep"
else
  W="$(mktemp -d "${TMPDIR:-/tmp}/silo-gvproxy.XXXXXX")"
  trap 'rm -rf "$W"' EXIT
fi
git() { command git -c user.name=Silo -c user.email=silo@localhost -c commit.gpgsign=false "$@"; }

git clone -q "$REPO" "$W"
cd "$W"
git fetch -q origin "pull/750/head"
[ "$(git rev-parse FETCH_HEAD)" = "$PR750" ] || git cat-file -e "$PR750^{commit}" \
  || { echo "PR 750's head $PR750 is not reachable" >&2; exit 1; }
git checkout -q "$BASE"
git merge -q --no-edit "$PR750"
git am -q "$HERE"/patches/*.patch
echo "applied $(ls "$HERE"/patches/*.patch | wc -l | tr -d ' ') patches on $BASE + PR 750"

# The standalone egress package is the series' pkg/outbound/egress_*.go under another package
# name; the two must not drift.
for p in darwin:route_darwin other:route_other; do
  diff <(sed 's/^package outbound$/package egress/' "pkg/outbound/egress_${p%%:*}.go") "$HERE/egress/${p#*:}.go" \
    > /dev/null || { echo "egress/${p#*:}.go differs from the series' egress_${p%%:*}.go" >&2; exit 1; }
done
echo "egress package matches the series"

[ $test -eq 1 ] || exit 0
GOOS=darwin go build -o /dev/null ./cmd/gvproxy
GOOS=linux go build -o /dev/null ./cmd/gvproxy
echo "gvproxy builds for darwin and linux"
go vet ./pkg/limit ./pkg/outbound ./pkg/services/... ./pkg/tap ./pkg/transport ./pkg/virtualnetwork ./cmd/gvproxy
go test -count=1 ./pkg/limit ./pkg/outbound ./pkg/services/forwarder ./pkg/services/dns \
  ./pkg/tap ./pkg/transport ./pkg/virtualnetwork ./cmd/gvproxy
(cd "$HERE/egress" && go vet ./... && GOOS=linux go vet ./... && go test -count=1 ./...)
