#!/usr/bin/env bash
# Build the Rust NIF for one target and pack it as rustler_precompiled
# downloads it.
#
#   build-release-rust-nif.sh TARGET DEST_DIR
#
# TARGET is a Rust triple of the build machine's own architecture (no cross
# compilation):
#   *-unknown-linux-gnu   built inside manylinux_2_28 (glibc 2.28)
#   *-unknown-linux-musl  built inside Alpine, where musl is the native libc
#   *-apple-darwin        built natively; MACOSX_DEPLOYMENT_TARGET (from the
#                         caller) sets the minimum macOS version
#
# The Linux containers install the toolchain pinned in
# native/grafi_rs/rust-toolchain.toml with a checksummed rustup-init
# (.github/rust-tools.env); macOS uses the caller's rustup. The source tree is
# mounted read-only.
#
# Writes DEST_DIR/<name>.tar.gz and DEST_DIR/<name>.tar.gz.sha256
# ("<sha256>  <name>.tar.gz"), with
#   <name> = libgrafi_rs-v<mix version>-nif-<NIF version>-<TARGET>.so
# The archive holds exactly one file, the library, called <name>. The Rust
# library is never packed together with the igraph NIF (which is GPL).
set -euo pipefail

target=${1:?usage: build-release-rust-nif.sh TARGET DEST_DIR}
dest=${2:?usage: build-release-rust-nif.sh TARGET DEST_DIR}
root=$(cd "$(dirname "$0")/../.." && pwd)
crate="$root/native/grafi_rs"
# shellcheck source=../build-images.env
source "$root/.github/build-images.env"
# shellcheck source=../rust-tools.env
source "$root/.github/rust-tools.env"

mkdir -p "$dest"
dest=$(cd "$dest" && pwd)
# Under DEST_DIR rather than $TMPDIR, so Docker can mount it everywhere.
work="$dest/.build-$target"
rm -rf "$work"
mkdir -p "$work"
trap 'rm -rf "$work"' EXIT

version=$(sed -n 's/^  @version "\(.*\)"$/\1/p' "$root/mix.exs")
test -n "$version" || { echo "could not read @version from mix.exs" >&2; exit 1; }
# Artefacts carry the release version; between releases mix.exs says
# X.Y.Z-dev (a tag build never does: release.yml checks tag == @version).
version=${version%-dev}
# The NIF version is the crate's default feature (Cargo.toml), which is also
# what Grafi.NIF.Rust asks for (`nif_versions`).
nif=$(sed -n 's/^default = \["nif_version_\([0-9]*\)_\([0-9]*\)"\]$/\1.\2/p' "$crate/Cargo.toml")
test -n "$nif" || { echo "could not read the NIF version from Cargo.toml" >&2; exit 1; }
name="libgrafi_rs-v${version}-nif-${nif}-${target}.so"

# Runs inside the Linux containers. $1: rustup-init's SHA-256.
linux_build="
set -euo pipefail
export RUSTUP_HOME='$work/rustup' CARGO_HOME='$work/cargo' PATH=\"$work/cargo/bin:\$PATH\"
curl --fail --silent --show-error --location --retry 3 --output '$work/rustup-init' \
  'https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/${target}/rustup-init'
echo \"\$1  $work/rustup-init\" | sha256sum -c -
chmod +x '$work/rustup-init'
'$work/rustup-init' -y --no-modify-path --profile minimal --default-toolchain none
cd '$crate'
rustup toolchain install
cargo build --release --locked --target '$target' --target-dir '$work/target'
"

case "$target" in
  x86_64-*) platform=linux/amd64 ;;
  aarch64-*) platform=linux/arm64 ;;
  *) echo "unsupported architecture in $target" >&2; exit 1 ;;
esac

rustup_sha256_var="RUSTUP_INIT_SHA256_${target//-/_}"

case "$target" in
  *-unknown-linux-gnu)
    case "$target" in
      x86_64-*) image="$MANYLINUX_2_28_X86_64" ;;
      aarch64-*) image="$MANYLINUX_2_28_AARCH64" ;;
    esac
    docker run --rm --platform "$platform" --user "$(id -u):$(id -g)" -e HOME=/tmp \
      -v "$root:$root:ro" -v "$dest:$dest" \
      "$image" bash -c "$linux_build" build "${!rustup_sha256_var}"
    lib="$work/target/$target/release/libgrafi_rs.so"
    ;;
  *-unknown-linux-musl)
    # Alpine has no compiler by default, and installing one needs root; the
    # outputs are handed back to the calling user at the end.
    docker run --rm --platform "$platform" \
      -v "$root:$root:ro" -v "$dest:$dest" \
      "$ALPINE" sh -c '
        set -eu
        apk add --no-cache bash curl gcc musl-dev >/dev/null
        status=0
        bash -c "$1" build "$2" || status=$?
        chown -R "$3" "$4"
        exit "$status"
      ' sh "$linux_build" "${!rustup_sha256_var}" "$(id -u):$(id -g)" "$work"
    lib="$work/target/$target/release/libgrafi_rs.so"
    ;;
  *-apple-darwin)
    [ "$(uname -s)" = Darwin ] || { echo "$target needs a macOS build machine" >&2; exit 1; }
    : "${MACOSX_DEPLOYMENT_TARGET:?set MACOSX_DEPLOYMENT_TARGET for release builds}"
    (cd "$crate" && rustup target add "$target" &&
      cargo build --release --locked --target "$target" --target-dir "$work/target")
    lib="$work/target/$target/release/libgrafi_rs.dylib"
    ;;
  *)
    echo "unsupported target $target" >&2
    exit 1
    ;;
esac

test -f "$lib"
mkdir "$work/stage"
cp "$lib" "$work/stage/$name"
# COPYFILE_DISABLE: keep macOS tar from adding AppleDouble (._*) entries.
COPYFILE_DISABLE=1 tar -C "$work/stage" -czf "$dest/$name.tar.gz" "$name"

if command -v sha256sum >/dev/null; then
  sum=$(sha256sum "$dest/$name.tar.gz" | cut -d' ' -f1)
else
  sum=$(shasum -a 256 "$dest/$name.tar.gz" | cut -d' ' -f1)
fi
printf '%s  %s\n' "$sum" "$name.tar.gz" > "$dest/$name.tar.gz.sha256"
echo "packed $dest/$name.tar.gz ($sum)"
