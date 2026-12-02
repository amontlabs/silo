#!/bin/sh
# Wave 5F's storage checks, on a Mac with Rust 1.99 and Python 3: delta.rs of
# 2026-11-30-apfs-checkpoints-durability and the journal tap of 2026-11-29-jbd2-benchmark (ext4.rs,
# jbd2.rs, facts.rs, shadow.rs, observer.rs, proc.rs), with Wave 3G's patches (branch
# fix/storage-parser-hardening), and with this folder's patches after them.
#
#   research/2026-12-02-boundary-and-storage-wave5-counter-audit/poc/storage/run.sh [FUZZ_SECONDS]
#
# Everything is built in a temporary folder, deleted on exit. Wave 5F's reproducers must fail on
# Wave 3G's tree and pass on the patched one, in debug and release; Wave 3G's own reproducers, unit
# tests and fuzzer must pass on the patched one; Wave 5F's fuzzer runs each target on each tree
# for at most FUZZ_SECONDS (default 60) and must find nothing on the patched one.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
secs=${1:-60}
work=$(mktemp -d "${TMPDIR:-/tmp}/silo-wave5f-storage.XXXXXX")
trap 'rm -rf "$work"' EXIT
G=research/2026-12-01-storage-parsers-wave3-hardening/poc
D=research/2026-11-30-apfs-checkpoints-durability/launcher
O=research/2026-11-29-jbd2-benchmark/observer
git -C "$repo" archive fix/storage-parser-hardening "$G" | tar -x -C "$work"
g="$work/$G"
mkdir -p "$work/src-w3g"
(cd "$repo" && tar cf - "$D/Cargo.toml" "$D/src/delta.rs" "$O/src") | (cd "$work/src-w3g" && tar xf -)
(cd "$work/src-w3g" && git apply "$g/delta/delta.patch" "$g/observer/ext4.patch" "$g/observer/jbd2.patch" "$g/observer/facts-shadow.patch")
cp -R "$work/src-w3g" "$work/src-fixed"
(cd "$work/src-fixed" && git apply "$here/delta/delta.patch" "$here/observer/shadow-proc.patch")
status=0
summary() { grep -E '^test result' "$1" | tail -1 | sed 's/; finished.*//'; }

# --- delta.rs: File, OpenOptions and fcntl go through the shim; nothing else changes ------------
h="$work/delta"
mkdir -p "$h/krun-stub/src" "$h/shared" "$h/tests" "$h/work"
cp "$g/delta/krun.rs" "$h/krun-stub/src/lib.rs"
printf '[package]\nname = "krun"\nversion = "0.0.0"\nedition = "2024"\npublish = false\n' > "$h/krun-stub/Cargo.toml"
cp "$here/delta/shimfs.rs" "$h/shared/shimfs.rs"
cp "$g/delta/repro.rs" "$h/tests/repro.rs"
cp "$here/delta/repro5f.rs" "$h/tests/repro5f.rs"
for v in w3g fixed; do
  mkdir -p "$h/$v/src"
  sed -e 's|^use std::fs::{File, OpenOptions};|use crate::shimfs::{File, OpenOptions};|' -e 's|libc::fcntl(|crate::fcntl!(|g' \
    "$work/src-$v/$D/src/delta.rs" > "$h/$v/src/delta.rs"
  default=""; [ $v = fixed ] && default='default = ["sweep"]'
  cat > "$h/$v/Cargo.toml" <<EOF
[package]
name = "delta5f-$v"
version = "0.0.0"
edition = "2024"
publish = false

[lib]
name = "delta_probe"
path = "src/lib.rs"

[dependencies]
krun = { path = "../krun-stub" }
libc = "=0.2.191"
crc32c = "=0.6.9"

[features]
$default
sweep = []

[[test]]
name = "repro"
path = "../tests/repro.rs"

[[test]]
name = "repro5f"
path = "../tests/repro5f.rs"
EOF
  cat > "$h/$v/src/lib.rs" <<'EOF'
//! delta.rs with its File, OpenOptions and fcntl routed through shimfs, and main.rs's clonefile.
use std::ffi::CString;
use std::io;

#[path = "../../shared/shimfs.rs"]
pub mod shimfs;
pub mod delta;

unsafe extern "C" {
    #[link_name = "clonefile"]
    fn sys_clonefile(src: *const libc::c_char, dst: *const libc::c_char, flags: u32) -> libc::c_int;
}

pub fn clonefile(src: &str, dst: &str) -> io::Result<()> {
    let (s, d) = (CString::new(src).unwrap(), CString::new(dst).unwrap());
    if unsafe { sys_clonefile(s.as_ptr(), d.as_ptr(), 0) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}
EOF
done

# --- the journal tap: six modules as a library, proc.rs with its test access appended ----------
h="$work/observer"
mkdir -p "$h/shared" "$h/tests" "$h/seeds" "$h/work"
python3 -I "$g/observer/seeds/build.py" "$h/seeds"
cp "$g/observer/common.rs" "$h/shared/common.rs"
cp "$g/observer/fuzz.rs" "$h/shared/fuzz3g.rs"
cp "$here/observer/fuzz5f.rs" "$h/shared/fuzz5f.rs"
cp "$g/observer/repro.rs" "$h/tests/repro.rs"
cp "$here/observer/repro5f.rs" "$h/tests/repro5f.rs"
for v in w3g fixed; do
  mkdir -p "$h/$v/src"
  for f in ext4 jbd2 facts shadow observer proc; do cp "$work/src-$v/$O/src/$f.rs" "$h/$v/src/"; done
  cat "$here/observer/proc_probe.rs" >> "$h/$v/src/proc.rs"
  printf '//! The observer'"'"'s modules as a library.\npub mod ext4;\npub mod facts;\npub mod jbd2;\npub mod observer;\npub mod proc;\npub mod shadow;\n' > "$h/$v/src/lib.rs"
  cat > "$h/$v/Cargo.toml" <<EOF
[package]
name = "observer5f-$v"
version = "0.0.0"
edition = "2024"
publish = false

[lib]
name = "observer_probe"
path = "src/lib.rs"

[dependencies]
krun = { path = "../../delta/krun-stub" }
crc32c = "=0.6.9"
libc = "=0.2.191"

[[test]]
name = "repro"
path = "../tests/repro.rs"

[[test]]
name = "repro5f"
path = "../tests/repro5f.rs"

[[bin]]
name = "fuzz3g"
path = "../shared/fuzz3g.rs"

[[bin]]
name = "fuzz5f"
path = "../shared/fuzz5f.rs"

[profile.release]
debug = 1
EOF
done

export SEEDS="$h/seeds"
for crate in delta observer; do
  export WORK="$work/$crate/work"
  for v in w3g fixed; do
    for p in debug release; do
      flag=""; [ $p = release ] && flag="--release"
      for t in repro repro5f; do
        log="$work/$crate-$v-$p-$t.log"
        (cd "$work/$crate/$v" && cargo test $flag --test $t > "$log" 2>&1) || true
        echo "$crate $v $p $t: $(summary "$log")"
        if [ $v = fixed ] || [ $t = repro ]; then
          grep -q '^test result: ok' "$log" || { status=1; grep -E 'FAILED|panicked' "$log" | head -10; }
        else
          grep -E '^test [a-z0-9_]+ \.\.\. FAILED' "$log" | sed 's/^/    /'
        fi
      done
    done
  done
done
(cd "$work/delta/fixed" && cargo test --lib > "$work/delta-unit.log" 2>&1) || status=1
echo "delta fixed unit tests: $(summary "$work/delta-unit.log")"

export WORK="$work/observer/work"
for v in fixed w3g; do
  for p in release debug; do
    flag=""; [ $p = release ] && flag="--release"
    (cd "$work/observer/$v" && cargo build -q $flag --bins)
    for tg in shadow tap; do
      log="$work/fuzz5f-$v-$p-$tg.log"
      "$work/observer/$v/target/$p/fuzz5f" $tg 100000000 20261202 "$secs" > "$log" 2>&1 || true
      echo "fuzz5f $v $p:"; sed 's/^/    /' "$log"
      if [ $v = fixed ] && { grep -qE 'panics [1-9]|props [1-9]' "$log" || ! grep -q 'distinct panic sites 0' "$log"; }; then status=1; fi
    done
  done
done
for p in release debug; do
  n=1000000; [ $p = debug ] && n=200000
  log="$work/fuzz3g-$p.log"
  "$work/observer/fixed/target/$p/fuzz3g" $n 7 > "$log" 2>&1 || status=1
  echo "Wave 3G's fuzzer on the patched files, $p:"; sed 's/^/    /' "$log"
  grep -qE 'panics +[1-9]|caps +[1-9]|props +[1-9]' "$log" && status=1
done
[ $status = 0 ] && echo "PASS" || echo "FAIL"
exit $status
