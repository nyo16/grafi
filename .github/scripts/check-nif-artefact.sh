#!/usr/bin/env bash
# Check a packed NIF artefact before it can be published.
#
#   check-nif-artefact.sh ARCHIVE
#
# The archive's name decides which library it is.
#
# igraph NIF (grafi-nif-*.tar.gz):
# - nif_init is the only exported symbol;
# - Linux: needs at most GLIBC_2.28 and GLIBCXX_3.4.25 (manylinux_2_28, so
#   RHEL 8 and newer can load it);
# - macOS: the minimum macOS version equals MACOSX_DEPLOYMENT_TARGET;
# - no libigraph dependency (igraph is linked statically);
# - the NOTICE, GPL-3.0, Apache-2.0 and igraph licence files are included.
#
# Rust NIF (libgrafi_rs-*.so.tar.gz):
# - the archive holds exactly one file, the library, named like the archive;
# - the exports are nif_init and rustler's alias grafi_rs_nif_init, nothing else;
# - gnu targets: needs at most GLIBC_2.28 and no libstdc++;
# - musl targets: depends on musl's libc and on no glibc library;
# - macOS: the minimum macOS version equals MACOSX_DEPLOYMENT_TARGET;
# - no igraph anywhere (the Rust library must stay free of GPL code).
set -euo pipefail

archive=${1:?usage: check-nif-artefact.sh ARCHIVE}
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
tar -xzf "$archive" -C "$dir"
ls -la "$dir"

fail() { echo "check failed: $*" >&2; exit 1; }

# Highest version among "PREFIX_x.y[.z]" tokens on stdin (empty if none;
# grep finding nothing must not trip pipefail).
max_version() { { grep -oE "$1_[0-9.]+" || true; } | sed "s/^$1_//" | sort -V | tail -1; }

# true if $1 <= $2 in version order.
version_le() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]; }

# Exported symbols of $1, one per line, sorted, without macOS's leading "_".
exports_of() {
  case "$(uname -s)" in
    Darwin) nm -gU "$1" | awk '{print $NF}' | sed 's/^_//' | sort ;;
    Linux) nm -D --defined-only "$1" | awk '{print $NF}' | sort ;;
    *) fail "unsupported OS" ;;
  esac
}

# The minimum macOS version of $1 must be MACOSX_DEPLOYMENT_TARGET.
check_macos_floor() {
  : "${MACOSX_DEPLOYMENT_TARGET:?}"
  local minos
  minos=$(otool -l "$1" | awk '/LC_BUILD_VERSION/ {b=1} b && /minos/ {print $2; exit}')
  [ "$minos" = "$MACOSX_DEPLOYMENT_TARGET" ] ||
    fail "minos is $minos, expected $MACOSX_DEPLOYMENT_TARGET"
  echo "minos $minos"
}

# Shared libraries $1 depends on.
dependencies_of() {
  case "$(uname -s)" in
    Darwin) otool -L "$1" | tail -n +2 ;;
    Linux) objdump -p "$1" | awk '/NEEDED/ {print $2}' ;;
  esac
}

check_igraph_nif() {
  local so="$dir/grafi_nif.so" f exports deps needs glibc glibcxx floor

  for f in grafi_nif.NOTICE grafi_nif.GPL-3.0-or-later.txt grafi_nif.Apache-2.0.txt \
    grafi_nif.licenses/igraph/COPYING; do
    [ -s "$dir/$f" ] || fail "missing $f"
  done

  exports=$(exports_of "$so")
  [ "$exports" = "nif_init" ] || fail "unexpected exports: $(echo "$exports" | tr '\n' ' ')"
  deps=$(dependencies_of "$so")
  echo "$deps"
  ! echo "$deps" | grep -q igraph || fail "links libigraph dynamically"

  case "$(uname -s)" in
    Darwin)
      # As a statement: a failure inside "$(...)" in echo's arguments would
      # not stop the script.
      floor=$(check_macos_floor "$so")
      echo "OK: exports nif_init and grafi_rs_nif_init only; $floor"
      ;;
    Linux)
      needs=$(objdump -T "$so")
      glibc=$(echo "$needs" | max_version GLIBC)
      glibcxx=$(echo "$needs" | max_version GLIBCXX)
      version_le "${glibc:-0}" 2.28 || fail "needs GLIBC_$glibc (> 2.28)"
      version_le "${glibcxx:-0}" 3.4.25 || fail "needs GLIBCXX_$glibcxx (> 3.4.25)"
      echo "OK: exports nif_init only; GLIBC <= ${glibc:-none}, GLIBCXX <= ${glibcxx:-none}"
      ;;
  esac
}

check_rust_nif() {
  local name so files exports deps needs glibc floor
  name=$(basename "$archive" .tar.gz)
  so="$dir/$name"

  files=$(cd "$dir" && find . -mindepth 1 | sort)
  [ "$files" = "./$name" ] || fail "expected only $name, got: $(echo "$files" | tr '\n' ' ')"

  exports=$(exports_of "$so" | tr '\n' ' ')
  [ "$exports" = "grafi_rs_nif_init nif_init " ] || fail "unexpected exports: $exports"
  deps=$(dependencies_of "$so")
  echo "$deps"
  ! echo "$deps" | grep -qi igraph || fail "depends on igraph"
  ! strings "$so" | grep -qi igraph || fail "mentions igraph"

  case "$name" in
    *-apple-darwin.so)
      floor=$(check_macos_floor "$so")
      echo "OK: exports nif_init and grafi_rs_nif_init only; $floor"
      ;;
    *-unknown-linux-gnu.so)
      ! echo "$deps" | grep -q 'libstdc++' || fail "depends on libstdc++"
      needs=$(objdump -T "$so")
      glibc=$(echo "$needs" | max_version GLIBC)
      [ -n "$glibc" ] || fail "no GLIBC symbol versions: not a glibc build?"
      version_le "$glibc" 2.28 || fail "needs GLIBC_$glibc (> 2.28)"
      echo "OK: exports nif_init and grafi_rs_nif_init only; GLIBC <= $glibc"
      ;;
    *-unknown-linux-musl.so)
      # By dependency, not by symbol version: libgcc_s versions some of its
      # own symbols "GLIBC_2.0" on every libc.
      echo "$deps" | grep -q 'libc.musl' || fail "does not depend on musl's libc"
      ! echo "$deps" | grep -qE '^(libc|libm|libpthread|libdl)\.so\.[0-9]' ||
        fail "a musl build depends on glibc"
      echo "OK: exports nif_init and grafi_rs_nif_init only; musl libc, no glibc library"
      ;;
    *)
      fail "unknown target in $name"
      ;;
  esac
}

case "$(basename "$archive")" in
  grafi-nif-*.tar.gz) check_igraph_nif ;;
  libgrafi_rs-*.so.tar.gz) check_rust_nif ;;
  *) fail "unknown artefact $(basename "$archive")" ;;
esac
