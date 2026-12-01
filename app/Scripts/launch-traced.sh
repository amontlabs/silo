#!/usr/bin/env bash
# Launches app/.build/Silo.app with AppTracer on, against a data directory of its own, so an agent
# driving the app never reaches the owner's computers. It prints key=value lines an agent reads:
# the app's pid, the trace file and the commands that dump the app's state, stop it and remove
# what the run left.
#
#   Scripts/launch-traced.sh [--trace <mode>] [--trace-file <path>] [--data <dir> | --live-data]
#                            [--engine none|mock|local] [--build] [--wait]
#
# The app is started from its bundle's executable, Silo.app/Contents/MacOS/Silo: macOS still
# knows it as com.silo.app, it keeps the environment it is given, and $! is its own pid, which
# `kill -USR1` reaches. `open` would start it through launchd, which hands it no environment
# without --env and no pid at all. So it runs only from a shell that may start desktop apps.
set -euo pipefail
# `cd` below resolves only the path it is given, and prints nothing.
unset CDPATH

usage() {
  cat <<'EOF'
usage: app/Scripts/launch-traced.sh [options]

  --trace <mode>        SILO_TRACE: debug, full, off, or categories such as input,focus,store
                        (default: full)
  --trace-file <path>   SILO_TRACE_FILE, made absolute (default: <run_dir>/trace.jsonl)
  --data <dir>          SILO_DATA, kept short so <dir>/run/engine.sock fits in 103 bytes
                        (default: a new folder <run_dir>/d)
  --live-data           the owner's own data: $SILO_DATA when set, else
                        ~/Library/Application Support/Silo
  --engine <kind>       none (default), mock (silo-e2e-engine) or local (silo-engine)
  --build               run app/Scripts/bundle-app.sh debug first, and build the mock engine
                        when --engine mock
  --wait                stay until the app exits, stop the engine this script started, and exit
                        with the app's status; run_dir is kept
  -h, --help            this text

It prints app_pid, engine_pid, bundle_id, run_dir, data_dir, trace_mode, trace_file, app_log,
engine_log, dump_cmd, stop_cmd and cleanup_cmd, one key=value a line. run_dir is a new folder
under $ATELIER_TMP, or /private/tmp when that path is long; it holds the logs, the trace by
default and the data unless --data or --live-data names other data. cleanup_cmd removes run_dir
and nothing else.
EOF
}

fail() {
  echo "launch-traced.sh: $*" >&2
  exit 2
}

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
app="$(cd -- "$here/.." && pwd -P)"
repo="$(cd -- "$app/.." && pwd -P)"
bundle="$app/.build/Silo.app"
app_exe="$bundle/Contents/MacOS/Silo"
bundle_id="com.silo.app"
# Where the engine listens under its data directory, and the longest socket path macOS takes
# without its ending zero (as in app/Tests/SiloE2ETests/EngineProcess.swift).
socket_name="/run/engine.sock"
socket_path_max=103
# How long the engine has to say it is ready, as in EngineProcess.swift.
engine_ready_seconds=10

trace_mode="full"
trace_file=""
data_dir=""
live_data=0
engine="none"
build=0
wait_app=0

needs_value() {
  [[ $# -ge 2 && -n "$2" ]] || fail "$1 needs a value"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --trace) needs_value "$@"; trace_mode="$2"; shift 2 ;;
    --trace-file) needs_value "$@"; trace_file="$2"; shift 2 ;;
    --data) needs_value "$@"; data_dir="$2"; shift 2 ;;
    --live-data) live_data=1; shift ;;
    --engine) needs_value "$@"; engine="$2"; shift 2 ;;
    --build) build=1; shift ;;
    --wait) wait_app=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; fail "unknown argument $1" ;;
  esac
done

case "$engine" in
  none | mock | local) ;;
  *) fail "--engine is none, mock or local, not $engine" ;;
esac
# The mode is parsed by the app; this only refuses what cannot be a mode or a list of categories.
[[ "$trace_mode" =~ ^[A-Za-z0-9]+(,[A-Za-z0-9]+)*$ ]] ||
  fail "--trace takes debug, full, off or comma-separated categories, not $trace_mode"
if [[ $live_data -eq 1 && -n "$data_dir" ]]; then fail "--live-data and --data name two data directories: give one"; fi

# An absolute path, relative ones taken from the directory the script was started in.
absolute() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s\n' "$PWD/$1" ;;
  esac
}

# The path with its links resolved as far as its directories exist: the longest part of it that
# exists is resolved whole, and the rest is appended as given.
resolved() {
  local path rest="" name
  path="$(absolute "$1")"
  while [[ ! -d "$path" ]]; do
    name="$(basename -- "$path")"
    path="$(dirname -- "$path")"
    if [[ -z "$rest" ]]; then rest="$name"; else rest="$name/$rest"; fi
  done
  path="$(cd -- "$path" && pwd -P)"
  if [[ -z "$rest" ]]; then
    printf '%s\n' "$path"
  elif [[ "$path" == "/" ]]; then
    printf '/%s\n' "$rest"
  else
    printf '%s/%s\n' "$path" "$rest"
  fi
}

# The owner's data, found the way the app finds it (SiloPaths.defaultDataDirectory).
live_dir="$(resolved "${SILO_DATA:-$HOME/Library/Application Support/Silo}")"
# The default folder is the owner's even when $SILO_DATA points elsewhere.
home_live_dir="$(resolved "$HOME/Library/Application Support/Silo")"

# True when $1 is $2 or lies under it, by path or, for folders that exist, as the same folder:
# a name typed in another case reaches the same folder on the Mac's disk.
within() {
  local path="$1" top="$2" top_id
  if [[ "$path" == "$top" || "$path" == "$top/"* ]]; then return 0; fi
  [[ -e "$top" ]] || return 1
  top_id="$(stat -f '%d:%i' -- "$top")"
  while :; do
    if [[ -e "$path" && "$(stat -f '%d:%i' -- "$path")" == "$top_id" ]]; then return 0; fi
    [[ "$path" == "/" ]] && return 1
    path="$(dirname -- "$path")"
  done
}

if [[ $live_data -eq 1 ]]; then
  data_dir="$live_dir"
elif [[ -n "$data_dir" ]]; then
  given="$data_dir"
  if [[ -e "$given" ]]; then
    # It exists, maybe as a link: it is resolved whole.
    [[ -d "$given" ]] || fail "--data $given is not a directory"
    data_dir="$(cd -- "$given" && pwd -P)"
  else
    # The engine makes it; only its parent must exist, and that parent is resolved.
    parent="$(dirname -- "$(absolute "$given")")"
    [[ -d "$parent" ]] || fail "--data $given: its parent $parent does not exist"
    data_dir="$(cd -- "$parent" && pwd -P)/$(basename -- "$given")"
  fi
fi

# The mock engine completes every effect without a real computer: it must never run on the
# owner's data, named by --live-data or by --data.
if [[ "$engine" == "mock" ]]; then
  if [[ $live_data -eq 1 ]]; then fail "--engine mock never runs on --live-data"; fi
  for owners in "$live_dir" "$home_live_dir"; do
    if [[ -n "$data_dir" ]] && within "$data_dir" "$owners"; then
      fail "--engine mock never runs on the owner's data, and --data $data_dir is in $owners"
    fi
  done
fi

# The app connects to <data>/run/engine.sock whatever --engine is, so the path must fit. macOS
# counts it in bytes, so it is measured in bytes and not in characters.
check_socket() {
  local socket="$1$socket_name"
  local LC_ALL=C
  local length=${#socket}
  if [[ $length -gt $socket_path_max ]]; then
    fail "the engine's socket $socket would be $length bytes, longer than $socket_path_max: give a shorter --data"
  fi
}
if [[ -n "$data_dir" ]]; then check_socket "$data_dir"; fi

# The program of one engine: the one built beside the app's library, else the engine's own build.
engine_program() {
  local name="$1" candidate
  for candidate in "$app/.zig-out/bin/$name" "$repo/engine/zig-out/bin/$name"; do
    if [[ -x "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

if [[ $build -eq 1 ]]; then
  "$here/bundle-app.sh" debug >&2
  if [[ "$engine" == "mock" ]]; then
    (cd -- "$repo/engine" && "${ZIG:-zig}" build e2e-engine --prefix ../app/.zig-out) >&2
  fi
fi

[[ -x "$app_exe" ]] || fail "$app_exe is not built: run app/Scripts/bundle-app.sh debug, or pass --build"

engine_exe=""
case "$engine" in
  mock)
    engine_exe="$(engine_program silo-e2e-engine)" ||
      fail "silo-e2e-engine is not built: run (cd engine && \${ZIG:-zig} build e2e-engine --prefix ../app/.zig-out), or pass --build"
    ready_marker="silo-e2e-engine: ready "
    ;;
  local)
    engine_exe="$(engine_program silo-engine)" ||
      fail "silo-engine is not built: run app/Scripts/build-engine-lib.sh, or pass --build"
    ready_marker="silo-engine: running, data at "
    ;;
esac

# A trace file given relative is taken from where the script was started, and its folder is
# made private, as the app makes it. Its own name is not resolved: the app refuses a link.
if [[ -n "$trace_file" ]]; then
  trace_file="$(absolute "$trace_file")"
  trace_parent="$(dirname -- "$trace_file")"
  (umask 077 && mkdir -p -- "$trace_parent") || fail "--trace-file: cannot make $trace_parent"
  trace_file="$(cd -- "$trace_parent" && pwd -P)/$(basename -- "$trace_file")"
fi

# The run's folder holds the trace, the logs and, by default, the data. It is made in
# $ATELIER_TMP when that path is short, else in /private/tmp, and its links are resolved, so the
# socket path stays short and the engine is never handed a link such as /tmp. It is kept when
# the script exits, with or without --wait, so its trace and logs can be read; cleanup_cmd
# removes it.
base="/private/tmp"
if [[ -n "${ATELIER_TMP:-}" && -d "$ATELIER_TMP" ]]; then
  atelier_tmp="$(cd -- "$ATELIER_TMP" && pwd -P)"
  if [[ ${#atelier_tmp} -lt 64 ]]; then base="$atelier_tmp"; fi
fi
run_dir="$(mktemp -d "$base/silo-traced-XXXXXX")"
run_dir="$(cd -- "$run_dir" && pwd -P)"

if [[ -z "$data_dir" ]]; then
  # The engine makes the directory itself, with the permissions it requires.
  data_dir="$run_dir/d"
  check_socket "$data_dir"
fi

if [[ -z "$trace_file" ]]; then trace_file="$run_dir/trace.jsonl"; fi

app_pid=""
engine_pid=""

stop_started() {
  if [[ -n "$app_pid" ]] && kill -0 "$app_pid" 2>/dev/null; then kill "$app_pid" 2>/dev/null || true; fi
  if [[ -n "$engine_pid" ]] && kill -0 "$engine_pid" 2>/dev/null; then
    kill "$engine_pid" 2>/dev/null || true
    wait "$engine_pid" 2>/dev/null || true
  fi
}

# Without --wait, the app and the engine keep running after this script exits, so only a failure
# before the launch is done stops them.
launched=0
on_exit() {
  if [[ $wait_app -eq 1 || $launched -eq 0 ]]; then stop_started; fi
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

engine_log=""
if [[ -n "$engine_exe" ]]; then
  engine_log="$run_dir/engine.log"
  # The log exists before the engine starts, so the first look at it never misses the file.
  : >"$engine_log"
  # Standard input is empty and the mock engine runs without --exit-on-eof, so it keeps running
  # after this script exits, until a signal.
  env -u SILO_DATA "$engine_exe" --data "$data_dir" </dev/null >"$engine_log" 2>&1 &
  engine_pid=$!
  ready=0
  for _ in $(seq 1 $((engine_ready_seconds * 10))); do
    if grep -qF "$ready_marker" "$engine_log"; then
      ready=1
      break
    fi
    if ! kill -0 "$engine_pid" 2>/dev/null; then
      engine_status=0
      wait "$engine_pid" || engine_status=$?
      engine_pid=""
      tail -n 20 "$engine_log" >&2 || true
      fail "$(basename "$engine_exe") exited with status $engine_status before it was ready; its log is $engine_log"
    fi
    sleep 0.1
  done
  if [[ $ready -eq 0 ]]; then
    tail -n 20 "$engine_log" >&2 || true
    fail "$(basename "$engine_exe") did not print \"$ready_marker\" within $engine_ready_seconds s; its log is $engine_log"
  fi
fi

app_log="$run_dir/app.log"
env SILO_DATA="$data_dir" SILO_TRACE="$trace_mode" SILO_TRACE_FILE="$trace_file" \
  "$app_exe" </dev/null >"$app_log" 2>&1 &
app_pid=$!

# An app that stops at once, for a missing library or a bad mode, is reported here and not
# found later by the agent driving it.
sleep 0.5
if ! kill -0 "$app_pid" 2>/dev/null; then
  tail -n 20 "$app_log" >&2 || true
  fail "Silo exited at launch; its log is $app_log"
fi
launched=1

stop_cmd="kill $app_pid"
if [[ -n "$engine_pid" ]]; then stop_cmd="$stop_cmd $engine_pid"; fi

echo "app_pid=$app_pid"
if [[ -n "$engine_pid" ]]; then echo "engine_pid=$engine_pid"; fi
echo "bundle_id=$bundle_id"
echo "run_dir=$run_dir"
echo "data_dir=$data_dir"
echo "trace_mode=$trace_mode"
echo "trace_file=$trace_file"
echo "app_log=$app_log"
if [[ -n "$engine_log" ]]; then echo "engine_log=$engine_log"; fi
echo "dump_cmd=kill -USR1 $app_pid"
echo "stop_cmd=$stop_cmd"
# run_dir is always a folder this script made; the data is in it only when it is <run_dir>/d.
printf 'cleanup_cmd=rm -rf %q\n' "$run_dir"

if [[ $wait_app -eq 1 ]]; then
  app_status=0
  wait "$app_pid" || app_status=$?
  app_pid=""
  stop_started
  engine_pid=""
  exit "$app_status"
fi
