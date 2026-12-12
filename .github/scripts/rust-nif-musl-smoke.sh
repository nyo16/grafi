#!/usr/bin/env bash
# Run the Rust NIF consumer smoke for a musl artefact inside Alpine, where a
# glibc runner cannot load it.
#
#   rust-nif-musl-smoke.sh ARTEFACT [CASE...]
#
# ARTEFACT is a libgrafi_rs-*-unknown-linux-musl.so.tar.gz of this machine's
# architecture. Cases default to `offline precompiled mismatch garbage opt-out`;
# see rust-nif-consumer-smoke.sh. The checkout is mounted read-only.
set -euo pipefail

artefact=${1:?usage: rust-nif-musl-smoke.sh ARTEFACT [CASE...]}
shift
[ "$#" -gt 0 ] || set -- offline precompiled mismatch garbage opt-out
root=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=../build-images.env
source "$root/.github/build-images.env"

artefact=$(cd "$(dirname "$artefact")" && pwd)/$(basename "$artefact")

# bash for the smoke script; make because grafi's build always runs it (the
# igraph Makefile then finds no igraph and skips).
docker run --rm -e ARTEFACT="$artefact" \
  -v "$root:$root:ro" -v "$(dirname "$artefact"):$(dirname "$artefact"):ro" \
  "$ELIXIR_ALPINE" sh -c '
    set -eu
    apk add --no-cache bash make >/dev/null
    mix local.hex --force >/dev/null
    mix local.rebar --force >/dev/null
    exec "$@"
  ' sh "$root/.github/scripts/rust-nif-consumer-smoke.sh" /tmp/grafi_smoke "$@"
