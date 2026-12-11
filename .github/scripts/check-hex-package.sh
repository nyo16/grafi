#!/usr/bin/env bash
# Check what `mix hex.build` would ship.
#
#   check-hex-package.sh WORK_DIR
#
# A consumer needs, beyond the Elixir sources:
# - both checksum files (without checksum-Elixir.Grafi.NIF.Rust.exs every
#   download of the Rust NIF is rejected);
# - the Rust crate's sources, manifest, lockfile and cargo config, for a
#   forced source build (GRAFI_RUST_BUILD=1);
# - the licence notices of the crates linked into the Rust NIF.
# And it must not get cargo's build directory, the toolchain pin (it binds
# CI and contributors only) or the crate's CI policy files.
set -euo pipefail

work=${1:?usage: check-hex-package.sh WORK_DIR}
rm -rf "$work"
mkdir -p "$work"
mix hex.build --unpack --output "$work/pkg" > "$work/build.log" 2>&1 ||
  { cat "$work/build.log" >&2; exit 1; }

fail() { echo "check failed: $*" >&2; exit 1; }

for f in \
  checksum.exs \
  checksum-Elixir.Grafi.NIF.Rust.exs \
  lib/grafi/nif/rust.ex \
  native/grafi_rs/Cargo.toml \
  native/grafi_rs/Cargo.lock \
  native/grafi_rs/.cargo/config.toml \
  native/grafi_rs/src/lib.rs \
  c_src/grafi_nif.cpp \
  Makefile \
  LICENSE \
  NOTICE \
  LICENSES/GPL-3.0-or-later.txt \
  LICENSES/RUST-THIRD-PARTY.md; do
  [ -s "$work/pkg/$f" ] || fail "the package lacks $f"
done

for f in \
  native/grafi_rs/target \
  native/grafi_rs/rust-toolchain.toml \
  native/grafi_rs/deny.toml \
  native/grafi_rs/about.toml \
  native/grafi_rs/about.hbs \
  priv; do
  [ ! -e "$work/pkg/$f" ] || fail "the package must not contain $f"
done

# Every Rust source file of the crate, and nothing else under native/.
(cd native/grafi_rs && find src -type f | sort) > "$work/expected"
(cd "$work/pkg/native/grafi_rs" && find src -type f | sort) > "$work/packed"
diff "$work/expected" "$work/packed" || fail "the packed crate sources differ from the checkout"

echo "OK: $(find "$work/pkg" -type f | wc -l | tr -d ' ') files, $(du -sk "$work/pkg" | cut -f1) KiB"
