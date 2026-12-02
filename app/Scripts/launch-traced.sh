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
  --trace-file <path>   SILO_TRACE_FILE, made absolute, and never in the owner's data
                        (default: <run_dir>/trace.jsonl)
  --data <dir>          SILO_DATA, kept short so <dir>/run/engine.sock fits in 103 bytes, never
                        the owner's data, and with no link at run or run/engine.sock
                        (default: a new folder <run_dir>/d)
  --live-data           the owner's own data, only when the owner asks: $SILO_DATA when set,
                        else ~/Library/Application Support/Silo
  --engine <kind>       none (default), mock (silo-e2e-engine) or local (silo-engine)
  --build               run app/Scripts/bundle-app.sh debug first, and build the mock engine
                        when --engine mock
  --wait                stay until the app exits, stop the engine this script started, and exit
                        with the app's status; run_dir is kept
  -h, --help            this text

It prints app_pid, engine_pid, bundle_id, app_bundle, run_dir, data_dir, trace_mode, trace_file,
app_log, engine_log, dump_cmd (not with --trace off), stop_cmd and cleanup_cmd, one key=value a
line.
run_dir is a new folder under $ATELIER_TMP, or /private/tmp when that path is long or in the
owner's data; it holds the logs, the trace by default and the data unless --data or --live-data
names other data.
cleanup_cmd removes run_dir and nothing else.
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
# The values SILO_TRACE takes, as AppTracer reads them (TracerConfig.fromEnvironment). The app
# turns tracing off for any other word, and an app that does not trace is ended by the SIGUSR1
# of dump_cmd: so a word the app does not know is refused, and dump_cmd is printed only while the
# app traces.
trace_off_modes=" 0 off false no disabled "
trace_on_modes=" 1 on true yes debug full all "
trace_categories=" input hittest focus panel store invariants all "
[[ "$trace_mode" =~ ^[A-Za-z0-9]+(,[A-Za-z0-9]+)*$ ]] ||
  fail "--trace takes debug, full, off or comma-separated categories, not $trace_mode"
trace_word="$(printf '%s' "$trace_mode" | LC_ALL=C tr 'A-Z' 'a-z')"
tracing=1
if [[ "$trace_off_modes" == *" $trace_word "* ]]; then
  tracing=0
elif [[ "$trace_on_modes" != *" $trace_word "* ]]; then
  IFS=, read -r -a trace_tokens <<<"$trace_word"
  for token in "${trace_tokens[@]}"; do
    [[ "$trace_categories" == *" $token "* ]] ||
      fail "--trace takes debug, full, off or comma-separated categories (input, hitTest, focus, panel, store, invariants), not $trace_mode"
  done
fi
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
# The default folder under the home the system knows for this user, which the owner's own
# engine uses even when $HOME here names another folder. Tilde expansion reads it from the
# user database.
owners_dirs=("$live_dir" "$home_live_dir")
user_name="$(id -un)"
if [[ "$user_name" =~ ^[A-Za-z0-9._-]+$ ]]; then
  user_home="$(eval "printf '%s' ~$user_name")"
  if [[ "$user_home" == /* ]]; then owners_dirs+=("$(resolved "$user_home/Library/Application Support/Silo")"); fi
fi

# $1 as APFS compares names by default: without case, and in one Unicode normalization, so
# `ÉTÉ` and `été`, or `é` in one code point and in two, are one name. ASCII needs only tr; any
# other text goes through perl, and fails when perl cannot fold it. Perl folds by the Unicode it
# was built with (13 for perl 5.34), and APFS by a newer one: a letter perl does not know, such
# as the Glagolitic `Ⱟ` of Unicode 14, may have a case APFS folds, so it cannot be folded here.
folded() {
  if [[ -z "$(printf '%s' "$1" | LC_ALL=C tr -d '\001-\177')" ]]; then
    printf '%s' "$1" | LC_ALL=C tr 'A-Z' 'a-z'
    return 0
  fi
  /usr/bin/perl -CSA -MUnicode::Normalize -Mfeature=fc \
    -e 'exit 1 if $ARGV[0] =~ /\p{Unassigned}/; print NFD(fc(NFD($ARGV[0])))' -- "$1" 2>/dev/null
}

# True when $1 is $2 or lies under it, as the Mac's disk finds them, whether $2 exists yet or
# not. The deepest folder of $2 that exists is found by its identity, so a link, a name typed in
# another case or the firmlink /System/Volumes/Data reaches it. The names of $2 below it do not
# exist yet: they are compared as APFS compares names by default (folded). A name that cannot
# be folded counts as the same, so the guard refuses rather than lets through.
within() {
  local path="$1" top="$2" anchor tail="" anchor_id below=""
  if [[ "$path" == "$top" || "$path" == "$top/"* ]]; then return 0; fi
  anchor="$top"
  while [[ ! -e "$anchor" ]]; do
    tail="/$(basename -- "$anchor")$tail"
    anchor="$(dirname -- "$anchor")"
  done
  anchor_id="$(stat -f '%d:%i' -- "$anchor")"
  tail="$(folded "$tail")" || return 0
  while :; do
    if [[ -e "$path" && "$(stat -f '%d:%i' -- "$path")" == "$anchor_id" ]]; then
      below="$(folded "$below")" || return 0
      if [[ -z "$tail" || "$below" == "$tail" || "$below" == "$tail/"* ]]; then return 0; fi
    fi
    [[ "$path" == "/" ]] && return 1
    below="/$(basename -- "$path")$below"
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
    # A link to nothing: the folder it names, the owner's data among others, may be made later,
    # and the app would then reach it.
    [[ ! -L "$data_dir" ]] ||
      fail "--data $given is a symbolic link to $(readlink -- "$data_dir"), which does not exist: give a folder, or a new name"
  fi
fi

# The owner's data is reached only through --live-data, which an agent passes only when the
# owner asks: --data inside it would connect the app to the owner's engine and computers. The
# mock engine completes every effect without a real computer, so it never runs on the owner's
# data at all.
if [[ "$engine" == "mock" && $live_data -eq 1 ]]; then fail "--engine mock never runs on --live-data"; fi
if [[ $live_data -eq 0 && -n "$data_dir" ]]; then
  for owners in "${owners_dirs[@]}"; do
    if within "$data_dir" "$owners"; then
      if [[ "$engine" == "mock" ]]; then
        fail "--engine mock never runs on the owner's data, and --data $data_dir is in $owners"
      fi
      fail "--data $data_dir is in the owner's data $owners: pass --live-data instead, and only when the owner asks"
    fi
  done
  # The engine makes <data>/run and its socket itself, never as links, and refuses a linked run
  # folder. A link there would lead the app, which connects to <data>/run/engine.sock, to the
  # socket of another engine, the owner's among them.
  for made in "$data_dir/run" "$data_dir/run/engine.sock"; do
    [[ ! -L "$made" ]] ||
      fail "--data $data_dir holds a symbolic link at ${made#"$data_dir/"}, to $(readlink -- "$made"): give a folder the engine made, or a new one"
  done
fi

# The length of $1 in bytes, whatever the locale: an accented letter counts as two.
byte_length() {
  local text="$1"
  local LC_ALL=C
  echo "${#text}"
}

# The app connects to <data>/run/engine.sock whatever --engine is, so the path must fit. macOS
# counts it in bytes, so it is measured in bytes and not in characters.
check_socket() {
  local socket="$1$socket_name"
  local length
  length="$(byte_length "$socket")"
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
# made private, as the app makes it. Its own name is not resolved: the app refuses a link. It is
# never in the owner's data, even with --live-data: making its folder there would make the
# owner's data folder before the engine does, and the trace has no place among the engine's
# files.
if [[ -n "$trace_file" ]]; then
  trace_file="$(absolute "$trace_file")"
  for owners in "${owners_dirs[@]}"; do
    if within "$(resolved "$trace_file")" "$owners"; then
      fail "--trace-file $trace_file is in the owner's data $owners: give a path outside it"
    fi
  done
  trace_parent="$(dirname -- "$trace_file")"
  (umask 077 && mkdir -p -- "$trace_parent") || fail "--trace-file: cannot make $trace_parent"
  trace_file="$(cd -- "$trace_parent" && pwd -P)/$(basename -- "$trace_file")"
fi

# The run's folder holds the trace, the logs and, by default, the data. It is made in
# $ATELIER_TMP when that path is short and not in the owner's data, else in /private/tmp, and its
# links are resolved, so the socket path stays short and the engine is never handed a link such
# as /tmp. It is kept when the script exits, with or without --wait, so its trace and logs can be
# read; cleanup_cmd removes it.
base="/private/tmp"
if [[ -n "${ATELIER_TMP:-}" && -d "$ATELIER_TMP" ]]; then
  atelier_tmp="$(cd -- "$ATELIER_TMP" && pwd -P)"
  # The run's folder holds the default data and the trace, which never go in the owner's data.
  in_owners=0
  for owners in "${owners_dirs[@]}"; do
    if within "$atelier_tmp" "$owners"; then in_owners=1; fi
  done
  if [[ $in_owners -eq 0 && $(byte_length "$atelier_tmp") -lt 64 ]]; then base="$atelier_tmp"; fi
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
  # after this script exits, until a signal. Without --wait, put it in its own session and ignore
  # SIGHUP so a command runner that cleans up its process group when this script exits leaves the
  # engine running for LCU. `exec` replaces perl in place, keeping `$!` as the engine's own pid.
  if [[ $wait_app -eq 1 ]]; then
    env -u SILO_DATA "$engine_exe" --data "$data_dir" </dev/null >"$engine_log" 2>&1 &
  else
    /usr/bin/perl -MPOSIX=setsid -e 'POSIX::setsid(); $SIG{HUP} = "IGNORE"; delete $ENV{SILO_DATA}; exec { $ARGV[0] } @ARGV or die "exec $ARGV[0]: $!\n"' -- \
      "$engine_exe" --data "$data_dir" </dev/null >"$engine_log" 2>&1 &
  fi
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
if [[ $wait_app -eq 1 ]]; then
  env SILO_DATA="$data_dir" SILO_TRACE="$trace_mode" SILO_TRACE_FILE="$trace_file" \
    "$app_exe" </dev/null >"$app_log" 2>&1 &
else
  SILO_DATA="$data_dir" SILO_TRACE="$trace_mode" SILO_TRACE_FILE="$trace_file" \
    /usr/bin/perl -MPOSIX=setsid -e 'POSIX::setsid(); $SIG{HUP} = "IGNORE"; exec { $ARGV[0] } @ARGV or die "exec $ARGV[0]: $!\n"' -- \
    "$app_exe" </dev/null >"$app_log" 2>&1 &
fi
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
echo "app_bundle=$bundle"
echo "run_dir=$run_dir"
echo "data_dir=$data_dir"
echo "trace_mode=$trace_mode"
echo "trace_file=$trace_file"
echo "app_log=$app_log"
if [[ -n "$engine_log" ]]; then echo "engine_log=$engine_log"; fi
if [[ $tracing -eq 1 ]]; then echo "dump_cmd=kill -USR1 $app_pid"; fi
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
