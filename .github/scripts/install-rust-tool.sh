#!/usr/bin/env bash
# Install a prebuilt Rust tool (version and SHA-256 from .github/rust-tools.env)
# into ~/.cargo/bin. Linux x86_64 only: the CI jobs that lint the crate.
#
#   install-rust-tool.sh cargo-deny|cargo-about
#
# Downloading a pinned, checksummed release binary takes seconds;
# `cargo install` would compile the tool on every run.
set -euo pipefail

tool="${1:?usage: install-rust-tool.sh <tool>}"
# shellcheck source=../rust-tools.env
source "$(dirname "$0")/../rust-tools.env"

case "$tool" in
  cargo-deny)
    version="$CARGO_DENY_VERSION"
    sha256="$CARGO_DENY_SHA256"
    repo="EmbarkStudios/cargo-deny"
    ;;
  cargo-about)
    version="$CARGO_ABOUT_VERSION"
    sha256="$CARGO_ABOUT_SHA256"
    repo="EmbarkStudios/cargo-about"
    ;;
  *)
    echo "install-rust-tool.sh: unknown tool '$tool'" >&2
    exit 2
    ;;
esac

name="${tool}-${version}-x86_64-unknown-linux-musl"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

curl --fail --silent --show-error --location --retry 3 \
  --output "$work/$name.tar.gz" \
  "https://github.com/${repo}/releases/download/${version}/${name}.tar.gz"
echo "${sha256}  $work/$name.tar.gz" | sha256sum --check --quiet

tar -xzf "$work/$name.tar.gz" -C "$work"
install -D -m 0755 "$work/$name/$tool" "$HOME/.cargo/bin/$tool"
"$HOME/.cargo/bin/$tool" --version
