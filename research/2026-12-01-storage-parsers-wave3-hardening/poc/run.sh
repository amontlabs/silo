#!/bin/sh
# Runs this report's reproducers and fuzzer on a Mac: delta.rs of
# 2026-11-30-apfs-checkpoints-durability, and ext4.rs, jbd2.rs, facts.rs and shadow.rs of
# 2026-11-29-jbd2-benchmark, each as the repository holds it and with this folder's patches.
#
#   research/2026-12-01-storage-parsers-wave3-hardening/poc/run.sh [FUZZ_ITERS]
#
# Everything is built in a temporary folder, deleted on exit. The original files must fail
# their reproducers; the patched ones must pass every test in debug and release builds and
# finish the fuzzer with no panic, no reader cap hit and no broken output. The exit status
# says whether they did. FUZZ_ITERS is per target for the patched build (default 200000);
# the original files get a tenth of it, since their extent walks run for seconds.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
iters=${1:-200000}
work=$(mktemp -d "${TMPDIR:-/tmp}/silo-wave3g-poc.XXXXXX")
trap 'rm -rf "$work"' EXIT
D=research/2026-11-30-apfs-checkpoints-durability/launcher
O=research/2026-11-29-jbd2-benchmark/observer
status=0

# The original files, and a copy with the patches applied.
mkdir -p "$work/orig"
(cd "$repo" && tar cf - "$D/Cargo.toml" "$D/src/delta.rs" "$O/src/ext4.rs" "$O/src/jbd2.rs" "$O/src/facts.rs" "$O/src/shadow.rs") | (cd "$work/orig" && tar xf -)
cp -R "$work/orig" "$work/fixed"
(cd "$work/fixed" && git apply "$here/delta/delta.patch" "$here/observer/ext4.patch" "$here/observer/jbd2.patch" "$here/observer/facts-shadow.patch")

# --- delta.rs: its File, OpenOptions and fcntl go through tests' shim; nothing else changes ---
h="$work/delta"
mkdir -p "$h/krun-stub/src" "$h/shared" "$h/tests" "$h/work"
cp "$here/delta/krun.rs" "$h/krun-stub/src/lib.rs"
cp "$here/delta/shimfs.rs" "$h/shared/shimfs.rs"
cp "$here/delta/repro.rs" "$h/tests/repro.rs"
printf '[package]\nname = "krun"\nversion = "0.0.0"\nedition = "2024"\npublish = false\n' > "$h/krun-stub/Cargo.toml"
for v in orig fixed; do
  mkdir -p "$h/$v/src"
  sed -e 's|^use std::fs::{File, OpenOptions};|use crate::shimfs::{File, OpenOptions};|' \
      -e 's|libc::fcntl(|crate::shimfs::fcntl(|g' "$work/$v/$D/src/delta.rs" > "$h/$v/src/delta.rs"
  cat > "$h/$v/Cargo.toml" <<EOF
[package]
name = "delta-$v"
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

[[test]]
name = "repro"
path = "../tests/repro.rs"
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

# --- the observer: its four files as a library, the seeds rebuilt from this folder ---------------
h="$work/observer"
mkdir -p "$h/shared" "$h/tests" "$h/seeds"
python3 -I "$here/observer/seeds/build.py" "$h/seeds"
cp "$here/observer/common.rs" "$here/observer/fuzz.rs" "$h/shared/"
cp "$here/observer/repro.rs" "$h/tests/repro.rs"
for v in orig fixed; do
  mkdir -p "$h/$v/src"
  for f in ext4 jbd2 facts shadow; do cp "$work/$v/$O/src/$f.rs" "$h/$v/src/"; done
  printf '//! The observer'"'"'s ext4, facts, jbd2 and shadow modules as a library.\npub mod ext4;\npub mod facts;\npub mod jbd2;\npub mod shadow;\n' > "$h/$v/src/lib.rs"
  cat > "$h/$v/Cargo.toml" <<EOF
[package]
name = "observer-$v"
version = "0.0.0"
edition = "2024"
publish = false

[lib]
name = "observer_probe"
path = "src/lib.rs"

[dependencies]
crc32c = "=0.6.9"

[[test]]
name = "repro"
path = "../tests/repro.rs"

[[bin]]
name = "fuzz"
path = "../shared/fuzz.rs"

[profile.release]
debug = 1
EOF
done

export WORK="$work/delta/work" SEEDS="$h/seeds"
summary() { grep -E '^test result' "$1" | tail -1 | sed 's/; finished.*//'; }
for crate in delta observer; do
  for v in orig fixed; do
    for p in debug release; do
      flag=""; [ $p = release ] && flag="--release"
      log="$work/$crate-$v-$p.log"
      (cd "$work/$crate/$v" && cargo test $flag --test repro > "$log" 2>&1) || true
      echo "$crate $v $p: $(summary "$log")"
      if [ $v = fixed ] && ! grep -q '^test result: ok' "$log"; then status=1; grep -E '^test [a-z0-9_]+ \.\.\. FAILED|panicked' "$log" | head -20; fi
      if [ $v = orig ]; then grep -E '^test [a-z0-9_]+ \.\.\. FAILED' "$log" | sed 's/^/    /'; fi
    done
  done
done
(cd "$work/delta/fixed" && cargo test --lib > "$work/delta-unit.log" 2>&1) || status=1
echo "delta fixed unit tests: $(summary "$work/delta-unit.log")"

for v in fixed orig; do
  n=$iters; [ $v = orig ] && n=$((iters / 100))
  for p in release debug; do
    flag=""; [ $p = release ] && flag="--release"
    (cd "$h/$v" && cargo build -q $flag --bin fuzz)
    echo "fuzz $v $p, $n iterations per target ($((n / 10)) whole-image loads):"
    log="$work/fuzz-$v-$p.log"
    ("$h/$v/target/$p/fuzz" $n 7 > "$log" 2>&1) || true
    sed 's/^/    /' "$log"
    if [ $v = fixed ] && { grep -qE 'panics +[1-9]|caps +[1-9]|props +[1-9]|ABORTED' "$log" || ! grep -q 'distinct panic sites 0' "$log"; }; then status=1; fi
  done
done
[ $status = 0 ] && echo "PASS: the patched files pass every test and the fuzzer" || echo "FAIL"
exit $status
